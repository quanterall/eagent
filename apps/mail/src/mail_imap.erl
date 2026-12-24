%% mail_imap.erl — a small IMAP4rev1 client (RFC 3501), what an instance's mailbox
%% needs and no more: log in, list folders, open one, search, fetch, set flags,
%% move, append.
%%
%% TLS by default: implicit (993) or STARTTLS (143), the server's certificate
%% checked against the system's CAs and its name. `none` exists for tests only
%% (eagent_mail never configures it).
%%
%% Responses are read whole, literals ({N}\r\n and N bytes) included, then
%% parsed into terms: an atom or a number as a binary, a quoted string or a
%% literal as a binary, NIL as nil, a parenthesized list as a list. Folder names
%% go over the wire in modified UTF-7 (RFC 3501 5.1.3) and come back as UTF-8.
-module(mail_imap).

-export([connect/1, logout/1, capabilities/1, folders/1, open/3, search/2, fetch/3,
         flags/4, move/3, append/4]).
-export([parse/1, astring/1, mutf7_encode/1, mutf7_decode/1, uid_set/1]).

-define(TIMEOUT, 30_000).
-define(MAX_RESPONSE, 64 * 1024 * 1024).

%% -- connection ----------------------------------------------------------------------------

%% Opts: host, port, tls (implicit | starttls | none), user, password, timeout (ms).
-spec connect(map()) -> {ok, map()} | {error, binary()}.
connect(#{host := Host, user := User, password := Pass} = Opts) ->
    Tls = maps:get(tls, Opts, implicit),
    Port = maps:get(port, Opts, case Tls of implicit -> 993; _ -> 143 end),
    T = maps:get(timeout, Opts, ?TIMEOUT),
    H = binary_to_list(Host),
    Sock = [binary, {active, false}, {packet, raw}],
    Open = case Tls of
        implicit -> ssl:connect(H, Port, Sock ++ tls_opts(H), T);
        _ -> gen_tcp:connect(H, Port, Sock, T)
    end,
    case Open of
        {ok, S} ->
            C0 = #{sock => S, mod => case Tls of implicit -> ssl; _ -> gen_tcp end,
                   buf => <<>>, tag => 0, timeout => T, caps => []},
            try
                {C1, Greeting} = line(C0),
                case Greeting of
                    <<"* OK", _/binary>> -> ok;
                    <<"* PREAUTH", _/binary>> -> ok;
                    _ -> throw({imap, <<"the server refused: ", (trim(Greeting))/binary>>})
                end,
                C2 = case Tls of
                    starttls ->
                        {Cs, _, _} = command(C1, [<<"STARTTLS">>]),
                        case ssl:connect(maps:get(sock, Cs), tls_opts(H), T) of
                            {ok, Ssl} -> Cs#{sock := Ssl, mod := ssl, buf := <<>>};
                            {error, W} -> throw({imap, iolist_to_binary(["STARTTLS: ", fmt(W)])})
                        end;
                    _ -> C1
                end,
                {C3, _, _} = command(C2, [<<"LOGIN ">>, astring(User), <<" ">>, astring(Pass)]),
                {C4, Caps} = caps(C3),
                {ok, C4#{caps := Caps}}
            catch throw:{imap, Why} ->
                close(C0), {error, Why}
            end;
        {error, W} -> {error, iolist_to_binary(["cannot connect to ", Host, ": ", fmt(W)])}
    end.

tls_opts(Host) ->
    [{versions, ['tlsv1.2', 'tlsv1.3']}, {verify, verify_peer}, {depth, 10},
     {cacerts, public_key:cacerts_get()}, {server_name_indication, Host},
     {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}].

-spec logout(map()) -> ok.
logout(C) ->
    _ = (catch command(C, [<<"LOGOUT">>])),
    close(C).

close(#{mod := M, sock := S}) -> _ = (catch M:close(S)), ok.

capabilities(#{caps := Caps}) -> Caps.

caps(C) ->
    {C1, Untagged, _} = command(C, [<<"CAPABILITY">>]),
    Caps = lists:append([[string:uppercase(X) || X <- Xs, is_binary(X)]
                         || [<<"*">>, <<"CAPABILITY">> | Xs] <- [parse(U) || U <- Untagged]]),
    {C1, Caps}.

%% -- folders -------------------------------------------------------------------------------

%% Every folder: [#{name (UTF-8), flags}], \Noselect ones left out.
-spec folders(map()) -> {ok, [map()], map()} | {error, binary()}.
folders(C) ->
    run(fun() ->
        {C1, Untagged, _} = command(C, [<<"LIST \"\" \"*\"">>]),
        Fs = [#{<<"name">> => mutf7_decode(name(N)), <<"flags">> => Flags}
              || [<<"*">>, <<"LIST">>, Flags, _Delim, N] <- [parse(U) || U <- Untagged],
                 is_list(Flags), not lists:member(<<"\\NOSELECT">>, [string:uppercase(F) || F <- Flags])],
        {ok, lists:sort(fun(A, B) -> maps:get(<<"name">>, A) =< maps:get(<<"name">>, B) end, Fs), C1}
    end).

name(nil) -> <<>>;
name(N) when is_binary(N) -> N.

%% A folder opened: read-only (EXAMINE) or not (SELECT). #{exists, uidvalidity, uidnext}.
-spec open(map(), binary(), read | write) -> {ok, map(), map()} | {error, binary()}.
open(C, Folder, Mode) ->
    run(fun() ->
        Cmd = case Mode of read -> <<"EXAMINE ">>; write -> <<"SELECT ">> end,
        {C1, Untagged, _} = command(C, [Cmd, astring(mutf7_encode(Folder))]),
        Info = lists:foldl(fun(U, Acc) ->
            case re:run(U, <<"^\\* (\\d+) EXISTS">>, [{capture, all_but_first, binary}]) of
                {match, [N]} -> Acc#{exists => binary_to_integer(N)};
                nomatch ->
                    case re:run(U, <<"\\[(UIDVALIDITY|UIDNEXT) (\\d+)\\]">>, [{capture, all_but_first, binary}]) of
                        {match, [<<"UIDVALIDITY">>, V]} -> Acc#{uidvalidity => binary_to_integer(V)};
                        {match, [<<"UIDNEXT">>, V]} -> Acc#{uidnext => binary_to_integer(V)};
                        nomatch -> Acc
                    end
            end
        end, #{exists => 0, uidvalidity => 0, uidnext => 0}, Untagged),
        {ok, Info, C1#{folder => Folder}}
    end).

%% -- search and fetch ----------------------------------------------------------------------

%% UID SEARCH with criteria as #{} : from, to, subject, text (strings), since and
%% before ({Y, M, D}), unseen, flagged (true), uid_from (an integer: that UID and
%% after). The UIDs found, ascending.
-spec search(map(), map()) -> {ok, [integer()], map()} | {error, binary()}.
search(C, Crit) ->
    run(fun() ->
        Keys = lists:append(
            [[[<<" ">>, K, <<" ">>], {astring, V}] || {F, K} <- [{from, <<"FROM">>}, {to, <<"TO">>},
                                                                  {subject, <<"SUBJECT">>}, {text, <<"TEXT">>}],
                                                       V <- [maps:get(F, Crit, undefined)], is_binary(V), V =/= <<>>]
            ++ [[[<<" ">>, K, <<" ">>, date(D)]] || {F, K} <- [{since, <<"SINCE">>}, {before, <<"BEFORE">>}],
                                                   D <- [maps:get(F, Crit, undefined)], is_tuple(D)]
            ++ [[<<" UNSEEN">>] || maps:get(unseen, Crit, false) =:= true]
            ++ [[<<" FLAGGED">>] || maps:get(flagged, Crit, false) =:= true]
            ++ [[[<<" UID ">>, integer_to_binary(U), <<":*">>]] || U <- [maps:get(uid_from, Crit, undefined)], is_integer(U)]),
        Keys1 = case Keys of [] -> [<<" ALL">>]; _ -> Keys end,
        Utf8 = lists:any(fun({astring, V}) -> not ascii(V); (_) -> false end, Keys1),
        Parts = [<<"UID SEARCH">>, [<<" CHARSET UTF-8">> || Utf8]
                 | [case P of {astring, V} -> astring(V); _ -> P end || P <- Keys1]],
        {C1, Untagged, _} = command(C, Parts),
        Uids = lists:usort([binary_to_integer(N) || [<<"*">>, <<"SEARCH">> | Ns] <- [parse(U) || U <- Untagged],
                                                   N <- Ns, is_binary(N)]),
        %% "UID n:*" always matches the last message, even one below n
        Min = maps:get(uid_from, Crit, 0),
        {ok, [U || U <- Uids, U >= Min], C1}
    end).

date({Y, M, D}) ->
    Ms = {<<"Jan">>, <<"Feb">>, <<"Mar">>, <<"Apr">>, <<"May">>, <<"Jun">>,
          <<"Jul">>, <<"Aug">>, <<"Sep">>, <<"Oct">>, <<"Nov">>, <<"Dec">>},
    iolist_to_binary(io_lib:format("~b-~s-~4..0b", [D, element(M, Ms), Y])).

%% UID FETCH: Uids, What = headers (the headers only) | full (the whole message).
%% Neither marks a message seen (BODY.PEEK). [#{uid, flags, size, date, raw}].
-spec fetch(map(), [integer()], headers | full) -> {ok, [map()], map()} | {error, binary()}.
fetch(_C, [], _) -> {error, <<"no messages">>};
fetch(C, Uids, What) ->
    run(fun() ->
        Section = case What of headers -> <<"BODY.PEEK[HEADER]">>; full -> <<"BODY.PEEK[]">> end,
        {C1, Untagged, _} = command(C, [<<"UID FETCH ">>, uid_set(Uids), <<" (UID FLAGS INTERNALDATE RFC822.SIZE ">>,
                                        Section, <<")">>]),
        Ms = [message(Items) || [<<"*">>, _, <<"FETCH">>, Items] <- [parse(U) || U <- Untagged], is_list(Items)],
        %% a server may answer one message in more than one FETCH (its flags apart)
        ByUid = lists:foldl(fun(#{uid := U} = M, Acc) -> Acc#{U => maps:merge(maps:get(U, Acc, #{}), M)};
                               (_, Acc) -> Acc
                            end, #{}, Ms),
        {ok, [M || {_, M} <- lists:keysort(1, maps:to_list(ByUid))], C1}
    end).

message(Items) -> message(Items, #{}).
message([K, V | Rest], M) when is_binary(K) ->
    M1 = case string:uppercase(K) of
        <<"UID">> -> M#{uid => binary_to_integer(V)};
        <<"FLAGS">> when is_list(V) -> M#{flags => V};
        <<"INTERNALDATE">> -> M#{date => V};
        <<"RFC822.SIZE">> -> M#{size => binary_to_integer(V)};
        <<"BODY[", _/binary>> when is_binary(V) -> M#{raw => V};
        _ -> M
    end,
    message(Rest, M1);
message(_, M) -> M.

%% -- changes -------------------------------------------------------------------------------

%% Flags added (add) or removed (remove), e.g. [<<"\\Seen">>].
-spec flags(map(), [integer()], add | remove, [binary()]) -> {ok, map()} | {error, binary()}.
flags(C, Uids, Op, Flags) ->
    run(fun() ->
        Sign = case Op of add -> <<"+">>; remove -> <<"-">> end,
        {C1, _, _} = command(C, [<<"UID STORE ">>, uid_set(Uids), <<" ">>, Sign, <<"FLAGS.SILENT (">>,
                                 lists:join(<<" ">>, Flags), <<")">>]),
        {ok, C1}
    end).

%% Moved to another folder: MOVE (RFC 6851), or COPY then UID EXPUNGE (UIDPLUS), which
%% removes only these. Without either nothing is moved (an EXPUNGE would remove every
%% message marked deleted, not only these).
-spec move(map(), [integer()], binary()) -> {ok, map()} | {error, binary()}.
move(C, Uids, To) ->
    run(fun() ->
        Caps = capabilities(C),
        Set = uid_set(Uids), Dest = astring(mutf7_encode(To)),
        C2 = case {lists:member(<<"MOVE">>, Caps), lists:member(<<"UIDPLUS">>, Caps)} of
            {true, _} ->
                {C1, _, _} = command(C, [<<"UID MOVE ">>, Set, <<" ">>, Dest]), C1;
            {false, true} ->
                {Ca, _, _} = command(C, [<<"UID COPY ">>, Set, <<" ">>, Dest]),
                {Cb, _, _} = command(Ca, [<<"UID STORE ">>, Set, <<" +FLAGS.SILENT (\\Deleted)">>]),
                {Cc, _, _} = command(Cb, [<<"UID EXPUNGE ">>, Set]), Cc;
            _ -> throw({imap, <<"this server can neither MOVE nor UID EXPUNGE: nothing moved">>})
        end,
        {ok, C2}
    end).

%% A message added to a folder (the sent one's copy), with its flags.
-spec append(map(), binary(), [binary()], binary()) -> {ok, map()} | {error, binary()}.
append(C, Folder, Flags, Msg) ->
    run(fun() ->
        {C1, _, _} = command(C, [<<"APPEND ">>, astring(mutf7_encode(Folder)), <<" (">>, lists:join(<<" ">>, Flags),
                                 <<") ">>, {literal, Msg}]),
        {ok, C1}
    end).

%% -- commands ------------------------------------------------------------------------------

run(F) ->
    try F()
    catch throw:{imap, Why} -> {error, Why}
    end.

%% A command, its literals sent when the server asks for them. {C, Untagged, Text} when
%% the server answers OK; NO or BAD throw {imap, Text}.
command(C0, Parts) ->
    N = maps:get(tag, C0) + 1,
    Tag = <<"a", (integer_to_binary(N))/binary>>,
    C1 = send_parts(C0#{tag := N}, [Tag, <<" ">> | lists:flatten([P || P <- Parts])], []),
    responses(C1, Tag, []).

send_parts(C, [], Acc) ->
    send(C, [lists:reverse(Acc), <<"\r\n">>]), C;
send_parts(C, [{literal, Bin} | Rest], Acc) ->
    send(C, [lists:reverse(Acc), <<"{">>, integer_to_binary(byte_size(Bin)), <<"}\r\n">>]),
    C1 = continuation(C),
    send(C1, Bin),
    send_parts(C1, Rest, []);
send_parts(C, [P | Rest], Acc) -> send_parts(C, Rest, [P | Acc]).

%% wait for "+ ..." (untagged lines in between are dropped)
continuation(C) ->
    case line(C) of
        {C1, <<"+", _/binary>>} -> C1;
        {C1, <<"* ", _/binary>>} -> continuation(C1);
        {_, Other} -> throw({imap, <<"the server refused: ", (trim(Other))/binary>>})
    end.

responses(C, Tag, Acc) ->
    {C1, R} = response(C),
    TagSp = <<Tag/binary, " ">>,
    case R of
        <<TagSp:(byte_size(TagSp))/binary, Rest/binary>> ->
            case Rest of
                <<"OK", Text/binary>> -> {C1, lists:reverse(Acc), trim(Text)};
                _ -> throw({imap, trim(Rest)})
            end;
        _ -> responses(C1, Tag, [R | Acc])
    end.

%% One response, its literals inside.
response(C) -> response(C, []).
response(C, Acc) ->
    {C1, L} = line(C),
    case re:run(L, <<"\\{(\\d+)\\+?\\}\\r\\n$">>, [{capture, all_but_first, binary}]) of
        {match, [NB]} ->
            N = binary_to_integer(NB),
            N =< ?MAX_RESPONSE orelse throw({imap, <<"a response too large">>}),
            {C2, Lit} = bytes(C1, N),
            response(C2, [Lit, L | Acc]);
        nomatch ->
            {C1, iolist_to_binary(lists:reverse([L | Acc]))}
    end.

%% a line, its CRLF kept
line(#{buf := Buf} = C) ->
    case binary:match(Buf, <<"\r\n">>) of
        {P, 2} -> <<L:(P + 2)/binary, Rest/binary>> = Buf, {C#{buf := Rest}, L};
        nomatch ->
            byte_size(Buf) =< ?MAX_RESPONSE orelse throw({imap, <<"a line too long">>}),
            line(recv(C))
    end.

bytes(#{buf := Buf} = C, N) when byte_size(Buf) >= N ->
    <<B:N/binary, Rest/binary>> = Buf, {C#{buf := Rest}, B};
bytes(C, N) -> bytes(recv(C), N).

recv(#{mod := M, sock := S, buf := Buf, timeout := T} = C) ->
    case M:recv(S, 0, T) of
        {ok, D} -> C#{buf := <<Buf/binary, D/binary>>};
        {error, W} -> throw({imap, iolist_to_binary(["the connection: ", fmt(W)])})
    end.

send(#{mod := M, sock := S}, Data) ->
    case M:send(S, Data) of
        ok -> ok;
        {error, W} -> throw({imap, iolist_to_binary(["the connection: ", fmt(W)])})
    end.

%% -- the protocol's forms --------------------------------------------------------------------

%% A string as IMAP takes it: quoted when it can be, a literal otherwise.
-spec astring(binary()) -> iodata() | {literal, binary()}.
astring(B) ->
    case ascii(B) andalso binary:match(B, [<<"\r">>, <<"\n">>, <<0>>]) =:= nomatch of
        true -> [<<"\"">>, binary:replace(binary:replace(B, <<"\\">>, <<"\\\\">>, [global]), <<"\"">>, <<"\\\"">>, [global]),
                 <<"\"">>];
        false -> {literal, B}
    end.

ascii(B) -> lists:all(fun(X) -> X >= 32 andalso X < 127 end, binary_to_list(B)).

-spec uid_set([integer()]) -> binary().
uid_set(Uids) -> iolist_to_binary(lists:join(<<",">>, [integer_to_binary(U) || U <- Uids, is_integer(U), U > 0])).

%% A response as terms (see the top).
-spec parse(binary()) -> list().
parse(B) ->
    {Terms, _} = terms(B, []),
    Terms.

terms(<<>>, Acc) -> {lists:reverse(Acc), <<>>};
terms(<<"\r\n", Rest/binary>>, Acc) -> terms(Rest, Acc);
terms(<<" ", Rest/binary>>, Acc) -> terms(Rest, Acc);
terms(<<")", Rest/binary>>, Acc) -> {lists:reverse(Acc), Rest};
terms(<<"(", Rest/binary>>, Acc) ->
    {L, Rest1} = terms(Rest, []),
    terms(Rest1, [L | Acc]);
terms(<<"\"", Rest/binary>>, Acc) ->
    {S, Rest1} = quoted(Rest, <<>>),
    terms(Rest1, [S | Acc]);
terms(<<"{", _/binary>> = B, Acc) ->
    case re:run(B, <<"^\\{(\\d+)\\+?\\}\\r\\n">>, [{capture, [0, 1], binary}]) of
        {match, [All, NB]} ->
            N = binary_to_integer(NB),
            <<_:(byte_size(All))/binary, Lit:N/binary, Rest/binary>> = B,
            terms(Rest, [Lit | Acc]);
        nomatch -> atom(B, Acc)
    end;
terms(B, Acc) -> atom(B, Acc).

atom(B, Acc) ->
    {A, Rest} = atom_chars(B, <<>>, 0),
    terms(Rest, [case string:uppercase(A) of <<"NIL">> -> nil; _ -> A end | Acc]).

%% an atom; inside [...] spaces and parentheses belong to it (BODY[HEADER.FIELDS (A B)])
atom_chars(<<>>, A, _) -> {A, <<>>};
atom_chars(<<"[", R/binary>>, A, D) -> atom_chars(R, <<A/binary, "[">>, D + 1);
atom_chars(<<"]", R/binary>>, A, D) when D > 0 -> atom_chars(R, <<A/binary, "]">>, D - 1);
atom_chars(<<C, _/binary>> = R, A, 0) when C =:= $\s; C =:= $(; C =:= $); C =:= $\r; C =:= $\n -> {A, R};
atom_chars(<<C, R/binary>>, A, D) -> atom_chars(R, <<A/binary, C>>, D).

quoted(<<"\\", C, R/binary>>, A) -> quoted(R, <<A/binary, C>>);
quoted(<<"\"", R/binary>>, A) -> {A, R};
quoted(<<C, R/binary>>, A) -> quoted(R, <<A/binary, C>>);
quoted(<<>>, A) -> {A, <<>>}.

%% -- modified UTF-7 (folder names) ---------------------------------------------------------

-spec mutf7_encode(binary()) -> binary().
mutf7_encode(B) ->
    Cps = unicode:characters_to_list(B),
    iolist_to_binary(enc(Cps, [])).

enc([], []) -> [];
enc([], Pend) -> [shifted(lists:reverse(Pend))];
enc([$& | R], []) -> [<<"&-">> | enc(R, [])];
enc([C | R], []) when C >= 16#20, C =< 16#7e -> [C | enc(R, [])];
enc([C | R], Pend) when C >= 16#20, C =< 16#7e -> [shifted(lists:reverse(Pend)) | enc([C | R], [])];
enc([C | R], Pend) -> enc(R, [C | Pend]).

shifted(Cps) ->
    U16 = unicode:characters_to_binary(Cps, unicode, {utf16, big}),
    B64 = binary:replace(string:trim(base64:encode(U16), trailing, "="), <<"/">>, <<",">>, [global]),
    [<<"&">>, B64, <<"-">>].

-spec mutf7_decode(binary()) -> binary().
mutf7_decode(B) -> iolist_to_binary(dec(B)).

dec(<<>>) -> [];
dec(<<"&-", R/binary>>) -> [<<"&">> | dec(R)];
dec(<<"&", R/binary>>) ->
    case binary:split(R, <<"-">>) of
        [Enc, Rest] ->
            S = binary:replace(Enc, <<",">>, <<"/">>, [global]),
            Pad = case byte_size(S) rem 4 of 0 -> <<>>; 2 -> <<"==">>; 3 -> <<"=">>; _ -> <<>> end,
            Txt = try unicode:characters_to_binary(base64:decode(<<S/binary, Pad/binary>>), {utf16, big}, utf8)
                  catch _:_ -> <<"&", Enc/binary, "-">> end,
            [Txt | dec(Rest)];
        [_] -> [<<"&">>, R]
    end;
dec(<<C, R/binary>>) -> [C | dec(R)].

%% -- small ---------------------------------------------------------------------------------

trim(B) -> string:trim(B).

fmt(B) when is_binary(B) -> B;
fmt(A) when is_atom(A) -> atom_to_binary(A);
fmt(T) -> iolist_to_binary(io_lib:format("~0p", [T])).
