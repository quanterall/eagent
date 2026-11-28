%% learn_mem0.erl
%%
%% Thin HTTP client for the mem0 REST API.
%% All functions read endpoint config from learn_mem0_cfg at call time.
%%
%% Self-hosted mem0 setup (one command):
%%   pip install mem0ai
%%   mem0 server start
%%   # or with Docker:
%%   mem0 server start --port 8888   (see setup.sh)
%%
%% Then configure your vLLM endpoints in mem0's config.yaml:
%%
%%   llm:
%%     provider: openai
%%     config:
%%       model: meta-llama/Llama-3.1-8B-Instruct
%%       openai_base_url: http://localhost:8000/v1
%%       api_key: none
%%   embedder:
%%     provider: openai
%%     config:
%%       model: text-embedding-3-small
%%       openai_base_url: http://localhost:8001/v1
%%       api_key: none

-module(learn_mem0).

-export([
    add/3,          %% add(Text, Metadata, Infer) -> {ok, MemId} | {error, _}
    search/2,       %% search(Query, Limit)        -> {ok, Results} | {error, _}
    search/3,       %% search(Query, Limit, Filters)
    get/1,          %% get(MemId)                  -> {ok, Memory} | {error, _}
    get_all/0,      %% get_all()                   -> {ok, [Memory]} | {error, _}
    get_all/1,      %% get_all(AgentId)            -> {ok, [Memory]} | {error, _}
    update/2,       %% update(MemId, NewText)      -> ok | {error, _}
    delete/1,       %% delete(MemId)               -> ok | {error, _}
    delete_all/0,   %% delete_all()                -> ok | {error, _}
    health/0        %% health()                    -> ok | {error, _}
]).

-define(TIMEOUT, 30_000).

%% ---------------------------------------------------------------------------
%% add/3 — store a memory with optional LLM extraction
%%
%% Infer=false stores text verbatim (recommended for knowledge items).
%% Infer=true lets mem0's LLM extract the memory (better for conversations).
%% ---------------------------------------------------------------------------

