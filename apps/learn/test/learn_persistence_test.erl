%%% learn_persistence_test.erl — traces/eval cases survive a restart
-module(learn_persistence_test).
-include_lib("eunit/include/eunit.hrl").
-include("learn.hrl").

persist_test_() ->
    {foreach, fun setup/0, fun cleanup/1,
     [fun(Dir) -> fun() -> traces_and_evals_survive(Dir) end end,
      fun(_) -> fun off_by_default/0 end]}.

setup() ->
    application:ensure_all_started(jiffy),
    meck:new(learn_mem0, [non_strict, no_link]),
    [meck:expect(learn_mem0, F, A, R) || {F, A, R} <- [{get_all, 0, {ok, []}}, {get_all, 1, {ok, []}},
        {add, 3, {ok, <<"id">>}}, {search, 2, {ok, []}}, {delete, 1, ok}]],
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/al_persist_" ++ integer_to_list(erlang:unique_integer([positive]))),
    Dir.

cleanup(Dir) ->
    catch gen_server:stop(learn_store),
    os:unsetenv("AGENTLEARN_DATA_DIR"),
    meck:unload(learn_mem0),
    file:del_dir_r(Dir).

traces_and_evals_survive(Dir) ->
    os:putenv("AGENTLEARN_DATA_DIR", Dir),
    start(),
    S = whereis(learn_store),
    learn_store:store_trace(S, #trace{trace_id = <<"t1">>, task_input = <<"in">>, created_at = 1,
                                           environment = #{device => <<"pump-1">>},
                                           outcome = learn_signal:pending(<<"device_metrics">>)}),
    learn_store:store_eval_case(S, #eval_case{eval_id = <<"e1">>, task_input = <<"q">>,
                                                   expected_output = <<"a">>, tags = [], created_at = 1}),
    gen_server:stop(learn_store),                  %% terminate writes the snapshot
    start(),
    S2 = whereis(learn_store),
    T = learn_store:get_trace(S2, <<"t1">>),
    ?assertMatch(#trace{environment = #{device := <<"pump-1">>}}, T),
    ?assert(learn_signal:is_pending(T)),
    ?assertEqual(1, learn_store:count_eval_cases(S2)).

off_by_default() ->
    start(),
    learn_store:store_trace(whereis(learn_store),
                                 #trace{trace_id = <<"t2">>, task_input = <<"in">>, created_at = 1}),
    gen_server:stop(learn_store),
    start(),
    ?assertEqual(undefined, learn_store:get_trace(whereis(learn_store), <<"t2">>)).

start() ->
    {ok, P} = learn_mem0_store:start_link(), unlink(P), P.
