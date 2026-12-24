%% brief_handler.erl — an instance's morning brief, for its people (eagent_brief):
%%
%%   GET  /api/profiles/:id/brief            its settings and the latest brief sent
%%   GET  /api/profiles/:id/brief/preview    the brief as it is now (nothing sent)
%%   POST /api/profiles/:id/brief/send       made and sent now
%%
%% A client token reaches its own instances only (nova_auth); when and to whom is the
%% operator's (the profile's `brief`).
-module(brief_handler).
-export([init/2]).

init(Req0, State) ->
    Id = cowboy_req:binding(id, Req0),
    {Status, Body} = handle(cowboy_req:method(Req0), cowboy_req:binding(op, Req0), Id),
    {ok, cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Body), Req0), State}.

handle(<<"GET">>, undefined, Id) -> reply(eagent_brief:overview(Id));
handle(<<"GET">>, <<"preview">>, Id) -> reply(eagent_brief:build(Id));
handle(<<"POST">>, <<"send">>, Id) -> reply(eagent_brief:send(Id));
handle(_, _, _) -> {405, #{<<"error">> => <<"method not allowed">>}}.

reply({ok, M}) -> {200, M};
reply({error, <<"no such instance">> = W}) -> {404, #{<<"error">> => W}};
reply({error, W}) -> {400, #{<<"error">> => W}}.
