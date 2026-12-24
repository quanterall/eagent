%% githost_gitea.erl — a Gitea server's API (v1), what an instance's git host needs:
%% pull requests, issues, reviews, commit statuses, Actions runs, jobs and logs, the
%% token's own inbox (search), and the few writes it may ask for (a comment, an
%% issue, a pull request, failed jobs run again).
%%
%% Every call goes through outbound_policy:request/4, so the local-only policy
%% applies and redirects are not followed. Answers are normalized into maps with
%% binary keys, the same for every host kind (a GitHub adapter returns these too):
%%
%%   pr:     number, title, state (open | closed | merged), author, head, head_sha,
%%           base, draft, mergeable, reviewers ([login]), updated_at, url, body,
%%           additions, deletions, changed_files
%%   issue:  number, title, state, author, assignees, labels, comments, updated_at,
%%           url, body
%%   status: state (pending | success | failure | error | none), sha,
%%           checks ([#{context, state, description, url}])
%%   run:    id, title, status, conclusion, branch, sha, event, url
%%   job:    id, name, status, conclusion, steps ([#{name, conclusion}])
-module(githost_gitea).

-export([me/1, prs/3, pr/3, pr_files/3, pr_reviews/3, pr_diff/3, issues/3, issue/3, comments/3,
         status/3, runs/3, jobs/3, job_log/3, search/2,
         comment/4, create_issue/3, create_pr/3, rerun_failed/3]).

-define(TIMEOUT, 30_000).
-define(MAX_BODY, 64 * 1024 * 1024).

%% C: #{url => <<"http://host:3000">>, token => <<"...">>}

me(C) ->
    case get(C, <<"/user">>) of
        {ok, #{<<"login">> := L}} -> {ok, L};
        {ok, _} -> {error, <<"the host did not say who the token is">>};
        E -> E
    end.

prs(C, Repo, Opts) ->
    Q = [{<<"state">>, maps:get(state, Opts, <<"open">>)}, {<<"sort">>, <<"recentupdate">>},
         {<<"limit">>, integer_to_binary(maps:get(limit, Opts, 20))}],
    map_ok(get(C, repo(Repo, <<"/pulls">>), Q), fun(L) -> [pr_map(P) || P <- L] end).

pr(C, Repo, N) -> map_ok(get(C, repo(Repo, [<<"/pulls/">>, int(N)])), fun pr_map/1).

pr_files(C, Repo, N) ->
    map_ok(get(C, repo(Repo, [<<"/pulls/">>, int(N), <<"/files">>]), [{<<"limit">>, <<"100">>}]),
           fun(L) -> [#{<<"file">> => F, <<"status">> => maps:get(<<"status">>, X, null),
                        <<"additions">> => maps:get(<<"additions">>, X, 0),
                        <<"deletions">> => maps:get(<<"deletions">>, X, 0)} || #{<<"filename">> := F} = X <- L] end).

pr_reviews(C, Repo, N) ->
    map_ok(get(C, repo(Repo, [<<"/pulls/">>, int(N), <<"/reviews">>])),
           fun(L) -> [#{<<"author">> => login(maps:get(<<"user">>, R, null)), <<"state">> => maps:get(<<"state">>, R, null),
                        <<"body">> => maps:get(<<"body">>, R, <<>>), <<"at">> => maps:get(<<"submitted_at">>, R, null)}
                      || R <- L] end).

pr_diff(C, Repo, N) -> raw(C, repo(Repo, [<<"/pulls/">>, int(N), <<".diff">>])).

issues(C, Repo, Opts) ->
    Q = [{<<"state">>, maps:get(state, Opts, <<"open">>)}, {<<"type">>, <<"issues">>},
         {<<"limit">>, integer_to_binary(maps:get(limit, Opts, 20))}]
        ++ [{<<"labels">>, L} || L <- [maps:get(labels, Opts, undefined)], is_binary(L), L =/= <<>>]
        ++ [{<<"q">>, S} || S <- [maps:get(q, Opts, undefined)], is_binary(S), S =/= <<>>],
    map_ok(get(C, repo(Repo, <<"/issues">>), Q), fun(L) -> [issue_map(I) || I <- L] end).

issue(C, Repo, N) -> map_ok(get(C, repo(Repo, [<<"/issues/">>, int(N)])), fun issue_map/1).

comments(C, Repo, N) ->
    map_ok(get(C, repo(Repo, [<<"/issues/">>, int(N), <<"/comments">>])),
           fun(L) -> [#{<<"author">> => login(maps:get(<<"user">>, X, null)), <<"body">> => maps:get(<<"body">>, X, <<>>),
                        <<"at">> => maps:get(<<"created_at">>, X, null)} || X <- L] end).

%% A commit's combined status (what CI reported for it); Ref a sha or a branch.
status(C, Repo, Ref) ->
    map_ok(get(C, repo(Repo, [<<"/commits/">>, uri_string:quote(Ref), <<"/status">>])),
           fun(S) ->
               Checks = [#{<<"context">> => maps:get(<<"context">>, X, null),
                           <<"state">> => maps:get(<<"status">>, X, maps:get(<<"state">>, X, null)),
                           <<"description">> => maps:get(<<"description">>, X, null),
                           <<"url">> => maps:get(<<"target_url">>, X, null)}
                         || X <- maps:get(<<"statuses">>, S, [])],
               State = case {maps:get(<<"state">>, S, <<>>), Checks} of
                   {_, []} -> <<"none">>;
                   {<<>>, _} -> <<"none">>;
                   {St, _} -> St
               end,
               #{<<"state">> => State, <<"sha">> => maps:get(<<"sha">>, S, null), <<"checks">> => Checks}
           end).

%% Actions runs: Opts head_sha or branch, limit.
runs(C, Repo, Opts) ->
    Q = [{<<"limit">>, integer_to_binary(maps:get(limit, Opts, 5))}]
        ++ [{K, V} || {K, F} <- [{<<"head_sha">>, head_sha}, {<<"branch">>, branch}],
                      V <- [maps:get(F, Opts, undefined)], is_binary(V)],
    map_ok(get(C, repo(Repo, <<"/actions/runs">>), Q),
           fun(D) -> [#{<<"id">> => maps:get(<<"id">>, R), <<"title">> => maps:get(<<"display_title">>, R, null),
                        <<"status">> => maps:get(<<"status">>, R, null), <<"conclusion">> => maps:get(<<"conclusion">>, R, null),
                        <<"branch">> => maps:get(<<"head_branch">>, R, null), <<"sha">> => maps:get(<<"head_sha">>, R, null),
                        <<"event">> => maps:get(<<"event">>, R, null), <<"url">> => maps:get(<<"html_url">>, R, null)}
                      || R <- maps:get(<<"workflow_runs">>, D, [])] end).

jobs(C, Repo, Run) ->
    map_ok(get(C, repo(Repo, [<<"/actions/runs/">>, int(Run), <<"/jobs">>])),
           fun(D) -> [#{<<"id">> => maps:get(<<"id">>, J), <<"name">> => maps:get(<<"name">>, J, null),
                        <<"status">> => maps:get(<<"status">>, J, null), <<"conclusion">> => maps:get(<<"conclusion">>, J, null),
                        <<"steps">> => [#{<<"name">> => maps:get(<<"name">>, S, null),
                                          <<"conclusion">> => maps:get(<<"conclusion">>, S, null)}
                                        || S <- maps:get(<<"steps">>, J, [])]}
                      || J <- maps:get(<<"jobs">>, D, [])] end).

