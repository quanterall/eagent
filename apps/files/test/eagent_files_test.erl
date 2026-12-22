%%% eagent_files_test.erl — an instance's local files (eagent_files): kept
%%% inside its roots, listed sorted, organized by rules (planned, then made;
%%% an instance's plan waits for its owner), archived as tar.gz and zip, and
%%% sent to a listed host (a fake rsync on PATH stands in for the real one).
-module(eagent_files_test).
-include_lib("eunit/include/eunit.hrl").

-define(I, <<"file-keeper">>).

files_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(#{dir := Dir}) -> [
        {"only inside a root: no .., no unknown root, no symlink on the way", fun() -> paths(Dir) end},
        {"a directory listed, sorted by name, size, date or kind", fun listing/0},
        {"organized by type, by date and by rules; planned, then made; nothing overwritten", fun() -> organize(Dir) end},
        {"an instance's plan waits for its owner; approved, it is made", fun() -> organize_tool(Dir) end},
        {"archives: tar.gz and zip of files and directories, their SHA-256, a size limit", fun() -> archives(Dir) end},
        {"sent to a listed host over rsync with ssh in batch mode; an instance's send waits for its owner",
         fun() -> sending(Dir) end},
        {"refused: an unlisted destination, a host off this network, a profile that is not valid", fun refusals/0}
     ] end}.

