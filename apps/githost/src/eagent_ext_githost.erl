-module(eagent_ext_githost).
-behaviour(eagent_ext).
-export([extension/0, approved/1, rejected/1]).

%% A git host as an extension of eAgent's core (eagent_ext): an instance's pull requests,
%% issues and CI (eagent_githost, apps/githost). Its tools (the reading ones read-only),
%% its approval kind, its profile section (the operator's only: it names the host and
%% the token's variable), its routes, its process and its event handler (which instances
%% watch their host, kept up to date as profiles change).
extension() ->
    RO = eagent_githost:read_only(),
    #{tools => [case lists:member(N, RO) of
                    true -> {N, S, {eagent_githost, tool}, #{read_only => true}};
                    false -> {N, S, {eagent_githost, tool}}
                end || N := S <- eagent_githost:schemas()],
      approval_kinds => [{<<"git">>, ?MODULE}],
      profile_sections =>
          [{<<"git">>, {eagent_githost, valid},
            <<"{kind: gitea, url, token_env, repos: [\"owner/name\"], "
              "watch?: {every_min?, branches?: [name], react?: boolean | [kind]}}">>}],
      operator_sections => [<<"git">>],
      %% under /api/profiles/:id: a client token reaches its own instances' only (nova_auth)
      routes =>
          [{"/api/profiles/:id/git",     githost_handler, []},
           {"/api/profiles/:id/git/:op", githost_handler, []}],
      event_handlers => [{eagent_githost, event}],
      children => [#{id => eagent_githost, start => {eagent_githost, start_link, []},
                     restart => permanent, shutdown => 5000, type => worker, modules => [eagent_githost]}]}.

%% A decided approval of kind git: an instance's write, made only now.
approved(Action) -> eagent_githost:execute(Action).
rejected(_Action) -> ok.
