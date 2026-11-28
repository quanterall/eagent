%% eagent_examples.erl
%% Ready-made example scenarios: each installs a few example instances
%% (ids "ex-...", with documentation, metrics, owners and dependencies) and
%% plays steps: metric values that set a situation, monitoring checks, and
%% questions through each instance's normal pipeline (so the dashboard shows
%% real runs, alerts, learned procedures, owners asking each other).
%%
%%   list/0            the scenarios and whether they are installed
%%   install/1         create (or reset) a scenario's instances and documents
%%   step/2            play one step; what happened
%%   remove/1          delete its instances, their procedures and alerts
%%
%% /examples (the page) and /api/eagents/examples (eagent_monitor_handler).
-module(eagent_examples).

-export([list/0, install/1, step/2, remove/1]).
-ifdef(TEST).
-export([scenarios/0]).
-endif.

-define(REQUESTER, <<"examples">>).
-define(CHECK_WAIT_MS, 20_000).

%% -- API ----------------------------------------------------------------------------

-spec list() -> [map()].
list() ->
    Existing = [Id || #{<<"id">> := Id} <- catch_list(fun device_profiles:list_profiles/0)],
    [#{id => Id, title => T, summary => S,
       instances => [#{id => maps:get(<<"id">>, P), name => maps:get(<<"name">>, P),
                       kind => maps:get(<<"kind">>, P)} || P <- Ps],
       installed => lists:all(fun(P) -> lists:member(maps:get(<<"id">>, P), Existing) end, Ps),
       steps => [maps:with([id, title, explain], St) || St <- Steps]}
     || #{id := Id, title := T, summary := S, instances := Ps, steps := Steps} <- scenarios()].

