%% learn_mem0_cfg.erl
%%
%% Configuration for the mem0 memory layer.
%% Reads from OS env, falling back to application env and defaults.
%%
%% Priority: persistent_term (set by engine) > OS env > app env > defaults
%%
%% Self-hosted mem0 defaults to http://localhost:8888 (not 8080: eagent
%% serves its API there, and 8000 is the usual vLLM port)
%% Cloud mem0:  https://api.mem0.ai  (set MEM0_API_KEY)

-module(learn_mem0_cfg).

-export([set/1, base_url/0, api_key/0, user_id/0, agent_id/0, get_all/0]).

-define(KEY, learn_mem0_cfg).

-spec set(map()) -> ok.
set(Cfg) ->
    persistent_term:put(?KEY, maps:merge(from_env(), Cfg)),
    ok.

-spec base_url() -> binary().
base_url()  -> maps:get(base_url,  get_all()).

-spec api_key() -> binary().
api_key()   -> maps:get(api_key,   get_all()).

-spec user_id() -> binary().
user_id()   -> maps:get(user_id,   get_all()).

-spec agent_id() -> binary().
agent_id()  -> maps:get(agent_id,  get_all()).

-spec get_all() -> map().
get_all() ->
    try persistent_term:get(?KEY)
    catch error:badarg -> from_env()
    end.

from_env() ->
    E = fun(Key, Default) ->
        case os:getenv(Key) of
            V when V =/= false, V =/= "" -> list_to_binary(V);
            _                            -> Default
        end
    end,
    App = fun(Key, Default) ->
        application:get_env(learn, Key, Default)
    end,
    #{
        base_url => E("MEM0_BASE_URL",  to_bin(App(mem0_base_url,  "http://localhost:8888"))),
        api_key  => E("MEM0_API_KEY",   to_bin(App(mem0_api_key,   ""))),
        user_id  => E("MEM0_USER_ID",   to_bin(App(mem0_user_id,   "agentlearn"))),
        agent_id => E("MEM0_AGENT_ID",  to_bin(App(mem0_agent_id,  "knowledge")))
    }.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L)   -> list_to_binary(L);
to_bin(A) when is_atom(A)   -> atom_to_binary(A, utf8).
