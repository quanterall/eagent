%% githost_handler.erl — an instance's git host, for its people (eagent_githost):
%%
%%   GET  /api/profiles/:id/git                       the host, repositories, watch
%%   GET  /api/profiles/:id/git/inbox                 what waits for the account
%%   GET  /api/profiles/:id/git/prs?repo=&state=&limit=
%%   GET  /api/profiles/:id/git/pr?repo=&number=
%%   GET  /api/profiles/:id/git/diff?repo=&number=&file=
%%   GET  /api/profiles/:id/git/issues?repo=&state=&labels=&q=&limit=
%%   GET  /api/profiles/:id/git/issue?repo=&number=
%%   GET  /api/profiles/:id/git/ci?repo=&pr=|branch=|sha=
%%   GET  /api/profiles/:id/git/log?repo=&job=
%%   POST /api/profiles/:id/git/comment  {"repo"?, "number", "text"}
%%   POST /api/profiles/:id/git/issues   {"repo"?, "title", "body"?}
%%   POST /api/profiles/:id/git/prs      {"repo"?, "head", "base"?, "title", "body"?}
%%   POST /api/profiles/:id/git/rerun    {"repo"?, "run"}
%%   POST /api/profiles/:id/git/check    the host looked at now
%%
%% A person acts at once (an instance's writes wait for its owner). A client token
%% reaches its own instances only (nova_auth); the host is the operator's (the
%% profile's `git`).
-module(githost_handler).
-export([init/2]).

init(Req0, State) ->
    Id = cowboy_req:binding(id, Req0),
    {Status, Body, Req} =
        try handle(cowboy_req:method(Req0), cowboy_req:binding(op, Req0), Id, Req0)
        catch throw:{bad, Why, R} -> {400, #{<<"error">> => Why}, R}
        end,
    {ok, cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Body), Req), State}.

handle(<<"GET">>, undefined, Id, Req) -> reply(eagent_githost:overview(Id), Req);
handle(<<"GET">>, Op, Id, Req) ->
    Tool = case Op of
        <<"inbox">> -> git_inbox;
        <<"prs">> -> git_prs;
        <<"pr">> -> git_pr;
        <<"diff">> -> git_pr_diff;
        <<"issues">> -> git_issues;
        <<"issue">> -> git_issue;
        <<"ci">> -> git_ci;
        <<"log">> -> git_ci_log;
        _ -> undefined
    end,
    case Tool of
        undefined -> {404, #{<<"error">> => <<"no such view">>}, Req};
        _ ->
            Qs = maps:from_list(cowboy_req:parse_qs(Req)),
            A = maps:map(fun(<<"limit">>, V) -> try binary_to_integer(V) catch _:_ -> 20 end; (_, V) -> V end, Qs),
            reply(eagent_githost:op(Tool, A, Id), Req)
    end;
handle(<<"POST">>, <<"check">>, Id, Req) -> reply(eagent_githost:poll(Id), Req);
handle(<<"POST">>, Op, Id, Req0) when Op =:= <<"comment">>; Op =:= <<"issues">>; Op =:= <<"prs">>; Op =:= <<"rerun">> ->
    {B, Req} = body(Req0),
    Tool = case Op of
        <<"comment">> -> git_comment;
        <<"issues">> -> git_issue_create;
        <<"prs">> -> git_pr_create;
        <<"rerun">> -> git_ci_rerun
    end,
    reply(eagent_githost:op(Tool, B, Id), Req, 201);
handle(_, _, _, Req) -> {405, #{<<"error">> => <<"method not allowed">>}, Req}.

reply(R, Req) -> reply(R, Req, 200).
reply({ok, M}, Req, Status) -> {Status, M, Req};
reply({error, <<"no such instance">> = W}, Req, _) -> {404, #{<<"error">> => W}, Req};
reply({error, W}, Req, _) -> {400, #{<<"error">> => W}, Req}.

body(Req0) ->
    {ok, B, Req} = eagent_cluster_route:read_body(Req0),
    case catch jsx:decode(B, [return_maps]) of
        #{} = M -> {M, Req};
        _ -> throw({bad, <<"a JSON object is needed">>, Req})
    end.
