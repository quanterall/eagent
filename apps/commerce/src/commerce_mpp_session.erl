%% commerce_mpp_session.erl — MPP's "session" intent with the "evm" method
%% (draft-evm-session-00): a payment channel. The buyer deposits once into an
%% escrow, then pays each request with a voucher, an EIP-712 signature over
%% the channel's cumulative amount; the seller closes it with the last one and
%% is paid that much, the buyer gets the rest back. Many small payments, one
%% settlement.
%%
%% Here the escrow is commerce_ledger (the simulated test network): a real
%% chain needs an escrow contract and a key that pays its gas, and eagent
%% holds no key. Opening uses the "authorization" credential (an EIP-3009
%% deposit the escrow pulls, its nonce bound to the channel's parameters).
%% Not here: topUp, the "hash" and "permit2" opens, a forced close.
%%
%% Seller: challenge/2 (the 402's session challenge for a product's unit
%% price), handle/4 (a credential: open, voucher or close, for a request of
%% Qty units). Buyer: open/4, next/4, close/2.
-module(commerce_mpp_session).
-export([challenge/2, handle/4, open/4, next/4, close/2]).

-define(ZERO, <<"0x0000000000000000000000000000000000000000">>).

%% -- seller ---------------------------------------------------------------------------------

%% The session challenge for Quote's unit price, in the stablecoin's units.
%% Opts: as commerce_mpp:challenge/2 (realm, secret, pay_to, asset, chain_id).
-spec challenge(map(), map()) -> #{params := map(), header := binary()}.
challenge(#{price := Price} = Quote, Opts) ->
    {ok, Unit} = commerce_x402:payable(Quote#{total => Price}, #{}),
    Request = #{<<"amount">> => integer_to_binary(Unit), <<"unitType">> => <<"unit">>,
                <<"suggestedDeposit">> => integer_to_binary(Unit * maps:get(suggested_units, Opts, 20)),
                <<"currency">> => maps:get(asset, Opts), <<"recipient">> => maps:get(pay_to, Opts),
                <<"methodDetails">> => #{<<"chainId">> => maps:get(chain_id, Opts),
                                         <<"escrowContract">> => commerce_ledger:escrow_address(),
                                         <<"feePayer">> => true, <<"credentialTypes">> => [<<"authorization">>]}},
    Expires = list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second) + maps:get(expires_s, Opts, 300),
                                                             [{offset, "Z"}])),
    P0 = #{<<"realm">> => maps:get(realm, Opts), <<"method">> => <<"evm">>, <<"intent">> => <<"session">>,
           <<"request">> => commerce_b64:url(commerce_jcs:encode(Request)), <<"expires">> => Expires},
    P = P0#{<<"id">> => commerce_mpp:challenge_id(P0, maps:get(secret, Opts))},
    #{params => P, header => header(P)}.

header(P) ->
    iolist_to_binary([<<"Payment ">>, lists:join(<<", ">>, [[K, <<"=\"">>, maps:get(K, P), <<"\"">>]
                                                           || K <- [<<"id">>, <<"realm">>, <<"method">>, <<"intent">>,
                                                                    <<"expires">>, <<"request">>]])]).

