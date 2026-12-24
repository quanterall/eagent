%%% githost_api_test.erl — an instance's git host over the HTTP API, with the operator's
%%% and a client's tokens: a client reaches its own instances only, and cannot change
%%% which host or repositories they use (the profile's `git` is the operator's).
-module(githost_api_test).
-include_lib("eunit/include/eunit.hrl").

-define(L, githost_api_test_listener).
-define(MASTER, "master-token-0123456789abcdef0123456789").
-define(CLIENT, "client-token-tu-0123456789abcdef0123456789").
-define(PASS_ENV, "EAGENT_TEST_GIT_API_TOKEN").

http_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) -> [{timeout, 60, fun git_api/0}] end}.

setup() ->
    os:putenv("AGENTS_API_TOKEN", ?MASTER),
    os:putenv("AGENTS_CLIENT_TOKENS", "techupgrade:tu-:" ?CLIENT),
    os:putenv(?PASS_ENV, "secret"),
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/githost_api_" ++ integer_to_list(erlang:unique_integer([positive]))),
    os:putenv("AGENTS_PROFILES_DIR", filename:join(Dir, "profiles")),
    os:putenv("AGENTS_STATS_DIR", filename:join(Dir, "stats")),
    F = githost_fake_gitea,
    Port = F:start(#{prs => #{<<"team/pump">> => [F:pr(7, <<"Pump">>, <<"aaa1">>, [], open)], closed => []},
                     status => #{{<<"team/pump">>, <<"aaa1">>} => F:status(<<"aaa1">>, <<"success">>, [{<<"ci">>, <<"success">>}])},
                     runs => #{}, jobs => #{}, search => #{}}),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    Pids = [begin {ok, P} = Fn(), unlink(P), P end
            || Fn <- [fun() -> agent_tools:start_link(#{}) end, fun agent_supervisor:start_link/0,
                      fun device_profiles:start_link/0, fun eagent_approvals:start_link/0,
                      fun eagent_client_urls:start_link/0, fun eagent_events:start_link/0,
                      fun eagent_webhooks:start_link/0, fun eagent_stats:start_link/0,
                      fun eagent_monitor:start_link/0, fun eagent_sessions:start_link/0,
                      fun eagent_githost:start_link/0]],
    ok = nova_auth:init_token(),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile(eagent_router:dispatch())},
                                   middlewares => [eagent_api_v1, nova_auth, cowboy_router, cowboy_handler]}),
    {Dir, Pids, Port}.

cleanup({Dir, Pids, _}) ->
    cowboy:stop_listener(?L),
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    githost_fake_gitea:stop(),
    [os:unsetenv(V) || V <- ["AGENTS_API_TOKEN", "AGENTS_CLIENT_TOKENS", "AGENTS_PROFILES_DIR", "AGENTS_STATS_DIR", ?PASS_ENV]],
    persistent_term:erase({nova_auth, clients}),
    file:del_dir_r(Dir).

req(Token, Method, Path) -> req(Token, Method, Path, undefined).
req(Token, Method, Path, Body) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ Path,
    H = [{"authorization", "Bearer " ++ Token}],
    R = case Body of
        undefined -> {Url, H};
        _ -> {Url, H, "application/json", jsx:encode(Body)}
    end,
    {ok, {{_, Status, _}, _, Resp}} = httpc:request(Method, R, [], [{body_format, binary}]),
    {Status, case Resp of <<>> -> #{}; _ -> try jsx:decode(Resp, [return_maps]) catch _:_ -> #{} end end}.

git_api() ->
    Port = ranch:get_port(githost_fake_gitea_listener),
    {200, _} = req(?MASTER, put, "/api/profiles/ex-ours", #{name => <<"Ours">>}),
    Git = #{<<"kind">> => <<"gitea">>, <<"url">> => iolist_to_binary(["http://127.0.0.1:", integer_to_list(Port)]),
            <<"token_env">> => list_to_binary(?PASS_ENV), <<"repos">> => [<<"team/pump">>]},
    {200, _} = req(?MASTER, put, "/api/profiles/tu-git", #{name => <<"Git">>, git => Git}),
    %% a client saving its instance's profile cannot change its host or repositories
    {200, #{<<"profile">> := #{<<"git">> := Git}}} =
        req(?CLIENT, put, "/api/profiles/tu-git", #{name => <<"Git">>, git => Git#{<<"repos">> => [<<"someone/else">>]}}),
    {200, #{<<"git">> := true, <<"repos">> := [<<"team/pump">>]}} = req(?CLIENT, get, "/api/v1/instances/tu-git/git"),
    {200, #{<<"prs">> := [#{<<"number">> := 7}]}} = req(?CLIENT, get, "/api/v1/instances/tu-git/git/prs"),
    {200, #{<<"state">> := <<"success">>}} = req(?CLIENT, get, "/api/v1/instances/tu-git/git/ci?pr=7"),
    {400, #{<<"error">> := <<"the repository someone/else is not this instance's", _/binary>>}} =
        req(?CLIENT, get, "/api/v1/instances/tu-git/git/prs?repo=someone/else"),
    {201, #{<<"url">> := _}} = req(?CLIENT, post, "/api/v1/instances/tu-git/git/comment", #{number => 7, text => <<"LGTM">>}),
    {200, #{<<"first_look">> := true}} = req(?CLIENT, post, "/api/v1/instances/tu-git/git/check", #{}),
    {200, #{<<"git">> := false}} = req(?MASTER, get, "/api/v1/instances/ex-ours/git"),
    {404, _} = req(?MASTER, get, "/api/v1/instances/nobody/git"),
    {403, _} = req(?CLIENT, get, "/api/v1/instances/ex-ours/git").
