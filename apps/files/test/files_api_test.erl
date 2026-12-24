%%% files_api_test.erl — an instance's files over the HTTP API and the terminal
%%% (eagent-files), with the operator's and a client's tokens: where the files
%%% may be is the operator's. (Moved from apps/web's nova_auth_clients_test, so
%%% a tree without the files app has no test that needs it.)
-module(files_api_test).
-include_lib("eunit/include/eunit.hrl").

-define(L, files_api_test_listener).
-define(MASTER, "master-token-0123456789abcdef0123456789").
-define(CLIENT, "client-token-tu-0123456789abcdef0123456789").

http_test_() ->
    %% the test runs eagent-files (an escript) six times: on a loaded machine (CI's
    %% runner shares its host) that passes eunit's 5 s default
    {setup, fun setup/0, fun cleanup/1, fun(_) -> [{timeout, 60, fun files_api/0}] end}.

setup() ->
    os:putenv("AGENTS_API_TOKEN", ?MASTER),
    os:putenv("AGENTS_CLIENT_TOKENS", "techupgrade:tu-:" ?CLIENT),
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/files_api_" ++ integer_to_list(erlang:unique_integer([positive]))),
    os:putenv("AGENTS_PROFILES_DIR", filename:join(Dir, "profiles")),
    os:putenv("AGENTS_STATS_DIR", filename:join(Dir, "stats")),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    Pids = [begin {ok, P} = F(), unlink(P), P end
            || F <- [fun() -> agent_tools:start_link(#{}) end, fun agent_supervisor:start_link/0,
                     fun device_profiles:start_link/0, fun eagent_approvals:start_link/0,
                     fun eagent_client_urls:start_link/0, fun eagent_events:start_link/0,
                     fun eagent_webhooks:start_link/0, fun eagent_stats:start_link/0,
                     fun eagent_monitor:start_link/0, fun eagent_sessions:start_link/0,
                     fun eagent_files:start_link/0]],
    ok = nova_auth:init_token(),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile(eagent_router:dispatch())},
                                   middlewares => [eagent_api_v1, nova_auth, cowboy_router, cowboy_handler]}),
    {Dir, Pids}.

cleanup({Dir, Pids}) ->
    cowboy:stop_listener(?L),
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    [os:unsetenv(V) || V <- ["AGENTS_API_TOKEN", "AGENTS_CLIENT_TOKENS", "AGENTS_PROFILES_DIR", "AGENTS_STATS_DIR"]],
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

%% an instance's files over the API; where they may be is the operator's
files_api() ->
    {200, _} = req(?MASTER, put, "/api/profiles/ex-ours", #{name => <<"Ours">>}),
    Root = filename:join(filename:dirname(os:getenv("AGENTS_PROFILES_DIR")), "files-root"),
    ok = filelib:ensure_dir(filename:join([Root, "in", "x"])),
    ok = file:write_file(filename:join([Root, "in", "r.csv"]), <<"1,2\n">>),
    ok = file:write_file(filename:join([Root, "in", "p.png"]), <<"png">>),
    Files = #{<<"roots">> => [#{<<"name">> => <<"site">>, <<"path">> => list_to_binary(Root)}]},
    {200, _} = req(?MASTER, put, "/api/profiles/tu-files", #{name => <<"Files">>, files => Files}),
    %% a client saving its instance's profile cannot change where its files are
    {200, #{<<"profile">> := #{<<"files">> := Files}}} =
        req(?CLIENT, put, "/api/profiles/tu-files", #{name => <<"Files">>,
                                                     files => #{<<"roots">> => [#{<<"name">> => <<"all">>, <<"path">> => <<"/">>}]}}),
    {200, #{<<"roots">> := [#{<<"name">> := <<"site">>}]}} = req(?CLIENT, get, "/api/v1/instances/tu-files/files"),
    {200, #{<<"entries">> := [_, _]}} = req(?CLIENT, get, "/api/v1/instances/tu-files/files/list?path=site/in&sort=size"),
    {400, #{<<"error">> := <<"no root named all", _/binary>>}} = req(?CLIENT, get, "/api/v1/instances/tu-files/files/list?path=all/etc"),
    {200, #{<<"moves">> := [_, _]}} = req(?CLIENT, post, "/api/v1/instances/tu-files/files/plan", #{path => <<"site/in">>, by => <<"type">>}),
    {200, #{<<"moved">> := 2}} = req(?CLIENT, post, "/api/v1/instances/tu-files/files/organize", #{path => <<"site/in">>, by => <<"type">>}),
    ?assert(filelib:is_regular(filename:join([Root, "in", "documents", "r.csv"]))),
    {201, #{<<"name">> := Ar}} = req(?CLIENT, post, "/api/v1/instances/tu-files/files/archives", #{paths => [<<"site/in">>]}),
    {400, #{<<"error">> := <<"no destination named", _/binary>>}} =
        req(?CLIENT, post, "/api/v1/instances/tu-files/files/send", #{archive => Ar, destination => <<"x">>}),
    %% the terminal: eagent-files, with the client's token
    Cli = fun(Args) ->
              os:cmd(lists:flatten(io_lib:format(
                  "HOME=/nonexistent EAGENT_URL=http://127.0.0.1:~b EAGENT_TOKEN_FILE=/nonexistent EAGENT_TOKEN=~s NO_COLOR=1 "
                  "~s/tools/cli/eagent-files -i tu-files ~s 2>&1; echo \"<exit $?>\"",
                  [ranch:get_port(?L), ?CLIENT, element(2, file:get_cwd()), Args])))
          end,
    Ls = Cli("ls site/in"),
    ?assertNotEqual(nomatch, string:find(Ls, "documents/")),
    ?assertNotEqual(nomatch, string:find(Ls, "<exit 0>")),
    ?assertNotEqual(nomatch, string:find(Cli("overview"), Ar)),
    Made = Cli("archive site/in/documents --name docs --zip"),
    ?assertNotEqual(nomatch, string:find(Made, "site/archives/docs-")),
    ?assertNotEqual(nomatch, string:find(Cli("plan site/in sideways"), "<exit 2>")),
    Refused = Cli("send " ++ binary_to_list(Ar) ++ " nowhere"),
    ?assertNotEqual(nomatch, string:find(Refused, "no destination named nowhere")),
    ?assertNotEqual(nomatch, string:find(Refused, "<exit 1>")),
    {404, _} = req(?MASTER, get, "/api/v1/instances/nobody/files"),
    {403, _} = req(?CLIENT, get, "/api/v1/instances/ex-ours/files").
