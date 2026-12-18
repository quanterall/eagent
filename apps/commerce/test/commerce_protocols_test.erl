%%% commerce_protocols_test.erl — each protocol from the buyer's request to the
%%% seller's sale, over HTTP on this host: x402, MPP (evm and stripe), AP2
%%% mandates, ACP checkout, UCP checkout with and without AP2. The seller is
%%% the protocol module behind a sales desk (commerce_shop_simple), as eSE
%%% runs them; settlement is the simulated test network (commerce_ledger);
%%% the buyer's keys are commerce_test_signer's.
-module(commerce_protocols_test).
-export([verify/3, settle/3]).
-include_lib("eunit/include/eunit.hrl").

-define(L, commerce_protocols_test_listener).
-define(NET, <<"eip155:84532">>).
-define(USDC, <<"0x036CbD53842c5426634e7929541eC2318f3dCF7e">>).
-define(SHOP, <<"0x209693bc6afc0c5328ba36faf03c514ef312287c">>).
-define(SECRET, <<"mpp-test-secret">>).
-define(MERCHANT, #{<<"id">> => <<"merchant_1">>, <<"name">> => <<"Parts shop">>, <<"website">> => <<"https://parts.example">>}).

protocols_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(Signer) -> [
        {"x402: 402, signed transfer, settled, receipt", fun() -> x402(Signer) end},
        {"x402: a replay, another amount, over the buyer's limit", fun() -> x402_refusals(Signer) end},
        {"MPP evm: challenge, EIP-3009 bound to it, receipt", fun() -> mpp_evm(Signer) end},
        {"MPP stripe: a payment token, captured once", fun() -> mpp_stripe(Signer) end},
        {"MPP: a tampered challenge is refused", fun() -> mpp_tampered(Signer) end},
        {"MPP evm: a buyer with no funds is told payment-insufficient", fun mpp_unfunded/0},
        {"a price the stablecoin can't pay: not over x402 or MPP evm; MPP stripe in its own currency", fun() -> not_payable(Signer) end},
        {"AP2: open and closed mandates, constraints, steps", fun() -> ap2(Signer) end},
        {"AP2: a payment mandate within its range", fun() -> ap2_payment(Signer) end},
        {"ACP: checkout session, delegated token, order", fun() -> acp(Signer) end},
        {"ACP: headers, idempotency, a token over its allowance", fun() -> acp_refusals(Signer) end},
        {"UCP: discovery, checkout, complete", fun() -> ucp(Signer) end},
        {"ACP and UCP: several items, one payment, all or nothing", fun() -> multi_item(Signer) end},
        {"a facilitator over HTTP settles x402 and MPP evm; only test networks", fun() -> facilitator_http(Signer) end},
        {"a settlement's answer lost: not failed, not paid again, the hold kept", fun() -> lost_answers(Signer) end},
        {"UCP with AP2: merchant_authorization and a checkout mandate", fun() -> ucp_ap2(Signer) end},
        {"x402 upto: signed for the most, sold what is in stock, paid that only", fun() -> upto(Signer) end},
        {"x402 upto on the ledger: never above the most, 0 moves nothing, only its facilitator", fun() -> upto_ledger(Signer) end},
        {"MPP session: a deposit, vouchers per request, a stale one refused, closed for what was used", fun() -> mpp_session(Signer) end}
     ] end}.

