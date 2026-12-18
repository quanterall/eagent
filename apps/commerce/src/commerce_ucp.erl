%% commerce_ucp.erl — the Universal Commerce Protocol (Google; ucp.dev),
%% shopping checkout over REST, with the AP2 mandates extension
%% (dev.ucp.common.payment.ap2_mandate).
%%
%% As the business, handle/2 serves:
%%   GET  /.well-known/ucp                         the profile: services, capabilities, payment handlers, keys
%%   POST /checkout-sessions                       create  {line_items: [{item: {id}, quantity}], buyer?}
%%   GET  /checkout-sessions/:id
%%   PUT  /checkout-sessions/:id                   update
%%   POST /checkout-sessions/:id/complete          {payment: {instruments: [{handler_id, credential: {type, token}}]},
%%                                                  ap2?: {checkout_mandate, payment_mandate?}}
%%   POST /checkout-sessions/:id/cancel
%% UCP-Agent: profile="…" is required on the checkout operations. With the
%% AP2 extension (opts ap2), every checkout carries ap2.merchant_authorization:
%% a detached ES256 JWS over the JCS of the checkout without `ap2`, by the
%% business's signer; completing then needs a Checkout Mandate for that
%% checkout (its checkout_jwt: the same JWS with the payload attached).
%% As the platform (an agent): discover/2, create/3, get/3, update/4, complete/4,
%% cancel/3, buy/3 (AP2 mandates included when the business asks for them).
-module(commerce_ucp).
-export([handle/2, profile/1, offer/2, checkout_jwt/2, discover/2, create/3, get/3, update/4, complete/4, cancel/3, buy/3]).

-define(VERSION, <<"2026-08-25">>).
-define(CHECKOUT_CAP, <<"dev.ucp.shopping.checkout">>).
-define(AP2_CAP, <<"dev.ucp.common.payment.ap2_mandate">>).
-define(HANDLER, <<"dev.eagent.commerce.test_token">>).

