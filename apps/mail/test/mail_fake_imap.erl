%%% mail_fake_imap.erl — an IMAP server for the tests, plain TCP on 127.0.0.1: one
%%% mailbox (folders of {Uid, Flags, Raw}) kept in a process of its own across
%%% connections, and only the commands mail_imap sends. Caps decide whether it can
%%% MOVE. Every command it is sent is kept (commands/0), so a test can see what
%%% was asked.
-module(mail_fake_imap).
-export([start/1, stop/0, port/0, add/2, folder/1, commands/0]).

-define(NAME, mail_fake_imap).

%% Opts: #{folders => #{Name => [Raw]}, caps => [binary()], password => binary()}
start(Opts) ->
    stop(),
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {packet, raw}, {reuseaddr, true}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(L),
    Folders = maps:map(fun(_, Raws) -> lists:zip3(lists:seq(1, length(Raws)), [[] || _ <- Raws], Raws) end,
                       maps:get(folders, Opts, #{<<"INBOX">> => []})),
    Pid = spawn(fun() ->
        register(?NAME, self()),
        Self = self(),
        spawn_link(fun() -> accept(L, Self) end),
        loop(#{folders => Folders, validity => 7, caps => maps:get(caps, Opts, [<<"MOVE">>, <<"UIDPLUS">>]),
               password => maps:get(password, Opts, <<"secret">>), port => Port, log => [], listen => L})
    end),
    wait_registered(Pid),
    Port.

wait_registered(Pid) ->
    case whereis(?NAME) of
        Pid -> ok;
        _ -> timer:sleep(5), wait_registered(Pid)
    end.

stop() ->
    case whereis(?NAME) of
        undefined -> ok;
        P -> exit(P, kill), timer:sleep(20)
    end.

port() -> call(port).
add(Folder, Raw) -> call({add, Folder, Raw}).
folder(Folder) -> call({folder, Folder}).
commands() -> call(commands).

call(Msg) ->
    Ref = make_ref(),
    ?NAME ! {call, self(), Ref, Msg},
    receive {Ref, R} -> R after 5000 -> error(timeout) end.

loop(S) ->
    receive
        {call, From, Ref, Msg} ->
            {R, S1} = handle(Msg, S),
            From ! {Ref, R},
            loop(S1)
    end.

handle(port, S) -> {maps:get(port, S), S};
handle(commands, S) -> {lists:reverse(maps:get(log, S)), S};
handle({log, L}, S) -> {ok, S#{log := [L | maps:get(log, S)]}};
handle({folder, F}, S) -> {maps:get(F, maps:get(folders, S), undefined), S};
handle({add, F, Raw}, #{folders := Fs} = S) ->
    Msgs = maps:get(F, Fs, []),
    Uid = next_uid(Msgs),
    {Uid, S#{folders := Fs#{F => Msgs ++ [{Uid, [], Raw}]}}};
handle(state, S) -> {S, S};
handle({put, Fs}, S) -> {ok, S#{folders := Fs}}.

next_uid([]) -> 1;
next_uid(Msgs) -> lists:max([U || {U, _, _} <- Msgs]) + 1.

accept(L, Owner) ->
    case gen_tcp:accept(L) of
        {ok, Sock} ->
            spawn(fun() -> session(Sock, Owner) end),
            accept(L, Owner);
        _ -> ok
    end.

session(Sock, _Owner) ->
    ok = gen_tcp:send(Sock, <<"* OK fake IMAP ready\r\n">>),
    session_loop(Sock, <<>>, undefined).

session_loop(Sock, Buf, Sel) ->
    case read_command(Sock, Buf) of
        {ok, Cmd, Rest} ->
            _ = call({log, Cmd}),
            case catch command(Sock, Cmd, Sel) of
                {logout, _} -> gen_tcp:close(Sock);
                {ok, Sel1} -> session_loop(Sock, Rest, Sel1);
                Other -> io:format(user, "fake imap: ~p on ~p~n", [Other, Cmd]), gen_tcp:close(Sock)
            end;
        closed -> ok
    end.

%% a command line, its literals read in (each asked for with "+")
read_command(Sock, Buf) -> read_command(Sock, Buf, <<>>).
read_command(Sock, Buf, Acc) ->
    case binary:split(Buf, <<"\r\n">>) of
        [Line, Rest] ->
            case re:run(Line, <<"\\{(\\d+)\\}$">>, [{capture, all_but_first, binary}]) of
                {match, [N]} ->
                    ok = gen_tcp:send(Sock, <<"+ go on\r\n">>),
                    {Lit, Rest1} = take(Sock, Rest, binary_to_integer(N)),
                    read_command(Sock, Rest1, <<Acc/binary, Line/binary, "\r\n", Lit/binary>>);
                nomatch -> {ok, <<Acc/binary, Line/binary>>, Rest}
            end;
        [_] ->
            case gen_tcp:recv(Sock, 0, 10000) of
                {ok, D} -> read_command(Sock, <<Buf/binary, D/binary>>, Acc);
                _ -> closed
            end
    end.

take(_Sock, Buf, N) when byte_size(Buf) >= N -> <<L:N/binary, R/binary>> = Buf, {L, R};
take(Sock, Buf, N) -> {ok, D} = gen_tcp:recv(Sock, 0, 10000), take(Sock, <<Buf/binary, D/binary>>, N).

ok(Sock, Tag, Text) -> gen_tcp:send(Sock, [Tag, <<" OK ">>, Text, <<"\r\n">>]).
no(Sock, Tag, Text) -> gen_tcp:send(Sock, [Tag, <<" NO ">>, Text, <<"\r\n">>]).

command(Sock, Cmd, Sel) ->
    [Tag | Args] = mail_imap:parse(Cmd),
    S = call(state),
    case [string:uppercase(hd(Args)) | tl(Args)] of
        [<<"CAPABILITY">>] ->
            gen_tcp:send(Sock, [<<"* CAPABILITY IMAP4rev1 ">>, lists:join(<<" ">>, maps:get(caps, S)), <<"\r\n">>]),
            ok(Sock, Tag, <<"done">>), {ok, Sel};
        [<<"LOGIN">>, _User, Pass] ->
            case Pass =:= maps:get(password, S) of
                true -> ok(Sock, Tag, <<"logged in">>);
                false -> no(Sock, Tag, <<"[AUTHENTICATIONFAILED] wrong password">>)
            end,
            {ok, Sel};
        [<<"LIST">>, _, _] ->
            [gen_tcp:send(Sock, [<<"* LIST () \"/\" \"">>, mail_imap:mutf7_encode(F), <<"\"\r\n">>])
             || F <- lists:sort(maps:keys(maps:get(folders, S)))],
            ok(Sock, Tag, <<"listed">>), {ok, Sel};
        [Op, F0] when Op =:= <<"EXAMINE">>; Op =:= <<"SELECT">> ->
            F = mail_imap:mutf7_decode(F0),
            case maps:find(F, maps:get(folders, S)) of
                {ok, Msgs} ->
                    gen_tcp:send(Sock, [<<"* ">>, integer_to_binary(length(Msgs)), <<" EXISTS\r\n">>,
                                        <<"* OK [UIDVALIDITY ">>, integer_to_binary(maps:get(validity, S)), <<"] ok\r\n">>,
                                        <<"* OK [UIDNEXT ">>, integer_to_binary(next_uid(Msgs)), <<"] ok\r\n">>]),
                    ok(Sock, Tag, <<"opened">>), {ok, F};
                error -> no(Sock, Tag, <<"no such folder">>), {ok, Sel}
            end;
        [<<"UID">>, Sub | Rest] -> uid(Sock, Tag, string:uppercase(Sub), Rest, Sel, S);
        [<<"APPEND">>, F, Flags, Raw] when is_list(Flags) ->
            Fs = maps:get(folders, S),
            Msgs = maps:get(F, Fs, []),
            call({put, Fs#{F => Msgs ++ [{next_uid(Msgs), Flags, Raw}]}}),
            ok(Sock, Tag, <<"appended">>), {ok, Sel};
        [<<"LOGOUT">>] -> gen_tcp:send(Sock, <<"* BYE\r\n">>), ok(Sock, Tag, <<"bye">>), {logout, Sel}
    end.

uid(Sock, Tag, <<"SEARCH">>, Keys0, Sel, S) ->
    Msgs = maps:get(Sel, maps:get(folders, S)),
    Keys = case Keys0 of [<<"CHARSET">>, _ | K] -> K; K -> K end,
    Found = [U || {U, Flags, Raw} <- Msgs, matches(Keys, U, Flags, Raw)],
    gen_tcp:send(Sock, [<<"* SEARCH">>, [[<<" ">>, integer_to_binary(U)] || U <- Found], <<"\r\n">>]),
    ok(Sock, Tag, <<"searched">>), {ok, Sel};
uid(Sock, Tag, <<"FETCH">>, [Set, _Items | _] = Args, Sel, S) ->
    Full = binary:match(iolist_to_binary(io_lib:format("~p", [Args])), <<"BODY.PEEK[]">>) =/= nomatch,
    Msgs = maps:get(Sel, maps:get(folders, S)),
    Us = set(Set),
    [begin
         Part = case Full of
             true -> Raw;
             false -> hd(binary:split(Raw, <<"\r\n\r\n">>))
         end,
         Key = case Full of true -> <<"BODY[]">>; false -> <<"BODY[HEADER]">> end,
         gen_tcp:send(Sock, [<<"* ">>, integer_to_binary(N), <<" FETCH (UID ">>, integer_to_binary(U),
                             <<" FLAGS (">>, lists:join(<<" ">>, Flags), <<") INTERNALDATE \"24-Dec-2026 10:00:00 +0000\" ">>,
                             <<"RFC822.SIZE ">>, integer_to_binary(byte_size(Raw)), <<" ">>, Key, <<" {">>,
                             integer_to_binary(byte_size(Part)), <<"}\r\n">>, Part, <<")\r\n">>])
     end || {N, {U, Flags, Raw}} <- lists:zip(lists:seq(1, length(Msgs)), Msgs), lists:member(U, Us)],
    ok(Sock, Tag, <<"fetched">>), {ok, Sel};
uid(Sock, Tag, <<"STORE">>, [Set, Op, Flags], Sel, S) ->
    Fs = maps:get(folders, S),
    Us = set(Set),
    Change = fun(Old) ->
                 case string:uppercase(Op) of
                     <<"+", _/binary>> -> lists:usort(Old ++ Flags);
                     <<"-", _/binary>> -> Old -- Flags
                 end
             end,
    Msgs = [case lists:member(U, Us) of true -> {U, Change(Fl), R}; false -> {U, Fl, R} end
            || {U, Fl, R} <- maps:get(Sel, Fs)],
    call({put, Fs#{Sel => Msgs}}),
    ok(Sock, Tag, <<"stored">>), {ok, Sel};
uid(Sock, Tag, <<"MOVE">>, [Set, To0], Sel, S) ->
    case lists:member(<<"MOVE">>, maps:get(caps, S)) of
        false -> gen_tcp:send(Sock, [Tag, <<" BAD unknown command\r\n">>]);
        true ->
            To = mail_imap:mutf7_decode(To0),
            Fs = maps:get(folders, S),
            Us = set(Set),
            {Moved, Kept} = lists:partition(fun({U, _, _}) -> lists:member(U, Us) end, maps:get(Sel, Fs)),
            Dest = maps:get(To, Fs, []),
            Dest1 = lists:foldl(fun({_, Fl, R}, Acc) -> Acc ++ [{next_uid(Acc), Fl, R}] end, Dest, Moved),
            call({put, Fs#{Sel => Kept, To => Dest1}}),
            ok(Sock, Tag, <<"moved">>)
    end,
    {ok, Sel};
uid(Sock, Tag, Other, _, Sel, _) ->
    gen_tcp:send(Sock, [Tag, <<" BAD not here: ">>, Other, <<"\r\n">>]), {ok, Sel}.

set(Set) -> [binary_to_integer(X) || X <- binary:split(Set, <<",">>, [global])].

matches([], _, _, _) -> true;
matches([K | Rest], U, Flags, Raw) ->
    case string:uppercase(K) of
        <<"ALL">> -> matches(Rest, U, Flags, Raw);
        <<"UNSEEN">> -> not lists:member(<<"\\Seen">>, Flags) andalso matches(Rest, U, Flags, Raw);
        <<"FLAGGED">> -> lists:member(<<"\\Flagged">>, Flags) andalso matches(Rest, U, Flags, Raw);
        <<"UID">> ->
            [From, <<"*">>] = binary:split(hd(Rest), <<":">>),
            U >= binary_to_integer(From) andalso matches(tl(Rest), U, Flags, Raw);
        Field when Field =:= <<"FROM">>; Field =:= <<"SUBJECT">>; Field =:= <<"TEXT">>; Field =:= <<"TO">> ->
            binary:match(string:lowercase(Raw), string:lowercase(hd(Rest))) =/= nomatch
                andalso matches(tl(Rest), U, Flags, Raw);
        _ -> matches(tl(Rest), U, Flags, Raw)
    end.