-spec install(binary()) -> {ok, map()} | {error, term()}.
install(Id) ->
    case scenario(Id) of
        {ok, #{instances := Ps, docs := Docs}} ->
            [forget(maps:get(<<"id">>, P)) || P <- Ps],       %% a reset starts clean
            Made = [case device_profiles:put_profile(P) of
                        {ok, _} -> maps:get(<<"id">>, P);
                        {error, Why} -> throw_error(P, Why)
                    end || P <- Ps],
            Indexed = [index(Dom, Src, Text) || {Dom, Src, Text} <- Docs],
            {ok, #{scenario => Id, instances => Made, documents => Indexed}};
        Err ->
            Err
    end.

%% Step N (1-based) of a scenario: #{step, title, actions => [...]}.
-spec step(binary(), pos_integer()) -> {ok, map()} | {error, term()}.
step(Id, N) ->
    case scenario(Id) of
        {ok, #{steps := Steps, instances := Ps}} when N >= 1, N =< length(Steps) ->
            Missing = [I || #{<<"id">> := I} <- Ps, not exists(I)],
            case Missing of
                [] ->
                    St = lists:nth(N, Steps),
                    T0 = erlang:monotonic_time(millisecond),
                    Actions = lists:append([metrics(maps:get(metrics, St, [])),
                                            checks(maps:get(check, St, [])),
                                            asks(maps:get(ask, St, []))]),
                    {ok, #{step => N, title => maps:get(title, St), actions => Actions,
                           ms => erlang:monotonic_time(millisecond) - T0}};
                _ ->
                    {error, {not_installed, Missing}}
            end;
        {ok, _} -> {error, {no_such_step, N}};
        Err -> Err
    end.

-spec remove(binary()) -> {ok, map()} | {error, term()}.
remove(Id) ->
    case scenario(Id) of
        {ok, #{instances := Ps}} ->
            Gone = [begin forget(I), I end || #{<<"id">> := I} <- Ps],
            {ok, #{scenario => Id, removed => Gone}};
        Err -> Err
    end.

%% -- Steps ----------------------------------------------------------------------------

metrics(Ms) ->
    [begin
         R = device_metrics:record(Inst, Vals, erlang:system_time(millisecond)),
         #{action => <<"metrics">>, instance => Inst, values => Vals, ok => element(1, R) =:= ok}
     end || {Inst, Vals} <- Ms].

%% Monitoring checks, all at once. A check returns once its values are
%% judged; a new alert's analysis (a model call) may take longer: after
%% ?CHECK_WAIT_MS the step reports what is known, the analysis carries on
%% and shows on the dashboard.
checks([]) -> [];
checks(Ids) ->
    Self = self(),
    Pids = [{Inst, spawn(fun() -> Self ! {checked, Inst, catch eagent_monitor:check_now(Inst)} end)} || Inst <- Ids],
    Deadline = erlang:monotonic_time(millisecond) + ?CHECK_WAIT_MS,
    [check_result(Inst, wait_check(Inst, Deadline)) || {Inst, _} <- Pids].

wait_check(Inst, Deadline) ->
    receive {checked, Inst, R} -> R
    after max(0, Deadline - erlang:monotonic_time(millisecond)) -> pending
    end.

check_result(Inst, R) ->
    Results = case R of
        {ok, Rs} -> Rs;
        pending ->                                 %% judged already; its analysis is running
            case catch eagent_monitor:status(Inst) of
                #{Inst := #{results := Rs}} -> Rs;
                _ -> []
            end;
        Other -> [#{state => error, detail => fmt(Other)}]
    end,
    Open = [maps:with([key, value, analysis, analysis_status, dependencies], A)
            || A <- catch_list(fun() -> eagent_monitor:alerts(#{instance => Inst}) end)],
    #{action => <<"check">>, instance => Inst,
      results => [maps:with([key, state, detail, value], X) || X <- Results], open_alerts => Open}.

asks(Asks) ->
    lists:append([ask(A) || A <- Asks]).

%% {Instance, Message, #{times, feedback, mode}}: the run(s) and what they used.
ask({Inst, Msg, Opts}) ->
    Times = maps:get(times, Opts, 1),
    [begin
         T0 = erlang:monotonic_time(millisecond),
         R = catch eagent_chat:chat(Inst, Msg, #{requester => ?REQUESTER, mode => maps:get(mode, Opts, auto)}),
         Ms = erlang:monotonic_time(millisecond) - T0,
         case R of
             {ok, #{reply := Reply} = Res} ->
                 Fb = case maps:get(feedback, Opts, false) andalso I =:= 1 of
                     true -> feedback(Inst, maps:get(run_id, Res, null));
                     false -> null
                 end,
                 #{action => <<"ask">>, instance => Inst, message => Msg, reply => Reply,
                   path => maps:get(path, Res, null), escalated => maps:get(escalated, Res, null),
                   tools => tools_used(Res), ms => Ms, feedback => Fb};
             Other ->
                 #{action => <<"ask">>, instance => Inst, message => Msg, error => fmt(Other), ms => Ms}
         end
     end || I <- lists:seq(1, Times)].

feedback(_, null) -> null;
feedback(Inst, RunId) ->
    case catch learn_profile_runner:feedback(Inst, RunId, true) of
        {ok, _} -> <<"helpful">>;
        Other -> fmt(Other)
    end.

%% The tools the run's execute phase(s) used, in order.
tools_used(#{phase_trace := Trace}) ->
    [T || #{phase := execute, data := #{steps := S}} <- Trace, is_list(S), #{tool := T} <- S];
tools_used(_) -> [].

exists(Id) ->
    case catch device_profiles:get_profile(Id) of
        {ok, _} -> true;
        _ -> false
    end.

%% -- Helpers ---------------------------------------------------------------------------

forget(Inst) ->
    _ = catch device_profiles:delete_instance(Inst),
    ok.

index(Domain, Source, Text) ->
    case catch vector_knowledge_store:ingest(Domain, Source, Text, #{}) of
        {ok, _} -> #{domain => Domain, source => Source, ok => true};
        Other -> #{domain => Domain, source => Source, ok => false, error => fmt(Other)}
    end.

throw_error(P, Why) ->
    error({example_profile_invalid, maps:get(<<"id">>, P), Why}).

scenario(Id) ->
    case [S || #{id := I} = S <- scenarios(), I =:= Id] of
        [S] -> {ok, S};
        [] -> {error, {unknown_scenario, Id}}
    end.

catch_list(F) -> try F() of L when is_list(L) -> L; _ -> [] catch _:_ -> [] end.
fmt(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

%% -- The scenarios -----------------------------------------------------------------------

scenarios() ->
    [dosing_line(), web_service(), supplier_docs(), urgent_order()].

instance(Id, Name, Kind, Desc, Metrics, Extra) ->
    maps:merge(#{<<"id">> => Id, <<"name">> => Name, <<"kind">> => Kind, <<"description">> => Desc,
                 <<"metrics">> => Metrics, <<"tools">> => [<<"knowledge_base_retrieval">>, <<"device_metrics">>],
                 <<"monitor">> => #{<<"every_minutes">> => 2, <<"window_minutes">> => 2}},
               Extra).

metric(Name, Unit, Min, Max, Desc) ->
    #{<<"name">> => Name, <<"unit">> => Unit, <<"min">> => Min, <<"max">> => Max, <<"description">> => Desc}.

owner(Name) -> #{<<"owner">> => #{<<"name">> => Name}}.

routine() ->
    <<"For questions about current values, read them with device_metrics (operation summary, "
      "window_minutes 2) and answer in one short sentence with the value and unit.">>.

dosing_line() ->
    #{id => <<"dosing-line">>,
      title => <<"Dosing line: owners that work together">>,
      summary => <<"A dosing pump depends on its outlet valve and its supply tank; each has an owner (an eagent instance). "
                   "A routine question is learned and then answered locally; the valve sticks, the pump's owner asks the "
                   "valve's owner why its pressure is high, the alerts carry the dependencies' state; after the repair "
                   "they resolve.">>,
      instances => [
        instance(<<"ex-tank">>, <<"T1 chemical supply tank">>, <<"component">>,
                 <<"Supply tank feeding the X200 dosing pump on line 3.">>,
                 [metric(<<"level_pct">>, <<"%">>, 20, 100, <<"fill level">>)],
                 maps:merge(owner(<<"Line 3 logistics (example)">>), #{<<"instructions">> => routine()})),
        instance(<<"ex-valve">>, <<"V7 outlet valve">>, <<"component">>,
                 <<"Motorised valve downstream of the X200 dosing pump on line 3.">>,
                 [metric(<<"opening_pct">>, <<"%">>, 40, 100, <<"valve opening">>)],
                 maps:merge(owner(<<"Line 3 maintenance (example)">>), #{<<"instructions">> => routine()})),
        instance(<<"ex-pump">>, <<"X200 dosing pump">>, <<"device">>,
                 <<"Dosing pump on line 3; pumps from tank T1 through valve V7.">>,
                 [metric(<<"pressure_bar">>, <<"bar">>, 0, 6, <<"outlet pressure">>),
                  metric(<<"flow_lph">>, <<"l/h">>, 80, 120, <<"flow">>)],
                 maps:merge(owner(<<"Line 3 process engineer (example)">>),
                            #{<<"depends_on">> => [<<"ex-valve">>, <<"ex-tank">>], <<"instructions">> => routine()}))],
      docs => [
        {<<"ex-pump">>, <<"X200 manual">>,
         <<"X200 dosing pump - operating manual (example)\n\n"
           "Normal operation: outlet pressure 2 to 6 bar, flow 80 to 120 l/h.\n\n"
           "High outlet pressure (above 6 bar): almost always a restriction downstream - a partly closed or "
           "sticking outlet valve, or a blocked line. Check the outlet valve position first. Do not raise the "
           "pump speed. Above 8 bar the relief valve opens.\n\n"
           "Low flow with normal pressure: worn diaphragm or air in the suction line. Low flow with low "
           "pressure: supply tank nearly empty (dry running damages the diaphragm; stop below 10 % level).">>},
        {<<"ex-valve">>, <<"V7 manual">>,
         <<"V7 motorised outlet valve - maintenance manual (example)\n\n"
           "Normal position in operation: 40 to 100 % open.\n\n"
           "Valve stuck partly closed: check the actuator air supply (5 to 7 bar). If the supply is fine, cycle "
           "the valve fully closed and open once from the panel. If it sticks again, the positioner is worn: "
           "replace it (spare part V7-POS-2, about 30 minutes, the line must be stopped).">>},
        {<<"ex-tank">>, <<"T1 manual">>,
         <<"T1 supply tank (example)\n\nRefill at 30 % level; the pump must stop below 10 % (dry running). "
           "A full tank lasts about 3 days of normal dosing.">>}],
      steps => [
        #{id => <<"normal">>, title => <<"Normal operation">>,
          explain => <<"All three report normal values; monitoring checks them: everything ok.">>,
          metrics => [{<<"ex-tank">>, #{<<"level_pct">> => 72}}, {<<"ex-valve">>, #{<<"opening_pct">> => 85}},
                      {<<"ex-pump">>, #{<<"pressure_bar">> => 4.1, <<"flow_lph">> => 101}}],
          check => [<<"ex-tank">>, <<"ex-valve">>, <<"ex-pump">>]},
        #{id => <<"routine">>, title => <<"A routine question, three times">>,
          explain => <<"The first answer comes from the model (a person marks it helpful); the instance learns "
                       "a procedure from it, so the next two are answered locally, without the model.">>,
          ask => [{<<"ex-pump">>, <<"What is the outlet pressure now?">>, #{times => 3, feedback => true}}]},
        #{id => <<"fault">>, title => <<"The valve sticks">>,
          explain => <<"V7 sticks at 15 %; the pump's pressure rises to 7.6 bar and its flow drops. Monitoring "
                       "opens alerts; each alert's analysis gets the state of the instance's dependencies.">>,
          metrics => [{<<"ex-valve">>, #{<<"opening_pct">> => 15}},
                      {<<"ex-pump">>, #{<<"pressure_bar">> => 7.6, <<"flow_lph">> => 58}}],
          check => [<<"ex-valve">>, <<"ex-pump">>]},
        #{id => <<"ask">>, title => <<"Ask the pump's owner why">>,
          explain => <<"The pump's model reads its metrics and its manual, and asks the valve's owner "
                       "(ask_owner), which answers from its own metrics and manual.">>,
          ask => [{<<"ex-pump">>, <<"Why is the outlet pressure high, and what should we do?">>, #{mode => deep}}]},
        #{id => <<"repair">>, title => <<"Repair">>,
          explain => <<"The valve is cycled and opens again; values return to normal and the alerts resolve. "
                       "The routine question is still answered locally.">>,
          metrics => [{<<"ex-valve">>, #{<<"opening_pct">> => 88}},
                      {<<"ex-pump">>, #{<<"pressure_bar">> => 4.2, <<"flow_lph">> => 99}}],
          check => [<<"ex-valve">>, <<"ex-pump">>],
          ask => [{<<"ex-pump">>, <<"What is the outlet pressure now?">>, #{}}]}]}.

web_service() ->
    #{id => <<"web-service">>,
      title => <<"Web service: software owners">>,
      summary => <<"An orders API depends on its database; both are software components with owners. The database "
                   "runs out of connections, the API slows down, and the API's owner finds the cause by asking the "
                   "database's owner.">>,
      instances => [
        instance(<<"ex-db">>, <<"Orders database">>, <<"software">>,
                 <<"PostgreSQL database behind the orders API.">>,
                 [metric(<<"connections">>, <<"">>, 0, 180, <<"open connections (pool limit 200)">>),
                  metric(<<"replication_lag_s">>, <<"s">>, 0, 5, <<"replica lag">>)],
                 maps:merge(owner(<<"Data platform team (example)">>), #{<<"instructions">> => routine()})),
        instance(<<"ex-api">>, <<"Orders API">>, <<"software">>,
                 <<"REST service for orders; uses the orders database.">>,
                 [metric(<<"latency_ms">>, <<"ms">>, 0, 300, <<"p95 request latency">>),
                  metric(<<"error_rate_pct">>, <<"%">>, 0, 1, <<"5xx responses">>)],
                 maps:merge(owner(<<"Orders team (example)">>),
                            #{<<"depends_on">> => [<<"ex-db">>], <<"instructions">> => routine()}))],
      docs => [
        {<<"ex-api">>, <<"Orders API runbook">>,
         <<"Orders API runbook (example)\n\nNormal: p95 latency below 300 ms, errors below 1 %.\n\n"
           "Slow requests with timeouts: usually the database - connection pool exhausted or long locks. "
           "Check the database first. Do not scale the API up: more API pods open more connections and make "
           "an exhausted pool worse.">>},
        {<<"ex-db">>, <<"Orders database runbook">>,
         <<"Orders database runbook (example)\n\nThe pool allows 200 connections; above 180 new requests queue.\n\n"
           "Connections near the limit: look for long-running transactions (pg_stat_activity) and stop the "
           "offender; a nightly report job that forgets to close its connections is the usual cause.">>}],
      steps => [
        #{id => <<"normal">>, title => <<"Normal operation">>,
          explain => <<"Both report normal values; monitoring: ok.">>,
          metrics => [{<<"ex-db">>, #{<<"connections">> => 64, <<"replication_lag_s">> => 0.4}},
                      {<<"ex-api">>, #{<<"latency_ms">> => 120, <<"error_rate_pct">> => 0.1}}],
          check => [<<"ex-db">>, <<"ex-api">>]},
        #{id => <<"fault">>, title => <<"Connections run out">>,
          explain => <<"The database's connections climb to 196; the API's latency jumps to 950 ms with 4.5 % "
                       "errors. Both open alerts.">>,
          metrics => [{<<"ex-db">>, #{<<"connections">> => 196, <<"replication_lag_s">> => 1.2}},
                      {<<"ex-api">>, #{<<"latency_ms">> => 950, <<"error_rate_pct">> => 4.5}}],
          check => [<<"ex-db">>, <<"ex-api">>]},
        #{id => <<"ask">>, title => <<"Ask the API's owner why requests are slow">>,
          explain => <<"The API's model checks its metrics and runbook and asks the database's owner.">>,
          ask => [{<<"ex-api">>, <<"Why are requests slow, and what should we do?">>, #{mode => deep}}]},
        #{id => <<"recover">>, title => <<"Recovery">>,
          explain => <<"The runaway job is stopped; values return to normal and the alerts resolve.">>,
          metrics => [{<<"ex-db">>, #{<<"connections">> => 70, <<"replication_lag_s">> => 0.3}},
                      {<<"ex-api">>, #{<<"latency_ms">> => 130, <<"error_rate_pct">> => 0.1}}],
          check => [<<"ex-db">>, <<"ex-api">>]}]}.

supplier_docs() ->
    #{id => <<"supplier-docs">>,
      title => <<"German supplier documents">>,
      summary => <<"An instance that handles a German supplier's notices: it translates them with the local NCM "
                   "model (translate_de_en, no LLM for the translation) and says what they ask us to do.">>,
      instances => [
        #{<<"id">> => <<"ex-supplier">>, <<"name">> => <<"Supplier notices (German)">>, <<"kind">> => <<"software">>,
          <<"description">> => <<"Notices from the valve supplier, written in German.">>,
          <<"tools">> => [<<"translate_de_en">>], <<"owner">> => #{<<"name">> => <<"Purchasing (example)">>},
          <<"instructions">> => <<"Notices arrive in German. Translate the notice with translate_de_en (pass the "
                                  "German text). The local translation is fast but can get numbers, names or details "
                                  "wrong or drop them: compare it with the German original, correct it, and say what "
                                  "you corrected. Then give the translation and, in one sentence, what it asks us to do.">>}],
      docs => [],
      steps => [
        #{id => <<"notice">>, title => <<"A maintenance notice">>,
          explain => <<"A German notice about the V7 positioner; the instance translates it locally and says what to do.">>,
          ask => [{<<"ex-supplier">>,
                   <<"Neue Mitteilung: Die Stellungsregler der Serie V7 müssen nach 5000 Betriebsstunden ersetzt "
                     "werden. Bitte bestellen Sie das Ersatzteil rechtzeitig. Die Lieferzeit beträgt drei Wochen."/utf8>>,
                   #{mode => deep}}]},
        #{id => <<"delay">>, title => <<"A delivery notice">>,
          explain => <<"Another notice: a delivery is late.">>,
          ask => [{<<"ex-supplier">>,
                   <<"Wegen eines Streiks verzögert sich die Lieferung Ihrer Bestellung um eine Woche. "
                     "Wir entschuldigen uns für die Unannehmlichkeiten."/utf8>>,
                   #{mode => deep}}]}]}.

%% Five owners solve one task together: no one of them has all the facts.
urgent_order() ->
    #{id => <<"urgent-order">>,
      title => <<"An urgent order: owners plan together">>,
      summary => <<"A customer wants 6,000 housings in three days. The planning instance cannot answer alone: it asks "
                   "the press's owner (who asks its chiller's owner in turn), the material stock's owner and the "
                   "quality engineer's instance, each answering from its own documents and live values, and puts "
                   "their answers together into a decision and a plan. Then the chiller degrades and it plans again.">>,
      instances => [
        instance(<<"ex-chiller">>, <<"C2 mould chiller">>, <<"component">>,
                 <<"Chiller C2: cools the moulds of presses P4 and P5.">>,
                 [metric(<<"supply_temp_c">>, <<"°C"/utf8>>, 12, 16, <<"cooling water supply temperature">>),
                  metric(<<"load_pct">>, <<"%">>, 0, 90, <<"share of its 60 kW capacity in use">>)],
                 maps:merge(owner(<<"Utilities (example)">>), #{<<"instructions">> => facts()})),
        instance(<<"ex-press">>, <<"P4 injection moulding press">>, <<"device">>,
                 <<"Press P4 and its H-12 mould: part weight, cavities, rates, changeover, service. Cooled by chiller C2.">>,
                 [metric(<<"cycle_s">>, <<"s">>, 28, 37, <<"current cycle time">>),
                  metric(<<"run_hours_to_service">>, <<"h">>, 8, 500, <<"run hours left before its 500 h service">>)],
                 maps:merge(owner(<<"Moulding shop lead (example)">>),
                            #{<<"depends_on">> => [<<"ex-chiller">>], <<"instructions">> => facts()})),
        instance(<<"ex-stock">>, <<"Material stock">>, <<"software">>,
                 <<"Stock of plastic granulates for the moulding shop.">>,
                 [metric(<<"pa66_kg">>, <<"kg">>, 150, 2000, <<"PA66 granulate on hand (reservations included)">>)],
                 maps:merge(owner(<<"Logistics (example)">>), #{<<"instructions">> => facts()})),
        instance(<<"ex-quality">>, <<"Quality engineer">>, <<"person">>,
                 <<"The quality engineer for customer K's parts: material handling, inspections, certificates.">>,
                 [], #{<<"instructions">> => facts(), <<"tools">> => [<<"knowledge_base_retrieval">>]}),
        instance(<<"ex-planner">>, <<"Production planning">>, <<"software">>,
                 <<"Plans orders on the moulding shop's presses.">>, [],
                 #{<<"consults">> => [<<"ex-press">>, <<"ex-stock">>, <<"ex-quality">>],
                   <<"tools">> => [<<"knowledge_base_retrieval">>],
                   <<"instructions">> =>
                       <<"You plan production. For a customer request, ask the owners you may consult for the facts "
                         "only they know: the press (mould, rate, service; its chiller), the material stock (what is "
                         "on hand and free, how to get more) and the quality engineer (steps before and during "
                         "production). Ask each of the three once, with all your questions to it in one message; "
                         "never assume a number nobody gave you. If an answer is marked unverified, say so. "
                         "Then answer with: a decision (accept, accept with conditions, or decline), the timeline in "
                         "hours, the material plan with the quantities computed, and what each owner must do or "
                         "approve. Show your arithmetic briefly.">>})],
      docs => [
        {<<"ex-press">>, <<"P4 press notes">>,
         <<"P4 injection moulding press (example)\n\n"
           "Mould H-12 (housing for customer K): 2 cavities, part weight 85 g PA66, start-up scrap about 3 %. "
           "Nominal cycle 30 s. Parts per hour with both cavities: 30 s cycle 240, 33 s 218, 36 s 200. Changing P4 "
           "over to the H-12 mould takes 2 hours.\n\n"
           "Cooling: a cycle below 32 s needs chiller C2 to keep the mould at 14 °C. When C2 cannot take P4's "
           "extra load (C2 above 85 % with P4 on it) or its supply is above 16 °C, H-12 must run at a 36 s cycle "
           "(200 parts per hour). Before promising the faster rate, ask C2's owner whether C2 can take P4's extra load "
           "(about 35 % at a 30 s cycle) on top of what it carries now and stay at or below 85 %.\n\n"
           "P4 runs up to 22 hours a day (2 hours cleaning). Service is due every 500 run hours and takes 6 hours; "
           "the moulding shop lead may postpone it by at most 24 run hours."/utf8>>},
        {<<"ex-chiller">>, <<"C2 chiller notes">>,
         <<"C2 mould chiller (example)\n\nCapacity 60 kW; normal supply 12 to 16 °C. It cools presses P4 and P5. "
           "P5's job this week takes about 55 % of C2 by itself. P4 running a 30 s cycle adds about 35 %; at a "
           "36 s cycle it adds about 25 %. Above 85 % load C2 cannot hold its supply temperature, and the presses "
           "on it must slow down. A dirty condenser shows as a supply temperature creeping above 16 °C at normal "
           "load; cleaning it takes 3 hours with C2 off (both presses stop)."/utf8>>},
        {<<"ex-stock">>, <<"Granulate stock notes">>,
         <<"Granulate stock (example)\n\nPA66 natural. 120 kg of the PA66 on hand is reserved for order K-118, "
           "which ships on Thursday: it is not free. The supplier's lead time is 5 working days. The sister plant "
           "in Brno can transfer up to 300 kg of PA66 within 24 hours (logistics books the transport, about "
           "0.40 EUR per kg).">>},
        {<<"ex-quality">>, <<"Customer K quality plan">>,
         <<"Quality plan for customer K's housings (example)\n\n"
           "PA66 must be dried 4 hours at 80 °C before moulding; drying can run during the mould change. "
           "First-article inspection after start-up: 32 parts, takes 2 hours; production may continue meanwhile, "
           "at our risk. Customer K needs a material certificate with each lot, and a lot is at most 3,000 "
           "parts."/utf8>>}],
      steps => [
        #{id => <<"today">>, title => <<"Today's state">>,
          explain => <<"The press, its chiller and the stock report their values; monitoring: all normal.">>,
          metrics => [{<<"ex-chiller">>, #{<<"supply_temp_c">> => 14.2, <<"load_pct">> => 58}},
                      {<<"ex-press">>, #{<<"cycle_s">> => 33, <<"run_hours_to_service">> => 30}},
                      {<<"ex-stock">>, #{<<"pa66_kg">> => 410}}],
          check => [<<"ex-chiller">>, <<"ex-press">>, <<"ex-stock">>]},
        #{id => <<"order">>, title => <<"The urgent order">>,
          explain => <<"The planning instance asks the press, the stock and the quality engineer; the press's owner "
                       "asks its chiller's owner before promising a rate. The plan combines their answers: the "
                       "rate the chiller allows, the PA66 missing and where it comes from, drying and inspection, "
                       "and the press's service falling inside the run.">>,
          ask => [{<<"ex-planner">>,
                   <<"Customer K asks for 6,000 H-12 housings, delivered in 3 days (72 hours from now). Can we accept, "
                     "and what is the plan?">>, #{mode => deep}}]},
        #{id => <<"chiller">>, title => <<"The chiller degrades">>,
          explain => <<"C2's supply temperature creeps to 17.4 °C at normal load (a dirty condenser): its alert "
                       "opens. The planner is asked whether the plan still holds, and plans again with what the "
                       "owners say now."/utf8>>,
          metrics => [{<<"ex-chiller">>, #{<<"supply_temp_c">> => 17.4, <<"load_pct">> => 61}}],
          check => [<<"ex-chiller">>],
          ask => [{<<"ex-planner">>,
                   <<"Chiller C2 reports a high supply temperature. Does the plan for customer K's 6,000 housings still "
                     "hold? What changes?">>, #{mode => deep}}]}]}.

%% Owners in the urgent-order scenario answer with facts from their own data.
facts() ->
    <<"Answer questions about this component from its documentation and, for current values, its metrics "
      "(device_metrics): read them again for every question, even one you answered before. Give the numbers "
      "others need to plan, with units, and say where each came from. Do not state anything that is not in "
      "your documentation or metrics.">>.
