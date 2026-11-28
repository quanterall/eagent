%% learn_engine_SUITE.erl — Engine tests with mocked mem0 and stub LLM
%%
%% Run: rebar3 ct --suite learn_engine_SUITE

-module(learn_engine_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").
-include("learn.hrl").

-export([
    all/0, groups/0,
    init_per_suite/1, end_per_suite/1,
    init_per_testcase/2, end_per_testcase/2
]).

-export([
    trace_call_returns_value/1,
    trace_call_records_trace/1,
    trace_call_handles_agent_crash/1,
    get_knowledge_returns_binary/1,
    get_knowledge_full_returns_tuple/1,
    learn_with_no_traces/1,
    learn_with_stub_analyzer/1,
    knowledge_approve_reject/1,
    knowledge_pin_unpin/1,
    eval_add_and_list/1,
    status_returns_record/1,
    injection_lift_returns_record/1
]).

all() ->
    [{group, tracing},
     {group, knowledge},
     {group, learning},
     {group, diagnostics}].

groups() ->
    [
        {tracing, [sequence], [
            trace_call_returns_value,
            trace_call_records_trace,
            trace_call_handles_agent_crash
        ]},
        {knowledge, [sequence], [
            get_knowledge_returns_binary,
            get_knowledge_full_returns_tuple,
            knowledge_approve_reject,
            knowledge_pin_unpin,
            eval_add_and_list
        ]},
        {learning, [sequence], [
            learn_with_no_traces,
            learn_with_stub_analyzer
        ]},
        {diagnostics, [sequence], [
            status_returns_record,
            injection_lift_returns_record
        ]}
    ].

%% ---------------------------------------------------------------------------
%% Suite setup
%% ---------------------------------------------------------------------------

init_per_suite(Config) ->
    application:ensure_all_started(jiffy),

    %% Mock mem0 — no real server needed
    meck:new(learn_mem0, [non_strict, no_link]),
    meck:expect(learn_mem0, get_all, 0, {ok, []}),
    meck:expect(learn_mem0, get_all, 1, {ok, []}),
    meck:expect(learn_mem0, add,     3, {ok, <<"mock-id">>}),
    meck:expect(learn_mem0, search,  2, {ok, []}),
    meck:expect(learn_mem0, search,  3, {ok, []}),
    meck:expect(learn_mem0, delete,  1, ok),

    %% Start mem0 store with a unique name to avoid conflicts
    {ok, Store} = learn_mem0_store:start_link(),
    unlink(Store),

    %% Start engine with stub signal and analyzer (no real LLM calls)
    Config2 = #engine_config{
        name         = ct_engine,
        model        = <<"test-model">>,
        vllm_base_url= <<"http://localhost:9999/v1">>,
        vllm_api_key = <<"none">>,
        signal_mod   = learn_stub_signal,
        analyzer_mod = learn_stub_analyzer,
        injector_mod = learn_mem0_injector,
        validator_mod= learn_human_validator,
        tracer_mod   = learn_generic_llm_tracer,
        injection_enabled = true
    },
    {ok, Engine} = learn_engine:start_link(Config2),
    unlink(Engine),

    [{engine, Engine}, {store, Store} | Config].

end_per_suite(Config) ->
    gen_server:stop(proplists:get_value(engine, Config)),
    gen_server:stop(proplists:get_value(store,  Config)),
    meck:unload(learn_mem0),
    ok.

init_per_testcase(_TC, Config) -> Config.
end_per_testcase(_TC, _Config) -> ok.

%% ---------------------------------------------------------------------------
%% Tracing tests
%% ---------------------------------------------------------------------------

trace_call_returns_value(Config) ->
    Engine = proplists:get_value(engine, Config),
    Fun    = fun(Input) -> <<"echo: ", Input/binary>> end,
    Result = learn:trace_call(Engine, Fun, [<<"hello">>]),
    ?assertEqual(<<"echo: hello">>, Result).

trace_call_records_trace(Config) ->
    Engine = proplists:get_value(engine, Config),
    Store  = proplists:get_value(store,  Config),

    Before  = maps:get(total, learn_mem0_store:count_traces(Store), 0),
    Fun     = fun(_) -> <<"response">> end,
    learn:trace_call(Engine, Fun, [<<"test task">>]),
    timer:sleep(100),   %% async trace recording

    After = maps:get(total, learn_mem0_store:count_traces(Store), 0),
    ?assert(After > Before).

trace_call_handles_agent_crash(Config) ->
    Engine = proplists:get_value(engine, Config),
    Fun    = fun(_) -> error(intentional_crash) end,
    ?assertError(intentional_crash,
                 learn:trace_call(Engine, Fun, [<<"crash task">>])).

