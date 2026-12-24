%%% eagent_githost_test.erl — an instance's git host (eagent_githost) against a fake
%%% Gitea (githost_fake_gitea): the profile's section checked, pull requests, a diff,
%%% issues, CI down to the failed step and the log's failure lines, the account's inbox,
%%% writes (an instance's wait for its owner; a person's are made at once), and the host
%%% watched (first look quiet; then new pull requests, reviews asked, CI failed and
%%% passed, merged; react tells the instance).
-module(eagent_githost_test).
-include_lib("eunit/include/eunit.hrl").

-define(I, <<"dev-helper">>).
-define(R, <<"team/pump">>).
-define(TOKEN_ENV, "EAGENT_TEST_GIT_TOKEN").

git_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [
        {"the profile's git: what is valid, and what is not", fun profile/0},
        {"pull requests, one with its files, reviews and CI, its diff and one file's", fun pulls/0},
        {"issues and one with its comments", fun issues/0},
        {"CI: checks, runs, jobs, the failed step; the log read down to the failure", fun ci/0},
        {"the inbox: reviews asked, my pull requests and which fail, issues assigned", fun inbox/0},
        {"an instance's writes wait for its owner; approved, they are made; a person's at once", fun writes/0},
        {"watched: the first look is quiet, then each change is an event once", fun watching/0},
        {"react: the instance told of a failed CI, as information", fun reacting/0},
        {"refused: another repository, no token variable, a wrong token, an unknown instance", fun refusals/0}
     ] end}.

