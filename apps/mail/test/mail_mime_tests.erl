%%% mail_mime_tests.erl — messages read (charsets, encoded words, multipart,
%%% attachments, RFC 2231 names, HTML only) and made (read back the same), and
%%% IMAP's forms (responses parsed, strings quoted, folder names in modified UTF-7).
-module(mail_mime_tests).
-include_lib("eunit/include/eunit.hrl").

plain_utf8_test() ->
    Raw = <<"From: =?utf-8?B?0JjQstCw0L0=?= <ivan@example.bg>\r\nTo: agent@example.com\r\n"
            "Subject: =?utf-8?Q?=D0=9F=D0=BE=D1=80=D1=8A=D1=87=D0=BA=D0=B0?= 42\r\n"
            "Message-ID: <m1@example.bg>\r\nContent-Type: text/plain; charset=utf-8\r\n"
            "Content-Transfer-Encoding: quoted-printable\r\n\r\n"
            "=D0=97=D0=B4=D1=80=D0=B0=D0=B2=D0=B5=D0=B9=D1=82=D0=B5\r\n">>,
    P = mail_mime:parse(Raw),
    ?assertEqual(<<"Иван <ivan@example.bg>"/utf8>>, maps:get(<<"from">>, P)),
    ?assertEqual(<<"Поръчка 42"/utf8>>, maps:get(<<"subject">>, P)),
    ?assertEqual(<<"Здравейте\r\n"/utf8>>, maps:get(<<"text">>, P)),
    ?assertEqual(<<"<m1@example.bg>">>, maps:get(<<"message_id">>, P)),
    ?assertEqual([], maps:get(<<"attachments">>, P)).

windows_1251_test() ->
    %% "Отчет" in Windows-1251, in the subject (an encoded word) and the body
    Cp = <<16#CE, 16#F2, 16#F7, 16#E5, 16#F2>>,
    Raw = iolist_to_binary([<<"Subject: =?windows-1251?B?">>, base64:encode(Cp), <<"?=\r\n">>,
                            <<"Content-Type: text/plain; charset=\"windows-1251\"\r\n\r\n">>, Cp]),
    P = mail_mime:parse(Raw),
    ?assertEqual(<<"Отчет"/utf8>>, maps:get(<<"subject">>, P)),
    ?assertEqual(<<"Отчет"/utf8>>, maps:get(<<"text">>, P)).

encoded_words_joined_test() ->
    %% two encoded words with only space between: the space goes
    ?assertEqual(<<"ab">>, mail_mime:decode_words(<<"=?utf-8?Q?a?= =?utf-8?Q?b?=">>)),
    ?assertEqual(<<"x a y">>, mail_mime:decode_words(<<"x =?utf-8?Q?a?= y">>)),
    ?assertEqual(<<"a b">>, mail_mime:decode_words(<<"=?iso-8859-1?Q?a_b?=">>)).

