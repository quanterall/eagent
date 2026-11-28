%% learn_mem0_injector.erl
%%
%% Knowledge injector that uses mem0's built-in semantic search.
%% Replaces learn_vkb_injector / learn_smart_injector.
%% No vector store, no embedding calls — mem0 handles all of that.
%%
%% Search strategy:
%%   1. Pinned items   — always injected first (from ETS cache)
%%   2. semantic search — the store's (learn_kb_index in the local
%%                        vector store with the local backend, mem0's own
%%                        search with the mem0 backend)
%%   3. ETS text scan  — fallback if that is unavailable
%%
%% Instances. inject/3 gets the run's environment: with an instance in it
%% (`profile`, as learn_profile_runner sets it), only items for that
%% instance are offered — items tagged "instance:<id>" (the engine tags what
%% it learns from an instance's runs) or untagged (general rules).

-module(learn_mem0_injector).
-behaviour(learn_injector).
-include("learn.hrl").

-export([inject/2, inject/3, for_instance/2]).
-ifdef(TEST).
-export([format_block/2]).
-endif.

-define(MAX_ITEMS, 10).

-spec inject(binary(), pid()) -> #injection_result{}.
inject(TaskInput, StorePid) ->
    inject(TaskInput, StorePid, #{}).

-spec inject(binary(), pid(), map()) -> #injection_result{}.
inject(TaskInput, StorePid, Env) ->
    Instance = case maps:get(profile, Env, undefined) of
        P when is_binary(P) -> P;
        _ -> undefined
    end,
    Mine = fun(Items) -> [I || I <- Items, for_instance(I, Instance)] end,
    %% 1. Pinned items always go in first
    Pinned    = Mine(safe(fun() -> learn_mem0_store:list_pinned(StorePid, <<"active">>) end, [])),
    PinnedIds = [I#knowledge_item.item_id || I <- Pinned],
    Remaining = max(0, ?MAX_ITEMS - length(Pinned)),

    %% 2. Semantic search for the rest
    Relevant = case Remaining > 0 of
        false -> [];
        true  ->
            %% Over-fetch: other instances' items are filtered out after ranking.
            case backend_search(TaskInput, Remaining * 4, StorePid) of
                {items, Items} ->
                    lists:sublist([I || I <- Mine(Items),
                                        not lists:member(I#knowledge_item.item_id, PinnedIds)],
                                  Remaining);
                {ok, Results} ->
                    lists:sublist(Mine(resolve_and_filter(Results, PinnedIds, Remaining * 4, StorePid)),
                                  Remaining);
                {error, Reason} ->
                    logger:warning("[mem0_injector] search failed: ~p — using ETS fallback",
                                   [Reason]),
                    lists:sublist(Mine(ets_fallback(TaskInput, PinnedIds, Remaining * 4)), Remaining)
            end
    end,

    case Pinned =:= [] andalso Relevant =:= [] of
        true  -> #injection_result{};
        false ->
            Text   = format_block(Pinned, Relevant),
            AllIds = PinnedIds ++ [I#knowledge_item.item_id || I <- Relevant],
            #injection_result{
                system_prompt_additions = Text,
                items_injected          = AllIds
            }
    end.

%% True if Item may be offered to Instance (undefined: a run of no instance,
%% which gets only untagged items).
-spec for_instance(#knowledge_item{}, binary() | undefined) -> boolean().
for_instance(#knowledge_item{tags = Tags}, Instance) ->
    case [T || <<"instance:", T/binary>> <- Tags] of
        []    -> true;
        Insts -> Instance =/= undefined andalso lists:member(Instance, Insts)
    end.

%% ---------------------------------------------------------------------------
%% Internal
%% ---------------------------------------------------------------------------

%% Local backend: the store ranks (vector index, keyword fallback) and
%% returns items. mem0 backend: mem0's search results.
backend_search(Query, Limit, StorePid) ->
    case learn_mem0_store:knowledge_backend() of
        local -> {items, safe(fun() -> learn_mem0_store:query(StorePid, Query, <<"active">>, Limit) end, [])};
        mem0  -> learn_mem0:search(Query, Limit)
    end.

resolve_and_filter(SearchResults, ExcludeIds, Limit, StorePid) ->
    ItemIds = [maps:get(<<"item_id">>, maps:get(<<"metadata">>, R, #{}), undefined)
               || R <- SearchResults],
    ValidIds = [Id || Id <- ItemIds,
                      Id =/= undefined,
                      not lists:member(Id, ExcludeIds)],
    lists:filtermap(fun(Id) ->
        case safe(fun() -> learn_mem0_store:get_item(StorePid, Id) end, undefined) of
            #knowledge_item{status = active} = Item -> {true, Item};
            _ -> false
        end
    end, lists:sublist(ValidIds, Limit)).

ets_fallback(Query, ExcludeIds, Limit) ->
    %% Direct ETS scan when mem0 unreachable
    QueryLower = string:lowercase(Query),
    All = try
        [Item || {_, Item} <- ets:tab2list(al_knowledge),
                 Item#knowledge_item.status =:= active,
                 not lists:member(Item#knowledge_item.item_id, ExcludeIds)]
    catch _:_ -> [] end,
    Matched = [I || I <- All,
                    binary:match(
                        string:lowercase(<<(I#knowledge_item.content)/binary, " ",
                                           (I#knowledge_item.applies_when)/binary>>),
                        QueryLower) =/= nomatch],
    lists:sublist(Matched, Limit).

format_block([], []) -> <<>>;
format_block(Pinned, Relevant) ->
    P = case Pinned of
        [] -> [];
        _  -> [<<"=== CORE RULES ===\n\n">>,
               [fmt(I) || I <- Pinned],
               <<"=== END CORE RULES ===\n\n">>]
    end,
    R = case Relevant of
        [] -> [];
        _  -> [<<"=== RELEVANT KNOWLEDGE ===\n\n">>,
               [fmt_eff(I) || I <- Relevant],
               <<"=== END RELEVANT KNOWLEDGE ===">>]
    end,
    iolist_to_binary(P ++ R).

fmt(#knowledge_item{fix_type = FT, item_id = Id, content = C}) ->
    iolist_to_binary([
        "[", string:uppercase(atom_to_list(FT)), "] ",
        learn_utils:short_id(Id), "\n", C, "\n\n"]).

fmt_eff(#knowledge_item{fix_type = FT, item_id = Id, content = C,
                         effectiveness_rate = ER, times_injected = TI}) ->
    Eff = case TI > 0 of
        true  -> <<(integer_to_binary(round(ER * 100)))/binary, "%">>;   %% ~.0f is a badarg
        false -> <<"new">>
    end,
    iolist_to_binary([
        "[", string:uppercase(atom_to_list(FT)), "] ",
        learn_utils:short_id(Id), " (eff: ", Eff, ")\n", C, "\n\n"]).

safe(Fun, Default) ->
    try Fun() catch _:_ -> Default end.
