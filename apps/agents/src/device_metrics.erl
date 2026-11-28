%% device_metrics.erl
%% In-memory time series of numeric metrics per device / software component,
%% so agents can look at what a target has been doing, not just its docs.
%%
%% Ingest: MQTT devices/<device>/metrics (mqtt_topic_router), HTTP
%% POST /api/devices/<device>/metrics (device_metrics_handler), or
%% record/3 directly. Payload (JSON), either form:
%%   {"ts": 1792104000000, "metrics": {"pressure_bar": 5.2, "temp_c": 41}}
%%   {"pressure_bar": 5.2, "temp_c": 41}               (ts = now)
%% ts: epoch milliseconds, epoch seconds, or an RFC 3339 string.
%%
%% Bounded memory (agents app env, defaults in brackets):
%%   metrics_max_series            [10000]   new series beyond this refused
%%   metrics_max_samples           [10000]   per series; oldest dropped
%%   metrics_retention_ms     [604800000]    7 days; older samples dropped
%%
%% Persistence: the tables are snapshotted to AGENTS_METRICS_DIR (else the
%% agents `metrics_dir` setting, default /data/metrics) every
%% metrics_snapshot_ms [60000] when changed, and at shutdown; reloaded at
%% start. A crash loses at most one interval. If the directory is not
%% writable the data stays in memory only (logged).
-module(device_metrics).
-behaviour(gen_server).