setup() ->
    {ok, _} = application:ensure_all_started(commerce),
    {ok, _} = application:ensure_all_started(cowboy),
    {ok, _} = application:ensure_all_started(inets),
    Signer = commerce_test_signer:new(),
    ok = commerce_ledger:fund(?NET, ?USDC, commerce_test_signer:account(Signer), 10_000_000_000),
    ok = commerce_shop_simple:put_product(#{product => <<"seal-kit">>, name => <<"Seal kit SK-3">>, price => 12_500,
                                            currency => <<"USD">>, decimals => 2, stock => 50}),
    ok = commerce_shop_simple:put_product(#{product => <<"eur-part">>, name => <<"Euro part">>, price => 1_000,
                                            currency => <<"EUR">>, decimals => 2, stock => 5}),
    ok = commerce_shop_simple:put_product(#{product => <<"bearing">>, name => <<"Bearing 6204">>, price => 4_000,
                                            currency => <<"USD">>, decimals => 2, stock => 50}),
    Ucp = #{shop => commerce_shop_simple, merchant => ?MERCHANT},
    Ap2 = #{signer => Signer, kid => <<"merchant">>, jwk => commerce_test_signer:jwk(Signer, <<"merchant">>),
            issuer_key => fun(_, _) -> {ok, commerce_test_signer:jwk(Signer, <<"user">>)} end},
    ok = commerce_shop_simple:put_product(#{product => <<"filter">>, name => <<"Filter F-1">>, price => 500,
                                            currency => <<"USD">>, decimals => 2, stock => 3}),
    Routes = [{"/x402/orders", commerce_test_http, fun x402_seller/1},
              {"/mpp-session/orders", commerce_test_http,
               fun(R) -> commerce_mpp:sell(R, commerce_shop_simple, #{realm => <<"parts.example">>, secret => ?SECRET, methods => [<<"evm">>],
                                                                     pay_to => ?SHOP, sessions => true}) end},
              {"/x402-upto/orders", commerce_test_http, fun(R) -> commerce_x402:sell(R, commerce_shop_simple, #{pay_to => ?SHOP, upto => true}) end},
              {"/mpp/orders/:method", commerce_test_http, fun mpp_seller/1},
              {"/acp/[...]", commerce_test_http, fun(R) -> commerce_acp:handle(R, #{base => <<"/acp">>, merchant => #{id => <<"merchant_1">>}}) end},
              {"/psp/agentic_commerce/delegate_payment", commerce_test_http, fun(R) -> commerce_acp:handle_delegate(R, #{}) end},
              {"/ucp/[...]", commerce_test_http, fun(R) -> commerce_ucp:handle(R, Ucp#{endpoint => url("/ucp")}) end},
              {"/facilitator/:op", commerce_test_http, fun facilitator/1},
              {"/ucp-ap2/[...]", commerce_test_http, fun(R) -> commerce_ucp:handle(R, Ucp#{endpoint => url("/ucp-ap2"), ap2 => Ap2}) end}],
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', Routes}])}}),
    Signer.

cleanup(_) ->
    cowboy:stop_listener(?L),
    application:stop(commerce).

url(Path) -> list_to_binary("http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ Path).
u(Path) -> binary_to_list(url(Path)).

balance(Who) -> commerce_ledger:balance(?NET, ?USDC, Who).

%% -- x402 ------------------------------------------------------------------------------------

%% the seller: POST /x402/orders {"sku", "qty"}, commerce_x402:sell/3
x402_seller(R) -> commerce_x402:sell(R, commerce_shop_simple, #{pay_to => ?SHOP, resource_base => url("/x402")}).

x402(Signer) ->
    Me = commerce_test_signer:account(Signer),
    {B0, S0} = {balance(Me), balance(?SHOP)},
    {ok, 201, #{<<"order">> := _}, Settle} =
        commerce_x402:pay(post, u("/x402/orders"), {json, #{<<"sku">> => <<"seal-kit">>, <<"qty">> => 2}},
                          #{signer => Signer, account => Me, max_amount => 300_000_000}),
    ?assertMatch(#{<<"success">> := true, <<"network">> := ?NET, <<"transaction">> := <<"0x", _/binary>>}, Settle),
    ?assertEqual(string:lowercase(Me), maps:get(<<"payer">>, Settle)),
    %% 250.00 USD in USDC's six decimals
    ?assertEqual({B0 - 250_000_000, S0 + 250_000_000}, {balance(Me), balance(?SHOP)}).

x402_refusals(Signer) ->
    Me = commerce_test_signer:account(Signer),
    %% over the buyer's own limit: nothing is signed
    ?assertMatch({error, {no_acceptable_requirement, _}},
                 commerce_x402:pay(post, u("/x402/orders"), {json, #{<<"sku">> => <<"seal-kit">>, <<"qty">> => 3}},
                                   #{signer => Signer, account => Me, max_amount => 300_000_000})),
    %% the same signed payload twice: the second is refused, stock given back
    {ok, Quote} = commerce_shop_simple:quote(<<"bearing">>, 1),
    Req = commerce_x402:requirements(Quote, #{pay_to => ?SHOP}),
    Payload = signed_x402(Signer, Req),
    Hdr = [{"payment-signature", binary_to_list(commerce_x402:encode(Payload))}],
    Body = {json, #{<<"sku">> => <<"bearing">>, <<"qty">> => 1}},
    {ok, 201, _, _} = commerce_http:call(post, u("/x402/orders"), Hdr, Body, 5000),
    {ok, #{available := Av}} = commerce_shop_simple:quote(<<"bearing">>, 1),
    {ok, 402, _, B2} = commerce_http:call(post, u("/x402/orders"), Hdr, Body, 5000),
    ?assertMatch(#{<<"error">> := _}, json:decode(B2)),
    ?assertMatch({ok, #{available := Av}}, commerce_shop_simple:quote(<<"bearing">>, 1)),
    %% signed for 1 bearing, presented for 2: not what is asked
    {ok, 402, _, _} = commerce_http:call(post, u("/x402/orders"), [{"payment-signature", binary_to_list(commerce_x402:encode(signed_x402(Signer, Req)))}],
                                         {json, #{<<"sku">> => <<"bearing">>, <<"qty">> => 2}}, 5000).

signed_x402(Signer, #{<<"payTo">> := To, <<"amount">> := A} = Req) ->
    Now = erlang:system_time(second),
    Auth = #{<<"from">> => commerce_test_signer:account(Signer), <<"to">> => To, <<"value">> => A,
             <<"validAfter">> => integer_to_binary(Now - 60), <<"validBefore">> => integer_to_binary(Now + 120),
             <<"nonce">> => <<"0x", (binary:encode_hex(crypto:strong_rand_bytes(32), lowercase))/binary>>},
    Dom = #{name => <<"USDC">>, version => <<"2">>, chainId => 84532, verifyingContract => ?USDC},
    {ok, Sig} = commerce_signer:sign_typed_data(Signer, commerce_eip712:transfer_typed_data(Dom, Auth), maps:get(<<"from">>, Auth)),
    #{<<"x402Version">> => 2, <<"accepted">> => Req, <<"payload">> => #{<<"signature">> => Sig, <<"authorization">> => Auth}}.

%% -- MPP ---------------------------------------------------------------------------------------

%% the seller: POST /mpp/orders/:method {"sku", "qty"}, commerce_mpp:sell/3
mpp_seller(#{path := P} = R) ->
    Method = lists:last(binary:split(P, <<"/">>, [global])),
    commerce_mpp:sell(R, commerce_shop_simple, #{realm => <<"parts.example">>, secret => ?SECRET, method => Method,
                                                pay_to => ?SHOP, network_id => <<"merchant_1">>}).

mpp_evm(Signer) ->
    Me = commerce_test_signer:account(Signer),
    {B0, S0} = {balance(Me), balance(?SHOP)},
    {ok, 200, _, Receipt} = commerce_mpp:pay(post, u("/mpp/orders/evm"), {json, #{<<"sku">> => <<"bearing">>, <<"qty">> => 3}},
                                             #{signer => Signer, account => Me, max_amount => 200_000_000}),
    ?assertMatch(#{<<"status">> := <<"success">>, <<"method">> := <<"evm">>, <<"reference">> := <<"0x", _/binary>>}, Receipt),
    ?assertEqual({B0 - 120_000_000, S0 + 120_000_000}, {balance(Me), balance(?SHOP)}).

mpp_stripe(Signer) ->
    {ok, 200, _, #{<<"method">> := <<"stripe">>, <<"reference">> := <<"ch_test_", _/binary>>}} =
        commerce_mpp:pay(post, u("/mpp/orders/stripe"), {json, #{<<"sku">> => <<"bearing">>, <<"qty">> => 1}},
                         #{signer => Signer, max_amount => 10_000, methods => [<<"stripe">>]}),
    %% the buyer's limit holds: nothing paid
    ?assertMatch({error, {no_acceptable_challenge, _}},
                 commerce_mpp:pay(post, u("/mpp/orders/stripe"), {json, #{<<"sku">> => <<"bearing">>, <<"qty">> => 3}},
                                  #{signer => Signer, max_amount => 10_000, methods => [<<"stripe">>]})).

mpp_tampered(Signer) ->
    Body = {json, #{<<"sku">> => <<"bearing">>, <<"qty">> => 1}},
    {ok, 402, H, _} = commerce_http:call(post, u("/mpp/orders/stripe"), [], Body, 5000),
    [C] = commerce_mpp:parse_challenges(maps:get(<<"www-authenticate">>, H)),
    %% a cheaper request under the same id: the binding fails
    Cheap = commerce_b64:url(commerce_jcs:encode((json:decode(commerce_b64:unurl(maps:get(<<"request">>, C))))#{<<"amount">> => <<"1">>})),
    {ok, #{<<"token">> := Tok}} = commerce_signer:payment_token(Signer, #{<<"amount">> => 1, <<"currency">> => <<"usd">>}),
    Cred = #{<<"challenge">> => C#{<<"request">> => Cheap}, <<"payload">> => #{<<"spt">> => Tok}},
    {ok, 402, _, B} = commerce_http:call(post, u("/mpp/orders/stripe"), [{"authorization", binary_to_list(commerce_mpp:credential_header(Cred))}],
                                         Body, 5000),
    ?assertMatch(#{<<"type">> := <<"https://paymentauth.org/problems/invalid-challenge">>}, json:decode(B)).

%% -- AP2 ----------------------------------------------------------------------------------------

ap2(Signer) ->
    {ok, Quote} = commerce_shop_simple:quote(<<"seal-kit">>, 1),
    Checkout = commerce_ap2:offer(Quote, #{merchant => ?MERCHANT}),
    {ok, CJ} = commerce_ap2:checkout_jwt(Checkout, Signer, <<"merchant">>),
    UserKey = fun(_, _) -> {ok, commerce_test_signer:jwk(Signer, <<"user">>)} end,
    %% the person approves an open mandate for the agent's key: this merchant, one seal kit
    Open = fun(Constraints) ->
        {ok, T} = commerce_ap2:open(#{<<"vct">> => <<"mandate.checkout.open.1">>, <<"constraints">> => Constraints},
                                    commerce_test_signer:jwk(Signer, <<"agent">>), #{signer => Signer, key => <<"user">>}),
        T
    end,
    Allowed = #{<<"type">> => <<"checkout.allowed_merchants">>, <<"allowed">> => [?MERCHANT]},
    Items = #{<<"type">> => <<"checkout.line_items">>,
              <<"items">> => [#{<<"id">> => <<"kit">>, <<"quantity">> => 1, <<"acceptable_items">> => [#{<<"id">> => <<"seal-kit">>}]}]},
    Close = fun(O) ->
        {ok, M} = commerce_ap2:close(O, #{<<"vct">> => <<"mandate.checkout.1">>, <<"checkout_hash">> => commerce_ap2:checkout_hash(CJ)},
                                     [{<<"checkout_jwt">>, CJ}], #{signer => Signer, key => <<"agent">>, aud => <<"merchant_1">>}),
        M
    end,
    Mandate = Close(Open([Allowed, Items])),
    {ok, #{closed := #{<<"vct">> := <<"mandate.checkout.1">>}, open := [_]}} =
        commerce_ap2:verify_checkout(Mandate, CJ, #{issuer_key => UserKey, aud => <<"merchant_1">>}),
    %% for another checkout; another audience; a constraint the checkout breaks; one nobody knows
    {ok, Other} = commerce_ap2:checkout_jwt(Checkout#{<<"total_price">> => 1.0}, Signer, <<"merchant">>),
    ?assertEqual({error, <<"invalid_mandate">>}, commerce_ap2:verify_checkout(Mandate, Other, #{issuer_key => UserKey})),
    ?assertEqual({error, <<"invalid_mandate">>}, commerce_ap2:verify_checkout(Mandate, CJ, #{issuer_key => UserKey, aud => <<"x">>})),
    Socks = Items#{<<"items">> => [#{<<"id">> => <<"s">>, <<"quantity">> => 1, <<"acceptable_items">> => [#{<<"id">> => <<"socks">>}]}]},
    ?assertEqual({error, <<"invalid_mandate">>}, commerce_ap2:verify_checkout(Close(Open([Socks])), CJ, #{issuer_key => UserKey})),
    ?assertEqual({error, <<"unresolved_constraint">>},
                 commerce_ap2:verify_checkout(Close(Open([#{<<"type">> => <<"checkout.unknown">>}])), CJ, #{issuer_key => UserKey})),
    %% signed by a key the person never endorsed
    {ok, Forged} = commerce_ap2:close(Open([Allowed]), #{<<"vct">> => <<"mandate.checkout.1">>,
                                                         <<"checkout_hash">> => commerce_ap2:checkout_hash(CJ)},
                                      [{<<"checkout_jwt">>, CJ}], #{signer => Signer, key => <<"merchant">>}),
    ?assertEqual({error, <<"invalid_credential">>}, commerce_ap2:verify_checkout(Forged, CJ, #{issuer_key => UserKey})),
    %% the person signs the closed mandate directly (human present)
    {ok, Direct} = commerce_ap2:close(none, #{<<"vct">> => <<"mandate.checkout.1">>, <<"checkout_hash">> => commerce_ap2:checkout_hash(CJ)},
                                      [{<<"checkout_jwt">>, CJ}], #{signer => Signer, key => <<"user">>}),
    {ok, #{open := []}} = commerce_ap2:verify_checkout(Direct, CJ, #{issuer_key => UserKey}),
    %% through a sales desk: verified, then the payment token captured
    {ok, #{<<"token">> := Tok}} = commerce_signer:payment_token(Signer, #{<<"amount">> => 12_500, <<"currency">> => <<"usd">>,
                                                                         <<"merchant">> => <<"merchant_1">>}),
    Steps = commerce_ap2:steps(#{checkout_mandate => Mandate, credential => Tok},
                               #{checkout_jwt => CJ, issuer_key => UserKey, merchant => ?MERCHANT,
                                 amount => #{<<"amount">> => 12_500, <<"currency">> => <<"USD">>}}),
    {ok, #{receipt := #{charge := <<"ch_test_", _/binary>>, checkout_reference := Ref}}} =
        commerce_shop:buy(commerce_shop_simple, #{order => <<"ap2-1">>, product => <<"seal-kit">>, qty => 1}, Steps),
    %% a signed Checkout Receipt for it
    {ok, Rcpt} = commerce_ap2:receipt(checkout, #{<<"iss">> => <<"merchant_1">>, <<"reference">> => Ref, <<"order_id">> => <<"ap2-1">>},
                                      Signer, <<"merchant">>),
    ?assertMatch({ok, _, #{<<"status">> := <<"Success">>, <<"reference">> := Ref}},
                 commerce_jws:verify(Rcpt, commerce_test_signer:jwk(Signer, <<"merchant">>))).

ap2_payment(Signer) ->
    UserKey = fun(_, _) -> {ok, commerce_test_signer:jwk(Signer, <<"user">>)} end,
    {ok, Open} = commerce_ap2:open(#{<<"vct">> => <<"mandate.payment.open.1">>,
                                     <<"constraints">> => [#{<<"type">> => <<"payment.amount_range">>, <<"max">> => 20_000,
                                                             <<"currency">> => <<"USD">>},
                                                           #{<<"type">> => <<"payment.allowed_payees">>, <<"allowed">> => [?MERCHANT]}]},
                                   commerce_test_signer:jwk(Signer, <<"agent">>), #{signer => Signer, key => <<"user">>}),
    Pay = fun(Amount) ->
        {ok, M} = commerce_ap2:close(Open, #{<<"vct">> => <<"mandate.payment.1">>, <<"transaction_id">> => <<"h1">>,
                                             <<"payee">> => ?MERCHANT, <<"payment_amount">> => #{<<"amount">> => Amount, <<"currency">> => <<"USD">>},
                                             <<"payment_instrument">> => #{<<"id">> => <<"card_1">>, <<"type">> => <<"card">>}},
                                     [], #{signer => Signer, key => <<"agent">>}),
        M
    end,
    {ok, _} = commerce_ap2:verify_payment(Pay(12_500), #{issuer_key => UserKey, checkout_hash => <<"h1">>, payee => ?MERCHANT,
                                                         amount => #{<<"amount">> => 12_500, <<"currency">> => <<"USD">>}}),
    ?assertEqual({error, <<"invalid_mandate">>}, commerce_ap2:verify_payment(Pay(25_000), #{issuer_key => UserKey})),
    ?assertEqual({error, <<"invalid_mandate">>}, commerce_ap2:verify_payment(Pay(12_500), #{issuer_key => UserKey, checkout_hash => <<"h2">>})).

%% -- ACP -------------------------------------------------------------------------------------------

acp(Signer) ->
    {ok, #{<<"status">> := <<"completed">>, <<"order">> := #{<<"id">> := <<"ord_cs_", _/binary>>, <<"checkout_session_id">> := Id}} = S} =
        commerce_acp:buy(u("/acp"), [{<<"bearing">>, 2}], #{signer => Signer, max_amount => 10_000, merchant_id => <<"merchant_1">>}),
    ?assertMatch([#{<<"type">> := <<"subtotal">>, <<"amount">> := 8000}, #{<<"type">> := <<"total">>, <<"amount">> := 8000}],
                 maps:get(<<"totals">>, S)),
    {ok, #{<<"status">> := <<"completed">>}} = commerce_acp:get(u("/acp"), Id, #{}),
    %% a PSP's delegated payment: a vault token scoped by its allowance
    {ok, #{<<"id">> := Vt}} = commerce_http:request(post, u("/psp/agentic_commerce/delegate_payment"), [],
        {json, #{<<"payment_method">> => #{<<"type">> => <<"card">>}, <<"risk_signals">> => [], <<"metadata">> => #{},
                 <<"allowance">> => #{<<"reason">> => <<"one_time">>, <<"max_amount">> => 5000, <<"currency">> => <<"usd">>,
                                      <<"checkout_session_id">> => <<"cs_x">>, <<"merchant_id">> => <<"merchant_1">>,
                                      <<"expires_at">> => <<"2099-01-01T00:00:00Z">>}}}, 5000),
    ?assertMatch({ok, #{amount := 5000}}, commerce_ledger:token(Vt)).

acp_refusals(Signer) ->
    Url = u("/acp/checkout_sessions"),
    Body = {json, #{<<"items">> => [#{<<"id">> => <<"bearing">>, <<"quantity">> => 1}]}},
    {ok, 400, _, B1} = commerce_http:call(post, Url, [{"idempotency-key", "k1"}], Body, 5000),
    ?assertMatch(#{<<"code">> := <<"api_version_required">>}, json:decode(B1)),
    V = {"api-version", "2026-04-17"},
    {ok, 400, _, B2} = commerce_http:call(post, Url, [V], Body, 5000),
    ?assertMatch(#{<<"code">> := <<"idempotency_key_required">>}, json:decode(B2)),
    %% the same key: the same session; with another body: 409
    {ok, 201, _, S1} = commerce_http:call(post, Url, [V, {"idempotency-key", "k2"}], Body, 5000),
    {ok, 201, _, S1} = commerce_http:call(post, Url, [V, {"idempotency-key", "k2"}], Body, 5000),
    {ok, 409, _, B3} = commerce_http:call(post, Url, [V, {"idempotency-key", "k2"}],
                                          {json, #{<<"items">> => [#{<<"id">> => <<"seal-kit">>}]}}, 5000),
    ?assertMatch(#{<<"code">> := <<"idempotency_conflict">>}, json:decode(B3)),
    %% a token for less than the total: declined, nothing sold, the session open
    #{<<"id">> := Id} = json:decode(S1),
    {ok, #{<<"token">> := Tok}} = commerce_signer:payment_token(Signer, #{<<"amount">> => 100, <<"currency">> => <<"usd">>,
                                                                         <<"merchant">> => <<"merchant_1">>}),
    {ok, #{available := Av}} = commerce_shop_simple:quote(<<"bearing">>, 1),
    {ok, #{<<"status">> := <<"ready_for_payment">>, <<"messages">> := [#{<<"code">> := <<"payment_declined">>}]}} =
        commerce_acp:complete(u("/acp"), Id, #{<<"payment_data">> => #{<<"handler_id">> => <<"commerce_test_tokens">>,
            <<"instrument">> => #{<<"type">> => <<"card">>, <<"credential">> => #{<<"type">> => <<"spt">>, <<"token">> => Tok}}}}, #{}),
    ?assertMatch({ok, #{available := Av}}, commerce_shop_simple:quote(<<"bearing">>, 1)),
    %% a limit in another currency: canceled, nothing asked of the signer
    ?assertMatch({error, {other_currency, <<"usd">>}},
                 commerce_acp:buy(u("/acp"), [{<<"bearing">>, 1}], #{signer => Signer, max_amount => 10_000, currency => <<"eur">>})),
    ?assertMatch({error, {other_currency, <<"USD">>}},
                 commerce_ucp:buy(u("/ucp"), [{<<"bearing">>, 1}], #{signer => Signer, max_amount => 10_000, currency => <<"eur">>})),
    %% over the agent's own limit: canceled before any token is asked for
    ?assertMatch({error, {over_limit, 4000}},
                 commerce_acp:buy(u("/acp"), [{<<"bearing">>, 1}], #{signer => Signer, max_amount => 100, merchant_id => <<"merchant_1">>})).

%% -- UCP --------------------------------------------------------------------------------------------

ucp(Signer) ->
    {ok, #{<<"ucp">> := #{<<"services">> := #{<<"dev.ucp.shopping">> := [_]},
                          <<"capabilities">> := Caps}}} = commerce_ucp:discover(u("/ucp"), #{}),
    ?assertEqual([<<"dev.ucp.shopping.checkout">>], maps:keys(Caps)),
    {ok, #{<<"status">> := <<"completed">>, <<"order">> := #{<<"id">> := <<"ord_chk_", _/binary>>}}} =
        commerce_ucp:buy(u("/ucp"), [{<<"seal-kit">>, 1}], #{signer => Signer, max_amount => 20_000, merchant_id => <<"merchant_1">>}),
    %% no UCP-Agent: refused
    {ok, 400, _, _} = commerce_http:call(post, u("/ucp/checkout-sessions"), [],
                                         {json, #{<<"line_items">> => [#{<<"item">> => #{<<"id">> => <<"seal-kit">>}}]}}, 5000),
    %% nothing to sell: no checkout, an error envelope
    {ok, #{<<"ucp">> := #{<<"status">> := <<"error">>}, <<"messages">> := [#{<<"code">> := <<"not_found">>}]}} =
        commerce_ucp:create(u("/ucp"), #{<<"line_items">> => [#{<<"item">> => #{<<"id">> => <<"nothing">>}}]}, #{}).

ucp_ap2(Signer) ->
    Opts = #{signer => Signer, max_amount => 20_000, merchant_id => <<"merchant_1">>, mandate_key => <<"user">>},
    {ok, #{<<"keys">> := [#{<<"kid">> := <<"merchant">>}], <<"ucp">> := #{<<"capabilities">> := Caps}}} =
        commerce_ucp:discover(u("/ucp-ap2"), #{}),
    ?assert(maps:is_key(<<"dev.ucp.common.payment.ap2_mandate">>, Caps)),
    %% the person signs the closed Checkout Mandate (the business trusts the user's key)
    {ok, #{<<"status">> := <<"completed">>}} = commerce_ucp:buy(u("/ucp-ap2"), [{<<"seal-kit">>, 1}], Opts),
    %% the agent's own key, never endorsed: the business refuses, nothing sold
    {ok, #{<<"status">> := <<"ready_for_complete">>, <<"messages">> := [#{<<"code">> := <<"invalid_credential">>}]}} =
        commerce_ucp:buy(u("/ucp-ap2"), [{<<"seal-kit">>, 1}], Opts#{mandate_key => <<"agent">>}),
    %% with an open mandate for the agent's key, the agent closes it
    {ok, OpenM} = commerce_ap2:open(#{<<"vct">> => <<"mandate.checkout.open.1">>,
                                      <<"constraints">> => [#{<<"type">> => <<"checkout.allowed_merchants">>,
                                                              <<"allowed">> => [?MERCHANT]}]},
                                    commerce_test_signer:jwk(Signer, <<"agent">>), #{signer => Signer, key => <<"user">>}),
    %% the UCP checkout names no merchant object: the allowed-merchant constraint can't be met there
    {ok, #{<<"messages">> := [#{<<"code">> := <<"invalid_mandate">>}]}} =
        commerce_ucp:buy(u("/ucp-ap2"), [{<<"seal-kit">>, 1}], Opts#{mandate_key => <<"agent">>, open_checkout => OpenM}).

%% a signer that makes the whole payload (eSE's ese_signer contract)
payload_signer_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(Signer) -> [{"x402 with a payload signer", fun() ->
        Me = commerce_test_signer:account(Signer),
        Good = fun(Accepted, Resource) -> {ok, (signed_x402(Signer, Accepted))#{<<"resource">> => Resource}} end,
        {ok, 201, _, #{<<"success">> := true}} =
            commerce_x402:pay(post, u("/x402/orders"), {json, #{<<"sku">> => <<"bearing">>, <<"qty">> => 1}},
                              #{payload_signer => Good, account => Me, max_amount => 100_000_000}),
        %% it signed another payee: not sent
        Bad = fun(Accepted, _) -> {ok, signed_x402(Signer, Accepted#{<<"payTo">> => <<"0x0000000000000000000000000000000000000001">>})} end,
        ?assertEqual({error, signed_something_else},
                     commerce_x402:pay(post, u("/x402/orders"), {json, #{<<"sku">> => <<"bearing">>, <<"qty">> => 1}},
                                       #{payload_signer => Bad, account => Me, max_amount => 100_000_000}))
    end}] end}.

not_payable(Signer) ->
    Body = {json, #{<<"sku">> => <<"eur-part">>, <<"qty">> => 1}},
    {ok, 409, _, B1} = commerce_http:call(post, u("/x402/orders"), [], Body, 5000),
    ?assertMatch(#{<<"reason">> := <<"currency EUR is not paid in this stablecoin">>}, json:decode(B1)),
    {ok, 409, _, _} = commerce_http:call(post, u("/mpp/orders/evm"), [], Body, 5000),
    %% a card token charges euros as euros
    {ok, 200, _, #{<<"method">> := <<"stripe">>}} =
        commerce_mpp:pay(post, u("/mpp/orders/stripe"), Body, #{signer => Signer, max_amount => 1_000, methods => [<<"stripe">>]}).

multi_item(Signer) ->
    Stock = fun(Sku) -> {ok, #{available := A}} = commerce_shop_simple:quote(Sku, 1), A end,
    {B0, K0} = {Stock(<<"bearing">>), Stock(<<"seal-kit">>)},
    %% bearing named twice: one line of 3
    {ok, #{<<"status">> := <<"completed">>, <<"line_items">> := [_, _], <<"totals">> := Totals}} =
        commerce_acp:buy(u("/acp"), [{<<"bearing">>, 2}, {<<"seal-kit">>, 1}, {<<"bearing">>, 1}],
                         #{signer => Signer, max_amount => 30_000, merchant_id => <<"merchant_1">>}),
    ?assertMatch([_, #{<<"type">> := <<"total">>, <<"amount">> := 24_500}], Totals),
    ?assertEqual({B0 - 3, K0 - 1}, {Stock(<<"bearing">>), Stock(<<"seal-kit">>)}),
    {ok, #{<<"status">> := <<"completed">>}} =
        commerce_ucp:buy(u("/ucp"), [{<<"bearing">>, 1}, {<<"seal-kit">>, 1}], #{signer => Signer, max_amount => 20_000}),
    ?assertEqual({B0 - 4, K0 - 2}, {Stock(<<"bearing">>), Stock(<<"seal-kit">>)}),
    %% ACP: a line more than the stock: nothing sold, the other line's stock as it was
    {ok, #{<<"id">> := Id}} = commerce_acp:create(u("/acp"), #{<<"line_items">> => [#{<<"id">> => <<"seal-kit">>, <<"quantity">> => 1},
                                                                                  #{<<"id">> => <<"bearing">>, <<"quantity">> => 1000}]}, #{}),
    {ok, #{<<"token">> := Tok}} = commerce_signer:payment_token(Signer, #{<<"amount">> => 10_000_000, <<"currency">> => <<"usd">>}),
    {ok, #{<<"status">> := <<"ready_for_payment">>, <<"messages">> := [#{<<"code">> := <<"out_of_stock">>}]}} =
        commerce_acp:complete(u("/acp"), Id, #{<<"payment_data">> => #{<<"handler_id">> => <<"commerce_test_tokens">>,
            <<"instrument">> => #{<<"type">> => <<"card">>, <<"credential">> => #{<<"type">> => <<"spt">>, <<"token">> => Tok}}}}, #{}),
    ?assertEqual({B0 - 4, K0 - 2}, {Stock(<<"bearing">>), Stock(<<"seal-kit">>)}),
    %% UCP says so when the checkout is made
    {ok, #{<<"messages">> := [#{<<"code">> := <<"out_of_stock">>}]}} =
        commerce_ucp:create(u("/ucp"), #{<<"line_items">> => [#{<<"item">> => #{<<"id">> => <<"seal-kit">>}},
                                                              #{<<"item">> => #{<<"id">> => <<"bearing">>}, <<"quantity">> => 1000}]}, #{}).

%% an x402 facilitator, as https://x402.org/facilitator answers: its checks are the ledger's
facilitator(#{path := P, body := B}) ->
    Drop = persistent_term:get(drop_settle, false),
    case lists:last(binary:split(P, <<"/">>, [global])) of
        %% a settle whose answer is lost (the switch in lost_answers/1)
        <<"settle">> when Drop -> {502, #{}, #{}};
        <<"supported">> -> {200, #{}, #{<<"kinds">> => [#{<<"x402Version">> => 2, <<"scheme">> => <<"exact">>, <<"network">> => ?NET}]}};
        Op ->
            #{<<"x402Version">> := 2, <<"paymentPayload">> := #{<<"payload">> := #{<<"authorization">> := Au, <<"signature">> := Sig}},
              <<"paymentRequirements">> := #{<<"network">> := N, <<"asset">> := As, <<"payTo">> := To, <<"amount">> := A}} = json:decode(B),
            T = #{network => N, asset => As, pay_to => To, amount => A, authorization => Au, signature => Sig},
            case Op of
                <<"verify">> ->
                    case commerce_ledger:verify_transfer(T, #{}) of
                        {ok, Payer} -> {200, #{}, #{<<"isValid">> => true, <<"payer">> => Payer}};
                        {error, W} -> {200, #{}, #{<<"isValid">> => false, <<"invalidReason">> => W}}
                    end;
                <<"settle">> ->
                    case commerce_ledger:settle_transfer(T, #{}) of
                        %% its transaction ids marked, to tell its settlements from the local ledger's
                        {ok, #{transaction := <<"0x", Tx/binary>>, payer := Payer}} ->
                            {200, #{}, #{<<"success">> => true, <<"transaction">> => <<"0xfac", Tx/binary>>, <<"network">> => N, <<"payer">> => Payer}};
                        {error, W} -> {200, #{}, #{<<"success">> => false, <<"errorReason">> => W, <<"transaction">> => <<>>, <<"network">> => N}}
                    end
            end
    end.

facilitator_http(Signer) ->
    Me = commerce_test_signer:account(Signer),
    os:putenv("COMMERCE_FACILITATOR_URL", u("/facilitator")),
    try
        ?assertMatch({ok, [#{<<"scheme">> := <<"exact">>, <<"network">> := ?NET}]}, commerce_rails:supported()),
        B0 = balance(Me),
        {ok, 201, _, #{<<"success">> := true, <<"transaction">> := <<"0xfac", _/binary>>}} =
            commerce_x402:pay(post, u("/x402/orders"), {json, #{<<"sku">> => <<"bearing">>, <<"qty">> => 1}},
                              #{signer => Signer, account => Me, max_amount => 100_000_000}),
        {ok, 200, _, #{<<"method">> := <<"evm">>, <<"reference">> := <<"0xfac", _/binary>>}} =
            commerce_mpp:pay(post, u("/mpp/orders/evm"), {json, #{<<"sku">> => <<"bearing">>, <<"qty">> => 1}},
                             #{signer => Signer, account => Me, max_amount => 100_000_000, methods => [<<"evm">>]}),
        %% both settled by the facilitator, over HTTP (its marked transaction ids above)
        ?assertEqual(B0 - 2 * 40_000_000, balance(Me)),
        %% only test networks, whatever is asked
        os:putenv("COMMERCE_NETWORKS", "eip155:8453, eip155:84532"),
        ?assertEqual([?NET], commerce_rails:networks())
    after
        os:unsetenv("COMMERCE_FACILITATOR_URL"),
        os:unsetenv("COMMERCE_NETWORKS")
    end.

%% a settlement backend whose token captures lose their answer
verify(token, _, _) -> ok.
settle(token, _, _) -> {unknown, answer_lost}.

lost_answers(Signer) ->
    Me = commerce_test_signer:account(Signer),
    Avail = fun(Sku) -> {ok, #{available := A}} = commerce_shop_simple:quote(Sku, 1), A end,
    os:putenv("COMMERCE_FACILITATOR_URL", u("/facilitator")),
    persistent_term:put(drop_settle, true),
    try
        A0 = Avail(<<"bearing">>),
        %% x402: the seller says 504 (no new 402), the buyer: unknown, not refused
        {error, {outcome_unknown, {http, 504, #{<<"error">> := <<"payment_outcome_unknown">>}}}} =
            commerce_x402:pay(post, u("/x402/orders"), {json, #{<<"sku">> => <<"bearing">>, <<"qty">> => 1}},
                              #{signer => Signer, account => Me, max_amount => 100_000_000}),
        %% MPP evm: the same, and no new challenge
        {error, {outcome_unknown, {http, 504, _}}} =
            commerce_mpp:pay(post, u("/mpp/orders/evm"), {json, #{<<"sku">> => <<"bearing">>, <<"qty">> => 1}},
                             #{signer => Signer, account => Me, max_amount => 100_000_000, methods => [<<"evm">>]}),
        %% both still held for a person to settle or let go
        ?assertEqual(A0 - 2, Avail(<<"bearing">>))
    after
        persistent_term:erase(drop_settle),
        os:unsetenv("COMMERCE_FACILITATOR_URL")
    end,
    %% ACP: a token capture whose answer is lost: complete_in_progress, and no second completion
    application:set_env(commerce, backend, {module, ?MODULE}),
    try
        {ok, #{<<"id">> := Id, <<"status">> := <<"complete_in_progress">>,
               <<"messages">> := [#{<<"code">> := <<"intervention_required">>}]}} =
            commerce_acp:buy(u("/acp"), [{<<"bearing">>, 1}], #{signer => Signer, max_amount => 10_000, merchant_id => <<"merchant_1">>}),
        {ok, #{<<"token">> := Tok}} = commerce_signer:payment_token(Signer, #{<<"amount">> => 10_000, <<"currency">> => <<"usd">>}),
        {error, {http, 400, #{<<"code">> := <<"invalid_state">>}}} =
            commerce_acp:complete(u("/acp"), Id, #{<<"payment_data">> => #{<<"handler_id">> => <<"x">>,
                <<"instrument">> => #{<<"type">> => <<"card">>, <<"credential">> => #{<<"type">> => <<"spt">>, <<"token">> => Tok}}}}, #{})
    after
        application:set_env(commerce, backend, local)
    end.

mpp_unfunded() ->
    Poor = commerce_test_signer:new(),
    {error, {payment_refused, 402, #{<<"type">> := <<"https://paymentauth.org/problems/payment-insufficient">>}}} =
        commerce_mpp:pay(post, u("/mpp/orders/evm"), {json, #{<<"sku">> => <<"bearing">>, <<"qty">> => 1}},
                         #{signer => Poor, account => commerce_test_signer:account(Poor), max_amount => 100_000_000,
                           methods => [<<"evm">>]}).

%% -- x402 upto -----------------------------------------------------------------------------

upto(Signer) ->
    Me = commerce_test_signer:account(Signer),
    {B0, S0} = {balance(Me), balance(?SHOP)},
    %% the offer has both; asked for 5, 3 in stock: 3 sold, paid 3 x 5.00 USD
    {ok, 402, H, _} = commerce_http:call(post, u("/x402-upto/orders"), [], {json, #{<<"sku">> => <<"filter">>, <<"qty">> => 5}}, 5000),
    #{<<"accepts">> := [#{<<"scheme">> := <<"exact">>}, #{<<"scheme">> := <<"upto">>, <<"amount">> := <<"25000000">>,
                                                          <<"extra">> := #{<<"facilitatorAddress">> := _}}]} =
        commerce_x402:decode(maps:get(<<"payment-required">>, H)),
    {ok, 201, #{<<"qty">> := 3, <<"asked">> := 5}, #{<<"amount">> := <<"15000000">>, <<"transaction">> := <<"0x", _/binary>>}} =
        commerce_x402:pay(post, u("/x402-upto/orders"), {json, #{<<"sku">> => <<"filter">>, <<"qty">> => 5}},
                          #{signer => Signer, account => Me, max_amount => 25_000_000, scheme => upto}),
    ?assertEqual({B0 - 15_000_000, S0 + 15_000_000}, {balance(Me), balance(?SHOP)}),
    %% the buyer's limit is on the most it signs
    {error, {no_acceptable_requirement, _}} =
        commerce_x402:pay(post, u("/x402-upto/orders"), {json, #{<<"sku">> => <<"bearing">>, <<"qty">> => 5}},
                          #{signer => Signer, account => Me, max_amount => 1_000_000, scheme => upto}),
    %% a seller not selling upto refuses it
    {error, {no_acceptable_requirement, _}} =
        commerce_x402:pay(post, u("/x402/orders"), {json, #{<<"sku">> => <<"bearing">>, <<"qty">> => 1}},
                          #{signer => Signer, account => Me, max_amount => 100_000_000, scheme => upto}).

upto_ledger(Signer) ->
    Me = commerce_test_signer:account(Signer),
    Now = erlang:system_time(second),
    Auth = fun(Fac) ->
               #{<<"from">> => Me, <<"permitted">> => #{<<"token">> => ?USDC, <<"amount">> => <<"1000">>},
                 <<"spender">> => <<"0x4020A4f3b7b90ccA423B9fabCc0CE57C6C240002">>,
                 <<"nonce">> => integer_to_binary(erlang:unique_integer([positive])), <<"deadline">> => integer_to_binary(Now + 60),
                 <<"witness">> => #{<<"to">> => ?SHOP, <<"facilitator">> => Fac, <<"validAfter">> => <<"0">>}}
           end,
    T = fun(A, Amount) ->
            {ok, Sig} = commerce_signer:sign_typed_data(Signer, commerce_eip712:upto_typed_data(84532, A, #{}), Me),
            #{network => ?NET, asset => ?USDC, pay_to => ?SHOP, amount => Amount, permit2 => A, signature => Sig}
        end,
    A1 = Auth(commerce_ledger:facilitator_address()),
    {ok, _} = commerce_ledger:verify_upto(T(A1, <<"1000">>)),
    {error, <<"invalid_permit2_amount_mismatch">>} = commerce_ledger:verify_upto(T(A1, <<"999">>)),
    {error, <<"invalid_upto_evm_payload_settlement_exceeds_amount">>} = commerce_ledger:settle_upto(T(A1, <<"1001">>)),
    B0 = balance(Me),
    {ok, #{transaction := <<>>, amount := 0}} = commerce_ledger:settle_upto(T(A1, <<"0">>)),
    ?assertEqual(B0, balance(Me)),
    %% settled once, whatever the amount
    {error, <<"invalid_permit2_nonce">>} = commerce_ledger:settle_upto(T(A1, <<"10">>)),
    {error, <<"invalid_permit2_facilitator">>} =
        commerce_ledger:verify_upto(T(Auth(<<"0x1111111111111111111111111111111111111111">>), <<"1000">>)),
    %% a signature over another most is not this one
    #{signature := Sig1} = T(A1, <<"1000">>),
    {error, <<"invalid_permit2_signature">>} =
        commerce_ledger:verify_upto(#{network => ?NET, asset => ?USDC, pay_to => ?SHOP, amount => <<"2000">>,
                                      permit2 => A1#{<<"permitted">> => #{<<"token">> => ?USDC, <<"amount">> => <<"2000">>},
                                                     <<"nonce">> => <<"424242">>}, signature => Sig1}).

%% -- MPP session -------------------------------------------------------------------------------

mpp_session(Signer) ->
    Me = commerce_test_signer:account(Signer),
    {B0, S0} = {balance(Me), balance(?SHOP)},
    Opts = #{signer => Signer, account => Me, deposit => 400_000_000, max_amount => 500_000_000},
    %% 2 bearings (40.00 each): 80 USDC vouchered from a 400 USDC deposit
    {ok, 200, #{<<"qty">> := 2}, S1} =
        commerce_mpp_session:open(post, u("/mpp-session/orders"), {json, #{<<"sku">> => <<"bearing">>, <<"qty">> => 2}}, Opts),
    ?assertEqual(B0 - 400_000_000, balance(Me)),
    {ok, 200, #{<<"qty">> := 1}, S2} =
        commerce_mpp_session:next(S1, post, {json, #{<<"sku">> => <<"bearing">>, <<"qty">> => 1}}, Opts),
    ?assertEqual(120_000_000, maps:get(cumulative, S2)),
    %% an older session state pays nothing new: refused
    {error, {payment_refused, 402, #{<<"type">> := <<"https://paymentauth.org/problems/voucher-replayed">>}}} =
        commerce_mpp_session:next(S1, post, {json, #{<<"sku">> => <<"bearing">>, <<"qty">> => 1}}, Opts),
    %% no money moved yet; at close the seller gets 120, the buyer the other 280 back
    ?assertEqual(S0, balance(?SHOP)),
    {ok, #{<<"closed">> := true, <<"paid">> := 120_000_000, <<"returned">> := 280_000_000}} = commerce_mpp_session:close(S2, Opts),
    ?assertEqual({B0 - 120_000_000, S0 + 120_000_000}, {balance(Me), balance(?SHOP)}),
    %% closed: no more vouchers
    {error, {payment_refused, 402, _}} = commerce_mpp_session:next(S2, post, {json, #{<<"sku">> => <<"bearing">>, <<"qty">> => 1}}, Opts),
    %% the plain charge is still offered beside the session
    {ok, 402, H, _} = commerce_http:call(post, u("/mpp-session/orders"), [], {json, #{<<"sku">> => <<"bearing">>}}, 5000),
    ?assertEqual([<<"charge">>, <<"session">>],
                 [I || #{<<"intent">> := I} <- commerce_mpp:parse_challenges(maps:get(<<"www-authenticate">>, H))]).
