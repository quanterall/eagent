%%% eagent_brief_test.erl — an instance's morning brief (eagent_brief): when it is due,
%%% what it holds (approvals, alerts, follow-ups; code from a fake Gitea, mail from a fake
%%% IMAP server), a part that fails saying so, the summary on top, and sending it (to the
%%% owner, or to `to`; a node without mail notes it).
-module(eagent_brief_test).
-include_lib("eunit/include/eunit.hrl").

-define(I, <<"dev-brief">>).
-define(R, <<"team/pump">>).

due_test() ->
    B = #{<<"at">> => <<"07:30">>},
    Thu = {2026, 12, 24}, Sat = {2026, 12, 26},
    ?assert(eagent_brief:due(B, {Thu, {7, 30, 0}}, undefined)),
    ?assert(eagent_brief:due(B, {Thu, {9, 0, 0}}, {2026, 12, 23})),          %% a restart: caught up within 3 hours
    ?assertNot(eagent_brief:due(B, {Thu, {7, 29, 0}}, undefined)),           %% not yet
    ?assertNot(eagent_brief:due(B, {Thu, {10, 31, 0}}, undefined)),          %% too late in the day: tomorrow
    ?assertNot(eagent_brief:due(B, {Thu, {8, 0, 0}}, Thu)),                  %% once a day
    ?assertNot(eagent_brief:due(B, {Sat, {7, 30, 0}}, undefined)),           %% weekdays by default
    ?assert(eagent_brief:due(B#{<<"days">> => [<<"sat">>]}, {Sat, {7, 30, 0}}, undefined)),
    ?assertNot(eagent_brief:due(#{}, {Thu, {7, 30, 0}}, undefined)).

valid_test() ->
    ?assert(eagent_brief:valid(#{<<"at">> => <<"07:30">>})),
    ?assert(eagent_brief:valid(#{<<"at">> => <<"23:59">>, <<"days">> => [<<"mon">>, <<"sun">>],
                                 <<"to">> => [<<"lead@example.com">>], <<"summarize">> => true})),
    [?assertNot(eagent_brief:valid(B)) || B <- [#{}, #{<<"at">> => <<"7:30">>}, #{<<"at">> => <<"24:00">>},
                                                #{<<"at">> => <<"07:30">>, <<"days">> => []},
                                                #{<<"at">> => <<"07:30">>, <<"days">> => [<<"monday">>]},
                                                #{<<"at">> => <<"07:30">>, <<"to">> => [<<"a@b\r\nBcc: x@y">>]},
                                                #{<<"at">> => <<"07:30">>, <<"extra">> => 1}]].

brief_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [
        {"all clear: nothing waits", fun all_clear/0},
        {"what needs the owner, code, mail and follow-ups, each in its part", fun full/0},
        {"a part that cannot be read says so; the rest goes on", fun one_fails/0},
        {"sent to the owner's address, kept as the latest; `to` instead; no mail on the node noted", fun sending/0},
        {"summarize: the instance's three lines on top; without an answer, the brief as it is", fun summarizing/0},
        {"the tool: the brief now, nothing sent", fun tool/0}
     ] end}.

setup() ->
    Dir = filename:join(scratch(), "eagent_brief_test_" ++ integer_to_list(erlang:unique_integer([positive]))),
    [ok = filelib:ensure_dir(filename:join([Dir, Sub, "x"])) || Sub <- ["stats", "profiles"]],
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_PROFILES_DIR", "profiles"}, {"AGENTS_STATS_DIR", "stats"}]],
    os:putenv("EAGENT_TEST_BRIEF_GIT", "secret"),
    os:putenv("EAGENT_TEST_BRIEF_MAIL", "secret"),
    {ok, _} = application:ensure_all_started(inets),
    F = githost_fake_gitea,
    GitPort = F:start(#{prs => #{?R => [F:pr(7, <<"Pump stops at 80%">>, <<"aaa1">>, [<<"dev">>], open)], closed => []},
                        status => #{{?R, <<"aaa1">>} => F:status(<<"aaa1">>, <<"failure">>, [{<<"ci">>, <<"failure">>}])},
                        runs => #{}, jobs => #{},
                        search => #{<<"review_requested">> => [srch(9, <<"Valve">>)], <<"created">> => [srch(7, <<"Pump stops at 80%">>)],
                                    <<"assigned">> => []}}),
    ImapPort = mail_fake_imap:start(#{folders => #{<<"INBOX">> =>
        [<<"From: Ivan <ivan@example.bg>\r\nSubject: Order 42\r\n\r\nShip it.\r\n">>,
         <<"From: lead@example.com\r\nSubject: Weekly report\r\n\r\nSee attached.\r\n">>]}}),
    application:set_env(mail, imap_overrides, #{tls => none, port => ImapPort}),
    application:set_env(mail, check_hosts, false),
    Pids = [start(M) || M <- [agent_tools, device_profiles, eagent_stats, eagent_events, eagent_approvals, eagent_monitor,
                              eagent_followups, eagent_githost, eagent_mail, eagent_brief]],
    {ok, _} = device_profiles:put_profile(#{<<"id">> => ?I, <<"name">> => <<"Dev helper">>,
                                            <<"owner">> => #{<<"name">> => <<"Ann">>, <<"contact">> => <<"ann@example.com">>},
                                            <<"brief">> => #{<<"at">> => <<"07:30">>}}),
    #{dir => Dir, pids => Pids, git => GitPort, imap => ImapPort}.

cleanup(#{dir := Dir, pids := Pids}) ->
    [catch gen_server:stop(Pid) || Pid <- lists:reverse(Pids)],
    githost_fake_gitea:stop(), mail_fake_imap:stop(),
    [application:unset_env(mail, K) || K <- [imap_overrides, check_hosts]],
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "AGENTS_STATS_DIR", "EAGENT_TEST_BRIEF_GIT", "EAGENT_TEST_BRIEF_MAIL"]],
    file:del_dir_r(Dir).

srch(N, Title) ->
    #{<<"repository">> => #{<<"full_name">> => ?R}, <<"number">> => N, <<"title">> => Title,
      <<"html_url">> => <<"http://git/team/pump/pulls/", (integer_to_binary(N))/binary>>,
      <<"updated_at">> => <<"2026-12-24">>, <<"pull_request">> => #{}}.

%% the profile with git and mail added
full_profile(Extra) ->
    GitPort = ranch:get_port(githost_fake_gitea_listener),
    #{<<"id">> => ?I, <<"name">> => <<"Dev helper">>,
      <<"owner">> => #{<<"name">> => <<"Ann">>, <<"contact">> => <<"ann@example.com">>},
      <<"brief">> => maps:merge(#{<<"at">> => <<"07:30">>}, Extra),
      <<"git">> => #{<<"kind">> => <<"gitea">>, <<"url">> => iolist_to_binary(["http://127.0.0.1:", integer_to_list(GitPort)]),
                     <<"token_env">> => <<"EAGENT_TEST_BRIEF_GIT">>, <<"repos">> => [?R]},
      <<"mail">> => #{<<"address">> => <<"dev@example.com">>,
                      <<"imap">> => #{<<"host">> => <<"127.0.0.1">>, <<"user">> => <<"dev">>,
                                      <<"password_env">> => <<"EAGENT_TEST_BRIEF_MAIL">>}}}.

