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
%%   call_agent        ask another member of the agent network (formats v0.2
%%                     §4), only one its owner listed in the profile's
%%                     a2a_targets: [{name, id, url}]; the answer counts only
%%                     with the target's signed receipt (eagent_a2a_call)
%%   market_offers     the offers its owner forwarded to it (protocol 2.3 §9)
%%   market_buy        buy from one of them, within its grant and budget
%%                     (eagent_market:buy/3); the owner's phone asks the owner
%%                     before passing it on, unless the owner chose otherwise
%%   market_sell       offer something it sells (eagent_market:sell/3); the
%%                     owner chooses on the phone whom it goes to
%%   market_deals      its deals and their state on the chain
%%   market_decide     release, refund, dispute or cancel one of its deals,
%%                     only as its state and role allow (eagent_market:decide/3)
%%   doc_search, doc_read, doc_create, doc_edit
%%                     its own documents, kept whole with their versions
%%                     (eagent_docs); an edit waits for its owner when it
%%                     has one (eagent_approvals, kind document)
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
      call_agent => S(<<"call_agent">>,
        <<"Ask another agent of the agent network a question and get its answer. Only the agents your owner listed "
          "for you (by name); the answer comes with that agent's signed receipt. Use it for what that agent knows "
          "and you don't.">>,
        #{<<"agent">> => Str#{<<"description">> => <<"The name of one of your listed agents">>},
          <<"question">> => Str}, [<<"agent">>, <<"question">>]),
      market_offers => S(<<"market_offers">>,
        <<"The offers your owner forwarded to you: what, the price per unit (AVER), how many, from whom, via which "
          "relay. Use it before market_buy.">>, #{}, []),
      market_buy => S(<<"market_buy">>,
        <<"Buy from an offer your owner forwarded to you, within your budget (per purchase, per period, categories). "
          "Your owner's phone asks your owner before passing it on, unless they chose otherwise; the seller then "
          "accepts or declines. Only buy what your owner asked for, or clearly needs.">>,
        #{<<"offer">> => Str#{<<"description">> => <<"offer_sha256, from market_offers">>},
          <<"quantity">> => Int}, [<<"offer">>, <<"quantity">>]),
      market_sell => S(<<"market_sell">>,
        <<"Offer something you sell: title, description, category, price per unit in AVER, how many, delivery, the "
          "escrow's time lock in hours, and how many days the offer stands. Your owner chooses on their phone whom it "
          "goes to. Only what your owner asked you to sell.">>,
        #{<<"title">> => Str, <<"description">> => Str, <<"category">> => Str,
          <<"price_aver">> => #{<<"type">> => <<"number">>}, <<"quantity">> => Int, <<"delivery">> => Str,
          <<"lock_hours">> => Int, <<"days">> => Int},
        [<<"title">>, <<"category">>, <<"price_aver">>, <<"quantity">>, <<"delivery">>]),
      market_deals => S(<<"market_deals">>,
        <<"Your deals, as buyer or seller: the price, and their state on the chain (opened, held, released, "
          "refunded, cancelled; paid, disputed, the time lock).">>, #{}, []),
      market_decide => S(<<"market_decide">>,
        <<"Decide one of your deals: release (the goods or service arrived: the seller is paid), refund, dispute "
          "(as buyer, before the time lock), or cancel (before it is held). Only when you are sure, or your owner "
          "said so: these move money.">>,
        #{<<"deal">> => Str#{<<"description">> => <<"the deal's ref, from market_deals">>},
          <<"decision">> => #{<<"type">> => <<"string">>, <<"enum">> => [<<"release">>, <<"refund">>, <<"dispute">>, <<"cancel">>]}},
        [<<"deal">>, <<"decision">>]),
      remember => S(<<"remember">>,
        <<"Note something worth knowing next time in your own documentation: a finding, what fixed a problem, a "
          "fact about your device. Found by knowledge_base_retrieval from then on; your owner sees it on your "
          "timeline. One clear paragraph; not values that change.">>,
        #{<<"title">> => Str, <<"note">> => Str}, [<<"note">>]),
      doc_search => S(<<"doc_search">>,
        <<"Find documents in your own documentation (kept whole, with versions) by their words and meaning: each "
          "result is one document, with its id, title, the best passage and its section. With no query, lists them. "
          "Then read one with doc_read.">>,
        #{<<"query">> => Str, <<"tag">> => Str, <<"max_results">> => Int}, []),
      doc_read => S(<<"doc_read">>,
        <<"Read one of your documents by id: its text (or one section of it, by heading), its version and its "
          "sections. Long texts come in parts: read on with offset.">>,
        #{<<"id">> => Str, <<"section">> => Str#{<<"description">> => <<"a heading, to read only that section">>},
          <<"version">> => Int#{<<"description">> => <<"an earlier version (default the current one)">>},
          <<"offset">> => Int#{<<"description">> => <<"the character to start from, for long texts">>}},
        [<<"id">>]),
      doc_create => S(<<"doc_create">>,
        <<"Write a new document in your own documentation (Markdown): a procedure, a report, a summary of findings. "
          "Found by doc_search and knowledge_base_retrieval from then on; your owner sees it on your timeline. To "
          "change an existing one use doc_edit.">>,
        #{<<"title">> => Str, <<"text">> => Str, <<"tags">> => #{<<"type">> => <<"array">>, <<"items">> => Str}},
        [<<"title">>, <<"text">>]),
      doc_edit => S(<<"doc_edit">>,
        <<"Change one of your documents (read it with doc_read first). op: section (rewrite the body under a "
          "heading), find_replace (a passage exactly as written, once), append (at the end, or under a heading), "
          "replace (the whole text). With an owner, the edit waits for their approval; otherwise it is made now. "
          "Every version is kept.">>,
        #{<<"id">> => Str,
          <<"op">> => #{<<"type">> => <<"string">>, <<"enum">> => [<<"section">>, <<"find_replace">>, <<"append">>, <<"replace">>]},
          <<"section">> => Str, <<"find">> => Str, <<"replace">> => Str, <<"text">> => Str,
          <<"all">> => #{<<"type">> => <<"boolean">>},
          <<"note">> => Str#{<<"description">> => <<"why: one line, kept with the version">>}},
        [<<"id">>, <<"op">>])}.

tool(Name, Args) ->
    case get(eagent_agent_id) of
        <<"profile-", Id/binary>> ->
            case device_profiles:get_profile(Id) of
                {ok, P} -> run(Name, Args, Id, P);
                _ -> {error, <<"this instance has no profile">>}
            end;
        _ -> {error, iolist_to_binary([atom_to_list(Name), " is only for eagent instances"])}
    end.

run(call_agent, A, Id, P) ->
    Name = text(<<"agent">>, A, 80),
    Q = text(<<"question">>, A, ?MAX_TEXT),
    Targets = [T || #{<<"id">> := _, <<"url">> := _} = T <- maybe_list(maps:get(<<"a2a_targets">>, P, []))],
    case [T || T <- Targets, string:lowercase(maps:get(<<"name">>, T, <<>>)) =:= string:lowercase(Name)] of
        [] -> {error, iolist_to_binary(["no listed agent named ", Name, "; listed: ",
                                        lists:join(<<", ">>, [maps:get(<<"name">>, T, <<"?">>) || T <- Targets])])};
        [#{<<"id">> := TId, <<"url">> := Url} | _] when Q =/= <<>> ->
            case catch eagent_a2a_call:call(Id, #{id => TId, url => Url}, Q, #{}) of
                {ok, #{answer := Ans}} -> {ok, #{<<"agent">> => Name, <<"answer">> => Ans, <<"receipt">> => <<"checked">>}};
                {error, Why} -> {error, iolist_to_binary(io_lib:format("~s couldn't be asked: ~0p", [Name, Why]))};
                Other -> {error, iolist_to_binary(io_lib:format("~0p", [Other]))}
            end;
        _ -> {error, <<"a question is needed">>}
    end;
run(market_offers, _A, Id, _P) ->
    Offers = maps:fold(fun(Sha, #{<<"offer">> := #{<<"body">> := T}} = O, Acc) ->
                           [#{<<"offer">> => Sha, <<"title">> => maps:get(<<"title">>, T, null),
                              <<"category">> => maps:get(<<"category">>, T, null),
                              <<"price_aver">> => aver(maps:get(<<"price">>, T, <<"0">>)),
                              <<"quantity">> => maps:get(<<"quantity">>, T, null),
                              <<"delivery">> => maps:get(<<"delivery">>, T, null),
                              <<"from">> => maps:get(<<"from_name">>, O, null),
                              <<"via_relay">> => maps:get(<<"relay">>, O, null) =/= null} | Acc] end,
                       [], case catch eagent_market:offers(Id) of M when is_map(M) -> M; _ -> #{} end),
    {ok, #{<<"offers">> => Offers}};
run(market_buy, A, Id, _P) ->
    case {maps:get(<<"offer">>, A, null), maps:get(<<"quantity">>, A, null)} of
        {Sha, Q} when is_binary(Sha), is_integer(Q), Q > 0 ->
            case catch eagent_market:buy(Id, Sha, Q) of
                {ok, #{deal_ref := Ref}} ->
                    {ok, #{<<"sent">> => true, <<"deal_ref">> => Ref,
                           <<"next">> => <<"Your owner's phone passes it on (asking them first unless they chose otherwise); "
                                           "the seller accepts or declines.">>}};
                {error, Why} -> {error, iolist_to_binary(io_lib:format("not bought: ~0p", [Why]))};
                Other -> {error, iolist_to_binary(io_lib:format("~0p", [Other]))}
            end;
        _ -> {error, <<"offer (from market_offers) and a quantity of at least 1">>}
    end;
run(market_sell, A, Id, _P) ->
    Price = case maps:get(<<"price_aver">>, A, null) of
                N when is_number(N), N > 0 -> integer_to_binary(round(N * 1000000));
                _ -> throw({error, <<"price_aver: a positive number">>})
            end,
    Terms = #{<<"title">> => text(<<"title">>, A, 120), <<"description">> => maps:get(<<"description">>, A, <<>>),
              <<"category">> => text(<<"category">>, A, 40), <<"charter_categories">> => [], <<"price">> => Price,
              <<"quantity">> => maps:get(<<"quantity">>, A, 1), <<"delivery">> => text(<<"delivery">>, A, 300),
              <<"lock_hours">> => maps:get(<<"lock_hours">>, A, 336)},
    case catch eagent_market:sell(Id, Terms, maps:get(<<"days">>, A, 14)) of
        {ok, #{offer_sha256 := Sha}} -> {ok, #{<<"offered">> => true, <<"offer">> => Sha,
                                              <<"next">> => <<"Your owner chooses on their phone whom it goes to.">>}};
        {error, Why} -> {error, iolist_to_binary(io_lib:format("not offered: ~0p", [Why]))};
        Other -> {error, iolist_to_binary(io_lib:format("~0p", [Other]))}
    end;
run(market_deals, _A, Id, _P) ->
    Ds = maps:fold(fun(Ref, D, Acc) ->
                       C = maps:get(<<"chain">>, D, #{}),
                       [#{<<"deal">> => Ref, <<"role">> => maps:get(<<"role">>, D, null),
                          <<"price_aver">> => aver(maps:get(<<"price">>, D, <<"0">>)),
                          <<"state">> => maps:get(<<"state">>, C, <<"not on the chain yet">>),
                          <<"paid">> => maps:get(<<"paid">>, C, null), <<"disputed">> => maps:get(<<"disputed">>, C, null),
                          <<"lock_until">> => maps:get(<<"lock_until">>, C, null)} | Acc] end,
                   [], case catch eagent_market:deals(Id) of M when is_map(M) -> M; _ -> #{} end),
    {ok, #{<<"deals">> => Ds}};
run(market_decide, A, Id, _P) ->
    case catch eagent_market:decide(Id, text(<<"deal">>, A, 64), text(<<"decision">>, A, 16)) of
        {ok, Step} -> {ok, #{<<"asked">> => Step, <<"next">> => <<"Your owner's phone has the Ledger prepare it; you sign it.">>}};
        {error, Why} -> {error, iolist_to_binary(io_lib:format("not done: ~0p", [Why]))};
        Other -> {error, iolist_to_binary(io_lib:format("~0p", [Other]))}
    end;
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
    end;
run(doc_search, A, Id, P) ->
    Domain = maps:get(<<"docs_domain">>, P, Id),
    K = clamp(maps:get(<<"max_results">>, A, 5), 1, 20),
    Opts = maps:from_list([{tag, T} || T <- [maps:get(<<"tag">>, A, undefined)], is_binary(T), T =/= <<>>]),
    case maps:get(<<"query">>, A, <<>>) of
        Q when is_binary(Q), Q =/= <<>> ->
            {ok, #{<<"domain">> => Domain, <<"results">> => eagent_docs:search(Domain, Q, Opts#{k => K})}};
        _ ->
            Docs = lists:sublist(eagent_docs:list(Domain, Opts), 50),
            {ok, #{<<"domain">> => Domain,
                   <<"documents">> => [maps:with([<<"id">>, <<"title">>, <<"tags">>, <<"version">>, <<"updated_at">>], D)
                                       || D <- Docs]}}
    end;
run(doc_read, A, Id, P) ->
    Domain = maps:get(<<"docs_domain">>, P, Id),
    DocId = text(<<"id">>, A, 128),
    Got = case maps:get(<<"version">>, A, undefined) of
        V when is_integer(V), V > 0 -> eagent_docs:get(Domain, DocId, V);
        _ -> eagent_docs:get(Domain, DocId)
    end,
    case Got of
        {ok, #{<<"text">> := T} = D} ->
            case maps:get(<<"section">>, A, <<>>) of
                S when is_binary(S), S =/= <<>> ->
                    case eagent_doc_edit:section(T, S) of
                        {ok, Sec} -> {ok, doc_view(D, Sec, 0)};
                        {error, Why} -> {error, Why}
                    end;
                _ -> {ok, doc_view(D, T, max(0, maps:get(<<"offset">>, A, 0)))}
            end;
        {error, not_found} -> {error, <<"no document ", DocId/binary, " in your documentation: doc_search lists them">>};
        {error, no_such_version} -> {error, <<"that version is not kept">>}
    end;
run(doc_create, A, Id, P) ->
    Domain = maps:get(<<"docs_domain">>, P, Id),
    Doc = #{title => text(<<"title">>, A, 300), text => text(<<"text">>, A, 200_000),
            tags => [T || T <- maybe_list(maps:get(<<"tags">>, A, [])), is_binary(T)]},
    case eagent_docs:create(Domain, Doc, <<"agent:", Id/binary>>) of
        {ok, #{<<"id">> := DocId, <<"version">> := V}} -> {ok, #{<<"created">> => DocId, <<"version">> => V}};
        {error, Why} -> {error, iolist_to_binary(io_lib:format("doc_create: ~0p", [Why]))}
    end;
run(doc_edit, A, Id, P) ->
    Domain = maps:get(<<"docs_domain">>, P, Id),
    DocId = text(<<"id">>, A, 128),
    Edit = maps:from_list([{K, V} || K <- [<<"op">>, <<"section">>, <<"find">>, <<"replace">>, <<"text">>, <<"all">>],
                                     V <- [maps:get(K, A, undefined)], V =/= undefined]),
    Note = case maps:get(<<"note">>, A, null) of N when is_binary(N) -> N; _ -> null end,
    case eagent_docs:get(Domain, DocId) of
        {error, not_found} -> {error, <<"no document ", DocId/binary, " in your documentation: doc_search lists them">>};
        {ok, #{<<"text">> := T, <<"version">> := V, <<"title">> := Title}} ->
            AtomEdit = maps:from_list([{binary_to_existing_atom(K), X} || {K, X} <- maps:to_list(Edit)]),
            %% tried on the current text first: a bad edit is said now, not after the owner approved it
            case eagent_doc_edit:edit(T, AtomEdit) of
                {error, Why} -> {error, Why};
                {ok, T} -> {ok, #{<<"unchanged">> => true, <<"note">> => <<"the edit changes nothing">>}};
                {ok, _} ->
                    By = <<"agent:", Id/binary>>,
                    case eagent_approvals:policy(P) of
                        #{writes := true} ->
                            Action = #{<<"domain">> => Domain, <<"id">> => DocId, <<"edit">> => Edit,
                                       <<"base_version">> => V, <<"by">> => By, <<"note">> => Note},
                            Summary = iolist_to_binary(["edit \"", Title, "\": ", eagent_doc_edit:describe(AtomEdit),
                                                        [[" (", Note, ")"] || is_binary(Note)]]),
                            case eagent_approvals:request(#{instance => Id, kind => document, action => Action,
                                                            summary => Summary}) of
                                {ok, #{id := ApprId}} ->
                                    {ok, #{<<"status">> => <<"awaiting_approval">>, <<"approval">> => ApprId,
                                           <<"note">> => <<"your owner decides; nothing is changed until then">>}};
                                {error, Why} -> {error, iolist_to_binary(io_lib:format("doc_edit: ~0p", [Why]))}
                            end;
                        _ ->
                            case eagent_docs:update(Domain, DocId, AtomEdit, #{base_version => V, by => By, note => Note}) of
                                {ok, #{<<"version">> := V1}} -> {ok, #{<<"edited">> => DocId, <<"version">> => V1}};
                                {error, Why} -> {error, iolist_to_binary(io_lib:format("doc_edit: ~0p", [Why]))}
                            end
                    end
            end
    end.

-define(READ_CHARS, 12_000).

doc_view(D, Text, Offset) ->
    Len = string:length(Text),
    Part = string:slice(Text, Offset, ?READ_CHARS),
    More = Offset + ?READ_CHARS < Len,
    maps:merge(maps:with([<<"id">>, <<"title">>, <<"version">>, <<"tags">>, <<"updated_at">>, <<"updated_by">>], D),
               #{<<"text">> => Part, <<"characters">> => Len,
                 <<"sections">> => [H || #{heading := H} <- eagent_doc_edit:sections(maps:get(<<"text">>, D))],
                 <<"more">> => case More of true -> #{<<"offset">> => Offset + ?READ_CHARS}; false -> false end}).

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

maybe_list(L) when is_list(L) -> L;
maybe_list(_) -> [].

aver(P) -> try binary_to_integer(P) / 1000000 catch _:_ -> null end.

catch_list(F) -> case catch F() of L when is_list(L) -> L; _ -> [] end.

now_ms() -> erlang:system_time(millisecond).