%% ---------------------------------------------------------------------------
%% Knowledge tests
%% ---------------------------------------------------------------------------

get_knowledge_returns_binary(Config) ->
    Engine = proplists:get_value(engine, Config),
    Result = learn:get_knowledge(Engine, <<"some task">>),
    ?assert(is_binary(Result)).

get_knowledge_full_returns_tuple(Config) ->
    Engine = proplists:get_value(engine, Config),
    {Text, InjResult} = learn:get_knowledge_full(Engine, <<"some task">>),
    ?assert(is_binary(Text)),
    ?assert(is_record(InjResult, injection_result)).

knowledge_approve_reject(Config) ->
    Engine = proplists:get_value(engine, Config),
    Store  = proplists:get_value(store,  Config),

    Item = #knowledge_item{
        item_id      = learn_utils:new_id(),
        fix_type     = skill,
        content      = <<"Test knowledge">>,
        applies_when = <<"test tasks">>,
        status       = candidate,
        priority     = normal,
        created_at   = erlang:system_time(millisecond)
    },
    learn_mem0_store:store_knowledge(Store, Item),

    Approved = learn:knowledge_approve(Engine, Item#knowledge_item.item_id),
    ?assertMatch(#knowledge_item{}, Approved),
    ?assertEqual(active, Approved#knowledge_item.status),

    %% Now reject it
    Rejected = learn:knowledge_reject(Engine, Item#knowledge_item.item_id),
    ?assertEqual(archived, Rejected#knowledge_item.status).

knowledge_pin_unpin(Config) ->
    Engine = proplists:get_value(engine, Config),
    Store  = proplists:get_value(store,  Config),

    Item = #knowledge_item{
        item_id      = learn_utils:new_id(),
        fix_type     = checklist,
        content      = <<"Always be helpful">>,
        applies_when = <<"all tasks">>,
        status       = active,
        priority     = normal,
        created_at   = erlang:system_time(millisecond)
    },
    learn_mem0_store:store_knowledge(Store, Item),

    Pinned   = learn:knowledge_pin(Engine, Item#knowledge_item.item_id),
    ?assertEqual(pinned, Pinned#knowledge_item.priority),

    Unpinned = learn:knowledge_unpin(Engine, Item#knowledge_item.item_id),
    ?assertEqual(normal, Unpinned#knowledge_item.priority).

eval_add_and_list(Config) ->
    Engine = proplists:get_value(engine, Config),
    Before = length(learn:eval_list(Engine)),
    learn:eval_add(Engine, <<"What is 2+2?">>, #{expected_output => <<"4">>}),
    learn:eval_add(Engine, <<"Capital of France?">>, #{expected_output => <<"Paris">>}),
    After  = length(learn:eval_list(Engine)),
    ?assertEqual(Before + 2, After).

%% ---------------------------------------------------------------------------
%% Learning tests
%% ---------------------------------------------------------------------------

learn_with_no_traces(Config) ->
    Engine = proplists:get_value(engine, Config),
    %% Earlier groups leave traces in the shared store — drain them first
    _ = learn:learn(Engine),
    Report = learn:learn(Engine),
    ?assert(is_record(Report, learning_report)),
    ?assertEqual(0, Report#learning_report.traces_analyzed).

learn_with_stub_analyzer(Config) ->
    Engine = proplists:get_value(engine, Config),

    %% Record a failure trace manually
    Store = proplists:get_value(store, Config),
    Trace = #trace{
        trace_id     = learn_utils:new_id(),
        task_input   = <<"hard question">>,
        final_output = <<"wrong answer">>,
        outcome      = #outcome{status = failure, score = 0.1,
                                signal_source = <<"test">>},
        steps        = [],
        created_at   = erlang:system_time(millisecond),
        analyzed     = false
    },
    learn_mem0_store:store_trace(Store, Trace),
    timer:sleep(50),

    %% stub_analyzer returns one candidate fix
    %% human_validator auto-approves when no eval cases (quick-win mode)
    Report = learn:learn(Engine),
    ?assert(is_record(Report, learning_report)),
    ?assert(Report#learning_report.traces_analyzed >= 1).

%% ---------------------------------------------------------------------------
%% Diagnostic tests
%% ---------------------------------------------------------------------------

status_returns_record(Config) ->
    Engine = proplists:get_value(engine, Config),
    S = learn:status(Engine),
    ?assert(is_record(S, engine_status)),
    ?assert(is_integer(S#engine_status.traces_total)),
    ?assert(is_integer(S#engine_status.knowledge_active)).

injection_lift_returns_record(Config) ->
    Engine = proplists:get_value(engine, Config),
    Lift   = learn:injection_lift(Engine),
    ?assert(is_record(Lift, lift_report)),
    ?assert(is_binary(Lift#lift_report.recommendation)).
