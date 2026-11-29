%% averato_handler.erl — an instance as a chat in the Averato Messenger: the
%% provider API the messenger calls from the owner's phone (eagent_averato
%% keeps the keys and conversations).
%%
%%   GET  /averato-agent/v1/agents/:agent             the agent (the key checked)
%%   POST /averato-agent/v1/agents/:agent/messages    a message for the agent
%%   GET  /averato-agent/v1/agents/:agent/messages?conversation=&cursor=
%%                                                     the replies after cursor
%%   OPTIONS on each                                   the browser's preflight
%%
%% :agent is the instance id. The messenger runs in the browser, so every
%% answer carries CORS headers for its origins (EAGENT_AVERATO_ORIGINS, space
%% separated; default https://averato.com https://test-city.averato.com).
%% Authorization: Bearer <a key of this instance> (made by its owner:
%% /api/v1/instances/:id/averato-keys); no other eagent token works here,
%% and these paths need no other (nova_auth lets them through).
%%
%% A message runs as an eagent job of the instance, in a conversation of its
%% own; an answer ready within ?WAIT_MS comes back at once, a later one
%% through the polling GET. A message id seen before is not run again.
%%
%% And for the instance's owner (nova_auth applies):
%%   GET    /api/v1/instances/:id/averato-keys          its keys (never the keys themselves)
%%   POST   /api/v1/instances/:id/averato-keys          a new key: {"person"?, "notify"?}; shown once;
%%                                                       or with {"pairing_code": "AV2-..."}: paired with
%%                                                       the phone that showed it (protocol version 2)
%%   GET    /api/v1/averato/pairings                     the pairings with their secrets, for the
%%                                                       companion (tools/peer); the operator's only
%%   DELETE /api/v1/instances/:id/averato-keys/:key_id  revoke it, its conversations with it
-module(averato_handler).
-export([init/2]).
-export([origins/0]).   %% for tests

-define(WAIT_MS, 20_000).
-define(MAX_TEXT, 8000).
-define(MAX_BODY, 64_000).
-define(POSTS_PER_MIN, 30).
-define(GETS_PER_MIN, 120).
-define(RATE, averato_rate).

init(Req0, pairings) ->
    Req = case cowboy_req:method(Req0) of
        <<"GET">> ->
            Here = eagent_averato:pairings(),
            There = lists:append([L || {_, L} <- catch_list(fun() -> eagent_cluster:on_peers(eagent_averato, pairings, []) end),
                                       is_list(L)]),
            json(200, #{pairings => Here ++ There}, Req0);
        _ -> json(405, #{error => <<"method not allowed">>}, Req0)
    end,
    {ok, Req, pairings};
init(Req0, keys) ->
    Id = cowboy_req:binding(id, Req0),
    Req = case {cowboy_req:method(Req0), cowboy_req:binding(key, Req0)} of
        {<<"GET">>, undefined} -> json(200, #{keys => eagent_averato:keys(Id)}, Req0);
        {<<"POST">>, undefined} -> create_key(Id, Req0);
        {<<"DELETE">>, Key} when is_binary(Key) ->
            case eagent_averato:revoke_key(Id, Key) of
                ok -> json(200, #{revoked => Key}, Req0);
                {error, not_found} -> json(404, #{error => <<"no such key for this instance">>}, Req0)
            end;
        _ -> json(405, #{error => <<"method not allowed">>}, Req0)
    end,
    {ok, Req, keys};
init(Req0, State) ->
    Cors = cors(Req0),
    Req = case cowboy_req:method(Req0) of
        <<"OPTIONS">> -> cowboy_req:reply(204, Cors, Req0);
        M -> serve(M, State, Cors, Req0)
    end,
    {ok, Req, State}.

%% -- the messenger's API -----------------------------------------------------------

serve(M, What, Cors, Req0) ->
    Agent = cowboy_req:binding(agent, Req0),
    case key(Agent, Req0) of
        error ->
            err(401, <<"wrong_key">>, <<"The access key is not right.">>, Cors, Req0);
        {ok, #{id := KeyId} = Key} ->
            case limited(KeyId, M) of
                true -> err(429, <<"slow_down">>, <<"Too many requests; try again in a minute.">>, Cors, Req0);
                false ->
                    case catch device_profiles:get_profile(Agent) of
                        {ok, P} -> serve(M, What, Key, P, Cors, Req0);
                        _ -> err(404, <<"no_such_agent">>, <<"There is no agent with that name here.">>, Cors, Req0)
                    end
            end
    end.

serve(<<"GET">>, agent, _Key, P, Cors, Req) ->
    json(200, #{name => maps:get(<<"id">>, P), title => maps:get(<<"name">>, P, maps:get(<<"id">>, P)),
                description => description(P), provider => <<"eagent">>}, Cors, Req);
serve(<<"GET">>, messages, #{id := KeyId}, _P, Cors, Req) ->
    Qs = cowboy_req:parse_qs(Req),
    case proplists:get_value(<<"conversation">>, Qs) of
        Conv when is_binary(Conv), Conv =/= <<>> ->
            {Rs, Cur} = eagent_averato:replies(KeyId, Conv, cursor(proplists:get_value(<<"cursor">>, Qs)), 100),
            json(200, #{replies => Rs, cursor => integer_to_binary(Cur)}, Cors, Req);
        _ -> err(400, <<"bad_message">>, <<"Which conversation?">>, Cors, Req)
    end;
serve(<<"POST">>, messages, Key, P, Cors, Req0) ->
    case read_body(Req0) of
        {too_large, Req} -> err(413, <<"too_long">>, <<"The message is too long.">>, Cors, Req);
        {ok, Body, Req} ->
            case catch jsx:decode(Body, [return_maps]) of
                #{<<"conversation">> := Conv, <<"message">> := #{<<"id">> := MsgId, <<"text">> := Text}}
                  when is_binary(Conv), Conv =/= <<>>, byte_size(Conv) =< 128,
                       is_binary(MsgId), MsgId =/= <<>>, byte_size(MsgId) =< 128, is_binary(Text) ->
                    case string:length(Text) > ?MAX_TEXT of
                        true -> err(413, <<"too_long">>, <<"The message is too long (at most 8000 characters).">>, Cors, Req);
                        false -> message(Key, P, Conv, MsgId, Text, Cors, Req)
                    end;
                _ -> err(400, <<"bad_message">>, <<"The message could not be read.">>, Cors, Req)
            end
    end;
serve(_, _, _, _, Cors, Req) ->
    err(405, <<"method_not_allowed">>, <<"Not here.">>, Cors, Req).

%% A message from the phone: run once, answered now if quick, else later.
message(#{id := KeyId} = Key, #{<<"id">> := I}, Conv, MsgId, Text, Cors, Req) ->
    case eagent_averato:seen(KeyId, Conv, MsgId) of
        seen -> json(200, #{replies => []}, Cors, Req);
        new ->
            Before = eagent_averato:last_seq(KeyId, Conv),
            Person = maps:get(person, Key, <<"owner">>),
            Opts = #{conversation => <<"averato:", KeyId/binary, ":", Conv/binary>>,
                     requester => <<"averato:", Person/binary>>},
            Run = fun() ->
                      R = (catch eagent_chat:chat(I, Text, Opts)),
                      _ = eagent_averato:add_reply(KeyId, Conv, answer(R)),
                      R
                  end,
            case eagent_jobs:start(I, <<"averato:", KeyId/binary>>, Run,
                                   #{requester => Opts, averato => #{conversation => Conv}}) of
                {ok, Job} ->
                    _ = wait(I, <<"averato:", KeyId/binary>>, Job, ?WAIT_MS div 50),
                    {Rs, Cur} = eagent_averato:replies(KeyId, Conv, Before, 100),
                    json(200, #{replies => Rs, cursor => integer_to_binary(Cur)}, Cors, Req);
                {error, busy} ->
                    err(429, <<"slow_down">>, <<"The agent is busy; try again in a minute.">>, Cors, Req)
            end
    end.

answer({ok, #{reply := R}}) when is_binary(R) -> R;
answer({ok, R}) when is_binary(R) -> R;
answer(Other) ->
    logger:notice("[averato] a message was not answered: ~0p", [Other]),
    <<"Sorry, I couldn't answer that just now. Please try again.">>.

wait(_, _, _, 0) -> timeout;
wait(I, Owner, Job, N) ->
    case eagent_jobs:get(I, Owner, Job) of
        {ok, #{status := running}} -> timer:sleep(50), wait(I, Owner, Job, N - 1);
        _ -> done
    end.

%% The key, if it is one of Agent's.
key(Agent, Req) when is_binary(Agent) ->
    case cowboy_req:header(<<"authorization">>, Req) of
        <<"Bearer ", K/binary>> -> eagent_averato:check_key(Agent, string:trim(K));
        _ -> error
    end;
key(_, _) -> error.

%% A request count per key and minute: POSTs and polls apart.
limited(KeyId, Method) ->
    Max = case Method of <<"POST">> -> ?POSTS_PER_MIN; _ -> ?GETS_PER_MIN end,
    Minute = erlang:system_time(second) div 60,
    K = {KeyId, Method, Minute},
    N = ets:update_counter(?RATE, K, 1, {K, 0}),      %% the table is eagent_averato's
    case N rem 50 of 1 -> prune_rate(Minute); _ -> ok end,
    N > Max.

prune_rate(Minute) ->
    ets:select_delete(?RATE, [{{{'_', '_', '$1'}, '_'}, [{'<', '$1', Minute}], [true]}]).

cursor(undefined) -> undefined;
cursor(<<"r-", N/binary>>) -> cursor(N);
cursor(B) -> try binary_to_integer(B) catch _:_ -> undefined end.

description(P) ->
    case maps:get(<<"description">>, P, undefined) of
        D when is_binary(D), D =/= <<>> -> D;
        _ -> iolist_to_binary(["The owner agent of ", maps:get(<<"name">>, P, maps:get(<<"id">>, P)), "."])
    end.

%% -- the owner's keys --------------------------------------------------------------------

create_key(Id, Req0) ->
    case catch device_profiles:get_profile(Id) of
        {ok, _} ->
            {In, Req} = case read_body(Req0) of
                {ok, B, R} when B =/= <<>> -> {case catch jsx:decode(B, [return_maps]) of M when is_map(M) -> M; _ -> #{} end, R};
                {_, _, R} -> {#{}, R};
                {too_large, R} -> {#{}, R}
            end,
            Person = case maps:get(<<"person">>, In, undefined) of
                P when is_binary(P), P =/= <<>>, byte_size(P) =< 64 -> P;
                _ -> default_person(Req)
            end,
            Notify = maps:get(<<"notify">>, In, true) =/= false,
            case maps:get(<<"pairing_code">>, In, undefined) of
                undefined -> new_key(Id, Person, Notify, Req);
                Code -> pair(Id, Code, Person, Notify, Req)
            end;
        _ -> json(404, #{error => <<"no such instance">>}, Req0)
    end.

pair(Id, Code, Person, Notify, Req) ->
    case eagent_averato:pair(Id, Code, Person, Notify) of
        {ok, Info} ->
            json(201, #{paired => Info, agent => Id,
                        note => <<"Paired. The companion (eagent-peer) connects this instance to the phone; "
                                  "it shows in the messenger as online while the companion runs.">>}, Req);
        {error, bad_code} ->
            json(400, #{error => <<"not a pairing code: it looks like AV2-XXXX-XXXX-XXXX-XXXX-XXXX-XXXX-XX">>}, Req)
    end.

new_key(Id, Person, Notify, Req) ->
            {ok, Key, Info} = eagent_averato:create_key(Id, Person, Notify),
            json(201, #{key => Key, key_info => Info, agent => Id, service_address => service_address(Req),
                        note => <<"Enter the service address, the agent name and this key in the Averato Messenger "
                                  "(Chats, AI agent). The key is shown only now.">>}, Req).

default_person(Req) ->
    case nova_auth:person(Req) of
        P when is_binary(P) -> P;
        _ -> <<"owner">>
    end.

%% The address the phone reaches eagent at: EAGENT_AVERATO_URL, else
%% EAGENT_PUBLIC_URL; it must be https for the messenger.
service_address(_Req) ->
    case [V || E <- ["EAGENT_AVERATO_URL", "EAGENT_PUBLIC_URL"], V <- [os:getenv(E)], is_list(V), V =/= ""] of
        [U | _] -> string:trim(list_to_binary(U), trailing, "/");
        [] -> null
    end.

%% -- plumbing ---------------------------------------------------------------------------------

-spec origins() -> [binary()].
origins() ->
    case os:getenv("EAGENT_AVERATO_ORIGINS") of
        V when is_list(V), V =/= "" -> [list_to_binary(O) || O <- string:lexemes(V, " ,")];
        _ -> [<<"https://averato.com">>, <<"https://test-city.averato.com">>]
    end.

cors(Req) ->
    case cowboy_req:header(<<"origin">>, Req) of
        O when is_binary(O) ->
            case lists:member(O, origins()) of
                true -> #{<<"access-control-allow-origin">> => O,
                          <<"access-control-allow-methods">> => <<"GET, POST, OPTIONS">>,
                          <<"access-control-allow-headers">> => <<"Authorization, Content-Type">>,
                          <<"vary">> => <<"Origin">>};
                false -> #{<<"vary">> => <<"Origin">>}
            end;
        _ -> #{}
    end.

read_body(Req0) -> read_body(Req0, <<>>).
read_body(Req0, Acc) ->
    case cowboy_req:read_body(Req0, #{length => ?MAX_BODY}) of
        {ok, B, Req} when byte_size(Acc) + byte_size(B) =< ?MAX_BODY -> {ok, <<Acc/binary, B/binary>>, Req};
        {more, B, Req} when byte_size(Acc) + byte_size(B) =< ?MAX_BODY -> read_body(Req, <<Acc/binary, B/binary>>);
        {_, _, Req} -> {too_large, Req}
    end.

err(Code, E, Msg, Cors, Req) -> json(Code, #{error => E, message => Msg}, Cors, Req).

json(Code, Body, Req) -> json(Code, Body, #{}, Req).
json(Code, Body, Extra, Req) ->
    cowboy_req:reply(Code, Extra#{<<"content-type">> => <<"application/json">>, <<"cache-control">> => <<"no-store">>},
                     jsx:encode(Body), Req).

catch_list(F) -> try F() of L when is_list(L) -> L; _ -> [] catch _:_ -> [] end.