%% A session credential for a request of Qty units of Quote's product, sold
%% through Shop. Open and voucher: the voucher must add at least the request's
%% price to what was accepted before; the sale is recorded then, and its money
%% moves at close. Close: the channel closed with the last voucher (no sale).
%% -> {Status, Headers, Body}
-spec handle(map(), commerce_shop:shop(), map(), map()) -> {integer(), map(), map()}.
handle(#{<<"challenge">> := C, <<"payload">> := Pl} = Cred, Shop, #{price := Price, qty := Qty, product := Sku} = Quote, Opts) ->
    try
        Id = maps:get(<<"id">>, C, <<>>),
        Id =/= <<>> andalso commerce_mpp:challenge_id(maps:remove(<<"id">>, C), maps:get(secret, Opts)) =:= Id
            orelse throw({402, <<"invalid-challenge">>}),
        maps:get(<<"intent">>, C) =:= <<"session">> orelse throw({402, <<"invalid-challenge">>}),
        case maps:get(<<"expires">>, C, undefined) of
            undefined -> ok;
            Exp -> calendar:rfc3339_to_system_time(binary_to_list(Exp)) > erlang:system_time(second)
                       orelse throw({402, <<"payment-expired">>})
        end,
        Request = json:decode(commerce_b64:unurl(maps:get(<<"request">>, C))),
        {ok, Unit} = commerce_x402:payable(Quote#{total => Price}, #{}),
        %% the price bound to the challenge is today's, and the payee is this seller
        binary_to_integer(maps:get(<<"amount">>, Request)) =:= Unit orelse throw({402, <<"verification-failed">>}),
        string:lowercase(maps:get(<<"recipient">>, Request)) =:= string:lowercase(maps:get(pay_to, Opts))
            orelse throw({402, <<"verification-failed">>}),
        Channel = string:lowercase(maps:get(<<"channelId">>, Pl)),
        Cum = binary_to_integer(maps:get(<<"cumulativeAmount">>, Pl)),
        case maps:get(<<"action">>, Pl) of
            <<"close">> -> close_channel(Channel, Cum, maps:get(<<"signature">>, Pl));
            Action when Action =:= <<"open">>; Action =:= <<"voucher">> ->
                Sig = case Action of
                    <<"open">> -> opened(Channel, Pl, Request, Cred), maps:get(<<"voucherSignature">>, Pl);
                    <<"voucher">> -> maps:get(<<"signature">>, Pl)
                end,
                Cost = Unit * Qty,
                Order = #{order => <<"mpp-session-", Channel/binary, "-", (integer_to_binary(Cum))/binary>>,
                          product => Sku, qty => Qty, price => Price, buyer => payer(Channel)},
                Steps = #{check => fun() -> commerce_ledger:check_voucher(Channel, Cum, Sig) end,
                          pay => fun(_) -> accept(Channel, Cum, Cost) end},
                case commerce_shop:buy(Shop, Order, Steps) of
                    {ok, Sale} ->
                        {200, #{<<"payment-receipt">> => commerce_b64:url(commerce_jcs:encode(maps:get(receipt, Sale, #{})))},
                         #{<<"order">> => maps:get(order, Order), <<"product">> => Sku, <<"qty">> => Qty, <<"channel">> => Channel}};
                    {busy, Ms} -> {503, #{<<"retry-after">> => integer_to_binary(max(1, Ms div 1000))}, #{<<"error">> => <<"busy">>}};
                    {error, sold_out} -> {409, #{}, #{<<"error">> => <<"sold_out">>}};
                    {error, Why} -> throw({402, why(Why)})
                end;
            _ -> throw({400, <<"bad-request">>})
        end
    catch
        throw:{S, Code} -> {Status, Prob} = commerce_mpp:problem(Code, <<"session payment not accepted">>), {max(S, Status), #{}, Prob};
        _:_ -> {Status, Prob} = commerce_mpp:problem(<<"malformed-credential">>, <<"the session credential could not be read">>),
               {Status, #{}, Prob}
    end.

%% open: the deposit into the escrow, on the challenge's network and token, to this payee
opened(Channel, #{<<"type">> := <<"authorization">>, <<"authorization">> := Au, <<"signature">> := Sig, <<"salt">> := Salt} = Pl,
       #{<<"currency">> := Asset, <<"recipient">> := Payee, <<"methodDetails">> := #{<<"chainId">> := Chain}}, _Cred) ->
    case commerce_ledger:open_channel(#{network => <<"eip155:", (integer_to_binary(Chain))/binary>>, asset => Asset,
                                        payee => Payee, salt => Salt, authorized_signer => maps:get(<<"authorizedSigner">>, Pl, ?ZERO),
                                        authorization => Au, signature => Sig}) of
        {ok, #{channel := Channel}} ->
            ok = commerce_sessions:put(key(Channel), #{accepted => 0}),
            ok;
        {ok, _} -> throw({402, <<"verification-failed">>});
        {error, _} -> throw({402, <<"verification-failed">>})
    end;
opened(_, _, _, _) -> throw({402, <<"method-unsupported">>}).

%% the voucher pays for this request: at least Cost above what was accepted before
accept(Channel, Cum, Cost) ->
    case commerce_sessions:update(key(Channel), fun(#{accepted := A} = St) when Cum - A >= Cost ->
                                                         {ok, St#{accepted => Cum}};
                                                    (#{accepted := A}) when Cum =< A -> {{error, <<"voucher-replayed">>}, unchanged};
                                                    (_) -> {{error, <<"payment-insufficient">>}, unchanged}
                                                 end) of
        ok -> {ok, commerce_mpp:receipt(<<"evm">>, Channel)};
        {error, not_found} -> {error, <<"channel-not-found">>};
        {error, _} = E -> E
    end.

close_channel(Channel, Cum, Sig) ->
    %% never closed for less than the vouchers already accepted for sales
    Accepted = case commerce_sessions:get(key(Channel)) of {ok, #{accepted := A}} -> A; error -> throw({402, <<"channel-not-found">>}) end,
    Cum >= Accepted orelse throw({402, <<"payment-insufficient">>}),
    case commerce_ledger:close_channel(Channel, Cum, Sig) of
        {ok, #{transaction := Tx, paid := Paid, returned := Back}} ->
            {200, #{<<"payment-receipt">> => commerce_b64:url(commerce_jcs:encode(commerce_mpp:receipt(<<"evm">>, Tx)))},
             #{<<"channel">> => Channel, <<"closed">> => true, <<"paid">> => Paid, <<"returned">> => Back, <<"transaction">> => Tx}};
        {error, _} -> throw({402, <<"verification-failed">>})
    end.

payer(Channel) ->
    case commerce_ledger:channel(Channel) of
        {ok, #{payer := P, network := N}} -> <<"did:pkh:", N/binary, ":", P/binary>>;
        error -> <<"mpp-session">>
    end.

key(Channel) -> <<"mpp-session:", Channel/binary>>.

%% a voucher's amount already sold for: the same voucher again
why(already_sold) -> <<"voucher-replayed">>;
why(B) when is_binary(B) -> B;
why({_, B}) when is_binary(B) -> B;
why(_) -> <<"verification-failed">>.

%% -- buyer ----------------------------------------------------------------------------------

%% Opens a channel with Deposit (base units) at the seller's session challenge,
%% paying this first request. Opts: signer, account, deposit, max_amount (the
%% most a deposit may be), headers, timeout.
%% -> {ok, Status, Body, Session} | {error, Why}
-spec open(atom(), string(), {json, map()}, map()) -> {ok, integer(), term(), map()} | {error, term()}.
open(Method, Url, Body, Opts) ->
    Deposit = maps:get(deposit, Opts),
    Deposit =< maps:get(max_amount, Opts) orelse error({over_limit, Deposit}),
    with_challenge(Method, Url, Body, Opts, fun(C, R, Cost) ->
        #{<<"currency">> := Asset, <<"recipient">> := Payee,
          <<"methodDetails">> := #{<<"chainId">> := Chain, <<"escrowContract">> := Escrow}} = R,
        lists:member(<<"eip155:", (integer_to_binary(Chain))/binary>>, commerce_rails:networks()) orelse throw({error, not_a_test_network}),
        Cost =< Deposit orelse throw({error, {deposit_too_small, Cost}}),
        Account = maps:get(account, Opts),
        Salt = <<"0x", (binary:encode_hex(crypto:strong_rand_bytes(32), lowercase))/binary>>,
        W = fun(<<"0x", H/binary>>) -> <<0:96, (binary:decode_hex(H))/binary>> end,
        Nonce = commerce_keccak:hex([W(Account), W(Payee), W(Asset), binary:decode_hex(binary:part(Salt, 2, 64)), W(?ZERO)]),
        Channel = commerce_keccak:hex([W(string:lowercase(Account)), W(string:lowercase(Payee)), W(string:lowercase(Asset)),
                                       binary:decode_hex(binary:part(Salt, 2, 64)), W(?ZERO), W(string:lowercase(Escrow)), <<Chain:256>>]),
        Auth = #{<<"from">> => Account, <<"to">> => Escrow, <<"value">> => integer_to_binary(Deposit), <<"validAfter">> => <<"0">>,
                 <<"validBefore">> => integer_to_binary(erlang:system_time(second) + 600), <<"nonce">> => Nonce},
        Network = <<"eip155:", (integer_to_binary(Chain))/binary>>,
        Domain = case commerce_ledger:asset_domain(Network, Asset) of
            {ok, D} -> D;
            error -> #{name => <<"USDC">>, version => <<"2">>, chainId => Chain, verifyingContract => Asset}
        end,
        {ok, DepSig} = sign(Opts, commerce_eip712:transfer_typed_data(Domain, Auth)),
        {ok, VSig} = sign(Opts, commerce_eip712:voucher_typed_data(Chain, Escrow, Channel, Cost)),
        Session = #{url => Url, channel => Channel, cumulative => Cost, chain => Chain, escrow => Escrow, deposit => Deposit,
                    body => Body},
        {#{<<"challenge">> => C, <<"payload">> => #{<<"action">> => <<"open">>, <<"type">> => <<"authorization">>,
                                                    <<"channelId">> => Channel, <<"authorization">> => Auth, <<"signature">> => DepSig,
                                                    <<"cumulativeAmount">> => integer_to_binary(Cost), <<"voucherSignature">> => VSig,
                                                    <<"salt">> => Salt}}, Session}
    end).

%% The next request in the session: a voucher for what it costs more.
-spec next(map(), atom(), {json, map()}, map()) -> {ok, integer(), term(), map()} | {error, term()}.
next(#{url := Url, channel := Channel, cumulative := Cum0, chain := Chain, escrow := Escrow, deposit := D} = S, Method, Body, Opts) ->
    with_challenge(Method, Url, Body, Opts, fun(C, _R, Cost) ->
        Cum = Cum0 + Cost,
        Cum =< D orelse throw({error, {deposit_used, Cum0}}),
        {ok, Sig} = sign(Opts, commerce_eip712:voucher_typed_data(Chain, Escrow, Channel, Cum)),
        {#{<<"challenge">> => C, <<"payload">> => #{<<"action">> => <<"voucher">>, <<"channelId">> => Channel,
                                                    <<"cumulativeAmount">> => integer_to_binary(Cum), <<"signature">> => Sig}},
         S#{cumulative => Cum}}
    end).

%% Closes the channel: the seller is paid what the vouchers say, the rest comes back.
-spec close(map(), map()) -> {ok, map()} | {error, term()}.
close(#{url := Url, channel := Channel, cumulative := Cum, chain := Chain, escrow := Escrow, body := Body}, Opts) ->
    %% a close needs a challenge too: the session's request asks for one
    with_challenge(post, Url, Body, Opts#{close => true}, fun(C, _R, _Cost) ->
        {ok, Sig} = sign(Opts, commerce_eip712:voucher_typed_data(Chain, Escrow, Channel, Cum)),
        {#{<<"challenge">> => C, <<"payload">> => #{<<"action">> => <<"close">>, <<"channelId">> => Channel,
                                                    <<"cumulativeAmount">> => integer_to_binary(Cum), <<"signature">> => Sig}},
         closed}
    end).

sign(#{signer := Signer, account := Account}, TD) -> commerce_signer:sign_typed_data(Signer, TD, Account).

%% the seller's session challenge for this request, the credential Make builds, sent
with_challenge(Method, Url, Body, Opts, Make) ->
    Headers = maps:get(headers, Opts, []),
    T = maps:get(timeout, Opts, 60_000),
    try
        case commerce_http:call(Method, Url, Headers, Body, T) of
            {ok, 402, H, _} ->
                Cs = [C || #{<<"intent">> := <<"session">>, <<"method">> := <<"evm">>} = C
                               <- commerce_mpp:parse_challenges(maps:get(<<"www-authenticate">>, H, <<>>))],
                case Cs of
                    [] -> {error, no_session_offered};
                    [C | _] ->
                        R = json:decode(commerce_b64:unurl(maps:get(<<"request">>, C))),
                        Units = case Body of {json, #{<<"qty">> := Q}} when is_integer(Q) -> Q; _ -> 1 end,
                        Cost = case maps:get(close, Opts, false) of true -> 0; false -> binary_to_integer(maps:get(<<"amount">>, R)) * Units end,
                        {Cred, S1} = Make(C, R, Cost),
                        case commerce_http:call(Method, Url, [{"authorization", binary_to_list(commerce_mpp:credential_header(Cred))} | Headers],
                                                Body, T) of
                            {ok, St, _, B2} when St >= 200, St < 300, S1 =:= closed -> {ok, commerce_http:json_body(B2)};
                            {ok, St, _, B2} when St >= 200, St < 300 -> {ok, St, commerce_http:json_body(B2), S1};
                            {ok, St, _, B2} when St >= 500 -> {error, {outcome_unknown, {http, St, commerce_http:json_body(B2)}}};
                            {ok, St, _, B2} -> {error, {payment_refused, St, commerce_http:json_body(B2)}};
                            {error, Why} -> {error, {outcome_unknown, Why}}
                        end
                end;
            {ok, St, _, B} -> {error, {http, St, commerce_http:json_body(B)}};
            E -> E
        end
    catch throw:{error, _} = Err -> Err
    end.
