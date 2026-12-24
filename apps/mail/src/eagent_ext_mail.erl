-module(eagent_ext_mail).
-behaviour(eagent_ext).
-export([extension/0, approved/1, rejected/1]).

%% Mail as an extension of eAgent's core (eagent_ext): an instance's mailbox, read over
%% IMAP and sent through over SMTP (eagent_mail, apps/mail). Its tools (the reading ones
%% read-only), its approval kind, its profile section (the operator's only: it names the
%% servers and the passwords' variables), its routes, its process and its event handler
%% (which instances watch their mail, kept up to date as profiles change).
extension() ->
    RO = eagent_mail:read_only(),
    #{tools => [case lists:member(N, RO) of
                    true -> {N, S, {eagent_mail, tool}, #{read_only => true}};
                    false -> {N, S, {eagent_mail, tool}}
                end || N := S <- eagent_mail:schemas()],
      approval_kinds => [{<<"mail">>, ?MODULE}],
      profile_sections =>
          [{<<"mail">>, {eagent_mail, valid},
            <<"{address, name?, imap?: {host, port?, tls?: implicit | starttls, user, password_env}, "
              "smtp?: {host, port?, tls?: starttls | implicit, user?, password_env?}, folders?: [name], sent_folder?, "
              "allow_to?: [\"a@b\" | \"@domain\"], watch?: {folder?, every_min?, react?}, "
              "attachments?: \"<root>/<dir>\", max_attachment_mb?}">>}],
      operator_sections => [<<"mail">>],
      %% under /api/profiles/:id: a client token reaches its own instances' only (nova_auth)
      routes =>
          [{"/api/profiles/:id/mail",     mail_handler, []},
           {"/api/profiles/:id/mail/:op", mail_handler, []}],
      event_handlers => [{eagent_mail, event}],
      children => [#{id => eagent_mail, start => {eagent_mail, start_link, []},
                     restart => permanent, shutdown => 5000, type => worker, modules => [eagent_mail]}]}.

%% A decided approval of kind mail: an instance's mail, sent only now.
approved(Action) -> eagent_mail:execute(Action).
rejected(_Action) -> ok.
