%% mail_mime.erl — a message read (RFC 5322 and MIME, RFC 2045-2047 and 2231)
%% into what an instance needs: its headers, its text and its attachments; and
%% a message made to be sent.
%%
%% gen_smtp's own decoder converts charsets through iconv, which this node does
%% not have (without it, every byte above 127 is dropped), so the reading is done
%% here. Charsets: UTF-8, US-ASCII, ISO-8859-1, Windows-1252 and Windows-1251;
%% another one is read as UTF-8 when it is valid UTF-8, as ISO-8859-1 when not.
-module(mail_mime).

-export([parse/1, build/1, addresses/1, valid_address/1, decode_words/1, to_utf8/2, header/2]).

-define(MAX_DEPTH, 10).

%% -- reading -------------------------------------------------------------------------------

%% #{headers, subject, from, to, cc, reply_to, date, message_id, in_reply_to, references,
%%   text, attachments => [#{index, name, type, size, data}]}
-spec parse(binary()) -> map().
parse(Raw) ->
    {Hs, Body} = split(Raw),
    {Texts, Htmls, Atts} = part(Hs, Body, 0, {[], [], []}),
    Text = case {lists:reverse(Texts), lists:reverse(Htmls)} of
        {[_ | _] = Ts, _} -> iolist_to_binary(lists:join(<<"\n\n">>, Ts));
        {[], [_ | _] = Hl} -> iolist_to_binary(lists:join(<<"\n\n">>, [strip_html(H) || H <- Hl]));
        {[], []} -> <<>>
    end,
    Attachments = [A#{<<"index">> => I} || {I, A} <- lists:zip(lists:seq(1, length(Atts)), lists:reverse(Atts))],
    H = fun(N) -> decode_words(header(N, Hs)) end,
    #{headers => Hs,
      <<"subject">> => H(<<"subject">>), <<"from">> => H(<<"from">>), <<"to">> => H(<<"to">>),
      <<"cc">> => H(<<"cc">>), <<"reply_to">> => H(<<"reply-to">>), <<"date">> => header(<<"date">>, Hs),
      <<"message_id">> => string:trim(header(<<"message-id">>, Hs)),
      <<"in_reply_to">> => string:trim(header(<<"in-reply-to">>, Hs)),
      <<"references">> => string:trim(header(<<"references">>, Hs)),
      <<"text">> => Text, <<"attachments">> => Attachments}.

%% headers and body: [{lowercase name, unfolded value}]
split(Raw) ->
    {HB, Body} = case binary:match(Raw, <<"\r\n\r\n">>) of
        {P, 4} -> {binary:part(Raw, 0, P), binary:part(Raw, P + 4, byte_size(Raw) - P - 4)};
        nomatch ->
            case binary:match(Raw, <<"\n\n">>) of
                {P, 2} -> {binary:part(Raw, 0, P), binary:part(Raw, P + 2, byte_size(Raw) - P - 2)};
                nomatch -> {Raw, <<>>}
            end
    end,
    Lines = binary:split(binary:replace(HB, <<"\r\n">>, <<"\n">>, [global]), <<"\n">>, [global]),
    Unfolded = lists:foldl(fun(<<C, _/binary>> = L, [Prev | Acc]) when C =:= $\s; C =:= $\t ->
                                   [<<Prev/binary, " ", (string:trim(L, leading))/binary>> | Acc];
                              (L, Acc) -> [L | Acc]
                           end, [], Lines),
    Hs = [{string:lowercase(string:trim(N)), string:trim(V)}
          || L <- lists:reverse(Unfolded), [N, V] <- [binary:split(L, <<":">>)], N =/= <<>>],
    {Hs, Body}.

-spec header(binary(), [{binary(), binary()}]) -> binary().
header(Name, Hs) ->
    case lists:keyfind(Name, 1, Hs) of
        {_, V} -> V;
        false -> <<>>
    end.

%% one MIME part: texts, HTMLs and attachments gathered (newest first)
part(_Hs, _Body, Depth, Acc) when Depth > ?MAX_DEPTH -> Acc;
part(Hs, Body, Depth, {Ts, Hl, As} = Acc) ->
    {Type, Params} = content_type(header(<<"content-type">>, Hs)),
    {Disp, DParams} = disposition(header(<<"content-disposition">>, Hs)),
    Name = case maps:get(<<"filename">>, DParams, maps:get(<<"name">>, Params, <<>>)) of
        <<>> -> <<>>;
        N -> safe_name(decode_words(N))
    end,
    case Type of
        <<"multipart/", _/binary>> ->
            case maps:get(<<"boundary">>, Params, <<>>) of
                <<>> -> Acc;
                B -> lists:foldl(fun(P, A) -> {H1, B1} = split(P), part(H1, B1, Depth + 1, A) end,
                                 Acc, parts(Body, B))
            end;
        _ ->
            Data = transfer(header(<<"content-transfer-encoding">>, Hs), Body),
            Attachment = Disp =:= <<"attachment">> orelse
                         (Name =/= <<>> andalso Type =/= <<"text/plain">> andalso Type =/= <<"text/html">>),
            case Type of
                _ when Attachment ->
                    {Ts, Hl, [att(Name, Type, Data) | As]};
                <<"text/plain">> -> {[to_utf8(maps:get(<<"charset">>, Params, <<"us-ascii">>), Data) | Ts], Hl, As};
                <<"text/html">> -> {Ts, [to_utf8(maps:get(<<"charset">>, Params, <<"us-ascii">>), Data) | Hl], As};
                <<"message/rfc822">> -> {Ts, Hl, [att(<<"message.eml">>, Type, Data) | As]};
                <<"text/", _/binary>> when Disp =:= <<"inline">>, Name =:= <<>> ->
                    {[to_utf8(maps:get(<<"charset">>, Params, <<"us-ascii">>), Data) | Ts], Hl, As};
                _ -> {Ts, Hl, [att(Name, Type, Data) | As]}
            end
    end.

att(<<>>, Type, Data) -> att(<<"attachment">>, Type, Data);
att(Name, Type, Data) -> #{<<"name">> => Name, <<"type">> => Type, <<"size">> => byte_size(Data), data => Data}.

%% an attachment's name as a file name: no directories, no control characters
safe_name(N) ->
    Base = lists:last(binary:split(binary:replace(N, <<"\\">>, <<"/">>, [global]), <<"/">>, [global])),
    Clean = << <<C>> || <<C>> <= Base, C >= 32, C =/= 127 >>,
    case string:trim(Clean, both, ". ") of
        <<>> -> <<"attachment">>;
        T -> T
    end.

%% a multipart body's parts, between its boundary's lines
parts(Body, B) ->
    Delim = <<"--", B/binary>>,
    Starts = [P || {P, _} <- binary:matches(Body, Delim),
                   P =:= 0 orelse binary:at(Body, P - 1) =:= $\n],
    segments(Body, Delim, Starts).

segments(Body, Delim, [S, Next | Rest]) ->
    From = case binary:match(Body, <<"\n">>, [{scope, {S, byte_size(Body) - S}}]) of
        {NL, 1} -> NL + 1;
        nomatch -> byte_size(Body)
    end,
    To0 = Next - 1,                                         %% the \n before the next boundary
    To = case To0 > From andalso binary:at(Body, To0 - 1) =:= $\r of true -> To0 - 1; false -> To0 end,
    Seg = binary:part(Body, From, max(0, To - From)),
    Closing = binary:part(Body, S + byte_size(Delim), min(2, byte_size(Body) - S - byte_size(Delim))) =:= <<"--">>,
    case Closing of
        true -> [];
        false -> [Seg | segments(Body, Delim, [Next | Rest])]
    end;
segments(_, _, _) -> [].

transfer(TE, Body) ->
    case string:lowercase(string:trim(TE)) of
        <<"base64">> -> try base64:mime_decode(Body) catch _:_ -> Body end;
        <<"quoted-printable">> -> try mimemail:decode_quoted_printable(Body) catch _:_ -> Body end;
        _ -> Body
    end.

%% "type/sub; k=v; ..." -> {lowercase type, #{lowercase key => value}}
content_type(<<>>) -> {<<"text/plain">>, #{}};
content_type(V) ->
    [T | Ps] = params(V),
    {string:lowercase(string:trim(T)), param_map(Ps)}.

disposition(<<>>) -> {<<>>, #{}};
disposition(V) ->
    [D | Ps] = params(V),
    {string:lowercase(string:trim(D)), param_map(Ps)}.

%% split at ";" outside quotes
params(V) -> params(V, <<>>, [], false).
params(<<>>, Cur, Acc, _) -> lists:reverse([Cur | Acc]);
params(<<"\\", C, R/binary>>, Cur, Acc, true) -> params(R, <<Cur/binary, "\\", C>>, Acc, true);
params(<<"\"", R/binary>>, Cur, Acc, Q) -> params(R, <<Cur/binary, "\"">>, Acc, not Q);
params(<<";", R/binary>>, Cur, Acc, false) -> params(R, <<>>, [Cur | Acc], false);
params(<<C, R/binary>>, Cur, Acc, Q) -> params(R, <<Cur/binary, C>>, Acc, Q).

%% key=value pairs, RFC 2231's continuations (k*0, k*1) and charsets (k*=utf-8''%..) joined
param_map(Ps) ->
    Pairs = [{string:lowercase(string:trim(K)), unquote(string:trim(V))}
             || P <- Ps, [K, V] <- [binary:split(P, <<"=">>)]],
    Plain = maps:from_list([{K, V} || {K, V} <- Pairs, binary:match(K, <<"*">>) =:= nomatch]),
    Ext = lists:foldl(fun({K, V}, Acc) ->
                          case binary:split(K, <<"*">>) of
                              [Base, Rest] ->
                                  {N, Enc} = case binary:split(Rest, <<"*">>) of
                                      [<<>>, <<>>] -> {0, true};                          %% k*=
                                      [<<>>] -> {0, true};
                                      [Num, <<>>] -> {int(Num), true};                    %% k*0*=
                                      [Num] -> {int(Num), false}                          %% k*0=
                                  end,
                                  maps:update_with(Base, fun(L) -> [{N, Enc, V} | L] end, [{N, Enc, V}], Acc);
                              _ -> Acc
                          end
                      end, #{}, [{K, V} || {K, V} <- Pairs, binary:match(K, <<"*">>) =/= nomatch]),
    maps:merge(Plain, maps:map(fun(_, L) -> rfc2231(lists:keysort(1, L)) end, Ext)).

int(B) -> try binary_to_integer(B) catch _:_ -> 0 end.

rfc2231([{_, true, First} | _] = L) ->
    {Charset, _} = case binary:split(First, <<"'">>, [global]) of
        [Cs, _Lang, _] -> {Cs, ok};
        _ -> {<<"us-ascii">>, ok}
    end,
    Raw = iolist_to_binary([case {I, Enc} of
                                {0, true} -> case binary:split(V, <<"'">>, [global]) of [_, _, D] -> pct(D); _ -> pct(V) end;
                                {_, true} -> pct(V);
                                _ -> V
                            end || {I, Enc, V} <- L]),
    to_utf8(Charset, Raw);
rfc2231(L) -> iolist_to_binary([V || {_, _, V} <- L]).

pct(B) -> pct(B, <<>>).
pct(<<"%", H1, H2, R/binary>>, A) ->
    case catch binary_to_integer(<<H1, H2>>, 16) of
        N when is_integer(N) -> pct(R, <<A/binary, N>>);
        _ -> pct(R, <<A/binary, "%", H1, H2>>)
    end;
pct(<<C, R/binary>>, A) -> pct(R, <<A/binary, C>>);
pct(<<>>, A) -> A.

unquote(<<"\"", R/binary>>) ->
    S = case binary:last(R) of $" -> binary:part(R, 0, byte_size(R) - 1); _ -> R end,
    binary:replace(binary:replace(S, <<"\\\"">>, <<"\"">>, [global]), <<"\\\\">>, <<"\\">>, [global]);
unquote(V) -> V.

%% RFC 2047's encoded words (=?charset?B|Q?...?=) as UTF-8; whitespace between two
%% of them dropped. Bytes outside them read as UTF-8 (or ISO-8859-1 when not UTF-8).
-spec decode_words(binary()) -> binary().
decode_words(V) ->
    Re = <<"=\\?([^?\\s]+)\\?([BbQq])\\?([^?\\s]*)\\?=">>,
    case re:run(V, Re, [global, {capture, all, index}]) of
        nomatch -> to_utf8(<<"utf-8">>, V);
        {match, Ms} -> iolist_to_binary(words(V, 0, Ms, false))
    end.

words(V, Pos, [], _) -> [to_utf8(<<"utf-8">>, binary:part(V, Pos, byte_size(V) - Pos))];
words(V, Pos, [[{S, L}, Cs, E, D] | Rest], PrevWord) ->
    Between = binary:part(V, Pos, S - Pos),
    Gap = case PrevWord andalso string:trim(Between) =:= <<>> of
        true -> <<>>;
        false -> to_utf8(<<"utf-8">>, Between)
    end,
    Charset = hd(binary:split(sub(V, Cs), <<"*">>)),
    Data = sub(V, D),
    Bytes = case string:lowercase(sub(V, E)) of
        <<"b">> -> try base64:decode(pad(Data)) catch _:_ -> Data end;
        <<"q">> -> qword(Data, <<>>)
    end,
    [Gap, to_utf8(Charset, Bytes) | words(V, S + L, Rest, true)].

sub(V, {S, L}) -> binary:part(V, S, L).

pad(B) -> case byte_size(B) rem 4 of 0 -> B; N -> <<B/binary, (binary:copy(<<"=">>, 4 - N))/binary>> end.

qword(<<"_", R/binary>>, A) -> qword(R, <<A/binary, " ">>);
qword(<<"=", H1, H2, R/binary>>, A) ->
    case catch binary_to_integer(<<H1, H2>>, 16) of
        N when is_integer(N) -> qword(R, <<A/binary, N>>);
        _ -> qword(R, <<A/binary, "=", H1, H2>>)
    end;
qword(<<C, R/binary>>, A) -> qword(R, <<A/binary, C>>);
qword(<<>>, A) -> A.

%% bytes in a charset, as UTF-8
-spec to_utf8(binary(), binary()) -> binary().
to_utf8(Charset, B) ->
    case string:lowercase(string:trim(Charset)) of
        Cs when Cs =:= <<"utf-8">>; Cs =:= <<"utf8">>; Cs =:= <<"us-ascii">>; Cs =:= <<"ascii">> -> utf8_or_latin1(B);
        Cs when Cs =:= <<"iso-8859-1">>; Cs =:= <<"latin1">>; Cs =:= <<"iso8859-1">> -> unicode:characters_to_binary(B, latin1);
        Cs when Cs =:= <<"windows-1252">>; Cs =:= <<"cp1252">> -> table(B, fun cp1252/1);
        Cs when Cs =:= <<"windows-1251">>; Cs =:= <<"cp1251">> -> table(B, fun cp1251/1);
        _ -> utf8_or_latin1(B)
    end.

utf8_or_latin1(B) ->
    case unicode:characters_to_binary(B) of
        U when is_binary(U) -> U;
        _ -> unicode:characters_to_binary(B, latin1)
    end.

table(B, F) -> unicode:characters_to_binary([case C < 128 of true -> C; false -> F(C) end || <<C>> <= B]).

cp1252(C) when C >= 16#80, C =< 16#9F ->
    element(C - 16#7F, {16#20AC, 16#81, 16#201A, 16#0192, 16#201E, 16#2026, 16#2020, 16#2021, 16#02C6, 16#2030,
                        16#0160, 16#2039, 16#0152, 16#8D, 16#017D, 16#8F, 16#90, 16#2018, 16#2019, 16#201C,
                        16#201D, 16#2022, 16#2013, 16#2014, 16#02DC, 16#2122, 16#0161, 16#203A, 16#0153, 16#9D,
                        16#017E, 16#0178});
cp1252(C) -> C.

cp1251(C) when C >= 16#C0 -> C - 16#C0 + 16#0410;
cp1251(C) ->
    element(C - 16#7F, {16#0402, 16#0403, 16#201A, 16#0453, 16#201E, 16#2026, 16#2020, 16#2021, 16#20AC, 16#2030,
                        16#0409, 16#2039, 16#040A, 16#040C, 16#040B, 16#040F, 16#0452, 16#2018, 16#2019, 16#201C,
                        16#201D, 16#2022, 16#2013, 16#2014, 16#FFFD, 16#2122, 16#0459, 16#203A, 16#045A, 16#045C,
                        16#045B, 16#045F, 16#00A0, 16#040E, 16#045E, 16#0408, 16#00A4, 16#0490, 16#00A6, 16#00A7,
                        16#0401, 16#00A9, 16#0404, 16#00AB, 16#00AC, 16#00AD, 16#00AE, 16#0407, 16#00B0, 16#00B1,
                        16#0406, 16#0456, 16#0491, 16#00B5, 16#00B6, 16#00B7, 16#0451, 16#2116, 16#0454, 16#00BB,
                        16#0458, 16#0405, 16#0455, 16#0457}).

%% HTML as text: scripts and styles out, block ends as new lines, tags out, the
%% common entities read
strip_html(H) ->
    S1 = re:replace(H, <<"(?is)<(script|style|head)\\b.*?</\\1\\s*>">>, <<>>, [global, {return, binary}]),
    S2 = re:replace(S1, <<"(?i)<(br|/p|/div|/tr|/li|/h[1-6])\\b[^>]*>">>, <<"\n">>, [global, {return, binary}]),
    S3 = re:replace(S2, <<"<[^>]*>">>, <<>>, [global, {return, binary}]),
    S4 = lists:foldl(fun({E, R}, Acc) -> binary:replace(Acc, E, R, [global]) end, S3,
                     [{<<"&nbsp;">>, <<" ">>}, {<<"&lt;">>, <<"<">>}, {<<"&gt;">>, <<">">>},
                      {<<"&quot;">>, <<"\"">>}, {<<"&#39;">>, <<"'">>}, {<<"&amp;">>, <<"&">>}]),
    S5 = re:replace(S4, <<"[ \\t]+">>, <<" ">>, [global, unicode, {return, binary}]),
    string:trim(re:replace(S5, <<"\\n\\s*\\n(\\s*\\n)+">>, <<"\n\n">>, [global, unicode, {return, binary}])).

%% -- addresses -----------------------------------------------------------------------------

%% "Name <a@b>, c@d" -> [#{name, address}]
-spec addresses(binary()) -> [map()].
addresses(V) ->
    [A || P <- split_list(decode_words(V)), A <- [address(string:trim(P))], A =/= none].

split_list(V) -> split_list(V, <<>>, [], 0, false).
split_list(<<>>, Cur, Acc, _, _) -> lists:reverse([Cur | Acc]);
split_list(<<"\"", R/binary>>, Cur, Acc, D, Q) -> split_list(R, <<Cur/binary, "\"">>, Acc, D, not Q);
split_list(<<"<", R/binary>>, Cur, Acc, D, false) -> split_list(R, <<Cur/binary, "<">>, Acc, D + 1, false);
split_list(<<">", R/binary>>, Cur, Acc, D, false) -> split_list(R, <<Cur/binary, ">">>, Acc, max(0, D - 1), false);
split_list(<<",", R/binary>>, Cur, Acc, 0, false) -> split_list(R, <<>>, [Cur | Acc], 0, false);
split_list(<<C, R/binary>>, Cur, Acc, D, Q) -> split_list(R, <<Cur/binary, C>>, Acc, D, Q).

address(<<>>) -> none;
address(P) ->
    case re:run(P, <<"^(.*)<([^<>]+)>\\s*$">>, [{capture, all_but_first, binary}, unicode]) of
        {match, [N, A]} -> #{<<"name">> => string:trim(unquote(string:trim(N))), <<"address">> => string:trim(A)};
        nomatch -> #{<<"name">> => <<>>, <<"address">> => P}
    end.

-spec valid_address(term()) -> boolean().
valid_address(A) when is_binary(A), byte_size(A) =< 254 ->
    re:run(A, <<"^[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?$">>) =/= nomatch;
valid_address(_) -> false.

%% -- making a message ----------------------------------------------------------------------

%% #{from, to => [Addr], cc => [Addr], subject, text, attachments => [{Name, Type, Data}],
%%   in_reply_to, references, domain}: the message, CRLF lines, and its Message-ID.
-spec build(map()) -> {binary(), binary()}.
build(#{from := From, to := To, subject := Subject, text := Text} = M) ->
    %% the domain of the address itself: From may be "Name" <a@b>, whose ">" is not the domain's
    Domain = case [A || #{<<"address">> := A} <- addresses(From)] of
        [Addr | _] -> case binary:split(Addr, <<"@">>) of [_, D] -> D; _ -> <<"localhost">> end;
        [] -> <<"localhost">>
    end,
    MsgId = <<"<", (binary:encode_hex(crypto:strong_rand_bytes(12), lowercase))/binary, "@", Domain/binary, ">">>,
    Cc = maps:get(cc, M, []),
    Hs = [{<<"From">>, From}, {<<"To">>, iolist_to_binary(lists:join(<<", ">>, To))}]
         ++ [{<<"Cc">>, iolist_to_binary(lists:join(<<", ">>, Cc))} || Cc =/= []]
         ++ [{<<"Subject">>, encode_word(Subject)}, {<<"Date">>, date_now()}, {<<"Message-ID">>, MsgId}]
         ++ [{<<"In-Reply-To">>, V} || V <- [maps:get(in_reply_to, M, <<>>)], V =/= <<>>]
         ++ [{<<"References">>, V} || V <- [maps:get(references, M, <<>>)], V =/= <<>>]
         ++ [{<<"MIME-Version">>, <<"1.0">>}],
    TextPart = [<<"Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\n">>,
                b64(binary:replace(binary:replace(Text, <<"\r\n">>, <<"\n">>, [global]), <<"\n">>, <<"\r\n">>, [global]))],
    Body = case maps:get(attachments, M, []) of
        [] -> [TextPart];
        Atts ->
            B = <<"=_eagent_", (binary:encode_hex(crypto:strong_rand_bytes(8), lowercase))/binary>>,
            [<<"Content-Type: multipart/mixed; boundary=\"">>, B, <<"\"\r\n\r\n">>,
             [[<<"--">>, B, <<"\r\n">>, P, <<"\r\n">>]
              || P <- [TextPart | [attachment(N, T, D) || {N, T, D} <- Atts]]],
             <<"--">>, B, <<"--\r\n">>]
    end,
    Head = [[K, <<": ">>, V, <<"\r\n">>] || {K, V} <- Hs],
    {iolist_to_binary([Head, Body]), MsgId}.

attachment(Name, Type, Data) ->
    Fn = case ascii(Name) of
        true -> [<<"filename=\"">>, binary:replace(Name, <<"\"">>, <<"'">>, [global]), <<"\"">>];
        false -> [<<"filename*=utf-8''">>, pct_encode(Name)]
    end,
    [<<"Content-Type: ">>, Type, <<"\r\nContent-Transfer-Encoding: base64\r\nContent-Disposition: attachment; ">>, Fn,
     <<"\r\n\r\n">>, b64(Data)].

b64(Data) -> wrap(base64:encode(Data)).
wrap(B) when byte_size(B) =< 76 -> [B, <<"\r\n">>];
wrap(<<L:76/binary, R/binary>>) -> [L, <<"\r\n">> | wrap(R)].

ascii(B) -> lists:all(fun(C) -> C >= 32 andalso C < 127 end, binary_to_list(B)).

pct_encode(B) ->
    << <<(if (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z) orelse (C >= $0 andalso C =< $9)
              orelse C =:= $. orelse C =:= $- orelse C =:= $_ -> <<C>>;
             true -> <<"%", (binary:encode_hex(<<C>>))/binary>>
          end)/binary>> || <<C>> <= B >>.

%% a header's text: as it is when ASCII, else RFC 2047 words of whole characters
encode_word(S) ->
    case ascii(S) of
        true -> S;
        false ->
            Chunks = chunks(unicode:characters_to_list(S), [], 0, []),
            iolist_to_binary(lists:join(<<"\r\n ">>, [[<<"=?utf-8?B?">>, base64:encode(C), <<"?=">>] || C <- Chunks]))
    end.

chunks([], Cur, _, Acc) -> lists:reverse([unicode:characters_to_binary(lists:reverse(Cur)) | Acc]);
chunks([C | R], Cur, N, Acc) ->
    Sz = byte_size(unicode:characters_to_binary([C])),
    case N + Sz > 45 of
        true -> chunks(R, [C], Sz, [unicode:characters_to_binary(lists:reverse(Cur)) | Acc]);
        false -> chunks(R, [C | Cur], N + Sz, Acc)
    end.

date_now() ->
    {{Y, Mo, D}, {H, Mi, S}} = calendar:universal_time(),
    Days = {<<"Mon">>, <<"Tue">>, <<"Wed">>, <<"Thu">>, <<"Fri">>, <<"Sat">>, <<"Sun">>},
    Ms = {<<"Jan">>, <<"Feb">>, <<"Mar">>, <<"Apr">>, <<"May">>, <<"Jun">>,
          <<"Jul">>, <<"Aug">>, <<"Sep">>, <<"Oct">>, <<"Nov">>, <<"Dec">>},
    iolist_to_binary(io_lib:format("~s, ~b ~s ~b ~2..0b:~2..0b:~2..0b +0000",
                                   [element(calendar:day_of_the_week(Y, Mo, D), Days), D, element(Mo, Ms), Y, H, Mi, S])).