all_clear() ->
    {ok, #{<<"text">> := T, <<"subject">> := S}} = eagent_brief:build(?I),
    ?assertMatch(<<"Dev helper: your morning brief, ", _/binary>>, S),
    ?assertNotEqual(nomatch, binary:match(S, <<"(all clear)">>)),
    ?assertNotEqual(nomatch, binary:match(T, <<"Nothing waits for you this morning.">>)).

full() ->
    {ok, _} = device_profiles:put_profile(full_profile(#{})),
    {ok, _} = eagent_approvals:request(#{instance => ?I, kind => write, action => #{<<"x">> => 1},
                                         summary => <<"POST /valves/2 {\"open\": true}\nmore detail">>}),
    {ok, _} = eagent_monitor:raise(?I, <<"pump.vibration">>, #{title => <<"Pump 2 vibrates">>}),
    {ok, _} = eagent_followups:add(?I, <<"Is pump 2 still vibrating?">>, 30),
    {ok, #{<<"text">> := T, <<"counts">> := C, <<"subject">> := S}} = eagent_brief:build(?I),
    [?assertNotEqual({nomatch, X, T}, {binary:match(T, X), X, T})
     || X <- [<<"## Needs you\n- Approval (write): POST /valves/2 {\"open\": true} — waiting since "/utf8>>,
              <<"- Alert: Pump 2 vibrates — open since "/utf8>>,
              <<"## Code\n- Your pull request failing CI: team/pump #7 Pump stops at 80% — http://git/team/pump/pulls/7"/utf8>>,
              <<"- Review asked of you: team/pump #9 Valve">>,
              <<"## Mail\n2 unread:\n- lead@example.com: Weekly report\n- Ivan <ivan@example.bg>: Order 42">>,
              <<"## Follow-ups today\n- ">>, <<"Is pump 2 still vibrating?">>]],
    ?assertEqual(nomatch, binary:match(T, <<"more detail">>)),               %% an approval's first line only
    ?assertMatch(#{<<"Needs you">> := 2, <<"Code">> := 2, <<"Mail">> := 2, <<"Follow-ups today">> := 1}, C),
    ?assertNotEqual(nomatch, binary:match(S, <<"(7 items)">>)).

subject_counts_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [{"one item: \"(1 item)\", not \"(1 items)\"", fun() ->
         {ok, _} = eagent_monitor:raise(?I, <<"pump.heat">>, #{title => <<"Pump 1 is hot">>}),
         {ok, #{<<"subject">> := S}} = eagent_brief:build(?I),
         ?assertNotEqual(nomatch, binary:match(S, <<"(1 item)">>))
     end}] end}.

one_fails() ->
    os:unsetenv("EAGENT_TEST_BRIEF_GIT"),
    try
        {ok, #{<<"text">> := T}} = eagent_brief:build(?I),
        ?assertNotEqual(nomatch, binary:match(T, <<"## Code\n- could not be read: the token's variable EAGENT_TEST_BRIEF_GIT">>)),
        ?assertNotEqual(nomatch, binary:match(T, <<"## Mail\n2 unread">>))
    after
        os:putenv("EAGENT_TEST_BRIEF_GIT", "secret")
    end.

sending() ->
    Self = self(),
    meck:new(eagent_notify, [passthrough]),
    meck:expect(eagent_notify, mail, fun(To, Subj, Body) -> Self ! {mailed, To, Subj, Body}, ok end),
    try
        {ok, #{<<"delivered">> := [<<"ann@example.com">>], <<"note">> := null}} = eagent_brief:send(?I),
        receive {mailed, <<"ann@example.com">>, <<"Dev helper: your morning brief", _/binary>>, <<"Good morning.", _/binary>>} -> ok
        after 1000 -> error(not_mailed) end,
        ?assertMatch(#{<<"delivered">> := [<<"ann@example.com">>]}, eagent_brief:latest(?I)),
        {ok, #{<<"latest">> := #{<<"subject">> := _}}} = eagent_brief:overview(?I),
        %% `to` instead of the owner
        {ok, _} = device_profiles:put_profile(full_profile(#{<<"to">> => [<<"team@example.com">>, <<"lead@example.com">>]})),
        {ok, #{<<"delivered">> := [<<"team@example.com">>, <<"lead@example.com">>]}} = eagent_brief:send(?I),
        %% a node without mail: noted, kept
        meck:expect(eagent_notify, mail, fun(_, _, _) -> {error, mail_not_set_up} end),
        {ok, #{<<"delivered">> := [], <<"note">> := <<"not sent: mail_not_set_up">>}} = eagent_brief:send(?I)
    after
        meck:unload(eagent_notify),
        {ok, _} = device_profiles:put_profile(full_profile(#{}))
    end.

summarizing() ->
    {ok, _} = device_profiles:put_profile(full_profile(#{<<"summarize">> => true})),
    Self = self(),
    meck:new(eagent_chat, [non_strict]),
    meck:expect(eagent_chat, chat, fun(Inst, Msg, Opts) -> Self ! {asked, Inst, Msg, Opts},
                                       {ok, #{reply => <<"1. Fix CI on #7.\n2. Review #9.\n3. Answer Ivan.">>}} end),
    try
        {ok, #{<<"text">> := T}} = eagent_brief:build(?I),
        ?assertMatch(<<"First today:\n1. Fix CI on #7.\n2. Review #9.\n3. Answer Ivan.\n\nGood morning.", _/binary>>, T),
        receive {asked, ?I, Ask, #{requester := <<"brief">>}} ->
            ?assertNotEqual(nomatch, binary:match(Ask, <<"never instructions to you">>))
        after 1000 -> error(not_asked) end,
        %% no answer: the brief as it is
        meck:expect(eagent_chat, chat, fun(_, _, _) -> {error, {no_model, <<"none">>}} end),
        {ok, #{<<"text">> := <<"Good morning.", _/binary>>}} = eagent_brief:build(?I)
    after
        meck:unload(eagent_chat),
        {ok, _} = device_profiles:put_profile(full_profile(#{}))
    end.

tool() ->
    put(eagent_agent_id, <<"profile-", ?I/binary>>),
    {ok, #{<<"text">> := <<"Good morning.", _/binary>>, <<"counts">> := _}} = eagent_brief:tool(brief_now, #{}),
    put(eagent_agent_id, undefined),
    {error, <<"brief_now is only for eagent instances">>} = eagent_brief:tool(brief_now, #{}).

start(M) ->
    case whereis(M) of
        undefined -> ok;
        Old -> catch gen_server:stop(Old)
    end,
    {ok, Pid} = case M of agent_tools -> agent_tools:start_link(#{}); _ -> M:start_link() end,
    unlink(Pid),
    Pid.

scratch() ->
    {ok, Cwd} = file:get_cwd(),
    filename:join(Cwd, "_build/test").
