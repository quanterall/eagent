%% commerce_shop.erl — what a seller sells, as the protocols need it. The
%% callbacks are eSE's sales desk's own (ese_sales: quote/2, reserve/1,
%% confirm/2, release/1, and buy/2), so that module is a shop as it is;
%% commerce_shop_simple is one for eagent's instances and the tests.
%%
%%   quote(Sku, Qty) -> {ok, #{product, name, price, total, currency, decimals, available}}
%%   reserve(Order)  -> {ok, Reservation} | {done, Result} | {busy, RetryAfterMs} | {error, Why}
%%                      Order: #{order (the idempotency key), product, qty, buyer, price};
%%                      {done, Result}: the order was already decided, Result is its outcome
%%   confirm(OrderId, Receipt) -> {ok, Sale} | {error, Why}
%%   release(OrderId) -> ok | {error, Why}
%%   buy(Order, Steps) (optional) -> the whole purchase, run by the shop
%%   buy_lines(Orders, Steps) (optional) -> a checkout of several lines, run by the shop
%%   unknown(OrderId, Why) (optional) -> ok: the payment for a held order may have gone through;
%%                      the shop keeps it held (kept, if it keeps anything) until a person decides
%%
%% A shop is a module, or {Module, Context} for one of many (an eagent
%% instance's): each callback then takes Context first (quote/3, reserve/2, ...).
%%
%% buy/3 runs a protocol's steps: through the shop's own buy/2 when it has
%% one (ese_sales claims the order atomically, so two callers never both pay
%% for it, and admits and refuses before any check is spent); otherwise
%% check before stock is held, pay while it is, release on failure.
-module(commerce_shop).
-export([buy/3, buy_lines/3, quote/3]).

-callback quote(binary(), pos_integer()) -> {ok, map()} | {error, term()}.
-callback reserve(map()) -> {ok, map()} | {done, term()} | {busy, non_neg_integer()} | {error, term()}.
-callback confirm(binary(), term()) -> {ok, map()} | {error, term()}.
-callback release(binary()) -> ok | {error, term()}.
-callback buy(map(), map()) -> {ok, map()} | {busy, non_neg_integer()} | {error, term()}.
-callback buy_lines([map()], map()) -> {ok, [map()]} | {busy, non_neg_integer()} | {error, term()}.
-callback unknown(binary(), term()) -> ok.
-optional_callbacks([buy/2, buy_lines/2, unknown/2]).

-type shop() :: module() | {module(), term()}.
-export_type([shop/0]).

-spec quote(shop(), binary(), pos_integer()) -> {ok, map()} | {error, term()}.
quote(Shop, Sku, Qty) -> call(Shop, quote, [Sku, Qty]).

%% Steps: #{check => fun() -> ok | {error, Why}, pay => fun(Reservation) -> {ok, Receipt} | {error, Why}}
%% pay may also say {unknown, Why}: the settlement's answer was lost, so it may have
%% been paid. Then nothing is released and nothing retried: {error, {payment_outcome_unknown,
%% ...}}, for a person to decide from the chain. A refusal after a lost answer
%% (no funds left, the window passed) is no proof it wasn't paid: the first may have landed.
-spec buy(shop(), map(), map()) -> {ok, map()} | {busy, non_neg_integer()} | {error, term()}.
buy(Shop, Order, Steps) ->
    {Mod, Arity} = case Shop of {M, _} -> {M, 3}; M -> {M, 2} end,
    _ = code:ensure_loaded(Mod),
    case erlang:function_exported(Mod, buy, Arity) of
        true -> call(Shop, buy, [Order, Steps]);
        false -> run(Shop, Order, Steps)
    end.

%% A shop without buy/2 must refuse a second reserve of an order it holds
%% ({error, in_progress}), as commerce_shop_simple does, or it can be paid twice.
run(Shop, #{order := Id} = Order, Steps) ->
    Check = maps:get(check, Steps, fun() -> ok end),
    case Check() of
        ok ->
            case call(Shop, reserve, [Order]) of
                {ok, Res} ->
                    Pay = maps:get(pay, Steps),
                    case catch Pay(Res) of
                        {ok, Receipt} ->
                            case call(Shop, confirm, [Id, Receipt]) of
                                {ok, Sale} -> {ok, Sale};
                                %% paid, not fulfilled: kept by the shop for a refund, never charged twice
                                {error, {paid_not_fulfilled, _}} = E -> E;
                                {error, Why} -> {error, {paid_not_fulfilled, #{order => Id, receipt => Receipt, why => Why}}}
                            end;
                        %% the answer was lost: it may have been paid; the hold is kept for a person
                        {unknown, Why} -> told(Shop, [Id], Why), {error, {payment_outcome_unknown, #{order => Id, why => Why}}};
                        {error, Why} -> _ = call(Shop, release, [Id]), {error, {payment_failed, Why}};
                        Other -> _ = call(Shop, release, [Id]), {error, {payment_failed, Other}}
                    end;
                %% decided before: its outcome, nothing paid again
                {done, Result} -> Result;
                Other -> Other
            end;
        {error, Why} -> {error, {invalid_payment, Why}}
    end.

%% A checkout of several lines (Orders, one per line, each its own order id):
%% the check, then every line held; if one can't be, those held are let go and
%% nothing is paid; otherwise one payment for all (pay gets the list of
%% reservations), each line confirmed with its receipt. One line goes through
%% buy/3, so a shop's own buy/2 runs it. A shop with its own buy_lines/2 runs
%% several lines itself. Two completions of one checkout must not
%% run at once: ACP's and UCP's sessions complete one at a time.
-spec buy_lines(shop(), [map()], map()) -> {ok, [map()]} | {busy, non_neg_integer()} | {error, term()}.
buy_lines(Shop, [Order], Steps) ->
    case buy(Shop, Order, Steps) of
        {ok, Sale} -> {ok, [Sale]};
        Other -> Other
    end;
buy_lines(Shop, Orders, Steps) ->
    {Mod, Arity} = case Shop of {M, _} -> {M, 3}; M -> {M, 2} end,
    _ = code:ensure_loaded(Mod),
    case erlang:function_exported(Mod, buy_lines, Arity) of
        %% the shop runs it (ese_sales: admission, an early sold_out, one claim for the checkout)
        true -> call(Shop, buy_lines, [Orders, Steps]);
        false -> run_lines(Shop, Orders, Steps)
    end.

run_lines(Shop, Orders, Steps) ->
    Check = maps:get(check, Steps, fun() -> ok end),
    case Check() of
        {error, Why} -> {error, {invalid_payment, Why}};
        ok ->
            case hold(Shop, Orders, []) of
                {ok, Held} ->
                    Ids = [maps:get(order, O) || O <- Orders],
                    Pay = maps:get(pay, Steps),
                    case catch Pay(Held) of
                        {ok, Receipt} ->
                            Done = [{Id, call(Shop, confirm, [Id, Receipt])} || Id <- Ids],
                            case [{Id, W} || {Id, {error, W}} <- Done] of
                                [] -> {ok, [S || {_, {ok, S}} <- Done]};
                                %% paid: whatever wasn't fulfilled is kept for a refund, never charged twice
                                Failed -> {error, {paid_not_fulfilled, #{receipt => Receipt, lines => Failed}}}
                            end;
                        {unknown, Why} -> told(Shop, Ids, Why), {error, {payment_outcome_unknown, #{lines => Ids, why => Why}}};
                        {error, Why} -> release_all(Shop, Ids), {error, {payment_failed, Why}};
                        Other -> release_all(Shop, Ids), {error, {payment_failed, Other}}
                    end;
                Refused -> Refused
            end
    end.

hold(_Shop, [], Held) -> {ok, lists:reverse(Held)};
hold(Shop, [#{order := Id} = O | Rest], Held) ->
    case call(Shop, reserve, [O]) of
        {ok, Res} -> hold(Shop, Rest, [Res | Held]);
        Refused ->
            release_all(Shop, [maps:get(order, R) || R <- Held]),
            case Refused of
                {done, _} -> {error, {already_decided, Id}};
                _ -> Refused
            end
    end.

%% the shop told of orders whose payment may have gone through, if it wants to know
told(Shop, Ids, Why) ->
    {Mod, Arity} = case Shop of {M, _} -> {M, 3}; M -> {M, 2} end,
    case erlang:function_exported(Mod, unknown, Arity) of
        true -> [_ = call(Shop, unknown, [Id, Why]) || Id <- Ids], ok;
        false -> ok
    end.

release_all(Shop, Ids) -> [_ = call(Shop, release, [Id]) || Id <- Ids], ok.

call({Mod, Ctx}, F, Args) -> apply(Mod, F, [Ctx | Args]);
call(Mod, F, Args) -> apply(Mod, F, Args).
