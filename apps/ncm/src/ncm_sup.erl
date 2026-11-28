%%% ncm_sup.erl
-module(ncm_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    {ok, {#{strategy => one_for_one, intensity => 5, period => 60},
          [#{id => ncm_server, start => {ncm_server, start_link, []}, shutdown => 10000}]}}.