-spec add(binary(), map(), boolean()) -> {ok, binary()} | {error, term()}.
add(Text, Metadata, Infer) ->
    Body = jiffy:encode(#{
        messages  => [#{role => <<"user">>, content => Text}],
        user_id   => learn_mem0_cfg:user_id(),
        agent_id  => learn_mem0_cfg:agent_id(),
        metadata  => Metadata,
        infer     => Infer
    }),
    case post("/v1/memories/", Body) of
        {ok, #{<<"results">> := [#{<<"id">> := Id} | _]}} ->
            {ok, Id};
        {ok, #{<<"results">> := []}} ->
            %% mem0 deduplicated — search for it
            {error, deduplicated};
        {ok, Other} ->
            {error, {unexpected, Other}};
        {error, _} = Err ->
            Err
    end.

%% ---------------------------------------------------------------------------
%% search/2,3 — semantic search
%% ---------------------------------------------------------------------------

-spec search(binary(), pos_integer()) -> {ok, [map()]} | {error, term()}.
search(Query, Limit) ->
    search(Query, Limit, #{}).

-spec search(binary(), pos_integer(), map()) -> {ok, [map()]} | {error, term()}.
search(Query, Limit, Filters) ->
    Body0 = #{
        query    => Query,
        user_id  => learn_mem0_cfg:user_id(),
        agent_id => learn_mem0_cfg:agent_id(),
        limit    => Limit
    },
    Body = case maps:size(Filters) > 0 of
        true  -> Body0#{filters => Filters};
        false -> Body0
    end,
    case post("/v1/memories/search/", jiffy:encode(Body)) of
        {ok, #{<<"results">> := Results}} -> {ok, Results};
        {ok, Other}                       -> {error, {unexpected, Other}};
        {error, _} = Err                  -> Err
    end.

%% ---------------------------------------------------------------------------
%% get/1 — fetch a single memory by id
%% ---------------------------------------------------------------------------

-spec get(binary()) -> {ok, map()} | {error, term()}.
get(MemId) ->
    get_req(<<"/v1/memories/", MemId/binary, "/">>).

%% ---------------------------------------------------------------------------
%% get_all/0,1 — list all memories for the configured user+agent
%% ---------------------------------------------------------------------------

-spec get_all() -> {ok, [map()]} | {error, term()}.
get_all() ->
    get_all(learn_mem0_cfg:agent_id()).

-spec get_all(binary()) -> {ok, [map()]} | {error, term()}.
get_all(AgentId) ->
    UserId  = learn_mem0_cfg:user_id(),
    Path    = <<"/v1/memories/?user_id=", UserId/binary,
                "&agent_id=", AgentId/binary>>,
    case get_req(Path) of
        {ok, #{<<"results">> := Results}} -> {ok, Results};
        {ok, Other}                       -> {error, {unexpected, Other}};
        {error, _} = Err                  -> Err
    end.

%% ---------------------------------------------------------------------------
%% update/2 — replace memory text (metadata unchanged in v1 API)
%% ---------------------------------------------------------------------------

-spec update(binary(), binary()) -> ok | {error, term()}.
update(MemId, NewText) ->
    Body = jiffy:encode(#{data => NewText}),
    case put_req(<<"/v1/memories/", MemId/binary, "/">>, Body) of
        {ok, _} -> ok;
        Err     -> Err
    end.

%% ---------------------------------------------------------------------------
%% delete/1 and delete_all/0
%% ---------------------------------------------------------------------------

-spec delete(binary()) -> ok | {error, term()}.
delete(MemId) ->
    case delete_req(<<"/v1/memories/", MemId/binary, "/">>) of
        {ok, _} -> ok;
        Err     -> Err
    end.

-spec delete_all() -> ok | {error, term()}.
delete_all() ->
    UserId = learn_mem0_cfg:user_id(),
    case delete_req(<<"/v1/memories/?user_id=", UserId/binary>>) of
        {ok, _} -> ok;
        Err     -> Err
    end.

%% ---------------------------------------------------------------------------
%% health/0 — check if mem0 server is reachable
%% ---------------------------------------------------------------------------

-spec health() -> ok | {error, term()}.
health() ->
    case get_req(<<"/health">>) of
        {ok, _} -> ok;
        Err     -> Err
    end.

%% ===========================================================================
%% Internal HTTP helpers
%% ===========================================================================

post(Path, Body) ->
    url_call(post, Path, Body).

put_req(Path, Body) ->
    url_call(put, Path, Body).

get_req(Path) ->
    Url     = url(Path),
    Headers = headers(),
    case guarded(Url, fun() -> hackney:get(Url, Headers, <<>>,
                                           [with_body, {recv_timeout, ?TIMEOUT}]) end) of
        {ok, 200, _, RespBody} -> parse(RespBody);
        {ok, Code, _, Body}    -> {error, {http, Code, Body}};
        {error, _} = Err       -> Err
    end.

delete_req(Path) ->
    Url = url(Path),
    case guarded(Url, fun() -> hackney:delete(Url, headers(), <<>>,
                                              [with_body, {recv_timeout, ?TIMEOUT}]) end) of
        {ok, 200, _, RespBody} -> parse(RespBody);
        {ok, Code, _, Body}    -> {error, {http, Code, Body}};
        {error, _} = Err       -> Err
    end.

url_call(Method, Path, Body) ->
    Url     = url(Path),
    Headers = [{<<"Content-Type">>, <<"application/json">>} | headers()],
    Fn      = case Method of post -> fun hackney:post/4; put -> fun hackney:put/4 end,
    case guarded(Url, fun() -> Fn(Url, Headers, Body, [with_body, {recv_timeout, ?TIMEOUT}]) end) of
        {ok, Code, _, RespBody} when Code =:= 200; Code =:= 201 ->
            parse(RespBody);
        {ok, Code, _, RespBody} ->
            {error, {http, Code, RespBody}};
        {error, _} = Err ->
            Err
    end.

%% Local-only mode (the agents app's outbound_policy, when in the same node)
guarded(Url, Request) ->
    case learn_utils:check_outbound(Url) of
        ok -> Request();
        {error, _} = Blocked -> Blocked
    end.

url(Path) ->
    Base = learn_mem0_cfg:base_url(),
    binary_to_list(<<Base/binary, Path/binary>>).

headers() ->
    case learn_mem0_cfg:api_key() of
        K when K =:= <<>>; K =:= <<"none">> -> [];
        K -> [{<<"Authorization">>, <<"Token ", K/binary>>}]
    end.

parse(Body) ->
    try {ok, jiffy:decode(Body, [return_maps])}
    catch _:_ -> {error, {json_parse_failed, Body}}
    end.
