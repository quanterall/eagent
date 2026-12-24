-module(eagent_ext_brief).
-behaviour(eagent_ext).
-export([extension/0]).

%% The morning brief as an extension of eAgent's core (eagent_ext): what waits for an
%% instance's owner, mailed at the time its profile says (eagent_brief, apps/brief). Its
%% tool (read-only), its profile section (the operator's only: it sends mail), its
%% routes, its process and its event handler (which instances have a brief).
extension() ->
    #{tools => [{N, S, {eagent_brief, tool}, #{read_only => true}} || N := S <- eagent_brief:schemas()],
      profile_sections =>
          [{<<"brief">>, {eagent_brief, valid},
            <<"{at: \"HH:MM\" (the node's local time), days?: [mon..sun], to?: [address], summarize?: boolean}">>}],
      operator_sections => [<<"brief">>],
      routes =>
          [{"/api/profiles/:id/brief",     brief_handler, []},
           {"/api/profiles/:id/brief/:op", brief_handler, []}],
      event_handlers => [{eagent_brief, event}],
      children => [#{id => eagent_brief, start => {eagent_brief, start_link, []},
                     restart => permanent, shutdown => 5000, type => worker, modules => [eagent_brief]}]}.
