%% eagent_files.erl — an instance's local files: organized by rules, archived,
%% and the archives sent to other hosts over ssh (rsync or scp).
%%
%% Its profile says where, under `files`:
%%
%%   "roots":        [{"name", "path" (absolute)}]: the only directories touched;
%%                   every other path is "<root>/<relative path>"
%%   "archives":     "<root>/<dir>" where archives are made (default: the first
%%                   root's "archives")
%%   "destinations": [{"name", "target" ("user@host:/path/"), "method" ("rsync",
%%                   the default, or "scp"), "port"?, "identity_file"?}]: the only
%%                   places archives go
%%   "max_archive_mb": the most an archive may hold before compression (2048)
%%
%% Inside a root only: no "..", no absolute paths, and no symlink on the way
%% (a link could lead out of it). Organizing moves files within one root and
%% overwrites nothing (a name taken gets " (2)"). Archives are tar.gz or zip,
%% made in Erlang (erl_tar, zip), with their size and SHA-256 kept. Sending
%% runs rsync or scp itself (no shell), with ssh in BatchMode and only known
%% hosts (StrictHostKeyChecking=yes): the keys are the node user's own, never
%% in a profile. In local-only mode only hosts on this network.
%%
%% People (the API, the terminal, the dashboard) act at once. An instance
%% (its tools) lists, plans and archives freely; applying a plan, and every
%% send, waits for its owner (eagent_approvals, kind files).
%%
%% Tools: files_list, files_organize, files_archive, files_archives, files_send. An
%% extension of eAgent's core (eagent_ext_files): its tools, approval kind, profile
%% section (the operator's only), routes and this process come from there.
-module(eagent_files).
-behaviour(gen_server).

-include_lib("kernel/include/file.hrl").

-export([start_link/0, valid/1, schemas/0, tool/2, execute/1]).
-export([list/3, plan/3, organize/3, archive/2, archives/1, send/3, sends/1, overview/1, local_path/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(TAB, eagent_files).
-define(NAME, <<"^[A-Za-z0-9._-]{1,64}$">>).
-define(TARGET, <<"^[A-Za-z0-9._-]{1,64}@[A-Za-z0-9.-]{1,253}:[A-Za-z0-9._/~-]{0,512}$">>).
-define(MAX_FILES, 10_000).
-define(SEND_TIMEOUT_MS, 3_600_000).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% -- the profile's `files` --------------------------------------------------------------

-spec valid(term()) -> boolean().
valid(#{<<"roots">> := [_ | _] = Roots} = F) when length(Roots) =< 20 ->
    maps:size(maps:without([<<"roots">>, <<"archives">>, <<"destinations">>, <<"max_archive_mb">>], F)) =:= 0
        andalso lists:all(fun(#{<<"name">> := N, <<"path">> := P}) ->
                                  name(N) andalso is_binary(P) andalso absolute(P);
                             (_) -> false
                          end, Roots)
        andalso unique([N || #{<<"name">> := N} <- Roots])
        andalso case maps:get(<<"archives">>, F, undefined) of
                    undefined -> true;
                    A -> is_binary(A) andalso lists:member(hd(binary:split(A, <<"/">>)), [N || #{<<"name">> := N} <- Roots])
                end
        andalso case maps:get(<<"destinations">>, F, []) of
                    Ds when is_list(Ds), length(Ds) =< 20 ->
                        lists:all(fun valid_dest/1, Ds) andalso unique([N || #{<<"name">> := N} <- Ds]);
                    _ -> false
                end
        andalso case maps:get(<<"max_archive_mb">>, F, 2048) of M -> is_integer(M) andalso M > 0 end;
valid(_) -> false.

valid_dest(#{<<"name">> := N, <<"target">> := T} = D) ->
    name(N) andalso is_binary(T) andalso re:run(T, ?TARGET) =/= nomatch
        andalso lists:member(maps:get(<<"method">>, D, <<"rsync">>), [<<"rsync">>, <<"scp">>])
        andalso case maps:get(<<"port">>, D, 22) of P -> is_integer(P) andalso P > 0 andalso P < 65536 end
        andalso case maps:get(<<"identity_file">>, D, undefined) of
                    undefined -> true;
                    I -> is_binary(I) andalso absolute(I) andalso re:run(I, <<"^/[A-Za-z0-9._/~-]+$">>) =/= nomatch
                end
        andalso maps:size(maps:without([<<"name">>, <<"target">>, <<"method">>, <<"port">>, <<"identity_file">>], D)) =:= 0;
valid_dest(_) -> false.

name(N) -> is_binary(N) andalso re:run(N, ?NAME) =/= nomatch.
absolute(<<"/", _/binary>> = P) -> not lists:member(<<"..">>, binary:split(P, <<"/">>, [global]));
absolute(_) -> false.
unique(L) -> length(L) =:= length(lists:usort(L)).

cfg(Inst) ->
    case catch device_profiles:get_profile(Inst) of
        {ok, #{<<"files">> := F} = P} -> {F, P};
        {ok, _} -> throw({error, <<"this instance has no files (profile `files`)">>});
        _ -> throw({error, <<"no such instance">>})
    end.

%% -- paths ------------------------------------------------------------------------------

%% "<root>/<relative>" as an absolute path inside that root: {RootPath, Abs, Rel}.
%% Refused: an unknown root, "..", an absolute or empty part, a symlink on the way.
resolve(F, Ref) when is_binary(Ref) ->
    [Root | Parts0] = binary:split(string:trim(Ref, both, "/"), <<"/">>, [global]),
    RootPath = case [P || #{<<"name">> := N, <<"path">> := P} <- maps:get(<<"roots">>, F), N =:= Root] of
        [P] -> string:trim(P, trailing, "/");
        [] -> throw({error, iolist_to_binary(["no root named ", Root, "; roots: ",
                                              lists:join(<<", ">>, [N || #{<<"name">> := N} <- maps:get(<<"roots">>, F)])])})
    end,
    Parts = [X || X <- Parts0, X =/= <<>>, X =/= <<".">>],
    [throw({error, <<"\"..\" is not allowed in a path">>}) || <<"..">> <- Parts],
    _ = lists:foldl(fun(Part, Dir) ->
                        D = <<Dir/binary, "/", Part/binary>>,
                        case file:read_link_info(D) of
                            {ok, #file_info{type = symlink}} -> throw({error, <<"a symlink on the path: ", (rel(RootPath, D))/binary>>});
                            _ -> D
                        end
                    end, RootPath, Parts),
    Abs = iolist_to_binary(lists:join(<<"/">>, [RootPath | Parts])),
    {RootPath, Abs, iolist_to_binary(lists:join(<<"/">>, [Root | Parts]))};
resolve(_, _) -> throw({error, <<"a path \"<root>/<relative path>\" is needed">>}).

rel(RootPath, Abs) -> binary:part(Abs, byte_size(RootPath), byte_size(Abs) - byte_size(RootPath)).

%% "<root>/<relative path>" of an instance as a path on this node, inside its roots, as
%% resolve/2 checks it: for another extension that keeps files there (mail's attachments).
-spec local_path(binary(), binary()) -> {ok, binary()} | {error, binary()}.
local_path(Inst, Ref) ->
    run(fun() ->
        {F, _} = cfg(Inst),
        {_, Abs, _} = resolve(F, Ref),
        {ok, Abs}
    end).


%% -- listing ----------------------------------------------------------------------------

%% A directory's entries, sorted. Opts: sort (name | size | mtime | type), limit.
-spec list(binary(), binary(), map()) -> {ok, map()} | {error, binary()}.
list(Inst, Ref, Opts) ->
    run(fun() ->
        {F, _} = cfg(Inst),
        {_, Abs, Rel} = resolve(F, Ref),
        Names = case file:list_dir(Abs) of
            {ok, Ns} -> Ns;
            {error, enotdir} -> throw({error, <<"not a directory: ", Rel/binary>>});
            {error, enoent} -> throw({error, <<"no such directory: ", Rel/binary>>});
            {error, W} -> throw({error, fmt(W)})
        end,
        Es = [entry(Abs, unicode:characters_to_binary(N)) || N <- Names],
        Sort = maps:get(sort, Opts, name),
        Sorted = lists:sort(fun(A, B) -> key(Sort, A) =< key(Sort, B) end, Es),
        Limit = maps:get(limit, Opts, 1000),
        {ok, #{<<"path">> => Rel, <<"entries">> => lists:sublist(Sorted, Limit), <<"total">> => length(Es)}}
    end).

entry(Dir, Name) ->
    Path = <<Dir/binary, "/", Name/binary>>,
    case file:read_link_info(Path, [{time, posix}]) of
        {ok, #file_info{type = T, size = S, mtime = M}} ->
            #{<<"name">> => Name, <<"type">> => atom_to_binary(T), <<"size">> => S, <<"mtime">> => M * 1000,
              <<"kind">> => case T of regular -> kind(Name); _ -> atom_to_binary(T) end};
        _ -> #{<<"name">> => Name, <<"type">> => <<"unknown">>, <<"size">> => 0, <<"mtime">> => 0, <<"kind">> => <<"unknown">>}
    end.

key(size, E) -> {-maps:get(<<"size">>, E), maps:get(<<"name">>, E)};
key(mtime, E) -> {-maps:get(<<"mtime">>, E), maps:get(<<"name">>, E)};
key(type, E) -> {maps:get(<<"kind">>, E), maps:get(<<"name">>, E)};
key(_, E) -> {maps:get(<<"type">>, E) =/= <<"directory">>, string:lowercase(maps:get(<<"name">>, E))}.

%% what a file is, by its extension
kind(Name) ->
    Ext = ext(Name),
    case [K || {K, Exts} <- kinds(), lists:member(Ext, Exts)] of
        [K | _] -> K;
        [] -> <<"other">>
    end.

kinds() ->
    [{<<"images">>, [<<"jpg">>, <<"jpeg">>, <<"png">>, <<"gif">>, <<"webp">>, <<"heic">>, <<"tif">>, <<"tiff">>, <<"bmp">>, <<"svg">>]},
     {<<"documents">>, [<<"pdf">>, <<"doc">>, <<"docx">>, <<"odt">>, <<"txt">>, <<"md">>, <<"rtf">>, <<"xls">>, <<"xlsx">>,
                        <<"ods">>, <<"csv">>, <<"ppt">>, <<"pptx">>, <<"odp">>]},
     {<<"archives">>, [<<"zip">>, <<"tar">>, <<"gz">>, <<"tgz">>, <<"zst">>, <<"xz">>, <<"7z">>, <<"bz2">>, <<"rar">>]},
     {<<"audio">>, [<<"mp3">>, <<"wav">>, <<"flac">>, <<"ogg">>, <<"m4a">>, <<"aac">>]},
     {<<"video">>, [<<"mp4">>, <<"mkv">>, <<"mov">>, <<"avi">>, <<"webm">>]},
     {<<"code">>, [<<"erl">>, <<"hrl">>, <<"ex">>, <<"py">>, <<"js">>, <<"ts">>, <<"go">>, <<"rs">>, <<"c">>, <<"h">>, <<"java">>,
                   <<"sh">>, <<"json">>, <<"yaml">>, <<"yml">>, <<"toml">>, <<"xml">>, <<"html">>, <<"css">>]},
     {<<"logs">>, [<<"log">>]}].

ext(Name) ->
    case binary:split(Name, <<".">>, [global]) of
        [_] -> <<>>;
        Parts -> string:lowercase(lists:last(Parts))
    end.

%% -- organizing -------------------------------------------------------------------------

%% The plan for a directory's files (not its subdirectories): [{From, To}], both
%% "<root>/<relative>". Spec: #{by => type | extension | date} or #{rules =>
%% [#{match, to}]} where match is #{kind | ext | glob} and to a directory under
%% the one organized, with {kind}, {ext}, {yyyy}, {mm}, {dd} filled in. A file no
%% rule matches stays. Nothing is overwritten: a name taken gets " (2)".
-spec plan(binary(), binary(), map()) -> {ok, map()} | {error, binary()}.
plan(Inst, Ref, Spec) ->
    run(fun() ->
        {F, _} = cfg(Inst),
        {_, Abs, Rel} = resolve(F, Ref),
        Rules = rules(Spec),
        Files = case file:list_dir(Abs) of
            {ok, Ns} -> lists:sort([unicode:characters_to_binary(N) || N <- Ns]);
            {error, W} -> throw({error, iolist_to_binary(["cannot read ", Rel, ": ", fmt(W)])})
        end,
        Regular = [N || N <- Files, is_regular(<<Abs/binary, "/", N/binary>>)],
        length(Regular) =< ?MAX_FILES orelse throw({error, <<"more than 10000 files: organize a smaller directory">>}),
        {Moves, _} = lists:foldl(fun(N, {Acc, Taken}) ->
                                     case target(N, <<Abs/binary, "/", N/binary>>, Rules) of
                                         none -> {Acc, Taken};
                                         Dir ->
                                             To0 = <<Dir/binary, "/", N/binary>>,
                                             To = free(Abs, To0, Taken),
                                             {[#{<<"from">> => <<Rel/binary, "/", N/binary>>, <<"to">> => <<Rel/binary, "/", To/binary>>} | Acc],
                                              Taken#{To => true}}
                                     end
                                 end, {[], #{}}, Regular),
        {ok, #{<<"path">> => Rel, <<"moves">> => lists:reverse(Moves), <<"files">> => length(Regular)}}
    end).

rules(#{by := type}) -> [#{match => all, to => <<"{kind}">>}];
rules(#{by := extension}) -> [#{match => all, to => <<"{ext}">>}];
rules(#{by := date}) -> [#{match => all, to => <<"{yyyy}/{mm}">>}];
rules(#{rules := [_ | _] = Rs}) when length(Rs) =< 50 ->
    [begin
         To = maps:get(<<"to">>, R, undefined),
         is_binary(To) andalso To =/= <<>> orelse throw({error, <<"each rule needs a \"to\" directory">>}),
         [throw({error, <<"a rule's \"to\" stays inside the directory: no \"..\" or \"/\" first">>})
          || binary:first(To) =:= $/ orelse lists:member(<<"..">>, binary:split(To, <<"/">>, [global]))],
         #{match => match(maps:get(<<"match">>, R, #{})), to => To}
     end || R <- Rs];
rules(_) -> throw({error, <<"by (type, extension or date) or rules [{match, to}] is needed">>}).

match(#{<<"kind">> := K}) when is_binary(K) -> {kind, K};
match(#{<<"ext">> := Es}) when is_list(Es) -> {ext, [string:lowercase(string:trim(E, leading, ".")) || E <- Es, is_binary(E)]};
match(#{<<"glob">> := G}) when is_binary(G), byte_size(G) =< 200 -> {glob, glob_re(G)};
match(M) when map_size(M) =:= 0 -> all;
match(_) -> throw({error, <<"a rule's match is {kind}, {ext: [...]} or {glob}">>}).

%% a glob (* and ?) as an anchored regular expression
glob_re(G) ->
    Esc = re:replace(G, <<"[.+^$(){}\\[\\]|\\\\]">>, <<"\\\\&">>, [global, {return, binary}]),
    {ok, Re} = re:compile(<<"^", (binary:replace(binary:replace(Esc, <<"*">>, <<".*">>, [global]), <<"?">>, <<".">>, [global]))/binary, "$">>,
                          [caseless, unicode]),
    Re.

target(Name, Path, Rules) ->
    case [R || #{match := M} = R <- Rules, matches(M, Name)] of
        [] -> none;
        [#{to := To} | _] ->
            {{Y, Mo, D}, _} = case file:read_file_info(Path, [{time, local}]) of
                {ok, #file_info{mtime = T}} -> T;
                _ -> calendar:local_time()
            end,
            P = fun(I, W) -> iolist_to_binary(io_lib:format("~*..0b", [W, I])) end,
            Ext = case ext(Name) of <<>> -> <<"no-extension">>; E -> E end,
            lists:foldl(fun({K, V}, Acc) -> binary:replace(Acc, K, V, [global]) end, To,
                        [{<<"{kind}">>, kind(Name)}, {<<"{ext}">>, Ext}, {<<"{yyyy}">>, P(Y, 4)}, {<<"{mm}">>, P(Mo, 2)},
                         {<<"{dd}">>, P(D, 2)}])
    end.

matches(all, _) -> true;
matches({kind, K}, N) -> kind(N) =:= K;
matches({ext, Es}, N) -> lists:member(ext(N), Es);
matches({glob, Re}, N) -> re:run(N, Re) =/= nomatch.

%% a name not taken on disk or earlier in the plan: "a.txt", then "a (2).txt", ...
free(Abs, To, Taken) -> free(Abs, To, Taken, 1).
free(Abs, To, Taken, I) ->
    Cand = case I of
        1 -> To;
        _ -> Dir = filename:dirname(To), Base = filename:rootname(filename:basename(To)), E = filename:extension(To),
             iolist_to_binary([Dir, "/", Base, " (", integer_to_binary(I), ")", E])
    end,
    case maps:is_key(Cand, Taken) orelse filelib:is_file(<<Abs/binary, "/", Cand/binary>>) of
        true -> free(Abs, To, Taken, I + 1);
        false -> Cand
    end.

is_regular(P) -> case file:read_link_info(P) of {ok, #file_info{type = regular}} -> true; _ -> false end.

%% Applies a plan: each move made if its file is still there and its place still
%% free (else skipped, with why). Within one root.
-spec organize(binary(), [map()], binary()) -> {ok, map()} | {error, binary()}.
organize(Inst, Moves, By) ->
    run(fun() ->
        {F, _} = cfg(Inst),
        Done = [move(F, M) || M <- Moves],
        Moved = [M || {moved, M} <- Done],
        Skipped = [M#{<<"why">> => W} || {skipped, M, W} <- Done],
        _ = catch eagent_events:emit(<<"files.organized">>, Inst, #{moved => length(Moved), skipped => length(Skipped), by => By}),
        {ok, #{<<"moved">> => length(Moved), <<"skipped">> => Skipped}}
    end).

move(F, #{<<"from">> := From, <<"to">> := To} = M) ->
    try
        {R1, A, _} = resolve(F, From),
        {R2, B, _} = resolve(F, To),
        R1 =:= R2 orelse throw({error, <<"not within one root">>}),
        is_regular(A) orelse throw({error, <<"no longer there">>}),
        filelib:is_file(B) andalso throw({error, <<"its place is taken">>}),
        ok = filelib:ensure_dir(B),
        %% a second resolve: a directory made just now is no symlink
        {_, B, _} = resolve(F, To),
        case file:rename(A, B) of
            ok -> {moved, M};
            {error, W} -> throw({error, fmt(W)})
        end
    catch throw:{error, Why} -> {skipped, maps:with([<<"from">>, <<"to">>], M), Why}
    end.

%% -- archives ---------------------------------------------------------------------------

%% An archive of Paths (each "<root>/<relative>": files or whole directories),
%% made where the profile's `archives` says. A: #{paths, name?, format (tar.gz
%% | zip)}. Symlinks inside are kept as links (tar) or left out (zip), never followed.
-spec archive(binary(), map()) -> {ok, map()} | {error, binary()}.
archive(Inst, A) ->
    run(fun() ->
        {F, _} = cfg(Inst),
        Paths = case maps:get(paths, A, []) of
            [_ | _] = Ps when length(Ps) =< 100 -> Ps;
            _ -> throw({error, <<"paths: 1 to 100 \"<root>/<relative>\"">>})
        end,
        Format = case maps:get(format, A, <<"tar.gz">>) of
            Fm when Fm =:= <<"tar.gz">>; Fm =:= <<"zip">> -> Fm;
            _ -> throw({error, <<"format: tar.gz or zip">>})
        end,
        Srcs = [begin
                    {_, Abs, Rel} = resolve(F, P),
                    filelib:is_file(Abs) orelse throw({error, <<"no such file or directory: ", Rel/binary>>}),
                    {Rel, Abs}
                end || P <- Paths],
        Max = maps:get(<<"max_archive_mb">>, F, 2048) * 1024 * 1024,
        Size = lists:sum([du(Abs) || {_, Abs} <- Srcs]),
        Size =< Max orelse throw({error, iolist_to_binary(["the files hold ", integer_to_binary(Size div 1048576),
                                                          " MB, above max_archive_mb (", integer_to_binary(Max div 1048576), ")"])}),
        {_, Dir, DirRel} = resolve(F, archives_dir(F)),
        ok = filelib:ensure_dir(<<Dir/binary, "/x">>),
        Base = case maps:get(name, A, undefined) of
            undefined -> <<"archive">>;
            N -> name(N) orelse throw({error, <<"name: letters, digits, . _ -">>}), N
        end,
        Stamp = list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}])),
        Name = <<Base/binary, "-", (binary:replace(binary:replace(Stamp, <<":">>, <<"">>, [global]), <<"-">>, <<"">>, [global]))/binary,
                 ".", Format/binary>>,
        Out = <<Dir/binary, "/", Name/binary>>,
        filelib:is_file(Out) andalso throw({error, <<"an archive of that name was just made: try again">>}),
        ok = make(Format, Out, Srcs),
        {ok, Bin} = file:read_file(Out),
        Info = #{<<"name">> => Name, <<"path">> => <<DirRel/binary, "/", Name/binary>>, <<"format">> => Format,
                 <<"size">> => byte_size(Bin), <<"content_size">> => Size,
                 <<"sha256">> => binary:encode_hex(crypto:hash(sha256, Bin), lowercase),
                 <<"sources">> => [R || {R, _} <- Srcs], <<"at">> => erlang:system_time(millisecond)},
        ok = gen_server:call(?MODULE, {put, {archive, Inst, Name}, Info}),
        _ = catch eagent_events:emit(<<"files.archived">>, Inst, maps:with([<<"name">>, <<"size">>, <<"sources">>], Info)),
        {ok, Info}
    end).

archives_dir(F) ->
    case maps:get(<<"archives">>, F, undefined) of
        undefined -> #{<<"name">> := R} = hd(maps:get(<<"roots">>, F)), <<R/binary, "/archives">>;
        A -> A
    end.

%% bytes under a path, symlinks not followed
du(P) ->
    case file:read_link_info(P) of
        {ok, #file_info{type = regular, size = S}} -> S;
        {ok, #file_info{type = directory}} ->
            case file:list_dir(P) of
                {ok, Ns} -> lists:sum([du(<<P/binary, "/", (unicode:characters_to_binary(N))/binary>>) || N <- Ns]);
                _ -> 0
            end;
        _ -> 0
    end.

make(<<"tar.gz">>, Out, Srcs) ->
    %% each source under its own name in the archive: "<root>/<relative>"
    case erl_tar:create(binary_to_list(Out), [{binary_to_list(R), binary_to_list(Abs)} || {R, Abs} <- Srcs], [compressed]) of
        ok -> ok;
        {error, W} -> _ = file:delete(Out), throw({error, iolist_to_binary(["tar: ", fmt(W)])})
    end;
make(<<"zip">>, Out, Srcs) ->
    Entries = lists:append([zip_entries(R, Abs) || {R, Abs} <- Srcs]),
    case zip:create(binary_to_list(Out), Entries) of
        {ok, _} -> ok;
        {error, W} -> _ = file:delete(Out), throw({error, iolist_to_binary(["zip: ", fmt(W)])})
    end.

%% a zip's entries read here, so symlinks are left out and never followed
zip_entries(Name, Abs) ->
    case file:read_link_info(Abs) of
        {ok, #file_info{type = regular}} -> {ok, B} = file:read_file(Abs), [{binary_to_list(Name), B}];
        {ok, #file_info{type = directory}} ->
            {ok, Ns} = file:list_dir(Abs),
            lists:append([zip_entries(<<Name/binary, "/", (unicode:characters_to_binary(N))/binary>>,
                                      <<Abs/binary, "/", (unicode:characters_to_binary(N))/binary>>) || N <- lists:sort(Ns)]);
        _ -> []
    end.

-spec archives(binary()) -> [map()].
archives(Inst) ->
    newest([A || {{archive, I, _}, A} <- ets:tab2list(?TAB), I =:= Inst]).

%% -- sending ----------------------------------------------------------------------------

%% Sends an archive (its name) to a listed destination, in the background:
%% {ok, #{send, status => sending}}; sends/1 shows how it went.
-spec send(binary(), binary(), binary()) -> {ok, map()} | {error, binary()}.
send(Inst, Archive, Dest) ->
    run(fun() ->
        {F, _} = cfg(Inst),
        Info = case ets:lookup(?TAB, {archive, Inst, Archive}) of
            [{_, I}] -> I;
            [] -> throw({error, <<"no such archive: ", Archive/binary>>})
        end,
        D = dest(F, Dest),
        {_, Local, _} = resolve(F, maps:get(<<"path">>, Info)),
        is_regular(Local) orelse throw({error, <<"the archive's file is gone">>}),
        Host = host(maps:get(<<"target">>, D)),
        case outbound_policy:check_host(Host) of
            ok -> ok;
            {error, _} -> throw({error, <<"not on this network, and local-only mode is on: ", Host/binary>>})
        end,
        {Exe, Args} = command(D, Local),
        Id = <<"send_", (binary:encode_hex(crypto:strong_rand_bytes(6), lowercase))/binary>>,
        S = #{<<"id">> => Id, <<"archive">> => Archive, <<"destination">> => maps:get(<<"name">>, D),
              <<"target">> => maps:get(<<"target">>, D), <<"method">> => maps:get(<<"method">>, D, <<"rsync">>),
              <<"status">> => <<"sending">>, <<"at">> => erlang:system_time(millisecond),
              <<"sha256">> => maps:get(<<"sha256">>, Info)},
        ok = gen_server:call(?MODULE, {put, {send, Inst, Id}, S}),
        _ = proc_lib:spawn(fun() -> transfer(Inst, Id, Exe, Args) end),
        {ok, S}
    end).

dest(F, Name) ->
    case [D || #{<<"name">> := N} = D <- maps:get(<<"destinations">>, F, []), N =:= Name] of
        [D] -> D;
        [] -> throw({error, iolist_to_binary(["no destination named ", Name, "; listed: ",
                                              lists:join(<<", ">>, [N || #{<<"name">> := N} <- maps:get(<<"destinations">>, F, [])])])})
    end.

host(Target) -> hd(binary:split(lists:last(binary:split(hd(binary:split(Target, <<":">>)), <<"@">>)), <<":">>)).

%% the program and its arguments, no shell: ssh in batch mode, known hosts only
command(D, Local) ->
    Port = integer_to_list(maps:get(<<"port">>, D, 22)),
    Id = case maps:get(<<"identity_file">>, D, undefined) of undefined -> []; I -> ["-i", binary_to_list(I)] end,
    Ssh = ["-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=20"],
    Target = binary_to_list(maps:get(<<"target">>, D)),
    case maps:get(<<"method">>, D, <<"rsync">>) of
        <<"rsync">> ->
            {exe("rsync"), ["--partial", "--timeout=120", "--chmod=F640",
                            "-e", string:join(["ssh", "-p", Port | Id ++ Ssh], " "),
                            "--", binary_to_list(Local), Target]};
        <<"scp">> ->
            {exe("scp"), ["-B", "-P", Port | Id ++ Ssh ++ ["--", binary_to_list(Local), Target]]}
    end.

exe(Name) ->
    case os:find_executable(Name) of
        false -> throw({error, iolist_to_binary([Name, " is not installed on this node"])});
        P -> P
    end.

transfer(Inst, Id, Exe, Args) ->
    Port = open_port({spawn_executable, Exe}, [{args, Args}, exit_status, stderr_to_stdout, binary, hide]),
    {Status, Out} = collect(Port, <<>>, erlang:monotonic_time(millisecond) + ?SEND_TIMEOUT_MS),
    Tail = case byte_size(Out) > 2000 of true -> binary:part(Out, byte_size(Out) - 2000, 2000); false -> Out end,
    Fields = case Status of
        0 -> #{<<"status">> => <<"sent">>};
        timeout -> #{<<"status">> => <<"failed">>, <<"error">> => <<"took more than an hour: stopped">>};
        N -> #{<<"status">> => <<"failed">>, <<"error">> => iolist_to_binary(["exit ", integer_to_binary(N), ": ", string:trim(Tail)])}
    end,
    ok = gen_server:call(?MODULE, {merge, {send, Inst, Id}, Fields#{<<"done_at">> => erlang:system_time(millisecond)}}),
    _ = catch eagent_events:emit(<<"files.sent">>, Inst, #{id => Id, status => maps:get(<<"status">>, Fields)}),
    ok.

collect(Port, Acc, Deadline) ->
    Left = Deadline - erlang:monotonic_time(millisecond),
    receive
        {Port, {data, D}} -> collect(Port, <<Acc/binary, D/binary>>, Deadline);
        {Port, {exit_status, S}} -> {S, Acc}
    after max(0, Left) ->
        catch port_close(Port),
        {timeout, Acc}
    end.

-spec sends(binary()) -> [map()].
sends(Inst) -> newest([S || {{send, I, _}, S} <- ets:tab2list(?TAB), I =:= Inst]).

%% What an instance's files look like, for the API and the dashboard. One without
%% a `files` section: #{files => false} (the page asks every instance; not an error).
-spec overview(binary()) -> {ok, map()} | {error, binary()}.
overview(Inst) ->
    case catch device_profiles:get_profile(Inst) of
        {ok, #{<<"files">> := _}} -> overview1(Inst);
        {ok, _} -> {ok, #{<<"files">> => false}};
        _ -> {error, <<"no such instance">>}
    end.

overview1(Inst) ->
    run(fun() ->
        {F, _} = cfg(Inst),
        {ok, #{<<"files">> => true, <<"roots">> => [maps:with([<<"name">>], R) || R <- maps:get(<<"roots">>, F)],
               <<"archives_dir">> => archives_dir(F),
               <<"destinations">> => [maps:with([<<"name">>, <<"target">>, <<"method">>], D) || D <- maps:get(<<"destinations">>, F, [])],
               <<"archives">> => lists:sublist(archives(Inst), 50), <<"sends">> => lists:sublist(sends(Inst), 50)}}
    end).

newest(L) -> lists:sort(fun(A, B) -> maps:get(<<"at">>, A, 0) >= maps:get(<<"at">>, B, 0) end, L).

run(F) -> try F() catch throw:{error, _} = E -> E end.

fmt(B) when is_binary(B) -> B;
fmt(A) when is_atom(A) -> atom_to_binary(A);
fmt(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

%% -- tools ------------------------------------------------------------------------------

schemas() ->
    Str = #{<<"type">> => <<"string">>},
    S = fun(Name, Desc, Props, Req) ->
            #{<<"name">> => Name, <<"description">> => Desc,
              <<"parameters">> => #{<<"type">> => <<"object">>, <<"properties">> => Props, <<"required">> => Req}}
        end,
    Path = Str#{<<"description">> => <<"\"<root>/<relative path>\", e.g. data/incoming">>},
    #{files_list => S(<<"files_list">>,
        <<"List a directory in your file roots, sorted (name, size, mtime or type): names, sizes, dates, kinds.">>,
        #{<<"path">> => Path, <<"sort">> => Str#{<<"enum">> => [<<"name">>, <<"size">>, <<"mtime">>, <<"type">>]}}, [<<"path">>]),
      files_organize => S(<<"files_organize">>,
        <<"Organize a directory's files into subfolders: by type, extension or date (YYYY/MM), or by rules "
          "[{match: {kind | ext: [...] | glob}, to: \"folder/{yyyy}/{mm}\"}]. Without apply it only shows the plan; "
          "with apply: true the moves wait for your owner's approval. Nothing is overwritten.">>,
        #{<<"path">> => Path, <<"by">> => Str#{<<"enum">> => [<<"type">>, <<"extension">>, <<"date">>]},
          <<"rules">> => #{<<"type">> => <<"array">>, <<"items">> => #{<<"type">> => <<"object">>}},
          <<"apply">> => #{<<"type">> => <<"boolean">>}, <<"note">> => Str}, [<<"path">>]),
      files_archive => S(<<"files_archive">>,
        <<"Make an archive (tar.gz or zip) of files or directories in your roots, in your archives folder: "
          "its name, size and SHA-256.">>,
        #{<<"paths">> => #{<<"type">> => <<"array">>, <<"items">> => Path}, <<"name">> => Str,
          <<"format">> => Str#{<<"enum">> => [<<"tar.gz">>, <<"zip">>]}}, [<<"paths">>]),
      files_archives => S(<<"files_archives">>,
        <<"Your archives and your sends: where each went and whether it arrived.">>, #{}, []),
      files_send => S(<<"files_send">>,
        <<"Send one of your archives to one of your listed destinations (over ssh). It waits for your owner's "
          "approval; say why in note.">>,
        #{<<"archive">> => Str, <<"destination">> => Str, <<"note">> => Str}, [<<"archive">>, <<"destination">>, <<"note">>])}.

tool(Name, Args) ->
    case get(eagent_agent_id) of
        <<"profile-", Id/binary>> -> run(fun() -> tool(Name, Args, Id) end);
        _ -> {error, iolist_to_binary([atom_to_list(Name), " is only for eagent instances"])}
    end.

tool(files_list, A, Id) ->
    Sort = case maps:get(<<"sort">>, A, <<"name">>) of
        S when S =:= <<"size">>; S =:= <<"mtime">>; S =:= <<"type">> -> binary_to_atom(S);
        _ -> name
    end,
    list(Id, text(<<"path">>, A), #{sort => Sort, limit => 200});
tool(files_organize, A, Id) ->
    Ref = text(<<"path">>, A),
    Spec = case A of
        #{<<"rules">> := Rs} when is_list(Rs) -> #{rules => Rs};
        #{<<"by">> := B} when B =:= <<"type">>; B =:= <<"extension">>; B =:= <<"date">> -> #{by => binary_to_atom(B)};
        _ -> #{}
    end,
    {ok, #{<<"moves">> := Moves} = Plan} = case plan(Id, Ref, Spec) of {ok, _} = Ok -> Ok; E -> throw(E) end,
    case maps:get(<<"apply">>, A, false) of
        true when Moves =:= [] -> {ok, Plan#{<<"note">> => <<"nothing to move">>}};
        true ->
            By = maps:get(<<"by">>, A, <<"rules">>),
            wait(Id, #{<<"op">> => <<"organize">>, <<"instance">> => Id, <<"moves">> => Moves, <<"by">> => By},
                 iolist_to_binary(["organize ", Ref, " (", By, "): ", integer_to_binary(length(Moves)), " files moved",
                                   [[" (", N, ")"] || N <- [maps:get(<<"note">>, A, undefined)], is_binary(N)]]));
        _ -> {ok, Plan#{<<"note">> => <<"a plan only: call again with apply: true to have it made (your owner approves)">>}}
    end;
tool(files_archive, A, Id) ->
    archive(Id, #{paths => maps:get(<<"paths">>, A, []), name => maps:get(<<"name">>, A, undefined),
                  format => maps:get(<<"format">>, A, <<"tar.gz">>)});
tool(files_archives, _A, Id) ->
    {ok, #{<<"archives">> => lists:sublist(archives(Id), 20), <<"sends">> => lists:sublist(sends(Id), 20)}};
tool(files_send, A, Id) ->
    {F, P} = cfg(Id),
    Archive = text(<<"archive">>, A), Dest = text(<<"destination">>, A), Note = text(<<"note">>, A),
    [] =/= ets:lookup(?TAB, {archive, Id, Archive}) orelse throw({error, <<"no such archive: ", Archive/binary>>}),
    D = dest(F, Dest),
    case eagent_approvals:policy(P) of
        #{owner := null} -> throw({error, <<"files_send: an instance without an owner sends nothing">>});
        _ -> ok
    end,
    wait(Id, #{<<"op">> => <<"send">>, <<"instance">> => Id, <<"archive">> => Archive, <<"destination">> => Dest},
         iolist_to_binary(["send ", Archive, " to ", Dest, " (", maps:get(<<"target">>, D), ") (", Note, ")"])).

wait(Id, Action, Summary) ->
    case eagent_approvals:request(#{instance => Id, kind => files, action => Action, summary => Summary}) of
        {ok, #{id := Appr}} ->
            {ok, #{<<"status">> => <<"awaiting_approval">>, <<"approval">> => Appr,
                   <<"note">> => <<"your owner decides; nothing happens until then">>}};
        {error, Why} -> {error, iolist_to_binary(["approval: ", fmt(Why)])}
    end.

%% Approved (eagent_approvals, kind files): made now.
-spec execute(map()) -> {ok, map()} | {error, binary()}.
execute(#{<<"op">> := <<"organize">>, <<"instance">> := Id, <<"moves">> := Moves} = A) ->
    organize(Id, Moves, maps:get(<<"by">>, A, <<"rules">>));
execute(#{<<"op">> := <<"send">>, <<"instance">> := Id, <<"archive">> := Ar, <<"destination">> := D}) ->
    send(Id, Ar, D).

text(K, A) ->
    case maps:get(K, A, <<>>) of
        B when is_binary(B), B =/= <<>> -> B;
        _ -> throw({error, iolist_to_binary([K, " is needed"])})
    end.

%% -- gen_server: archives and sends, kept ---------------------------------------------------

init([]) ->
    process_flag(trap_exit, true),
    Dir = ets_snapshot:usable_dir(eagent_stats:dir()),
    _ = ets_snapshot:restore(?TAB, Dir, fun() -> ets:new(?TAB, [named_table, set, protected, {read_concurrency, true}]) end),
    %% a send cut off by a restart did not finish
    [ets:insert(?TAB, {K, S#{<<"status">> => <<"failed">>, <<"error">> => <<"interrupted by a restart">>}})
     || {{send, _, _} = K, #{<<"status">> := <<"sending">>} = S} <- ets:tab2list(?TAB)],
    {ok, #{dir => Dir}}.

handle_call({put, K, V}, _F, S) -> ets:insert(?TAB, {K, V}), save(S), {reply, ok, S};
handle_call({merge, K, Fields}, _F, S) ->
    case ets:lookup(?TAB, K) of
        [{_, V}] -> ets:insert(?TAB, {K, maps:merge(V, Fields)}), save(S), {reply, ok, S};
        [] -> {reply, ok, S}
    end.

handle_cast(_, S) -> {noreply, S}.
handle_info(_, S) -> {noreply, S}.
terminate(_, S) -> save(S).

save(#{dir := undefined}) -> ok;
save(#{dir := Dir}) ->
    case ets_snapshot:save([?TAB], Dir) of
        ok -> ok;
        Err -> logger:warning("[eagent_files] snapshot failed: ~p", [Err])
    end.
