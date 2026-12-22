%% commerce_shop_http.erl — a shop that is another system's (an ERP, an online
%% shop's back office), reached over HTTP: its catalog, prices and stock are
%% its own, and so are its orders. A commerce_shop with a context
%% (#{url, token}): every protocol here sells from it as from any shop.
%%
%% The shop answers, below its base URL, with a Bearer token, JSON both ways:
%%
%%   GET  /catalog   -> {"products": [{"sku", "name", "price", "currency", "decimals", "available"}]}
%%   POST /quote     {"sku", "qty"}
%%                   -> {"product", "name", "price", "total", "currency", "decimals", "available"} | 404
%%   POST /reserve   {"order", "product", "qty", "price", "buyer"}: hold the goods for an order
%%                   being paid, all of them or none; "price" is the unit price the buyer was
%%                   quoted (a different one now: price_changed)
%%                   -> {"order", "product", "qty", "price", "total", "currency", "decimals"}
%%                   | 409 {"error": "sold_out" | "price_changed" | "unknown_product" | "in_progress"}
%%   POST /confirm   {"order", "receipt"}: paid; the sale is the shop's from now on
%%                   -> the sale (as reserve's answer, and the shop's own fields)
%%                   | 409 {"error": "no_hold"} (released or expired meanwhile)
%%   POST /release   {"order"}: not paid; the goods go back      -> {}
%%   POST /unknown   {"order", "why"}: paid or not is not known; keep it held for a person (optional)
%%
%% Each answers the same for the same order when asked again (a retry, a lost
%% answer): an order's reservation, confirmation or release happens once.
%% Amounts are integers in the currency's smallest unit (decimals).
-module(commerce_shop_http).
%% a commerce_shop in its {Module, Context} form (each callback takes the context first)

-export([catalog/1, quote/3, reserve/2, confirm/3, release/2, unknown/3]).

-define(TIMEOUT, 20_000).

-type ctx() :: #{url := binary(), token => binary()}.
-export_type([ctx/0]).

-spec catalog(ctx()) -> {ok, [map()]} | {error, term()}.
catalog(Ctx) ->
    case call(Ctx, get, "/catalog", none) of
        {ok, #{<<"products">> := Ps}} when is_list(Ps) -> {ok, Ps};
        {ok, _} -> {error, bad_catalog};
        E -> E
    end.

%% A quote as commerce_shop wants it: #{product, name, price, total, currency, decimals, available}
-spec quote(ctx(), binary(), pos_integer()) -> {ok, map()} | {error, term()}.
quote(Ctx, Sku, Qty) ->
    case call(Ctx, post, "/quote", #{<<"sku">> => Sku, <<"qty">> => Qty}) of
        {ok, #{<<"price">> := P, <<"currency">> := C} = Q} when is_integer(P), is_binary(C) ->
            {ok, #{product => Sku, name => maps:get(<<"name">>, Q, Sku), price => P, total => maps:get(<<"total">>, Q, P * Qty),
                   currency => C, decimals => maps:get(<<"decimals">>, Q, 2), qty => Qty,
                   available => maps:get(<<"available">>, Q, 0)}};
        {ok, _} -> {error, bad_quote};
        {error, {http, 404, _}} -> {error, unknown_product};
        E -> E
    end.

-spec reserve(ctx(), map()) -> {ok, map()} | {error, term()}.
reserve(Ctx, #{order := Id, product := Sku, qty := Q} = O) ->
    Body = #{<<"order">> => Id, <<"product">> => Sku, <<"qty">> => Q,
             <<"price">> => maps:get(price, O, null), <<"buyer">> => maps:get(buyer, O, null)},
    case call(Ctx, post, "/reserve", Body) of
        {ok, #{<<"total">> := T} = R} when is_integer(T) ->
            {ok, #{order => Id, product => Sku, qty => Q, price => maps:get(<<"price">>, R, null), total => T,
                   currency => maps:get(<<"currency">>, R, null), decimals => maps:get(<<"decimals">>, R, 2),
                   buyer => maps:get(buyer, O, <<>>)}};
        {ok, _} -> {error, bad_reservation};
        {error, {http, 409, #{<<"error">> := Why}}} when is_binary(Why) -> {error, refusal(Why)};
        E -> E
    end.

-spec confirm(ctx(), binary(), term()) -> {ok, map()} | {error, term()}.
confirm(Ctx, Id, Receipt) ->
    case call(Ctx, post, "/confirm", #{<<"order">> => Id, <<"receipt">> => Receipt}) of
        {ok, Sale} when is_map(Sale) -> {ok, Sale};
        {error, {http, 409, #{<<"error">> := Why}}} when is_binary(Why) -> {error, refusal(Why)};
        E -> E
    end.

-spec release(ctx(), binary()) -> ok | {error, term()}.
release(Ctx, Id) ->
    case call(Ctx, post, "/release", #{<<"order">> => Id}) of
        {ok, _} -> ok;
        E -> E
    end.

%% Told, if the shop listens; its answer changes nothing here (the order stays
%% held on both sides until a person decides).
-spec unknown(ctx(), binary(), term()) -> ok.
unknown(Ctx, Id, Why) ->
    _ = call(Ctx, post, "/unknown", #{<<"order">> => Id, <<"why">> => iolist_to_binary(io_lib:format("~0p", [Why]))}),
    ok.

%% the shop's word for a refusal, as the protocols here name it
refusal(<<"sold_out">>) -> sold_out;
refusal(<<"price_changed">>) -> price_changed;
refusal(<<"unknown_product">>) -> unknown_product;
refusal(<<"in_progress">>) -> in_progress;
refusal(<<"no_hold">>) -> no_hold;
refusal(Other) -> {shop, Other}.

call(#{url := Base} = Ctx, Method, Path, Body) ->
    Url = binary_to_list(iolist_to_binary([string:trim(Base, trailing, "/"), Path])),
    Headers = [{"authorization", "Bearer " ++ binary_to_list(T)} || T <- [maps:get(token, Ctx, undefined)], is_binary(T)]
              ++ [{"accept", "application/json"}],
    case commerce_http:request(Method, Url, Headers, case Body of none -> none; _ -> {json, Body} end, ?TIMEOUT) of
        {ok, M} -> {ok, M};
        {error, {http, S, B}} -> {error, {http, S, B}};
        {error, _} = E -> E
    end.
