%%% ncm_test.erl — the port side of NCM, against fake_ncm_worker.py (the
%%% worker's protocol, no torch): requests and replies, levels, the
%%% translate tool, crashes, timeouts, idle stop, credentials kept out.
-module(ncm_test).
-include_lib("eunit/include/eunit.hrl").

ncm_test_() ->
    case os:find_executable("python3") of
        false -> [];                                     %% no python here: nothing to run
        Py ->
            {foreach,
             fun() -> setup(Py) end,
             fun cleanup/1,
             [fun generates/0, fun levels_coarse_to_fine/0, fun translate_tool/0,
              fun refuses_bad_requests/0, fun recovers_after_crash/0,
              fun timeout_restarts_worker/0, fun idle_stops_worker/0,
              fun no_credentials_for_the_worker/0]}
    end.

no_python_test() ->
    setup("/nonexistent/python"),
    try
        ?assertMatch({error, {no_python, _}}, ncm:generate(<<"translate_de_en">>, [<<"Hallo">>], #{}))
    after
        cleanup(ok)
    end.

setup(Py) ->
    _ = application:load(ncm),
    Dir = filename:dirname(code:which(?MODULE)),
    Fake = filename:join(Dir, "fake_ncm_worker.py"),
    Script = case filelib:is_regular(Fake) of
        true -> Fake;
        false -> filename:join([code:lib_dir(ncm), "test", "fake_ncm_worker.py"])
    end,
    application:set_env(ncm, python, Py),
    application:set_env(ncm, worker_script, Script),
    application:set_env(ncm, generate_timeout_ms, 2000),
    application:set_env(ncm, load_timeout_ms, 2000),
    application:set_env(ncm, idle_ms, 300),
    os:unsetenv("NCM_PYTHON"),
    {ok, _} = application:ensure_all_started(ncm),
    ok.

cleanup(_) ->
    application:stop(ncm),
    [application:unset_env(ncm, K) || K <- [python, worker_script, generate_timeout_ms, load_timeout_ms, idle_ms]].

generates() ->
    {ok, #{outputs := [#{text := <<"HALLO WELT">>, truncated := false}, #{text := <<"ZWEI">>}]}} =
        ncm:generate(<<"translate_de_en">>, [<<"hallo welt">>, <<"zwei">>], #{}),
    ?assertMatch(#{running := true, ready := true, loaded := [<<"translate_de_en">>],
                   worker := #{<<"device">> := <<"fake">>}}, wait_status()).

levels_coarse_to_fine() ->
    {ok, #{outputs := [#{text := <<"ABC">>, levels := [<<"A">>, <<"AB">>, <<"ABC">>]}]}} =
        ncm:generate(<<"translate_de_en">>, [<<"abc">>], #{levels => true}),
    {ok, #{outputs := [O]}} = ncm:generate(<<"translate_de_en">>, [<<"abc">>], #{}),
    ?assertNot(maps:is_key(levels, O)).

translate_tool() ->
    %% sentence by sentence, joined
    ?assertEqual({ok, #{<<"translation">> => <<"DER DRUCK IST HOCH. BITTE PRÜFEN!"/utf8>>,
                        <<"model">> => <<"NCM WMT14 de-en (local)">>}},
                 ncm:translate(#{<<"text">> => <<"Der Druck ist hoch. Bitte prüfen!"/utf8>>})),
    ?assertMatch({error, _}, ncm:translate(#{})).

refuses_bad_requests() ->
    ?assertEqual({error, {unknown_task, <<"poetry">>}}, ncm:generate(<<"poetry">>, [<<"x">>], #{})),
    ?assertMatch({error, {bad_inputs, _}}, ncm:generate(<<"translate_de_en">>, [], #{})),
    ?assertMatch({error, {bad_inputs, _}}, ncm:generate(<<"translate_de_en">>, [<<"  ">>], #{})),
    ?assertMatch({error, {worker, <<"ValueError", _/binary>>}},
                 ncm_server:request(#{<<"op">> => <<"bogus">>}, 2000)).

recovers_after_crash() ->
    ?assertMatch({error, {worker_exited, 3}}, ncm:generate(<<"translate_de_en">>, [<<"crash">>], #{})),
    ?assertMatch({ok, #{outputs := [#{text := <<"FINE">>}]}}, ncm:generate(<<"translate_de_en">>, [<<"fine">>], #{})).

timeout_restarts_worker() ->
    {ok, _} = ncm:generate(<<"translate_de_en">>, [<<"warm">>], #{}),         %% loaded: the 2 s timeout applies
    ?assertEqual({error, timeout}, ncm:generate(<<"translate_de_en">>, [<<"slow">>], #{})),
    ?assertMatch({ok, #{outputs := [#{text := <<"AFTER">>}]}}, ncm:generate(<<"translate_de_en">>, [<<"after">>], #{})).

idle_stops_worker() ->
    {ok, _} = ncm:generate(<<"translate_de_en">>, [<<"x">>], #{}),
    timer:sleep(900),
    ?assertMatch(#{running := false, loaded := []}, ncm:status()).

no_credentials_for_the_worker() ->
    os:putenv("VLLM_API_KEY", "secret-for-the-node-only"),
    try
        application:stop(ncm), {ok, _} = application:ensure_all_started(ncm),
        {ok, R} = ncm_server:request(#{<<"op">> => <<"generate">>, <<"task">> => <<"t">>,
                                       <<"repo">> => <<"r">>, <<"path">> => <<"p">>,
                                       <<"inputs">> => [<<"x">>]}, 2000),
        ?assertEqual(null, maps:get(<<"env_token">>, R))
    after
        os:unsetenv("VLLM_API_KEY")
    end.

wait_status() -> wait_status(20).
wait_status(0) -> ncm:status();
wait_status(N) ->
    case ncm:status() of
        #{worker := W} = S when map_size(W) > 0 -> S;
        _ -> timer:sleep(50), wait_status(N - 1)
    end.
