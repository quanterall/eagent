-module(eagent_ext_market).
-behaviour(eagent_ext).
-export([extension/0]).

%% The AVER and AVERa market as an extension of eAgent's core (eagent_ext): the agents'
%% market tools (market_offers, market_buy, market_sell, market_deals, market_decide) and
%% the owner API's market routes. Its signatures go through the Averato network's key
%% process (eagent_ext_averato).
extension() ->
    #{tools => [{N, S, {eagent_market_tools, tool}} || N := S <- eagent_market_tools:schemas()],
      routes =>
          [{"/api/profiles/:id/market",       averato_handler, market_admin},
           {"/api/profiles/:id/market/:what", averato_handler, market_admin}]}.