-export([start_link/0,
         record/3, ingest_json/2, parse_payload/1,
         list_devices/0, list_metrics/1, recent/3, summary/3,
         valid_name/1, snapshot/0, metrics_dir/0, delete_device/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(SAMPLES, device_metrics_samples).   %% ordered_set {{Dev, Metric, Ts, Seq}, Value}
-define(SERIES,  device_metrics_series).    %% set {{Dev, Metric}, Count, LastTs, LastValue}
-define(SWEEP_MS, 60_000).

%% -- API --------------------------------------------------------------------

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% All of a device's samples and series (its instance was deleted).
-spec delete_device(binary()) -> {ok, non_neg_integer()}.
delete_device(Dev) ->
    gen_server:call(?MODULE, {delete_device, Dev}).

%% Metrics :: #{Name => number()}; Ts :: epoch ms | undefined (now).
-spec record(binary(), map(), integer() | undefined) ->
    {ok, #{stored := non_neg_integer(), rejected := [map()]}} | {error, term()}.
record(Device, Metrics, Ts) when is_map(Metrics) ->
    case valid_name(Device) of
        false -> {error, invalid_device_id};
        true  -> gen_server:call(?MODULE, {record, Device, Metrics, ts(Ts)})
    end.

-spec ingest_json(binary(), binary()) -> {ok, map()} | {error, term()}.
ingest_json(Device, Json) ->
    case parse_payload(Json) of
        {ok, Ts, Metrics} -> record(Device, Metrics, Ts);
        {error, _} = Err  -> Err
    end.

-spec parse_payload(binary()) -> {ok, integer() | undefined, map()} | {error, term()}.
parse_payload(Json) ->
    try jsx:decode(Json, [return_maps]) of
        #{<<"metrics">> := M} = P when is_map(M) ->
            with_ts(P, M);
        P when is_map(P) ->
            with_ts(P, maps:without([<<"ts">>, <<"timestamp">>], P));
        _ ->
            {error, payload_not_an_object}
    catch _:_ ->
        {error, invalid_json}
    end.

%% [#{device, metrics, samples, last_seen}] sorted by device.
list_devices() ->
    Series = ets:tab2list(?SERIES),
    Devices = lists:usort([D || {{D, _}, _, _, _} <- Series]),
    [begin
         Mine = [S || {{D, _}, _, _, _} = S <- Series, D =:= Dev],
         #{device    => Dev,
           metrics   => length(Mine),
           samples   => lists:sum([C || {_, C, _, _} <- Mine]),
           last_seen => lists:max([T || {_, _, T, _} <- Mine])}
     end || Dev <- Devices].

%% [#{metric, samples, last_ts, last_value}] for one device ([] if unknown).
list_metrics(Device) ->
    [#{metric => M, samples => C, last_ts => T, last_value => V}
     || {{D, M}, C, T, V} <- lists:keysort(1, ets:tab2list(?SERIES)), D =:= Device].

%% Samples [{Ts, Value}] oldest first; Opts: since (ms), limit (newest N).
recent(Device, Metric, Opts) ->
    Since = maps:get(since, Opts, 0),
    Limit = maps:get(limit, Opts, 100),
    All = ets:select(?SAMPLES, [{{{Device, Metric, '$1', '_'}, '$2'},
                                 [{'>=', '$1', Since}], [{{'$1', '$2'}}]}]),
    lists:nthtail(max(0, length(All) - Limit), All).

%% Statistics over the last window_ms (default 1 h), or {error, no_data}.
summary(Device, Metric, Opts) ->
    Window = maps:get(window_ms, Opts, 3_600_000),
    Samples = recent(Device, Metric, #{since => now_ms() - Window, limit => 1_000_000}),
    case Samples of
        [] -> {error, no_data};
        _  -> {ok, stats(Samples, Window)}
    end.

%% Write the snapshot now (also done periodically and at shutdown).
snapshot() -> gen_server:call(?MODULE, snapshot, 60_000).

metrics_dir() ->
    case os:getenv("AGENTS_METRICS_DIR") of
        D when is_list(D), D =/= "" -> D;
        _ -> application:get_env(agents, metrics_dir, undefined)   %% none: in memory
    end.

%% Device ids and metric names: 1-128 of A-Z a-z 0-9 _ . : -
valid_name(N) when is_binary(N) ->
    re:run(N, <<"^[A-Za-z0-9_.:-]{1,128}$">>) =/= nomatch;
valid_name(_) ->
    false.

%% -- gen_server ---------------------------------------------------------------

init([]) ->
    process_flag(trap_exit, true),          %% so terminate/2 writes the snapshot
    Dir = case ets_snapshot:usable_dir(metrics_dir()) of
        undefined ->
            logger:warning("[device_metrics] ~s not writable: metrics kept in memory only",
                           [metrics_dir()]),
            undefined;
        D -> D
    end,
    L1 = ets_snapshot:restore(?SAMPLES, Dir, fun() ->
        ets:new(?SAMPLES, [named_table, ordered_set, protected, {read_concurrency, true}]) end),
    L2 = ets_snapshot:restore(?SERIES, Dir, fun() ->
        ets:new(?SERIES, [named_table, set, protected, {read_concurrency, true}]) end),
    case {L1, L2} of
        {loaded, loaded} ->
            logger:info("[device_metrics] restored ~p samples in ~p series from ~s",
                        [ets:info(?SAMPLES, size), ets:info(?SERIES, size), Dir]);
        {created, created} -> ok;
        _ ->
            %% one table loaded, the other not: they would disagree; start clean
            logger:warning("[device_metrics] incomplete snapshot in ~s; starting empty", [Dir]),
            ets:delete_all_objects(?SAMPLES), ets:delete_all_objects(?SERIES)
    end,
    self() ! sweep,                          %% apply retention to restored data
    erlang:send_after(snapshot_ms(), self(), snapshot),
    {ok, #{seq => 0, dir => Dir, dirty => false, saving => undefined}}.

handle_call({record, Dev, Metrics, Ts}, _From, #{seq := Seq0} = State) ->
    {Stored, Rejected, Seq} =
        maps:fold(fun(Name, Value, {S, R, Q}) ->
            case store(Dev, Name, Value, Ts, Q) of
                ok              -> {S + 1, R, Q + 1};
                {error, Reason} -> {S, [#{metric => Name, reason => Reason} | R], Q}
            end
        end, {0, [], Seq0}, Metrics),
    {reply, {ok, #{stored => Stored, rejected => lists:reverse(Rejected)}},
     State#{seq := Seq, dirty := maps:get(dirty, State) orelse Stored > 0}};
handle_call({delete_device, Dev}, _From, State) ->
    N = ets:select_delete(?SAMPLES, [{{{Dev, '_', '_', '_'}, '_'}, [], [true]}]),
    _ = ets:select_delete(?SERIES, [{{{Dev, '_'}, '_', '_', '_'}, [], [true]}]),
    {reply, {ok, N}, State#{dirty := true}};
handle_call(snapshot, _From, State) ->
    {reply, write_snapshot(State), State#{dirty := false}};
handle_call(_Req, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(_Msg, State) -> {noreply, State}.

handle_info(sweep, State) ->
    Before = ets:info(?SAMPLES, size),
    Cutoff = now_ms() - retention_ms(),
    [trim(Key, Cutoff, max_samples()) || {Key, _, _, _} <- ets:tab2list(?SERIES)],
    erlang:send_after(?SWEEP_MS, self(), sweep),
    {noreply, State#{dirty := maps:get(dirty, State) orelse ets:info(?SAMPLES, size) =/= Before}};
%% The periodic snapshot is written by a process of its own, so readings keep
%% being recorded meanwhile: saving 1.2 million samples to the store takes
%% about 4 s (seen in production, 2026-11-28), and every push waiting behind
%% it timed out after 5 s. One at a time; what changes meanwhile is dirty
%% again and goes with the next one.
handle_info(snapshot, #{dirty := true, saving := undefined} = State) ->
    erlang:send_after(snapshot_ms(), self(), snapshot),
    {_, Ref} = spawn_monitor(fun() -> ok = write_snapshot(State) end),
    {noreply, State#{dirty := false, saving := Ref}};
handle_info(snapshot, State) ->
    erlang:send_after(snapshot_ms(), self(), snapshot),
    {noreply, State};
handle_info({'DOWN', Ref, process, _, Why}, #{saving := Ref} = State) ->
    %% a snapshot that failed: its changes go with the next one
    {noreply, State#{saving := undefined, dirty := maps:get(dirty, State) orelse Why =/= normal}};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, State) ->
    _ = write_snapshot(State),
    ok.
code_change(_OldVsn, State, _Extra) -> {ok, State}.

%% -- Internal -------------------------------------------------------------------

store(Dev, Name, Value, Ts, Seq) ->
    Key = {Dev, Name},
    IsNew = not ets:member(?SERIES, Key),
    if
        not is_number(Value) -> {error, not_a_number};
        true ->
            case valid_name(Name) of
                false -> {error, invalid_metric_name};
                true when IsNew ->
                    case ets:info(?SERIES, size) >= max_series() of
                        true  -> {error, too_many_series};
                        false -> insert(Key, Value, Ts, Seq)
                    end;
                true -> insert(Key, Value, Ts, Seq)
            end
    end.

insert({Dev, Name} = Key, Value, Ts, Seq) ->
    ets:insert(?SAMPLES, {{Dev, Name, Ts, Seq}, Value}),
    {Count, LastTs, LastV} = case ets:lookup(?SERIES, Key) of
        [{_, C, T, V}] -> {C, T, V};
        []             -> {0, Ts, Value}
    end,
    {NewLastTs, NewLastV} = case Ts >= LastTs of
        true  -> {Ts, Value};
        false -> {LastTs, LastV}         %% late sample: keep the newest as "last"
    end,
    ets:insert(?SERIES, {Key, Count + 1, NewLastTs, NewLastV}),
    trim(Key, now_ms() - retention_ms(), max_samples()),
    ok.

%% Drop samples older than Cutoff, then the oldest beyond Max. Uses the
%% series' stored count and only touches the oldest keys (ordered_set), so
%% it is cheap enough to run on every insert.
trim({Dev, Name} = Key, Cutoff, Max) ->
    case ets:lookup(?SERIES, Key) of
        [{_, Count, _, _}] ->
            N1 = drop_oldest(Dev, Name, Count, fun({_, _, Ts, _}, _N) -> Ts < Cutoff end),
            N2 = drop_oldest(Dev, Name, N1, fun(_, N) -> N > Max end),
            case N2 of
                0 -> ets:delete(?SERIES, Key);
                _ -> ets:update_element(?SERIES, Key, {2, N2})
            end;
        [] ->
            ok
    end.

%% Delete oldest samples while Pred(Key, CountLeft) holds; returns count left.
drop_oldest(_Dev, _Name, 0, _Pred) -> 0;
drop_oldest(Dev, Name, N, Pred) ->
    case ets:next(?SAMPLES, {Dev, Name, -1 bsl 62, 0}) of
        {Dev, Name, _, _} = K ->
            case Pred(K, N) of
                true  -> ets:delete(?SAMPLES, K), drop_oldest(Dev, Name, N - 1, Pred);
                false -> N
            end;
        _ -> 0
    end.

stats(Samples, WindowMs) ->
    Values = [V || {_, V} <- Samples],
    N = length(Values),
    Mean = lists:sum(Values) / N,
    Var = lists:sum([(V - Mean) * (V - Mean) || V <- Values]) / N,
    {FirstTs, FirstV} = hd(Samples),
    {LastTs, LastV} = lists:last(Samples),
    #{count => N, min => lists:min(Values), max => lists:max(Values),
      mean => round4(Mean), stddev => round4(math:sqrt(Var)),
      first => FirstV, first_ts => FirstTs, last => LastV, last_ts => LastTs,
      window_ms => WindowMs, slope_per_min => slope_per_min(Samples)}.

%% Least-squares slope in value units per minute (0.0 for < 2 distinct times).
slope_per_min(Samples) ->
    N = length(Samples),
    Xs = [T / 60000 || {T, _} <- Samples],
    Ys = [V || {_, V} <- Samples],
    Mx = lists:sum(Xs) / N, My = lists:sum(Ys) / N,
    Sxx = lists:sum([(X - Mx) * (X - Mx) || X <- Xs]),
    case Sxx == 0 of
        true  -> 0.0;
        false -> round4(lists:sum([(X - Mx) * (Y - My) || {X, Y} <- lists:zip(Xs, Ys)]) / Sxx)
    end.

with_ts(P, Metrics) ->
    case maps:get(<<"ts">>, P, maps:get(<<"timestamp">>, P, undefined)) of
        undefined -> {ok, undefined, Metrics};
        T when is_integer(T), T < 100_000_000_000 -> {ok, T * 1000, Metrics};   %% seconds
        T when is_integer(T) -> {ok, T, Metrics};
        T when is_float(T) -> {ok, round(T * 1000), Metrics};                     %% float seconds
        T when is_binary(T) ->
            try {ok, calendar:rfc3339_to_system_time(binary_to_list(T), [{unit, millisecond}]), Metrics}
            catch _:_ -> {error, invalid_timestamp}
            end;
        _ -> {error, invalid_timestamp}
    end.

write_snapshot(#{dir := Dir}) ->
    case ets_snapshot:save([?SAMPLES, ?SERIES], Dir) of
        ok -> ok;
        {error, R} = E ->
            logger:warning("[device_metrics] snapshot to ~s failed: ~p", [Dir, R]),
            E
    end.

snapshot_ms() -> application:get_env(agents, metrics_snapshot_ms, 60_000).

ts(undefined) -> now_ms();
ts(T) when is_integer(T) -> T.

now_ms() -> erlang:system_time(millisecond).

round4(X) -> round(X * 10000) / 10000.

max_series()   -> application:get_env(agents, metrics_max_series, 10_000).
max_samples()  -> application:get_env(agents, metrics_max_samples, 10_000).
retention_ms() -> application:get_env(agents, metrics_retention_ms, 7 * 24 * 3_600_000).
