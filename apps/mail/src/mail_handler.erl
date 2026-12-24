%% mail_handler.erl — an instance's mailbox, for its people (eagent_mail):
%%
%%   GET  /api/profiles/:id/mail                      address, folders, watch, mail sent
%%   GET  /api/profiles/:id/mail/folders
%%   GET  /api/profiles/:id/mail/messages?folder=&unseen=&limit=&from=&to=&subject=&text=&since=&before=
%%   GET  /api/profiles/:id/mail/message?uid=&folder=
%%   POST /api/profiles/:id/mail/mark        {"uids", "folder"?, "seen"?, "flagged"?}
%%   POST /api/profiles/:id/mail/move        {"uids", "folder"?, "to"}
%%   POST /api/profiles/:id/mail/attachments {"uid", "folder"?, "to"?, "indexes"?}
%%   POST /api/profiles/:id/mail/send        {"to", "cc"?, "subject", "text", "attach"?, "reply_to"?}
%%   POST /api/profiles/:id/mail/check       the watched folder looked at now
%%
%% A person acts at once (an instance's mail waits for its owner). A client token
%% reaches its own instances only (nova_auth); the servers are the operator's (the
%% profile's `mail`).
-module(mail_handler).
-export([init/2]).

init(Req0, State) ->
    Id = cowboy_req:binding(id, Req0),
    {Status, Body, Req} =
        try handle(cowboy_req:method(Req0), cowboy_req:binding(op, Req0), Id, Req0)
        catch throw:{bad, Why, R} -> {400, #{<<"error">> => Why}, R}
        end,
    {ok, cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Body), Req), State}.

handle(<<"GET">>, undefined, Id, Req) -> reply(eagent_mail:overview(Id), Req);
handle(<<"GET">>, <<"folders">>, Id, Req) -> reply(eagent_mail:op(mail_folders, #{}, Id), Req);
handle(<<"GET">>, <<"messages">>, Id, Req) ->
    Qs = maps:from_list(cowboy_req:parse_qs(Req)),
    A = maps:map(fun(K, V) when K =:= <<"unseen">>; K =:= <<"flagged">> -> V =:= <<"true">>; (_, V) -> V end,
                 maps:with([<<"folder">>, <<"unseen">>, <<"flagged">>, <<"limit">>, <<"from">>, <<"to">>, <<"subject">>,
                            <<"text">>, <<"since">>, <<"before">>], Qs)),
    reply(eagent_mail:op(mail_search, A, Id), Req);
handle(<<"GET">>, <<"message">>, Id, Req) ->
    Qs = maps:from_list(cowboy_req:parse_qs(Req)),
    reply(eagent_mail:op(mail_read, maps:with([<<"uid">>, <<"folder">>], Qs), Id), Req);
handle(<<"POST">>, Op, Id, Req0) when Op =:= <<"mark">>; Op =:= <<"move">>; Op =:= <<"attachments">>; Op =:= <<"send">> ->
    {B, Req} = body(Req0),
    Tool = case Op of
        <<"mark">> -> mail_mark;
        <<"move">> -> mail_move;
        <<"attachments">> -> mail_save_attachments;
        <<"send">> -> mail_send
    end,
    reply(eagent_mail:op(Tool, B, Id), Req, case Op of <<"send">> -> 201; _ -> 200 end);
handle(<<"POST">>, <<"check">>, Id, Req) -> reply(eagent_mail:poll(Id), Req);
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