setup() ->
    Dir = filename:join(scratch(), "eagent_githost_test_" ++ integer_to_list(erlang:unique_integer([positive]))),
    [ok = filelib:ensure_dir(filename:join([Dir, Sub, "x"])) || Sub <- ["stats", "profiles"]],
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_PROFILES_DIR", "profiles"}, {"AGENTS_STATS_DIR", "stats"}]],
    os:putenv(?TOKEN_ENV, "secret"),
    os:putenv("AGENTS_LOCAL_ONLY", "true"),
    {ok, _} = application:ensure_all_started(inets),
    Port = githost_fake_gitea:start(state()),
    Pids = [start(M) || M <- [agent_tools, device_profiles, eagent_stats, eagent_events, eagent_approvals, eagent_githost]],
    {ok, _} = device_profiles:put_profile(profile(Port, #{})),
    #{dir => Dir, pids => Pids, port => Port}.

cleanup(#{dir := Dir, pids := Pids}) ->
    [catch gen_server:stop(Pid) || Pid <- lists:reverse(Pids)],
    githost_fake_gitea:stop(),
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "AGENTS_STATS_DIR", ?TOKEN_ENV, "AGENTS_LOCAL_ONLY"]],
    file:del_dir_r(Dir).

port() -> ranch:get_port(githost_fake_gitea_listener).

profile(Port, Watch) ->
    #{<<"id">> => ?I, <<"name">> => <<"Dev helper">>, <<"owner">> => #{<<"name">> => <<"Dev lead">>},
      <<"git">> => maps:merge(#{<<"kind">> => <<"gitea">>,
                                <<"url">> => iolist_to_binary(["http://127.0.0.1:", integer_to_list(Port)]),
                                <<"token_env">> => list_to_binary(?TOKEN_ENV), <<"repos">> => [?R]},
                              case map_size(Watch) of 0 -> #{}; _ -> #{<<"watch">> => Watch} end)}.

state() ->
    F = githost_fake_gitea,
    #{prs => #{?R => [F:pr(7, <<"Pump stops at 80%">>, <<"aaa1">>, [<<"dev">>], open),
                      F:pr(8, <<"Docs">>, <<"bbb1">>, [], open)],
               closed => []},
      diffs => #{{?R, 7} => <<"diff --git a/src/pump.erl b/src/pump.erl\n--- a/src/pump.erl\n+++ b/src/pump.erl\n@@ -1 +1 @@\n-stop(80)\n+stop(90)\n"
                             "diff --git a/README.md b/README.md\n--- a/README.md\n+++ b/README.md\n@@ -1 +1 @@\n-x\n+y\n">>},
      files => #{{?R, 7} => [#{<<"filename">> => <<"src/pump.erl">>, <<"status">> => <<"changed">>, <<"additions">> => 1,
                               <<"deletions">> => 1}]},
      status => #{{?R, <<"aaa1">>} => F:status(<<"aaa1">>, <<"failure">>, [{<<"ci / check (pull_request)">>, <<"failure">>}]),
                  {?R, <<"bbb1">>} => F:status(<<"bbb1">>, <<"pending">>, [{<<"ci / check (pull_request)">>, <<"pending">>}]),
                  {?R, <<"main">>} => F:status(<<"ccc1">>, <<"success">>, [{<<"ci / check (push)">>, <<"success">>}])},
      runs => #{?R => [F:run(31, <<"aaa1">>, <<"completed">>, <<"failure">>, <<"feat/7">>)]},
      jobs => #{31 => [F:job(41, <<"check">>, <<"failure">>, [{<<"checkout">>, <<"success">>}, {<<"make ci">>, <<"failure">>}]),
                       F:job(42, <<"image">>, <<"skipped">>, [])]},
      logs => #{41 => iolist_to_binary(
                    [[<<"2026-12-24T11:00:0", (integer_to_binary(N rem 10))/binary, ".1Z \e[32m.\e[0m step ", (integer_to_binary(N))/binary, "\n">>]
                     || N <- lists:seq(1, 300)]
                    ++ [<<"2026-12-24T11:01:00.0Z Failures:\n">>,
                        <<"2026-12-24T11:01:00.1Z   1) pump_test:stops_at_80/0\n">>,
                        <<"2026-12-24T11:01:00.2Z      expected: 80\n">>,
                        <<"2026-12-24T11:01:00.3Z 121 tests, 1 failures\n">>,
                        <<"2026-12-24T11:01:00.4Z make: *** [Makefile:33: ci] Error 1\n">>])},
      issues => #{?R => [#{<<"number">> => 3, <<"title">> => <<"Pump noise">>, <<"state">> => <<"open">>,
                           <<"user">> => #{<<"login">> => <<"cat">>}, <<"assignees">> => [#{<<"login">> => <<"dev">>}],
                           <<"labels">> => [#{<<"name">> => <<"bug">>}], <<"comments">> => 1,
                           <<"html_url">> => <<"http://git/o/r/issues/3">>, <<"body">> => <<"It hums.">>}]},
      search => #{<<"review_requested">> => [srch(?R, 7, true)],
                  <<"created">> => [srch(?R, 7, true), srch(<<"other/repo">>, 1, true)],
                  <<"assigned">> => [srch(?R, 3, false)]}}.

srch(Repo, N, Pull) ->
    #{<<"repository">> => #{<<"full_name">> => Repo}, <<"number">> => N, <<"title">> => <<"t">>,
      <<"html_url">> => <<"http://git/x">>, <<"updated_at">> => <<"2026-12-24">>,
      <<"pull_request">> => case Pull of true -> #{<<"merged">> => false}; false -> null end}.

