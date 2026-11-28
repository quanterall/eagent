%% learn_mem0_store.erl
%%
%% Drop-in replacement for learn_store.erl using mem0 instead of SQLite.
%%
%% Architecture:
%%   Knowledge items  → mem0  (persistent, semantic search built-in)
%%   Traces           → ETS   (transient — consumed by learning cycle)
%%   Eval cases       → ETS   (provided per-session by the user)
%%   Eval runs        → ETS   (transient results)
%%
%% The ETS tables act as an in-process cache and fast lookup layer.
%% Knowledge items are also cached in ETS after loading from mem0 on startup.
%%
%% Persistence of traces, eval cases and eval runs (knowledge lives in mem0):
%% with AGENTLEARN_DATA_DIR (or the agentlearn `data_dir` setting) those ETS
%% tables are snapshotted every 60 s and at shutdown, and reloaded at start.
%% Unset (the default) = memory only, as before.
%%
%% Knowledge backend (AGENTLEARN_KNOWLEDGE_BACKEND, else the agentlearn
%% `knowledge_backend` setting):
%%   local (default)  knowledge items stay in this node: their ETS table is
%%                    snapshotted with the others (and right after every
%%                    change), and ranked by learn_kb_index in the
%%                    node's vector store (vecstore), with a
%%                    keyword scan when that is not available. No mem0.
%%   mem0             as described above and below.
%%
%% Lazy mem0 sync (backend mem0):
%%   • Writes that change knowledge content    → immediate mem0 call
%%   • Writes that change only counters/status → ETS immediately,
%%     async sync to mem0 every sync_interval_ms (default 60s)
%%     This avoids a mem0 round-trip on every single agent execution.

-module(learn_mem0_store).
-behaviour(gen_server).

-include("learn.hrl").

%% Public API (mirrors learn_store.erl exactly)
-export([
    start_link/0,
    start_link/1,
    store_knowledge/2, get_item/2, update_item/2,
    list_all/2, list_pinned/2,
    query/4, hybrid_query/4,
    update_effectiveness/3, deprecate/3,
    store_trace/2, get_trace/2, get_traces/2,
    get_unanalyzed_traces/3, mark_trace_analyzed/2, mark_trace_analyzed/3, store_trace_if/3,
    store_eval_case/2, list_eval_cases/2, count_eval_cases/1,
    store_eval_run/2, get_eval_run/2,
    count_by_status/1, count_traces/1,
    %% Extended for episodic persistence shim
    raw_exec/3, raw_query/3,
    knowledge_backend/0       %% local | mem0
]).

-export([init/1, handle_call/3, handle_cast/2,
         handle_info/2, terminate/2, code_change/3]).

-define(SYNC_INTERVAL_MS, 60_000).  %% Flush dirty counters to mem0 every minute
-define(MAX_TRACES,        2_000).  %% Rolling window of traces in ETS
-define(SNAPSHOT_MS,      60_000).  %% Trace/eval snapshot interval (when persisting)

