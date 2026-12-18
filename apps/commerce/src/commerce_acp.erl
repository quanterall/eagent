%% commerce_acp.erl — the Agentic Commerce Protocol (OpenAI and Stripe;
%% agentic-commerce-protocol, spec 2026-04-17): checkout sessions over REST,
%% paid with a delegated payment token.
%%
%% As the merchant, handle/2 serves (request maps as eSE's transports give them):
%%   POST /checkout_sessions                     create  {line_items | items: [{id, quantity}], buyer?, ...}
%%   POST /checkout_sessions/:id                 update
%%   GET  /checkout_sessions/:id                 retrieve
%%   POST /checkout_sessions/:id/complete        {payment_data: {handler_id, instrument: {type, credential: {type, token}}}}
%%   POST /checkout_sessions/:id/cancel
%% with API-Version (required), Idempotency-Key (required on POST: a retry gets
%% the first answer, another body with the same key 409), Authorization when
%% opts' auth says so. Completing runs commerce_shop:buy/3 with steps/2.
%% As a PSP (tests, demos): handle_delegate/2, POST /agentic_commerce/delegate_payment,
%% a token scoped by its allowance (commerce_ledger).
%% As the agent: create/3, update/4, get/3, complete/4, cancel/3, buy/3.
-module(commerce_acp).
-export([orders/3, merge/1]).
-export([handle/2, handle_delegate/2, offer/2, steps/2, create/3, update/4, get/3, complete/4, cancel/3, buy/3]).

-define(VERSION, <<"2026-04-17">>).

%% Opts: shop (module, commerce_shop), merchant (#{id, name}), handlers
%% (payment handlers; default one for commerce_ledger tokens), links,
%% auth (fun(Request) -> ok | {error, Why}), base (path prefix).
-spec handle(map(), map()) -> {integer(), map(), map()}.
handle(#{method := M, path := Path0} = Req, Opts) ->
    Path = strip(Path0, maps:get(base, Opts, <<>>)),
    try
        case maps:get(auth, Opts, fun(_) -> ok end) of
            F when is_function(F, 1) -> F(Req) =:= ok orelse throw({401, err(invalid_request, <<"unauthorized">>, <<"Authorization is needed">>)})
        end,
        commerce_http:header(<<"api-version">>, Req) =/= undefined
            orelse throw({400, err(invalid_request, <<"api_version_required">>, <<"API-Version header is required">>)}),
        Body = body(Req),
        route(M, binary:split(Path, <<"/">>, [global, trim_all]), Body, Req, Opts)
    catch
        throw:{S, B} -> {S, hdrs(), B}
    end.

route(<<"POST">>, [<<"checkout_sessions">>], Body, Req, Opts) ->
    idem(Req, Body, fun() -> create_session(Body, Opts) end);
route(<<"POST">>, [<<"checkout_sessions">>, Id], Body, Req, Opts) ->
    idem(Req, Body, fun() -> update_session(Id, Body, Opts) end);
route(<<"GET">>, [<<"checkout_sessions">>, Id], _Body, _Req, _Opts) ->
    case commerce_sessions:get(<<"acp:", Id/binary>>) of
        {ok, S} -> {200, hdrs(), view(S)};
        error -> not_found(Id)
    end;
route(<<"POST">>, [<<"checkout_sessions">>, Id, <<"complete">>], Body, Req, Opts) ->
    idem(Req, Body, fun() -> complete_session(Id, Body, Opts) end);
route(<<"POST">>, [<<"checkout_sessions">>, Id, <<"cancel">>], Body, Req, Opts) ->
    idem(Req, Body, fun() -> cancel_session(Id, Opts) end);
route(_, _, _, _, _) ->
    {404, hdrs(), err(invalid_request, <<"not_found">>, <<"no such endpoint">>)}.

idem(Req, Body, F) ->
    case commerce_http:header(<<"idempotency-key">>, Req) of
        undefined -> {400, hdrs(), err(invalid_request, <<"idempotency_key_required">>, <<"Idempotency-Key header is required">>)};
        Key ->
            case commerce_sessions:idempotent(<<"acp:", Key/binary>>, crypto:hash(sha256, commerce_jcs:encode(Body)), F) of
                {error, idempotency_conflict} ->
                    {409, hdrs(), err(invalid_request, <<"idempotency_conflict">>,
                                        <<"Idempotency-Key has already been used with a different request body">>)};
                {error, idempotency_in_flight} ->
                    {409, (hdrs())#{<<"retry-after">> => <<"1">>},
                     err(invalid_request, <<"idempotency_in_flight">>, <<"A request with this Idempotency-Key is currently being processed">>)};
                R -> R
            end
    end.

create_session(Body, Opts) ->
    Id = <<"cs_", (binary:encode_hex(crypto:strong_rand_bytes(10), lowercase))/binary>>,
    case lines(items(Body), Opts) of
        {ok, Lines, Cur} ->
            S = #{id => Id, lines => Lines, currency => Cur, status => <<"ready_for_payment">>,
                  buyer => maps:get(<<"buyer">>, Body, null), created => now_s(), opts => maps:with([merchant, handlers, links], Opts),
                  messages => []},
            ok = commerce_sessions:put(<<"acp:", Id/binary>>, S),
            {201, hdrs(), view(S)};
        {error, Msg} -> {400, hdrs(), err(invalid_request, <<"invalid">>, Msg)}
    end.

update_session(Id, Body, Opts) ->
    R = commerce_sessions:update(<<"acp:", Id/binary>>, fun
        (#{status := St}) when St =:= <<"completed">>; St =:= <<"canceled">> ->
            {{400, hdrs(), err(invalid_request, <<"invalid_state">>, <<"the session is ", St/binary>>)}, unchanged};
        (S) ->
            S1 = case maps:find(<<"buyer">>, Body) of {ok, B} -> S#{buyer => B}; error -> S end,
            case maps:is_key(<<"line_items">>, Body) orelse maps:is_key(<<"items">>, Body) of
                false -> {{200, hdrs(), view(S1)}, S1};
                true ->
                    case lines(items(Body), Opts) of
                        {ok, Lines, Cur} -> S2 = S1#{lines => Lines, currency => Cur}, {{200, hdrs(), view(S2)}, S2};
                        {error, Msg} -> {{400, hdrs(), err(invalid_request, <<"invalid">>, Msg)}, unchanged}
                    end
            end
    end),
    case R of {error, not_found} -> not_found(Id); _ -> R end.

cancel_session(Id, _Opts) ->
    R = commerce_sessions:update(<<"acp:", Id/binary>>, fun
        (#{status := <<"completed">>}) -> {{405, hdrs(), err(invalid_request, <<"invalid_state">>, <<"the session is completed">>)}, unchanged};
        (S) -> S1 = S#{status => <<"canceled">>}, {{200, hdrs(), view(S1)}, S1}
    end),
    case R of {error, not_found} -> not_found(Id); _ -> R end.

complete_session(Id, Body, Opts) ->
    Shop = maps:get(shop, Opts, commerce_shop_simple),
    R = commerce_sessions:update(<<"acp:", Id/binary>>, fun
        (#{status := <<"ready_for_payment">>, lines := [_ | _] = Lines, currency := Cur} = S) ->
            Cred = credential(Body),
            Total = lists:sum([maps:get(total, L) || L <- Lines]),
            Steps = steps(Cred, #{amount => Total, currency => Cur, merchant => merchant_id(Opts)}),
            Orders = orders(<<"acp-", Id/binary>>, Lines, buyer_id(S)),
            case commerce_shop:buy_lines(Shop, Orders, Steps) of
                {ok, [Sale | _]} ->
                    Ord = #{<<"id">> => <<"ord_", Id/binary>>, <<"checkout_session_id">> => Id,
                            <<"permalink_url">> => iolist_to_binary([maps:get(order_url, Opts, <<"https://merchant.invalid/orders/">>),
                                                                     <<"ord_", Id/binary>>]),
                            <<"status">> => <<"confirmed">>},
                    S1 = S#{status => <<"completed">>, order => Ord, receipt => maps:get(receipt, Sale, null)},
                    {{200, hdrs(), view(S1)}, S1};
                {busy, Ms} ->
                    {{503, (hdrs())#{<<"retry-after">> => integer_to_binary(max(1, Ms div 1000))},
                      err(service_unavailable, <<"busy">>, <<"try again shortly">>)}, unchanged};
                %% it may have been paid: no second completion; a person decides
                {error, {payment_outcome_unknown, _} = Why} ->
                    S1 = S#{status => <<"complete_in_progress">>, messages => [message(Why)]},
                    {{200, hdrs(), view(S1)}, S1};
                {error, Why} ->
                    S1 = S#{messages => [message(Why)]},
                    {{200, hdrs(), view(S1)}, S1}
            end;
        (#{status := St} = S) ->
            {{400, hdrs(), err(invalid_request, <<"invalid_state">>, <<"the session is ", St/binary>>)}, S}
    end),
    case R of {error, not_found} -> not_found(Id); _ -> R end.

%% A checkout's orders, one per line: Base for a single line (as before), Base-1, Base-2, ... for several.
-spec orders(binary(), [map()], binary()) -> [map()].
orders(Base, [L], Buyer) -> [order(Base, L, Buyer)];
orders(Base, Lines, Buyer) ->
    [order(<<Base/binary, "-", (integer_to_binary(N))/binary>>, L, Buyer) || {N, L} <- lists:zip(lists:seq(1, length(Lines)), Lines)].

order(Id, L, Buyer) ->
    #{order => Id, product => maps:get(product, L), qty => maps:get(qty, L), price => maps:get(price, L), buyer => Buyer}.

%% the session's line items, priced by the shop: only what it sells, at its price
lines(Items, Opts) ->
    Shop = maps:get(shop, Opts, commerce_shop_simple),
    try
        Items =/= [] orelse throw(<<"line_items: at least one">>),
        [throw(<<"quantity: a whole number from 1 to 10000">>) || {_, Q} <- Items, not (is_integer(Q) andalso Q > 0 andalso Q =< 10_000)],
        Ls = [case commerce_shop:quote(Shop, Sku, Q) of
                  {ok, #{price := P, total := T} = Qt} ->
                      #{product => Sku, qty => Q, price => P, total => T, name => maps:get(name, Qt, Sku),
                        currency => string:lowercase(maps:get(currency, Qt, <<"usd">>)),
                        available => maps:get(available, Qt, Q)};
                  _ -> throw(<<"unknown item ", Sku/binary>>)
              end || {Sku, Q} <- Items],
        [C | _] = Curs = lists:usort([maps:get(currency, L) || L <- Ls]),
        length(Curs) =:= 1 orelse throw(<<"one currency per session">>),
        {ok, Ls, C}
    catch throw:Msg -> {error, Msg}
    end.

items(Body) ->
    L = maps:get(<<"line_items">>, Body, maps:get(<<"items">>, Body, [])),
    merge([{maps:get(<<"id">>, maps:get(<<"item">>, I, I)), maps:get(<<"quantity">>, I, 1)} || I <- L, is_map(I)]).

%% one line per item, in the order first named: an item named twice is one line, its quantities added
-spec merge([{binary(), integer()}]) -> [{binary(), integer()}].
merge(Items) ->
    lists:foldl(fun({Sku, Q}, Acc) ->
                    case lists:keyfind(Sku, 1, Acc) of
                        {Sku, Q0} -> lists:keyreplace(Sku, 1, Acc, {Sku, Q0 + Q});
                        false -> Acc ++ [{Sku, Q}]
                    end
                end, [], Items).

credential(#{<<"payment_data">> := #{<<"instrument">> := #{<<"credential">> := #{<<"token">> := T}}}}) -> T;
credential(_) -> undefined.

%% For a sales desk: the token checked by its PSP before stock is held, captured while it is.
%% Req: #{amount, currency, merchant}.
-spec steps(binary() | undefined, map()) -> #{check := fun(), pay := fun()}.
steps(undefined, _Req) ->
    #{check => fun() -> {error, <<"payment_data with a credential token is required">>} end,
      pay => fun(_) -> {error, no_credential} end};
steps(Token, #{amount := A, currency := C, merchant := M}) ->
    For = #{amount => A, currency => string:lowercase(C), merchant => M},
    #{check => fun() ->
                   case commerce_rails:backend() of
                       {module, Mod} -> Mod:verify(token, Token, For);
                       _ -> commerce_ledger:verify_token(Token, For)
                   end
               end,
      pay => fun(_) ->
                 case commerce_rails:backend() of
                     {module, Mod} -> Mod:settle(token, Token, For);
                     _ -> case commerce_ledger:capture_token(Token, For) of
                              {ok, #{charge := Ch}} -> {ok, #{<<"charge">> => Ch, <<"psp">> => <<"commerce_ledger">>}};
                              E -> E
                          end
                 end
             end}.

%% A quote as an ACP line item (what a session shows for it).
-spec offer(map(), map()) -> map().
offer(#{product := Sku, qty := Q, price := P, total := T} = Qt, _Opts) ->
    line_view(#{product => Sku, qty => Q, price => P, total => T, name => maps:get(name, Qt, Sku)}).

view(#{id := Id, status := St, currency := Cur, lines := Lines} = S) ->
    O = maps:get(opts, S, #{}),
    Sub = lists:sum([maps:get(total, L) || L <- Lines]),
    V = #{<<"id">> => Id, <<"status">> => St, <<"currency">> => Cur,
          <<"protocol">> => #{<<"version">> => ?VERSION},
          <<"line_items">> => [line_view(L) || L <- Lines],
          <<"totals">> => [#{<<"type">> => <<"subtotal">>, <<"display_text">> => <<"Subtotal">>, <<"amount">> => Sub},
                           #{<<"type">> => <<"total">>, <<"display_text">> => <<"Total">>, <<"amount">> => Sub}],
          <<"fulfillment_options">> => [],
          <<"messages">> => maps:get(messages, S, []),
          <<"links">> => maps:get(links, O, []),
          <<"capabilities">> => #{<<"payment">> => #{<<"handlers">> => maps:get(handlers, O, [default_handler()])}}},
    V1 = case maps:get(buyer, S, null) of null -> V; B -> V#{<<"buyer">> => B} end,
    case maps:find(order, S) of {ok, Ord} -> V1#{<<"order">> => Ord}; error -> V1 end.

line_view(#{product := Sku, qty := Q, price := P, total := T} = L) ->
    #{<<"id">> => <<"li_", Sku/binary>>, <<"item">> => #{<<"id">> => Sku, <<"name">> => maps:get(name, L, Sku), <<"unit_amount">> => P},
      <<"quantity">> => Q, <<"name">> => maps:get(name, L, Sku), <<"unit_amount">> => P,
      <<"totals">> => [#{<<"type">> => <<"total">>, <<"display_text">> => <<"Total">>, <<"amount">> => T}]}.

default_handler() ->
    #{<<"id">> => <<"commerce_test_tokens">>, <<"name">> => <<"Delegated payment token (test)">>,
      <<"version">> => ?VERSION, <<"spec">> => <<"https://agenticcommerce.dev/delegate_payment">>,
      <<"requires_delegate_payment">> => true, <<"requires_pci_compliance">> => false,
      <<"psp">> => <<"commerce_ledger">>, <<"config_schema">> => <<>>, <<"instrument_schemas">> => [], <<"config">> => #{}}.

message({invalid_payment, Why}) -> msg(<<"payment_declined">>, Why);
message({payment_failed, Why}) -> msg(<<"payment_declined">>, Why);
message(sold_out) -> msg(<<"out_of_stock">>, <<"sold out">>);
message({payment_outcome_unknown, _}) ->
    msg(<<"intervention_required">>, <<"the payment's outcome is not known: it may have been taken; it is being checked">>);
message(Why) -> msg(<<"invalid">>, Why).

msg(Code, Why) ->
    #{<<"type">> => <<"error">>, <<"code">> => Code, <<"severity">> => <<"high">>,
      <<"resolution">> => <<"requires_buyer_input">>, <<"content_type">> => <<"plain">>,
      <<"content">> => iolist_to_binary(io_lib:format("~ts", [txt(Why)]))}.

txt(B) when is_binary(B) -> B;
txt(T) -> io_lib:format("~0p", [T]).

err(Type, Code, Msg) -> #{<<"type">> => atom_to_binary(Type), <<"code">> => Code, <<"message">> => Msg}.

not_found(Id) -> {404, hdrs(), err(invalid_request, <<"not_found">>, <<"no checkout session ", Id/binary>>)}.

hdrs() -> #{<<"content-type">> => <<"application/json">>, <<"api-version">> => ?VERSION}.

merchant_id(Opts) -> maps:get(id, maps:get(merchant, Opts, #{}), maps:get(<<"id">>, maps:get(merchant, Opts, #{}), any)).

buyer_id(#{buyer := #{<<"email">> := E}}) -> E;
buyer_id(_) -> <<"acp">>.

body(#{body := B}) when is_map(B) -> B;
body(#{body := <<>>}) -> #{};
body(#{body := B}) when is_binary(B) ->
    try json:decode(B) of M when is_map(M) -> M; _ -> throw({400, err(invalid_request, <<"invalid_json">>, <<"a JSON object is needed">>)})
    catch _:_ -> throw({400, err(invalid_request, <<"invalid_json">>, <<"invalid JSON">>)})
    end;
body(_) -> #{}.

strip(Path, <<>>) -> Path;
strip(Path, Base) ->
    N = byte_size(Base),
    case Path of <<Base:N/binary, Rest/binary>> -> Rest; _ -> Path end.

now_s() -> erlang:system_time(second).

%% -- a PSP's delegated payment (simulated: commerce_ledger) ------------------------------------

%% POST /agentic_commerce/delegate_payment {payment_method, allowance: {reason,
%% max_amount, currency, checkout_session_id, merchant_id, expires_at}, risk_signals, metadata}
-spec handle_delegate(map(), map()) -> {integer(), map(), map()}.
handle_delegate(#{method := <<"POST">>} = Req, _Opts) ->
    try body(Req) of
        #{<<"allowance">> := #{<<"max_amount">> := Max, <<"currency">> := Cur, <<"merchant_id">> := M,
                               <<"expires_at">> := Exp} = A} = B when is_integer(Max) ->
            ExpS = calendar:rfc3339_to_system_time(binary_to_list(Exp)),
            {ok, Tok} = commerce_ledger:issue_token(#{amount => Max, currency => string:lowercase(Cur), merchant => M,
                                                      expires_at => ExpS,
                                                      checkout_session_id => maps:get(<<"checkout_session_id">>, A, null)}),
            {201, hdrs(), #{<<"id">> => Tok, <<"created">> => list_to_binary(calendar:system_time_to_rfc3339(now_s(), [{offset, "Z"}])),
                            <<"metadata">> => maps:get(<<"metadata">>, B, #{})}};
        _ -> {400, hdrs(), err(invalid_request, <<"invalid">>, <<"allowance {max_amount, currency, merchant_id, expires_at} is required">>)}
    catch throw:{S, Bd} -> {S, hdrs(), Bd}
    end;
handle_delegate(_, _) -> {405, hdrs(), err(invalid_request, <<"method_not_allowed">>, <<"POST only">>)}.

%% -- the agent -------------------------------------------------------------------------------------

%% Opts: token (the merchant's API key), timeout.
create(Base, Body, Opts) -> client(post, Base ++ "/checkout_sessions", Body, Opts).
update(Base, Id, Body, Opts) -> client(post, Base ++ "/checkout_sessions/" ++ s(Id), Body, Opts).
get(Base, Id, Opts) -> client(get, Base ++ "/checkout_sessions/" ++ s(Id), none, Opts).
complete(Base, Id, Body, Opts) -> sent(client(post, Base ++ "/checkout_sessions/" ++ s(Id) ++ "/complete", Body, Opts)).
cancel(Base, Id, Opts) -> client(post, Base ++ "/checkout_sessions/" ++ s(Id) ++ "/cancel", #{}, Opts).

%% A completion's answer lost, or a server error: the token may have been taken.
sent({error, {unreachable, Why}}) -> {error, {outcome_unknown, Why}};
sent({error, {http, S, B}}) when S >= 500 -> {error, {outcome_unknown, {http, S, B}}};
sent(R) -> R.

%% A purchase start to end: a session for Items ([{Sku, Qty}]), its total
%% within max_amount, a token from the signer (a credential provider) scoped
%% to this session, merchant and total, then complete. Opts: signer, max_amount, currency
%% (the max_amount's: a checkout in another currency is canceled),
%% merchant_id, token, approve (fun(Session) -> ok | {error, _}).
-spec buy(string(), [{binary(), pos_integer()}], map()) -> {ok, map()} | {error, term()}.
buy(Base, Items, Opts) ->
    case create(Base, #{<<"line_items">> => [#{<<"id">> => S, <<"quantity">> => Q} || {S, Q} <- Items]}, Opts) of
        {ok, #{<<"id">> := Id, <<"currency">> := Cur, <<"totals">> := Totals} = Sess} ->
            Total = hd([A || #{<<"type">> := <<"total">>, <<"amount">> := A} <- Totals]),
            Approve = maps:get(approve, Opts, fun(_) -> ok end),
            SameCur = case maps:get(currency, Opts, undefined) of
                undefined -> true;
                C -> string:lowercase(C) =:= string:lowercase(Cur)
            end,
            case {SameCur andalso Total =< maps:get(max_amount, Opts), Approve(Sess)} of
                {false, _} when not SameCur -> _ = cancel(Base, Id, Opts), {error, {other_currency, Cur}};
                {false, _} -> _ = cancel(Base, Id, Opts), {error, {over_limit, Total}};
                {true, ok} ->
                    Req = #{<<"provider">> => <<"acp">>, <<"amount">> => Total, <<"currency">> => Cur,
                            <<"merchant">> => maps:get(merchant_id, Opts),
                            <<"checkout_session_id">> => Id, <<"expires_at">> => now_s() + 900},
                    case commerce_signer:payment_token(maps:get(signer, Opts), scoped(Req)) of
                        {ok, #{<<"token">> := Tok}} ->
                            complete(Base, Id, #{<<"payment_data">> =>
                                                     #{<<"handler_id">> => <<"commerce_test_tokens">>,
                                                       <<"instrument">> => #{<<"type">> => <<"card">>,
                                                                             <<"credential">> => #{<<"type">> => <<"spt">>,
                                                                                                   <<"token">> => Tok}}}},
                                     Opts);
                        E -> E
                    end;
                {true, E} -> _ = cancel(Base, Id, Opts), E
            end;
        {ok, Other} -> {error, {unexpected, Other}};
        E -> E
    end.

client(Method, Url, Body, Opts) ->
    H = [{"api-version", binary_to_list(?VERSION)},
         {"idempotency-key", binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(16), lowercase))}]
        ++ [{"authorization", "Bearer " ++ binary_to_list(T)} || T <- [maps:get(token, Opts, undefined)], is_binary(T)],
    commerce_http:request(Method, Url, H, case Body of none -> none; _ -> {json, Body} end, maps:get(timeout, Opts, 60_000)).

s(B) when is_binary(B) -> binary_to_list(B);
s(L) -> L.

%% a token scoped to the merchant when it is known; unscoped (any) otherwise
scoped(#{<<"merchant">> := M} = Req) when M =:= any; M =:= undefined; M =:= null -> maps:remove(<<"merchant">>, Req);
scoped(Req) -> Req.