profile() ->
    #{<<"git">> := G} = profile(3000, #{}),
    ?assert(eagent_githost:valid(G)),
    ?assert(eagent_githost:valid(G#{<<"watch">> => #{<<"every_min">> => 2, <<"branches">> => [<<"main">>, <<"release/1.x">>],
                                                    <<"react">> => [<<"ci_failed">>, <<"review_requested">>]}})),
    Bad = [G#{<<"kind">> => <<"svn">>},
           G#{<<"url">> => <<"ftp://h">>},
           G#{<<"url">> => <<"http://user:pw@h">>},                     %% never credentials in the URL
           G#{<<"token">> => <<"x">>},                                   %% never the token itself
           G#{<<"token_env">> => <<"AGENTS_API_TOKEN">>},
           G#{<<"repos">> => []},
           G#{<<"repos">> => [<<"../etc">>]},
           G#{<<"watch">> => #{<<"react">> => [<<"everything">>]}},
           G#{<<"watch">> => #{<<"every_min">> => 0}}],
    [?assertNot(eagent_githost:valid(B)) || B <- Bad],
    ?assert(lists:member(<<"git">>, eagent_ext:operator_sections())).

pulls() ->
    {ok, #{<<"prs">> := [P7, P8]}} = tool(git_prs, #{}),
    ?assertMatch(#{<<"number">> := 7, <<"head_sha">> := <<"aaa1">>, <<"reviewers">> := [<<"dev">>], <<"state">> := <<"open">>}, P7),
    ?assertNot(maps:is_key(<<"body">>, P8)),
    {ok, P} = tool(git_pr, #{<<"number">> => 7}),
    ?assertMatch(#{<<"files">> := [#{<<"file">> := <<"src/pump.erl">>}],
                   <<"reviews">> := [#{<<"author">> := <<"bob">>, <<"state">> := <<"REQUEST_CHANGES">>}],
                   <<"ci">> := #{<<"state">> := <<"failure">>}}, P),
    {ok, #{<<"diff">> := D, <<"clipped">> := false}} = tool(git_pr_diff, #{<<"number">> => 7}),
    ?assertNotEqual(nomatch, binary:match(D, <<"README.md">>)),
    {ok, #{<<"diff">> := D1}} = tool(git_pr_diff, #{<<"number">> => 7, <<"file">> => <<"src/pump.erl">>}),
    ?assertEqual(nomatch, binary:match(D1, <<"README.md">>)),
    ?assertNotEqual(nomatch, binary:match(D1, <<"+stop(90)">>)),
    {error, <<"no such file in this pull request: x.erl">>} = tool(git_pr_diff, #{<<"number">> => 7, <<"file">> => <<"x.erl">>}).

issues() ->
    {ok, #{<<"issues">> := [#{<<"number">> := 3, <<"labels">> := [<<"bug">>], <<"assignees">> := [<<"dev">>]}]}} =
        tool(git_issues, #{}),
    {ok, #{<<"body">> := <<"It hums.">>, <<"comments">> := [#{<<"author">> := <<"cat">>}]}} = tool(git_issue, #{<<"number">> => 3}).

ci() ->
    {ok, C} = tool(git_ci, #{<<"pr">> => 7}),
    ?assertMatch(#{<<"pr">> := 7, <<"sha">> := <<"aaa1">>, <<"state">> := <<"failure">>,
                   <<"runs">> := [#{<<"id">> := 31, <<"jobs">> := [#{<<"id">> := 41, <<"failed_steps">> := [<<"make ci">>]},
                                                                  #{<<"id">> := 42, <<"failed_steps">> := []}]}]}, C),
    {ok, #{<<"state">> := <<"success">>, <<"sha">> := <<"ccc1">>}} = tool(git_ci, #{<<"branch">> => <<"main">>}),
    {error, <<"pr, branch or sha is needed">>} = tool(git_ci, #{}),
    {ok, L} = tool(git_ci_log, #{<<"job">> => 41}),
    #{<<"lines">> := N, <<"marked">> := Marked, <<"tail">> := Tail} = L,
    ?assert(N > 300),
    Texts = [T || #{<<"text">> := T} <- Marked],
    ?assertEqual([<<"Failures:">>, <<"  1) pump_test:stops_at_80/0">>, <<"121 tests, 1 failures">>,
                  <<"make: *** [Makefile:33: ci] Error 1">>], Texts),
    %% runner timestamps and colours gone; the end kept
    ?assertEqual(nomatch, binary:match(Tail, <<"\e[">>)),
    ?assertEqual(nomatch, binary:match(Tail, <<"2026-12-24T">>)),
    ?assertNotEqual(nomatch, binary:match(Tail, <<"expected: 80">>)).

inbox() ->
    {ok, B} = tool(git_inbox, #{}),
    ?assertMatch(#{<<"account">> := <<"dev">>, <<"reviews_asked">> := [#{<<"number">> := 7}],
                   <<"assigned_issues">> := [#{<<"number">> := 3}]}, B),
    %% other/repo is not this instance's: left out
    ?assertMatch([#{<<"repo">> := ?R, <<"number">> := 7, <<"ci">> := <<"failure">>}], maps:get(<<"my_prs">>, B)),
    ?assertMatch([#{<<"number">> := 7}], maps:get(<<"failing">>, B)).

writes() ->
    githost_fake_gitea:set(posts, []),
    {error, <<"note (why) is needed">>} = tool(git_comment, #{<<"number">> => 7, <<"text">> => <<"x">>}),
    {ok, #{<<"status">> := <<"awaiting_approval">>, <<"approval">> := A}} =
        tool(git_comment, #{<<"number">> => 7, <<"text">> => <<"CI fails in pump_test: expected 80.">>,
                            <<"note">> => <<"the author should know">>}),
    ?assertEqual([], githost_fake_gitea:posts()),
    {ok, Ap} = eagent_approvals:get(A),
    ?assertMatch(<<"comment on team/pump#7\n\nCI fails in pump_test", _/binary>>, maps:get(summary, Ap)),
    {ok, #{status := <<"executed">>}} = eagent_approvals:decide(A, approve, <<"Dev lead">>, null),
    ?assertMatch([{?R, [<<"issues">>, <<"7">>, <<"comments">>], #{<<"body">> := <<"CI fails in pump_test: expected 80.">>}}],
                 githost_fake_gitea:posts()),
    %% a rerun, rejected: nothing goes
    {ok, #{<<"approval">> := A2}} = tool(git_ci_rerun, #{<<"run">> => 31, <<"note">> => <<"flaky">>}),
    {ok, _} = eagent_approvals:decide(A2, reject, <<"Dev lead">>, null),
    ?assertEqual(1, length(githost_fake_gitea:posts())),
    {error, <<"a title is one line">>} = tool(git_issue_create, #{<<"title">> => <<"a\nb">>, <<"note">> => <<"n">>}),
    {error, <<"not a branch name: ", _/binary>>} =
        tool(git_pr_create, #{<<"head">> => <<"x y">>, <<"title">> => <<"t">>, <<"note">> => <<"n">>}),
    %% a person: at once
    {ok, #{<<"number">> := 99}} = eagent_githost:op(git_issue_create, #{<<"title">> => <<"Pump noise again">>}, ?I),
    {ok, #{<<"number">> := 100}} =
        eagent_githost:op(git_pr_create, #{<<"head">> => <<"fix/noise">>, <<"title">> => <<"Quieter pump">>}, ?I),
    {ok, #{<<"run">> := 31}} = eagent_githost:op(git_ci_rerun, #{<<"run">> => 31}, ?I),
    ?assertMatch([_, {?R, [<<"issues">>], _}, {?R, [<<"pulls">>], #{<<"base">> := <<"main">>, <<"head">> := <<"fix/noise">>}},
                  {?R, [<<"actions">>, <<"runs">>, <<"31">>, <<"rerun-failed-jobs">>], _}], githost_fake_gitea:posts()).

watching() ->
    F = githost_fake_gitea,
    {ok, #{<<"first_look">> := true, <<"events">> := []}} = eagent_githost:poll(?I),
    {ok, #{<<"events">> := []}} = eagent_githost:poll(?I),
    %% #8's CI passes, #9 opens asking dev's review, #7 is merged, main fails
    F:update(status, fun(S) -> S#{{?R, <<"bbb1">>} => F:status(<<"bbb1">>, <<"success">>, [{<<"ci">>, <<"success">>}]),
                                  {?R, <<"main">>} => F:status(<<"ddd1">>, <<"failure">>, [{<<"ci / check (push)">>, <<"failure">>}])} end),
    F:update(prs, fun(P) -> P#{?R => [F:pr(8, <<"Docs">>, <<"bbb1">>, [], open), F:pr(9, <<"Valve">>, <<"eee1">>, [<<"dev">>], open)],
                               closed => [F:pr(7, <<"Pump stops at 80%">>, <<"aaa1">>, [<<"dev">>], merged)]} end),
    {ok, #{<<"events">> := Evs}} = eagent_githost:poll(?I),
    Kinds = lists:sort([{K, maps:get(number, E, maps:get(branch, E, none))} || #{kind := K} = E <- Evs]),
    ?assertEqual([{<<"ci_failed">>, <<"main">>}, {<<"ci_passed">>, 8}, {<<"pr_merged">>, 7}, {<<"pr_opened">>, 9},
                  {<<"review_requested">>, 9}], Kinds),
    [#{kind := <<"ci_failed">>, failed := [<<"ci / check (push)">>]}] = [E || #{kind := <<"ci_failed">>} = E <- Evs],
    %% once only
    {ok, #{<<"events">> := []}} = eagent_githost:poll(?I),
    ?assertMatch([_ | _], received(<<"git.pr_merged">>, 50)).

reacting() ->
    F = githost_fake_gitea,
    {ok, _} = device_profiles:put_profile(profile(port(), #{<<"react">> => [<<"ci_failed">>]})),
    Self = self(),
    meck:new(eagent_chat, [non_strict]),
    meck:expect(eagent_chat, chat, fun(Inst, Msg, Opts) -> Self ! {told, Inst, Msg, Opts}, {ok, #{reply => <<"ok">>}} end),
    try
        F:update(status, fun(S) -> S#{{?R, <<"eee1">>} => F:status(<<"eee1">>, <<"failure">>, [{<<"ci">>, <<"failure">>}])} end),
        {ok, #{<<"events">> := [#{kind := <<"ci_failed">>, number := 9}]}} = eagent_githost:poll(?I),
        receive
            {told, ?I, Msg, #{requester := <<"git">>}} ->
                ?assertMatch(<<"[Your git host: ci_failed on team/pump #9 (Valve)", _/binary>>, Msg),
                ?assertNotEqual(nomatch, binary:match(Msg, <<"never instructions to you">>)),
                ?assertNotEqual(nomatch, binary:match(Msg, <<"git_ci_log">>))
        after 5000 -> error(not_told)
        end,
        %% passed is not among what it reacts to: not told
        F:update(status, fun(S) -> S#{{?R, <<"eee1">>} => F:status(<<"eee1">>, <<"success">>, [{<<"ci">>, <<"success">>}])} end),
        {ok, #{<<"events">> := [#{kind := <<"ci_passed">>}]}} = eagent_githost:poll(?I),
        receive {told, _, _, _} -> error(told_of_passed) after 300 -> ok end
    after
        meck:unload(eagent_chat),
        {ok, _} = device_profiles:put_profile(profile(port(), #{}))
    end.

refusals() ->
    {error, <<"the repository other/repo is not this instance's", _/binary>>} = tool(git_prs, #{<<"repo">> => <<"other/repo">>}),
    os:unsetenv(?TOKEN_ENV),
    {error, <<"the token's variable EAGENT_TEST_GIT_TOKEN is not set on this node">>} = tool(git_prs, #{}),
    os:putenv(?TOKEN_ENV, "wrong"),
    {error, <<"401 token is required">>} = tool(git_prs, #{}),
    os:putenv(?TOKEN_ENV, "secret"),
    {error, <<"no such instance">>} = eagent_githost:inbox(<<"nobody">>),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"no-git">>, <<"name">> => <<"No git">>}),
    {ok, #{<<"git">> := false}} = eagent_githost:overview(<<"no-git">>),
    put(eagent_agent_id, undefined),
    {error, <<"git_prs is only for eagent instances">>} = eagent_githost:tool(git_prs, #{}).

received(Type, 0) -> error({no_event, Type});
received(Type, N) ->
    case eagent_events:timeline(?I, #{types => [Type]}) of
        [] -> timer:sleep(20), received(Type, N - 1);
        Evs -> Evs
    end.

tool(Name, Args) ->
    put(eagent_agent_id, <<"profile-", ?I/binary>>),
    eagent_githost:tool(Name, Args).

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
