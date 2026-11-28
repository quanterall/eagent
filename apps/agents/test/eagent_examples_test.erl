%%% eagent_examples_test.erl — the example scenarios are well formed: valid
%%% profiles, steps that refer to their own instances, dependencies inside
%%% the scenario.
-module(eagent_examples_test).
-include_lib("eunit/include/eunit.hrl").

scenarios_test_() ->
    {setup,
     fun() -> {ok, P} = agent_tools:start_link(#{}), unlink(P), P end,
     fun(P) -> gen_server:stop(P) end,
     fun(_) -> [?_test(check(S)) || S <- eagent_examples:list()] end}.

check(#{id := Id, instances := Is, steps := Steps}) ->
    ?assert(Steps =/= []),
    Ids = [I || #{id := I} <- Is],
    [?assertMatch(<<"ex-", _/binary>>, I) || I <- Ids],
    {ok, #{instances := Ps, docs := Docs, steps := Full}} = scenario(Id),
    [begin
         {ok, V} = device_profiles:validate(P),
         [?assert(lists:member(D, Ids)) || D <- maps:get(<<"depends_on">>, V, [])]
     end || P <- Ps],
    [?assert(lists:member(Dom, Ids)) || {Dom, _, _} <- Docs],
    [begin
         [?assert(lists:member(I, Ids)) || {I, _} <- maps:get(metrics, St, [])],
         [?assert(lists:member(I, Ids)) || I <- maps:get(check, St, [])],
         [?assert(lists:member(I, Ids)) || {I, _, _} <- maps:get(ask, St, [])]
     end || St <- Full].

unknown_test() ->
    ?assertEqual({error, {unknown_scenario, <<"nope">>}}, eagent_examples:install(<<"nope">>)),
    ?assertEqual({error, {unknown_scenario, <<"nope">>}}, eagent_examples:step(<<"nope">>, 1)).

%% the full scenario maps are internal; reach them through the module
scenario(Id) ->
    [S] = [S || #{id := I} = S <- erlang:apply(eagent_examples, scenarios, []), I =:= Id],
    {ok, S}.
