%%% local_only_tools_test.erl — agent tools and model clients stay local
-module(local_only_tools_test).
-include_lib("eunit/include/eunit.hrl").

%% Only eagent's own tools exist: nothing that reaches the network or the
%% host (shell, files, generic HTTP, web search, code reload) is there to
%% call, whatever a model asks for.
tools_test_() ->
    {setup,
     fun() -> {ok, Pid} = agent_tools:start_link(#{}), unlink(Pid), Pid end,
     fun(Pid) -> gen_server:stop(Pid) end,
     [fun only_eagent_tools/0]}.

only_eagent_tools() ->
    ?assertEqual(lists:sort([knowledge_base_retrieval, device_metrics, device_api, translate_de_en, ask_owner,
                             calculate, run_code, instance_history, notify_owner, follow_up, remember,
                             %% the agent network: call_agent through outbound_policy (local-only applies);
                             %% the market tools reach nothing themselves (frames go to the paired phone)
                             call_agent, market_offers, market_buy, market_sell, market_deals, market_decide,
                             %% its documents: files and the local knowledge store
                             doc_search, doc_read, doc_create, doc_edit,
                             %% selling and buying: the instance's own shop and listed sellers (eagent_commerce)
                             commerce_catalog, commerce_sales, commerce_sell, commerce_quote, commerce_buy,
                             commerce_purchases, commerce_discover, commerce_add_seller,
                             %% local files, inside the profile's roots; sends over ssh to listed hosts only
                             files_list, files_organize, files_archive, files_archives, files_send,
                             %% mail: only the operator's IMAP and SMTP servers, through outbound_policy
                             mail_folders, mail_list, mail_search, mail_read, mail_mark, mail_move,
                             mail_save_attachments, mail_send,
                             %% the git host: only the operator's host, through outbound_policy
                             git_inbox, git_prs, git_pr, git_pr_diff, git_issues, git_issue, git_ci, git_ci_log,
                             git_comment, git_issue_create, git_pr_create, git_ci_rerun,
                             %% the morning brief: only what the instance already reads
                             brief_now]),
                 lists:sort(agent_tools:list_tools())),
    [?assertEqual({error, {unknown_tool, T}}, agent_tools:execute_tool(T, #{}))
     || T <- [shell, http_request, fetch_url, web_search, file_write, reload_module, jina_search]],
    ?assertEqual([], agent_tools:get_tools([shell, web_search])).

%% -- model clients ----------------------------------------------------------

%% With VLLM_BASE_URL unset, local-only mode defaults chat to the local
%% Ollama port instead of OpenRouter, and an explicit external base_url is
%% refused before anything is sent.
chat_default_endpoint_is_local_test() ->
    clear(),
    {ok, _} = application:ensure_all_started(inets),
    os:unsetenv("VLLM_BASE_URL"),
    %% the closed default port is "unreachable": retried and then the fallback;
    %% short delays and no fallback, so the answer comes within the test's 5 s
    os:putenv("MODEL_RETRY_DELAYS_MS", "10"),
    os:unsetenv("EAGENT_FALLBACK_URL"),
    %% a fresh client, so it reads the env now (other tests may leave one running)
    application:stop(models),
    case whereis(openai_chat) of undefined -> ok; Old -> gen_server:stop(Old) end,
    {ok, Pid} = openai_chat:start_link(#{}), unlink(Pid),
    try
        Msgs = [#{<<"role">> => <<"user">>, <<"content">> => <<"secret">>}],
        Default = openai_chat:create_chat_completion(<<"some-model">>, Msgs, #{}),
        ?assertNot(contains(Default, "openrouter")),
        ?assertNot(contains(Default, "non_local_endpoint")),
        External = openai_chat:create_chat_completion(<<"some-model">>, Msgs,
                       #{base_url => <<"https://openrouter.ai/api/v1">>}),
        ?assert(contains(External, "non_local_endpoint")),
        ?assert(contains(External, "openrouter.ai"))
    after
        gen_server:stop(Pid),
        os:unsetenv("MODEL_RETRY_DELAYS_MS")
    end.

stem_anthropic_refused_test() ->
    clear(),
    ?assertEqual({error, {non_local_endpoint, <<"api.anthropic.com">>}},
                 outbound_policy:check_host(<<"api.anthropic.com">>)).

%% -- helpers ----------------------------------------------------------------

contains(Term, Str) ->
    string:find(lists:flatten(io_lib:format("~p", [Term])), Str) =/= nomatch.

clear() ->
    os:unsetenv("AGENTS_LOCAL_ONLY"),
    application:unset_env(models, local_only).