%% ETS table names
-define(TAB_KNOWLEDGE, al_knowledge).   %% {item_id, #knowledge_item{}, mem0_id}
-define(TAB_MEM0_IDS,  al_mem0_ids).   %% {item_id, mem0_id}
-define(TAB_DIRTY,     al_dirty).      %% {item_id} — needs mem0 sync
-define(TAB_TRACES,    al_traces).     %% {trace_id, #trace{}}
-define(TAB_EVAL,      al_eval).       %% {eval_id, #eval_case{}}
-define(TAB_EVAL_RUNS, al_eval_runs).  %% {run_id, #eval_run_report{}}

-record(state, {
    sync_timer :: reference()
}).

%% ---------------------------------------------------------------------------
%% Public API
%% ---------------------------------------------------------------------------

start_link()     -> start_link(#{}).
start_link(Opts) ->
    gen_server:start_link({local, learn_store}, ?MODULE, Opts, []).

store_knowledge(Pid, Item)             -> gen_server:call(Pid, {store_knowledge, Item}, 30_000).
get_item(Pid, Id)                      -> gen_server:call(Pid, {get_item, Id}).
update_item(Pid, Item)                 -> gen_server:call(Pid, {update_item, Item}, 30_000).
list_all(Pid, Status)                  -> gen_server:call(Pid, {list_all, Status}).
list_pinned(Pid, Status)               -> gen_server:call(Pid, {list_pinned, Status}).
query(Pid, Ctx, Status, Limit)         -> gen_server:call(Pid, {query, Ctx, Status, Limit}, 30_000).
hybrid_query(Pid, Ctx, Status, Limit)  -> gen_server:call(Pid, {query, Ctx, Status, Limit}, 30_000).
update_effectiveness(Pid, Id, Helped)  -> gen_server:cast(Pid, {update_effectiveness, Id, Helped}).
deprecate(Pid, Id, Reason)             -> gen_server:call(Pid, {deprecate, Id, Reason}, 30_000).
store_trace(Pid, Trace)                -> gen_server:cast(Pid, {store_trace, Trace}).
get_trace(Pid, Id)                     -> gen_server:call(Pid, {get_trace, Id}).
get_traces(Pid, Limit)                 -> gen_server:call(Pid, {get_traces, Limit}).
get_unanalyzed_traces(Pid, Limit, PF)  -> gen_server:call(Pid, {get_unanalyzed, Limit, PF}).
mark_trace_analyzed(Pid, Id)           -> gen_server:cast(Pid, {mark_analyzed, Id}).
mark_trace_analyzed(Pid, Id, Seen)     -> gen_server:cast(Pid, {mark_analyzed, Id, Seen}).
store_trace_if(Pid, Trace, Seen)       -> gen_server:call(Pid, {store_trace_if, Trace, Seen}).
store_eval_case(Pid, Case)             -> gen_server:cast(Pid, {store_eval, Case}).
list_eval_cases(Pid, Tags)             -> gen_server:call(Pid, {list_eval, Tags}).
count_eval_cases(Pid)                  -> gen_server:call(Pid, count_eval).
store_eval_run(Pid, Report)            -> gen_server:cast(Pid, {store_eval_run, Report}).
get_eval_run(Pid, Id)                  -> gen_server:call(Pid, {get_eval_run, Id}).
count_by_status(Pid)                   -> gen_server:call(Pid, count_by_status).
count_traces(Pid)                      -> gen_server:call(Pid, count_traces).
raw_exec(_Pid, _Sql, _Params)          -> ok.       %% no-op (no SQL layer)
raw_query(_Pid, _Sql, _Params)         -> [].       %% no-op

%% ===========================================================================
%% gen_server callbacks
%% ===========================================================================

init(Opts) ->
    learn_mem0_cfg:set(maps:with(
        [base_url, api_key, user_id, agent_id], Opts)),

    %% Create ETS tables
    ets:new(?TAB_MEM0_IDS,  [named_table, set, public]),
    ets:new(?TAB_DIRTY,     [named_table, set, public]),
    process_flag(trap_exit, true),          %% so terminate/2 writes the snapshot
    Dir = ets_snapshot:usable_dir(data_dir()),
    Backend = knowledge_backend(),
    put(knowledge_backend, Backend),
    KnowledgeOpts = [named_table, set, public, {keypos, 1}, {read_concurrency, true}],
    case Backend of
        local -> ets_snapshot:restore(?TAB_KNOWLEDGE, Dir, fun() -> ets:new(?TAB_KNOWLEDGE, KnowledgeOpts) end);
        mem0  -> ets:new(?TAB_KNOWLEDGE, KnowledgeOpts)
    end,
    [ets_snapshot:restore(T, Dir, fun() -> ets:new(T, TOpts) end)
     || {T, TOpts} <- [{?TAB_TRACES,    [named_table, ordered_set, public, {keypos, 1}]},
                      {?TAB_EVAL,      [named_table, set, public, {keypos, 1}]},
                      {?TAB_EVAL_RUNS, [named_table, set, public, {keypos, 1}]}]],
    case Dir of
        undefined -> ok;
        _ ->
            logger:info("[mem0_store] persisting traces to ~s (~p restored)",
                        [Dir, ets:info(?TAB_TRACES, size)]),
            erlang:send_after(?SNAPSHOT_MS, self(), snapshot)
    end,
    put(snapshot_dir, Dir),

    case Backend of
        mem0 ->
            %% Load knowledge from mem0 into ETS cache (async — don't block init)
            spawn(fun() -> load_from_mem0() end);
        local ->
            Count = ets:info(?TAB_KNOWLEDGE, size),
            logger:info("[mem0_store] knowledge backend local: ~p item(s)~s", [Count,
                        case Dir of undefined -> " (memory only: no AGENTLEARN_DATA_DIR)"; _ -> "" end]),
            %% the index may be older or empty (new vector store): rebuild it
            %% once the node's vector store is up, without blocking init
            spawn(fun() -> reindex_when_available(30) end)
    end,

    %% Start dirty-sync timer
    Timer = erlang:send_after(?SYNC_INTERVAL_MS, self(), sync_dirty),
    {ok, #state{sync_timer = Timer}}.

%% ---------------------------------------------------------------------------
%% handle_call
%% ---------------------------------------------------------------------------

handle_call({store_knowledge, Item}, _From, State) ->
    {reply, do_store(Item), State};

handle_call({get_item, Id}, _From, State) ->
    Reply = case ets:lookup(?TAB_KNOWLEDGE, Id) of
        [{_, Item}] -> Item;
        []          -> undefined
    end,
    {reply, Reply, State};

handle_call({update_item, Item}, _From, State) ->
    {reply, do_store(Item), State};

handle_call({list_all, Status}, _From, State) ->
    Items = all_items(),
    Filtered = filter_by_status(Items, Status),
    Sorted   = lists:sort(fun(A, B) ->
        A#knowledge_item.created_at >= B#knowledge_item.created_at
    end, Filtered),
    {reply, Sorted, State};

handle_call({list_pinned, Status}, _From, State) ->
    Items = [I || I <- all_items(),
                  I#knowledge_item.priority =:= pinned,
                  status_matches(I#knowledge_item.status, Status)],
    {reply, Items, State};

handle_call({query, Ctx, Status, Limit}, _From, State) ->
    Reply = do_search(Ctx, Status, Limit),
    {reply, Reply, State};

handle_call({deprecate, Id, _Reason}, _From, State) ->
    case ets:lookup(?TAB_KNOWLEDGE, Id) of
        [{_, Item}] ->
            Updated = Item#knowledge_item{status = deprecated},
            ets:insert(?TAB_KNOWLEDGE, {Id, Updated}),
            persist_change(Id),
            {reply, ok, State};
        [] ->
            {reply, {error, not_found}, State}
    end;

handle_call({get_trace, Id}, _From, State) ->
    Reply = case ets:lookup(?TAB_TRACES, Id) of
        [{_, Trace}] -> Trace;
        []           -> undefined
    end,
    {reply, Reply, State};

handle_call({get_traces, Limit}, _From, State) ->
    All   = [T || {_, T} <- ets:tab2list(?TAB_TRACES)],
    Sorted = lists:sort(fun(A, B) ->
        A#trace.created_at >= B#trace.created_at
    end, All),
    {reply, lists:sublist(Sorted, Limit), State};

handle_call({store_trace_if, #trace{trace_id = Id} = Trace, Seen}, _From, State) ->
    Current = case ets:lookup(?TAB_TRACES, Id) of [{_, #trace{outcome = O}}] -> O; [] -> undefined end,
    case Current =:= Seen of
        true ->
            ets:insert(?TAB_TRACES, {Id, Trace}),
            evict_old_traces(),
            {reply, ok, State};
        false ->
            {reply, changed, State}
    end;
handle_call({get_unanalyzed, Limit, PrioritizeFailures}, _From, State) ->
    All = [T || {_, T} <- ets:tab2list(?TAB_TRACES),
                not T#trace.analyzed],
    Sorted = case PrioritizeFailures of
        true ->
            lists:sort(fun(A, B) ->
                ScoreA = case A#trace.outcome of
                    #outcome{status = failure} -> 0; _ -> 1 end,
                ScoreB = case B#trace.outcome of
                    #outcome{status = failure} -> 0; _ -> 1 end,
                if ScoreA =/= ScoreB -> ScoreA =< ScoreB;
                   true              -> A#trace.created_at =< B#trace.created_at
                end
            end, All);
        false ->
            lists:sort(fun(A, B) -> A#trace.created_at =< B#trace.created_at end, All)
    end,
    {reply, lists:sublist(Sorted, Limit), State};

handle_call({list_eval, Tags}, _From, State) ->
    Cases = [C || {_, C} <- ets:tab2list(?TAB_EVAL)],
    Filtered = case Tags of
        [] -> Cases;
        _  -> [C || C <- Cases,
                    lists:any(fun(T) -> lists:member(T, C#eval_case.tags) end, Tags)]
    end,
    {reply, Filtered, State};

handle_call(count_eval, _From, State) ->
    {reply, ets:info(?TAB_EVAL, size), State};

handle_call({get_eval_run, Id}, _From, State) ->
    Reply = case ets:lookup(?TAB_EVAL_RUNS, Id) of
        [{_, R}] -> R;
        []       -> undefined
    end,
    {reply, Reply, State};

handle_call(count_by_status, _From, State) ->
    Items  = all_items(),
    Counts = lists:foldl(fun(I, Acc) ->
        S = I#knowledge_item.status,
        maps:update_with(S, fun(N) -> N + 1 end, 1, Acc)
    end, #{}, Items),
    {reply, Counts, State};

handle_call(count_traces, _From, State) ->
    All    = [T || {_, T} <- ets:tab2list(?TAB_TRACES)],
    Total  = length(All),
    Success  = length([T || T <- All, T#trace.outcome =/= undefined,
                            T#trace.outcome#outcome.status =:= success]),
    Failure  = length([T || T <- All, T#trace.outcome =/= undefined,
                            T#trace.outcome#outcome.status =:= failure]),
    Partial  = length([T || T <- All, T#trace.outcome =/= undefined,
                            T#trace.outcome#outcome.status =:= partial]),
    Unanalyzed = length([T || T <- All, not T#trace.analyzed]),
    {reply, #{total => Total, success => Success, failure => Failure,
              partial => Partial, unanalyzed => Unanalyzed}, State};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown}, State}.

%% ---------------------------------------------------------------------------
%% handle_cast
%% ---------------------------------------------------------------------------

handle_cast({update_effectiveness, Id, Helped}, State) ->
    case ets:lookup(?TAB_KNOWLEDGE, Id) of
        [{_, Item}] ->
            TI   = Item#knowledge_item.times_injected + 1,
            TH   = Item#knowledge_item.times_helped + (if Helped -> 1; true -> 0 end),
            ER   = TH / TI,
            Updated = Item#knowledge_item{
                times_injected   = TI,
                times_helped     = TH,
                effectiveness_rate = ER,
                last_injected_at = erlang:system_time(millisecond)
            },
            ets:insert(?TAB_KNOWLEDGE, {Id, Updated}),
            case get(knowledge_backend) of
                mem0  -> ets:insert(?TAB_DIRTY, {Id});   %% lazy sync
                local -> ok                              %% next snapshot
            end
        ;
        [] -> ok
    end,
    {noreply, State};

handle_cast({store_trace, Trace}, State) ->
    ets:insert(?TAB_TRACES, {Trace#trace.trace_id, Trace}),
    %% Rolling window — evict oldest if over limit
    evict_old_traces(),
    {noreply, State};

handle_cast({mark_analyzed, Id, Seen}, State) ->
    case ets:lookup(?TAB_TRACES, Id) of
        [{_, #trace{outcome = Seen} = Trace}] ->
            ets:insert(?TAB_TRACES, {Id, Trace#trace{analyzed = true}});
        _ -> ok                                   %% changed meanwhile, or gone
    end,
    {noreply, State};
handle_cast({mark_analyzed, Id}, State) ->
    case ets:lookup(?TAB_TRACES, Id) of
        [{_, Trace}] ->
            ets:insert(?TAB_TRACES, {Id, Trace#trace{analyzed = true}});
        [] -> ok
    end,
    {noreply, State};

handle_cast({store_eval, Case}, State) ->
    ets:insert(?TAB_EVAL, {Case#eval_case.eval_id, Case}),
    {noreply, State};

handle_cast({store_eval_run, Report}, State) ->
    ets:insert(?TAB_EVAL_RUNS, {Report#eval_run_report.run_id, Report}),
    {noreply, State};

handle_cast(_Msg, State) -> {noreply, State}.

%% ---------------------------------------------------------------------------
%% handle_info — periodic dirty sync
%% ---------------------------------------------------------------------------

handle_info(sync_dirty, State) ->
    DirtyIds = [Id || {Id} <- ets:tab2list(?TAB_DIRTY)],
    case DirtyIds of
        [] -> ok;
        _  ->
            logger:debug("[mem0_store] syncing ~w dirty items to mem0",
                         [length(DirtyIds)]),
            spawn(fun() ->
                lists:foreach(fun sync_item_to_mem0/1, DirtyIds),
                %% Clear dirty set after sync
                lists:foreach(fun(Id) -> ets:delete(?TAB_DIRTY, Id) end, DirtyIds)
            end)
    end,
    Timer = erlang:send_after(?SYNC_INTERVAL_MS, self(), sync_dirty),
    {noreply, State#state{sync_timer = Timer}};

handle_info(snapshot, State) ->
    save_snapshot(),
    erlang:send_after(?SNAPSHOT_MS, self(), snapshot),
    {noreply, State};
handle_info(_Info, State) -> {noreply, State}.

terminate(_Reason, _State) ->
    %% Flush all dirty items synchronously on shutdown (backend mem0)
    DirtyIds = [Id || {Id} <- ets:tab2list(?TAB_DIRTY)],
    [lists:foreach(fun sync_item_to_mem0/1, DirtyIds) || get(knowledge_backend) =:= mem0],
    save_snapshot(),
    ok.

save_snapshot() ->
    case get(snapshot_dir) of
        undefined -> ok;
        Dir ->
            Tabs = [?TAB_TRACES, ?TAB_EVAL, ?TAB_EVAL_RUNS] ++
                   [?TAB_KNOWLEDGE || get(knowledge_backend) =:= local],
            case ets_snapshot:save(Tabs, Dir) of
                ok -> ok;
                {error, R} -> logger:warning("[mem0_store] snapshot to ~s failed: ~p", [Dir, R])
            end
    end.

data_dir() ->
    case os:getenv("AGENTLEARN_DATA_DIR") of
        D when is_list(D), D =/= "" -> D;
        _ -> application:get_env(learn, data_dir, undefined)
    end.

code_change(_OldVsn, State, _Extra) -> {ok, State}.

%% ===========================================================================
%% Internal — knowledge storage
%% ===========================================================================

do_store(Item) ->
    do_store(get(knowledge_backend), Item).

do_store(local, Item) ->
    Id = Item#knowledge_item.item_id,
    ets:insert(?TAB_KNOWLEDGE, {Id, Item}),
    save_knowledge(),
    case learn_kb_index:index(Item) of
        ok -> ok;
        {error, unavailable} -> ok;
        {error, R} -> logger:warning("[mem0_store] could not index ~s: ~p (keyword search only)", [Id, R])
    end,
    ok;
do_store(mem0, Item) ->
    Id       = Item#knowledge_item.item_id,
    Text     = format_memory_text(Item),
    Metadata = item_to_metadata(Item),

    %% Check if we already have a mem0 id for this item
    case ets:lookup(?TAB_MEM0_IDS, Id) of
        [{_, Mem0Id}] ->
            %% Update: in mem0 v1 we delete + re-add for full metadata update
            catch learn_mem0:delete(Mem0Id),
            add_to_mem0(Id, Text, Metadata);
        [] ->
            add_to_mem0(Id, Text, Metadata)
    end,
    ets:insert(?TAB_KNOWLEDGE, {Id, Item}),
    ok.

add_to_mem0(ItemId, Text, Metadata) ->
    case learn_mem0:add(Text, Metadata, false) of
        {ok, Mem0Id} ->
            ets:insert(?TAB_MEM0_IDS, {ItemId, Mem0Id});
        {error, deduplicated} ->
            %% mem0 considers this a duplicate — search to find its id
            case learn_mem0:search(Text, 1) of
                {ok, [#{<<"id">> := Mem0Id} | _]} ->
                    ets:insert(?TAB_MEM0_IDS, {ItemId, Mem0Id});
                _ -> ok
            end;
        {error, Reason} ->
            logger:warning("[mem0_store] add failed for ~s: ~p", [ItemId, Reason])
    end.

sync_item_to_mem0(ItemId) ->
    case ets:lookup(?TAB_KNOWLEDGE, ItemId) of
        [{_, Item}] ->
            Text     = format_memory_text(Item),
            Metadata = item_to_metadata(Item),
            case ets:lookup(?TAB_MEM0_IDS, ItemId) of
                [{_, Mem0Id}] ->
                    %% Update text + delete/re-add for metadata
                    catch learn_mem0:delete(Mem0Id),
                    add_to_mem0(ItemId, Text, Metadata);
                [] ->
                    add_to_mem0(ItemId, Text, Metadata)
            end;
        [] -> ok
    end.

do_search(Query, Status, Limit) ->
    StatusStr = case Status of
        undefined -> undefined;
        S when is_atom(S) -> atom_to_binary(S, utf8);
        S -> S
    end,
    Found = case get(knowledge_backend) of
        local ->
            case learn_kb_index:search(Query, Limit * 2) of
                {ok, Ids} -> {ok, [#{<<"metadata">> => #{<<"item_id">> => Id}} || Id <- Ids]};
                Err -> Err
            end;
        mem0 ->
            learn_mem0:search(Query, Limit * 2)
    end,
    case Found of
        {ok, Results} ->
            ItemIds = [maps:get(<<"item_id">>, maps:get(<<"metadata">>, R, #{}), undefined)
                       || R <- Results],
            ValidIds = [Id || Id <- ItemIds, Id =/= undefined],
            Items = [Item
                     || Id <- ValidIds,
                        {_, Item} <- ets:lookup(?TAB_KNOWLEDGE, Id),
                        status_matches(Item#knowledge_item.status, StatusStr)],
            lists:sublist(Items, Limit);
        {error, _} ->
            %% Fallback: keyword search over the ETS cache, ranked by how
            %% many of the query's words (4+ letters) an item contains
            Items = filter_by_status(all_items(), StatusStr),
            Words = [W || W <- re:split(string:lowercase(Query), <<"[^\\p{L}\\p{N}]+">>,
                                        [unicode, ucp, {return, binary}]),
                          string:length(W) >= 4],
            Scored = lists:filtermap(fun(I) ->
                Text = string:lowercase(<<(I#knowledge_item.content)/binary, " ",
                                          (I#knowledge_item.applies_when)/binary>>),
                case length([W || W <- lists:usort(Words), binary:match(Text, W) =/= nomatch]) of
                    0 -> false;
                    N -> {true, {N, I}}
                end
            end, Items),
            [I || {_, I} <- lists:sublist(lists:reverse(lists:keysort(1, Scored)), Limit)]
    end.

%% Backend local: a status change is a change worth keeping right away.
persist_change(Id) ->
    case get(knowledge_backend) of
        mem0 ->
            ets:insert(?TAB_DIRTY, {Id}),
            %% Status change → sync now rather than waiting for timer
            spawn(fun() -> sync_item_to_mem0(Id) end);
        local ->
            save_knowledge()
    end.

save_knowledge() ->
    case get(snapshot_dir) of
        undefined -> ok;
        Dir ->
            case ets_snapshot:save([?TAB_KNOWLEDGE], Dir) of
                ok -> ok;
                {error, R} -> logger:warning("[mem0_store] saving knowledge to ~s failed: ~p", [Dir, R])
            end
    end.

-spec knowledge_backend() -> local | mem0.
knowledge_backend() ->
    V = case os:getenv("AGENTLEARN_KNOWLEDGE_BACKEND") of
        E when is_list(E), E =/= "" -> E;
        _ -> application:get_env(learn, knowledge_backend, local)
    end,
    case string:lowercase(to_list(V)) of
        "mem0" -> mem0;
        _      -> local
    end.

to_list(A) when is_atom(A) -> atom_to_list(A);
to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(L) -> L.

%% Wait (up to Tries x 2 s) for the node's vector store, then index every item.
reindex_when_available(0) ->
    logger:info("[mem0_store] no vector store in this node: knowledge search is by keyword");
reindex_when_available(Tries) ->
    case learn_kb_index:available() of
        true ->
            Items = [I || {_, I} <- ets:tab2list(?TAB_KNOWLEDGE)],
            N = learn_kb_index:reindex(Items),
            logger:info("[mem0_store] indexed ~p of ~p knowledge item(s) in the vector store",
                        [N, length(Items)]);
        false ->
            receive after 2000 -> ok end,
            reindex_when_available(Tries - 1)
    end.

load_from_mem0() ->
    case learn_mem0:get_all() of
        {ok, Results} ->
            Items = lists:filtermap(fun(R) ->
                Meta = maps:get(<<"metadata">>, R, #{}),
                case maps:get(<<"type">>, Meta, undefined) of
                    <<"knowledge_item">> ->
                        Item = metadata_to_item(R),
                        Id   = Item#knowledge_item.item_id,
                        ets:insert(?TAB_KNOWLEDGE, {Id, Item}),
                        Mem0Id = maps:get(<<"id">>, R),
                        ets:insert(?TAB_MEM0_IDS, {Id, Mem0Id}),
                        {true, Item};
                    _ -> false
                end
            end, Results),
            logger:info("[mem0_store] loaded ~w knowledge items from mem0",
                        [length(Items)]);
        {error, Reason} ->
            logger:warning("[mem0_store] could not load from mem0: ~p  "
                           "(is mem0 server running at ~s?)",
                           [Reason, learn_mem0_cfg:base_url()])
    end.

%% ===========================================================================
%% Serialisation helpers
%% ===========================================================================

format_memory_text(#knowledge_item{content = C, applies_when = AW}) ->
    <<C/binary, "\n\nApplies when: ", AW/binary>>.

item_to_metadata(I) ->
    #{
        <<"type">>                   => <<"knowledge_item">>,
        <<"item_id">>                => I#knowledge_item.item_id,
        <<"fix_type">>               => atom_to_binary(I#knowledge_item.fix_type, utf8),
        <<"status">>                 => atom_to_binary(I#knowledge_item.status, utf8),
        <<"priority">>               => atom_to_binary(I#knowledge_item.priority, utf8),
        <<"tags">>                   => jiffy:encode(I#knowledge_item.tags),
        <<"source_trace_ids">>       => jiffy:encode(I#knowledge_item.source_trace_ids),
        <<"analyzer_id">>            => I#knowledge_item.analyzer_id,
        <<"created_at">>             => I#knowledge_item.created_at,
        <<"times_injected">>         => I#knowledge_item.times_injected,
        <<"times_helped">>           => I#knowledge_item.times_helped,
        <<"effectiveness_rate">>     => I#knowledge_item.effectiveness_rate,
        <<"validation_improvement">> => null_or(I#knowledge_item.validation_improvement),
        <<"validation_regressions">> => I#knowledge_item.validation_regressions
    }.

metadata_to_item(R) ->
    Meta  = maps:get(<<"metadata">>, R, #{}),
    Mem   = maps:get(<<"memory">>,   R, <<>>),
    %% Extract content: everything before "\n\nApplies when:"
    {Content, AppliesWhen} = split_memory_text(Mem),
    #knowledge_item{
        item_id              = maps:get(<<"item_id">>, Meta, learn_utils:new_id()),
        fix_type             = safe_atom(maps:get(<<"fix_type">>,  Meta, <<"skill">>), skill),
        content              = Content,
        applies_when         = AppliesWhen,
        status               = safe_atom(maps:get(<<"status">>,    Meta, <<"active">>), active),
        priority             = safe_atom(maps:get(<<"priority">>,  Meta, <<"normal">>), normal),
        tags                 = safe_list(maps:get(<<"tags">>,      Meta, <<"[]">>)),
        source_trace_ids     = safe_list(maps:get(<<"source_trace_ids">>, Meta, <<"[]">>)),
        analyzer_id          = maps:get(<<"analyzer_id">>,         Meta, <<>>),
        created_at           = maps:get(<<"created_at">>,          Meta, 0),
        times_injected       = maps:get(<<"times_injected">>,      Meta, 0),
        times_helped         = maps:get(<<"times_helped">>,        Meta, 0),
        effectiveness_rate   = maps:get(<<"effectiveness_rate">>,  Meta, 0.0),
        validation_improvement = maps:get(<<"validation_improvement">>, Meta, undefined),
        validation_regressions = maps:get(<<"validation_regressions">>,Meta, 0)
    }.

split_memory_text(Mem) ->
    Marker = <<"\n\nApplies when: ">>,
    case binary:split(Mem, Marker) of
        [Content, AW] -> {Content, AW};
        [All]         -> {All, <<>>}
    end.

%% ===========================================================================
%% ETS helpers
%% ===========================================================================

all_items() ->
    [Item || {_, Item} <- ets:tab2list(?TAB_KNOWLEDGE)].

filter_by_status(Items, undefined) -> Items;
filter_by_status(Items, Status) ->
    [I || I <- Items, status_matches(I#knowledge_item.status, Status)].

status_matches(_, undefined)       -> true;
status_matches(S, S)               -> true;
status_matches(S, B) when is_atom(S), is_binary(B) ->
    atom_to_binary(S, utf8) =:= B;
status_matches(_, _)               -> false.

evict_old_traces() ->
    case ets:info(?TAB_TRACES, size) of
        N when N > ?MAX_TRACES ->
            All    = lists:sort([{T#trace.created_at, Id}
                                 || {Id, T} <- ets:tab2list(?TAB_TRACES)]),
            Oldest = lists:sublist(All, N - ?MAX_TRACES),
            [ets:delete(?TAB_TRACES, Id) || {_, Id} <- Oldest];
        _ -> ok
    end.

null_or(undefined) -> null;
null_or(V)         -> V.

safe_atom(B, Default) when is_binary(B) ->
    try binary_to_existing_atom(B, utf8) catch _:_ -> Default end;
safe_atom(_, Default) -> Default.

safe_list(B) when is_binary(B) ->
    try jiffy:decode(B, [return_maps]) catch _:_ -> [] end;
safe_list(L) when is_list(L) -> L;
safe_list(_) -> [].
