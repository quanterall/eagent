%% learn_mem0_store_SUITE.erl
%%
%% Common Test suite for learn_mem0_store.
%% Mocks learn_mem0 using meck — no real mem0 server needed.
%%
%% Run: rebar3 ct --suite learn_mem0_store_SUITE

-module(learn_mem0_store_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").
-include("learn.hrl").

-export([
    all/0, groups/0,
    init_per_suite/1, end_per_suite/1,
    init_per_testcase/2, end_per_testcase/2
]).

-export([
    %% Knowledge
    store_and_retrieve/1,
    list_by_status/1,
    update_effectiveness_counters/1,
    effectiveness_rate_calculation/1,
    deprecate_sets_status/1,
    semantic_search_calls_mem0/1,
    ets_text_fallback/1,
    list_pinned_items/1,
    count_by_status/1,
    %% Traces
    store_and_retrieve_trace/1,
    mark_trace_analyzed/1,
    unanalyzed_failures_prioritised/1,
    count_traces/1,
    %% Eval
    eval_crud/1,
    eval_tag_filter/1
]).

all() ->
    [{group, knowledge}, {group, traces}, {group, eval}].

groups() ->
    [
        {knowledge, [sequence], [
            store_and_retrieve,
            list_by_status,
            update_effectiveness_counters,
            effectiveness_rate_calculation,
            deprecate_sets_status,
            semantic_search_calls_mem0,
            ets_text_fallback,
            list_pinned_items,
            count_by_status
        ]},
        {traces, [sequence], [
            store_and_retrieve_trace,
            mark_trace_analyzed,
            unanalyzed_failures_prioritised,
            count_traces
        ]},
        {eval, [sequence], [
            eval_crud,
            eval_tag_filter
        ]}
    ].

%% ---------------------------------------------------------------------------
%% Suite setup — mock learn_mem0, start mem0_store
%% ---------------------------------------------------------------------------

init_per_suite(Config) ->
    application:ensure_all_started(jiffy),

    %% Mock learn_mem0 so no real server is needed
    meck:new(learn_mem0, [non_strict, no_link]),
    meck:expect(learn_mem0, get_all, 0, {ok, []}),
    meck:expect(learn_mem0, get_all, 1, {ok, []}),
    meck:expect(learn_mem0, add,     3, {ok, <<"mock-mem0-id">>}),
    meck:expect(learn_mem0, search,  2, {ok, []}),
    meck:expect(learn_mem0, search,  3, {ok, []}),
    meck:expect(learn_mem0, delete,  1, ok),
    meck:expect(learn_mem0, update,  2, ok),
    meck:expect(learn_mem0, health,  0, ok),

    %% This suite is about the mem0 backend (the default is local).
    application:set_env(learn, knowledge_backend, mem0),
    {ok, Store} = learn_mem0_store:start_link(),
    unlink(Store),
    [{store, Store} | Config].

end_per_suite(Config) ->
    Store = proplists:get_value(store, Config),
    gen_server:stop(Store),
    meck:unload(learn_mem0),
    application:unset_env(learn, knowledge_backend),
    ok.

init_per_testcase(_TC, Config) -> Config.
end_per_testcase(_TC, _Config) -> ok.

%% ---------------------------------------------------------------------------
%% Knowledge tests
%% ---------------------------------------------------------------------------

store_and_retrieve(Config) ->
    Store = proplists:get_value(store, Config),
    Item  = sample_item(<<"skill">>, active),

    ok = learn_mem0_store:store_knowledge(Store, Item),

    %% Should be in ETS cache immediately
    Got = learn_mem0_store:get_item(Store, Item#knowledge_item.item_id),
    ?assertMatch(#knowledge_item{}, Got),
    ?assertEqual(Item#knowledge_item.content,      Got#knowledge_item.content),
    ?assertEqual(Item#knowledge_item.applies_when, Got#knowledge_item.applies_when),

    %% mem0:add should have been called
    ?assert(meck:called(learn_mem0, add, '_')).

list_by_status(Config) ->
    Store = proplists:get_value(store, Config),
    A1 = sample_item(<<"checklist">>, active),
    A2 = sample_item(<<"skill">>,     active),
    C1 = sample_item(<<"skill">>,     candidate),
    D1 = sample_item(<<"skill">>,     deprecated),

    [learn_mem0_store:store_knowledge(Store, I) || I <- [A1, A2, C1, D1]],

    Active     = learn_mem0_store:list_all(Store, <<"active">>),
    Candidates = learn_mem0_store:list_all(Store, <<"candidate">>),
    AllItems   = learn_mem0_store:list_all(Store, undefined),
    ActiveIds  = [I#knowledge_item.item_id || I <- Active],

    ?assert(lists:member(A1#knowledge_item.item_id, ActiveIds)),
    ?assert(lists:member(A2#knowledge_item.item_id, ActiveIds)),
    ?assertNot(lists:member(C1#knowledge_item.item_id, ActiveIds)),
    ?assert(length(Candidates) >= 1),
    ?assert(length(AllItems)   >= 4).

update_effectiveness_counters(Config) ->
    Store = proplists:get_value(store, Config),
    Item  = sample_item(<<"skill">>, active),
    ok    = learn_mem0_store:store_knowledge(Store, Item),
    Id    = Item#knowledge_item.item_id,

    %% Cast — fire and check via get_item
    learn_mem0_store:update_effectiveness(Store, Id, true),
    learn_mem0_store:update_effectiveness(Store, Id, true),
    learn_mem0_store:update_effectiveness(Store, Id, false),
    timer:sleep(50),

    Got = learn_mem0_store:get_item(Store, Id),
    ?assertEqual(3, Got#knowledge_item.times_injected),
    ?assertEqual(2, Got#knowledge_item.times_helped).

effectiveness_rate_calculation(Config) ->
    Store = proplists:get_value(store, Config),
    Item  = sample_item(<<"skill">>, active),
    ok    = learn_mem0_store:store_knowledge(Store, Item),
    Id    = Item#knowledge_item.item_id,

    [learn_mem0_store:update_effectiveness(Store, Id, true)  || _ <- lists:seq(1, 7)],
    [learn_mem0_store:update_effectiveness(Store, Id, false) || _ <- lists:seq(1, 3)],
    timer:sleep(50),

    Got = learn_mem0_store:get_item(Store, Id),
    ?assertEqual(10, Got#knowledge_item.times_injected),
    ?assertEqual(7,  Got#knowledge_item.times_helped),
    ?assert(abs(Got#knowledge_item.effectiveness_rate - 0.7) < 0.01).

deprecate_sets_status(Config) ->
    Store = proplists:get_value(store, Config),
    Item  = sample_item(<<"skill">>, active),
    ok    = learn_mem0_store:store_knowledge(Store, Item),
    Id    = Item#knowledge_item.item_id,

    ok  = learn_mem0_store:deprecate(Store, Id, <<"test">>),
    Got = learn_mem0_store:get_item(Store, Id),
    ?assertEqual(deprecated, Got#knowledge_item.status).

semantic_search_calls_mem0(Config) ->
    Store = proplists:get_value(store, Config),

    %% Seed an item and configure mock to return it in search results
    Item = sample_item(<<"skill">>, active),
    ok   = learn_mem0_store:store_knowledge(Store, Item),
    Id   = Item#knowledge_item.item_id,

    %% Make mem0:search return this item
    Meta = #{<<"type">> => <<"knowledge_item">>,
             <<"item_id">> => Id,
             <<"status">> => <<"active">>},
    meck:expect(learn_mem0, search, 2,
        {ok, [#{<<"id">> => <<"m0">>,
                <<"memory">> => <<"test">>,
                <<"score">> => 0.9,
                <<"metadata">> => Meta}]}),

    Results = learn_mem0_store:query(Store, <<"test query">>, <<"active">>, 5),
    ResultIds = [I#knowledge_item.item_id || I <- Results],
    ?assert(lists:member(Id, ResultIds)),

    %% Reset mock
    meck:expect(learn_mem0, search, 2, {ok, []}).

ets_text_fallback(Config) ->
    Store = proplists:get_value(store, Config),

    %% Make mem0:search fail
    meck:expect(learn_mem0, search, 2, {error, not_available}),

    Item = #knowledge_item{
        item_id      = learn_utils:new_id(),
        fix_type     = checklist,
        content      = <<"always validate input parameters before processing">>,
        applies_when = <<"validation tasks">>,
        status       = active,
        priority     = normal,
        created_at   = erlang:system_time(millisecond)
    },
    ok = learn_mem0_store:store_knowledge(Store, Item),

    %% ETS text scan fallback
    Results = learn_mem0_store:query(Store, <<"validate input">>, <<"active">>, 5),
    Ids = [I#knowledge_item.item_id || I <- Results],
    ?assert(lists:member(Item#knowledge_item.item_id, Ids)),

    meck:expect(learn_mem0, search, 2, {ok, []}).

list_pinned_items(Config) ->
    Store = proplists:get_value(store, Config),
    Pinned = sample_item(<<"skill">>, active),
    Normal = sample_item(<<"skill">>, active),
    PinnedWithPriority = Pinned#knowledge_item{priority = pinned},

    learn_mem0_store:store_knowledge(Store, PinnedWithPriority),
    learn_mem0_store:store_knowledge(Store, Normal),

    Pinned2 = learn_mem0_store:list_pinned(Store, <<"active">>),
    PinnedIds = [I#knowledge_item.item_id || I <- Pinned2],
    ?assert(lists:member(PinnedWithPriority#knowledge_item.item_id, PinnedIds)),
    ?assertNot(lists:member(Normal#knowledge_item.item_id, PinnedIds)).

count_by_status(Config) ->
    Store = proplists:get_value(store, Config),
    Counts = learn_mem0_store:count_by_status(Store),
    ?assert(is_map(Counts)),
    %% We've stored active and candidate items above
    ?assert(maps:get(active, Counts, 0) >= 0).

%% ---------------------------------------------------------------------------
%% Trace tests
%% ---------------------------------------------------------------------------

store_and_retrieve_trace(Config) ->
    Store = proplists:get_value(store, Config),
    Trace = sample_trace(success, 0.9),

    learn_mem0_store:store_trace(Store, Trace),
    timer:sleep(10),

    Got = learn_mem0_store:get_trace(Store, Trace#trace.trace_id),
    ?assertMatch(#trace{}, Got),
    ?assertEqual(Trace#trace.task_input,  Got#trace.task_input),
    ?assertEqual(success, Got#trace.outcome#outcome.status).

mark_trace_analyzed(Config) ->
    Store = proplists:get_value(store, Config),
    Trace = sample_trace(failure, 0.0),
    learn_mem0_store:store_trace(Store, Trace),
    timer:sleep(10),

    learn_mem0_store:mark_trace_analyzed(Store, Trace#trace.trace_id),
    timer:sleep(10),

    Got = learn_mem0_store:get_trace(Store, Trace#trace.trace_id),
    ?assertEqual(true, Got#trace.analyzed).

unanalyzed_failures_prioritised(Config) ->
    Store = proplists:get_value(store, Config),
    Fail  = sample_trace(failure, 0.0),
    Succ  = sample_trace(success, 1.0),

    learn_mem0_store:store_trace(Store, Fail),
    learn_mem0_store:store_trace(Store, Succ),
    timer:sleep(10),

    Unanalyzed = learn_mem0_store:get_unanalyzed_traces(Store, 20, true),
    case [T || T <- Unanalyzed,
               T#trace.trace_id =:= Fail#trace.trace_id] of
        [] -> ct:fail("failure trace not in unanalyzed results");
        _  ->
            FailIdx = index_of(Fail#trace.trace_id, [T#trace.trace_id || T <- Unanalyzed]),
            SuccIdx = index_of(Succ#trace.trace_id, [T#trace.trace_id || T <- Unanalyzed]),
            case {FailIdx, SuccIdx} of
                {F, S} when F =/= not_found, S =/= not_found ->
                    ?assert(F < S);  %% failure must come before success
                _ -> ok
            end
    end.

count_traces(Config) ->
    Store  = proplists:get_value(store, Config),
    Counts = learn_mem0_store:count_traces(Store),
    ?assert(is_map(Counts)),
    ?assert(maps:get(total, Counts, 0) >= 0).

%% ---------------------------------------------------------------------------
%% Eval tests
%% ---------------------------------------------------------------------------

eval_crud(Config) ->
    Store = proplists:get_value(store, Config),
    Case  = #eval_case{
        eval_id         = learn_utils:new_id(),
        task_input      = <<"What is 2+2?">>,
        expected_output = <<"4">>,
        tags            = [<<"math">>],
        source          = <<"manual">>,
        created_at      = erlang:system_time(millisecond)
    },
    learn_mem0_store:store_eval_case(Store, Case),
    timer:sleep(10),

    All = learn_mem0_store:list_eval_cases(Store, []),
    Ids = [C#eval_case.eval_id || C <- All],
    ?assert(lists:member(Case#eval_case.eval_id, Ids)),

    Count = learn_mem0_store:count_eval_cases(Store),
    ?assert(Count >= 1).

eval_tag_filter(Config) ->
    Store = proplists:get_value(store, Config),
    C1 = eval_case_with_tags([<<"erlang">>, <<"otp">>]),
    C2 = eval_case_with_tags([<<"python">>]),
    learn_mem0_store:store_eval_case(Store, C1),
    learn_mem0_store:store_eval_case(Store, C2),
    timer:sleep(10),

    ErlangCases = learn_mem0_store:list_eval_cases(Store, [<<"erlang">>]),
    ErlangIds   = [C#eval_case.eval_id || C <- ErlangCases],
    ?assert(lists:member(C1#eval_case.eval_id, ErlangIds)),
    ?assertNot(lists:member(C2#eval_case.eval_id, ErlangIds)).

%% ---------------------------------------------------------------------------
%% Helpers
%% ---------------------------------------------------------------------------

sample_item(FixTypeBin, Status) ->
    #knowledge_item{
        item_id      = learn_utils:new_id(),
        fix_type     = binary_to_atom(FixTypeBin, utf8),
        content      = <<"Always verify input before processing">>,
        applies_when = <<"validation and input handling">>,
        tags         = [<<"general">>],
        priority     = normal,
        status       = Status,
        created_at   = erlang:system_time(millisecond)
    }.

sample_trace(OutcomeStatus, Score) ->
    #trace{
        trace_id     = learn_utils:new_id(),
        task_input   = <<"Sample task input">>,
        final_output = <<"Sample output">>,
        outcome      = #outcome{
            status        = OutcomeStatus,
            score         = Score,
            signal_source = <<"test">>
        },
        steps      = [],
        created_at = erlang:system_time(millisecond),
        analyzed   = false
    }.

eval_case_with_tags(Tags) ->
    #eval_case{
        eval_id    = learn_utils:new_id(),
        task_input = <<"Test question">>,
        tags       = Tags,
        source     = <<"manual">>,
        created_at = erlang:system_time(millisecond)
    }.

index_of(_Id, []) -> not_found;
index_of(Id, [Id | _]) -> 1;
index_of(Id, [_ | Rest]) ->
    case index_of(Id, Rest) of
        not_found -> not_found;
        N         -> N + 1
    end.
