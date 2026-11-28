%%% eagent_monitor_test.erl — proactive monitoring
%%%
%%% Real profiles, metrics, procedures, stats and monitor, the agent's model
%%% replaced by a fake OpenAI-compatible server that counts its calls.
-module(eagent_monitor_test).
-include_lib("eunit/include/eunit.hrl").

-export([init/2]).   %% cowboy handler: the fake model

-define(L, eagent_monitor_test_llm).
-define(CALLS, eagent_monitor_test_calls).
-define(PUMP, #{<<"id">> => <<"pump-m">>, <<"name">> => <<"Pump M">>, <<"tools">> => [<<"device_metrics">>],
                <<"metrics">> => [#{<<"name">> => <<"pressure_bar">>, <<"unit">> => <<"bar">>,
                                    <<"min">> => 0, <<"max">> => 6}],
                <<"monitor">> => #{<<"cooldown_minutes">> => 0,
                                   <<"checks">> => [<<"Is the outlet valve open?">>]}}).

%% -- pure -----------------------------------------------------------------------

metric_state_test() ->
    M = #{<<"name">> => <<"p">>, <<"min">> => 0, <<"max">> => 6},
    ?assertMatch(#{state := ok, value := 4}, eagent_monitor:metric_state(M, {ok, #{last => 4, min => 3, max => 5, mean => 4, count => 3}})),
    ?assertMatch(#{state := abnormal, value := 7.5}, eagent_monitor:metric_state(M, {ok, #{last => 7.5}})),
    ?assertMatch(#{state := abnormal}, eagent_monitor:metric_state(M, {ok, #{last => -1}})),
    ?assertMatch(#{state := no_data}, eagent_monitor:metric_state(M, {error, no_data})).

transitions_test() ->
    Open = [#{id => <<"a1">>, instance => <<"x">>, key => <<"metric:p">>}],
    ?assertEqual({[], [<<"a1">>]}, eagent_monitor:transitions(<<"x">>, [#{key => <<"metric:p">>, state => ok}], Open)),
    ?assertEqual({[], []}, eagent_monitor:transitions(<<"x">>, [#{key => <<"metric:p">>, state => abnormal}], Open)),
    ?assertEqual({[], []}, eagent_monitor:transitions(<<"x">>, [#{key => <<"metric:p">>, state => no_data}], Open)),
    New = #{key => <<"metric:t">>, state => abnormal},
    ?assertEqual({[New], []}, eagent_monitor:transitions(<<"x">>, [New], Open)),
    %% another instance's open alert does not count
    ?assertEqual({[#{key => <<"metric:p">>, state => abnormal}], []},
                 eagent_monitor:transitions(<<"y">>, [#{key => <<"metric:p">>, state => abnormal}], Open)).

settings_test() ->
    ?assertMatch(#{enabled := true, every_ms := 300_000, window_ms := 600_000, analyze := true},
                 eagent_monitor:settings(#{<<"metrics">> => [#{<<"name">> => <<"p">>, <<"max">> => 1}]})),
    ?assertMatch(#{enabled := false}, eagent_monitor:settings(#{<<"metrics">> => [#{<<"name">> => <<"p">>}]})),
    ?assertMatch(#{enabled := true, checks := [<<"c">>]},
                 eagent_monitor:settings(#{<<"monitor">> => #{<<"checks">> => [<<"c">>]}})).

%% -- a monitored pump -------------------------------------------------------

monitor_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [{timeout, 30, fun normal_opens_nothing/0},
                {timeout, 30, fun abnormal_opens_alert_with_analysis/0},
                {timeout, 30, fun normal_again_resolves/0},
                fun invalid_monitor_settings/0] end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/monitor_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_PROFILES_DIR", "profiles"},
                                                          {"AGENTS_METRICS_DIR", "metrics"},
                                                          {"AGENTS_PROCEDURES_DIR", "procedures"},
                                                          {"AGENTS_STATS_DIR", "stats"}]],
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    ets:new(?CALLS, [named_table, public]), ets:insert(?CALLS, {n, 0}),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', [{"/v1/chat/completions", ?MODULE, []}]}])}}),
    os:putenv("VLLM_BASE_URL", "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ "/v1"),
    os:putenv("LLM_MODEL", "local-test"),
    {ok, _} = application:ensure_all_started(models),
    Pids = [start(M) || M <- [agent_tools, agent_registry, agent_supervisor, device_metrics, llm_selector,
                              model_selection_strategy, procedure_store, eagent_stats, device_profiles,
                              eagent_monitor]],
    {ok, _} = device_profiles:put_profile(?PUMP),
    {Dir, Pids}.

cleanup({Dir, Pids}) ->
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    application:stop(models),
    cowboy:stop_listener(?L),
    ets:delete(?CALLS),
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "AGENTS_METRICS_DIR", "AGENTS_PROCEDURES_DIR",
                             "AGENTS_STATS_DIR", "VLLM_BASE_URL", "LLM_MODEL"]],
    file:del_dir_r(Dir).

normal_opens_nothing() ->
    {ok, _} = device_metrics:record(<<"pump-m">>, #{<<"pressure_bar">> => 4.2}, undefined),
    {ok, Results} = eagent_monitor:check_now(<<"pump-m">>),
    ?assertMatch([#{kind := metric, state := ok, value := 4.2},
                  #{kind := check, state := not_learned}], Results),
    ?assertEqual([], eagent_monitor:alerts(#{})),
    %% the routine check was not learned: the model is asked it once, so it can be
    wait(fun() -> calls() =:= 1 andalso procedure_store:list(<<"pump-m">>) =/= [] end, 100),
    ?assertMatch([#{<<"example">> := <<"Is the outlet valve open?">>, <<"status">> := <<"progenitor">>}],
                 procedure_store:list(<<"pump-m">>)),
    %% not again within the hour
    {ok, _} = eagent_monitor:check_now(<<"pump-m">>),
    timer:sleep(200),
    ?assertEqual(1, calls()),
    ets:insert(?CALLS, {n, 0}).

abnormal_opens_alert_with_analysis() ->
    {ok, _} = device_metrics:record(<<"pump-m">>, #{<<"pressure_bar">> => 7.5}, undefined),
    {ok, _} = eagent_monitor:check_now(<<"pump-m">>),
    [A] = eagent_monitor:alerts(#{instance => <<"pump-m">>}),
    ?assertMatch(#{status := <<"open">>, metric := <<"pressure_bar">>, value := 7.5, max := 6}, A),
    wait(fun() -> maps:get(analysis_status, alert(maps:get(id, A))) =:= <<"done">> end, 100),
    ?assertMatch(#{analysis := <<"Close the bypass valve.">>}, alert(maps:get(id, A))),
    %% a monitoring analysis is a one-off: it teaches no procedure
    ?assertEqual([<<"Is the outlet valve open?">>], [E || #{<<"example">> := E} <- procedure_store:list(<<"pump-m">>)]),
    ?assertEqual(1, calls()),
    [Prompt] = prompts(),
    ?assertNotEqual(nomatch, binary:match(Prompt, <<"pressure_bar is 7.5 bar, outside its normal range (0 to 6 bar)">>)),
    %% still abnormal: no second alert, no second analysis
    {ok, _} = eagent_monitor:check_now(<<"pump-m">>),
    ?assertEqual(1, length(eagent_monitor:alerts(#{}))),
    ?assertEqual(1, calls()),
    {ok, #{status := <<"acknowledged">>, acked_by := <<"owner">>}} = eagent_monitor:ack(maps:get(id, A), <<"owner">>),
    %% the analysis ran as a monitor run through the model (and the check's lesson before it)
    _ = sys:get_state(eagent_stats),
    #{totals := #{deep := 2}} = eagent_stats:summary(#{window_ms => 3_600_000, instance => <<"pump-m">>}).

normal_again_resolves() ->
    {ok, _} = device_metrics:record(<<"pump-m">>, #{<<"pressure_bar">> => 4.0}, undefined),
    {ok, _} = eagent_monitor:check_now(<<"pump-m">>),
    ?assertEqual([], eagent_monitor:alerts(#{})),
    [R] = eagent_monitor:alerts(#{status => all}),
    ?assertMatch(#{status := <<"resolved">>, resolved_at := _}, R),
    #{<<"pump-m">> := #{results := [_, _]}} = eagent_monitor:status(all).

invalid_monitor_settings() ->
    Bad = fun(M) -> {error, {invalid, F, _}} = device_profiles:validate(maps:put(<<"monitor">>, M, ?PUMP)), F end,
    ?assertEqual(<<"monitor.every_minutes">>, Bad(#{<<"every_minutes">> => 0})),
    ?assertEqual(<<"monitor.checks">>, Bad(#{<<"checks">> => [<<>>]})),
    ?assertEqual(<<"monitor.analyze">>, Bad(#{<<"analyze">> => <<"yes">>})),
    ?assertEqual(<<"monitor">>, Bad(<<"on">>)).

%% -- helpers -------------------------------------------------------------------

alert(Id) ->
    [A] = [X || #{id := I} = X <- eagent_monitor:alerts(#{status => all}), I =:= Id],
    A.

calls() -> [{n, N}] = ets:lookup(?CALLS, n), N.
prompts() -> [P || {prompt, _, P} <- lists:keysort(2, ets:tab2list(?CALLS))].

wait(_, 0) -> ok;
wait(F, N) -> case F() of true -> ok; false -> receive after 30 -> wait(F, N - 1) end end.

start(M) ->
    case whereis(M) of undefined -> ok; Old -> catch gen_server:stop(Old) end,
    {ok, Pid} = case M of
        agent_tools -> agent_tools:start_link(#{});
        agent_registry -> agent_registry:start_link(#{});
        _ -> M:start_link()
    end,
    unlink(Pid),
    Pid.

init(Req0, State) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    #{<<"messages">> := Ms} = jsx:decode(Body, [return_maps]),
    ets:update_counter(?CALLS, n, 1),
    ets:insert(?CALLS, {prompt, erlang:unique_integer([monotonic]), maps:get(<<"content">>, lists:last(Ms))}),
    Resp = #{<<"choices">> => [#{<<"index">> => 0, <<"finish_reason">> => <<"stop">>,
                                 <<"message">> => #{<<"role">> => <<"assistant">>,
                                                    <<"content">> => <<"Close the bypass valve.">>}}]},
    {ok, cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Resp), Req1), State}.
