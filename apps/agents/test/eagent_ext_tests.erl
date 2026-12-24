-module(eagent_ext_tests).
-include_lib("eunit/include/eunit.hrl").

%% eAgent's extension points (eagent_ext): the core names no domain; a release has the
%% domains it includes, and a domain registers itself.

-define(KEY, {eagent_ext, registry}).

ext_test_() ->
    {foreach, fun() -> application:get_env(agents, extensions) end,
     fun(Old) ->
             case Old of {ok, V} -> application:set_env(agents, extensions, V);
                 undefined -> application:unset_env(agents, extensions) end,
             persistent_term:erase(?KEY)
     end,
     [fun no_domain_in_a_core_release/0, fun the_default_has_the_three/0,
      fun a_domain_registers_itself/0, fun one_not_in_the_release_is_skipped/0]}.

%% No extension: no market or commerce tool, route, public path, approval kind,
%% profile section or process; every event is worth a notification.
no_domain_in_a_core_release() ->
    application:set_env(agents, extensions, []),
    ok = eagent_ext:load(),
    ?assertEqual([], eagent_ext:modules()),
    ?assert(eagent_ext:notify_wanted(#{type => <<"alert.opened">>, data => #{key => <<"routine">>}})),
    [?assertEqual([], eagent_ext:F()) || F <- [tools, routes, public_prefixes, client_paths, children,
                                                profile_sections]],
    ?assertEqual(none, eagent_ext:approval_kind(<<"commerce">>)),
    ?assertEqual(none, eagent_ext:tool(market_buy)),
    ?assertEqual(default, eagent_ext:sign_in(#{})),
    ?assertEqual(none, eagent_api_v1:internal(<<"/api/v1/commerce">>)),
    Core = maps:keys(eagent_owner_tools:schemas()),
    ?assertEqual([], [T || T <- Core, lists:member(T, [market_offers, market_buy, market_sell,
                                                       market_deals, market_decide])]).

%% The default: the Averato network, the market, commerce, the sandbox and NCM, as in 0.5.0.
the_default_has_the_three() ->
    application:unset_env(agents, extensions),
    ok = eagent_ext:load(),
    ?assertEqual([eagent_ext_averato, eagent_ext_market, eagent_ext_commerce, eagent_ext_files, eagent_ext_mail,
                  eagent_ext_githost, eagent_ext_brief, eagent_ext_sandbox, eagent_ext_ncm],
                 eagent_ext:modules()),
    %% the node's files, mail servers and git host: sections only the operator sets
    ?assertEqual([<<"files">>, <<"mail">>, <<"git">>, <<"brief">>], eagent_ext:operator_sections()),
    ?assertMatch({_, {eagent_run_code, tool}}, eagent_ext:tool(run_code)),
    ?assertMatch({_, {eagent_ext_ncm, tool}}, eagent_ext:tool(translate_de_en)),
    ?assertEqual([<<"run_code">>, <<"translate_de_en">>], eagent_ext:public_tools()),
    ?assert(agent_tools:public_safe(<<"run_code">>)),
    ?assertMatch({_, {eagent_market_tools, tool}}, eagent_ext:tool(<<"market_buy">>)),
    ?assertMatch({_, {eagent_commerce, tool}}, eagent_ext:tool(commerce_buy)),
    ?assertEqual(eagent_ext_commerce, eagent_ext:approval_kind(<<"commerce">>)),
    ?assertEqual([<<"/averato-agent/">>, <<"/commerce/">>], eagent_ext:public_prefixes()),
    [{<<"a2a_targets">>, {eagent_averato_tools, valid_targets}, _},
     {<<"commerce">>, {eagent_commerce, valid}, _},
     {<<"files">>, {eagent_files, valid}, _},
     {<<"mail">>, {eagent_mail, valid}, _},
     {<<"git">>, {eagent_githost, valid}, _},
     {<<"brief">>, {eagent_brief, valid}, _}] = eagent_ext:profile_sections(),
    ?assertEqual(eagent_ext_files, eagent_ext:approval_kind(<<"files">>)),
    ?assertMatch({_, {eagent_files, tool}}, eagent_ext:tool(files_send)),
    ?assertEqual(eagent_ext_mail, eagent_ext:approval_kind(<<"mail">>)),
    ?assertMatch({_, {eagent_mail, tool}}, eagent_ext:tool(mail_send)),
    ?assertEqual(eagent_ext_githost, eagent_ext:approval_kind(<<"git">>)),
    ?assertMatch({_, {eagent_githost, tool}}, eagent_ext:tool(git_ci_log)),
    ?assertMatch({_, {eagent_averato_tools, tool}}, eagent_ext:tool(call_agent)),
    ?assert(lists:member(eagent_averato, [maps:get(id, C) || C <- eagent_ext:children()])).

%% A domain of its own, registered at run time: its tool runs in the caller, its approval
%% kind and profile section take effect at once.
a_domain_registers_itself() ->
    application:set_env(agents, extensions, []),
    ok = eagent_ext:load(),
    ok = eagent_ext:register(eagent_ext_test_ext),
    ok = eagent_ext:register(eagent_ext_test_ext),           %% once is enough
    ?assertEqual([eagent_ext_test_ext], eagent_ext:modules()),
    ?assertEqual({ok, #{<<"x">> => 1}}, agent_tools:execute_tool(<<"ext_echo">>, #{<<"x">> => 1})),
    ?assertEqual(eagent_ext_test_ext, eagent_ext:approval_kind(<<"action">>)),
    [{<<"firewall">>, {eagent_ext_test_ext, valid}, _}] = eagent_ext:profile_sections(),
    ?assertEqual([<<"/ext-public/">>], eagent_ext:public_prefixes()),
    ?assertEqual([{[<<"api">>, <<"ext">>], [<<"GET">>]}], eagent_ext:client_paths()),
    %% its read-only tools feed the fast path; its sign-in page and its /api/v1 paths
    ?assertEqual([<<"ext_echo">>], eagent_ext:read_only_tools()),
    ?assert(fast_path:read_only(#{<<"tool">> => <<"ext_echo">>})),
    ?assertEqual(<<"/auth/owner/">>, eagent_ext:sign_in(#{})),
    %% its notify filters: every one must say yes; a failing one says yes
    ?assertNot(eagent_ext:notify_wanted(#{type => <<"alert.opened">>, data => #{key => <<"routine">>}})),
    ?assert(eagent_ext:notify_wanted(#{type => <<"alert.opened">>, data => #{key => <<"intruder">>}})),
    ?assertEqual({ok, <<"/api/ext/findings/f1">>}, eagent_api_v1:internal(<<"/api/v1/findings/f1">>)).

%% A listed module whose app the release leaves out: skipped, the rest loaded.
one_not_in_the_release_is_skipped() ->
    application:set_env(agents, extensions, [eagent_ext_not_here, eagent_ext_test_ext]),
    ok = eagent_ext:load(),
    ?assertEqual([eagent_ext_test_ext], eagent_ext:modules()),
    ?assertEqual({error, not_loaded}, eagent_ext:register(eagent_ext_not_here)).
