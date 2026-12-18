%% commerce_mpp.erl — the Machine Payments Protocol (Stripe and Tempo;
%% draft-httpauth-payment-01, the "charge" intent), HTTP's Payment
%% authentication scheme:
%%
%%   402 + WWW-Authenticate: Payment id=, realm=, method=, intent=, request=, expires=
%%   Authorization: Payment <base64url JSON {challenge, payload, source?}>
%%   Payment-Receipt: <base64url JSON {status, method, timestamp, reference}>
%%
%% The challenge id is an HMAC-SHA256 over its parameters (the draft's
%% recommended binding), so a seller keeps no state between the 402 and the
%% paid request. Methods here:
%%   evm     the "authorization" credential: an EIP-3009 transfer whose nonce is
%%           keccak256(id ‖ realm); settled by the backend (commerce_ledger, or
%%           a {module, M})
%%   stripe  the "spt" credential: a payment token, captured once by the backend
%%
%% The "session" intent (a payment channel, evm) is commerce_mpp_session's;
%% sell/3 offers it too with opts sessions => true, on the local ledger.
%%
%% Seller: offer/1,2, challenge/2, steps/2, receipt/2, problem/2, parse_credential/1
%% Buyer:  pay/4
-module(commerce_mpp).
-export([offer/1, offer/2, challenge/2, challenge_id/2, steps/2, receipt/2, problem/2, sell/3,
         parse_challenges/1, parse_credential/1, credential_header/1, challenge_nonce/2, pay/4]).

-define(PROBLEMS, <<"https://paymentauth.org/problems/">>).

%% -- seller -------------------------------------------------------------------------------

%% A quote as a charge request (the challenge's `request`), for this method.
-spec offer(map()) -> map().
offer(Quote) -> offer(Quote, #{}).

-spec offer(map(), map()) -> map().
offer(#{total := Total} = Q, Opts) ->
    O = opts(Opts),
    Base = #{<<"amount">> => integer_to_binary(Total)},
    Ext = case maps:get(order, Q, undefined) of undefined -> #{}; Id -> #{<<"externalId">> => Id} end,
    maps:merge(Ext, case maps:get(method, O) of
        <<"evm">> ->
            Base#{<<"amount">> => integer_to_binary(case commerce_x402:payable(Q, #{}) of
                                                        {ok, N} -> N;
                                                        {error, Why} -> error({not_payable, Why})
                                                    end),
                  <<"currency">> => maps:get(asset, O), <<"recipient">> => maps:get(pay_to, O),
                  <<"methodDetails">> => #{<<"chainId">> => maps:get(chain_id, O),
                                           <<"credentialTypes">> => [<<"authorization">>]}};
        <<"stripe">> ->
            Base#{<<"currency">> => string:lowercase(maps:get(currency, Q, <<"usd">>)),
                  <<"methodDetails">> => #{<<"networkId">> => maps:get(network_id, O),
                                           <<"paymentMethodTypes">> => [<<"card">>]}}
    end).

