%%% ncm_server.erl
%%% Owns the Python worker (priv/ncm_worker.py) as an Erlang port: started on
%%% the first request, stopped after idle_ms without one (its models take
%%% memory), restarted after a crash. Messages are JSON in {packet, 4}
%%% frames; requests carry an id the reply repeats, so several can be
%%% queued while the worker answers them one at a time.
%%%
%%% The worker gets the node's environment without credentials (the
%%% variables in ?SECRET_VARS are unset for it).
-module(ncm_server).
-behaviour(gen_server).

-export([start_link/0, request/2, status/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(SECRET_VARS, ["AGENTS_API_TOKEN", "VLLM_API_KEY", "EMBEDDINGS_API_KEY", "EMBEDDING_API_KEY",
                      "AGENTLEARN_LLM_API_KEY", "STEM_LLM_API_KEY", "OPENAI_API_KEY",
                      "ANTHROPIC_API_KEY", "OPENROUTER_API_KEY", "EAGENT_PEARL_TOKEN"]).
-define(START_TIMEOUT_MS, 120_000).      %% python + torch import

-record(st, {
    port      = undefined :: port() | undefined,
    ready     = false :: boolean(),
    next_id   = 1 :: pos_integer(),
    pending   = #{} :: #{pos_integer() => {gen_server:from(), reference()}},
    queued    = [] :: [{map(), gen_server:from(), timeout()}],   %% until the worker is ready
    loaded    = [] :: [binary()],
    worker    = #{} :: map(),                %% the worker's status reply
    last_used = 0 :: integer(),
    last_error = null :: binary() | null,
    start_timer = undefined :: reference() | undefined
}).

%% -- API ------------------------------------------------------------------------

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Send Req (a map without id) to the worker; the reply map, or an error.
-spec request(map(), timeout()) -> {ok, map()} | {error, term()}.
request(Req, Timeout) ->
    try gen_server:call(?MODULE, {request, Req, Timeout}, Timeout + 5_000)
    catch exit:{timeout, _} -> {error, timeout}
    end.

-spec status() -> map().
status() -> gen_server:call(?MODULE, status).

%% -- gen_server ---------------------------------------------------------------------

init([]) ->
    process_flag(trap_exit, true),
    erlang:send_after(tick_ms(), self(), idle_check),
    {ok, #st{}}.

handle_call({request, Req, Timeout}, From, S) ->
    case ensure_port(S) of
        {ok, #st{ready = true} = S1} -> {noreply, send(Req, From, Timeout, S1)};
        {ok, S1} -> {noreply, S1#st{queued = S1#st.queued ++ [{Req, From, Timeout}]}};
        {error, Why, S1} -> {reply, {error, Why}, S1}
    end;
handle_call(status, _From, S) ->
    {reply, #{running => S#st.port =/= undefined, ready => S#st.ready,
              loaded => S#st.loaded, pending => map_size(S#st.pending) + length(S#st.queued),
              worker => S#st.worker, last_error => S#st.last_error,
              python => list_to_binary(python())}, S};
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_call}, S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info({Port, {data, Bin}}, #st{port = Port} = S) ->
    case catch jsx:decode(Bin, [return_maps]) of
        #{<<"id">> := 0, <<"ready">> := true} ->       %% the worker started
            S1 = cancel_start_timer(S#st{ready = true}),
            S2 = lists:foldl(fun({R, F, T}, Acc) -> send(R, F, T, Acc) end, S1#st{queued = []}, S1#st.queued),
            {noreply, refresh_status(S2)};
        #{<<"id">> := Id} = Rep ->
            S1 = S#st{loaded = maps:get(<<"loaded">>, Rep, S#st.loaded)},
            case maps:take(Id, S1#st.pending) of
                {{From, TRef}, Rest} ->
                    erlang:cancel_timer(TRef),
                    reply(From, Rep),
                    {noreply, S1#st{pending = Rest}};
                error ->
                    {noreply, store_status(Rep, S1)}       %% a timed-out request, or our status
            end;
        _ ->
            logger:warning("[ncm] unreadable message from the worker (~b bytes)", [byte_size(Bin)]),
            {noreply, S}
    end;
handle_info({Port, {exit_status, Code}}, #st{port = Port} = S) ->
    logger:warning("[ncm] worker exited with status ~b~s", [Code, case Code of
                       137 -> " (killed: out of memory? one model needs about 2.7 GB)"; _ -> "" end]),
    {noreply, fail_all(S#st{port = undefined}, {worker_exited, Code})};
handle_info({'EXIT', Port, Why}, #st{port = Port} = S) ->
    {noreply, fail_all(S#st{port = undefined}, {worker_exited, Why})};
handle_info({timeout, Id}, S) ->
    case maps:take(Id, S#st.pending) of
        {{From, _}, Rest} ->
            %% the worker is still busy with it: start again rather than queue behind it
            gen_server:reply(From, {error, timeout}),
            logger:warning("[ncm] request ~b timed out; restarting the worker", [Id]),
            {noreply, fail_all(stop_port(S#st{pending = Rest}), worker_restarted)};
        error ->
            {noreply, S}
    end;
handle_info(start_timeout, S) ->
    logger:warning("[ncm] worker did not start within ~b s", [?START_TIMEOUT_MS div 1000]),
    {noreply, fail_all(stop_port(S#st{start_timer = undefined}), worker_start_timeout)};
handle_info(idle_check, S) ->
    erlang:send_after(tick_ms(), self(), idle_check),
    Idle = erlang:monotonic_time(millisecond) - S#st.last_used > idle_ms(),
    case S#st.port =/= undefined andalso Idle andalso map_size(S#st.pending) =:= 0 andalso S#st.queued =:= [] of
        true ->
            logger:notice("[ncm] worker idle; stopping it (models unloaded)"),
            {noreply, stop_port(S)};
        false ->
            {noreply, S}
    end;
handle_info(_Info, S) ->
    {noreply, S}.

terminate(_Reason, S) ->
    _ = stop_port(S),
    ok.

code_change(_OldVsn, S, _Extra) -> {ok, S}.

%% -- Internal -----------------------------------------------------------------------

ensure_port(#st{port = P} = S) when P =/= undefined -> {ok, S};
ensure_port(S) ->
    Python = python(),
    Priv = filename:absname(code:priv_dir(ncm)),
    Script = filename:absname(application:get_env(ncm, worker_script, filename:join(Priv, "ncm_worker.py"))),
    case filelib:is_regular(Python) orelse os:find_executable(Python) =/= false of
        false ->
            {error, {no_python, list_to_binary(Python)}, S};
        true ->
            Exe = case filelib:is_regular(Python) of true -> Python; false -> os:find_executable(Python) end,
            try open_port({spawn_executable, Exe},
                          [{args, ["-u", Script]}, {packet, 4}, binary, exit_status, use_stdio,
                           {cd, Priv}, {env, env()}]) of
                Port ->
                    logger:notice("[ncm] worker started (~s)", [Exe]),
                    TRef = erlang:send_after(?START_TIMEOUT_MS, self(), start_timeout),
                    {ok, S#st{port = Port, ready = false, start_timer = TRef,
                              last_used = erlang:monotonic_time(millisecond)}}
            catch
                error:Why -> {error, {cannot_start, Why}, S}
            end
    end.

send(Req, From, Timeout, #st{port = Port, next_id = Id} = S) ->
    port_command(Port, jsx:encode(Req#{<<"id">> => Id})),
    TRef = erlang:send_after(Timeout, self(), {timeout, Id}),
    S#st{next_id = Id + 1, pending = (S#st.pending)#{Id => {From, TRef}},
         last_used = erlang:monotonic_time(millisecond)}.

%% The worker's own status (device, torch), asked once it is ready.
refresh_status(#st{port = Port, next_id = Id} = S) ->
    port_command(Port, jsx:encode(#{<<"id">> => Id, <<"op">> => <<"status">>})),
    S#st{next_id = Id + 1}.

store_status(#{<<"device">> := _} = Rep, S) ->
    S#st{worker = maps:with([<<"device">>, <<"torch">>, <<"threads">>], Rep)};
store_status(_, S) -> S.

reply(From, #{<<"ok">> := true} = Rep) ->
    gen_server:reply(From, {ok, maps:without([<<"id">>, <<"ok">>], Rep)});
reply(From, Rep) ->
    gen_server:reply(From, {error, {worker, maps:get(<<"error">>, Rep, <<"unknown">>)}}).

fail_all(S, Why) ->
    [begin erlang:cancel_timer(T), gen_server:reply(F, {error, Why}) end
     || {F, T} <- maps:values(S#st.pending)],
    [gen_server:reply(F, {error, Why}) || {_, F, _} <- S#st.queued],
    cancel_start_timer(S#st{pending = #{}, queued = [], ready = false, loaded = [],
                            last_error = iolist_to_binary(io_lib:format("~0p", [Why]))}).

stop_port(#st{port = undefined} = S) -> S;
stop_port(#st{port = Port} = S) ->
    catch port_close(Port),
    receive {Port, {exit_status, _}} -> ok after 0 -> ok end,
    cancel_start_timer(S#st{port = undefined, ready = false, loaded = []}).

cancel_start_timer(#st{start_timer = undefined} = S) -> S;
cancel_start_timer(#st{start_timer = T} = S) ->
    erlang:cancel_timer(T),
    S#st{start_timer = undefined}.

env() ->
    [{V, false} || V <- ?SECRET_VARS] ++
    [{"HF_HOME", cache_dir()}, {"NCM_DEVICE", get(device, "NCM_DEVICE", "cpu")},
     {"NCM_THREADS", get(threads, "NCM_THREADS", "8")},
     {"NCM_MAX_LOADED", get(max_loaded, "NCM_MAX_LOADED", "1")},
     {"TOKENIZERS_PARALLELISM", "false"}, {"PYTHONUNBUFFERED", "1"}].

python() -> get(python, "NCM_PYTHON", "/opt/ncm/venv/bin/python").

%% Checkpoints and tokenizers: NCM_CACHE, else <AGENTS_DATA_DIR>/ncm.
cache_dir() ->
    case os:getenv("NCM_CACHE") of
        V when is_list(V), V =/= "" -> V;
        _ ->
            Data = case os:getenv("AGENTS_DATA_DIR") of
                D when is_list(D), D =/= "" -> D;
                _ -> "/data"
            end,
            filename:join(Data, "ncm")
    end.

get(Key, Var, Default) ->
    case os:getenv(Var) of
        V when is_list(V), V =/= "" -> V;
        _ ->
            case application:get_env(ncm, Key) of
                {ok, X} when is_list(X) -> X;
                {ok, X} when is_integer(X) -> integer_to_list(X);
                _ -> Default
            end
    end.

idle_ms() -> application:get_env(ncm, idle_ms, 900_000).
tick_ms() -> min(60_000, max(100, idle_ms() div 4)).