job_log(C, Repo, Job) -> raw(C, repo(Repo, [<<"/actions/jobs/">>, int(Job), <<"/logs">>])).

%% The token's own: pulls whose review it is asked for (review_requested), pulls it
%% opened (created), issues assigned to it (assigned). [#{repo, number, title, url,
%% updated_at, pull}]
search(C, Kind) ->
    {Type, Flag} = case Kind of
        review_requested -> {<<"pulls">>, <<"review_requested">>};
        created -> {<<"pulls">>, <<"created">>};
        assigned -> {<<"issues">>, <<"assigned">>}
    end,
    map_ok(get(C, <<"/repos/issues/search">>, [{<<"type">>, Type}, {Flag, <<"true">>}, {<<"state">>, <<"open">>},
                                                {<<"limit">>, <<"50">>}]),
           fun(L) -> [#{<<"repo">> => full_name(maps:get(<<"repository">>, I, #{})), <<"number">> => maps:get(<<"number">>, I),
                        <<"title">> => maps:get(<<"title">>, I, null), <<"url">> => maps:get(<<"html_url">>, I, null),
                        <<"updated_at">> => maps:get(<<"updated_at">>, I, null),
                        <<"pull">> => maps:get(<<"pull_request">>, I, null) =/= null}
                      || I <- L] end).

%% -- writes ----------------------------------------------------------------------------------