%% The challenge for a quote: #{params, header (the WWW-Authenticate value)}.
%% Opts: realm, secret (the server's HMAC key), method, expires_s (300), and
%% the method's: evm: pay_to, asset, chain_id; stripe: network_id.
-spec challenge(map(), map()) -> #{params := map(), header := binary()}.
challenge(Quote, Opts) ->
    O = opts(Opts),
    Expires = list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second) + maps:get(expires_s, O),
                                                             [{offset, "Z"}])),
    P0 = #{<<"realm">> => maps:get(realm, O), <<"method">> => maps:get(method, O), <<"intent">> => <<"charge">>,
           <<"request">> => commerce_b64:url(commerce_jcs:encode(offer(Quote, O))), <<"expires">> => Expires,
           %% every challenge its own id (and so its own order, and its EIP-3009 nonce): the
           %% same request in the same second would otherwise bind to the same id
           <<"opaque">> => commerce_b64:url(commerce_jcs:encode(#{<<"n">> => binary:encode_hex(crypto:strong_rand_bytes(12), lowercase)}))},
    P1 = case maps:get(description, O, undefined) of undefined -> P0; D -> P0#{<<"description">> => D} end,
    P = P1#{<<"id">> => challenge_id(P1, maps:get(secret, O))},
    #{params => P, header => header_value(P)}.

%% HMAC-SHA256 over realm|method|intent|request|expires|digest[|header]|opaque, base64url.
-spec challenge_id(map(), binary()) -> binary().
challenge_id(P, Secret) ->
    G = fun(K) -> maps:get(K, P, <<>>) end,
    Slots = [G(<<"realm">>), G(<<"method">>), G(<<"intent">>), G(<<"request">>), G(<<"expires">>), G(<<"digest">>)]
            ++ [H || H <- [maps:get(<<"header">>, P, undefined)], H =/= undefined]
            ++ [G(<<"opaque">>)],
    commerce_b64:url(crypto:mac(hmac, sha256, Secret, lists:join(<<"|">>, Slots))).

header_value(P) ->
    Order = [<<"id">>, <<"realm">>, <<"method">>, <<"intent">>, <<"header">>, <<"expires">>, <<"digest">>,
             <<"opaque">>, <<"description">>, <<"request">>],
    iolist_to_binary([<<"Payment ">>, lists:join(<<", ">>, [[K, <<"=">>, quote(V)] || K <- Order,
                                                                                    {ok, V} <- [maps:find(K, P)]])]).

quote(V) -> [$", binary:replace(binary:replace(V, <<"\\">>, <<"\\\\">>, [global]), <<"\"">>, <<"\\\"">>, [global]), $"].

%% For a sales desk: the credential checked (the binding, not expired, for
%% this quote, the method's own checks) before stock is held; settled while it
%% is. Req: #{secret, quote (or request: the charge request expected), now?}.
%% The receipt is the Payment-Receipt object.
-spec steps(map(), map()) -> #{check := fun(), pay := fun()}.
steps(Cred, Req) ->
    #{check => fun() -> check(Cred, Req) end,
      pay => fun(_Reservation) ->
                 case check(Cred, Req) of
                     ok -> settle(Cred);
                     E -> E
                 end
             end}.

check(#{<<"challenge">> := C, <<"payload">> := Pl}, #{secret := Secret} = Req) ->
    try
        Id = maps:get(<<"id">>, C, <<>>),
        Id =/= <<>> andalso challenge_id(C, Secret) =:= Id orelse throw(<<"invalid-challenge">>),
        Now = maps:get(now, Req, erlang:system_time(second)),
        case maps:get(<<"expires">>, C, undefined) of
            undefined -> ok;
            Exp -> calendar:rfc3339_to_system_time(binary_to_list(Exp)) > Now orelse throw(<<"payment-expired">>)
        end,
        Request = json:decode(commerce_b64:unurl(maps:get(<<"request">>, C))),
        case maps:get(request, Req, undefined) of
            undefined -> ok;
            Expected -> commerce_jcs:encode(Expected) =:= commerce_jcs:encode(Request) orelse throw(<<"payment-insufficient">>)
        end,
        case commerce_rails:backend() of
            {module, M} ->
                case M:verify(mpp, #{challenge => C, payload => Pl}, Request) of
                    ok -> ok;
                    {error, Why} -> throw(Why)
                end;
            _ -> method_check(maps:get(<<"method">>, C), C, Request, Pl)
        end
    catch
        throw:Code -> {error, Code};
        _:_ -> {error, <<"malformed-credential">>}
    end;
check(_, _) -> {error, <<"malformed-credential">>}.

method_check(<<"evm">>, C, R, #{<<"type">> := <<"authorization">>} = Pl) ->
    Nonce = challenge_nonce(maps:get(<<"id">>, C), maps:get(<<"realm">>, C)),
    string:lowercase(maps:get(<<"nonce">>, Pl, <<>>)) =:= Nonce orelse throw(<<"verification-failed">>),
    Checked = case commerce_rails:backend() of
        %% a facilitator checks it as the x402 transfer it is
        {http, _} ->
            {P, Req} = as_x402(R, Pl),
            case commerce_x402:verify(P, Req) of
                #{<<"isValid">> := true, <<"payer">> := Payer} -> {ok, Payer};
                #{<<"isValid">> := true} -> {ok, maps:get(<<"from">>, Pl)};
                V -> {error, maps:get(<<"invalidReason">>, V, <<"unexpected_verify_error">>)}
            end;
        _ -> commerce_ledger:verify_transfer(evm_transfer(R, Pl), #{})
    end,
    case Checked of
        {ok, _} -> ok;
        %% the spec's name, and a facilitator's (x402.org: the token contract refused for the balance)
        {error, Short} when Short =:= <<"insufficient_funds">>; Short =:= <<"invalid_exact_evm_insufficient_balance">> ->
            throw(<<"payment-insufficient">>);
        {error, _} -> throw(<<"verification-failed">>)
    end;
method_check(<<"stripe">>, _C, R, #{<<"spt">> := Tok}) ->
    case commerce_ledger:verify_token(Tok, token_for(R)) of
        ok -> ok;
        {error, _} -> throw(<<"verification-failed">>)
    end;
method_check(<<"evm">>, _, _, _) -> throw(<<"invalid-payload">>);
method_check(<<"stripe">>, _, _, _) -> throw(<<"invalid-payload">>);
method_check(_, _, _, _) -> throw(<<"method-unsupported">>).

settle(#{<<"challenge">> := C, <<"payload">> := Pl}) ->
    R = json:decode(commerce_b64:unurl(maps:get(<<"request">>, C))),
    Method = maps:get(<<"method">>, C),
    Res = case {commerce_rails:backend(), Method} of
        {{module, M}, _} -> M:settle(mpp, #{challenge => C, payload => Pl}, R);
        {{http, _}, <<"evm">>} ->
            {P, Req} = as_x402(R, Pl),
            case commerce_x402:settle(P, Req) of
                #{<<"success">> := true, <<"transaction">> := Tx} -> {ok, Tx};
                %% broadcast but not confirmed, or the answer lost: it may have been paid
                #{<<"errorReason">> := Reason} when Reason =:= <<"settlement_pending">>; Reason =:= <<"settlement_unknown">> -> {unknown, Reason};
                S -> {error, maps:get(<<"errorReason">>, S, <<"unexpected_settle_error">>)}
            end;
        {_, <<"evm">>} ->
            case commerce_ledger:settle_transfer(evm_transfer(R, Pl), #{}) of
                {ok, #{transaction := Tx}} -> {ok, Tx};
                E -> E
            end;
        {_, <<"stripe">>} ->
            case commerce_ledger:capture_token(maps:get(<<"spt">>, Pl), token_for(R)) of
                {ok, #{charge := Ch}} -> {ok, Ch};
                E -> E
            end
    end,
    case Res of
        {ok, Ref} -> {ok, receipt(Method, Ref)};
        {unknown, Why} -> {unknown, Why};
        {error, Why} -> {error, Why}
    end.

evm_transfer(#{<<"currency">> := Asset, <<"recipient">> := To, <<"amount">> := A,
               <<"methodDetails">> := #{<<"chainId">> := Chain}}, Pl) ->
    #{network => <<"eip155:", (integer_to_binary(Chain))/binary>>, asset => Asset, pay_to => To, amount => A,
      authorization => maps:with([<<"from">>, <<"to">>, <<"value">>, <<"validAfter">>, <<"validBefore">>, <<"nonce">>], Pl),
      signature => maps:get(<<"signature">>, Pl)}.

%% The EIP-3009 authorization of an evm credential is an x402 "exact" payment:
%% a facilitator verifies and settles it as one (it pays the gas).
as_x402(#{<<"currency">> := Asset, <<"recipient">> := To, <<"amount">> := A,
          <<"methodDetails">> := #{<<"chainId">> := Chain}}, Pl) ->
    Network = <<"eip155:", (integer_to_binary(Chain))/binary>>,
    #{name := N, version := V} = case commerce_ledger:asset_domain(Network, Asset) of
        {ok, D} -> D;
        error -> #{name => <<"USDC">>, version => <<"2">>}
    end,
    Req = #{<<"scheme">> => <<"exact">>, <<"network">> => Network, <<"amount">> => A, <<"asset">> => Asset,
            <<"payTo">> => To, <<"maxTimeoutSeconds">> => 300, <<"extra">> => #{<<"name">> => N, <<"version">> => V}},
    Auth = maps:with([<<"from">>, <<"to">>, <<"value">>, <<"validAfter">>, <<"validBefore">>, <<"nonce">>], Pl),
    {#{<<"x402Version">> => 2, <<"accepted">> => Req,
       <<"payload">> => #{<<"signature">> => maps:get(<<"signature">>, Pl), <<"authorization">> => Auth}}, Req}.

token_for(#{<<"amount">> := A, <<"currency">> := C} = R) ->
    #{amount => binary_to_integer(A), currency => string:lowercase(C),
      merchant => maps:get(<<"networkId">>, maps:get(<<"methodDetails">>, R, #{}), any)}.

%% keccak256(abi.encodePacked(id, realm)): the EIP-3009 nonce binding a transfer to its challenge.
-spec challenge_nonce(binary(), binary()) -> binary().
challenge_nonce(Id, Realm) -> commerce_keccak:hex([Id, Realm]).

%% #{status => success, method, timestamp, reference}; its header value is
%% base64url(JCS) of it (credential_header/1 for the other direction).
-spec receipt(binary(), binary()) -> map().
receipt(Method, Ref) ->
    #{<<"status">> => <<"success">>, <<"method">> => Method, <<"reference">> => Ref,
      <<"timestamp">> => list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}]))}.

%% A seller's whole endpoint: POST {"sku", "qty"} sold through Shop: a 402
%% with a challenge per method (Opts methods, default [Opts method]), or the
%% sale with its Payment-Receipt. The order id is the challenge's, so one
%% challenge pays one order. Opts: as challenge/2, and secret.
-spec sell(map(), commerce_shop:shop(), map()) -> {integer(), map(), map()}.
sell(#{body := Body} = R, Shop, Opts0) ->
    Opts = opts(Opts0),
    case catch commerce_http:json_body(Body) of
        #{<<"sku">> := Sku} = B when is_binary(Sku) ->
            Qty = case maps:get(<<"qty">>, B, 1) of Q when is_integer(Q), Q > 0, Q =< 10_000 -> Q; _ -> 1 end,
            case commerce_shop:quote(Shop, Sku, Qty) of
                {ok, Q0} ->
                    Quote = Q0#{product => Sku, qty => Qty},
                    %% evm only for what the stablecoin can pay (commerce_x402:payable/2: its currency, its precision)
                    Methods = [M || M <- maps:get(methods, Opts, [maps:get(method, Opts)]),
                                    M =/= <<"evm">> orelse element(1, commerce_x402:payable(Quote, #{})) =:= ok],
                    %% a session too (a payment channel), where the escrow is: the local ledger only
                    Session = maps:get(sessions, Opts, false) andalso lists:member(<<"evm">>, Methods)
                              andalso commerce_rails:backend() =:= local,
                    Ask = fun(Code, Detail) ->
                        {S, Prob} = problem(Code, Detail),
                        H = iolist_to_binary(lists:join(<<", ">>, [maps:get(header, challenge(Quote, Opts#{method => M})) || M <- Methods]
                                                                  ++ [maps:get(header, commerce_mpp_session:challenge(Quote, Opts)) || Session])),
                        {S, #{<<"www-authenticate">> => H, <<"cache-control">> => <<"no-store">>}, Prob}
                    end,
                    Auth = case commerce_http:header(<<"payment-authorization">>, R) of
                        undefined -> commerce_http:header(<<"authorization">>, R);
                        PA -> PA
                    end,
                    case Auth of
                        _ when Methods =:= [] -> {409, #{}, #{<<"error">> => <<"no payment method here can pay this product">>}};
                        undefined -> Ask(<<"payment-required">>, <<"this resource needs a payment">>);
                        _ ->
                            case parse_credential(Auth) of
                                {ok, #{<<"challenge">> := #{<<"intent">> := <<"session">>}} = Cred} when Session ->
                                    commerce_mpp_session:handle(Cred, Shop, Quote, Opts);
                                {ok, #{<<"challenge">> := #{<<"method">> := M} = C} = Cred} ->
                                    Expected = offer(Quote, Opts#{method => M}),
                                    Order = #{order => <<"mpp-", (maps:get(<<"id">>, C, <<>>))/binary>>, product => Sku, qty => Qty,
                                              price => maps:get(price, Quote), buyer => maps:get(<<"source">>, Cred, <<"mpp">>)},
                                    case lists:member(M, Methods) andalso
                                         commerce_shop:buy(Shop, Order, steps(Cred, #{secret => maps:get(secret, Opts), request => Expected})) of
                                        false -> Ask(<<"method-unsupported">>, <<"not a method offered here">>);
                                        {ok, Sale} ->
                                            {200, #{<<"payment-receipt">> => commerce_b64:url(commerce_jcs:encode(maps:get(receipt, Sale, #{})))},
                                             #{<<"order">> => maps:get(order, Order), <<"product">> => Sku, <<"qty">> => Qty}};
                                        {busy, Ms} -> {503, #{<<"retry-after">> => integer_to_binary(max(1, Ms div 1000))}, #{<<"error">> => <<"busy">>}};
                                        %% it may have been paid: no new challenge (the buyer would pay again)
                                        {error, {payment_outcome_unknown, _}} ->
                                            {504, #{}, #{<<"error">> => <<"payment_outcome_unknown">>, <<"order">> => maps:get(order, Order)}};
                                        {error, {_, Code}} when is_binary(Code) -> Ask(Code, <<"payment not accepted">>);
                                        {error, sold_out} -> {409, #{}, #{<<"error">> => <<"sold_out">>}};
                                        {error, _} -> Ask(<<"verification-failed">>, <<"payment not accepted">>)
                                    end;
                                _ -> Ask(<<"malformed-credential">>, <<"the credential could not be read">>)
                            end
                    end;
                _ -> {404, #{}, #{<<"error">> => <<"unknown product">>}}
            end;
        _ -> {400, #{}, #{<<"error">> => <<"a JSON body {\"sku\", \"qty\"} is needed">>}}
    end.

%% A Problem Details error: {Status, Body}.
-spec problem(binary(), binary()) -> {integer(), map()}.
problem(Code, Detail) ->
    Status = case Code of
        <<"method-unsupported">> -> 400;
        <<"bad-request">> -> 400;
        <<"internal-payment-error">> -> 500;
        _ -> 402
    end,
    {Status, #{<<"type">> => <<?PROBLEMS/binary, Code/binary>>, <<"title">> => title(Code), <<"status">> => Status,
               <<"detail">> => Detail}}.

title(C) -> iolist_to_binary(lists:join(<<" ">>, [string:titlecase(W) || W <- binary:split(C, <<"-">>, [global])])).

%% The Authorization (or Payment-Authorization) header's credential.
-spec parse_credential(binary()) -> {ok, map()} | {error, binary()}.
parse_credential(<<"Payment ", B64/binary>>) ->
    try {ok, json:decode(commerce_b64:unurl(string:trim(B64)))} catch _:_ -> {error, <<"malformed-credential">>} end;
parse_credential(_) -> {error, <<"malformed-credential">>}.

-spec credential_header(map()) -> binary().
credential_header(Cred) -> <<"Payment ", (commerce_b64:url(json:encode(Cred)))/binary>>.

%% Every Payment challenge in a WWW-Authenticate value (several may be offered).
-spec parse_challenges(binary()) -> [map()].
parse_challenges(V) ->
    Parts = re:split(V, <<"(?:^|,)\\s*Payment\\s+">>, [{return, binary}, trim]),
    [params(P) || P <- Parts, P =/= <<>>].

params(B) ->
    case re:run(B, <<"([A-Za-z0-9_-]+)\\s*=\\s*(?:\"((?:[^\"\\\\]|\\\\.)*)\"|([^\\s,]+))">>,
                [global, {capture, all_but_first, binary}]) of
        {match, Ms} -> maps:from_list([{K, unq(case M of [K, Q] -> Q; [K, <<>>, T] -> T end)} || [K | _] = M <- Ms]);
        nomatch -> #{}
    end.

unq(V) -> re:replace(V, <<"\\\\(.)">>, <<"\\1">>, [global, {return, binary}]).

%% -- buyer -------------------------------------------------------------------------------------

%% Make a request, paying when asked to. Opts: signer, account (evm), max_amount
%% (base units, required), in the units of the challenge it pays: with
%% several methods on offer, name the one in the currency approved (methods),
%% or a cheaper-looking challenge in another currency may be chosen; methods ([<<"evm">>, <<"stripe">>]: preferred first),
%% approve (fun(ChargeRequest) -> ok | {error, _}), headers, timeout.
%% -> {ok, Status, Body, Receipt | none} | {error, Why}
-spec pay(atom(), string(), none | {json, term()}, map()) -> {ok, integer(), term(), map() | none} | {error, term()}.
pay(Method, Url, Body, Opts) ->
    Headers = maps:get(headers, Opts, []),
    T = maps:get(timeout, Opts, 60_000),
    case commerce_http:call(Method, Url, Headers, Body, T) of
        {ok, 402, H, B} ->
            Challenges = parse_challenges(maps:get(<<"www-authenticate">>, H, <<>>)),
            case pick(Challenges, Opts) of
                {ok, C, Request} ->
                    case credential(C, Request, Opts) of
                        {ok, Cred} ->
                            Field = case maps:get(<<"header">>, C, undefined) of
                                <<"Payment-Authorization">> -> "payment-authorization";
                                _ -> "authorization"
                            end,
                            case commerce_http:call(Method, Url, [{Field, binary_to_list(credential_header(Cred))} | Headers],
                                                    Body, T) of
                                {ok, S, H2, B2} when S >= 200, S < 300 ->
                                    R = case maps:find(<<"payment-receipt">>, H2) of
                                        {ok, V} -> json:decode(commerce_b64:unurl(V));
                                        error -> none
                                    end,
                                    {ok, S, commerce_http:json_body(B2), R};
                                {ok, S, _, B2} when S >= 500 -> {error, {outcome_unknown, {http, S, commerce_http:json_body(B2)}}};
                                {ok, S, _, B2} -> {error, {payment_refused, S, commerce_http:json_body(B2)}};
                                %% the credential was sent and its answer lost: it may have been taken
                                {error, Why} -> {error, {outcome_unknown, Why}}
                            end;
                        E -> E
                    end;
                E -> _ = B, E
            end;
        {ok, S, _, B} -> {ok, S, commerce_http:json_body(B), none};
        E -> E
    end.

pick(Challenges, Opts) ->
    Methods = maps:get(methods, Opts, [<<"evm">>, <<"stripe">>]),
    Max = maps:get(max_amount, Opts),
    Now = erlang:system_time(second),
    Ok = [{C, R} || M <- Methods, #{<<"method">> := CM, <<"intent">> := <<"charge">>, <<"request">> := Rq} = C <- Challenges,
                    CM =:= M,
                    maps:get(<<"header">>, C, <<"Payment-Authorization">>) =:= <<"Payment-Authorization">>,
                    R <- [catch json:decode(commerce_b64:unurl(Rq))], is_map(R),
                    binary_to_integer(maps:get(<<"amount">>, R, <<"0">>)) =< Max,
                    case maps:get(<<"expires">>, C, undefined) of
                        undefined -> true;
                        E -> calendar:rfc3339_to_system_time(binary_to_list(E)) > Now
                    end,
                    evm_network_ok(CM, R)],
    case Ok of
        [] -> {error, {no_acceptable_challenge, [maps:with([<<"method">>, <<"intent">>], C) || C <- Challenges]}};
        [{C, R} | _] ->
            case (maps:get(approve, Opts, fun(_) -> ok end))(R) of
                ok -> {ok, C, R};
                E -> E
            end
    end.

evm_network_ok(<<"evm">>, #{<<"methodDetails">> := #{<<"chainId">> := C}}) ->
    lists:member(<<"eip155:", (integer_to_binary(C))/binary>>, commerce_rails:networks());
evm_network_ok(<<"evm">>, _) -> false;
evm_network_ok(_, _) -> true.

credential(C, R, Opts) ->
    Echo = maps:with([<<"id">>, <<"realm">>, <<"method">>, <<"intent">>, <<"request">>, <<"description">>, <<"opaque">>,
                      <<"digest">>, <<"expires">>, <<"header">>], C),
    case maps:get(<<"method">>, C) of
        <<"evm">> ->
            #{<<"currency">> := Asset, <<"recipient">> := To, <<"amount">> := A,
              <<"methodDetails">> := #{<<"chainId">> := Chain}} = R,
            Account = maps:get(account, Opts),
            ValidBefore = case maps:get(<<"expires">>, C, undefined) of
                undefined -> erlang:system_time(second) + 300;
                Exp -> calendar:rfc3339_to_system_time(binary_to_list(Exp))
            end,
            Auth = #{<<"from">> => Account, <<"to">> => To, <<"value">> => A, <<"validAfter">> => <<"0">>,
                     <<"validBefore">> => integer_to_binary(ValidBefore),
                     <<"nonce">> => challenge_nonce(maps:get(<<"id">>, C), maps:get(<<"realm">>, C))},
            Network = <<"eip155:", (integer_to_binary(Chain))/binary>>,
            Domain = case commerce_ledger:asset_domain(Network, Asset) of
                {ok, D} -> D;
                error -> #{name => <<"USDC">>, version => <<"2">>, chainId => Chain, verifyingContract => Asset}
            end,
            case commerce_signer:sign_typed_data(maps:get(signer, Opts), commerce_eip712:transfer_typed_data(Domain, Auth),
                                                 Account) of
                {ok, Sig} ->
                    {ok, #{<<"challenge">> => Echo, <<"payload">> => Auth#{<<"type">> => <<"authorization">>, <<"signature">> => Sig},
                           <<"source">> => <<"did:pkh:", Network/binary, ":", Account/binary>>}};
                E -> E
            end;
        <<"stripe">> ->
            #{<<"amount">> := A, <<"currency">> := Cur} = R,
            Merchant = maps:get(<<"networkId">>, maps:get(<<"methodDetails">>, R, #{}), any),
            case commerce_signer:payment_token(maps:get(signer, Opts),
                                               #{<<"provider">> => <<"stripe">>, <<"amount">> => binary_to_integer(A),
                                                 <<"currency">> => Cur, <<"merchant">> => Merchant,
                                                 <<"expires_at">> => erlang:system_time(second) + 600}) of
                {ok, #{<<"token">> := Tok}} -> {ok, #{<<"challenge">> => Echo, <<"payload">> => #{<<"spt">> => Tok}}};
                E -> E
            end
    end.

opts(Opts) ->
    Env = case application:get_env(commerce, mpp) of {ok, M} when is_map(M) -> M; _ -> #{} end,
    maps:merge(maps:merge(#{method => <<"evm">>, expires_s => 300, chain_id => 84532,
                            asset => <<"0x036CbD53842c5426634e7929541eC2318f3dCF7e">>, network_id => <<"profile_test">>,
                            realm => <<"eagent">>}, Env), Opts).
