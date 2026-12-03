-module(eagent_market_deal_test).
-include_lib("eunit/include/eunit.hrl").

% These read the Averato team's test data (test/fixtures/market-deal-states-v1.json), which is kept
% out of the published tree: without it, they are skipped, saying so.
fixture_test_() ->
    case filelib:is_regular(filename:join(code:lib_dir(agents), "test/fixtures/market-deal-states-v1.json")) of
        false -> ?debugMsg("SKIPPED: test/fixtures/market-deal-states-v1.json is not here (kept out of the published tree)"), [];
        true -> [{"real deals", fun real_deals/0}, {"opened not paid", fun opened_not_paid/0}, {"held", fun held/0}, {"disputed", fun disputed/0}, {"final states", fun final_states/0}]
    end.


%% Following a deal (market.deal; the Averato team's MARKET_DEAL_STATES_v1:
%% two deals read from the test city's chain, and examples built from the
%% contract's rules): the next step eagent takes by itself, for each role, at
%% times before and after the deal's deadlines. Only what the rules decide
%% alone; release, refund and dispute never.

states() ->
    {ok, B} = file:read_file(filename:join(code:lib_dir(agents), "test/fixtures/market-deal-states-v1.json")),
    D = json:decode(B),
    maps:merge(maps:remove(<<"note">>, maps:get(<<"real">>, D)), maps:remove(<<"note">>, maps:get(<<"examples">>, D))).

next(Role, Name, Now) -> eagent_market:next_step(Role, maps:get(Name, states()), Now).

real_deals() ->
    Now = 1797000000000,
    %% paid, not bonded: the buyer has nothing to do; the relayed seller bonds the fee
    ?assertEqual(none, next(<<"buyer">>, <<"opened_paid_not_bonded">>, Now)),
    ?assertEqual(<<"pay">>, next(<<"seller">>, <<"opened_paid_not_bonded">>, Now)),
    %% released: done
    ?assertEqual(none, next(<<"buyer">>, <<"released_relayed">>, Now)),
    ?assertEqual(none, next(<<"seller">>, <<"released_relayed">>, Now)).

opened_not_paid() ->
    C = (maps:get(<<"opened_paid_not_bonded">>, states()))#{<<"paid">> => false},
    ?assertEqual(<<"pay">>, eagent_market:next_step(<<"buyer">>, C, 0)),
    %% without a relay there is no bond
    ?assertEqual(none, eagent_market:next_step(<<"seller">>, C#{<<"relay">> => null, <<"bonded">> => true}, 0)).

held() ->
    #{<<"lock_until">> := L} = maps:get(<<"held">>, states()),
    %% before the time lock: nothing (deliver, release or dispute are judgements)
    ?assertEqual(none, next(<<"buyer">>, <<"held">>, L - 1)),
    ?assertEqual(none, next(<<"seller">>, <<"held_buyer_said_release">>, L - 1)),
    %% after it, no dispute: either party settles
    ?assertEqual(<<"settle">>, next(<<"seller">>, <<"held">>, L + 1)),
    ?assertEqual(<<"settle">>, next(<<"buyer">>, <<"held">>, L + 1)).

disputed() ->
    #{<<"lock_until">> := L, <<"dispute_until">> := U} = maps:get(<<"held_disputed">>, states()),
    %% disputed: not settled at the time lock, only after the dispute's deadline
    ?assertEqual(none, next(<<"seller">>, <<"held_disputed">>, L + 1)),
    ?assertEqual(<<"settle">>, next(<<"buyer">>, <<"held_disputed">>, U + 1)).

final_states() ->
    [?assertEqual(none, next(R, N, 1900000000000))
     || R <- [<<"buyer">>, <<"seller">>], N <- [<<"refunded_after_dispute">>, <<"cancelled_before_held">>]].