comment(C, Repo, N, Body) ->
    map_ok(send(C, post, repo(Repo, [<<"/issues/">>, int(N), <<"/comments">>]), #{<<"body">> => Body}),
           fun(X) -> #{<<"url">> => maps:get(<<"html_url">>, X, null)} end).

create_issue(C, Repo, #{title := T} = I) ->
    map_ok(send(C, post, repo(Repo, <<"/issues">>), #{<<"title">> => T, <<"body">> => maps:get(body, I, <<>>)}),
           fun issue_map/1).

create_pr(C, Repo, #{head := H, base := B, title := T} = P) ->
    map_ok(send(C, post, repo(Repo, <<"/pulls">>), #{<<"head">> => H, <<"base">> => B, <<"title">> => T,
                                                     <<"body">> => maps:get(body, P, <<>>)}),
           fun pr_map/1).

rerun_failed(C, Repo, Run) ->
    map_ok(send(C, post, repo(Repo, [<<"/actions/runs/">>, int(Run), <<"/rerun-failed-jobs">>]), #{}),
           fun(_) -> #{<<"run">> => Run} end).

%% -- forms -----------------------------------------------------------------------------------

pr_map(P) ->
    Head = maps:get(<<"head">>, P, #{}),
    State = case {maps:get(<<"merged">>, P, false), maps:get(<<"state">>, P, null)} of
        {true, _} -> <<"merged">>;
        {_, S} -> S
    end,
    #{<<"number">> => maps:get(<<"number">>, P), <<"title">> => maps:get(<<"title">>, P, null), <<"state">> => State,
      <<"author">> => login(maps:get(<<"user">>, P, null)), <<"head">> => maps:get(<<"ref">>, Head, null),
      <<"head_sha">> => maps:get(<<"sha">>, Head, null), <<"base">> => maps:get(<<"ref">>, maps:get(<<"base">>, P, #{}), null),
      <<"draft">> => maps:get(<<"draft">>, P, false), <<"mergeable">> => maps:get(<<"mergeable">>, P, null),
      <<"reviewers">> => [login(R) || R <- nullable_list(maps:get(<<"requested_reviewers">>, P, []))],
      <<"updated_at">> => maps:get(<<"updated_at">>, P, null), <<"url">> => maps:get(<<"html_url">>, P, null),
      <<"body">> => maps:get(<<"body">>, P, <<>>), <<"additions">> => maps:get(<<"additions">>, P, null),
      <<"deletions">> => maps:get(<<"deletions">>, P, null), <<"changed_files">> => maps:get(<<"changed_files">>, P, null)}.

issue_map(I) ->
    #{<<"number">> => maps:get(<<"number">>, I), <<"title">> => maps:get(<<"title">>, I, null),
      <<"state">> => maps:get(<<"state">>, I, null), <<"author">> => login(maps:get(<<"user">>, I, null)),
      <<"assignees">> => [login(A) || A <- nullable_list(maps:get(<<"assignees">>, I, []))],
      <<"labels">> => [maps:get(<<"name">>, L, null) || L <- nullable_list(maps:get(<<"labels">>, I, []))],
      <<"comments">> => maps:get(<<"comments">>, I, 0), <<"updated_at">> => maps:get(<<"updated_at">>, I, null),
      <<"url">> => maps:get(<<"html_url">>, I, null), <<"body">> => maps:get(<<"body">>, I, <<>>)}.

login(#{<<"login">> := L}) -> L;
login(_) -> null.

full_name(#{<<"full_name">> := F}) -> F;
full_name(_) -> null.

nullable_list(null) -> [];
nullable_list(L) when is_list(L) -> L;
nullable_list(_) -> [].

%% -- HTTP ------------------------------------------------------------------------------------

repo(Repo, Path) -> iolist_to_binary([<<"/repos/">>, Repo, Path]).

int(N) when is_integer(N) -> integer_to_binary(N);
int(B) when is_binary(B) -> B.

get(C, Path) -> get(C, Path, []).
get(C, Path, Q) ->
    case call(C, get, Path, Q, undefined) of
        {ok, Body} -> decode(Body);
        E -> E
    end.

raw(C, Path) -> call(C, get, Path, [], undefined).

send(C, Method, Path, Json) ->
    case call(C, Method, Path, [], iolist_to_binary(json:encode(Json))) of
        {ok, <<>>} -> {ok, #{}};
        {ok, Body} -> decode(Body);
        E -> E
    end.

call(#{url := Base, token := Token}, Method, Path, Q, Body) ->
    Url = binary_to_list(iolist_to_binary([string:trim(Base, trailing, "/"), <<"/api/v1">>, Path,
                                           case Q of [] -> <<>>; _ -> [<<"?">>, uri_string:compose_query(Q)] end])),
    H = [{"authorization", "token " ++ binary_to_list(Token)}, {"accept", "application/json"}],
    Req = case Body of
        undefined -> {Url, H};
        _ -> {Url, H, "application/json", Body}
    end,
    case catch outbound_policy:request(Method, Req, [{timeout, ?TIMEOUT}, {connect_timeout, 10_000}],
                                       [{body_format, binary}]) of
        {ok, {{_, S, _}, _, B}} when S >= 200, S < 300 ->
            case byte_size(B) =< ?MAX_BODY of
                true -> {ok, B};
                false -> {error, <<"the host's answer is too large">>}
            end;
        {ok, {{_, S, _}, _, B}} -> {error, iolist_to_binary([integer_to_binary(S), " ", reason(B)])};
        {error, {non_local_endpoint, _}} -> {error, <<"the host is not on this network (local-only)">>};
        {error, W} -> {error, iolist_to_binary(["the host: ", io_lib:format("~0p", [W])])};
        Other -> {error, iolist_to_binary(["the host: ", io_lib:format("~0p", [Other])])}
    end.

%% the host's own message, short
reason(B) ->
    case catch json:decode(B) of
        #{<<"message">> := M} when is_binary(M) -> string:slice(M, 0, 300);
        _ -> string:slice(string:trim(B), 0, 200)
    end.

decode(B) ->
    case catch json:decode(B) of
        {'EXIT', _} -> {error, <<"the host did not answer JSON">>};
        V -> {ok, V}
    end.

map_ok({ok, V}, F) -> {ok, F(V)};
map_ok(E, _) -> E.
