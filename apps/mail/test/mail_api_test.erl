%%% mail_api_test.erl — an instance's mailbox over the HTTP API, with the operator's
%%% and a client's tokens: a client reaches its own instances only, and cannot change
%%% where their mail is (the profile's `mail` is the operator's).
-module(mail_api_test).
-include_lib("eunit/include/eunit.hrl").

-define(L, mail_api_test_listener).
-define(MASTER, "master-token-0123456789abcdef0123456789").
-define(CLIENT, "client-token-tu-0123456789abcdef0123456789").
-define(PASS_ENV, "EAGENT_TEST_MAIL_API_PASSWORD").

http_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) -> [{timeout, 60, fun mail_api/0}] end}.

setup() ->
    os:putenv("AGENTS_API_TOKEN", ?MASTER),
    os:putenv("AGENTS_CLIENT_TOKENS", "techupgrade:tu-:" ?CLIENT),
    os:putenv(?PASS_ENV, "secret"),
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/mail_api_" ++ integer_to_list(erlang:unique_integer([positive]))),
    os:putenv("AGENTS_PROFILES_DIR", filename:join(Dir, "profiles")),
    os:putenv("AGENTS_STATS_DIR", filename:join(Dir, "stats")),
    Port = mail_fake_imap:start(#{folders => #{<<"INBOX">> =>
        [<<"From: a@example.com\r\nSubject: Hello\r\nMessage-ID: <h@example.com>\r\n\r\nHi there.\r\n">>]}}),
    application:set_env(mail, imap_overrides, #{tls => none, port => Port}),
    application:set_env(mail, check_hosts, false),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    Pids = [begin {ok, P} = F(), unlink(P), P end
            || F <- [fun() -> agent_tools:start_link(#{}) end, fun agent_supervisor:start_link/0,
                     fun device_profiles:start_link/0, fun eagent_approvals:start_link/0,
                     fun eagent_client_urls:start_link/0, fun eagent_events:start_link/0,
                     fun eagent_webhooks:start_link/0, fun eagent_stats:start_link/0,
                     fun eagent_monitor:start_link/0, fun eagent_sessions:start_link/0,
                     fun eagent_mail:start_link/0]],
    ok = nova_auth:init_token(),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile(eagent_router:dispatch())},
                                   middlewares => [eagent_api_v1, nova_auth, cowboy_router, cowboy_handler]}),
    {Dir, Pids}.

cleanup({Dir, Pids}) ->
    cowboy:stop_listener(?L),
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    mail_fake_imap:stop(),
    [application:unset_env(mail, K) || K <- [imap_overrides, check_hosts]],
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

mail_api() ->
    {200, _} = req(?MASTER, put, "/api/profiles/ex-ours", #{name => <<"Ours">>}),
    Mail = #{<<"address">> => <<"agent@example.com">>,
             <<"imap">> => #{<<"host">> => <<"127.0.0.1">>, <<"user">> => <<"agent">>,
                             <<"password_env">> => list_to_binary(?PASS_ENV)}},
    {200, _} = req(?MASTER, put, "/api/profiles/tu-mail", #{name => <<"Mail">>, mail => Mail}),
    %% a client saving its instance's profile cannot change where its mail is
    {200, #{<<"profile">> := #{<<"mail">> := Mail}}} =
        req(?CLIENT, put, "/api/profiles/tu-mail",
            #{name => <<"Mail">>, mail => Mail#{<<"imap">> => #{<<"host">> => <<"evil.example">>, <<"user">> => <<"x">>,
                                                                 <<"password_env">> => <<"HOME">>}}}),
    {200, #{<<"mail">> := true, <<"address">> := <<"agent@example.com">>, <<"sends">> := false}} =
        req(?CLIENT, get, "/api/v1/instances/tu-mail/mail"),
    {200, #{<<"folders">> := [<<"INBOX">>]}} = req(?CLIENT, get, "/api/v1/instances/tu-mail/mail/folders"),
    {200, #{<<"messages">> := [#{<<"uid">> := 1, <<"subject">> := <<"Hello">>}]}} =
        req(?CLIENT, get, "/api/v1/instances/tu-mail/mail/messages?unseen=true"),
    {200, #{<<"text">> := <<"Hi there.\r\n">>}} = req(?CLIENT, get, "/api/v1/instances/tu-mail/mail/message?uid=1"),
    {200, #{<<"marked">> := 1}} = req(?CLIENT, post, "/api/v1/instances/tu-mail/mail/mark", #{uids => [1], seen => true}),
    {400, #{<<"error">> := <<"this instance's mailbox has no smtp", _/binary>>}} =
        req(?CLIENT, post, "/api/v1/instances/tu-mail/mail/send", #{to => <<"a@example.com">>, subject => <<"s">>, text => <<"t">>}),
    {200, #{<<"mail">> := false}} = req(?MASTER, get, "/api/v1/instances/ex-ours/mail"),
    {404, _} = req(?MASTER, get, "/api/v1/instances/nobody/mail"),
    {403, _} = req(?CLIENT, get, "/api/v1/instances/ex-ours/mail").
