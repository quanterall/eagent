%% commerce_sessions.erl — checkout sessions (ACP's, UCP's) and idempotency
%% keys, kept in this node: a session by its id, an answer by its key, so a
%% retried POST gets the first answer and a different body with the same key
%% is refused. Sessions older than a day are forgotten.
-module(commerce_sessions).
-behaviour(gen_server).

-export([start_link/0, put/2, get/1, update/2, idempotent/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(TAB, commerce_sessions).
-define(KEEP_MS, 86_400_000).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-spec put(binary(), map()) -> ok.
put(Id, S) -> ets:insert(?TAB, {{session, Id}, S, now_ms()}), ok.

-spec get(binary()) -> {ok, map()} | error.
get(Id) -> case ets:lookup(?TAB, {session, Id}) of [{_, S, _}] -> {ok, S}; [] -> error end.

%% F(Session) -> {Reply, NewSession} | {Reply, unchanged}, one at a time per node.
-spec update(binary(), fun((map()) -> {term(), map() | unchanged})) -> term() | {error, not_found}.
update(Id, F) -> gen_server:call(?MODULE, {update, Id, F}, 120_000).

%% The answer for this key: F() the first time, the same answer after;
%% {error, idempotency_conflict} for another body, {error, in_flight} meanwhile.
-spec idempotent(binary(), binary(), fun(() -> term())) -> term().
idempotent(Key, BodyHash, F) ->
    case gen_server:call(?MODULE, {claim, Key, BodyHash}) of
        {done, R} -> R;
        conflict -> {error, idempotency_conflict};
        in_flight -> {error, idempotency_in_flight};
        claimed ->
            R = try F() catch C:E -> gen_server:call(?MODULE, {unclaim, Key}), erlang:raise(C, E, []) end,
            gen_server:call(?MODULE, {done, Key, BodyHash, R}),
            R
    end.

init([]) ->
    ets:new(?TAB, [named_table, public, set, {read_concurrency, true}]),
    erlang:send_after(600_000, self(), sweep),
    {ok, #{}}.

handle_call({update, Id, F}, _From, S) ->
    case ets:lookup(?TAB, {session, Id}) of
        [{_, Sess, _}] ->
            {Reply, New} = F(Sess),
            New =/= unchanged andalso ets:insert(?TAB, {{session, Id}, New, now_ms()}),
            {reply, Reply, S};
        [] -> {reply, {error, not_found}, S}
    end;
handle_call({claim, Key, H}, _From, S) ->
    case ets:lookup(?TAB, {idem, Key}) of
        [{_, {done, H, R}, _}] -> {reply, {done, R}, S};
        [{_, {done, _, _}, _}] -> {reply, conflict, S};
        [{_, {running, H}, _}] -> {reply, in_flight, S};
        [{_, {running, _}, _}] -> {reply, conflict, S};
        [] -> ets:insert(?TAB, {{idem, Key}, {running, H}, now_ms()}), {reply, claimed, S}
    end;
handle_call({done, Key, H, R}, _From, S) ->
    ets:insert(?TAB, {{idem, Key}, {done, H, R}, now_ms()}), {reply, ok, S};
handle_call({unclaim, Key}, _From, S) ->
    ets:delete(?TAB, {idem, Key}), {reply, ok, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info(sweep, S) ->
    Cut = now_ms() - ?KEEP_MS,
    ets:select_delete(?TAB, [{{'_', '_', '$1'}, [{'<', '$1', Cut}], [true]}]),
    erlang:send_after(600_000, self(), sweep),
    {noreply, S}.

now_ms() -> erlang:system_time(millisecond).
