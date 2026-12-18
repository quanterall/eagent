%% commerce_ap2.erl — the Agent Payments Protocol v0.2 (google-agentic-commerce/AP2):
%% Checkout and Payment Mandates as SD-JWT chains (commerce_sdjwt), their
%% constraints, and the receipts.
%%
%% As the merchant (eSE, an eagent seller):
%%   offer/2                the checkout for a quote; checkout_jwt/3 signs it (the merchant's signer)
%%   verify_checkout/3      a closed Checkout Mandate (and the open ones before it) for that checkout JWT
%%   verify_payment/2       a closed Payment Mandate: bound to the checkout, for this payee and amount
%%   steps/2                both checked before stock is held, the payment credential captured while it is
%%   receipt/4              a signed Checkout or Payment Receipt
%% As the shopping agent:
%%   open/3                 an open mandate (what a person approved, with constraints, bound to the agent's key)
%%   close/4                its closed mandate for one checkout or payment, signed with the agent's key
%%
%% Verification errors are AP2's: invalid_credential, invalid_mandate,
%% unresolved_constraint.
-module(commerce_ap2).
-export([offer/2, checkout_jwt/3, checkout_hash/1, verify_checkout/3, verify_payment/2, steps/2, receipt/4,
         open/3, close/4, evaluate_line_items/2]).

-define(CHECKOUT, <<"mandate.checkout.1">>).
-define(CHECKOUT_OPEN, <<"mandate.checkout.open.1">>).
-define(PAYMENT, <<"mandate.payment.1">>).
-define(PAYMENT_OPEN, <<"mandate.payment.open.1">>).

%% -- the merchant ---------------------------------------------------------------------------

%% The checkout for a quote (the checkout JWT's payload; with UCP, its Checkout object).
%% Opts: merchant (#{id, name, website}), order_id.
-spec offer(map(), map()) -> map().
offer(#{product := Sku, qty := Qty, price := Price, total := Total} = Q, Opts) ->
    Dec = maps:get(decimals, Q, 2),
    Cur = maps:get(currency, Q, <<"USD">>),
    #{<<"order_id">> => maps:get(order_id, Opts, uuid()),
      <<"merchant">> => maps:get(merchant, Opts),
      <<"line_items">> => [#{<<"id">> => <<"line_1">>,
                             <<"product">> => #{<<"id">> => Sku, <<"title">> => maps:get(name, Q, Sku),
                                                <<"price">> => major(Price, Dec), <<"currency">> => Cur},
                             <<"quantity">> => Qty}],
      <<"total_price">> => major(Total, Dec),
      <<"currency">> => Cur}.

%% The merchant-signed checkout JWT (ES256; ECDSA, as AP2 requires).
-spec checkout_jwt(map(), commerce_signer:signer(), binary()) -> {ok, binary()} | {error, term()}.
checkout_jwt(Checkout, Signer, Kid) ->
    commerce_signer:jwt(Signer, #{<<"typ">> => <<"JWT">>, <<"kid">> => Kid}, Checkout).

-spec checkout_hash(binary()) -> binary().
checkout_hash(CheckoutJwt) -> commerce_b64:url(crypto:hash(sha256, CheckoutJwt)).

%% A Checkout Mandate (a token: the chain) for the checkout JWT this merchant issued.
%% Opts: issuer_key (the first mandate's signer: a JWK or fun(Header, Payload) ->
%% {ok, Jwk} | error, the user's or a trusted agent provider's), merchant
%% (#{id, ...}), aud, nonce, now.
-spec verify_checkout(binary(), binary(), map()) -> {ok, #{closed := map(), open := [map()], reference := binary()}}
                                                   | {error, binary()}.
verify_checkout(Token, CheckoutJwt, Opts) ->
    with_chain(Token, Opts, ?CHECKOUT, ?CHECKOUT_OPEN, fun(Closed, Opens) ->
        maps:get(<<"checkout_jwt">>, Closed, undefined) =:= CheckoutJwt orelse throw(invalid_mandate),
        maps:get(<<"checkout_hash">>, Closed, undefined) =:= checkout_hash(CheckoutJwt) orelse throw(invalid_mandate),
        {ok, _, Checkout} = commerce_jws:decode(CheckoutJwt),
        [constraint(C, Checkout, Opts) || O <- Opens, C <- maps:get(<<"constraints">>, O, [])],
        ok
    end).

%% A Payment Mandate. Opts as verify_checkout/3, and: checkout_hash (the
%% transaction it pays), payee (#{id}), amount (#{amount, currency}),
%% checkout_chain (the sd_hashes of the Checkout Mandate's open mandates, for
%% a payment.reference constraint).
-spec verify_payment(binary(), map()) -> {ok, #{closed := map(), open := [map()], reference := binary()}}
                                         | {error, binary()}.
verify_payment(Token, Opts) ->
    with_chain(Token, Opts, ?PAYMENT, ?PAYMENT_OPEN, fun(Closed, Opens) ->
        [maps:is_key(K, Closed) orelse throw(invalid_mandate)
         || K <- [<<"transaction_id">>, <<"payee">>, <<"payment_amount">>, <<"payment_instrument">>]],
        case maps:get(checkout_hash, Opts, undefined) of
            undefined -> ok;
            H -> maps:get(<<"transaction_id">>, Closed) =:= H orelse throw(invalid_mandate)
        end,
        case maps:get(payee, Opts, undefined) of
            undefined -> ok;
            #{<<"id">> := P} -> maps:get(<<"id">>, maps:get(<<"payee">>, Closed), undefined) =:= P orelse throw(invalid_mandate)
        end,
        case maps:get(amount, Opts, undefined) of
            undefined -> ok;
            #{<<"amount">> := A, <<"currency">> := Cu} ->
                #{<<"amount">> := A2, <<"currency">> := Cu2} = maps:get(<<"payment_amount">>, Closed),
                (A2 =:= A andalso string:uppercase(Cu2) =:= string:uppercase(Cu)) orelse throw(invalid_mandate)
        end,
        [constraint(C, Closed, Opts) || O <- Opens, C <- maps:get(<<"constraints">>, O, [])],
        ok
    end).

with_chain(Token, Opts, ClosedVct, OpenVct, Check) ->
    case commerce_sdjwt:verify(Token, maps:with([issuer_key, now], Opts)) of
        {error, _} -> {error, <<"invalid_credential">>};
        {ok, #{payloads := Ps}} ->
            try
                {Opens, [Closed]} = lists:split(length(Ps) - 1, Ps),
                maps:get(<<"vct">>, Closed, undefined) =:= ClosedVct orelse throw(invalid_mandate),
                [maps:get(<<"vct">>, O, undefined) =:= OpenVct orelse throw(invalid_mandate) || O <- Opens],
                %% the closed mandate keeps what the open ones fixed
                [maps:get(K, Closed, undefined) =:= V orelse throw(invalid_mandate)
                 || O <- Opens, {K, V} <- maps:to_list(maps:without([<<"vct">>, <<"constraints">>, <<"cnf">>, <<"iat">>,
                                                                     <<"exp">>, <<"aud">>, <<"nonce">>], O))],
                [maps:get(K, Closed, undefined) =:= V orelse throw(invalid_mandate)
                 || {K, OK} <- [{<<"aud">>, aud}, {<<"nonce">>, nonce}], V <- [maps:get(OK, Opts, undefined)], V =/= undefined],
                ok = Check(Closed, Opens),
                {Groups, _} = commerce_sdjwt:split(Token),
                {ok, #{closed => Closed, open => Opens, reference => commerce_sdjwt:sd_hash(lists:last(Groups)),
                       open_hashes => [commerce_sdjwt:sd_hash(G) || G <- lists:droplast(Groups)]}}
            catch
                throw:Code -> {error, atom_to_binary(Code)};
                error:{badmatch, _} -> {error, <<"invalid_mandate">>}
            end
    end.

%% -- constraints -------------------------------------------------------------------------

constraint(#{<<"type">> := <<"checkout.allowed_merchants">>, <<"allowed">> := Allowed}, Checkout, _Opts) ->
    M = maps:get(<<"merchant">>, Checkout, #{}),
    Allowed =/= [] andalso lists:any(fun(A) -> maps:get(<<"id">>, A, x) =:= maps:get(<<"id">>, M, y) end, Allowed)
        orelse throw(invalid_mandate);
constraint(#{<<"type">> := <<"checkout.line_items">>, <<"items">> := Items}, Checkout, _Opts) ->
    evaluate_line_items(Items, maps:get(<<"line_items">>, Checkout, [])) orelse throw(invalid_mandate);
constraint(#{<<"type">> := <<"payment.amount_range">>, <<"max">> := Max, <<"currency">> := Cu} = C, Closed, _Opts) ->
    #{<<"amount">> := A, <<"currency">> := Cu2} = maps:get(<<"payment_amount">>, Closed),
    (string:uppercase(Cu) =:= string:uppercase(Cu2) andalso A =< Max andalso A >= maps:get(<<"min">>, C, 0))
        orelse throw(invalid_mandate);
constraint(#{<<"type">> := <<"payment.allowed_payees">>, <<"allowed">> := Allowed}, Closed, _Opts) ->
    P = maps:get(<<"payee">>, Closed),
    lists:any(fun(A) -> maps:get(<<"id">>, A, x) =:= maps:get(<<"id">>, P, y) end, Allowed) orelse throw(invalid_mandate);
constraint(#{<<"type">> := <<"payment.allowed_payment_instruments">>, <<"allowed">> := Allowed}, Closed, _Opts) ->
    I = maps:get(<<"payment_instrument">>, Closed),
    lists:any(fun(A) -> maps:get(<<"id">>, A, x) =:= maps:get(<<"id">>, I, y) end, Allowed) orelse throw(invalid_mandate);
constraint(#{<<"type">> := <<"payment.reference">>, <<"conditional_transaction_id">> := H}, _Closed, Opts) ->
    lists:member(H, maps:get(checkout_chain, Opts, [])) orelse throw(invalid_mandate);
constraint(#{<<"type">> := <<"payment.execution_date">>} = C, _Closed, Opts) ->
    Today = list_to_binary(calendar:system_time_to_rfc3339(maps:get(now, Opts, erlang:system_time(second)),
                                                           [{offset, "Z"}])),
    (maps:get(<<"not_before">>, C, <<>>) =< Today andalso Today =< maps:get(<<"not_after">>, C, <<"9999">>))
        orelse throw(invalid_mandate);
%% budget and recurrence need the history only a credential provider keeps; anything else is unknown
constraint(_, _, _) -> throw(unresolved_constraint).

%% Every constraint item's quantity met by checkout items among its acceptable
%% ones, and every checkout item used: a maximum flow equal to both totals.
-spec evaluate_line_items([map()], [map()]) -> boolean().
evaluate_line_items(Items, LineItems) ->
    Want = [{maps:get(<<"quantity">>, I, 1), [maps:get(<<"id">>, A) || A <- maps:get(<<"acceptable_items">>, I, [])]}
            || I <- Items],
    Have = lists:foldl(fun(L, Acc) ->
                           %% AP2's checkout (product.id) or UCP's (item.id), as AP2's own examples have both
                           Id = case L of
                               #{<<"product">> := #{<<"id">> := P}} -> P;
                               #{<<"item">> := #{<<"id">> := P}} -> P;
                               _ -> maps:get(<<"id">>, L, undefined)
                           end,
                           maps:update_with(Id, fun(Q) -> Q + maps:get(<<"quantity">>, L, 1) end,
                                            maps:get(<<"quantity">>, L, 1), Acc)
                       end, #{}, LineItems),
    TotalWant = lists:sum([Q || {Q, _} <- Want]),
    TotalHave = lists:sum(maps:values(Have)),
    TotalWant =:= TotalHave andalso max_flow(Want, Have) =:= TotalWant.

%% unit augmenting paths: the graphs are a cart's size
max_flow(Want, Have) ->
    Ws = lists:zip(lists:seq(1, length(Want)), Want),
    augment(Ws, Have, #{}, 0).

augment(Ws, Have, Flow, N) ->
    Need = [{I, Ids} || {I, {Q, Ids}} <- Ws, used_w(I, Flow) < Q],
    case find_path(Need, Ws, Have, Flow) of
        {ok, Flow1} -> augment(Ws, Have, Flow1, N + 1);
        none -> N
    end.

find_path([], _, _, _) -> none;
find_path([{I, Ids} | Rest], Ws, Have, Flow) ->
    case dfs(I, Ids, Ws, Have, Flow, #{}) of
        {ok, F} -> {ok, F};
        none -> find_path(Rest, Ws, Have, Flow)
    end.

%% from constraint item I: a checkout item with room, or one whose flow from
%% another constraint item can move elsewhere
dfs(_I, [], _Ws, _Have, _Flow, _Seen) -> none;
dfs(I, [Id | Ids], Ws, Have, Flow, Seen) ->
    case maps:is_key(Id, Seen) orelse not maps:is_key(Id, Have) of
        true -> dfs(I, Ids, Ws, Have, Flow, Seen);
        false ->
            Seen1 = Seen#{Id => true},
            case used_h(Id, Flow) < maps:get(Id, Have) of
                true -> {ok, inc({I, Id}, 1, Flow)};
                false ->
                    Others = [J || {{J, H}, F} <- maps:to_list(Flow), H =:= Id, F > 0, J =/= I],
                    case reroute(Others, Id, Ws, Have, Flow, Seen1) of
                        {ok, F} -> {ok, inc({I, Id}, 1, F)};
                        none -> dfs(I, Ids, Ws, Have, Flow, Seen1)
                    end
            end
    end.

reroute([], _, _, _, _, _) -> none;
reroute([J | Js], Id, Ws, Have, Flow, Seen) ->
    {_, JIds} = proplists:get_value(J, Ws),
    case dfs(J, JIds -- [Id], Ws, Have, inc({J, Id}, -1, Flow), Seen) of
        {ok, F} -> {ok, F};
        none -> reroute(Js, Id, Ws, Have, Flow, Seen)
    end.

used_w(I, Flow) -> lists:sum([F || {{J, _}, F} <- maps:to_list(Flow), J =:= I]).
used_h(Id, Flow) -> lists:sum([F || {{_, H}, F} <- maps:to_list(Flow), H =:= Id]).
inc(K, D, Flow) -> maps:update_with(K, fun(V) -> V + D end, D, Flow).

%% -- for a sales desk ------------------------------------------------------------------------

%% Presented: #{checkout_mandate, payment_mandate (optional), credential (a
%% payment token)}; Req: #{checkout_jwt, issuer_key, merchant, amount
%% (#{amount, currency}), now?}. The receipt: #{charge, checkout_reference,
%% payment_reference}.
-spec steps(map(), map()) -> #{check := fun(), pay := fun()}.
steps(Presented, Req) ->
    Check = fun() ->
        CJ = maps:get(checkout_jwt, Req),
        case verify_checkout(maps:get(checkout_mandate, Presented), CJ, Req) of
            {ok, #{reference := CRef, open_hashes := OH}} ->
                case maps:get(payment_mandate, Presented, undefined) of
                    undefined -> {ok, CRef, null};
                    PM ->
                        case verify_payment(PM, Req#{checkout_hash => checkout_hash(CJ), payee => maps:get(merchant, Req),
                                                     checkout_chain => OH}) of
                            {ok, #{reference := PRef}} -> {ok, CRef, PRef};
                            E -> E
                        end
                end;
            E -> E
        end
    end,
    #{check => fun() -> case Check() of {ok, _, _} -> ok; E -> E end end,
      pay => fun(_Reservation) ->
                 case Check() of
                     {ok, CRef, PRef} ->
                         #{<<"amount">> := A, <<"currency">> := Cu} = maps:get(amount, Req),
                         For = #{amount => A, currency => string:lowercase(Cu),
                                 merchant => maps:get(<<"id">>, maps:get(merchant, Req))},
                         case capture(maps:get(credential, Presented), For) of
                             {ok, Charge} -> {ok, #{charge => Charge, checkout_reference => CRef, payment_reference => PRef}};
                             E -> E
                         end;
                     E -> E
                 end
             end}.

capture(Token, For) ->
    case commerce_rails:backend() of
        {module, M} -> M:settle(token, Token, For);
        _ -> case commerce_ledger:capture_token(Token, For) of
                 {ok, #{charge := C}} -> {ok, C};
                 E -> E
             end
    end.

%% A Checkout or Payment Receipt, signed by the merchant's (or processor's) signer.
%% Fields: iss, reference, and order_id (checkout) or payment_id (payment); error for a refusal.
-spec receipt(checkout | payment, map(), commerce_signer:signer(), binary()) -> {ok, binary()} | {error, term()}.
receipt(Kind, Fields, Signer, Kid) ->
    Status = case maps:is_key(<<"error">>, Fields) of true -> <<"Error">>; false -> <<"Success">> end,
    Typ = case Kind of checkout -> <<"checkout-receipt+jwt">>; payment -> <<"payment-receipt+jwt">> end,
    commerce_signer:jwt(Signer, #{<<"typ">> => Typ, <<"kid">> => Kid},
                        Fields#{<<"status">> => Status, <<"iat">> => erlang:system_time(second)}).

%% -- the shopping agent -------------------------------------------------------------------------

%% An open mandate: Content (vct, constraints, and claims fixed for the closed
%% one) bound to the agent's public key (cnf); signed by the person's (or the
%% agent provider's) signer. Opts: signer, key (its key id), exp (unix s).
-spec open(map(), map(), map()) -> {ok, binary()} | {error, term()}.
open(Content, AgentJwk, Opts) ->
    Now = erlang:system_time(second),
    C = Content#{<<"cnf">> => #{<<"jwk">> => AgentJwk}, <<"iat">> => Now,
                 <<"exp">> => maps:get(exp, Opts, Now + 3600)},
    D = commerce_sdjwt:make_disclosure(salt(), C),
    Payload = #{<<"delegate_payload">> => [#{<<"..." >> => commerce_sdjwt:digest(D)}], <<"_sd_alg">> => <<"sha-256">>},
    case commerce_signer:jwt(maps:get(signer, Opts), #{<<"typ">> => <<"dc+sd-jwt">>, <<"kid">> => maps:get(key, Opts)},
                             Payload) of
        {ok, Jwt} -> {ok, <<Jwt/binary, "~", D/binary, "~">>};
        E -> E
    end.

%% A closed mandate after Open (a token, or none when the person signs the
%% closed one directly): Content (vct and its claims; checkout_jwt is
%% disclosed separately, as AP2's examples do), signed with Opts' signer and
%% key (the agent's, endorsed by the open mandate's cnf; or the person's).
%% Opts: signer, key, aud, nonce.
-spec close(binary() | none, map(), [{binary(), term()}], map()) -> {ok, binary()} | {error, term()}.
close(Open, Content, Disclosed, Opts) ->
    ClaimDs = [commerce_sdjwt:make_disclosure(salt(), K, V) || {K, V} <- Disclosed],
    DP = Content#{<<"_sd">> => [commerce_sdjwt:digest(D) || D <- ClaimDs]},
    DPD = commerce_sdjwt:make_disclosure(salt(), DP),
    Base = #{<<"delegate_payload">> => [#{<<"...">> => commerce_sdjwt:digest(DPD)}], <<"_sd_alg">> => <<"sha-256">>,
             <<"iat">> => erlang:system_time(second)},
    Extra = maps:from_list([{K, V} || {K, OK} <- [{<<"aud">>, aud}, {<<"nonce">>, nonce}],
                                      V <- [maps:get(OK, Opts, undefined)], V =/= undefined]),
    {Payload, Typ, Prefix} = case Open of
        none -> {maps:merge(Base, Extra), <<"dc+sd-jwt">>, <<>>};
        _ ->
            {Groups, none} = commerce_sdjwt:split(Open),
            {maps:merge(Base#{<<"sd_hash">> => commerce_sdjwt:sd_hash(lists:last(Groups))}, Extra), <<"kb+sd-jwt">>,
             <<Open/binary, "~">>}
    end,
    case commerce_signer:jwt(maps:get(signer, Opts), #{<<"typ">> => Typ, <<"kid">> => maps:get(key, Opts)}, Payload) of
        {ok, Jwt} -> {ok, iolist_to_binary([Prefix, Jwt, [[<<"~">>, D] || D <- [DPD | ClaimDs]], <<"~">>])};
        E -> E
    end.

salt() -> commerce_b64:url(crypto:strong_rand_bytes(16)).

major(Amount, Dec) -> Amount / math:pow(10, Dec).

uuid() ->
    <<A:32, B:16, C:16, D:16, E:48>> = crypto:strong_rand_bytes(16),
    iolist_to_binary(io_lib:format("~8.16.0b-~4.16.0b-~4.16.0b-~4.16.0b-~12.16.0b",
                                   [A, B, (C band 16#0fff) bor 16#4000, (D band 16#3fff) bor 16#8000, E])).