multipart_attachments_test() ->
    Pdf = <<"%PDF-1.4 binary", 0, 255, 128>>,
    Raw = iolist_to_binary(
        [<<"From: a@b.c\r\nSubject: report\r\nMIME-Version: 1.0\r\n"
           "Content-Type: multipart/mixed; boundary=\"XX\"\r\n\r\npreamble\r\n--XX\r\n"
           "Content-Type: multipart/alternative; boundary=YY\r\n\r\n--YY\r\n"
           "Content-Type: text/plain; charset=us-ascii\r\n\r\nThe text.\r\n--YY\r\n"
           "Content-Type: text/html\r\n\r\n<p>The html.</p>\r\n--YY--\r\n\r\n--XX\r\n"
           "Content-Type: application/pdf; name=\"r.pdf\"\r\nContent-Transfer-Encoding: base64\r\n"
           "Content-Disposition: attachment;\r\n filename*=utf-8''%D0%BE%D1%82%D1%87%D0%B5%D1%82.pdf\r\n\r\n">>,
         base64:encode(Pdf),
         <<"\r\n--XX\r\nContent-Type: text/csv\r\nContent-Disposition: attachment; filename=\"../../etc/x.csv\"\r\n\r\n"
           "1,2\r\n--XX--\r\nepilogue\r\n">>]),
    P = mail_mime:parse(Raw),
    ?assertEqual(<<"The text.">>, maps:get(<<"text">>, P)),
    [A1, A2] = maps:get(<<"attachments">>, P),
    ?assertMatch(#{<<"index">> := 1, <<"name">> := <<"отчет.pdf"/utf8>>, <<"type">> := <<"application/pdf">>}, A1),
    ?assertEqual(Pdf, maps:get(data, A1)),
    %% a name never leads out of the folder it is kept in
    ?assertMatch(#{<<"index">> := 2, <<"name">> := <<"x.csv">>}, A2),
    ?assertEqual(<<"1,2">>, maps:get(data, A2)).

html_only_test() ->
    Raw = <<"Content-Type: text/html; charset=utf-8\r\n\r\n<html><head><style>p{}</style></head>"
            "<body><p>Hello&nbsp;<b>there</b></p><script>x()</script><div>Second &amp; last</div></body></html>">>,
    ?assertEqual(<<"Hello there\nSecond & last">>, maps:get(<<"text">>, mail_mime:parse(Raw))).

build_and_read_back_test() ->
    {Msg, Id} = mail_mime:build(#{from => <<"\"Agent\" <agent@example.com>">>, to => [<<"ivan@example.bg">>],
                                  cc => [<<"lead@example.com">>], subject => <<"Отговор: поръчка 42"/utf8>>,
                                  text => <<"Ред 1\nРед 2"/utf8>>, in_reply_to => <<"<m1@example.bg>">>,
                                  references => <<"<m0@example.bg> <m1@example.bg>">>,
                                  attachments => [{<<"доклад.pdf"/utf8>>, <<"application/pdf">>, <<1, 2, 3, 0, 255>>}]}),
    ?assertMatch(<<"<", _/binary>>, Id),
    %% one ">" and the sender's own domain, though From has a name (a live mail had "@example.com>>")
    ?assertMatch({match, _}, re:run(Id, <<"^<[0-9a-f]{24}@example\\.com>$">>)),
    %% headers are ASCII only, lines CRLF
    [Head, _] = binary:split(Msg, <<"\r\n\r\n">>),
    ?assert(lists:all(fun(C) -> C < 128 end, binary_to_list(Head))),
    P = mail_mime:parse(Msg),
    ?assertEqual(<<"Отговор: поръчка 42"/utf8>>, maps:get(<<"subject">>, P)),
    ?assertEqual(<<"Ред 1\r\nРед 2"/utf8>>, maps:get(<<"text">>, P)),
    ?assertEqual(<<"<m1@example.bg>">>, maps:get(<<"in_reply_to">>, P)),
    ?assertEqual(Id, maps:get(<<"message_id">>, P)),
    [A] = maps:get(<<"attachments">>, P),
    ?assertEqual(<<"доклад.pdf"/utf8>>, maps:get(<<"name">>, A)),
    ?assertEqual(<<1, 2, 3, 0, 255>>, maps:get(data, A)).

addresses_test() ->
    ?assertEqual([#{<<"name">> => <<"Doe, John">>, <<"address">> => <<"john@x.org">>},
                  #{<<"name">> => <<>>, <<"address">> => <<"ann@y.org">>}],
                 mail_mime:addresses(<<"\"Doe, John\" <john@x.org>, ann@y.org">>)),
    ?assert(mail_mime:valid_address(<<"a.b+c@ex-ample.com">>)),
    [?assertNot(mail_mime:valid_address(A)) || A <- [<<"a@b\r\nBcc: x@y">>, <<"no-at">>, <<"a@-x">>, 42]].

%% -- IMAP's forms --------------------------------------------------------------------------

imap_parse_test() ->
    R = <<"* 3 FETCH (UID 17 FLAGS (\\Seen $Junk) INTERNALDATE \"24-Dec-2026 10:00:00 +0000\" "
          "BODY[HEADER.FIELDS (FROM SUBJECT)] {9}\r\nab\r\n(c)\"d RFC822.SIZE NIL)\r\n">>,
    ?assertEqual([<<"*">>, <<"3">>, <<"FETCH">>,
                  [<<"UID">>, <<"17">>, <<"FLAGS">>, [<<"\\Seen">>, <<"$Junk">>], <<"INTERNALDATE">>,
                   <<"24-Dec-2026 10:00:00 +0000">>, <<"BODY[HEADER.FIELDS (FROM SUBJECT)]">>, <<"ab\r\n(c)\"d">>,
                   <<"RFC822.SIZE">>, nil]],
                 mail_imap:parse(R)).

imap_astring_test() ->
    ?assertEqual(<<"\"a \\\"b\\\" \\\\c\"">>, iolist_to_binary(mail_imap:astring(<<"a \"b\" \\c">>))),
    ?assertEqual({literal, <<"пароль"/utf8>>}, mail_imap:astring(<<"пароль"/utf8>>)),
    ?assertEqual({literal, <<"a\r\nb">>}, mail_imap:astring(<<"a\r\nb">>)).

mutf7_test() ->
    [?assertEqual(N, mail_imap:mutf7_decode(mail_imap:mutf7_encode(N)))
     || N <- [<<"INBOX">>, <<"Отправени"/utf8>>, <<"R&D">>, <<"Archive/2026 Отчети"/utf8>>, <<"日本語"/utf8>>]],
    %% RFC 3501's own examples
    ?assertEqual(<<"~peter/mail/&U,BTFw-/&ZeVnLIqe-">>, mail_imap:mutf7_encode(<<"~peter/mail/台北/日本語"/utf8>>)),
    ?assertEqual(<<"R&-D">>, mail_imap:mutf7_encode(<<"R&D">>)).