%% Opts: shop, endpoint (this service's URL), merchant (#{id, name, website}),
%% links, require_buyer (false), ap2 (#{signer, kid, jwk, issuer_key}: the
%% business's key for merchant_authorization and how it trusts mandates' first signers).
-spec handle(map(), map()) -> {integer(), map(), map()}.
handle(#{method := M, path := Path} = Req, Opts) ->
    %% mounted under any prefix: from .well-known or checkout-sessions on
    Segs = lists:dropwhile(fun(S) -> S =/= <<".well-known">> andalso S =/= <<"checkout-sessions">> end,
                           binary:split(Path, <<"/">>, [global, trim_all])),
    try
        case {M, Segs} of
            {<<"GET">>, [<<".well-known">>, <<"ucp">>]} -> {200, hdrs(), profile(Opts)};
            _ ->
                commerce_http:header(<<"ucp-agent">>, Req) =/= undefined
                    orelse throw({400, error_body(<<"missing">>, <<"UCP-Agent header is required">>)}),
                route(M, Segs, body(Req), Req, Opts)
        end
    catch throw:{S, B} -> {S, hdrs(), B}
    end.

route(<<"POST">>, [<<"checkout-sessions">>], Body, Req, Opts) -> idem(Req, Body, fun() -> create_session(Body, Opts) end);
route(<<"GET">>, [<<"checkout-sessions">>, Id], _, _, Opts) -> with(Id, fun(S) -> {{200, hdrs(), view(S, Opts)}, unchanged} end);
route(<<"PUT">>, [<<"checkout-sessions">>, Id], Body, Req, Opts) -> idem(Req, Body, fun() -> update_session(Id, Body, Opts) end);
route(<<"POST">>, [<<"checkout-sessions">>, Id, <<"complete">>], Body, Req, Opts) ->
    idem(Req, Body, fun() -> complete_session(Id, Body, Opts) end);
route(<<"POST">>, [<<"checkout-sessions">>, Id, <<"cancel">>], Body, Req, Opts) ->
    idem(Req, Body, fun() -> with(Id, fun
        (#{status := <<"completed">>}) -> {{409, hdrs(), error_body(<<"conflict">>, <<"the checkout is completed">>)}, unchanged};
        (S) -> S1 = S#{status => <<"canceled">>}, {{200, hdrs(), view(S1, Opts)}, S1}
    end) end);
route(_, _, _, _, _) -> {404, hdrs(), error_body(<<"not_found">>, <<"no such endpoint">>)}.

idem(Req, Body, F) ->
    case commerce_http:header(<<"idempotency-key">>, Req) of
        undefined -> F();
        Key ->
            case commerce_sessions:idempotent(<<"ucp:", Key/binary>>, crypto:hash(sha256, commerce_jcs:encode(Body)), F) of
                {error, idempotency_conflict} -> {409, hdrs(), error_body(<<"conflict">>, <<"Idempotency-Key reused with another body">>)};
                {error, idempotency_in_flight} -> {409, hdrs(), error_body(<<"conflict">>, <<"a request with this Idempotency-Key is running">>)};
                R -> R
            end
    end.

with(Id, F) ->
    case commerce_sessions:update(<<"ucp:", Id/binary>>, F) of
        {error, not_found} -> {404, hdrs(), error_body(<<"not_found">>, <<"no checkout ", Id/binary>>)};
        R -> R
    end.

create_session(Body, Opts) ->
    case lines(Body, Opts) of
        {ok, Lines, Cur} ->
            Id = <<"chk_", (binary:encode_hex(crypto:strong_rand_bytes(10), lowercase))/binary>>,
            S = #{id => Id, lines => Lines, currency => Cur, buyer => maps:get(<<"buyer">>, Body, null),
                  status => status(maps:get(<<"buyer">>, Body, null), Opts), messages => []},
            ok = commerce_sessions:put(<<"ucp:", Id/binary>>, S),
            {201, hdrs(), view(S, Opts)};
        {error, Code, Msg} ->
            %% nothing to sell: no checkout is made
            {200, hdrs(), #{<<"ucp">> => #{<<"version">> => ?VERSION, <<"status">> => <<"error">>},
                            <<"messages">> => [message(Code, Msg, <<"unrecoverable">>)]}}
    end.

update_session(Id, Body, Opts) ->
    with(Id, fun
        (#{status := St}) when St =:= <<"completed">>; St =:= <<"canceled">> ->
            {{409, hdrs(), error_body(<<"conflict">>, <<"the checkout is ", St/binary>>)}, unchanged};
        (S) ->
            Buyer = maps:get(<<"buyer">>, Body, maps:get(buyer, S)),
            case maps:is_key(<<"line_items">>, Body) of
                false -> S1 = S#{buyer => Buyer, status => status(Buyer, Opts)}, {{200, hdrs(), view(S1, Opts)}, S1};
                true ->
                    case lines(Body, Opts) of
                        {ok, Lines, Cur} ->
                            S1 = S#{lines => Lines, currency => Cur, buyer => Buyer, status => status(Buyer, Opts)},
                            {{200, hdrs(), view(S1, Opts)}, S1};
                        {error, Code, Msg} ->
                            S1 = S#{messages => [message(Code, Msg, <<"recoverable">>)]},
                            {{200, hdrs(), view(S1, Opts)}, S1}
                    end
            end
    end).

complete_session(Id, Body, Opts) ->
    Shop = maps:get(shop, Opts, commerce_shop_simple),
    with(Id, fun
        (#{status := <<"ready_for_complete">>, lines := [_ | _] = Lines, currency := Cur} = S) ->
            Token = instrument_token(Body),
            Merchant = maps:get(merchant, Opts, #{<<"id">> => <<"merchant">>}),
            Total = lists:sum([maps:get(total, L) || L <- Lines]),
            Amount = #{<<"amount">> => Total, <<"currency">> => Cur},
            Steps = case maps:get(ap2, Opts, undefined) of
                undefined -> commerce_acp:steps(Token, #{amount => Total, currency => Cur,
                                                         merchant => maps:get(<<"id">>, Merchant)});
                Ap2 ->
                    A = maps:get(<<"ap2">>, Body, #{}),
                    commerce_ap2:steps(#{checkout_mandate => maps:get(<<"checkout_mandate">>, A, <<>>),
                                         payment_mandate => maps:get(<<"payment_mandate">>, A, undefined),
                                         credential => Token},
                                       #{checkout_jwt => checkout_jwt(S, Opts), issuer_key => maps:get(issuer_key, Ap2),
                                         merchant => Merchant, amount => Amount})
            end,
            Orders = commerce_acp:orders(<<"ucp-", Id/binary>>, Lines, buyer_id(S)),
            case commerce_shop:buy_lines(Shop, Orders, Steps) of
                {ok, _Sales} ->
                    S1 = S#{status => <<"completed">>,
                            order => #{<<"id">> => <<"ord_", Id/binary>>,
                                       <<"permalink_url">> => iolist_to_binary([maps:get(endpoint, Opts, <<"">>), <<"/orders/ord_">>, Id])}},
                    {{200, hdrs(), view(S1, Opts)}, S1};
                {busy, Ms} ->
                    {{503, (hdrs())#{<<"retry-after">> => integer_to_binary(max(1, Ms div 1000))},
                      error_body(<<"rate_limited">>, <<"try again shortly">>)}, unchanged};
                %% it may have been paid: no second completion; a person decides
                {error, {payment_outcome_unknown, _}} ->
                    S1 = S#{status => <<"complete_in_progress">>,
                            messages => [message(<<"payment_outcome_unknown">>, <<"the payment's outcome is not known: it may have been taken; it is being checked">>,
                                                 <<"requires_buyer_review">>)]},
                    {{200, hdrs(), view(S1, Opts)}, S1};
                {error, Why} ->
                    S1 = S#{messages => [message(code(Why), txt(Why), <<"recoverable">>)]},
                    {{200, hdrs(), view(S1, Opts)}, S1}
            end;
        (#{status := <<"incomplete">>} = S) ->
            {{200, hdrs(), view(S#{messages => [message(<<"missing">>, <<"Buyer email is required">>, <<"recoverable">>)]}, Opts)},
             unchanged};
        (#{status := St}) -> {{409, hdrs(), error_body(<<"conflict">>, <<"the checkout is ", St/binary>>)}, unchanged}
    end).

code({invalid_payment, <<"invalid_", _/binary>> = C}) -> C;
code({invalid_payment, _}) -> <<"payment_declined">>;
code({payment_failed, _}) -> <<"payment_declined">>;
code(sold_out) -> <<"out_of_stock">>;
code(_) -> <<"invalid">>.

txt(B) when is_binary(B) -> B;
txt(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

status(Buyer, Opts) ->
    case {maps:get(require_buyer, Opts, false), Buyer} of
        {true, #{<<"email">> := _}} -> <<"ready_for_complete">>;
        {true, _} -> <<"incomplete">>;
        {false, _} -> <<"ready_for_complete">>
    end.

lines(Body, Opts) ->
    Shop = maps:get(shop, Opts, commerce_shop_simple),
    %% an item named twice is one line, its quantities added
    Items = commerce_acp:merge([{maps:get(<<"id">>, maps:get(<<"item">>, I, #{})), maps:get(<<"quantity">>, I, 1)}
                                || I <- maps:get(<<"line_items">>, Body, []), is_map(I)]),
    try
        Items =/= [] orelse throw({<<"missing">>, <<"line_items: at least one">>}),
        [throw({<<"invalid">>, <<"quantity: a whole number from 1 to 10000">>})
         || {_, Q} <- Items, not (is_integer(Q) andalso Q > 0 andalso Q =< 10_000)],
        Ls = [case commerce_shop:quote(Shop, Sku, Q) of
                  {ok, #{price := P, total := T, available := Av} = Qt} when Av >= Q ->
                      #{product => Sku, qty => Q, price => P, total => T, title => maps:get(name, Qt, Sku),
                        currency => string:uppercase(maps:get(currency, Qt, <<"USD">>))};
                  {ok, _} -> throw({<<"out_of_stock">>, <<Sku/binary, " is out of stock">>});
                  _ -> throw({<<"not_found">>, <<"no item ", Sku/binary>>})
              end || {Sku, Q} <- Items],
        [C] = lists:usort([maps:get(currency, L) || L <- Ls]),
        {ok, Ls, C}
    catch throw:{Code, Msg} -> {error, Code, Msg};
          error:{badmatch, _} -> {error, <<"invalid">>, <<"one currency per checkout">>}
    end.

instrument_token(#{<<"payment">> := #{<<"instruments">> := Is}}) ->
    case [T || #{<<"credential">> := #{<<"token">> := T}} = I <- Is, maps:get(<<"selected">>, I, true) =/= false] of
        [T | _] -> T;
        [] -> undefined
    end;
instrument_token(_) -> undefined.

buyer_id(#{buyer := #{<<"email">> := E}}) -> E;
buyer_id(_) -> <<"ucp">>.

%% -- the checkout as the business shows it ---------------------------------------------------

view(S, Opts) ->
    C = checkout(S, Opts),
    case maps:get(ap2, Opts, undefined) of
        undefined -> C;
        _ -> C#{<<"ap2">> => #{<<"merchant_authorization">> => commerce_jws:detached(checkout_jwt(S, Opts))}}
    end.

checkout(#{id := Id, status := St, currency := Cur, lines := Lines} = S, Opts) ->
    Sub = lists:sum([maps:get(total, L) || L <- Lines]),
    C = #{<<"ucp">> => envelope(Opts),
          <<"id">> => Id, <<"status">> => St, <<"currency">> => Cur,
          <<"line_items">> => [line(I, L) || {I, L} <- lists:zip(lists:seq(1, length(Lines)), Lines)],
          <<"totals">> => [#{<<"type">> => <<"subtotal">>, <<"amount">> => Sub}, #{<<"type">> => <<"total">>, <<"amount">> => Sub}],
          <<"links">> => maps:get(links, Opts, []),
          <<"messages">> => maps:get(messages, S, []),
          <<"payment">> => #{<<"instruments">> => []}},
    C1 = case maps:get(buyer, S, null) of null -> C; B -> C#{<<"buyer">> => B} end,
    case maps:find(order, S) of {ok, O} -> C1#{<<"order">> => O}; error -> C1 end.

line(I, #{product := Sku, qty := Q, price := P, total := T, title := Ti}) ->
    #{<<"id">> => <<"li_", (integer_to_binary(I))/binary>>,
      <<"item">> => #{<<"id">> => Sku, <<"title">> => Ti, <<"price">> => P},
      <<"quantity">> => Q,
      <<"totals">> => [#{<<"type">> => <<"subtotal">>, <<"amount">> => T}, #{<<"type">> => <<"total">>, <<"amount">> => T}]}.

%% A quote as a UCP line item.
-spec offer(map(), map()) -> map().
offer(#{product := Sku, qty := Q, price := P, total := T} = Qt, _Opts) ->
    line(1, #{product => Sku, qty => Q, price => P, total => T, title => maps:get(name, Qt, Sku)}).

%% The business's signature over this checkout (JCS of it without `ap2`), with the payload attached.
-spec checkout_jwt(map(), map()) -> binary().
checkout_jwt(S, #{ap2 := #{signer := Signer, kid := Kid}} = Opts) ->
    Payload = commerce_jcs:encode(checkout(S, Opts)),
    %% ES256 signatures differ each time: the one given out is the one a mandate binds to, so it is kept
    Key = <<"ucp-jwt:", (crypto:hash(sha256, Payload))/binary>>,
    case commerce_sessions:get(Key) of
        {ok, #{jwt := Jwt}} -> Jwt;
        error ->
            {ok, Jwt} = commerce_signer:jwt(Signer, #{<<"kid">> => Kid, <<"typ">> => <<"JWT">>}, Payload),
            ok = commerce_sessions:put(Key, #{jwt => Jwt}),
            Jwt
    end.

envelope(Opts) ->
    Caps = #{?CHECKOUT_CAP => [#{<<"version">> => ?VERSION}]},
    #{<<"version">> => ?VERSION,
      <<"capabilities">> => case maps:is_key(ap2, Opts) of
                                true -> Caps#{?AP2_CAP => [#{<<"version">> => ?VERSION}]};
                                false -> Caps
                            end,
      <<"payment_handlers">> => #{?HANDLER => [#{<<"id">> => <<"test_token_1">>, <<"version">> => ?VERSION,
                                                 <<"available_instruments">> => [#{<<"type">> => <<"card">>}],
                                                 <<"config">> => #{<<"psp">> => <<"commerce_ledger">>}}]}}.

%% /.well-known/ucp
-spec profile(map()) -> map().
profile(Opts) ->
    E = envelope(Opts),
    P = #{<<"ucp">> => E#{<<"services">> => #{<<"dev.ucp.shopping">> =>
                                                  [#{<<"version">> => ?VERSION, <<"transport">> => <<"rest">>,
                                                     <<"spec">> => <<"https://ucp.dev/specification/overview/">>,
                                                     <<"endpoint">> => maps:get(endpoint, Opts, <<"">>)}]}}},
    case maps:get(ap2, Opts, undefined) of
        #{jwk := Jwk, kid := Kid} -> P#{<<"keys">> => [Jwk#{<<"kid">> => Kid, <<"use">> => <<"sig">>, <<"alg">> => <<"ES256">>}]};
        _ -> P#{<<"keys">> => []}
    end.

message(Code, Content, Severity) ->
    #{<<"type">> => <<"error">>, <<"code">> => Code, <<"content">> => Content, <<"severity">> => Severity}.

error_body(Code, Msg) ->
    #{<<"ucp">> => #{<<"version">> => ?VERSION, <<"status">> => <<"error">>},
      <<"messages">> => [message(Code, Msg, <<"unrecoverable">>)]}.

hdrs() -> #{<<"content-type">> => <<"application/json">>}.

body(#{body := B}) when is_map(B) -> B;
body(#{body := <<>>}) -> #{};
body(#{body := B}) when is_binary(B) ->
    try json:decode(B) of M when is_map(M) -> M; _ -> throw({400, error_body(<<"invalid">>, <<"a JSON object is needed">>)})
    catch _:_ -> throw({400, error_body(<<"invalid">>, <<"invalid JSON">>)})
    end;
body(_) -> #{}.

%% -- the platform (an agent) ---------------------------------------------------------------

%% Opts: agent_profile (its UCP-Agent profile URL), timeout.
discover(Base, Opts) -> client(get, Base ++ "/.well-known/ucp", none, Opts).
create(Base, Body, Opts) -> client(post, Base ++ "/checkout-sessions", Body, Opts).
get(Base, Id, Opts) -> client(get, Base ++ "/checkout-sessions/" ++ s(Id), none, Opts).
update(Base, Id, Body, Opts) -> client(put, Base ++ "/checkout-sessions/" ++ s(Id), Body, Opts).
complete(Base, Id, Body, Opts) -> sent(client(post, Base ++ "/checkout-sessions/" ++ s(Id) ++ "/complete", Body, Opts)).
cancel(Base, Id, Opts) -> client(post, Base ++ "/checkout-sessions/" ++ s(Id) ++ "/cancel", #{}, Opts).

%% A completion's answer lost, or a server error: the payment may have been taken.
sent({error, {unreachable, Why}}) -> {error, {outcome_unknown, Why}};
sent({error, {http, S, B}}) when S >= 500 -> {error, {outcome_unknown, {http, S, B}}};
sent(R) -> R.

%% A purchase: discover the business, a checkout for Items, its total within
%% max_amount, the business's merchant_authorization checked against its
%% published key, a Checkout Mandate (closed by the agent's key after its open
%% one, or signed by the person) when it asks for AP2, a token from the
%% signer, complete. Opts: signer, max_amount, buyer, agent_profile;
%% for AP2: mandate_key (the key that closes), open_checkout (an open mandate, or none).
-spec buy(string(), [{binary(), pos_integer()}], map()) -> {ok, map()} | {error, term()}.
buy(Base, Items, Opts) ->
    maybe
        {ok, Profile} ?= discover(Base, Opts),
        {ok, #{<<"id">> := Id, <<"totals">> := Totals, <<"currency">> := Cur} = C} ?=
            create(Base, #{<<"line_items">> => [#{<<"item">> => #{<<"id">> => S}, <<"quantity">> => Q} || {S, Q} <- Items],
                           <<"buyer">> => maps:get(buyer, Opts, #{})}, Opts),
        Total = hd([A || #{<<"type">> := <<"total">>, <<"amount">> := A} <- Totals]),
        true ?= same_currency(Base, Id, Cur, Opts),
        true ?= Total =< maps:get(max_amount, Opts) orelse {error, {over_limit, Total}},
        {ok, Ap2} ?= mandates(C, Profile, Opts),
        {ok, #{<<"token">> := Tok}} ?=
            commerce_signer:payment_token(maps:get(signer, Opts),
                                          maps:merge(#{<<"provider">> => <<"ucp">>, <<"amount">> => Total, <<"currency">> => Cur,
                                                       <<"checkout_id">> => Id, <<"expires_at">> => erlang:system_time(second) + 900},
                                                     %% scoped to the merchant when it is known
                                                     maps:from_list([{<<"merchant">>, M} || M <- [maps:get(merchant_id, Opts, any)],
                                                                                          M =/= any, M =/= undefined]))),
        Body = maps:merge(#{<<"payment">> => #{<<"instruments">> =>
                                                   [#{<<"id">> => <<"instr_1">>, <<"handler_id">> => <<"test_token_1">>,
                                                      <<"type">> => <<"card">>, <<"selected">> => true,
                                                      <<"credential">> => #{<<"type">> => <<"PAYMENT_GATEWAY">>, <<"token">> => Tok}}]}},
                          Ap2),
        complete(Base, Id, Body, Opts)
    end.

%% The limit is in its currency: a checkout in another is canceled, not paid.
same_currency(Base, Id, Cur, Opts) ->
    case maps:get(currency, Opts, undefined) of
        undefined -> true;
        C ->
            case string:lowercase(C) =:= string:lowercase(Cur) of
                true -> true;
                false -> _ = cancel(Base, Id, Opts), {error, {other_currency, Cur}}
            end
    end.

%% With AP2: the checkout as the business signed it (its JWS checked with its
%% published key), and a Checkout Mandate closed over it.
mandates(#{<<"ap2">> := #{<<"merchant_authorization">> := Detached}} = C, Profile, Opts) ->
    Payload = commerce_jcs:encode(maps:remove(<<"ap2">>, C)),
    {ok, H, _} = commerce_jws:decode(<<(hd(binary:split(Detached, <<".">>)))/binary, ".e30.">>),
    Kid = maps:get(<<"kid">>, H, undefined),
    case [K || #{<<"kid">> := Ki} = K <- maps:get(<<"keys">>, Profile, []), Ki =:= Kid] of
        [Jwk | _] ->
            case commerce_jws:verify_detached(Detached, Payload, Jwk) of
                {ok, _} ->
                    [Hd, <<>>, Sig] = binary:split(Detached, <<".">>, [global]),
                    CJ = <<Hd/binary, ".", (commerce_b64:url(Payload))/binary, ".", Sig/binary>>,
                    case maps:is_key(mandate_key, Opts) andalso
                         commerce_ap2:close(maps:get(open_checkout, Opts, none),
                                            #{<<"vct">> => <<"mandate.checkout.1">>, <<"checkout_hash">> => commerce_ap2:checkout_hash(CJ)},
                                            [{<<"checkout_jwt">>, CJ}],
                                            #{signer => maps:get(signer, Opts), key => maps:get(mandate_key, Opts)}) of
                        false -> {error, ap2_mandate_key_required};
                        {ok, M} -> {ok, #{<<"ap2">> => #{<<"checkout_mandate">> => M}}};
                        E -> E
                    end;
                E -> {error, {merchant_authorization, E}}
            end;
        [] -> {error, {merchant_authorization, unknown_key}}
    end;
mandates(_, _, _) -> {ok, #{}}.

client(Method, Url, Body, Opts) ->
    H = [{"ucp-agent", "profile=\"" ++ s(maps:get(agent_profile, Opts, <<"https://agent.invalid/profile">>)) ++ "\""},
         {"idempotency-key", binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(16), lowercase))}],
    commerce_http:request(Method, Url, H, case Body of none -> none; _ -> {json, Body} end, maps:get(timeout, Opts, 60_000)).

s(B) when is_binary(B) -> binary_to_list(B);
s(L) -> L.
