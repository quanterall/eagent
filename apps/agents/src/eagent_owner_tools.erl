%% eagent_owner_tools.erl — tools an instance uses for its own instance (the
%% caller: eagent_agent_id <<"profile-", Id>>), added 2026-11-27:
%%
%%   instance_history  its own alerts (opened, value, analysis, how they
%%                     ended) and events: "when did this last happen, what
%%                     came of it?"
%%   notify_owner      a message to its human owner (by mail when eagent
%%                     sends mail, always on the instance's timeline); at
%%                     most ?MAX_NOTES_PER_HOUR an hour
%%   follow_up         ask itself a question again later ("check again in 30
%%                     minutes"), run through the pipeline then
%%                     (eagent_followups); its answer goes on the timeline
%%   remember          a short note into its own documentation, found by
%%                     knowledge_base_retrieval from then on; on the timeline
%%                     too, so the owner sees what it noted
-module(eagent_owner_tools).

-export([schemas/0, tool/2]).

-define(MAX_NOTES_PER_HOUR, 3).
-define(MAX_TEXT, 4000).

schemas() ->
    Str = #{<<"type">> => <<"string">>},
    Int = #{<<"type">> => <<"integer">>},
    S = fun(Name, Desc, Props, Req) ->
            #{<<"name">> => Name, <<"description">> => Desc,
              <<"parameters">> => #{<<"type">> => <<"object">>, <<"properties">> => Props, <<"required">> => Req}}
        end,
    #{instance_history => S(<<"instance_history">>,
        <<"Your own history: your alerts (when they opened, the value, the analysis, how they ended) and your "
          "events (profile changes, owners asked, learned procedures, notes, follow-ups), newest first. Use it for "
          "\"has this happened before, and what came of it?\".">>,
        #{<<"days">> => Int#{<<"description">> => <<"How far back (default 30, at most 90)">>},
          <<"kind">> => #{<<"type">> => <<"string">>, <<"enum">> => [<<"alerts">>, <<"events">>, <<"all">>]}}, []),
      notify_owner => S(<<"notify_owner">>,
        <<"Tell your human owner something that needs a person: a risk, a decision, something you can't resolve. "
          "By mail when eagent sends mail; always on your timeline. At most 3 an hour: don't use it for routine "
          "answers.">>,
        #{<<"subject">> => Str, <<"message">> => Str,
          <<"urgency">> => #{<<"type">> => <<"string">>, <<"enum">> => [<<"info">>, <<"warning">>, <<"urgent">>]}},
        [<<"subject">>, <<"message">>]),
      follow_up => S(<<"follow_up">>,
        <<"Ask yourself a question again later, e.g. in 30 minutes \"Has the pressure come back below 6 bar?\": "
          "you answer it then, from the values at that time; the answer goes on your timeline (and to your owner if "
          "it needs them). 5 to 1440 minutes; at most 5 waiting.">>,
        #{<<"in_minutes">> => Int, <<"question">> => Str}, [<<"in_minutes">>, <<"question">>]),
      remember => S(<<"remember">>,
        <<"Note something worth knowing next time in your own documentation: a finding, what fixed a problem, a "
          "fact about your device. Found by knowledge_base_retrieval from then on; your owner sees it on your "
          "timeline. One clear paragraph; not values that change.">>,
        #{<<"title">> => Str, <<"note">> => Str}, [<<"note">>])}.

tool(Name, Args) ->
    case get(eagent_agent_id) of
        <<"profile-", Id/binary>> ->
            case device_profiles:get_profile(Id) of
                {ok, P} -> run(Name, Args, Id, P);
                _ -> {error, <<"this instance has no profile">>}
            end;
        _ -> {error, iolist_to_binary([atom_to_list(Name), " is only for eagent instances"])}
    end.

run(instance_history, A, Id, _P) ->
    Days = clamp(maps:get(<<"days">>, A, 30), 1, 90),
    Since = now_ms() - Days * 86_400_000,
    Kind = maps:get(<<"kind">>, A, <<"all">>),
    Alerts = case Kind of
        <<"events">> -> [];
        _ -> [alert_view(X) || X <- catch_list(fun() -> eagent_monitor:alerts(#{status => all, instance => Id}) end),
                               maps:get(opened_at, X, 0) >= Since]
    end,
    Events = case Kind of
        <<"alerts">> -> [];
        _ -> [#{<<"at">> => maps:get(at, E, null), <<"type">> => maps:get(type, E, null),
                <<"data">> => clip(maps:get(data, E, #{}))}
              || E <- catch_list(fun() -> eagent_events:timeline(Id, #{since => Since, limit => 40}) end),
                 not lists:member(maps:get(type, E, <<>>), [<<"golden.finished">>])]
    end,
    {ok, #{<<"instance">> => Id, <<"days">> => Days, <<"alerts">> => lists:sublist(Alerts, 30),
           <<"events">> => Events}};

run(notify_owner, A, Id, P) ->
    Subject = text(<<"subject">>, A, 200), Msg = text(<<"message">>, A, ?MAX_TEXT),
    Urgency = maps:get(<<"urgency">>, A, <<"info">>),
    Recent = [E || E <- catch_list(fun() -> eagent_events:timeline(Id, #{since => now_ms() - 3_600_000, limit => 50}) end),
                   maps:get(type, E, <<>>) =:= <<"owner.notified">>],
    case length(Recent) >= ?MAX_NOTES_PER_HOUR of
        true -> {error, <<"notify_owner: 3 messages in the last hour already; put this in your answer instead">>};
        false ->
            Owner = maps:get(<<"owner">>, P, #{}),
            Contact = case Owner of #{<<"contact">> := C} when is_binary(C) -> C; _ -> null end,
            Mail = case Contact =/= null andalso binary:match(Contact, <<"@">>) =/= nomatch of
                true -> case catch eagent_notify:mail(Contact, iolist_to_binary(["[", Urgency, "] ", maps:get(<<"name">>, P, Id),
                                                                                  ": ", Subject]), Msg) of
                            ok -> <<"sent">>;
                            {error, mail_not_set_up} -> <<"mail is not set up: on the timeline only">>;
                            Other -> iolist_to_binary(io_lib:format("mail failed (~0p): on the timeline only", [Other]))
                        end;
                false -> <<"the owner has no e-mail address: on the timeline only">>
            end,
            eagent_events:emit(<<"owner.notified">>, Id, #{subject => Subject, message => Msg, urgency => Urgency,
                                                          mail => Mail}),
            {ok, #{<<"notified">> => maps:get(<<"name">>, Owner, <<"the owner">>), <<"mail">> => Mail}}
    end;

run(follow_up, A, Id, _P) ->
    Q = text(<<"question">>, A, 1000),
    Min = maps:get(<<"in_minutes">>, A, undefined),
    case is_integer(Min) andalso Min >= 5 andalso Min =< 1440 of
        false -> {error, <<"follow_up: in_minutes from 5 to 1440">>};
        true ->
            case eagent_followups:add(Id, Q, Min) of
                {ok, F} -> {ok, F};
                {error, Why} -> {error, iolist_to_binary(["follow_up: ", Why])}
            end
    end;

run(remember, A, Id, P) ->
    Note = text(<<"note">>, A, 2000),
    Title = case maps:get(<<"title">>, A, <<>>) of T when is_binary(T), T =/= <<>> -> T; _ -> <<"Note">> end,
    Domain = maps:get(<<"docs_domain">>, P, Id),
    Date = list_to_binary(calendar:system_time_to_rfc3339(now_ms() div 1000, [{unit, second}])),
    DocId = <<"note-", (integer_to_binary(now_ms()))/binary>>,
    Text = iolist_to_binary([Title, " (noted by ", maps:get(<<"name">>, P, Id), ", ", binary:part(Date, 0, 10), ")\n\n", Note]),
    case catch vector_knowledge_store:index_document(Domain, DocId, Text,
                                                     #{<<"source">> => <<"notes of ", Id/binary>>, <<"title">> => Title}) of
        ok ->
            eagent_events:emit(<<"note.added">>, Id, #{id => DocId, title => Title, note => Note}),
            {ok, #{<<"noted">> => DocId, <<"domain">> => Domain}};
        Err ->
            {error, iolist_to_binary(io_lib:format("remember: the note could not be stored (~0p)", [Err]))}
    end.

alert_view(X) ->
    maps:filter(fun(_, V) -> V =/= undefined end,
                #{<<"id">> => maps:get(id, X, undefined), <<"kind">> => maps:get(kind, X, undefined),
                  <<"metric">> => maps:get(metric, X, undefined), <<"value">> => maps:get(value, X, undefined),
                  <<"opened_at">> => maps:get(opened_at, X, undefined), <<"status">> => maps:get(status, X, undefined),
                  <<"resolved_at">> => maps:get(resolved_at, X, undefined),
                  <<"acked_by">> => maps:get(acked_by, X, undefined),
                  <<"analysis">> => case maps:get(analysis, X, undefined) of
                                        B when is_binary(B) -> clip(B);
                                        #{} = M -> clip(maps:get(<<"reply">>, M, maps:get(reply, M, M)));
                                        _ -> undefined
                                    end}).

text(K, A, Max) ->
    case maps:get(K, A, <<>>) of
        B when is_binary(B), B =/= <<>> -> binary:part(B, 0, min(byte_size(B), Max));
        _ -> throw({error, iolist_to_binary([K, " is needed"])})
    end.

clip(B) when is_binary(B) -> case byte_size(B) > 600 of true -> <<(binary:part(B, 0, 600))/binary, "…"/utf8>>; false -> B end;
clip(T) -> T.

clamp(N, Lo, Hi) when is_integer(N) -> max(Lo, min(Hi, N));
clamp(_, _, Hi) -> min(30, Hi).

catch_list(F) -> case catch F() of L when is_list(L) -> L; _ -> [] end.

now_ms() -> erlang:system_time(millisecond).
