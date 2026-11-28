%% learning_handler.erl
%%
%% GET  /api/learning   → agentlearn status for profile chats
%% POST /api/learning   → run a learn cycle now
%% GET  /api/learning/report?window=7d|24h|30d&instance=
%%                       → does eagent learn on real traffic (eagent_learning_report)
%%
%% Only when agentlearn runs in this node (run.sh); 503 otherwise.
%% No compile-time dependency on learn: the runner returns plain maps.
-module(learning_handler).
-export([init/2]).

init(Req0, report) ->
    Req = case cowboy_req:method(Req0) of
        <<"GET">> ->
            Qs = cowboy_req:parse_qs(Req0),
            case window(proplists:get_value(<<"window">>, Qs, <<"7d">>)) of
                error -> reply(400, #{error => <<"window: 24h, 7d or 30d">>}, Req0);
                W ->
                    Inst = case proplists:get_value(<<"instance">>, Qs) of
                        I when is_binary(I), I =/= <<>> -> I;
                        _ -> all
                    end,
                    reply(200, eagent_learning_report:report(#{window_ms => W, instance => Inst}), Req0)
            end;
        _ -> reply(405, #{error => <<"method not allowed">>}, Req0)
    end,
    {ok, Req, report};
init(Req0, State) ->
    Req = case eagent_chat:learning() of
        true ->
            case cowboy_req:method(Req0) of
                <<"GET">>  -> reply(200, learn_profile_runner:status_map(), Req0);
                <<"POST">> -> reply(200, learn_profile_runner:learn_map(), Req0);
                _          -> reply(405, #{error => <<"method not allowed">>}, Req0)
            end;
        false ->
            reply(503, #{error => <<"learn is not running in this node">>,
                         hint => <<"start with run.sh">>}, Req0)
    end,
    {ok, Req, State}.

window(<<"24h">>) -> 86_400_000;
window(<<"7d">>) -> 7 * 86_400_000;
window(<<"30d">>) -> 30 * 86_400_000;
window(_) -> error.

reply(Status, Body, Req) ->
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Body), Req).