setup() ->
    Dir = filename:join(scratch(), "eagent_files_test_" ++ integer_to_list(erlang:unique_integer([positive]))),
    [ok = filelib:ensure_dir(filename:join([Dir, Sub, "x"])) || Sub <- ["stats", "profiles", "data/incoming", "outside",
                                                                         "remote", "bin"]],
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_PROFILES_DIR", "profiles"}, {"AGENTS_STATS_DIR", "stats"}]],
    %% a fake rsync: copies the file to the target's path, and writes down its arguments
    Rsync = filename:join([Dir, "bin", "rsync"]),
    ok = file:write_file(Rsync, [<<"#!/usr/bin/env escript\n">>,
        "main(Args) ->\n"
        "    file:write_file(\"", Dir, "/rsync-args\", io_lib:format(\"~p.~n\", [Args])),\n"
        "    [Local, Target] = lists:nthtail(length(Args) - 2, Args),\n"
        "    [_, Path] = string:split(Target, \":\"),\n"
        "    {ok, _} = file:copy(Local, filename:join(Path, filename:basename(Local))),\n"
        "    halt(0).\n"]),
    ok = file:change_mode(Rsync, 8#755),
    OldPath = os:getenv("PATH"),
    os:putenv("PATH", filename:join(Dir, "bin") ++ ":" ++ OldPath),
    Pids = [start(M) || M <- [agent_tools, device_profiles, eagent_stats, eagent_events, eagent_approvals, eagent_files]],
    Files = #{<<"roots">> => [#{<<"name">> => <<"data">>, <<"path">> => list_to_binary(filename:join(Dir, "data"))}],
              <<"destinations">> => [#{<<"name">> => <<"backup">>,
                                       <<"target">> => list_to_binary(["backup@127.0.0.1:", filename:join(Dir, "remote")])},
                                     #{<<"name">> => <<"away">>, <<"target">> => <<"backup@203.0.113.7:/srv/backups">>}]},
    {ok, _} = device_profiles:put_profile(#{<<"id">> => ?I, <<"name">> => <<"File keeper">>,
                                            <<"owner">> => #{<<"name">> => <<"Site lead">>}, <<"files">> => Files}),
    #{dir => Dir, pids => Pids, path => OldPath}.

cleanup(#{dir := Dir, pids := Pids, path := P}) ->
    [catch gen_server:stop(Pid) || Pid <- lists:reverse(Pids)],
    os:putenv("PATH", P),
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "AGENTS_STATS_DIR"]],
    file:del_dir_r(Dir).

w(Dir, Rel, Bytes) ->
    F = filename:join([Dir, "data", Rel]),
    ok = filelib:ensure_dir(F),
    ok = file:write_file(F, Bytes).

paths(Dir) ->
    ok = file:make_symlink(filename:join(Dir, "outside"), filename:join([Dir, "data", "link"])),
    {error, <<"\"..\" is not allowed in a path">>} = eagent_files:list(?I, <<"data/../outside">>, #{}),
    {error, <<"no root named etc", _/binary>>} = eagent_files:list(?I, <<"etc">>, #{}),
    {error, <<"a symlink on the path: /link">>} = eagent_files:list(?I, <<"data/link">>, #{}),
    {error, <<"a symlink on the path: /link">>} = eagent_files:archive(?I, #{paths => [<<"data/link/secret">>]}),
    ok = file:delete(filename:join([Dir, "data", "link"])).

listing() ->
    {ok, #{<<"entries">> := []}} = eagent_files:list(?I, <<"data/incoming">>, #{}),
    {ok, #{<<"entries">> := Es}} = eagent_files:list(?I, <<"data">>, #{}),
    ?assertEqual([<<"incoming">>], [N || #{<<"name">> := N} <- Es]).

organize(Dir) ->
    w(Dir, "incoming/b.PDF", <<"pdf">>),
    w(Dir, "incoming/a.jpg", <<"image bytes, the largest">>),
    w(Dir, "incoming/run.log", <<"log">>),
    w(Dir, "incoming/notes", <<"no extension">>),
    %% sorted: directories first then by name; by size, largest first
    {ok, #{<<"entries">> := ByName}} = eagent_files:list(?I, <<"data/incoming">>, #{sort => name}),
    ?assertEqual([<<"a.jpg">>, <<"b.PDF">>, <<"notes">>, <<"run.log">>], [N || #{<<"name">> := N} <- ByName]),
    {ok, #{<<"entries">> := [#{<<"name">> := <<"a.jpg">>, <<"kind">> := <<"images">>} | _]}} =
        eagent_files:list(?I, <<"data/incoming">>, #{sort => size}),
    %% by type: a plan, nothing moved yet
    {ok, #{<<"moves">> := Moves}} = eagent_files:plan(?I, <<"data/incoming">>, #{by => type}),
    ?assertEqual([{<<"data/incoming/a.jpg">>, <<"data/incoming/images/a.jpg">>},
                  {<<"data/incoming/b.PDF">>, <<"data/incoming/documents/b.PDF">>},
                  {<<"data/incoming/notes">>, <<"data/incoming/other/notes">>},
                  {<<"data/incoming/run.log">>, <<"data/incoming/logs/run.log">>}],
                 [{F, T} || #{<<"from">> := F, <<"to">> := T} <- Moves]),
    ?assert(filelib:is_regular(filename:join([Dir, "data", "incoming", "a.jpg"]))),
    %% made by a person, at once; a name taken gets " (2)"
    w(Dir, "incoming/images/a.jpg", <<"an older a.jpg">>),
    {ok, #{<<"moves">> := Moves2}} = eagent_files:plan(?I, <<"data/incoming">>, #{by => type}),
    ?assertMatch([#{<<"to">> := <<"data/incoming/images/a (2).jpg">>} | _], Moves2),
    {ok, #{<<"moved">> := 4, <<"skipped">> := []}} = eagent_files:organize(?I, Moves2, <<"type">>),
    ?assertEqual({ok, <<"an older a.jpg">>}, file:read_file(filename:join([Dir, "data", "incoming", "images", "a.jpg"]))),
    ?assertEqual({ok, <<"image bytes, the largest">>}, file:read_file(filename:join([Dir, "data", "incoming", "images", "a (2).jpg"]))),
    %% the same plan again: each file gone, skipped
    {ok, #{<<"moved">> := 0, <<"skipped">> := [#{<<"why">> := <<"no longer there">>} | _]}} =
        eagent_files:organize(?I, Moves2, <<"type">>),
    %% by date, and by rules (the first that matches)
    w(Dir, "inbox/x.csv", <<"1,2">>),
    w(Dir, "inbox/y.csv", <<"3,4">>),
    w(Dir, "inbox/report-7.txt", <<"r">>),
    {{Y, M, _}, _} = calendar:local_time(),
    Ym = iolist_to_binary(io_lib:format("~4..0b/~2..0b", [Y, M])),
    {ok, #{<<"moves">> := [#{<<"to">> := <<"data/inbox/", Ym:7/binary, "/report-7.txt">>} | _]}} =
        eagent_files:plan(?I, <<"data/inbox">>, #{by => date}),
    Rules = [#{<<"match">> => #{<<"glob">> => <<"report-*">>}, <<"to">> => <<"reports">>},
             #{<<"match">> => #{<<"ext">> => [<<".csv">>]}, <<"to">> => <<"tables/{ext}">>}],
    {ok, #{<<"moves">> := RMoves}} = eagent_files:plan(?I, <<"data/inbox">>, #{rules => Rules}),
    ?assertEqual([<<"data/inbox/reports/report-7.txt">>, <<"data/inbox/tables/csv/x.csv">>, <<"data/inbox/tables/csv/y.csv">>],
                 lists:sort([T || #{<<"to">> := T} <- RMoves])),
    {error, _} = eagent_files:plan(?I, <<"data/inbox">>, #{rules => [#{<<"to">> => <<"../up">>}]}),
    {error, _} = eagent_files:plan(?I, <<"data/inbox">>, #{rules => [#{<<"to">> => <<"/abs">>}]}),
    %% a plan naming a place outside its root, or another root: skipped
    {ok, #{<<"moved">> := 0, <<"skipped">> := [_]}} =
        eagent_files:organize(?I, [#{<<"from">> => <<"data/inbox/x.csv">>, <<"to">> => <<"data/../outside/x.csv">>}], <<"rules">>).

organize_tool(Dir) ->
    w(Dir, "drop/c.png", <<"png">>),
    {ok, #{<<"moves">> := [_], <<"note">> := <<"a plan only", _/binary>>}} =
        tool(files_organize, #{<<"path">> => <<"data/drop">>, <<"by">> => <<"type">>}),
    {ok, #{<<"status">> := <<"awaiting_approval">>, <<"approval">> := A}} =
        tool(files_organize, #{<<"path">> => <<"data/drop">>, <<"by">> => <<"type">>, <<"apply">> => true}),
    ?assert(filelib:is_regular(filename:join([Dir, "data", "drop", "c.png"]))),
    {ok, #{status := <<"executed">>}} = eagent_approvals:decide(A, approve, <<"Site lead">>, null),
    ?assert(filelib:is_regular(filename:join([Dir, "data", "drop", "images", "c.png"]))).

archives(Dir) ->
    w(Dir, "logs/a.log", <<"line a\n">>),
    w(Dir, "logs/sub/b.log", <<"line b\n">>),
    {ok, #{<<"name">> := Tgz, <<"path">> := <<"data/archives/", _/binary>>, <<"sha256">> := Sha, <<"size">> := Size}} =
        eagent_files:archive(?I, #{paths => [<<"data/logs">>], name => <<"logs">>}),
    ?assertMatch(<<"logs-", _/binary>>, Tgz),
    Out = filename:join([Dir, "data", "archives", Tgz]),
    {ok, Bin} = file:read_file(Out),
    ?assertEqual({Size, Sha}, {byte_size(Bin), binary:encode_hex(crypto:hash(sha256, Bin), lowercase)}),
    {ok, Names} = erl_tar:table(binary_to_list(Out), [compressed]),
    ?assertEqual(["data/logs/a.log", "data/logs/sub/b.log"], lists:sort([N || N <- Names, lists:suffix(".log", N)])),
    {ok, #{<<"name">> := Zip}} = eagent_files:archive(?I, #{paths => [<<"data/logs">>], name => <<"logs">>, format => <<"zip">>}),
    {ok, ZNames} = zip:table(filename:join([Dir, "data", "archives", binary_to_list(Zip)])),
    ?assertEqual(["data/logs/a.log", "data/logs/sub/b.log"], lists:sort([N || {zip_file, N, _, _, _, _} <- ZNames])),
    ?assertMatch([_, _ | _], eagent_files:archives(?I)),
    {error, <<"no such file or directory", _/binary>>} = eagent_files:archive(?I, #{paths => [<<"data/nothing">>]}),
    {error, <<"format: tar.gz or zip">>} = eagent_files:archive(?I, #{paths => [<<"data/logs">>], format => <<"rar">>}),
    %% the size limit, counted before compressing
    {ok, P} = device_profiles:get_profile(?I),
    {ok, _} = device_profiles:put_profile(P#{<<"files">> => (maps:get(<<"files">>, P))#{<<"max_archive_mb">> => 1}}),
    w(Dir, "big/blob", binary:copy(<<0>>, 2 * 1024 * 1024)),
    {error, <<"the files hold 2 MB, above max_archive_mb (1)">>} = eagent_files:archive(?I, #{paths => [<<"data/big">>]}),
    {ok, _} = device_profiles:put_profile(P),
    %% an instance archives at once (nothing leaves the node)
    {ok, #{<<"name">> := _}} = tool(files_archive, #{<<"paths">> => [<<"data/logs/a.log">>], <<"name">> => <<"one">>}).

sending(Dir) ->
    {ok, #{<<"name">> := Ar, <<"sha256">> := Sha}} = eagent_files:archive(?I, #{paths => [<<"data/logs">>], name => <<"tosend">>}),
    %% a person sends at once; it runs in the background
    {ok, #{<<"id">> := Id, <<"status">> := <<"sending">>}} = eagent_files:send(?I, Ar, <<"backup">>),
    #{<<"status">> := <<"sent">>} = wait_sent(Id),
    {ok, Copy} = file:read_file(filename:join([Dir, "remote", Ar])),
    ?assertEqual(Sha, binary:encode_hex(crypto:hash(sha256, Copy), lowercase)),
    %% rsync's ssh: batch mode, known hosts only; the paths after "--"
    {ok, [Args]} = file:consult(filename:join(Dir, "rsync-args")),
    ["-e", Ssh | _] = lists:dropwhile(fun(A) -> A =/= "-e" end, Args),
    ?assertNotEqual(nomatch, string:find(Ssh, "BatchMode=yes")),
    ?assertNotEqual(nomatch, string:find(Ssh, "StrictHostKeyChecking=yes")),
    ?assertMatch(["--", _, _], lists:nthtail(length(Args) - 3, Args)),
    %% an instance's send waits for its owner
    {ok, #{<<"status">> := <<"awaiting_approval">>, <<"approval">> := A}} =
        tool(files_send, #{<<"archive">> => Ar, <<"destination">> => <<"backup">>, <<"note">> => <<"nightly backup">>}),
    {ok, #{status := <<"executed">>, result := #{<<"id">> := Id2}}} = eagent_approvals:decide(A, approve, <<"Site lead">>, null),
    #{<<"status">> := <<"sent">>} = wait_sent(Id2),
    {ok, #{<<"sends">> := [_, _ | _]}} = tool(files_archives, #{}).

refusals() ->
    [#{<<"name">> := Ar} | _] = eagent_files:archives(?I),
    {error, <<"no destination named elsewhere", _/binary>>} = eagent_files:send(?I, Ar, <<"elsewhere">>),
    {error, <<"no such archive: nope">>} = eagent_files:send(?I, <<"nope">>, <<"backup">>),
    %% local-only mode: a host off this network is refused before anything runs
    case outbound_policy:local_only() of
        true -> {error, <<"not on this network", _/binary>>} = eagent_files:send(?I, Ar, <<"away">>);
        false -> ok
    end,
    %% profiles: relative roots, a target that could be read as an option, unknown fields
    Bad = fun(F) -> device_profiles:put_profile(#{<<"id">> => <<"bad-files">>, <<"name">> => <<"Bad files">>, <<"files">> => F}) end,
    {error, _} = Bad(#{<<"roots">> => [#{<<"name">> => <<"r">>, <<"path">> => <<"relative/dir">>}]}),
    {error, _} = Bad(#{<<"roots">> => [#{<<"name">> => <<"r">>, <<"path">> => <<"/srv/../etc">>}]}),
    {error, _} = Bad(#{<<"roots">> => [#{<<"name">> => <<"r">>, <<"path">> => <<"/srv">>}],
                       <<"destinations">> => [#{<<"name">> => <<"d">>, <<"target">> => <<"-oProxyCommand=x@h:/p">>}]}),
    {error, _} = Bad(#{<<"roots">> => [#{<<"name">> => <<"r">>, <<"path">> => <<"/srv">>}], <<"shell">> => true}),
    {ok, _} = Bad(#{<<"roots">> => [#{<<"name">> => <<"r">>, <<"path">> => <<"/srv">>}]}),
    %% the overview of an instance without files: not an error (the instance page asks every one)
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"no-files">>, <<"name">> => <<"No files">>}),
    ?assertEqual({ok, #{<<"files">> => false}}, eagent_files:overview(<<"no-files">>)),
    {error, <<"no such instance">>} = eagent_files:overview(<<"nobody">>),
    {ok, #{<<"files">> := true, <<"roots">> := [_]}} = eagent_files:overview(?I).

wait_sent(Id) -> wait_sent(Id, 100).
wait_sent(Id, 0) -> hd([S || #{<<"id">> := I} = S <- eagent_files:sends(?I), I =:= Id]);
wait_sent(Id, N) ->
    case [S || #{<<"id">> := I} = S <- eagent_files:sends(?I), I =:= Id] of
        [#{<<"status">> := <<"sending">>}] -> timer:sleep(50), wait_sent(Id, N - 1);
        [S] -> S
    end.

tool(Name, Args) ->
    put(eagent_agent_id, <<"profile-", ?I/binary>>),
    eagent_files:tool(Name, Args).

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
