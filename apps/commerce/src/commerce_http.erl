%% commerce_http.erl — the HTTP the protocols' clients use (httpc), and the
%% request shape their servers take: #{method, path, headers, body}, header
%% names in lowercase, as eSE's transports hand them over.
-module(commerce_http).
-export([request/5, call/5, header/2, json_body/1]).

%% JSON in and out: {ok, Map} on 2xx, {error, {http, Status, Map | Body}} otherwise.
-spec request(get | post | put | patch | delete, string(), [{string(), string()}], none | {json, term()}, timeout()) ->
    {ok, map()} | {error, term()}.
request(Method, Url, Headers, Body, Timeout) ->
    case call(Method, Url, Headers, Body, Timeout) of
        {ok, S, _, B} when S >= 200, S < 300 -> {ok, json_body(B)};
        {ok, S, _, B} -> {error, {http, S, json_body(B)}};
        E -> E
    end.

%% The whole answer: {ok, Status, Headers (lowercase names, binaries), Body}.
-spec call(atom(), string(), [{string(), string()}], none | {json, term()} | {binary(), binary()}, timeout()) ->
    {ok, integer(), #{binary() => binary()}, binary()} | {error, term()}.
call(Method, Url, Headers, Body, Timeout) ->
    _ = case Url of "https" ++ _ -> application:ensure_all_started(ssl); _ -> ok end,
    Profile = profile(),
    Req = case Body of
        none -> {Url, Headers};
        {json, J} -> {Url, Headers, "application/json", iolist_to_binary(json:encode(J))};
        {CT, Bin} -> {Url, Headers, binary_to_list(CT), Bin}
    end,
    case httpc:request(Method, Req, [{timeout, Timeout}, {connect_timeout, 5000}, {autoredirect, false}],
                       [{body_format, binary}], Profile) of
        {ok, {{_, S, _}, H, B}} ->
            {ok, S, maps:from_list([{string:lowercase(list_to_binary(K)), list_to_binary(V)} || {K, V} <- H]), B};
        {error, Why} -> {error, {unreachable, Why}}
    end.

%% Its own httpc profile, with no request queued behind another on a kept-alive
%% connection: a seller answering a buyer may call its signer on the same
%% host and port, and that call must not wait for the answer it is part of.
profile() ->
    _ = application:ensure_all_started(inets),
    %% started again if inets was (its options with it)
    case inets:start(httpc, [{profile, commerce}]) of
        {ok, _} -> ok = httpc:set_options([{max_keep_alive_length, 0}, {max_sessions, 64}, {max_pipeline_length, 0}], commerce);
        {error, {already_started, _}} -> ok
    end,
    commerce.

%% A header of a request map (#{headers := #{lowercase name => value}}), case-insensitively.
-spec header(binary(), map()) -> binary() | undefined.
header(Name, #{headers := H}) ->
    maps:get(string:lowercase(Name), H,
             case [V || {K, V} <- maps:to_list(H), string:lowercase(K) =:= string:lowercase(Name)] of
                 [V | _] -> V;
                 [] -> undefined
             end);
header(_, _) -> undefined.

-spec json_body(binary() | map()) -> map() | binary().
json_body(M) when is_map(M) -> M;
json_body(<<>>) -> #{};
json_body(B) -> try json:decode(B) catch _:_ -> B end.
