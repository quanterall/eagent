-module(commerce_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).

start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    W = fun(M) -> #{id => M, start => {M, start_link, []}, restart => permanent, shutdown => 5000,
                    type => worker, modules => [M]} end,
    {ok, {#{strategy => one_for_one, intensity => 5, period => 10},
          [W(commerce_sessions), W(commerce_ledger), W(commerce_shop_simple)]}}.
