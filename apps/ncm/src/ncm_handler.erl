%% ncm_handler.erl — NCM (apps/ncm), local coarse-to-fine text generators
%%
%% GET  /api/ncm                  the worker (running, loaded models, device)
%%                                and the tasks
%% POST /api/ncm/:task            {"inputs": [text, ...]} or {"input": text},
%%                                "levels"?: true for each level's text, coarse
%%                                to fine. The first call of a task loads its
%%                                model (downloaded once: minutes).
%% POST /api/ncm/:task/load       load a task's model ahead of use
-module(ncm_handler).
-export([init/2]).

-define(MAX_BODY, 300 * 1024).

init(Req0, State) ->
    Req = handle(cowboy_req:method(Req0), cowboy_req:binding(task, Req0),
                 cowboy_req:binding(action, Req0), Req0),
    {ok, Req, State}.

handle(<<"GET">>, undefined, undefined, Req) ->
    reply(200, ncm:status(), Req);
handle(<<"POST">>, Task, undefined, Req0) when is_binary(Task) ->
    case body(Req0) of
        {ok, In, Req1} ->
            Inputs = case In of
                #{<<"inputs">> := L} when is_list(L) -> L;
                #{<<"input">> := I} when is_binary(I) -> [I];
                _ -> []
            end,
            T0 = erlang:monotonic_time(millisecond),
            case ncm:generate(Task, Inputs, #{levels => maps:get(<<"levels">>, In, false) =:= true}) of
                {ok, R} -> reply(200, R#{task => Task, wall_ms => erlang:monotonic_time(millisecond) - T0}, Req1);
                {error, E} -> error_reply(E, Req1)
            end;
        {error, Req1} ->
            reply(400, #{error => <<"expected a JSON object of at most 300 KB">>}, Req1)
    end;
handle(<<"POST">>, Task, <<"load">>, Req) ->
    case ncm:load(Task) of
        {ok, R} -> reply(200, R#{task => Task}, Req);
        {error, E} -> error_reply(E, Req)
    end;
handle(_, _, _, Req) ->
    reply(405, #{error => <<"method not allowed">>}, Req).

error_reply({unknown_task, T}, Req) -> reply(404, #{error => <<"unknown task">>, task => T}, Req);
error_reply({bad_inputs, Why}, Req) -> reply(400, #{error => Why}, Req);
error_reply({no_python, P}, Req) -> reply(503, #{error => <<"the NCM worker's Python is not installed">>, python => P}, Req);
error_reply(timeout, Req) -> reply(504, #{error => <<"the model did not answer in time">>}, Req);
error_reply({worker_exited, 137}, Req) ->
    reply(503, #{error => <<"the NCM worker was killed, most likely out of memory (one model needs about 2.7 GB; see EAGENT_MEM_LIMIT)">>}, Req);
error_reply(E, Req) ->
    reply(502, #{error => secret_redact:redact(io_lib:format("~0p", [E]))}, Req).

body(Req0) ->
    case cowboy_req:read_body(Req0, #{length => ?MAX_BODY}) of
        {ok, Body, R} ->
            case catch jsx:decode(Body, [return_maps]) of
                #{} = M -> {ok, M, R};
                _ -> {error, R}
            end;
        {more, _, R} -> {error, R}
    end.

reply(Status, Body, Req) ->
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>,
                               <<"cache-control">> => <<"no-store">>}, jsx:encode(Body), Req).
