-module(eagent_ext_files).
-behaviour(eagent_ext).
-export([extension/0, approved/1, rejected/1]).

%% Local files as an extension of eAgent's core (eagent_ext): an instance's folders,
%% organized, archived and sent over ssh (eagent_files, apps/files). Its tools, its
%% approval kind, its profile section (the operator's only: it names the node's
%% directories and the hosts archives go to), its routes and its process.
extension() ->
    #{tools => [{N, S, {eagent_files, tool}} || N := S <- eagent_files:schemas()],
      approval_kinds => [{<<"files">>, ?MODULE}],
      profile_sections =>
          [{<<"files">>, {eagent_files, valid},
            <<"{roots: [{name, path (absolute)}], archives?: \"<root>/<dir>\", "
              "destinations?: [{name, target: \"user@host:/path\", method?: rsync | scp, port?, identity_file?}], "
              "max_archive_mb?}">>}],
      operator_sections => [<<"files">>],
      %% under /api/profiles/:id: a client token reaches its own instances' only (nova_auth)
      routes =>
          [{"/api/profiles/:id/files",     files_handler, []},
           {"/api/profiles/:id/files/:op", files_handler, []}],
      children => [#{id => eagent_files, start => {eagent_files, start_link, []},
                     restart => permanent, shutdown => 5000, type => worker, modules => [eagent_files]}]}.

%% A decided approval of kind files: an instance's organizing, or a send, made only now.
approved(Action) -> eagent_files:execute(Action).
rejected(_Action) -> ok.
