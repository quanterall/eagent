%% learn_sup.erl — Top-level supervisor
%%
%% Supervision tree:
%%
%%   learn_sup  (one_for_one)
%%   └── learn_mem0_store   (gen_server — mem0-backed persistence)
%%
%% The engine is started lazily via start_engine/1
%% (learn_profile_runner:engine/0).

-module(learn_sup).
-behaviour(supervisor).

-export([start_link/0, start_engine/1]).
-export([init/1]).

-define(SERVER, ?MODULE).

start_link() ->
    supervisor:start_link({local, ?SERVER}, ?MODULE, []).

start_engine(Config) ->
    ChildSpec = #{
        id      => learn_engine,
        start   => {learn_engine, start_link, [Config]},
        restart => permanent,
        shutdown=> 5000,
        type    => worker,
        modules => [learn_engine]
    },
    supervisor:start_child(?SERVER, ChildSpec).

init([]) ->
    StoreSpec = #{
        id      => learn_store,
        start   => {learn_mem0_store, start_link, []},
        restart => permanent,
        shutdown=> 5000,
        type    => worker,
        modules => [learn_mem0_store]
    },
    {ok, {
        #{strategy => one_for_one, intensity => 5, period => 60},
        [StoreSpec]
    }}.
