%%% ncm.erl
%%% Next-Concept Modeling (HazyResearch, https://github.com/HazyResearch/ncm)
%%% for eagent: small text generators that write coarse to fine, every
%%% position of a level in parallel, one model pass per level. The models
%%% stay in Python/PyTorch (priv/ncm_worker.py, run as a port by
%%% ncm_server); this is the Erlang API.
%%%
%%% Tasks are the released checkpoints listed in the `tasks` setting
%%% (ncm.app.src): translate_de_en (WMT14). The XSum summariser was
%%% dropped: it invented details on anything but news.
-module(ncm).

-export([tasks/0, task/1, generate/3, load/1, status/0, translate/1]).

-define(MAX_INPUTS, 32).
-define(MAX_CHARS, 8000).

%% Task name => #{repo, path, title, description, experimental, ...}.
-spec tasks() -> #{binary() => map()}.
tasks() ->
    maps:from_list([{to_bin(K), V} || {K, V} <- maps:to_list(application:get_env(ncm, tasks, #{}))]).

-spec task(binary()) -> {ok, map()} | {error, {unknown_task, binary()}}.
task(Name) ->
    case maps:find(Name, tasks()) of
        {ok, T} -> {ok, T};
        error -> {error, {unknown_task, Name}}
    end.

%% Generate for each input. Opts: levels => true (also each level's text,
%% coarse to fine). {ok, #{outputs => [#{text, levels?, input_tokens,
%% truncated}], ms}}; the first call of a task loads it (and downloads it
%% once), which takes longer.
-spec generate(binary(), [binary()], map()) -> {ok, map()} | {error, term()}.
generate(Task, Inputs, Opts) ->
    R = generate1(Task, Inputs, Opts),
    Result = case R of {ok, _} -> ok; _ -> error end,
    %% eagent's metrics (agents app; dropped when it is not there); task
    %% only when it is a known one (no label per unknown name)
    Label = case task(Task) of {ok, _} -> Task; _ -> <<"unknown">> end,
    catch eagent_metrics:inc(eagent_ncm_calls_total, [{task, Label}, {result, Result}]),
    R.

generate1(Task, Inputs, Opts) ->
    case {task(Task), check(Inputs)} of
        {{error, _} = E, _} -> E;
        {_, {error, _} = E} -> E;
        {{ok, T}, ok} ->
            Loaded = lists:member(Task, maps:get(loaded, ncm_server:status(), [])),
            Timeout = case Loaded of
                true -> application:get_env(ncm, generate_timeout_ms, 300_000);
                false -> application:get_env(ncm, load_timeout_ms, 1_800_000)
            end,
            case ncm_server:request(req(<<"generate">>, Task, T, #{<<"inputs">> => Inputs,
                                                                   <<"levels">> => maps:get(levels, Opts, false) =:= true}),
                                    Timeout) of
                {ok, #{<<"outputs">> := Outs} = R} ->
                    {ok, #{outputs => [atomize(O) || O <- Outs], ms => maps:get(<<"ms">>, R, null)}};
                {ok, Other} -> {error, {bad_reply, Other}};
                Err -> Err
            end
    end.

%% Load (and download, the first time) a task's model ahead of use.
-spec load(binary()) -> {ok, map()} | {error, term()}.
load(Task) ->
    case task(Task) of
        {ok, T} -> ncm_server:request(req(<<"load">>, Task, T, #{}),
                                      application:get_env(ncm, load_timeout_ms, 1_800_000));
        E -> E
    end.

-spec status() -> map().
status() ->
    S = ncm_server:status(),
    S#{tasks => maps:map(fun(_, T) -> maps:without([repo, path], T) end, tasks())}.

%% The instances' translate_de_en tool (agent_tools): {"text": German}.
-spec translate(map()) -> {ok, map()} | {error, term()}.
translate(#{<<"text">> := Text}) when is_binary(Text), Text =/= <<>> ->
    case generate(<<"translate_de_en">>, sentences(Text), #{}) of
        {ok, #{outputs := Outs}} ->
            {ok, #{<<"translation">> => iolist_to_binary(lists:join(<<" ">>, [maps:get(text, O) || O <- Outs])),
                   <<"model">> => <<"NCM WMT14 de-en (local)">>}};
        Err -> Err
    end;
translate(_) ->
    {error, <<"translate_de_en needs {\"text\": \"German text\"}">>}.

%% -- Internal -----------------------------------------------------------------------

req(Op, Task, T, Extra) ->
    Extra#{<<"op">> => Op, <<"task">> => Task,
           <<"repo">> => to_bin(maps:get(repo, T)), <<"path">> => to_bin(maps:get(path, T))}.

check(Inputs) when is_list(Inputs), Inputs =/= [], length(Inputs) =< ?MAX_INPUTS ->
    case lists:all(fun(I) -> is_binary(I) andalso byte_size(string:trim(I)) > 0
                             andalso byte_size(I) =< ?MAX_CHARS end, Inputs) of
        true -> ok;
        false -> {error, {bad_inputs, <<"each input: non-empty text, at most 8000 bytes">>}}
    end;
check(_) ->
    {error, {bad_inputs, <<"1 to 32 inputs">>}}.

%% The translation model was trained on sentences (64 tokens out): longer
%% text is translated sentence by sentence, all in one batch.
sentences(Text) ->
    Parts = re:split(string:trim(Text), <<"(?<=[.!?])\\s+">>, [{return, binary}, unicode]),
    case [P || P <- Parts, byte_size(string:trim(P)) > 0] of
        [] -> [Text];
        Ps -> lists:sublist(Ps, ?MAX_INPUTS)
    end.

atomize(O) ->
    maps:from_list([{binary_to_atom(K), V} || {K, V} <- maps:to_list(O),
                    lists:member(K, [<<"text">>, <<"levels">>, <<"input_tokens">>, <<"truncated">>])]).

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A);
to_bin(L) when is_list(L) -> list_to_binary(L).
