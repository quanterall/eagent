%%% commerce_shop_test.erl — commerce_shop:buy/3 never charges an order twice:
%%% a shop with buy/2 (as ese_sales) runs the purchase itself; a decided
%%% order's outcome comes back without paying; two callers at once on
%%% commerce_shop_simple pay once; a release the shop refuses is no crash.
%%% This module is also a shop with buy/2, for the first case.
-module(commerce_shop_test).
-include_lib("eunit/include/eunit.hrl").

-export([quote/2, reserve/1, confirm/2, release/1, buy/2, buy_lines/2]).

quote(_, _) -> {ok, #{}}.
reserve(_) -> error(not_called).
confirm(_, _) -> error(not_called).
release(_) -> error(not_called).
buy(Order, Steps) -> self() ! {delegated, Order, maps:keys(Steps)}, {ok, #{sold => true}}.
buy_lines(Orders, Steps) -> self() ! {delegated_lines, length(Orders), maps:keys(Steps)}, {ok, [#{sold => true} || _ <- Orders]}.

delegates_to_buy_test() ->
    {ok, #{sold := true}} = commerce_shop:buy(?MODULE, #{order => <<"o1">>}, #{check => fun() -> ok end, pay => fun(_) -> {ok, r} end}),
    receive {delegated, #{order := <<"o1">>}, [check, pay]} -> ok after 0 -> error(not_delegated) end.

decided_order_not_paid_again_test() ->
    Count = counter(),
    Steps = #{check => fun() -> ok end, pay => fun(_) -> Count(incr), {ok, rcpt} end},
    {ok, #{order := <<"d1">>}} = commerce_shop:buy(commerce_test_done_shop, #{order => <<"d1">>}, Steps),
    ?assertEqual(0, Count(get)),
    %% a failed payment: the release the shop refuses is no crash
    {error, {payment_failed, declined}} =
        commerce_shop:buy(commerce_test_done_shop, #{order => <<"new">>}, Steps#{pay => fun(_) -> {error, declined} end}),
    %% confirm failing after payment: one paid_not_fulfilled, with the receipt
    {error, {paid_not_fulfilled, #{receipt := rcpt}}} = commerce_shop:buy(commerce_test_done_shop, #{order => <<"late">>}, Steps).

concurrent_same_order_paid_once_test() ->
    {ok, _} = application:ensure_all_started(commerce),
    ok = commerce_shop_simple:put_product(#{product => <<"gasket">>, price => 100, stock => 10}),
    Count = counter(),
    Steps = #{check => fun() -> ok end, pay => fun(_) -> Count(incr), timer:sleep(50), {ok, rcpt} end},
    Order = #{order => <<"same-order">>, product => <<"gasket">>, qty => 1},
    Self = self(),
    [spawn(fun() -> Self ! {done, commerce_shop:buy(commerce_shop_simple, Order, Steps)} end) || _ <- [1, 2, 3]],
    Results = [receive {done, R} -> R after 5000 -> timeout end || _ <- [1, 2, 3]],
    ?assertEqual(1, Count(get)),
    ?assertEqual(1, length([ok || {ok, _} <- Results])),
    %% and once more after it is sold
    ?assertEqual({error, already_sold}, commerce_shop:buy(commerce_shop_simple, Order, Steps)),
    ?assertEqual(1, Count(get)).

counter() ->
    Ref = atomics:new(1, []),
    fun(incr) -> atomics:add(Ref, 1, 1); (get) -> atomics:get(Ref, 1) end.

%% a checkout of several lines: all held and paid once, or nothing
buy_lines_test() ->
    {ok, _} = application:ensure_all_started(commerce),
    ok = commerce_shop_simple:put_product(#{product => <<"line-a">>, price => 100, stock => 5}),
    ok = commerce_shop_simple:put_product(#{product => <<"line-b">>, price => 250, stock => 1}),
    Count = counter(),
    Paid = fun(Held) -> Count(incr), self() ! {held, length(Held)}, {ok, rcpt} end,
    Steps = #{check => fun() -> ok end, pay => Paid},
    Lines = fun(Base, QB) -> [#{order => <<Base/binary, "-1">>, product => <<"line-a">>, qty => 2},
                              #{order => <<Base/binary, "-2">>, product => <<"line-b">>, qty => QB}] end,
    Stock = fun(Sku) -> {ok, #{available := A}} = commerce_shop_simple:quote(Sku, 1), A end,
    %% more of line-b than there is: line-a let go again, nothing paid
    ?assertEqual({error, sold_out}, commerce_shop:buy_lines(commerce_shop_simple, Lines(<<"c1">>, 2), Steps)),
    ?assertEqual({0, 5, 1}, {Count(get), Stock(<<"line-a">>), Stock(<<"line-b">>)}),
    %% the payment fails: both let go
    {error, {payment_failed, declined}} =
        commerce_shop:buy_lines(commerce_shop_simple, Lines(<<"c2">>, 1), Steps#{pay => fun(_) -> {error, declined} end}),
    ?assertEqual({5, 1}, {Stock(<<"line-a">>), Stock(<<"line-b">>)}),
    %% both held, one payment for both, both sold
    {ok, [#{order := <<"c3-1">>, receipt := rcpt}, #{order := <<"c3-2">>}]} =
        commerce_shop:buy_lines(commerce_shop_simple, Lines(<<"c3">>, 1), Steps),
    receive {held, 2} -> ok after 0 -> error(not_paid_once) end,
    ?assertEqual({1, 3, 0}, {Count(get), Stock(<<"line-a">>), Stock(<<"line-b">>)}),
    %% paid, one line not fulfilled: said once, with the receipt
    {error, {paid_not_fulfilled, #{receipt := rcpt, lines := [{<<"late">>, hold_expired}]}}} =
        commerce_shop:buy_lines(commerce_test_done_shop, [#{order => <<"ok-1">>}, #{order => <<"late">>}], Steps).

%% a shop with buy_lines/2 (as eSE's) runs a checkout of several lines; one line goes to its buy/2
delegates_lines_test() ->
    Steps = #{check => fun() -> ok end, pay => fun(_) -> {ok, r} end},
    {ok, [_, _]} = commerce_shop:buy_lines(?MODULE, [#{order => <<"l-1">>}, #{order => <<"l-2">>}], Steps),
    receive {delegated_lines, 2, [check, pay]} -> ok after 0 -> error(not_delegated) end,
    {ok, [#{sold := true}]} = commerce_shop:buy_lines(?MODULE, [#{order => <<"one">>}], Steps),
    receive {delegated, #{order := <<"one">>}, _} -> ok after 0 -> error(single_line_not_to_buy) end.

%% the settlement's answer lost: the hold kept, nothing released, said once
unknown_outcome_keeps_the_hold_test() ->
    {ok, _} = application:ensure_all_started(commerce),
    ok = commerce_shop_simple:put_product(#{product => <<"u-1">>, price => 100, stock => 3}),
    ok = commerce_shop_simple:put_product(#{product => <<"u-2">>, price => 100, stock => 3}),
    Lost = #{check => fun() -> ok end, pay => fun(_) -> {unknown, timeout} end},
    Avail = fun(Sku) -> {ok, #{available := A}} = commerce_shop_simple:quote(Sku, 1), A end,
    {error, {payment_outcome_unknown, #{order := <<"u-a">>, why := timeout}}} =
        commerce_shop:buy(commerce_shop_simple, #{order => <<"u-a">>, product => <<"u-1">>, qty => 1}, Lost),
    {error, {payment_outcome_unknown, #{lines := [<<"u-b-1">>, <<"u-b-2">>], why := timeout}}} =
        commerce_shop:buy_lines(commerce_shop_simple, [#{order => <<"u-b-1">>, product => <<"u-1">>, qty => 1},
                                                       #{order => <<"u-b-2">>, product => <<"u-2">>, qty => 2}], Lost),
    %% still held: 1 + 1 of u-1, 2 of u-2
    ?assertEqual({1, 1}, {Avail(<<"u-1">>), Avail(<<"u-2">>)}),
    %% and the same order again is not paid again
    ?assertEqual({error, in_progress},
                 commerce_shop:buy(commerce_shop_simple, #{order => <<"u-a">>, product => <<"u-1">>, qty => 1},
                                   Lost#{pay => fun(_) -> error(paid_twice) end})).

%% a shop that wants to know (unknown/2) is told of every order whose payment may have gone through
shop_told_of_unknown_test() ->
    Lost = #{check => fun() -> ok end, pay => fun(_) -> {unknown, timeout} end},
    {error, {payment_outcome_unknown, _}} =
        commerce_shop:buy_lines(commerce_test_done_shop, [#{order => <<"t-1">>}, #{order => <<"t-2">>}], Lost),
    [receive {told_unknown, Id, timeout} -> ok after 0 -> error({not_told, Id}) end || Id <- [<<"t-1">>, <<"t-2">>]].
