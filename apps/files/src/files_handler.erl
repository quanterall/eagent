%% files_handler.erl — an instance's local files, for its people (eagent_files):
%%
%%   GET  /api/profiles/:id/files                     roots, destinations, archives, sends
%%   GET  /api/profiles/:id/files/list?path=&sort=    a directory, sorted (name | size | mtime | type)
%%   POST /api/profiles/:id/files/plan     {"path", "by" | "rules"}   what organizing would move
%%   POST /api/profiles/:id/files/organize {"path", "by" | "rules"}   organized now
%%   POST /api/profiles/:id/files/archives {"paths", "name"?, "format"?}
%%   POST /api/profiles/:id/files/send     {"archive", "destination"}  in the background
%%
%% A person acts at once (an instance's tools wait for its owner). A client
%% token reaches its own instances only (nova_auth); where files may be is the
%% operator's (the profile's `files`).
-module(files_handler).
-export([init/2]).

init(Req0, State) ->
    Id = cowboy_req:binding(id, Req0),
    {Status, Body, Req} =
        try handle(cowboy_req:method(Req0), cowboy_req:binding(op, Req0), Id, Req0)
        catch throw:{bad, Why, R} -> {400, #{<<"error">> => Why}, R}
        end,
    {ok, cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Body), Req), State}.

handle(<<"GET">>, undefined, Id, Req) -> reply(eagent_files:overview(Id), Req);
handle(<<"GET">>, <<"list">>, Id, Req) ->
    Qs = maps:from_list(cowboy_req:parse_qs(Req)),
    Sort = case maps:get(<<"sort">>, Qs, <<"name">>) of
        S when S =:= <<"size">>; S =:= <<"mtime">>; S =:= <<"type">> -> binary_to_atom(S);
        _ -> name
    end,
    reply(eagent_files:list(Id, maps:get(<<"path">>, Qs, <<>>), #{sort => Sort, limit => 5000}), Req);
handle(<<"POST">>, Op, Id, Req0) when Op =:= <<"plan">>; Op =:= <<"organize">> ->
    {B, Req} = body(Req0),
    Spec = case B of
        #{<<"rules">> := Rs} when is_list(Rs) -> #{rules => Rs};
        #{<<"by">> := By} when By =:= <<"type">>; By =:= <<"extension">>; By =:= <<"date">> -> #{by => binary_to_atom(By)};
        _ -> throw({bad, <<"by (type, extension or date) or rules is needed">>, Req})
    end,
    case eagent_files:plan(Id, maps:get(<<"path">>, B, <<>>), Spec) of
        {ok, Plan} when Op =:= <<"plan">> -> {200, Plan, Req};
        {ok, #{<<"moves">> := Moves}} -> reply(eagent_files:organize(Id, Moves, maps:get(<<"by">>, B, <<"rules">>)), Req);
        E -> reply(E, Req)
    end;
handle(<<"POST">>, <<"archives">>, Id, Req0) ->
    {B, Req} = body(Req0),
    reply(eagent_files:archive(Id, #{paths => maps:get(<<"paths">>, B, []), name => maps:get(<<"name">>, B, undefined),
                                     format => maps:get(<<"format">>, B, <<"tar.gz">>)}), Req, 201);
handle(<<"POST">>, <<"send">>, Id, Req0) ->
    {B, Req} = body(Req0),
    case B of
        #{<<"archive">> := A, <<"destination">> := D} when is_binary(A), is_binary(D) ->
            reply(eagent_files:send(Id, A, D), Req, 202);
        _ -> {400, #{<<"error">> => <<"{\"archive\", \"destination\"} is needed">>}, Req}
    end;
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
