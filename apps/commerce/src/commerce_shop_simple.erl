%% commerce_shop_simple.erl — a small shop (commerce_shop) for an eagent
%% instance that sells, and for the tests: a catalog with stock, holds while
%% a payment runs, sales with their receipts. One per node, in memory.
-module(commerce_shop_simple).
-behaviour(gen_server).
-behaviour(commerce_shop).

-export([start_link/0, put_product/1, product/1, sales/0, reset/0]).
-export([quote/2, reserve/1, confirm/2, release/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% #{product (sku), name, price (smallest unit), currency, decimals, stock}
put_product(#{product := _} = P) -> gen_server:call(?MODULE, {put, P}).
product(Sku) -> gen_server:call(?MODULE, {product, Sku}).
sales() -> gen_server:call(?MODULE, sales).
reset() -> gen_server:call(?MODULE, reset).

quote(Sku, Qty) -> gen_server:call(?MODULE, {quote, Sku, Qty}).
reserve(Order) -> gen_server:call(?MODULE, {reserve, Order}).
confirm(Id, Receipt) -> gen_server:call(?MODULE, {confirm, Id, Receipt}).
release(Id) -> gen_server:call(?MODULE, {release, Id}).

init([]) -> {ok, #{products => #{}, holds => #{}, sales => #{}}}.

handle_call({put, #{product := Sku} = P}, _F, #{products := Ps} = S) ->
    {reply, ok, S#{products := Ps#{Sku => maps:merge(#{decimals => 2, currency => <<"USD">>, stock => 0}, P)}}};
handle_call({product, Sku}, _F, #{products := Ps} = S) ->
    {reply, maps:find(Sku, Ps), S};
handle_call(sales, _F, #{sales := Sa} = S) -> {reply, maps:values(Sa), S};
handle_call(reset, _F, _S) -> {reply, ok, element(2, init([]))};
handle_call({quote, Sku, Qty}, _F, #{products := Ps} = S) ->
    {reply, case maps:find(Sku, Ps) of
                {ok, #{price := Pr, stock := St} = P} ->
                    {ok, (maps:with([product, name, currency, decimals], P))#{price => Pr, total => Pr * Qty,
                                                                              qty => Qty, available => St}};
                error -> {error, unknown_product}
            end, S};
handle_call({reserve, #{order := Id, product := Sku, qty := Q} = O}, _F,
            #{products := Ps, holds := H, sales := Sa} = S) ->
    case {maps:is_key(Id, Sa), maps:is_key(Id, H), maps:find(Sku, Ps)} of
        {true, _, _} -> {reply, {error, already_sold}, S};
        {_, true, _} -> {reply, {error, in_progress}, S};
        {_, _, error} -> {reply, {error, unknown_product}, S};
        {_, _, {ok, #{stock := St}}} when St < Q -> {reply, {error, sold_out}, S};
        {_, _, {ok, #{price := Pr} = P}} ->
            case maps:get(price, O, Pr) of
                Pr ->
                    Res = #{order => Id, product => Sku, qty => Q, price => Pr, total => Pr * Q,
                            currency => maps:get(currency, P), buyer => maps:get(buyer, O, <<>>)},
                    {reply, {ok, Res}, S#{products := Ps#{Sku => P#{stock := maps:get(stock, P) - Q}},
                                          holds := H#{Id => Res}}};
                _ -> {reply, {error, price_changed}, S}
            end
    end;
handle_call({confirm, Id, Receipt}, _F, #{holds := H, sales := Sa} = S) ->
    case maps:take(Id, H) of
        {Res, H1} -> Sale = Res#{receipt => Receipt}, {reply, {ok, Sale}, S#{holds := H1, sales := Sa#{Id => Sale}}};
        error -> {reply, {error, no_hold}, S}
    end;
handle_call({release, Id}, _F, #{holds := H, products := Ps} = S) ->
    case maps:take(Id, H) of
        {#{product := Sku, qty := Q}, H1} ->
            P = maps:get(Sku, Ps),
            {reply, ok, S#{holds := H1, products := Ps#{Sku => P#{stock := maps:get(stock, P) + Q}}}};
        error -> {reply, ok, S}
    end.

handle_cast(_, S) -> {noreply, S}.
handle_info(_, S) -> {noreply, S}.
