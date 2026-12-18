%%% commerce_test_done_shop.erl — a shop without buy/2 for commerce_shop_test:
%%% order d1 was decided before ({done, ...}); release refuses as ese_sales
%%% may ({error, unknown_order}); confirm of "late" fails after payment.
-module(commerce_test_done_shop).
-behaviour(commerce_shop).
-export([quote/2, reserve/1, confirm/2, release/1, unknown/2]).

quote(_, _) -> {ok, #{}}.
reserve(#{order := <<"d1">>}) -> {done, {ok, #{order => <<"d1">>}}};
reserve(#{order := Id}) -> {ok, #{order => Id}}.
confirm(<<"late">>, _) -> {error, hold_expired};
confirm(Id, R) -> {ok, #{order => Id, receipt => R}}.
release(_) -> {error, unknown_order}.
unknown(Id, Why) -> self() ! {told_unknown, Id, Why}, ok.
