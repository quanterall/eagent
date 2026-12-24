%%% eagent_commerce_test.erl — instances that sell and buy (eagent_commerce,
%%% commerce_handler): a parts shop selling over x402, MPP, ACP and UCP at
%%% /commerce/parts-shop/..., and a pump's agent buying from it with its
%%% tools: quoted, within its limits, approved by its owner, paid through a
%%% signer outside eagent (here an HTTP service in the test), never more than
%%% approved. Settlement: commerce_ledger, the simulated test network.
-module(eagent_commerce_test).
-include_lib("eunit/include/eunit.hrl").

-define(L, eagent_commerce_test_listener).
-define(NET, <<"eip155:84532">>).
-define(USDC, <<"0x036CbD53842c5426634e7929541eC2318f3dCF7e">>).
-define(PAY_TO, <<"0x209693bc6afc0c5328ba36faf03c514ef312287c">>).

commerce_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(#{signer := Signer}) -> {inorder, [
        {"the seller's catalog", fun catalog/0},
        {"a quote over ACP, in cents", fun quote_acp/0},
        {"buy over ACP: waits for the owner, then paid; the shop's stock and sales", fun buy_acp/0},
        {"buy over x402: USDC on the test network", fun() -> buy_x402(Signer) end},
        {"buy over MPP and UCP", fun buy_mpp_ucp/0},
        {"limits: per purchase, per day", fun limits/0},
        {"refused: a seller not listed, an instance without an owner, a protocol not sold", fun refusals/0},
        {"sold out after approval: failed, nothing charged", fun() -> sold_out(Signer) end},
        {"the seller changes a price; a buyer approved at the old one pays no more", fun price_change/0},
        {"several items from a checkout seller; a rejected purchase shows so", fun items/0},
        {"UCP with AP2: the merchant signs its checkouts, a trusted key closes the mandate", {timeout, 120, fun ap2_ucp/0}},
        {"the overview: what each sells and buys", fun overview/0},
        %% runs eagent-commerce (an escript) several times: on a loaded CI runner that passes eunit's 5 s
        {"the terminal: eagent-commerce", {timeout, 60, fun cli/0}},
        {"a payment whose answer was lost: held across a restart, decided by a person", fun unknown_outcome/0},
        {"the dashboard's commerce page: every instance, a summary; a person changes a price", fun dashboard/0},
        {"the Averato Messenger: a purchase to decide as a card, decided there; no mail", fun averato/0},
        {"sales and purchases as CSV, by instance and dates", fun csv/0},
        {"refunds: a charge through its PSP, a stablecoin sale by the seller's signer, one paid outside", fun() -> refunds(Signer) end},
        {"finding a supplier: its catalog, a UCP merchant; added only with the owner's approval", fun discover/0},
        {"x402 upto: buy up to 5, the seller has 3, 3 bought and paid for", fun upto_buy/0},
        {"MPP session: an instance's shop sells a request at a time over a payment channel", fun() -> session_sell(Signer) end},
        {"reordering: below its level it buys once, the owner approving; again only after the stock was back", fun() -> reorder(Signer) end},
        {"a shop elsewhere (an ERP): its catalog and stock, its holds; sold over x402 and ACP; sold out; its changes its own", fun() -> remote_shop(Signer) end}
     ]} end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/commerce_" ++ integer_to_list(erlang:unique_integer([positive]))),
    [ok = filelib:ensure_dir(filename:join([Dir, Sub, "x"])) || Sub <- ["profiles", "stats", "data", "vectordb"]],
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_PROFILES_DIR", "profiles"}, {"AGENTS_STATS_DIR", "stats"},
                                                          {"AGENTS_DATA_DIR", "data"}, {"AGENTS_VECTORDB_DIR", "vectordb"}]],
    {ok, _} = application:ensure_all_started(commerce),
    {ok, _} = application:ensure_all_started(cowboy),
    application:load(vecstore),
    {ok, _} = application:ensure_all_started(vecstore),
    Pids = [start(M) || M <- [agent_tools, vector_knowledge_store, device_metrics, device_profiles, eagent_stats,
                              eagent_events, eagent_approvals, eagent_commerce, eagent_averato]],
    Signer = commerce_test_signer:new(),
    Me = commerce_test_signer:account(Signer),
    ok = commerce_ledger:fund(?NET, ?USDC, Me, 1_000_000_000),
    Routes = [R || {P, _, _} = R <- eagent_router:routes(), lists:prefix("/commerce/", P) orelse lists:prefix("/api/profiles/:id/commerce", P)
                                                        orelse lists:prefix("/api/eagents/commerce", P)] ++
             [{"/signer/[...]", commerce_test_http, fun(R) -> signer(Signer, R) end},
              {"/erp-shop/[...]", commerce_test_http, fun erp_shop/1}],
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', Routes}])},
                                   middlewares => [eagent_api_v1, cowboy_router, cowboy_handler]}),
    Base = <<"http://127.0.0.1:", (integer_to_binary(ranch:get_port(?L)))/binary>>,
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"parts-shop">>, <<"name">> => <<"Parts shop">>,
        <<"tools">> => [<<"commerce_catalog">>, <<"commerce_sales">>, <<"commerce_sell">>],
        <<"commerce">> => #{<<"sell">> => #{
            <<"catalog">> => [#{<<"sku">> => <<"gasket">>, <<"name">> => <<"Gasket G-12">>, <<"price">> => 2500,
                                <<"currency">> => <<"USD">>, <<"decimals">> => 2, <<"stock">> => 8}],
            <<"protocols">> => [<<"x402">>, <<"mpp">>, <<"acp">>, <<"ucp">>],
            <<"pay_to">> => ?PAY_TO,
            <<"merchant">> => #{<<"id">> => <<"parts-shop">>, <<"name">> => <<"Parts shop">>}}}}),
    %% a shop selling over UCP with AP2 mandates: its key at the signer, the person's key trusted
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"ap2-shop">>, <<"name">> => <<"AP2 shop">>,
        <<"commerce">> => #{<<"sell">> => #{
            <<"catalog">> => [#{<<"sku">> => <<"valve">>, <<"name">> => <<"Valve V-2">>, <<"price">> => 1500, <<"stock">> => 4}],
            <<"protocols">> => [<<"ucp">>],
            <<"merchant">> => #{<<"id">> => <<"ap2-shop">>, <<"name">> => <<"AP2 shop">>},
            <<"ap2">> => #{<<"signer">> => #{<<"url">> => <<Base/binary, "/signer">>}, <<"kid">> => <<"merchant">>,
                           <<"jwk">> => commerce_test_signer:jwk(Signer, <<"merchant">>),
                           <<"trusted_keys">> => [#{<<"kid">> => <<"user">>, <<"jwk">> => commerce_test_signer:jwk(Signer, <<"user">>)}]}}}}),
    Ap2Url = <<Base/binary, "/commerce/ap2-shop/ucp">>,
    Ap2Sellers = [#{<<"name">> => <<"ap2-user">>, <<"url">> => Ap2Url, <<"protocol">> => <<"ucp">>, <<"mandate_key">> => <<"user">>},
                  #{<<"name">> => <<"ap2-agent">>, <<"url">> => Ap2Url, <<"protocol">> => <<"ucp">>, <<"mandate_key">> => <<"agent">>},
                  #{<<"name">> => <<"ap2-none">>, <<"url">> => Ap2Url, <<"protocol">> => <<"ucp">>}],
    Sellers = [#{<<"name">> => <<"parts-", P/binary>>, <<"url">> => <<Base/binary, "/commerce/parts-shop/", P/binary>>,
                 <<"protocol">> => P} || P <- [<<"acp">>, <<"x402">>, <<"mpp">>, <<"ucp">>]] ++ Ap2Sellers,
    Buy = #{<<"signer">> => #{<<"url">> => <<Base/binary, "/signer">>}, <<"account">> => Me, <<"sellers">> => Sellers,
            <<"limits">> => #{<<"usd">> => #{<<"per_purchase">> => 10_000, <<"per_day">> => 20_000},
                              <<"usdc">> => #{<<"per_purchase">> => 100_000_000, <<"per_day">> => 200_000_000}}},
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"pump-buyer">>, <<"name">> => <<"Pump P-301">>,
        <<"owner">> => #{<<"name">> => <<"Maintenance lead">>},
        <<"tools">> => [<<"commerce_quote">>, <<"commerce_buy">>, <<"commerce_purchases">>],
        <<"commerce">> => #{<<"buy">> => Buy}}),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"no-owner">>, <<"name">> => <<"No owner">>,
        <<"commerce">> => #{<<"buy">> => Buy}}),
    #{dir => Dir, pids => Pids, signer => Signer}.

cleanup(#{dir := Dir, pids := Pids}) ->
    cowboy:stop_listener(?L),
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    application:stop(commerce),
    application:stop(vecstore),
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "AGENTS_STATS_DIR", "AGENTS_DATA_DIR", "AGENTS_VECTORDB_DIR"]],
    file:del_dir_r(Dir).

%% the external signer, over HTTP (commerce_signer_http's contract)
signer({_, O}, #{path := P, body := B}) ->
    Req = json:decode(B),
    R = case lists:last(binary:split(P, <<"/">>, [global])) of
        <<"jws">> ->
            case commerce_test_signer:sign_jws(maps:get(<<"signing_input">>, Req), maps:get(<<"key">>, Req), O) of
                {ok, Raw} -> {ok, commerce_b64:url(Raw)};
                E -> E
            end;
        <<"typed_data">> -> commerce_test_signer:sign_typed_data(maps:get(<<"typed_data">>, Req), maps:get(<<"account">>, Req), O);
        <<"payment_token">> -> commerce_test_signer:payment_token(Req, O)
    end,
    case R of
        {ok, Sig} when is_binary(Sig) -> {200, #{}, #{<<"signature">> => Sig}};
        {ok, M} -> {200, #{}, M};
        {error, Why} -> {400, #{}, #{<<"error">> => iolist_to_binary(io_lib:format("~0p", [Why]))}}
    end.

as(Id, F) -> put(eagent_agent_id, <<"profile-", Id/binary>>), F().
tool(Id, Name, Args) -> as(Id, fun() -> agent_tools:execute_tool(Name, Args) end).

approve(#{<<"approval">> := A}) ->
    {ok, #{status := St} = R} = eagent_approvals:decide(A, approve, <<"Maintenance lead">>, null),
    {St, R}.

catalog() ->
    {ok, #{<<"products">> := [#{<<"sku">> := <<"gasket">>, <<"price">> := 2500, <<"available">> := 8}],
           <<"endpoints">> := #{<<"acp">> := <<"/commerce/parts-shop/acp">>}}} =
        tool(<<"parts-shop">>, commerce_catalog, #{}).

quote_acp() ->
    {ok, #{<<"amount">> := 5000, <<"currency">> := <<"usd">>, <<"seller">> := <<"parts-acp">>}} =
        tool(<<"pump-buyer">>, commerce_quote, #{<<"seller">> => <<"parts-acp">>, <<"sku">> => <<"gasket">>, <<"qty">> => 2}).

buy_acp() ->
    {ok, #{<<"status">> := <<"awaiting_approval">>} = W} =
        tool(<<"pump-buyer">>, commerce_buy, #{<<"seller">> => <<"parts-acp">>, <<"sku">> => <<"gasket">>, <<"qty">> => 2,
                                              <<"note">> => <<"the outlet seal leaks">>}),
    %% nothing bought until the owner decides
    ?assertEqual([], eagent_commerce:sales(<<"parts-shop">>)),
    {<<"executed">>, _} = approve(W),
    {ok, #{<<"purchases">> := [#{<<"status">> := <<"paid">>, <<"amount">> := 5000, <<"currency">> := <<"usd">>}]}} =
        tool(<<"pump-buyer">>, commerce_purchases, #{}),
    {ok, #{<<"sales">> := [#{<<"qty">> := 2, <<"total">> := 5000}]}} = tool(<<"parts-shop">>, commerce_sales, #{}),
    ?assertMatch({ok, #{<<"stock">> := 6}}, eagent_commerce:product(<<"parts-shop">>, <<"gasket">>)).

buy_x402(Signer) ->
    Me = commerce_test_signer:account(Signer),
    B0 = commerce_ledger:balance(?NET, ?USDC, Me),
    {ok, #{<<"amount">> := 25_000_000, <<"currency">> := <<"usdc">>}} =
        tool(<<"pump-buyer">>, commerce_quote, #{<<"seller">> => <<"parts-x402">>, <<"sku">> => <<"gasket">>}),
    {ok, W} = tool(<<"pump-buyer">>, commerce_buy, #{<<"seller">> => <<"parts-x402">>, <<"sku">> => <<"gasket">>,
                                                    <<"note">> => <<"a spare">>}),
    {<<"executed">>, _} = approve(W),
    %% 25.00 USD as USDC, from the buyer to the shop's address
    ?assertEqual(B0 - 25_000_000, commerce_ledger:balance(?NET, ?USDC, Me)),
    ?assertEqual(25_000_000, commerce_ledger:balance(?NET, ?USDC, ?PAY_TO)).

buy_mpp_ucp() ->
    [begin
         {ok, W} = tool(<<"pump-buyer">>, commerce_buy, #{<<"seller">> => S, <<"sku">> => <<"gasket">>, <<"note">> => <<"spares">>}),
         {<<"executed">>, _} = approve(W)
     end || S <- [<<"parts-mpp">>, <<"parts-ucp">>]],
    ?assertMatch({ok, #{<<"stock">> := 3}}, eagent_commerce:product(<<"parts-shop">>, <<"gasket">>)),
    {ok, #{<<"purchases">> := Ps}} = tool(<<"pump-buyer">>, commerce_purchases, #{}),
    ?assertEqual(4, length([P || #{<<"status">> := <<"paid">>} = P <- Ps])).

limits() ->
    %% 5 gaskets: 125.00 USD, above 100.00 per purchase
    {error, <<"commerce_buy: 12500 usd is above your limit per purchase", _/binary>>} =
        tool(<<"pump-buyer">>, commerce_buy, #{<<"seller">> => <<"parts-acp">>, <<"sku">> => <<"gasket">>, <<"qty">> => 5,
                                              <<"note">> => <<"stock up">>}),
    %% today in usd: 50.00 (acp) and 25.00 (ucp) paid; 75.00 more is within 200.00 a day, 75.00 again is not
    {ok, W} = tool(<<"pump-buyer">>, commerce_buy, #{<<"seller">> => <<"parts-acp">>, <<"sku">> => <<"gasket">>, <<"qty">> => 3,
                                                    <<"note">> => <<"stock up">>}),
    {error, <<"commerce_buy: today's purchases", _/binary>>} =
        tool(<<"pump-buyer">>, commerce_buy, #{<<"seller">> => <<"parts-acp">>, <<"sku">> => <<"gasket">>, <<"qty">> => 3,
                                              <<"note">> => <<"more">>}),
    {ok, _} = eagent_approvals:decide(maps:get(<<"approval">>, W), reject, <<"Maintenance lead">>, <<"not now">>).

refusals() ->
    {error, <<"no listed seller named elsewhere", _/binary>>} =
        tool(<<"pump-buyer">>, commerce_buy, #{<<"seller">> => <<"elsewhere">>, <<"sku">> => <<"gasket">>, <<"note">> => <<"x">>}),
    {error, <<"commerce_buy: an instance without an owner does not buy">>} =
        tool(<<"no-owner">>, commerce_buy, #{<<"seller">> => <<"parts-acp">>, <<"sku">> => <<"gasket">>, <<"note">> => <<"x">>}),
    {ok, 404, _, _} = commerce_http:call(post, url("/commerce/pump-buyer/acp/checkout_sessions"), [], {json, #{}}, 5000),
    {ok, 404, _, _} = commerce_http:call(post, url("/commerce/parts-shop/fax"), [], {json, #{}}, 5000).

sold_out(Signer) ->
    Me = commerce_test_signer:account(Signer),
    {ok, W} = tool(<<"pump-buyer">>, commerce_buy, #{<<"seller">> => <<"parts-x402">>, <<"sku">> => <<"gasket">>,
                                                    <<"qty">> => 3, <<"note">> => <<"last ones">>}),
    %% someone else buys the stock while the owner decides
    {ok, _} = gen_server:call(eagent_commerce, {change, <<"parts-shop">>, <<"gasket">>, #{<<"stock">> => 1}}),
    B0 = commerce_ledger:balance(?NET, ?USDC, Me),
    {<<"failed">>, _} = approve(W),
    ?assertEqual(B0, commerce_ledger:balance(?NET, ?USDC, Me)),
    {ok, #{<<"purchases">> := [#{<<"status">> := <<"failed">>} | _]}} = tool(<<"pump-buyer">>, commerce_purchases, #{}).

price_change() ->
    {ok, _} = tool(<<"parts-shop">>, commerce_sell, #{<<"sku">> => <<"gasket">>, <<"stock">> => 10}),
    {ok, W} = tool(<<"pump-buyer">>, commerce_buy, #{<<"seller">> => <<"parts-mpp">>, <<"sku">> => <<"gasket">>,
                                                    <<"note">> => <<"one more">>}),
    %% the seller (no owner: its changes are made at once) raises the price before the owner approves
    {ok, #{<<"price">> := 4000}} = tool(<<"parts-shop">>, commerce_sell, #{<<"sku">> => <<"gasket">>, <<"price">> => 4000,
                                                                          <<"note">> => <<"supplier raised prices">>}),
    {<<"failed">>, _} = approve(W),
    ?assertMatch({ok, #{<<"stock">> := 10}}, eagent_commerce:product(<<"parts-shop">>, <<"gasket">>)).

url(P) -> binary_to_list(<<"http://127.0.0.1:", (integer_to_binary(ranch:get_port(?L)))/binary, (list_to_binary(P))/binary>>).

start(M) ->
    case whereis(M) of
        undefined -> ok;
        Old -> catch gen_server:stop(Old)
    end,
    {ok, Pid} = case M of
        agent_tools -> agent_tools:start_link(#{});
        _ -> M:start_link()
    end,
    unlink(Pid),
    Pid.

ap2_ucp() ->
    %% its profile names its key; every checkout carries the merchant's signature
    {ok, 200, _, Prof} = commerce_http:call(get, url("/commerce/ap2-shop/ucp/.well-known/ucp"), [], none, 5000),
    ?assertMatch(#{<<"keys">> := [#{<<"kid">> := <<"merchant">>}]}, json:decode(Prof)),
    Buy = fun(Seller) ->
        {ok, W} = tool(<<"pump-buyer">>, commerce_buy, #{<<"seller">> => Seller, <<"sku">> => <<"valve">>, <<"note">> => <<"spare valve">>}),
        approve(W)
    end,
    %% closed by the person's key, which the shop trusts: sold
    {<<"executed">>, _} = Buy(<<"ap2-user">>),
    {ok, #{<<"sales">> := [#{<<"product">> := <<"valve">>}]}} =
        as(<<"ap2-shop">>, fun() -> {ok, #{<<"sales">> => [maps:from_list([{atom_to_binary(K), V} || {K, V} <- maps:to_list(S)])
                                                             || S <- eagent_commerce:sales(<<"ap2-shop">>)]}} end),
    %% by a key it doesn't trust, or no mandate: refused, nothing sold
    {<<"failed">>, _} = Buy(<<"ap2-agent">>),
    {<<"failed">>, #{result := R}} = Buy(<<"ap2-none">>),
    ?assertNotEqual(nomatch, binary:match(R, <<"ap2_mandate_key_required">>)),
    ?assertEqual(1, length(eagent_commerce:sales(<<"ap2-shop">>))),
    ?assertMatch({ok, #{<<"stock">> := 3}}, eagent_commerce:product(<<"ap2-shop">>, <<"valve">>)).

overview() ->
    {ok, 200, _, S} = commerce_http:call(get, url("/api/profiles/parts-shop/commerce"), [], none, 5000),
    #{<<"sells">> := #{<<"products">> := Products}, <<"sales">> := Sales, <<"buys">> := false} = json:decode(S),
    ?assertMatch([_], [P || #{<<"sku">> := <<"gasket">>} = P <- Products]),
    ?assert(length(Sales) >= 4),
    {ok, 200, _, B} = commerce_http:call(get, url("/api/profiles/pump-buyer/commerce"), [], none, 5000),
    #{<<"sells">> := null, <<"buys">> := true, <<"purchases">> := [#{<<"status">> := _} | _]} = json:decode(B),
    {ok, 404, _, _} = commerce_http:call(get, url("/api/profiles/nobody/commerce"), [], none, 5000).

cli() ->
    Run = fun(Args) ->
        Out = os:cmd(lists:flatten(io_lib:format(
            "HOME=/nonexistent EAGENT_URL=http://127.0.0.1:~b EAGENT_TOKEN_FILE=/nonexistent NO_COLOR=1 ~s ~s 2>&1; echo \"<exit $?>\"",
            [ranch:get_port(?L), filename:join(element(2, file:get_cwd()), "tools/cli/eagent-commerce"), Args]))),
        {match, [C]} = re:run(Out, "<exit (\\d+)>", [{capture, all_but_first, list}, unicode]),
        {list_to_integer(C), Out}
    end,
    {0, Shop} = Run("-i parts-shop"),
    ?assertNotEqual(nomatch, string:find(Shop, "gasket")),
    ?assertNotEqual(nomatch, string:find(Shop, "40.00 USD")),            %% the price raised in price_change
    {0, Cat} = Run("-i parts-shop catalog"),
    ?assertNotEqual(nomatch, string:find(Cat, "/commerce/parts-shop/acp")),
    {0, Bought} = Run("-i pump-buyer purchases"),
    [?assertNotEqual(nomatch, string:find(Bought, S)) || S <- ["paid", "failed", "50.00 USD", "25.000000 USDC"]],
    {1, Missing} = Run("-i nobody"),
    ?assertNotEqual(nomatch, string:find(Missing, "HTTP 404")),
    {2, _} = Run("-i parts-shop frobnicate").

items() ->
    %% the shop adds a product (no owner: at once)
    {ok, _} = tool(<<"parts-shop">>, commerce_sell, #{<<"sku">> => <<"o-ring">>, <<"name">> => <<"O-ring">>, <<"price">> => 300,
                                                     <<"stock">> => 20}),
    Items = [#{<<"sku">> => <<"gasket">>}, #{<<"sku">> => <<"o-ring">>, <<"qty">> => 2}],
    %% gasket at 40.00 since price_change, two o-rings at 3.00
    {ok, #{<<"amount">> := 4600, <<"currency">> := <<"usd">>}} =
        tool(<<"pump-buyer">>, commerce_quote, #{<<"seller">> => <<"parts-acp">>, <<"items">> => Items}),
    {ok, W} = tool(<<"pump-buyer">>, commerce_buy, #{<<"seller">> => <<"parts-acp">>, <<"items">> => Items,
                                                    <<"note">> => <<"a gasket and its o-rings">>}),
    ?assertNotEqual(nomatch, binary:match(maps:get(summary, element(2, eagent_approvals:get(maps:get(<<"approval">>, W)))),
                                          <<"1 x gasket, 2 x o-ring">>)),
    {<<"executed">>, _} = approve(W),
    ?assertMatch({ok, #{<<"stock">> := 9}}, eagent_commerce:product(<<"parts-shop">>, <<"gasket">>)),
    ?assertMatch({ok, #{<<"stock">> := 18}}, eagent_commerce:product(<<"parts-shop">>, <<"o-ring">>)),
    %% x402 sells one product a request
    {error, <<"x402 sells one product a request", _/binary>>} =
        tool(<<"pump-buyer">>, commerce_buy, #{<<"seller">> => <<"parts-x402">>, <<"items">> => Items, <<"note">> => <<"x">>}),
    %% the one the owner rejected in limits/0
    {ok, #{<<"purchases">> := Ps}} = tool(<<"pump-buyer">>, commerce_purchases, #{<<"limit">> => 100}),
    ?assertMatch([_], [P || #{<<"status">> := <<"rejected">>} = P <- Ps]),
    ?assertEqual([], [P || #{<<"status">> := <<"awaiting_approval">>} = P <- Ps]).

unknown_outcome() ->
    Shop = <<"parts-shop">>,
    Avail = fun() -> {ok, #{<<"available">> := A}} = eagent_commerce:product(Shop, <<"o-ring">>), A end,
    A0 = Avail(),
    Hold = fun(Id) ->
        {ok, _} = eagent_commerce:reserve(Shop, #{order => Id, product => <<"o-ring">>, qty => 2}),
        ok = eagent_commerce:unknown(Shop, Id, answer_lost)
    end,
    Hold(<<"lost-1">>), Hold(<<"lost-2">>),
    ?assertEqual(A0 - 4, Avail()),
    %% kept across a restart, and the same order is not taken again
    ok = gen_server:stop(eagent_commerce),
    {ok, Pid} = eagent_commerce:start_link(), unlink(Pid),
    ?assertEqual(A0 - 4, Avail()),
    ?assertEqual({error, in_progress}, eagent_commerce:reserve(Shop, #{order => <<"lost-1">>, product => <<"o-ring">>, qty => 2})),
    {ok, 200, _, O} = commerce_http:call(get, url("/api/v1/instances/parts-shop/commerce"), [], none, 5000),
    ?assertMatch([_, _], maps:get(<<"unknown">>, json:decode(O))),
    %% a person decides from the chain
    Decide = fun(Kind, Item, Outcome) ->
        commerce_http:call(post, url("/api/v1/instances/" ++ Kind ++ "/commerce/" ++ Item), [],
                           {json, #{<<"outcome">> => Outcome, <<"note">> => <<"0xabc on basescan">>, <<"by">> => <<"Shop owner">>}}, 5000)
    end,
    {ok, 200, _, _} = Decide("parts-shop", "orders/lost-1", <<"paid">>),
    {ok, 200, _, _} = Decide("parts-shop", "orders/lost-2", <<"not_paid">>),
    {ok, 404, _, _} = Decide("parts-shop", "orders/lost-2", <<"paid">>),
    ?assertEqual(A0 - 2, Avail()),
    ?assertMatch([#{order := <<"lost-1">>, receipt := #{resolved := #{by := <<"Shop owner">>}}} | _], eagent_commerce:sales(Shop)),
    %% the buyer's side: a purchase whose outcome was unknown
    ok = gen_server:call(eagent_commerce, {put, {purchase, <<"pump-buyer">>, <<"pur_lost">>},
                                           #{id => <<"pur_lost">>, at => erlang:system_time(millisecond), status => <<"outcome_unknown">>,
                                             seller => <<"parts-x402">>, sku => <<"gasket">>, qty => 1, amount => 1, currency => <<"usdc">>}}),
    {ok, 200, _, P} = Decide("pump-buyer", "purchases/pur_lost", <<"paid">>),
    ?assertMatch(#{<<"status">> := <<"paid">>}, json:decode(P)),
    {ok, 409, _, _} = Decide("pump-buyer", "purchases/pur_lost", <<"not_paid">>).

dashboard() ->
    {ok, 200, _, B} = commerce_http:call(get, url("/api/v1/commerce"), [], none, 5000),
    #{<<"instances">> := Is} = json:decode(B),
    [Shop] = [I || #{<<"instance">> := <<"parts-shop">>} = I <- Is],
    [Buyer] = [I || #{<<"instance">> := <<"pump-buyer">>} = I <- Is],
    #{<<"summary">> := #{<<"sales_7d">> := #{<<"usd">> := Usd}, <<"awaiting_decision">> := 0}} = Shop,
    ?assert(Usd > 0),
    #{<<"summary">> := #{<<"spent_today">> := Spent}} = Buyer,
    ?assert(maps:is_key(<<"usd">>, Spent)),
    %% a person changes a price, at once
    {ok, 200, _, P} = commerce_http:call(post, url("/api/v1/instances/parts-shop/commerce/products/o-ring"), [],
                                         {json, #{<<"price">> => 350, <<"by">> => <<"Shop owner">>}}, 5000),
    ?assertMatch(#{<<"price">> := 350}, json:decode(P)),
    {ok, 400, _, _} = commerce_http:call(post, url("/api/v1/instances/parts-shop/commerce/products/o-ring"), [],
                                         {json, #{<<"price">> => 0}}, 5000).

averato() ->
    %% the owner's key in the messenger, notifications on, a conversation open
    {ok, _Key, #{id := KeyId}} = eagent_averato:create_key(<<"pump-buyer">>, <<"Maintenance lead">>, true),
    Conv = <<"phone-1">>,
    _ = eagent_averato:add_reply(KeyId, Conv, <<"hello">>),
    {ok, #{<<"approval">> := Appr}} =
        tool(<<"pump-buyer">>, commerce_buy, #{<<"seller">> => <<"parts-acp">>, <<"sku">> => <<"o-ring">>, <<"note">> => <<"spare">>}),
    %% a card to decide, in the latest conversation
    Card = wait(fun() -> [R || #{kind := proposal, proposal := P} = R <- replies(KeyId, Conv), P =:= Appr] end),
    [#{text := Text}] = Card,
    ?assertNotEqual(nomatch, binary:match(Text, <<"a purchase, a change to what it sells, or a new seller">>)),
    %% decided from the card: done, and said so
    {ok, #{text := <<"Approved by Maintenance lead: done.">>}} = eagent_averato:decide(KeyId, Conv, Appr, approve, <<"Maintenance lead">>),
    {ok, #{<<"purchases">> := [#{<<"status">> := <<"paid">>, <<"sku">> := <<"o-ring">>} | _]}} = tool(<<"pump-buyer">>, commerce_purchases, #{}),
    %% another instance's key can't decide it
    {ok, #{<<"approval">> := Appr2}} =
        tool(<<"pump-buyer">>, commerce_buy, #{<<"seller">> => <<"parts-acp">>, <<"sku">> => <<"o-ring">>, <<"note">> => <<"one more">>}),
    {ok, _, #{id := ShopKey}} = eagent_averato:create_key(<<"parts-shop">>, <<"Shop owner">>, true),
    ?assertEqual({error, not_found}, eagent_averato:decide(ShopKey, Conv, Appr2, approve, <<"Shop owner">>)),
    {ok, _} = eagent_approvals:decide(Appr2, reject, <<"Maintenance lead">>, null),
    %% a sale whose answer was lost: a message to the shop's owner
    _ = eagent_averato:add_reply(ShopKey, Conv, <<"hello">>),
    {ok, _} = eagent_commerce:reserve(<<"parts-shop">>, #{order => <<"lost-av">>, product => <<"gasket">>, qty => 1}),
    ok = eagent_commerce:unknown(<<"parts-shop">>, <<"lost-av">>, answer_lost),
    [_] = wait(fun() -> [R || #{text := T} = R <- replies(ShopKey, Conv), binary:match(T, <<"may have been paid">>) =/= nomatch] end),
    {ok, _} = eagent_commerce:resolve_order(<<"parts-shop">>, <<"lost-av">>, not_paid, #{by => <<"t">>}),
    %% never by mail
    ok = eagent_notify:event(#{type => <<"approval.requested">>, data => #{kind => <<"commerce">>}}).

replies(KeyId, Conv) -> element(1, eagent_averato:replies(KeyId, Conv, undefined, 100)).

wait(F) -> wait(F, 50).
wait(F, 0) -> F();
wait(F, N) -> case F() of [] -> timer:sleep(50), wait(F, N - 1); L -> L end.

csv() ->
    {ok, 200, H, S} = commerce_http:call(get, url("/api/v1/commerce/sales.csv"), [], none, 5000),
    ?assertMatch(<<"text/csv", _/binary>>, maps:get(<<"content-type">>, H)),
    [Head | Rows] = binary:split(S, <<"\r\n">>, [global, trim]),
    ?assertMatch(<<"date,instance,order,product,", _/binary>>, Head),
    ?assert(lists:any(fun(R) -> binary:match(R, <<",parts-shop,">>) =/= nomatch end, Rows)),
    %% one instance; days with nothing in them
    {ok, 200, _, P} = commerce_http:call(get, url("/api/v1/commerce/purchases.csv?instance=pump-buyer"), [], none, 5000),
    [<<"date,instance,purchase,", _/binary>> | PRows] = binary:split(P, <<"\r\n">>, [global, trim]),
    ?assert(PRows =/= []),
    ?assert(lists:all(fun(R) -> binary:match(R, <<",pump-buyer,">>) =/= nomatch end, PRows)),
    {ok, 200, _, Old} = commerce_http:call(get, url("/api/v1/commerce/sales.csv?from=2001-01-01&to=2001-12-31"), [], none, 5000),
    ?assertMatch([_Head], binary:split(Old, <<"\r\n">>, [global, trim])),
    {ok, 404, _, _} = commerce_http:call(get, url("/api/v1/commerce/orders.csv"), [], none, 5000).

refunds(Signer) ->
    Post = fun(Inst, Order, Body) ->
               {ok, S, _, B} = commerce_http:call(post, url(binary_to_list(<<"/api/v1/instances/", Inst/binary, "/commerce/refunds/", Order/binary>>)),
                                                  [], {json, Body}, 5000),
               {S, json:decode(B)}
           end,
    %% a card-style sale (ACP): part of it back through the ledger, a unit back in stock
    [#{order := Acp, total := Total, qty := Qty, product := Sku} | _] =
        [S || #{receipt := #{<<"charge">> := _}} = S <- eagent_commerce:sales(<<"parts-shop">>)],
    {ok, #{<<"stock">> := Stock0}} = eagent_commerce:product(<<"parts-shop">>, Sku),
    {200, #{<<"refunded">> := 100, <<"refunds">> := [#{<<"status">> := <<"refunded">>, <<"receipt">> := #{<<"refund">> := <<"re_test_", _/binary>>}}]}} =
        Post(<<"parts-shop">>, Acp, #{<<"reason">> => <<"one arrived damaged">>, <<"amount">> => 100, <<"restock">> => 1}),
    {ok, #{<<"stock">> := Stock1}} = eagent_commerce:product(<<"parts-shop">>, Sku),
    ?assertEqual(Stock0 + 1, Stock1),
    %% never more than was paid, nor more units back than sold
    {409, #{<<"error">> := _}} = Post(<<"parts-shop">>, Acp, #{<<"reason">> => <<"again">>, <<"amount">> => Total}),
    {409, _} = Post(<<"parts-shop">>, Acp, #{<<"reason">> => <<"stock">>, <<"restock">> => Qty}),
    {200, #{<<"refunded">> := Total}} = Post(<<"parts-shop">>, Acp, #{<<"reason">> => <<"the rest">>}),
    {409, _} = Post(<<"parts-shop">>, Acp, #{<<"reason">> => <<"once more">>}),
    {400, _} = Post(<<"parts-shop">>, Acp, #{<<"amount">> => 1}),
    {404, _} = Post(<<"parts-shop">>, <<"nope">>, #{<<"reason">> => <<"x">>}),
    %% a stablecoin sale (x402): parts-shop has no refund_signer, so a person pays it back and says so
    [#{order := X402} | _] = [S || #{receipt := #{<<"transaction">> := _}} = S <- eagent_commerce:sales(<<"parts-shop">>)],
    {409, #{<<"error">> := <<"a stablecoin refund needs", _/binary>>}} = Post(<<"parts-shop">>, X402, #{<<"reason">> => <<"x">>}),
    {200, #{<<"refunds">> := [#{<<"receipt">> := #{<<"paid_outside">> := <<"0xabc">>}}]}} =
        Post(<<"parts-shop">>, X402, #{<<"reason">> => <<"returned">>, <<"transaction">> => <<"0xabc">>}),
    %% a seller with its refund signer: the money goes back from pay_to to the payer, on the (local) test network
    Me = commerce_test_signer:account(Signer),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"refund-shop">>, <<"name">> => <<"Refund shop">>,
        <<"commerce">> => #{<<"sell">> => #{
            <<"catalog">> => [#{<<"sku">> => <<"seal">>, <<"name">> => <<"Seal">>, <<"price">> => 300, <<"stock">> => 5}],
            <<"protocols">> => [<<"x402">>], <<"pay_to">> => Me,
            <<"refund_signer">> => #{<<"url">> => list_to_binary(url("/signer"))}}}}),
    Payer = <<"0x1111111111111111111111111111111111111111">>,
    {ok, _} = eagent_commerce:reserve(<<"refund-shop">>, #{order => <<"r1">>, product => <<"seal">>, qty => 2, buyer => Payer}),
    {ok, _} = eagent_commerce:confirm(<<"refund-shop">>, <<"r1">>,
                                      #{<<"success">> => true, <<"transaction">> => <<"0xfeed">>, <<"network">> => ?NET, <<"payer">> => Payer}),
    Before = commerce_ledger:balance(?NET, ?USDC, Me),
    {200, #{<<"refunded">> := 300, <<"refunds">> := [#{<<"receipt">> := #{<<"transaction">> := <<_/binary>>, <<"to">> := Payer}}]}} =
        Post(<<"refund-shop">>, <<"r1">>, #{<<"reason">> => <<"wrong size">>, <<"amount">> => 300}),
    %% 3.00 USD is 3 USDC, six decimals
    ?assertEqual(3_000_000, commerce_ledger:balance(?NET, ?USDC, Payer)),
    ?assertEqual(Before - 3_000_000, commerce_ledger:balance(?NET, ?USDC, Me)),
    %% in the CSV too
    {ok, 200, _, Csv} = commerce_http:call(get, url("/api/v1/commerce/sales.csv?instance=refund-shop"), [], none, 5000),
    ?assertMatch({_, _}, binary:match(Csv, <<",300\r\n">>)).

discover() ->
    %% the public catalog: what is available and where, nothing else
    {ok, 200, _, C} = commerce_http:call(get, url("/commerce/parts-shop"), [], none, 5000),
    #{<<"products">> := [#{<<"sku">> := <<"gasket">>, <<"available">> := _} = G | _], <<"protocols">> := Prs} = json:decode(C),
    ?assertNot(maps:is_key(<<"stock">>, G)),
    ?assertNot(maps:is_key(<<"pay_to">>, json:decode(C))),
    ?assertEqual(4, length(Prs)),
    {ok, 404, _, _} = commerce_http:call(get, url("/commerce/pump-buyer"), [], none, 5000),
    {ok, #{<<"products">> := [_ | _], <<"protocols">> := [#{<<"url">> := X402Url} | _]}} =
        tool(<<"pump-buyer">>, commerce_discover, #{<<"url">> => list_to_binary(url("/commerce/parts-shop"))}),
    {ok, #{<<"protocols">> := [#{<<"protocol">> := <<"ucp">>}]}} =
        tool(<<"pump-buyer">>, commerce_discover, #{<<"url">> => list_to_binary(url("/commerce/ap2-shop/ucp"))}),
    {error, _} = tool(<<"pump-buyer">>, commerce_discover, #{<<"url">> => <<"file:///etc/passwd">>}),
    %% added only when the owner approves
    {error, <<"commerce_add_seller: parts-x402 is listed already">>} =
        tool(<<"pump-buyer">>, commerce_add_seller, #{<<"name">> => <<"parts-x402">>, <<"url">> => X402Url,
                                                      <<"protocol">> => <<"x402">>, <<"note">> => <<"x">>}),
    {error, <<"commerce_add_seller: an instance without an owner", _/binary>>} =
        tool(<<"no-owner">>, commerce_add_seller, #{<<"name">> => <<"new-parts">>, <<"url">> => X402Url,
                                                    <<"protocol">> => <<"x402">>, <<"note">> => <<"x">>}),
    {ok, #{<<"status">> := <<"awaiting_approval">>} = W} =
        tool(<<"pump-buyer">>, commerce_add_seller, #{<<"name">> => <<"new-parts">>, <<"url">> => X402Url,
                                                      <<"protocol">> => <<"x402">>, <<"note">> => <<"cheaper gaskets">>}),
    Names = fun() -> {ok, #{<<"commerce">> := #{<<"buy">> := #{<<"sellers">> := Ss}}}} = device_profiles:get_profile(<<"pump-buyer">>),
                     [N || #{<<"name">> := N} <- Ss] end,
    ?assertNot(lists:member(<<"new-parts">>, Names())),
    {<<"executed">>, _} = approve(W),
    ?assert(lists:member(<<"new-parts">>, Names())),
    {ok, #{<<"amount">> := _}} = tool(<<"pump-buyer">>, commerce_quote, #{<<"seller">> => <<"new-parts">>, <<"sku">> => <<"gasket">>}).

upto_buy() ->
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"upto-shop">>, <<"name">> => <<"Upto shop">>,
        <<"commerce">> => #{<<"sell">> => #{
            <<"catalog">> => [#{<<"sku">> => <<"filter">>, <<"name">> => <<"Filter">>, <<"price">> => 200, <<"stock">> => 3}],
            <<"protocols">> => [<<"x402">>], <<"pay_to">> => ?PAY_TO, <<"upto">> => true}}}),
    {ok, #{<<"commerce">> := #{<<"buy">> := Buy} = C} = P} = device_profiles:get_profile(<<"pump-buyer">>),
    Seller = #{<<"name">> => <<"upto">>, <<"url">> => list_to_binary(url("/commerce/upto-shop/x402")), <<"protocol">> => <<"x402">>},
    {ok, _} = device_profiles:put_profile(P#{<<"commerce">> => C#{<<"buy">> => Buy#{<<"sellers">> => maps:get(<<"sellers">>, Buy) ++ [Seller]}}}),
    {error, <<"commerce_buy: up_to is for one product from an x402 seller">>} =
        tool(<<"pump-buyer">>, commerce_buy, #{<<"seller">> => <<"parts-acp">>, <<"sku">> => <<"gasket">>, <<"qty">> => 2,
                                               <<"up_to">> => true, <<"note">> => <<"x">>}),
    {ok, W} = tool(<<"pump-buyer">>, commerce_buy, #{<<"seller">> => <<"upto">>, <<"sku">> => <<"filter">>, <<"qty">> => 5,
                                                     <<"up_to">> => true, <<"note">> => <<"as many filters as they have">>}),
    {<<"executed">>, _} = approve(W),
    [#{status := <<"paid">>, qty := 3, amount := 6_000_000, approved_amount := 10_000_000}] =
        [X || #{seller := <<"upto">>} = X <- eagent_commerce:purchases(<<"pump-buyer">>)],
    [#{qty := 3, total := 600}] = eagent_commerce:sales(<<"upto-shop">>).

session_sell(Signer) ->
    Me = commerce_test_signer:account(Signer),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"session-shop">>, <<"name">> => <<"Session shop">>,
        <<"commerce">> => #{<<"sell">> => #{
            <<"catalog">> => [#{<<"sku">> => <<"reading">>, <<"name">> => <<"A sensor reading">>, <<"price">> => 1, <<"stock">> => 100}],
            <<"protocols">> => [<<"mpp">>], <<"pay_to">> => ?PAY_TO, <<"sessions">> => true}}}),
    Url = url("/commerce/session-shop/mpp"),
    Opts = #{signer => Signer, account => Me, deposit => 100_000, max_amount => 1_000_000},
    Body = {json, #{<<"sku">> => <<"reading">>}},
    Shop0 = commerce_ledger:balance(?NET, ?USDC, ?PAY_TO),
    %% 0.01 USD a reading: 10000 units; three readings
    {ok, 200, _, S1} = commerce_mpp_session:open(post, Url, Body, Opts),
    {ok, 200, _, S2} = commerce_mpp_session:next(S1, post, Body, Opts),
    {ok, 200, _, S3} = commerce_mpp_session:next(S2, post, Body, Opts),
    ?assertEqual(3, length(eagent_commerce:sales(<<"session-shop">>))),
    {ok, #{<<"paid">> := 30_000, <<"returned">> := 70_000}} = commerce_mpp_session:close(S3, Opts),
    ?assertEqual(Shop0 + 30_000, commerce_ledger:balance(?NET, ?USDC, ?PAY_TO)),
    ?assertMatch({ok, #{<<"stock">> := 97}}, eagent_commerce:product(<<"session-shop">>, <<"reading">>)).

reorder(Signer) ->
    {ok, #{<<"commerce">> := #{<<"buy">> := Buy}}} = device_profiles:get_profile(<<"pump-buyer">>),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"reseller">>, <<"name">> => <<"Reseller">>,
        <<"owner">> => #{<<"name">> => <<"Shop lead">>},
        <<"commerce">> => #{<<"sell">> => #{<<"catalog">> => [#{<<"sku">> => <<"seal">>, <<"price">> => 900, <<"stock">> => 3}],
                                            <<"protocols">> => [<<"acp">>]},
                            <<"buy">> => Buy#{<<"account">> => commerce_test_signer:account(Signer),
                                              <<"reorder">> => [#{<<"sku">> => <<"seal">>, <<"buy_sku">> => <<"gasket">>,
                                                                  <<"below">> => 2, <<"seller">> => <<"parts-acp">>, <<"qty">> => 1}]}}}),
    Sell = fun(Id) ->
               {ok, _} = eagent_commerce:reserve(<<"reseller">>, #{order => Id, product => <<"seal">>, qty => 1}),
               {ok, _} = eagent_commerce:confirm(<<"reseller">>, Id, #{<<"charge">> => <<"ch_x">>})
           end,
    Waiting = fun() -> [P || #{status := <<"awaiting_approval">>} = P <- eagent_commerce:purchases(<<"reseller">>)] end,
    Sell(<<"o1">>),                                   %% 2 left: not below
    timer:sleep(300),
    [] = eagent_commerce:purchases(<<"reseller">>),
    Sell(<<"o2">>),                                   %% 1 left: below 2, one purchase for its owner
    [#{approval := A, note := <<"reorder: seal is down to 1, below 2">>, sku := <<"gasket">>}] = wait_for(Waiting),
    Sell(<<"o3">>),                                   %% still below: no second order
    timer:sleep(300),
    ?assertEqual(1, length(eagent_commerce:purchases(<<"reseller">>))),
    {ok, #{<<"reorder">> := [#{<<"ordered">> := At}]}} = eagent_commerce:overview(<<"reseller">>),
    ?assert(is_integer(At)),
    {<<"executed">>, _} = approve(#{<<"approval">> => A}),
    %% what arrived is entered: the stock is back, the rule ready; a sale later below it orders again
    {ok, _} = eagent_commerce:execute(#{<<"op">> => <<"sell">>, <<"instance">> => <<"reseller">>, <<"sku">> => <<"seal">>,
                                        <<"change">> => #{<<"stock">> => 2}}),
    timer:sleep(300),
    {ok, #{<<"reorder">> := [#{<<"ordered">> := null}]}} = eagent_commerce:overview(<<"reseller">>),
    Sell(<<"o4">>),
    [_] = wait_for(Waiting),
    ?assertEqual(2, length(eagent_commerce:purchases(<<"reseller">>))).

wait_for(F) -> wait_for(F, 50).
wait_for(F, 0) -> F();
wait_for(F, N) -> case F() of [] -> timer:sleep(100), wait_for(F, N - 1); R -> R end.

%% -- a shop elsewhere (commerce_shop_http's contract), as an ERP would serve it -------------

%% stock and holds in ETS (erp_shop: {sku, Stock}; erp_shop_holds: {Order, Hold}; erp_shop_log: what it was asked)
erp_shop_tables() ->
    case ets:whereis(erp_shop) of
        undefined ->
            Self = self(),
            spawn(fun() -> [ets:new(T, [named_table, public, set]) || T <- [erp_shop, erp_shop_holds, erp_shop_log]],
                           Self ! ready, receive stop -> ok end end),
            receive ready -> ok end;
        _ -> ok
    end.

erp_shop(#{method := M, path := Path, headers := H, body := B}) ->
    Op = lists:last(binary:split(Path, <<"/">>, [global])),
    ets:insert(erp_shop_log, {erlang:unique_integer([monotonic]), Op, B}),
    Price = #{<<"GADGET">> => 1250},
    case maps:get(<<"authorization">>, H, <<>>) of
        <<"Bearer erp-shop-token-0123456789">> ->
            Req = case B of <<>> -> #{}; _ -> json:decode(B) end,
            case {M, Op} of
                {<<"GET">>, <<"catalog">>} ->
                    {200, #{}, #{<<"products">> => [#{<<"sku">> => S, <<"name">> => <<"Gadget">>, <<"price">> => maps:get(S, Price),
                                                     <<"currency">> => <<"USD">>, <<"decimals">> => 2, <<"available">> => N}
                                                   || {S, N} <- ets:tab2list(erp_shop)]}};
                {<<"POST">>, <<"quote">>} ->
                    #{<<"sku">> := S, <<"qty">> := Q} = Req,
                    case ets:lookup(erp_shop, S) of
                        [{_, N}] -> {200, #{}, #{<<"product">> => S, <<"name">> => <<"Gadget">>, <<"price">> => maps:get(S, Price),
                                                  <<"total">> => maps:get(S, Price) * Q, <<"currency">> => <<"USD">>,
                                                  <<"decimals">> => 2, <<"available">> => N}};
                        [] -> {404, #{}, #{<<"error">> => <<"unknown_product">>}}
                    end;
                {<<"POST">>, <<"reserve">>} ->
                    #{<<"order">> := O, <<"product">> := S, <<"qty">> := Q} = Req,
                    case {ets:lookup(erp_shop_holds, O), ets:lookup(erp_shop, S)} of
                        {[{_, Hold}], _} -> {200, #{}, Hold};                                %% the same order: the same answer
                        {[], [{_, N}]} when N >= Q ->
                            ets:insert(erp_shop, {S, N - Q}),
                            Hold = #{<<"order">> => O, <<"product">> => S, <<"qty">> => Q, <<"price">> => maps:get(S, Price),
                                     <<"total">> => maps:get(S, Price) * Q, <<"currency">> => <<"USD">>, <<"decimals">> => 2},
                            ets:insert(erp_shop_holds, {O, Hold#{<<"status">> => <<"held">>}}),
                            {200, #{}, Hold};
                        {[], [_]} -> {409, #{}, #{<<"error">> => <<"sold_out">>}};
                        {[], []} -> {409, #{}, #{<<"error">> => <<"unknown_product">>}}
                    end;
                {<<"POST">>, <<"confirm">>} ->
                    #{<<"order">> := O} = Req,
                    case ets:lookup(erp_shop_holds, O) of
                        [{_, Hold}] -> ets:insert(erp_shop_holds, {O, Hold#{<<"status">> => <<"sold">>,
                                                                             <<"receipt">> => maps:get(<<"receipt">>, Req, null)}}),
                                       {200, #{}, Hold#{<<"status">> => <<"sold">>}};
                        [] -> {409, #{}, #{<<"error">> => <<"no_hold">>}}
                    end;
                {<<"POST">>, <<"release">>} ->
                    #{<<"order">> := O} = Req,
                    _ = case ets:lookup(erp_shop_holds, O) of
                        [{_, #{<<"status">> := <<"held">>, <<"product">> := S, <<"qty">> := Q}}] ->
                            ets:update_counter(erp_shop, S, Q), ets:delete(erp_shop_holds, O);
                        _ -> ok
                    end,
                    {200, #{}, #{}};
                _ -> {404, #{}, #{<<"error">> => <<"no such call">>}}
            end;
        _ -> {401, #{}, #{<<"error">> => <<"unauthorized">>}}
    end.

remote_shop(Signer) ->
    erp_shop_tables(),
    [ets:delete_all_objects(T) || T <- [erp_shop, erp_shop_holds, erp_shop_log]],
    ets:insert(erp_shop, {<<"GADGET">>, 5}),
    os:putenv("ERP_SHOP_TOKEN", "erp-shop-token-0123456789"),
    Base = list_to_binary(url("")),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"erp-seller">>, <<"name">> => <<"ERP seller">>,
        <<"commerce">> => #{<<"sell">> => #{<<"shop">> => #{<<"url">> => <<Base/binary, "/erp-shop">>, <<"token_env">> => <<"ERP_SHOP_TOKEN">>},
                                            <<"protocols">> => [<<"x402">>, <<"acp">>], <<"pay_to">> => ?PAY_TO}}}),
    %% no catalog of its own beside a shop elsewhere
    {error, _} = device_profiles:put_profile(#{<<"id">> => <<"bad-seller">>, <<"name">> => <<"Bad">>,
        <<"commerce">> => #{<<"sell">> => #{<<"shop">> => #{<<"url">> => <<Base/binary, "/erp-shop">>},
                                            <<"catalog">> => [#{<<"sku">> => <<"x">>, <<"price">> => 1}]}}}),
    %% its catalog is the shop's
    {ok, #{<<"products">> := [#{<<"sku">> := <<"GADGET">>, <<"price">> := 1250, <<"available">> := 5}]}} =
        tool(<<"erp-seller">>, commerce_catalog, #{}),
    {ok, #{<<"products">> := [#{<<"sku">> := <<"GADGET">>}]}} = eagent_commerce:public_catalog(<<"erp-seller">>),
    %% the buyer lists the two ways to buy from it
    {ok, #{<<"commerce">> := #{<<"buy">> := Buy} = C} = P} = device_profiles:get_profile(<<"pump-buyer">>),
    New = [#{<<"name">> => <<"erp-", Pr/binary>>, <<"url">> => <<Base/binary, "/commerce/erp-seller/", Pr/binary>>, <<"protocol">> => Pr}
           || Pr <- [<<"x402">>, <<"acp">>]],
    {ok, _} = device_profiles:put_profile(P#{<<"commerce">> => C#{<<"buy">> => Buy#{<<"sellers">> => maps:get(<<"sellers">>, Buy) ++ New}}}),
    Me = commerce_test_signer:account(Signer),
    B0 = commerce_ledger:balance(?NET, ?USDC, Me),
    %% over x402: the shop holds 2, the payment settles, the shop is told it is paid
    {ok, W1} = tool(<<"pump-buyer">>, commerce_buy, #{<<"seller">> => <<"erp-x402">>, <<"sku">> => <<"GADGET">>, <<"qty">> => 2,
                                                      <<"note">> => <<"two gadgets">>}),
    {<<"executed">>, _} = approve(W1),
    ?assertEqual(B0 - 25_000_000, commerce_ledger:balance(?NET, ?USDC, Me)),
    [{_, 3}] = ets:lookup(erp_shop, <<"GADGET">>),
    [#{<<"status">> := <<"sold">>, <<"receipt">> := #{<<"transaction">> := <<"0x", _/binary>>}}] =
        [H || {_, H} <- ets:tab2list(erp_shop_holds)],
    %% recorded here too (overview, CSV): the shop's sale
    [#{shop := remote, qty := 2, total := 2500}] = eagent_commerce:sales(<<"erp-seller">>),
    %% over ACP: the same shop
    {ok, W2} = tool(<<"pump-buyer">>, commerce_buy, #{<<"seller">> => <<"erp-acp">>, <<"sku">> => <<"GADGET">>, <<"qty">> => 1,
                                                      <<"note">> => <<"one more">>}),
    {<<"executed">>, _} = approve(W2),
    [{_, 2}] = ets:lookup(erp_shop, <<"GADGET">>),
    2 = length(eagent_commerce:sales(<<"erp-seller">>)),
    %% more than the shop has: refused by it, nothing charged
    B1 = commerce_ledger:balance(?NET, ?USDC, Me),
    {ok, W3} = tool(<<"pump-buyer">>, commerce_buy, #{<<"seller">> => <<"erp-x402">>, <<"sku">> => <<"GADGET">>, <<"qty">> => 3,
                                                      <<"note">> => <<"too many">>}),
    {<<"failed">>, _} = approve(W3),
    ?assertEqual(B1, commerce_ledger:balance(?NET, ?USDC, Me)),
    [{_, 2}] = ets:lookup(erp_shop, <<"GADGET">>),
    %% its prices and stock are the shop's; so is taking goods back
    {error, <<"commerce_sell: this instance sells from another system's shop", _/binary>>} =
        tool(<<"erp-seller">>, commerce_sell, #{<<"sku">> => <<"GADGET">>, <<"price">> => 1}),
    [#{order := Acp} | _] = [S || #{receipt := #{<<"charge">> := _}} = S <- eagent_commerce:sales(<<"erp-seller">>)],
    {error, <<"restock: the goods are the shop's", _/binary>>} =
        eagent_commerce:refund(<<"erp-seller">>, Acp, #{reason => <<"x">>, by => <<"t">>, restock => 1}),
    {ok, #{refunded := 1250}} = eagent_commerce:refund(<<"erp-seller">>, Acp, #{reason => <<"returned">>, by => <<"t">>}),
    %% without its token the shop answers nothing
    os:putenv("ERP_SHOP_TOKEN", "wrong-token-000000000000"),
    {error, _} = tool(<<"erp-seller">>, commerce_catalog, #{}),
    os:unsetenv("ERP_SHOP_TOKEN").
