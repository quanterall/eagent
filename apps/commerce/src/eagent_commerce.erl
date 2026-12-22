%% eagent_commerce.erl — an instance that sells and buys (apps/commerce: x402,
%% MPP, ACP, UCP). Test networks only; eagent holds no key.
%%
%% Its profile says how, under `commerce`:
%%
%%   "sell": {"catalog": [{"sku", "name", "price", "currency", "decimals", "stock"}],
%%            "protocols": ["x402", "mpp", "acp", "ucp"],
%%            "pay_to": "0x…" (stablecoin payments: x402, MPP evm),
%%            "x402": {"network", "asset", "currencies", "asset_decimals"} (optional: the node's otherwise;
%%                     "averato:test-city" sells AVERa, commerce_avera),
%%            "merchant": {"id", "name", "website"},
%%            "refund_signer": {"url", "token_env"?} (pay_to's key, outside eagent: stablecoin refunds),
%%            "upto": true (x402 "upto" too: a buyer signs for a quantity at most, is sold what is
%%                    in stock, and pays for that only),
%%            "sessions": true (MPP "session" too: a payment channel, a voucher a request; local ledger only),
%%            "shop": {"url", "token_env"?} (another system's shop, commerce_shop_http: its catalog,
%%                    prices, stock and orders are its own; no "catalog" here then)}
%%   "buy":  {"signer": {"url", "token_env"?} (commerce_signer_http: a wallet outside eagent),
%%            "account": "0x…" (the signer's, for stablecoin payments),
%%            "sellers": [{"name", "url", "protocol", "merchant_id"?}] (the only ones it may buy from),
%%            "limits": {"usd": {"per_purchase", "per_day"}, "usdc": {...}} (smallest units),
%%            "auto_approve_below": {"usd": 500} (default none),
%%            "reorder": [{"sku" (its own product), "below", "seller", "buy_sku"? (default sku), "qty"}]}
%%
%% Reordering: an instance that sells and buys restocks itself. When its own
%% stock of sku goes below `below`, it buys qty from the listed seller, as
%% commerce_buy would (quoted, within the limits, the owner approving unless
%% below auto_approve_below). Once a time: a rule orders again only after
%% the stock has been back at `below` or above. The stock rises when a person
%% enters what arrived (the catalog), not when it is paid.
%%
%% Selling: the instance's shop (commerce_shop, context = its id) is served
%% at /commerce/<id>/{x402,mpp,acp,ucp}/... (commerce_handler); each product's
%% stock and the sales are kept here, its catalog seeded from the profile.
%% A sale is on its timeline.
%%
%% Buying: a purchase is quoted first, checked against the limits (per
%% purchase, per day), and then waits for the owner's approval
%% (eagent_approvals, kind commerce), unless below auto_approve_below. The
%% amount approved is the most it pays: a seller asking more then is
%% refused. An instance without an owner does not buy.
%%
%% Tools: commerce_catalog, commerce_sales, commerce_sell (a price or stock
%% change; waits for the owner when there is one), commerce_quote,
%% commerce_buy, commerce_purchases; commerce_discover (a supplier's catalog, by
%% its address) and commerce_add_seller (a new listed seller: always the owner's
%% approval).
-module(eagent_commerce).
-behaviour(gen_server).

-export([start_link/0, valid/1, schemas/0, tool/2, execute/1, rejected/1, secret/0, sell_opts/2]).
-export([quote/3, reserve/2, confirm/3, release/2, unknown/3]).
-export([resolve_order/4, resolve_purchase/4, unknown_orders/1, refund/3, reorder/1]).
-export([sales/1, purchases/1, product/2, overview/1, all/1, csv/3, public_catalog/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(TAB, eagent_commerce).
-define(USDC_BASE_SEPOLIA, <<"0x036cbd53842c5426634e7929541ec2318f3dcf7e">>).
-define(PROTOCOLS, [<<"x402">>, <<"mpp">>, <<"acp">>, <<"ucp">>]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% -- the profile's `commerce` -------------------------------------------------------

-spec valid(term()) -> boolean().
valid(#{} = C) ->
    maps:size(maps:without([<<"sell">>, <<"buy">>], C)) =:= 0
        andalso valid_sell(maps:get(<<"sell">>, C, none))
        andalso valid_buy(maps:get(<<"buy">>, C, none));
valid(_) -> false.

valid_sell(none) -> true;
%% a shop elsewhere (commerce_shop_http): its own catalog, so none here
valid_sell(#{<<"shop">> := #{<<"url">> := U} = Shop} = S) when is_binary(U) ->
    not maps:is_key(<<"catalog">>, S)
        andalso re:run(U, <<"^https?://">>) =/= nomatch
        andalso is_binary(maps:get(<<"token_env">>, Shop, <<"x">>))
        andalso maps:size(maps:without([<<"url">>, <<"token_env">>], Shop)) =:= 0
        %% the rest as any seller's, with no catalog of its own
        andalso valid_sell((maps:remove(<<"shop">>, S))#{<<"catalog">> => []});
valid_sell(#{<<"shop">> := _}) -> false;
valid_sell(#{<<"catalog">> := Cat} = S) when is_list(Cat), length(Cat) =< 200 ->
    lists:all(fun(#{<<"sku">> := Sku, <<"price">> := P} = I) ->
                      is_binary(Sku) andalso re:run(Sku, <<"^[A-Za-z0-9._-]{1,64}$">>) =/= nomatch
                          andalso is_integer(P) andalso P > 0
                          andalso is_integer(maps:get(<<"stock">>, I, 0)) andalso maps:get(<<"stock">>, I, 0) >= 0
                          andalso is_integer(maps:get(<<"decimals">>, I, 2));
                 (_) -> false
              end, Cat)
        andalso lists:all(fun(P) -> lists:member(P, ?PROTOCOLS) end, maps:get(<<"protocols">>, S, ?PROTOCOLS))
        andalso case maps:get(<<"pay_to">>, S, undefined) of
                    undefined -> true;
                    A -> is_binary(A) andalso re:run(A, <<"^0x[0-9a-fA-F]{40}$">>) =/= nomatch
                end
        andalso is_boolean(maps:get(<<"upto">>, S, false))
        andalso is_boolean(maps:get(<<"sessions">>, S, false))
        andalso case maps:get(<<"refund_signer">>, S, none) of
                    none -> true;
                    #{<<"url">> := U} -> is_binary(U);
                    _ -> false
                end
        andalso valid_ap2(maps:get(<<"ap2">>, S, none));
valid_sell(_) -> false.

%% UCP with AP2 mandates: the merchant's key at an external signer (kid, its public
%% jwk), and the keys trusted to sign mandates (a person's, an agent provider's)
valid_ap2(none) -> true;
valid_ap2(#{<<"signer">> := #{<<"url">> := U}, <<"kid">> := K, <<"jwk">> := J, <<"trusted_keys">> := T}) when is_list(T) ->
    is_binary(U) andalso re:run(U, <<"^https?://">>) =/= nomatch andalso is_binary(K) andalso ec_jwk(J)
        andalso length(T) =< 50
        andalso lists:all(fun(#{<<"kid">> := Kid, <<"jwk">> := Jw}) -> is_binary(Kid) andalso ec_jwk(Jw); (_) -> false end, T);
valid_ap2(_) -> false.

ec_jwk(#{<<"kty">> := <<"EC">>, <<"crv">> := <<"P-256">>, <<"x">> := X, <<"y">> := Y}) -> is_binary(X) andalso is_binary(Y);
ec_jwk(_) -> false.

valid_buy(none) -> true;
valid_buy(#{<<"signer">> := #{<<"url">> := U}, <<"sellers">> := Sellers, <<"limits">> := L} = B) when is_list(Sellers), is_map(L) ->
    is_binary(U) andalso re:run(U, <<"^https?://">>) =/= nomatch
        andalso length(Sellers) =< 50
        andalso lists:all(fun(#{<<"name">> := N, <<"url">> := Url, <<"protocol">> := P} = Se) ->
                                  is_binary(N) andalso is_binary(Url) andalso re:run(Url, <<"^https?://">>) =/= nomatch
                                      andalso lists:member(P, ?PROTOCOLS)
                                      %% UCP with AP2: the signer's key that closes a Checkout Mandate, and an open one
                                      andalso lists:all(fun is_binary/1, [V || K <- [<<"mandate_key">>, <<"open_mandate">>,
                                                                                    <<"merchant_id">>],
                                                                              V <- [maps:get(K, Se, <<>>)]]);
                             (_) -> false
                          end, Sellers)
        andalso maps:size(L) > 0
        andalso lists:all(fun(#{<<"per_purchase">> := PP, <<"per_day">> := PD}) ->
                                  is_integer(PP) andalso PP > 0 andalso is_integer(PD) andalso PD >= PP;
                             (_) -> false
                          end, maps:values(L))
        andalso case maps:get(<<"reorder">>, B, []) of
                    R when is_list(R), length(R) =< 50 ->
                        Names = [N || #{<<"name">> := N} <- Sellers],
                        lists:all(fun(#{<<"sku">> := Sku, <<"below">> := Below, <<"seller">> := Se, <<"qty">> := Q} = Rule) ->
                                          is_binary(Sku) andalso is_integer(Below) andalso Below > 0
                                              andalso lists:member(Se, Names) andalso is_integer(Q) andalso Q > 0 andalso Q =< 10_000
                                              andalso is_binary(maps:get(<<"buy_sku">>, Rule, Sku));
                                     (_) -> false
                                  end, R);
                    _ -> false
                end;
valid_buy(_) -> false.

%% -- the shop (commerce_shop, context: the instance id) ------------------------------------

%% With a shop elsewhere (sell.shop): its quote, its hold, its sale; the sale is
%% recorded here too (overview, CSV, refunds), its stock is not.
quote(Inst, Sku, Qty) ->
    case remote_shop(Inst) of
        {ok, Shop} -> commerce_shop_http:quote(Shop, Sku, Qty);
        none -> gen_server:call(?MODULE, {quote, Inst, Sku, Qty})
    end.
reserve(Inst, Order) ->
    case remote_shop(Inst) of
        {ok, Shop} ->
            case commerce_shop_http:reserve(Shop, Order) of
                {ok, Res} -> ok = gen_server:call(?MODULE, {remote_hold, Inst, Res}), {ok, Res};
                E -> E
            end;
        none -> gen_server:call(?MODULE, {reserve, Inst, Order})
    end.
confirm(Inst, Id, Receipt) ->
    case remote_shop(Inst) of
        {ok, Shop} ->
            case commerce_shop_http:confirm(Shop, Id, Receipt) of
                {ok, _} -> gen_server:call(?MODULE, {remote_sale, Inst, Id, Receipt});
                E -> _ = gen_server:call(?MODULE, {release, Inst, Id}), E
            end;
        none -> after_stock(Inst, gen_server:call(?MODULE, {confirm, Inst, Id, Receipt}))
    end.
release(Inst, Id) ->
    _ = case remote_shop(Inst) of
        {ok, Shop} -> commerce_shop_http:release(Shop, Id);
        none -> ok
    end,
    gen_server:call(?MODULE, {release, Inst, Id}).
%% A held order whose payment may have gone through (commerce_shop): kept held, on disk, until a person decides.
unknown(Inst, Id, Why) ->
    _ = case remote_shop(Inst) of
        {ok, Shop} -> commerce_shop_http:unknown(Shop, Id, Why);
        none -> ok
    end,
    gen_server:call(?MODULE, {unknown, Inst, Id, Why}).

%% The instance's shop elsewhere, if its profile names one: #{url, token}
-spec remote_shop(binary()) -> {ok, commerce_shop_http:ctx()} | none.
remote_shop(Inst) ->
    case catch device_profiles:get_profile(Inst) of
        {ok, #{<<"commerce">> := #{<<"sell">> := #{<<"shop">> := #{<<"url">> := U} = Shop}}}} ->
            Token = case maps:get(<<"token_env">>, Shop, undefined) of
                E when is_binary(E) -> case os:getenv(binary_to_list(E)) of false -> undefined; T -> list_to_binary(T) end;
                _ -> undefined
            end,
            {ok, maps:filter(fun(_, V) -> V =/= undefined end, #{url => U, token => Token})};
        _ -> none
    end.

-spec unknown_orders(binary()) -> [map()].
unknown_orders(Inst) -> newest([O || {{unknown, I, _}, O} <- ets:tab2list(?TAB), I =:= Inst]).

%% A person's decision, from the chain: paid (the sale recorded, the stock taken) or
%% not_paid (let go). By: who decided; Note: what they saw (a transaction hash).
-spec resolve_order(binary(), binary(), paid | not_paid, map()) -> {ok, map()} | {error, not_found}.
resolve_order(Inst, Id, Outcome, Who) ->
    case remote_shop(Inst) of
        {ok, Shop} ->
            %% the shop's hold first: paid, its sale; not paid, its goods back
            R = case Outcome of
                paid -> commerce_shop_http:confirm(Shop, Id, #{<<"resolved">> => maps:get(by, Who, null)});
                not_paid -> commerce_shop_http:release(Shop, Id)
            end,
            case R of
                {error, Why} -> {error, {shop, Why}};
                _ -> gen_server:call(?MODULE, {resolve, Inst, Id, Outcome, Who#{remote => true}})
            end;
        none -> after_stock(Inst, gen_server:call(?MODULE, {resolve, Inst, Id, Outcome, Who}))
    end.

%% A person gives money back for a sale (never an instance: no tool does this).
%% The money goes back the way it came:
%%   - a card-style charge (ACP, UCP, MPP stripe): refunded by its PSP (the ledger);
%%   - a stablecoin payment (x402, MPP evm): a transfer from pay_to to the payer,
%%     signed by the seller's refund_signer and settled as a payment;
%%   - or paid outside eagent: R has the transaction (a hash), and it is recorded.
%% R: #{amount (minor units; default what is left), reason, by, restock (units back
%% in stock, default 0), transaction?}. Never more than was paid, in all: an amount
%% being refunded counts until its answer comes. A transfer whose answer is lost
%% counts as refunded (outcome_unknown): check the chain before giving more.
-spec refund(binary(), binary(), map()) -> {ok, map()} | {error, binary()}.
refund(Inst, Order, #{restock := N} = R) when is_integer(N), N > 0 ->
    %% a shop elsewhere keeps its own stock: it takes goods back itself
    case remote_shop(Inst) of
        {ok, _} -> {error, <<"restock: the goods are the shop's (sell.shop); it takes them back itself">>};
        none -> refund1(Inst, Order, R)
    end;
refund(Inst, Order, R) -> refund1(Inst, Order, R).

refund1(Inst, Order, R) ->
    case gen_server:call(?MODULE, {refund_begin, Inst, Order, maps:get(amount, R, all), maps:get(restock, R, 0)}) of
        {ok, Amount, Sale} ->
            Res = try money_back(Inst, Sale, Amount, R)
                  catch throw:{error, Why} -> {error, Why};
                        C:E -> {error, fmt({C, E})}
                  end,
            after_stock(Inst, gen_server:call(?MODULE, {refund_end, Inst, Order, Amount, Res,
                                      maps:with([reason, by, restock], R#{restock => maps:get(restock, R, 0)})}));
        {error, Why} -> {error, Why}
    end.

money_back(_, _, _, #{transaction := Tx}) when is_binary(Tx), Tx =/= <<>> -> {ok, #{paid_outside => Tx}};
money_back(Inst, #{receipt := Rc} = Sale, Amount, _) ->
    case {get_any([<<"charge">>, charge], Rc), stable_payer(Sale)} of
        {Charge, _} when is_binary(Charge) ->
            case commerce_rails:backend() of
                {module, M} ->
                    case erlang:function_exported(M, refund, 3) of
                        true -> M:refund(token, Charge, Amount);
                        false -> {error, <<"this payment backend does not refund">>}
                    end;
                _ -> commerce_ledger:refund_charge(Charge, Amount)
            end;
        {_, {ok, Network, Payer}} ->
            Sell = case catch device_profiles:get_profile(Inst) of
                {ok, #{<<"commerce">> := #{<<"sell">> := S}}} -> S;
                _ -> #{}
            end,
            case {maps:get(<<"refund_signer">>, Sell, none), maps:get(<<"pay_to">>, Sell, null)} of
                {#{} = RS, From} when is_binary(From) ->
                    Units = case commerce_x402:payable(#{total => Amount, currency => maps:get(currency, Sale, <<"USD">>),
                                                         decimals => maps:get(decimals, Sale, 2)}, #{}) of
                        {ok, N} -> N;
                        {error, NotPayable} -> throw({error, fmt(NotPayable)})
                    end,
                    case commerce_x402:transfer(Payer, Units, #{signer => signer_of(RS), account => From, network => Network}) of
                        {ok, Tx} -> {ok, #{transaction => Tx, to => Payer, network => Network}};
                        {unknown, Why} -> {unknown, Why};
                        {error, Why} -> {error, Why}
                    end;
                _ -> {error, <<"a stablecoin refund needs the seller's refund_signer and pay_to; "
                               "or pay it back yourself and give its transaction">>}
            end;
        _ -> {error, <<"how it was paid is not known (decided by a person): pay it back yourself and give its transaction">>}
    end;
money_back(_, _, _, _) -> {error, <<"no receipt: pay it back yourself and give its transaction">>}.

get_any(Ks, M) -> case [V || K <- Ks, V <- [maps:get(K, M, undefined)], V =/= undefined] of [V | _] -> V; [] -> undefined end.

%% who paid a stablecoin sale, and on which network: x402's settlement, or MPP evm's buyer (did:pkh)
stable_payer(#{receipt := Rc} = Sale) ->
    case {get_any([<<"transaction">>, transaction], Rc), get_any([<<"method">>], Rc)} of
        {Tx, _} when is_binary(Tx) ->
            case {get_any([<<"payer">>, payer], Rc), get_any([<<"network">>, network], Rc)} of
                {P, N} when is_binary(P), is_binary(N) -> {ok, N, P};
                {P, _} when is_binary(P) -> {ok, <<"eip155:84532">>, P};
                _ -> error
            end;
        {_, <<"evm">>} ->
            case maps:get(buyer, Sale, <<>>) of
                <<"did:pkh:", Rest/binary>> ->
                    case binary:split(Rest, <<":">>, [global]) of
                        [Ns, Chain, Addr] -> {ok, <<Ns/binary, ":", Chain/binary>>, Addr};
                        _ -> error
                    end;
                <<"0x", _/binary>> = A -> {ok, <<"eip155:84532">>, A};
                _ -> error
            end;
        _ -> error
    end.

%% -- reordering -------------------------------------------------------------------------

%% After the stock changed: its rules looked at, apart (a purchase is an HTTP call).
after_stock(Inst, R) ->
    _ = case R of
        {ok, _} -> spawn(fun() -> catch reorder(Inst) end);
        _ -> ok
    end,
    R.

%% Each rule of the instance's commerce.buy.reorder: below its level and not
%% ordered since it was last at it, a purchase; at it or above, ready again.
%% -> [{Sku, Result}] for the rules that ordered
-spec reorder(binary()) -> [{binary(), term()}].
reorder(Inst) ->
    case catch device_profiles:get_profile(Inst) of
        {ok, #{<<"commerce">> := #{<<"buy">> := #{<<"reorder">> := Rules}}} = P} when Rules =/= [] ->
            lists:append([reorder_rule(Inst, P, Rule) || Rule <- Rules]);
        _ -> []
    end.

reorder_rule(Inst, P, #{<<"sku">> := Sku, <<"below">> := Below, <<"seller">> := Seller, <<"qty">> := Qty} = Rule) ->
    case product(Inst, Sku) of
        {ok, #{<<"available">> := Avail}} when Avail >= Below ->
            ok = gen_server:call(?MODULE, {reorder_ready, Inst, Sku}),
            [];
        {ok, #{<<"available">> := Avail}} ->
            %% claimed once, atomically: two sales at once order once
            case gen_server:call(?MODULE, {reorder_claim, Inst, Sku}) of
                taken -> [];
                claimed ->
                    BuySku = maps:get(<<"buy_sku">>, Rule, Sku),
                    Note = iolist_to_binary(["reorder: ", Sku, " is down to ", integer_to_binary(Avail), ", below ",
                                             integer_to_binary(Below)]),
                    R = try run(commerce_buy, #{<<"seller">> => Seller, <<"sku">> => BuySku, <<"qty">> => Qty, <<"note">> => Note}, Inst, P)
                        catch throw:{error, _} = E -> E
                        end,
                    _ = catch eagent_events:emit(<<"commerce.reorder">>, Inst,
                                                 #{sku => Sku, available => Avail, below => Below, seller => Seller, qty => Qty,
                                                   result => case R of {ok, #{<<"status">> := St}} -> St; {error, W} -> reason(W) end}),
                    gen_server:call(?MODULE, {reorder_result, Inst, Sku, R}),
                    [{Sku, R}]
            end;
        _ -> []
    end.

%% The buyer's side: a purchase whose outcome was unknown, now known.
-spec resolve_purchase(binary(), binary(), paid | not_paid, map()) -> {ok, map()} | {error, not_found | not_unknown}.
resolve_purchase(Inst, PId, Outcome, Who) ->
    case [P || P <- purchases(Inst), maps:get(id, P) =:= PId] of
        [#{status := <<"outcome_unknown">>}] ->
            Status = case Outcome of paid -> <<"paid">>; not_paid -> <<"failed">> end,
            ok = update_purchase(Inst, PId, #{status => Status, resolved => Who#{at => now_ms()}}),
            _ = catch eagent_events:emit(<<"commerce.purchase">>, Inst, #{id => PId, status => Status, resolved => Who}),
            {ok, hd([P || P <- purchases(Inst), maps:get(id, P) =:= PId])};
        [_] -> {error, not_unknown};
        [] -> {error, not_found}
    end.

-spec product(binary(), binary()) -> {ok, map()} | error.
product(Inst, Sku) -> gen_server:call(?MODULE, {product, Inst, Sku}).

%% What an instance sells and buys, for its owner and the dashboard
%% (GET /api/v1/instances/:id/commerce): the catalog with its stock, the last
%% sales and purchases.
%% What an instance sells, for anyone looking for a supplier (GET /commerce/:id):
%% no stock figures beyond what is available, no sales, no payee.
-spec public_catalog(binary()) -> {ok, map()} | {error, binary()}.
public_catalog(Id) ->
    case catch device_profiles:get_profile(Id) of
        {ok, #{<<"commerce">> := #{<<"sell">> := _}} = P} ->
            {ok, #{<<"products">> := Ps, <<"protocols">> := Prs}} = run(commerce_catalog, #{}, Id, P),
            {ok, #{<<"instance">> => Id, <<"name">> => maps:get(<<"name">>, P, Id),
                   <<"products">> => [maps:with([<<"sku">>, <<"name">>, <<"price">>, <<"currency">>, <<"decimals">>, <<"available">>], X)
                                      || X <- Ps],
                   <<"protocols">> => Prs}};
        _ -> {error, <<"this instance sells nothing">>}
    end.

-spec overview(binary()) -> {ok, map()} | {error, not_found}.
overview(Id) ->
    case catch device_profiles:get_profile(Id) of
        {ok, P} ->
            Catalog = try run(commerce_catalog, #{}, Id, P) of {ok, C} -> C catch throw:{error, _} -> null end,
            Buys = maps:is_key(<<"buy">>, maps:get(<<"commerce">>, P, #{})),
            {ok, #{<<"instance">> => Id, <<"sells">> => Catalog,
                   <<"sales">> => [view(S) || S <- lists:sublist(sales(Id), 50)],
                   %% orders whose payment may have gone through: for a person to decide
                   <<"unknown">> => [view(U) || U <- unknown_orders(Id)],
                   <<"buys">> => Buys,
                   <<"purchases">> => [view(X) || X <- lists:sublist(purchases(Id), 50)],
                   %% its reorder rules, and when each last ordered (null: ready)
                   <<"reorder">> => [R#{<<"ordered">> => case ets:lookup(?TAB, {reorder, Id, Sku}) of
                                                            [{_, #{at := At}}] -> At;
                                                            [] -> null
                                                        end}
                                     || #{<<"sku">> := Sku} = R <- maps:get(<<"reorder">>, maps:get(<<"buy">>, maps:get(<<"commerce">>, P, #{}), #{}), [])]}};
        _ -> {error, not_found}
    end.

%% Every instance that sells or buys, for the dashboard's commerce page: each one's
%% overview and a summary (sales today and over 7 days, purchases paid today, each
%% by currency; purchases awaiting approval; orders and purchases awaiting a
%% decision; products low on stock). Scope: all, or {prefix, P} (a client team's).
-spec all(all | {prefix, binary()}) -> [map()].
all(Scope) ->
    Now = now_ms(),
    Day = Now - 86_400_000, Week = Now - 7 * 86_400_000,
    [begin
         {ok, O} = overview(Id),
         Sales = maps:get(<<"sales">>, O),
         Purchases = maps:get(<<"purchases">>, O),
         Products = case maps:get(<<"sells">>, O) of #{<<"products">> := Ps} -> Ps; _ -> [] end,
         O#{<<"name">> => maps:get(<<"name">>, P),
            <<"summary">> => #{
                <<"sales_today">> => by_currency([net(S) || S <- Sales, maps:get(<<"at">>, S, 0) >= Day], <<"net">>),
                <<"sales_7d">> => by_currency([net(S) || S <- Sales, maps:get(<<"at">>, S, 0) >= Week], <<"net">>),
                <<"spent_today">> => by_currency([X || X <- Purchases, maps:get(<<"at">>, X, 0) >= Day,
                                                       maps:get(<<"status">>, X, null) =:= <<"paid">>], <<"amount">>),
                <<"awaiting_approval">> => length([X || #{<<"status">> := <<"awaiting_approval">>} = X <- Purchases]),
                <<"awaiting_decision">> => length(maps:get(<<"unknown">>, O))
                                           + length([X || #{<<"status">> := <<"outcome_unknown">>} = X <- Purchases]),
                <<"low_stock">> => [maps:get(<<"sku">>, Pr) || Pr <- Products, maps:get(<<"available">>, Pr, 1) =< 2],
                %% the last 30 days, oldest first: what it sold and what it paid, by currency (all of them, not the last 50)
                <<"daily">> => daily(Id, Now)}}
     end || #{<<"id">> := Id} = P <- device_profiles:list_profiles(),
            eagent_scope:match(Scope, Id),
            {ok, Prof} <- [catch device_profiles:get_profile(Id)],
            map_size(maps:get(<<"commerce">>, Prof, #{})) > 0].

%% Sales or purchases as CSV, for accounting: every one (not the last 50), oldest first,
%% of the instances in Scope, between From and To (unix ms, inclusive; undefined: open).
%% Amounts in the smallest unit and as a decimal. A cell starting with = + - @ is
%% prefixed with ' so a spreadsheet shows it rather than running it.
-spec csv(sales | purchases, all | {prefix, binary()} | {instance, binary()}, {integer() | undefined, integer() | undefined}) -> iodata().
csv(What, Scope, {From, To}) ->
    Ids = [Id || #{<<"id">> := Id} <- device_profiles:list_profiles(),
                 case Scope of {instance, I} -> Id =:= I; _ -> eagent_scope:match(Scope, Id) end],
    In = fun(At) -> (From =:= undefined orelse At >= From) andalso (To =:= undefined orelse At =< To) end,
    Rows = lists:sort(fun({A, _, _}, {B, _, _}) -> A =< B end,
                      [{maps:get(at, X, 0), Id, X} || Id <- Ids, X <- case What of sales -> sales(Id); purchases -> purchases(Id) end,
                                                     In(maps:get(at, X, 0))]),
    {Head, Line} = case What of
        sales ->
            {[<<"date">>, <<"instance">>, <<"order">>, <<"product">>, <<"qty">>, <<"unit_price_minor">>, <<"total_minor">>,
              <<"total">>, <<"currency">>, <<"buyer">>, <<"receipt">>, <<"refunded_minor">>],
             fun(At, Id, S) ->
                 Cur = to_bin(maps:get(currency, S, <<>>)),
                 [iso(At), Id, maps:get(order, S, <<>>), maps:get(product, S, <<>>), maps:get(qty, S, 0), maps:get(price, S, 0),
                  maps:get(total, S, 0), decimal(maps:get(total, S, 0), Cur), Cur, maps:get(buyer, S, <<>>),
                  receipt_ref(maps:get(receipt, S, #{})), maps:get(refunded, S, 0)]
             end};
        purchases ->
            {[<<"date">>, <<"instance">>, <<"purchase">>, <<"seller">>, <<"items">>, <<"amount_minor">>, <<"amount">>,
              <<"currency">>, <<"status">>, <<"note">>, <<"receipt">>, <<"error">>],
             fun(At, Id, P) ->
                 Cur = to_bin(maps:get(currency, P, <<>>)),
                 [iso(At), Id, maps:get(id, P, <<>>), maps:get(seller, P, <<>>),
                  iolist_to_binary([to_bin(maps:get(qty, P, <<>>)), <<" x ">>, to_bin(maps:get(sku, P, <<>>))]),
                  maps:get(amount, P, 0), decimal(maps:get(amount, P, 0), Cur), Cur, maps:get(status, P, <<>>),
                  maps:get(note, P, <<>>), receipt_ref(maps:get(receipt, P, #{})),
                  case maps:get(error, P, null) of null -> null; E -> reason(E) end]
             end}
    end,
    [csv_line(Head) | [csv_line(Line(At, Id, X)) || {At, Id, X} <- Rows]].

csv_line(Cells) -> [lists:join(<<",">>, [cell(C) || C <- Cells]), <<"\r\n">>].

cell(null) -> <<>>;
cell(I) when is_integer(I) -> integer_to_binary(I);
cell(B0) ->
    B = to_bin(B0),
    Safe = case B of <<C, _/binary>> when C =:= $=; C =:= $+; C =:= $-; C =:= $@ -> <<"'", B/binary>>; _ -> B end,
    case binary:match(Safe, [<<",">>, <<"\"">>, <<"\n">>, <<"\r">>]) of
        nomatch -> Safe;
        _ -> [$", binary:replace(Safe, <<"\"">>, <<"\"\"">>, [global]), $"]
    end.

iso(Ms) -> list_to_binary(calendar:system_time_to_rfc3339(Ms, [{unit, millisecond}, {offset, "Z"}])).

%% minor units as a decimal: USDC six places, the rest two
decimal(N, Cur) when is_integer(N) ->
    D = case string:lowercase(Cur) of <<"usdc">> -> 6; _ -> 2 end,
    P = trunc(math:pow(10, D)),
    iolist_to_binary(io_lib:format("~s~b.~*..0b", [case N < 0 of true -> "-"; false -> "" end, abs(N) div P, D, abs(N) rem P]));
decimal(_, _) -> <<>>.

%% what identifies the payment: a transaction, a charge, a reference, or who decided it
receipt_ref(#{} = R) ->
    hd([V || K <- [<<"transaction">>, <<"reference">>, <<"charge">>, transaction, reference, charge],
             V <- [maps:get(K, R, undefined)], is_binary(V)] ++
       [case R of #{resolved := #{by := By}} -> <<"decided by ", (to_bin(By))/binary>>; _ -> <<>> end]);
receipt_ref(_) -> <<>>.

daily(Id, Now) ->
    Day = fun(Ms) -> list_to_binary(calendar:system_time_to_rfc3339(Ms div 1000, [{offset, "Z"}, {unit, second}])) end,
    Days = [binary:part(Day(Now - N * 86_400_000), 0, 10) || N <- lists:seq(29, 0, -1)],
    Sum = fun(L, Field) ->
              lists:foldl(fun(X, Acc) ->
                              K = binary:part(Day(maps:get(at, X, 0)), 0, 10),
                              C = string:lowercase(to_bin(maps:get(currency, X, <<"?">>))),
                              maps:update_with({K, C}, fun(V) -> V + maps:get(Field, X, 0) end, maps:get(Field, X, 0), Acc)
                          end, #{}, L)
          end,
    %% net of refunds, on the day of the sale
    S = Sum([X#{net => maps:get(total, X, 0) - maps:get(refunded, X, 0)} || X <- sales(Id)], net),
    P = Sum([X || X <- purchases(Id), maps:get(status, X, null) =:= <<"paid">>], amount),
    Of = fun(M, D) -> maps:from_list([{C, V} || {{D1, C}, V} <- maps:to_list(M), D1 =:= D]) end,
    [#{<<"day">> => D, <<"sales">> => Of(S, D), <<"spent">> => Of(P, D)} || D <- Days].

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A);
to_bin(T) -> fmt(T).

net(S) -> S#{<<"net">> => maps:get(<<"total">>, S, 0) - maps:get(<<"refunded">>, S, 0)}.

by_currency(L, Field) ->
    lists:foldl(fun(X, Acc) ->
                    C = string:lowercase(maps:get(<<"currency">>, X, <<"?">>)),
                    maps:update_with(C, fun(V) -> V + maps:get(Field, X, 0) end, maps:get(Field, X, 0), Acc)
                end, #{}, L).

-spec sales(binary()) -> [map()].
sales(Inst) -> newest([S || {{sale, I, _}, S} <- ets:tab2list(?TAB), I =:= Inst]).

-spec purchases(binary()) -> [map()].
purchases(Inst) -> newest([P || {{purchase, I, _}, P} <- ets:tab2list(?TAB), I =:= Inst]).

newest(L) -> lists:sort(fun(A, B) -> maps:get(at, A) >= maps:get(at, B) end, L).

%% The options a protocol's seller endpoint is run with, for this instance.
-spec sell_opts(binary(), binary()) -> {ok, map()} | {error, binary()}.
sell_opts(Inst, Protocol) ->
    case catch device_profiles:get_profile(Inst) of
        {ok, #{<<"commerce">> := #{<<"sell">> := S}}} ->
            case lists:member(Protocol, maps:get(<<"protocols">>, S, ?PROTOCOLS)) of
                false -> {error, <<"this instance does not sell over ", Protocol/binary>>};
                true ->
                    M = maps:get(<<"merchant">>, S, #{<<"id">> => Inst, <<"name">> => Inst}),
                    Opts = #{shop => {?MODULE, Inst}, merchant => M#{id => maps:get(<<"id">>, M, Inst)},
                             pay_to => maps:get(<<"pay_to">>, S, null), realm => Inst, secret => secret(),
                             upto => maps:get(<<"upto">>, S, false), sessions => maps:get(<<"sessions">>, S, false),
                             methods => [<<"evm">> || maps:is_key(<<"pay_to">>, S)] ++ [<<"stripe">>],
                             network_id => maps:get(<<"id">>, M, Inst)},
                    Opts1 = maps:merge(Opts, x402_opts(maps:get(<<"x402">>, S, #{}))),
                    %% UCP: with AP2 mandates when the profile says how
                    case {Protocol, maps:get(<<"ap2">>, S, none)} of
                        {<<"ucp">>, #{<<"kid">> := Kid, <<"jwk">> := Jwk, <<"trusted_keys">> := T} = A} ->
                            try signer_of(maps:get(<<"signer">>, A)) of
                                Signer ->
                                    {ok, Opts1#{ap2 => #{signer => Signer, kid => Kid, jwk => Jwk,
                                                        issuer_key => fun(H, _) -> trusted(maps:get(<<"kid">>, H, null), T) end}}}
                            catch throw:{error, Why} -> {error, Why}
                            end;
                        _ -> {ok, Opts1}
                    end
            end;
        {ok, _} -> {error, <<"this instance sells nothing">>};
        _ -> {error, <<"no such instance">>}
    end.

%% A seller's own x402 settings (`commerce.sell.x402`): network, asset, currencies, asset_decimals;
%% the node's (the commerce app's `x402` env) otherwise. An Averato network sells AVERa in its
%% millionths unless the profile says otherwise (commerce_avera), and only AVERa: a USD price is
%% never charged as AVERa.
x402_opts(X) when is_map(X) ->
    Net = maps:get(<<"network">>, X, undefined),
    Base = case is_binary(Net) andalso commerce_avera:network(Net) of
        true -> #{network => Net, asset => <<"AVERa">>, currencies => [<<"AVERa">>], asset_decimals => 6, extra => #{}};
        false -> maps:from_list([{network, Net} || is_binary(Net)])
    end,
    maps:merge(Base, maps:from_list([{K, V} || {J, K} <- [{<<"asset">>, asset}, {<<"currencies">>, currencies},
                                                          {<<"asset_decimals">>, asset_decimals}],
                                               V <- [maps:get(J, X, undefined)], V =/= undefined]));
x402_opts(_) -> #{}.

%% The node's key for MPP's challenge binding (an HMAC key, not a signing
%% key): made once, kept in the data directory.
-spec secret() -> binary().
secret() ->
    case persistent_term:get({?MODULE, secret}, undefined) of
        undefined ->
            File = filename:join(os:getenv("AGENTS_DATA_DIR", "data"), "commerce_secret"),
            S = case file:read_file(File) of
                {ok, <<B:32/binary, _/binary>>} -> B;
                _ ->
                    B = crypto:strong_rand_bytes(32),
                    ok = filelib:ensure_dir(File),
                    _ = file:write_file(File, B),
                    _ = file:change_mode(File, 8#600),
                    B
            end,
            persistent_term:put({?MODULE, secret}, S),
            S;
        S -> S
    end.

%% -- the tools ----------------------------------------------------------------------------------

schemas() ->
    Str = #{<<"type">> => <<"string">>},
    Int = #{<<"type">> => <<"integer">>},
    %% several products at once, instead of sku and qty
    Items = #{<<"type">> => <<"array">>, <<"description">> => <<"several products: [{sku, qty}] (checkout sellers: acp, ucp)">>,
              <<"items">> => #{<<"type">> => <<"object">>, <<"properties">> => #{<<"sku">> => Str, <<"qty">> => Int},
                               <<"required">> => [<<"sku">>]}},
    S = fun(Name, Desc, Props, Req) ->
            #{<<"name">> => Name, <<"description">> => Desc,
              <<"parameters">> => #{<<"type">> => <<"object">>, <<"properties">> => Props, <<"required">> => Req}}
        end,
    #{commerce_catalog => S(<<"commerce_catalog">>,
        <<"What you sell: each product's price, stock and what is held for payments in progress, the protocols "
          "buyers can use and the addresses they buy at.">>, #{}, []),
      commerce_sales => S(<<"commerce_sales">>,
        <<"Your sales, newest first: product, quantity, total, buyer, payment receipt.">>,
        #{<<"limit">> => Int}, []),
      commerce_sell => S(<<"commerce_sell">>,
        <<"Change what you sell: a product's price (smallest unit, e.g. cents) or its stock, or a new product. "
          "With an owner, the change waits for their approval. Say why in note.">>,
        #{<<"sku">> => Str, <<"name">> => Str, <<"price">> => Int, <<"stock">> => Int, <<"note">> => Str}, [<<"sku">>]),
      commerce_quote => S(<<"commerce_quote">>,
        <<"Ask one of your listed sellers what a product, or several (items), costs, without buying: the amount and "
          "currency of the whole.">>,
        #{<<"seller">> => Str#{<<"description">> => <<"the name of one of your listed sellers">>},
          <<"sku">> => Str, <<"qty">> => Int, <<"items">> => Items}, [<<"seller">>]),
      commerce_buy => S(<<"commerce_buy">>,
        <<"Buy from one of your listed sellers, within your limits. It is quoted first; your owner approves "
          "(unless it is small enough to be approved by your settings), and you are never charged more than "
          "the amount approved. Several products at once (items) from a checkout seller (ACP, UCP): one payment, "
          "all or nothing. Only buy what your owner asked for or clearly needs; say why in note.">>,
        #{<<"seller">> => Str, <<"sku">> => Str, <<"qty">> => Int, <<"items">> => Items, <<"note">> => Str,
          <<"up_to">> => #{<<"type">> => <<"boolean">>,
                           <<"description">> => <<"x402 sellers selling 'upto': qty is the most; you get and pay for what it has">>}},
        [<<"seller">>, <<"note">>]),
      commerce_discover => S(<<"commerce_discover">>,
        <<"Look at a supplier you are not listed to buy from yet, by its address: an eagent instance's catalog "
          "(/commerce/<id>), or a UCP merchant's base URL. Its products, prices, what is available, and the protocols "
          "it sells over. Nothing is bought; to buy from it, ask for it to be added (commerce_add_seller).">>,
        #{<<"url">> => Str}, [<<"url">>]),
      commerce_add_seller => S(<<"commerce_add_seller">>,
        <<"Ask your owner to add a supplier to your listed sellers (found with commerce_discover): a short name, "
          "the address to buy at for one protocol (x402, mpp, acp or ucp), and why. Nothing changes until your owner "
          "approves.">>,
        #{<<"name">> => Str, <<"url">> => Str, <<"protocol">> => Str, <<"note">> => Str},
        [<<"name">>, <<"url">>, <<"protocol">>, <<"note">>]),
      commerce_purchases => S(<<"commerce_purchases">>,
        <<"Your purchases and their state: awaiting approval, paid (with the receipt), refused, failed.">>,
        #{<<"limit">> => Int}, [])}.

tool(Name, Args) ->
    case get(eagent_agent_id) of
        <<"profile-", Id/binary>> ->
            case device_profiles:get_profile(Id) of
                {ok, P} -> try run(Name, Args, Id, P) catch throw:{error, _} = E -> E end;
                _ -> {error, <<"this instance has no profile">>}
            end;
        _ -> {error, iolist_to_binary([atom_to_list(Name), " is only for eagent instances"])}
    end.

%% the instance's own products: the profile's catalog, and those added since
local_products(Id, Sell) ->
    [view_product(Id, Sku) || #{<<"sku">> := Sku} <- maps:get(<<"catalog">>, Sell, [])] ++
        [Pr || {{product, I, Sku}, Pr} <- ets:tab2list(?TAB), I =:= Id,
               not lists:any(fun(#{<<"sku">> := S}) -> S =:= Sku end, maps:get(<<"catalog">>, Sell, []))].

run(commerce_catalog, _A, Id, P) ->
    Sell = sell_cfg(P),
    Products = case remote_shop(Id) of
        {ok, Shop} ->
            case commerce_shop_http:catalog(Shop) of
                {ok, Ps} -> Ps;
                {error, Why} -> throw({error, iolist_to_binary(["commerce_catalog: the shop did not answer: ", fmt(Why)])})
            end;
        none -> local_products(Id, Sell)
    end,
    {ok, #{<<"products">> => [maps:without([held], X) || X <- Products],
           <<"protocols">> => maps:get(<<"protocols">>, Sell, ?PROTOCOLS),
           <<"endpoints">> => #{Pr => <<"/commerce/", Id/binary, "/", Pr/binary>>
                                || Pr <- maps:get(<<"protocols">>, Sell, ?PROTOCOLS)}}};
run(commerce_sales, A, Id, _P) ->
    {ok, #{<<"sales">> => [view(S) || S <- lists:sublist(sales(Id), clamp(maps:get(<<"limit">>, A, 20)))]}};
run(commerce_purchases, A, Id, _P) ->
    {ok, #{<<"purchases">> => [view(S) || S <- lists:sublist(purchases(Id), clamp(maps:get(<<"limit">>, A, 20)))]}};
run(commerce_sell, _A, Id, P) when is_map_key(<<"shop">>, map_get(<<"sell">>, map_get(<<"commerce">>, P))) ->
    _ = Id,
    throw({error, <<"commerce_sell: this instance sells from another system's shop; its prices and stock are that shop's">>});
run(commerce_sell, A, Id, P) ->
    _ = sell_cfg(P),
    Sku = text(<<"sku">>, A),
    Change = maps:with([<<"name">>, <<"price">>, <<"stock">>], A),
    map_size(Change) > 0 orelse throw({error, <<"commerce_sell: price, stock or name to change">>}),
    [throw({error, <<"commerce_sell: price and stock are whole numbers, price above 0">>})
     || {K, V} <- maps:to_list(Change), K =/= <<"name">>, not (is_integer(V) andalso V >= 0)],
    maps:get(<<"price">>, Change, 1) > 0 orelse throw({error, <<"commerce_sell: a price above 0">>}),
    Action = #{<<"op">> => <<"sell">>, <<"instance">> => Id, <<"sku">> => Sku, <<"change">> => Change},
    Summary = iolist_to_binary(["change ", Sku, ": ", lists:join(<<", ">>, [[K, " ", fmt(V)] || {K, V} <- maps:to_list(Change)]),
                                [[" (", N, ")"] || N <- [maps:get(<<"note">>, A, undefined)], is_binary(N)]]),
    case eagent_approvals:policy(P) of
        #{writes := true} -> wait(Id, Action, Summary);
        _ -> execute(Action)
    end;
run(commerce_quote, A, _Id, P) ->
    Seller = seller(buy_cfg(P), text(<<"seller">>, A)),
    case quote_from(Seller, items(A, Seller)) of
        {ok, Q} -> {ok, Q#{<<"seller">> => maps:get(<<"name">>, Seller)}};
        {error, Why} -> {error, iolist_to_binary(["commerce_quote: ", fmt(Why)])}
    end;
run(commerce_buy, A, Id, P) ->
    Buy = buy_cfg(P),
    case eagent_approvals:policy(P) of
        #{owner := null} -> throw({error, <<"commerce_buy: an instance without an owner does not buy">>});
        _ -> ok
    end,
    Seller = seller(Buy, text(<<"seller">>, A)),
    Items = items(A, Seller),
    Note = text(<<"note">>, A),
    UpTo = maps:get(<<"up_to">>, A, false) =:= true,
    UpTo andalso (maps:get(<<"protocol">>, Seller) =/= <<"x402">> orelse length(Items) =/= 1)
        andalso throw({error, <<"commerce_buy: up_to is for one product from an x402 seller">>}),
    {ok, #{<<"amount">> := Amt, <<"currency">> := Cur} = Q} = case quote_from(Seller, Items) of
        {ok, _} = Ok -> Ok;
        {error, Why} -> throw({error, iolist_to_binary(["commerce_buy: no quote: ", fmt(Why)])})
    end,
    #{<<"per_purchase">> := PP, <<"per_day">> := PD} = case maps:find(Cur, maps:get(<<"limits">>, Buy)) of
        {ok, L} -> L;
        error -> throw({error, <<"commerce_buy: no limit set for ", Cur/binary, ": not bought">>})
    end,
    Amt =< PP orelse throw({error, iolist_to_binary(["commerce_buy: ", fmt(Amt), " ", Cur, " is above your limit per purchase (",
                                                    fmt(PP), ")"])}),
    Spent = spent_today(Id, Cur),
    Spent + Amt =< PD orelse throw({error, iolist_to_binary(["commerce_buy: today's purchases (", fmt(Spent), " ", Cur,
                                                            ") and this one would pass your limit per day (", fmt(PD), ")"])}),
    Action = #{<<"op">> => <<"buy">>, <<"instance">> => Id, <<"seller">> => maps:get(<<"name">>, Seller),
               <<"items">> => [#{<<"sku">> => S, <<"qty">> => Qn} || {S, Qn} <- Items],
               %% for a line on the timeline and in a list: the items named, how many in all
               <<"sku">> => iolist_to_binary(lists:join(<<", ">>, [S || {S, _} <- Items])),
               <<"qty">> => lists:sum([Qn || {_, Qn} <- Items]),
               <<"amount">> => Amt, <<"currency">> => Cur, <<"note">> => Note},
    Action1 = case UpTo of true -> Action#{<<"up_to">> => true}; false -> Action end,
    Summary = iolist_to_binary([case UpTo of true -> "buy up to "; false -> "buy " end, lists:join(<<", ">>, [[fmt(Qn), " x ", S] || {S, Qn} <- Items]), " from ", maps:get(<<"name">>, Seller), " over ",
                                maps:get(<<"protocol">>, Seller), " for at most ", fmt(Amt), " ", Cur, " (", Note, ")"]),
    Auto = maps:get(Cur, maps:get(<<"auto_approve_below">>, Buy, #{}), 0),
    PurchaseId = new_purchase(Id, Action1#{<<"quote">> => Q}),
    case Amt < Auto of
        true -> execute(Action1#{<<"purchase">> => PurchaseId, <<"approved_by">> => <<"auto_approve_below">>});
        false -> wait(Id, Action1#{<<"purchase">> => PurchaseId}, Summary)
    end;

run(commerce_discover, A, _Id, P) ->
    _ = buy_cfg(P),
    Url = text(<<"url">>, A),
    re:run(Url, <<"^https?://">>) =/= nomatch orelse throw({error, <<"commerce_discover: an http(s) address">>}),
    reachable(Url),
    U = binary_to_list(string:trim(Url, trailing, "/")),
    case commerce_http:request(get, U, [], none, 15_000) of
        %% an eagent instance's catalog
        {ok, #{<<"products">> := Ps, <<"protocols">> := [#{} | _] = Prs} = C} ->
            {ok, #{<<"url">> => Url, <<"name">> => maps:get(<<"name">>, C, null),
                   <<"products">> => [maps:with([<<"sku">>, <<"name">>, <<"price">>, <<"currency">>, <<"decimals">>, <<"available">>], X)
                                      || #{} = X <- lists:sublist(Ps, 100)],
                   <<"protocols">> => [maps:with([<<"protocol">>, <<"url">>], X) || #{} = X <- Prs],
                   <<"next">> => <<"to buy from it: commerce_add_seller with one protocol's url; your owner approves">>}};
        _ ->
            %% a UCP merchant: its profile
            case commerce_ucp:discover(U, #{timeout => 15_000}) of
                {ok, #{<<"ucp">> := #{<<"services">> := #{<<"dev.ucp.shopping">> := [#{<<"endpoint">> := E} | _]}}}} ->
                    {ok, #{<<"url">> => Url, <<"protocols">> => [#{<<"protocol">> => <<"ucp">>, <<"url">> => E}],
                           <<"products">> => [],
                           <<"next">> => <<"a UCP merchant: its products are quoted at checkout (commerce_quote, once listed)">>}};
                _ -> {error, <<"commerce_discover: no catalog and no UCP profile at ", Url/binary>>}
            end
    end;
run(commerce_add_seller, A, Id, P) ->
    Buy = buy_cfg(P),
    case eagent_approvals:policy(P) of
        #{owner := null} -> throw({error, <<"commerce_add_seller: an instance without an owner buys from no one">>});
        _ -> ok
    end,
    Name = text(<<"name">>, A), Url = text(<<"url">>, A), Proto = text(<<"protocol">>, A), Note = text(<<"note">>, A),
    re:run(Name, <<"^[A-Za-z0-9._-]{1,64}$">>) =/= nomatch orelse throw({error, <<"commerce_add_seller: a name of letters, digits, . _ -">>}),
    lists:member(Proto, ?PROTOCOLS) orelse throw({error, <<"commerce_add_seller: protocol is x402, mpp, acp or ucp">>}),
    re:run(Url, <<"^https?://">>) =/= nomatch orelse throw({error, <<"commerce_add_seller: an http(s) address">>}),
    reachable(Url),
    [throw({error, <<"commerce_add_seller: ", Name/binary, " is listed already">>})
     || #{<<"name">> := N} <- maps:get(<<"sellers">>, Buy, []), N =:= Name],
    Action = #{<<"op">> => <<"add_seller">>, <<"instance">> => Id,
               <<"seller">> => #{<<"name">> => Name, <<"url">> => Url, <<"protocol">> => Proto}},
    wait(Id, Action, iolist_to_binary(["add the seller ", Name, " (", Proto, " at ", Url, ") (", Note, ")"])).

wait(Id, Action, Summary) ->
    case eagent_approvals:request(#{instance => Id, kind => commerce, action => Action, summary => Summary}) of
        {ok, #{id := Appr}} ->
            _ = case Action of
                #{<<"purchase">> := PId} -> update_purchase(Id, PId, #{status => <<"awaiting_approval">>, approval => Appr});
                _ -> ok
            end,
            {ok, #{<<"status">> => <<"awaiting_approval">>, <<"approval">> => Appr,
                   <<"note">> => <<"your owner decides; nothing happens until then">>}};
        {error, Why} -> {error, iolist_to_binary(["approval: ", fmt(Why)])}
    end.

%% -- approved: done now (eagent_approvals, kind commerce) -------------------------------------------

-spec execute(map()) -> {ok, map()} | {error, term()}.
execute(#{<<"op">> := <<"sell">>, <<"instance">> := Id, <<"sku">> := Sku, <<"change">> := Change}) ->
    R = gen_server:call(?MODULE, {change, Id, Sku, Change}),
    _ = catch eagent_events:emit(<<"commerce.catalog">>, Id, #{sku => Sku, change => Change}),
    after_stock(Id, R);
execute(#{<<"op">> := <<"add_seller">>, <<"instance">> := Id, <<"seller">> := #{<<"name">> := Name} = Seller}) ->
    case catch device_profiles:get_profile(Id) of
        {ok, #{<<"commerce">> := #{<<"buy">> := Buy} = C} = P} ->
            Sellers = [X || #{<<"name">> := N} = X <- maps:get(<<"sellers">>, Buy, []), N =/= Name] ++ [Seller],
            case device_profiles:put_profile(P#{<<"commerce">> => C#{<<"buy">> => Buy#{<<"sellers">> => Sellers}}}) of
                {ok, _} ->
                    _ = catch eagent_events:emit(<<"commerce.seller_added">>, Id, Seller),
                    {ok, #{<<"sellers">> => [N || #{<<"name">> := N} <- Sellers]}};
                {error, Why} -> {error, fmt(Why)}
            end;
        _ -> {error, <<"this instance no longer buys">>}
    end;
execute(#{<<"op">> := <<"buy">>, <<"instance">> := Id, <<"purchase">> := PId} = A) ->
    Result = case catch device_profiles:get_profile(Id) of
        {ok, P} ->
            try
                Buy = buy_cfg(P),
                Seller = seller(Buy, maps:get(<<"seller">>, A)),
                pay(Seller, Buy, A)
            catch throw:{error, W} -> {error, W}
            end;
        _ -> {error, <<"the instance is gone">>}
    end,
    {Status, Out} = case Result of
        %% upto: what was sold and paid, under what was approved
        {ok, #{<<"filled">> := F, <<"amount">> := Paid} = Receipt} when is_integer(F) ->
            {<<"paid">>, #{<<"receipt">> => Receipt, <<"qty">> => F, <<"amount">> => binary_to_integer(Paid),
                           <<"approved_amount">> => maps:get(<<"amount">>, A)}};
        {ok, Receipt} -> {<<"paid">>, #{<<"receipt">> => Receipt}};
        %% the payment went out and its answer was lost: it may have been taken. Not
        %% failed (that would let it be bought again): for the owner to check on the chain
        {error, {outcome_unknown, Why}} -> {<<"outcome_unknown">>, #{<<"error">> => <<"answer lost: ", (reason(Why))/binary>>}};
        {error, Why} -> {<<"failed">>, #{<<"error">> => reason(Why)}}
    end,
    update_purchase(Id, PId, maps:merge(#{status => Status, paid_at => now_ms()},
                                        maps:from_list([{binary_to_atom(K), V} || {K, V} <- maps:to_list(Out)]))),
    _ = catch eagent_events:emit(<<"commerce.purchase">>, Id,
                                 #{sku => maps:get(<<"sku">>, A), qty => maps:get(<<"qty">>, A), amount => maps:get(<<"amount">>, A),
                                   currency => maps:get(<<"currency">>, A), status => Status}),
    case Result of
        {ok, R} -> {ok, #{<<"purchase">> => PId, <<"status">> => Status, <<"receipt">> => R}};
        E -> E
    end.

%% Its owner said no: the purchase is rejected, and no longer counts toward the day's limit.
-spec rejected(map()) -> ok.
rejected(#{<<"op">> := <<"buy">>, <<"instance">> := Id, <<"purchase">> := PId}) ->
    _ = update_purchase(Id, PId, #{status => <<"rejected">>}),
    ok;
rejected(_) -> ok.

%% Paid over the seller's protocol, never more than the amount approved.
pay(#{<<"url">> := Url0, <<"protocol">> := Proto} = Seller, Buy, #{<<"amount">> := Amt, <<"currency">> := Cur} = A) ->
    Url = binary_to_list(Url0),
    Signer = signer(Buy),
    Account = maps:get(<<"account">>, Buy, <<>>),
    %% an approval from before items were kept names one sku and its qty
    Items = case A of
        #{<<"items">> := L} -> [{S, Qn} || #{<<"sku">> := S, <<"qty">> := Qn} <- L];
        #{<<"sku">> := OneSku, <<"qty">> := OneQty} -> [{OneSku, OneQty}]
    end,
    Body = case Items of [{Sku, Qty}] -> {json, #{<<"sku">> => Sku, <<"qty">> => Qty}}; _ -> none end,
    Merchant = maps:get(<<"merchant_id">>, Seller, any),
    case Proto of
        <<"x402">> ->
            %% up_to: signed for the whole quantity at most; the seller sells what it has and takes that much
            Scheme = case maps:get(<<"up_to">>, A, false) of true -> upto; _ -> exact end,
            case commerce_x402:pay(post, Url, Body, #{signer => Signer, account => Account, max_amount => Amt, scheme => Scheme}) of
                {ok, S, B, Settle} when S < 300, Scheme =:= upto, is_map(Settle) ->
                    {ok, Settle#{<<"filled">> => maps:get(<<"qty">>, B, null)}};
                {ok, S, _, Settle} when S < 300 -> {ok, Settle};
                {ok, S, B, _} -> {error, {http, S, B}};
                E -> E
            end;
        <<"mpp">> ->
            %% the approved amount is in the approved currency: only the method that pays in it
            case commerce_mpp:pay(post, Url, Body, #{signer => Signer, account => Account, max_amount => Amt,
                                                    methods => [method_for(Cur)]}) of
                {ok, _, _, Receipt} -> {ok, Receipt};
                E -> E
            end;
        <<"acp">> ->
            done(commerce_acp:buy(Url, Items, #{signer => Signer, max_amount => Amt, currency => Cur, merchant_id => Merchant}));
        <<"ucp">> ->
            done(commerce_ucp:buy(Url, Items, maps:merge(#{signer => Signer, max_amount => Amt, currency => Cur, merchant_id => Merchant},
                                                            %% AP2: the key that closes the Checkout Mandate, after an open one if given
                                                            maps:from_list([{K, V} || {SK, K} <- [{<<"mandate_key">>, mandate_key},
                                                                                                   {<<"open_mandate">>, open_checkout}],
                                                                                      V <- [maps:get(SK, Seller, undefined)],
                                                                                      V =/= undefined]))))
    end.

%% MPP: usdc is paid by a stablecoin transfer (evm), usd by a card token (stripe)
method_for(<<"usdc">>) -> <<"evm">>;
method_for(_) -> <<"stripe">>.

done({ok, #{<<"status">> := <<"completed">>, <<"order">> := O}}) -> {ok, O};
%% the seller could not tell whether it was paid: neither paid nor failed
done({ok, #{<<"status">> := <<"complete_in_progress">>} = S}) -> {error, {outcome_unknown, maps:get(<<"messages">>, S, [])}};
done({ok, #{<<"messages">> := [M | _]}}) -> {error, maps:get(<<"code">>, M, M)};
done({ok, Other}) -> {error, {not_completed, maps:get(<<"status">>, Other, null)}};
done(E) -> E.

%% What the seller asks, before buying: #{amount, currency} in the smallest unit
%% (usdc: the stablecoin's six decimals; usd: cents).
quote_from(#{<<"url">> := Url0, <<"protocol">> := Proto} = Seller, Items) ->
    Url = binary_to_list(Url0),
    Body = case Items of [{Sku, Qty}] -> {json, #{<<"sku">> => Sku, <<"qty">> => Qty}}; _ -> none end,
    case Proto of
        <<"x402">> ->
            case commerce_http:call(post, Url, [], Body, 30_000) of
                {ok, 402, #{<<"payment-required">> := PR}, _} ->
                    case [R || #{<<"scheme">> := <<"exact">>, <<"network">> := N} = R <- maps:get(<<"accepts">>, commerce_x402:decode(PR), []),
                               lists:member(N, commerce_rails:networks())] of
                        [#{<<"amount">> := A, <<"asset">> := As} | _] -> stable(A, As);
                        [] -> {error, no_test_network_offered}
                    end;
                {ok, S, _, B} -> {error, {http, S, commerce_http:json_body(B)}};
                E -> E
            end;
        <<"mpp">> ->
            case commerce_http:call(post, Url, [], Body, 30_000) of
                {ok, 402, #{<<"www-authenticate">> := W}, _} ->
                    Reqs = [json:decode(commerce_b64:unurl(maps:get(<<"request">>, C))) || C <- commerce_mpp:parse_challenges(W)],
                    case [R || #{<<"methodDetails">> := #{<<"chainId">> := _}} = R <- Reqs] ++ Reqs of
                        [#{<<"amount">> := A, <<"methodDetails">> := #{<<"chainId">> := _}, <<"currency">> := As} | _] -> stable(A, As);
                        [#{<<"amount">> := A, <<"currency">> := C} | _] -> {ok, #{<<"amount">> => binary_to_integer(A), <<"currency">> => string:lowercase(C)}};
                        [] -> {error, no_challenge}
                    end;
                {ok, S, _, B} -> {error, {http, S, commerce_http:json_body(B)}};
                E -> E
            end;
        Checkout when Checkout =:= <<"acp">>; Checkout =:= <<"ucp">> ->
            Mod = case Checkout of <<"acp">> -> commerce_acp; <<"ucp">> -> commerce_ucp end,
            Create = case Checkout of
                <<"acp">> -> #{<<"line_items">> => [#{<<"id">> => S, <<"quantity">> => Qn} || {S, Qn} <- Items]};
                <<"ucp">> -> #{<<"line_items">> => [#{<<"item">> => #{<<"id">> => S}, <<"quantity">> => Qn} || {S, Qn} <- Items]}
            end,
            case Mod:create(Url, Create, #{merchant_id => maps:get(<<"merchant_id">>, Seller, any)}) of
                {ok, #{<<"id">> := SId, <<"totals">> := T, <<"currency">> := C}} ->
                    _ = Mod:cancel(Url, SId, #{}),
                    {ok, #{<<"amount">> => hd([A || #{<<"type">> := <<"total">>, <<"amount">> := A} <- T]),
                           <<"currency">> => string:lowercase(C)}};
                {ok, #{<<"messages">> := [M | _]}} -> {error, maps:get(<<"code">>, M, M)};
                {ok, Other} -> {error, {unexpected, Other}};
                E -> E
            end
    end.

stable(A, Asset) ->
    case commerce_secp256k1:address(Asset) of
        ?USDC_BASE_SEPOLIA -> {ok, #{<<"amount">> => binary_to_integer(A), <<"currency">> => <<"usdc">>}};
        _ -> {error, {unknown_asset, Asset}}
    end.

spent_today(Id, Cur) ->
    Since = now_ms() - 86_400_000,
    lists:sum([maps:get(amount, P, 0) || P <- purchases(Id), maps:get(currency, P, null) =:= Cur,
               maps:get(at, P) >= Since, lists:member(maps:get(status, P, null), [<<"paid">>, <<"awaiting_approval">>, <<"quoted">>, <<"outcome_unknown">>])]).

new_purchase(Id, A) ->
    PId = <<"pur_", (binary:encode_hex(crypto:strong_rand_bytes(6), lowercase))/binary>>,
    P = #{id => PId, at => now_ms(), status => <<"quoted">>, seller => maps:get(<<"seller">>, A), sku => maps:get(<<"sku">>, A),
          qty => maps:get(<<"qty">>, A), amount => maps:get(<<"amount">>, A), currency => maps:get(<<"currency">>, A),
          note => maps:get(<<"note">>, A, null)},
    ok = gen_server:call(?MODULE, {put, {purchase, Id, PId}, P}),
    PId.

update_purchase(Id, PId, Fields) -> gen_server:call(?MODULE, {merge, {purchase, Id, PId}, Fields}).

sell_cfg(P) ->
    case maps:get(<<"commerce">>, P, #{}) of
        #{<<"sell">> := S} -> S;
        _ -> throw({error, <<"this instance sells nothing (its profile has no commerce.sell)">>})
    end.

buy_cfg(P) ->
    case maps:get(<<"commerce">>, P, #{}) of
        #{<<"buy">> := B} -> B;
        _ -> throw({error, <<"this instance buys nothing (its profile has no commerce.buy)">>})
    end.

seller(Buy, Name) ->
    case [S || #{<<"name">> := N} = S <- maps:get(<<"sellers">>, Buy), string:lowercase(N) =:= string:lowercase(Name)] of
        %% only where this node may call (outbound_policy: local addresses unless allowed)
        [#{<<"url">> := U} = S | _] -> reachable(U), S;
        [] -> throw({error, iolist_to_binary(["no listed seller named ", Name, "; listed: ",
                                              lists:join(<<", ">>, [N || #{<<"name">> := N} <- maps:get(<<"sellers">>, Buy)])])})
    end.

signer(#{<<"signer">> := S}) -> signer_of(S).

%% a mandate's first signer, among the keys this shop trusts
trusted(Kid, Trusted) ->
    case [J || #{<<"kid">> := K, <<"jwk">> := J} <- Trusted, K =:= Kid] of
        [J | _] -> {ok, J};
        [] -> error
    end.

signer_of(#{<<"url">> := U} = S) ->
    reachable(U),
    Token = case maps:get(<<"token_env">>, S, undefined) of
        E when is_binary(E) -> case os:getenv(binary_to_list(E)) of false -> undefined; T -> list_to_binary(T) end;
        _ -> undefined
    end,
    {commerce_signer_http, maps:filter(fun(_, V) -> V =/= undefined end, #{url => U, token => Token})}.

reachable(Url) ->
    case outbound_policy:check_url(binary_to_list(Url)) of
        ok -> ok;
        {error, Why} -> throw({error, iolist_to_binary(["not reachable from this node (outbound policy): ", Url, " ", fmt(Why)])})
    end.

view_product(Id, Sku) ->
    case product(Id, Sku) of
        {ok, P} -> P;
        error -> #{<<"sku">> => Sku, <<"error">> => <<"unknown">>}
    end.

view(M) -> maps:from_list([{atom_to_binary(K), V} || {K, V} <- maps:to_list(M), K =/= receipt orelse is_map(V)]).

text(K, A) ->
    case maps:get(K, A, <<>>) of
        B when is_binary(B), B =/= <<>> -> binary:part(B, 0, min(byte_size(B), 500));
        _ -> throw({error, iolist_to_binary([K, " is needed"])})
    end.

%% What to buy: items [{sku, qty}], or one sku and its qty; an item named twice is
%% one. Several only from a checkout (ACP, UCP): x402 and MPP sell one product a request.
items(A, #{<<"protocol">> := Proto}) ->
    Items = case maps:get(<<"items">>, A, undefined) of
        L when is_list(L), L =/= [], length(L) =< 50 ->
            commerce_acp:merge([{text(<<"sku">>, I), qty(I)} || I <- L, is_map(I) orelse throw({error, <<"items: [{sku, qty}]">>})]);
        undefined -> [{text(<<"sku">>, A), qty(A)}];
        _ -> throw({error, <<"items: a list of 1 to 50 {sku, qty}">>})
    end,
    length(Items) =:= 1 orelse lists:member(Proto, [<<"acp">>, <<"ucp">>])
        orelse throw({error, <<Proto/binary, " sells one product a request: buy the items one by one, or from a checkout seller (acp, ucp)">>}),
    Items.

qty(A) ->
    case maps:get(<<"qty">>, A, 1) of
        Q when is_integer(Q), Q >= 1, Q =< 10_000 -> Q;
        _ -> throw({error, <<"qty: a whole number from 1 to 10000">>})
    end.

clamp(N) when is_integer(N) -> max(1, min(100, N));
clamp(_) -> 20.

%% why a payment failed, as a person reads it: the problem's title (MPP), the seller's
%% error (x402, a checkout's message), the HTTP status; the raw term otherwise
reason(B) when is_binary(B) -> B;
reason({payment_refused, _, #{<<"title">> := T}}) when is_binary(T) -> T;
reason({payment_refused, _, #{<<"error">> := E}}) when is_binary(E) -> E;
reason({payment_refused, S, _}) when is_integer(S) -> <<"refused by the seller (HTTP ", (integer_to_binary(S))/binary, ")">>;
reason({http, S, #{<<"error">> := E}}) when is_binary(E) -> <<E/binary, " (HTTP ", (integer_to_binary(S))/binary, ")">>;
reason({http, S, _}) -> <<"HTTP ", (integer_to_binary(S))/binary>>;
reason({unreachable, _}) -> <<"the seller could not be reached">>;
reason([#{<<"content">> := C} | _]) when is_binary(C) -> C;
reason(#{<<"code">> := C}) when is_binary(C) -> C;
reason({over_limit, A}) -> <<"above the limit: ", (fmt(A))/binary>>;
reason({other_currency, C}) -> <<"the seller asked another currency: ", C/binary>>;
reason(Other) -> fmt(Other).

fmt(B) when is_binary(B) -> B;
fmt(I) when is_integer(I) -> integer_to_binary(I);
fmt(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

now_ms() -> erlang:system_time(millisecond).

%% -- gen_server: stock, holds (in memory), sales and purchases (kept) -------------------------

init([]) ->
    process_flag(trap_exit, true),
    Dir = ets_snapshot:usable_dir(eagent_stats:dir()),
    _ = ets_snapshot:restore(?TAB, Dir, fun() -> ets:new(?TAB, [named_table, set, protected, {read_concurrency, true}]) end),
    {ok, #{dir => Dir, holds => #{}}}.

handle_call({refund_begin, Inst, Id, Amount0, Restock}, _F, S) ->
    case ets:lookup(?TAB, {sale, Inst, Id}) of
        [] -> {reply, {error, <<"no such sale">>}, S};
        [{K, #{total := T} = Sale}] ->
            Left = T - maps:get(refunded, Sale, 0) - maps:get(refunding, Sale, 0),
            Amount = case Amount0 of all -> Left; _ -> Amount0 end,
            Back = map_get(qty, Sale) - maps:get(restocked, Sale, 0),
            if
                not is_integer(Amount) orelse Amount =< 0 orelse Amount > Left ->
                    {reply, {error, iolist_to_binary(["an amount above 0 and at most what is left: ", integer_to_binary(max(Left, 0))])}, S};
                not is_integer(Restock) orelse Restock < 0 orelse Restock > Back ->
                    {reply, {error, <<"restock: 0 up to the units sold and not yet back in stock">>}, S};
                true ->
                    ets:insert(?TAB, {K, Sale#{refunding => maps:get(refunding, Sale, 0) + Amount}}),
                    {reply, {ok, Amount, Sale}, S}
            end
    end;
handle_call({refund_end, Inst, Id, Amount, Res, Info}, _F, S) ->
    [{K, Sale}] = ets:lookup(?TAB, {sale, Inst, Id}),
    Sale1 = Sale#{refunding => maps:get(refunding, Sale, 0) - Amount},
    Status = case Res of {ok, _} -> <<"refunded">>; {unknown, _} -> <<"outcome_unknown">>; {error, _} -> failed end,
    case Status of
        failed ->
            ets:insert(?TAB, {K, Sale1}),
            {error, Why} = Res,
            {reply, {error, reason(Why)}, S};
        _ ->
            Ref = case Res of {ok, M} -> maps:fold(fun(Kk, V, A) -> A#{atom_to_binary(Kk) => V} end, #{}, M);
                              {unknown, Why} -> #{<<"why">> => fmt(Why)} end,
            Restock = maps:get(restock, Info, 0),
            Refund = #{amount => Amount, status => Status, at => now_ms(), by => maps:get(by, Info, <<"operator">>),
                       reason => maps:get(reason, Info, <<>>), restock => Restock, receipt => Ref},
            Sale2 = Sale1#{refunded => maps:get(refunded, Sale, 0) + Amount, restocked => maps:get(restocked, Sale, 0) + Restock,
                           refunds => maps:get(refunds, Sale, []) ++ [Refund]},
            ets:insert(?TAB, {K, Sale2}),
            _ = Restock > 0 andalso begin
                    {ok, P} = lookup(Inst, map_get(product, Sale)),
                    ets:insert(?TAB, {{product, Inst, map_get(product, Sale)}, P#{<<"stock">> => maps:get(<<"stock">>, P) + Restock}})
                end,
            save(S),
            _ = catch eagent_events:emit(<<"commerce.refunded">>, Inst,
                                         #{order => Id, amount => Amount, currency => maps:get(currency, Sale, <<>>),
                                           status => Status, by => maps:get(by, Refund), reason => maps:get(reason, Refund)}),
            {reply, {ok, Sale2}, S}
    end;
handle_call({product, Inst, Sku}, _F, S) ->
    {reply, case lookup(Inst, Sku) of
                {ok, P} -> {ok, P#{<<"held">> => held(Inst, Sku, S),
                                   <<"available">> => maps:get(<<"stock">>, P) - held(Inst, Sku, S)}};
                error -> error
            end, S};
handle_call({quote, Inst, Sku, Qty}, _F, S) ->
    {reply, case lookup(Inst, Sku) of
                {ok, #{<<"price">> := Pr} = P} ->
                    {ok, #{product => Sku, name => maps:get(<<"name">>, P, Sku), price => Pr, total => Pr * Qty, qty => Qty,
                           currency => maps:get(<<"currency">>, P, <<"USD">>), decimals => maps:get(<<"decimals">>, P, 2),
                           available => maps:get(<<"stock">>, P) - held(Inst, Sku, S)}};
                error -> {error, unknown_product}
            end, S};
handle_call({reserve, Inst, #{order := Id, product := Sku, qty := Q} = O}, _F, #{holds := H} = S) ->
    case {ets:lookup(?TAB, {sale, Inst, Id}),
          %% held, or its payment may have gone through: the same order is not paid again
          maps:is_key({Inst, Id}, H) orelse ets:member(?TAB, {unknown, Inst, Id}), lookup(Inst, Sku)} of
        {[{_, Sale}], _, _} -> {reply, {done, {ok, Sale}}, S};
        {_, true, _} -> {reply, {error, in_progress}, S};
        {_, _, error} -> {reply, {error, unknown_product}, S};
        {_, _, {ok, #{<<"price">> := Pr} = P}} ->
            Avail = maps:get(<<"stock">>, P) - held(Inst, Sku, S),
            case {Avail >= Q, maps:get(price, O, Pr)} of
                {false, _} -> {reply, {error, sold_out}, S};
                {true, Pr} ->
                    Res = #{order => Id, product => Sku, qty => Q, price => Pr, total => Pr * Q,
                            currency => maps:get(<<"currency">>, P, <<"USD">>), decimals => maps:get(<<"decimals">>, P, 2),
                            buyer => maps:get(buyer, O, <<>>)},
                    {reply, {ok, Res}, S#{holds := H#{{Inst, Id} => Res}}};
                {true, _} -> {reply, {error, price_changed}, S}
            end
    end;
handle_call({confirm, Inst, Id, Receipt}, _F, #{holds := H} = S) ->
    case maps:take({Inst, Id}, H) of
        {#{product := Sku, qty := Q} = Res, H1} ->
            {ok, P} = lookup(Inst, Sku),
            ets:insert(?TAB, {{product, Inst, Sku}, P#{<<"stock">> => maps:get(<<"stock">>, P) - Q}}),
            Sale = Res#{receipt => Receipt, at => now_ms()},
            ets:insert(?TAB, {{sale, Inst, Id}, Sale}),
            save(S),
            _ = catch eagent_events:emit(<<"commerce.sold">>, Inst, maps:without([receipt], Sale)),
            {reply, {ok, Sale}, S#{holds := H1}};
        error -> {reply, {error, no_hold}, S}
    end;
%% a shop elsewhere: its hold mirrored here (for the sale's record), its sale recorded, no stock touched
handle_call({remote_hold, Inst, #{order := Id} = Res}, _F, #{holds := H} = S) ->
    {reply, ok, S#{holds := H#{{Inst, Id} => Res}}};
handle_call({remote_sale, Inst, Id, Receipt}, _F, #{holds := H} = S) ->
    case maps:take({Inst, Id}, H) of
        {Res, H1} ->
            Sale = Res#{receipt => Receipt, at => now_ms(), shop => remote},
            ets:insert(?TAB, {{sale, Inst, Id}, Sale}),
            save(S),
            _ = catch eagent_events:emit(<<"commerce.sold">>, Inst, maps:without([receipt], Sale)),
            {reply, {ok, Sale}, S#{holds := H1}};
        error -> {reply, {error, no_hold}, S}
    end;
handle_call({release, Inst, Id}, _F, #{holds := H} = S) ->
    {reply, ok, S#{holds := maps:remove({Inst, Id}, H)}};
handle_call({unknown, Inst, Id, Why}, _F, #{holds := H} = S) ->
    case maps:take({Inst, Id}, H) of
        {Res, H1} ->
            U = Res#{why => fmt(Why), at => now_ms()},
            ets:insert(?TAB, {{unknown, Inst, Id}, U}),
            save(S),
            _ = catch eagent_events:emit(<<"commerce.unknown">>, Inst, maps:without([receipt], U)),
            {reply, ok, S#{holds := H1}};
        error -> {reply, ok, S}
    end;
handle_call({resolve, Inst, Id, Outcome, Who}, _F, S) ->
    case ets:lookup(?TAB, {unknown, Inst, Id}) of
        [{K, #{product := Sku, qty := Q} = U}] ->
            ets:delete(?TAB, K),
            R = case Outcome of
                paid ->
                    _ = maps:get(remote, Who, false) orelse begin
                        {ok, P} = lookup(Inst, Sku),
                        ets:insert(?TAB, {{product, Inst, Sku}, P#{<<"stock">> => maps:get(<<"stock">>, P) - Q}})
                    end,
                    Sale = (maps:without([why], U))#{receipt => #{resolved => maps:remove(remote, Who)}, at => now_ms()},
                    ets:insert(?TAB, {{sale, Inst, Id}, Sale}),
                    _ = catch eagent_events:emit(<<"commerce.sold">>, Inst, maps:without([receipt], Sale)),
                    {ok, Sale};
                not_paid -> {ok, U#{released => Who}}
            end,
            save(S),
            {reply, R, S};
        [] -> {reply, {error, not_found}, S}
    end;
handle_call({change, Inst, Sku, Change}, _F, S) ->
    P0 = case lookup(Inst, Sku) of {ok, P} -> P; error -> #{<<"sku">> => Sku, <<"stock">> => 0} end,
    case maps:is_key(<<"price">>, P0) orelse maps:is_key(<<"price">>, Change) of
        false -> {reply, {error, <<"a new product needs a price">>}, S};
        true ->
            P1 = maps:merge(P0, Change),
            ets:insert(?TAB, {{product, Inst, Sku}, P1}),
            save(S),
            {reply, {ok, P1}, S}
    end;
handle_call({reorder_claim, Inst, Sku}, _F, S) ->
    case ets:member(?TAB, {reorder, Inst, Sku}) of
        true -> {reply, taken, S};
        false -> ets:insert(?TAB, {{reorder, Inst, Sku}, #{at => now_ms()}}), save(S), {reply, claimed, S}
    end;
handle_call({reorder_result, Inst, Sku, R}, _F, S) ->
    _ = case R of
        %% it could not even be asked for (a limit, no quote): tried again at the next change
        {error, _} -> ets:delete(?TAB, {reorder, Inst, Sku});
        {ok, M} -> ets:insert(?TAB, {{reorder, Inst, Sku}, #{at => now_ms(), purchase => maps:get(<<"purchase">>, M, null)}})
    end,
    save(S),
    {reply, ok, S};
handle_call({reorder_ready, Inst, Sku}, _F, S) ->
    _ = ets:member(?TAB, {reorder, Inst, Sku}) andalso begin ets:delete(?TAB, {reorder, Inst, Sku}), save(S) end,
    {reply, ok, S};
handle_call({put, K, V}, _F, S) -> ets:insert(?TAB, {K, V}), save(S), {reply, ok, S};
handle_call({merge, K, Fields}, _F, S) ->
    case ets:lookup(?TAB, K) of
        [{_, V}] -> ets:insert(?TAB, {K, maps:merge(V, Fields)}), save(S), {reply, ok, S};
        [] -> {reply, {error, not_found}, S}
    end.

handle_cast(_, S) -> {noreply, S}.
handle_info(_, S) -> {noreply, S}.
terminate(_, S) -> save(S).

%% a product: what this node keeps, else the profile's catalog (kept from then on)
lookup(Inst, Sku) ->
    case ets:lookup(?TAB, {product, Inst, Sku}) of
        [{_, P}] -> {ok, P};
        [] ->
            case catch device_profiles:get_profile(Inst) of
                {ok, #{<<"commerce">> := #{<<"sell">> := #{<<"catalog">> := Cat}}}} ->
                    case [I || #{<<"sku">> := S} = I <- Cat, S =:= Sku] of
                        [I | _] ->
                            P = maps:merge(#{<<"stock">> => 0, <<"currency">> => <<"USD">>, <<"decimals">> => 2}, I),
                            ets:insert(?TAB, {{product, Inst, Sku}, P}),
                            {ok, P};
                        [] -> error
                    end;
                _ -> error
            end
    end.

held(Inst, Sku, #{holds := H}) ->
    lists:sum([Q || {{I, _}, #{product := P, qty := Q}} <- maps:to_list(H), I =:= Inst, P =:= Sku])
        %% and those whose payment may have gone through, until a person decides
        + lists:sum([Q || {{unknown, I, _}, #{product := P, qty := Q}} <- ets:tab2list(?TAB), I =:= Inst, P =:= Sku]).

save(#{dir := undefined}) -> ok;
save(#{dir := Dir}) ->
    case ets_snapshot:save([?TAB], Dir) of
        ok -> ok;
        Err -> logger:warning("[eagent_commerce] snapshot failed: ~p", [Err])
    end.
