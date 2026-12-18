%%% commerce_vectors_test.erl — the formats against the specifications' own
%%% values: Keccak-256, an Ethereum key's address and its signatures' signer,
%%% MPP's challenge-binding test vectors (draft-httpauth-payment-01), AP2's
%%% encoded Checkout Mandate chain (its digests, sd_hash, checkout_hash and a
%%% real ES256 signature), AP2's line-item examples, and JCS.
-module(commerce_vectors_test).
-include_lib("eunit/include/eunit.hrl").

keccak_test() ->
    ?assertEqual(<<"0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470">>, commerce_keccak:hex(<<>>)),
    ?assertEqual(<<"0x4e03657aea45a94fc7d47ba826c8d667c0d1e6e33a64a036ec44f58fa12d6c45">>, commerce_keccak:hex(<<"abc">>)),
    %% across the 136-byte block boundary
    ?assertNotEqual(commerce_keccak:hex(binary:copy(<<"a">>, 135)), commerce_keccak:hex(binary:copy(<<"a">>, 136))),
    %% not SHA3-256
    ?assertNotEqual(commerce_keccak:hash(<<"abc">>), crypto:hash(sha3_256, <<"abc">>)).

address_test() ->
    Priv = binary:decode_hex(<<"4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318">>),
    {Pub, _} = crypto:generate_key(ecdh, secp256k1, Priv),
    ?assertEqual(<<"0x2c7536e3605d9c16a7a3d7b1898e529396a65c23">>, commerce_secp256k1:pub_to_address(Pub)).

eip3009_signature_test() ->
    {_, O} = Signer = commerce_test_signer:new(),
    From = commerce_test_signer:account(Signer),
    Dom = #{name => <<"USDC">>, version => <<"2">>, chainId => 84532,
            verifyingContract => <<"0x036CbD53842c5426634e7929541eC2318f3dCF7e">>},
    Auth = #{<<"from">> => From, <<"to">> => <<"0x209693Bc6afc0C5328bA36FaF03C514EF312287C">>, <<"value">> => <<"10000">>,
             <<"validAfter">> => <<"0">>, <<"validBefore">> => <<"1740672154">>,
             <<"nonce">> => <<"0xf3746613c2d920b5fdabc0856f2aeb2d4f88ee6037b8cc5d04a71a4462f13480">>},
    {ok, Sig} = commerce_test_signer:sign_typed_data(commerce_eip712:transfer_typed_data(Dom, Auth), From, O),
    ?assertEqual(ok, commerce_eip712:verify_transfer(Dom, Auth, Sig)),
    %% another amount, another signer recovered
    ?assertEqual({error, signer_mismatch}, commerce_eip712:verify_transfer(Dom, Auth#{<<"value">> => <<"10001">>}, Sig)),
    ?assertEqual({error, signer_mismatch}, commerce_eip712:verify_transfer(Dom#{chainId => 1}, Auth, Sig)).

%% draft-httpauth-payment-01, "HMAC-SHA256 Test Vectors"
mpp_binding_vectors_test() ->
    Base = #{<<"realm">> => <<"api.example.com">>, <<"method">> => <<"tempo">>, <<"intent">> => <<"charge">>,
             <<"request">> => commerce_b64:url(commerce_jcs:encode(#{<<"amount">> => <<"1000000">>}))},
    ?assertEqual(<<"eyJhbW91bnQiOiIxMDAwMDAwIn0">>, maps:get(<<"request">>, Base)),
    S = <<"test-vector-secret">>,
    ?assertEqual(<<"X6v1eo7fJ76gAxqY0xN9Jd__4lUyDDYmriryOM-5FO4">>, commerce_mpp:challenge_id(Base, S)),
    ?assertEqual(<<"S91xi-OFGZPMs-j7GsX0FDpIkmCcZT1P9XyV58WNy_U">>,
                 commerce_mpp:challenge_id(Base#{<<"header">> => <<"Payment-Authorization">>}, S)),
    ?assertEqual(<<"eyJwaSI6InBpXzEyMyJ9">>, commerce_b64:url(commerce_jcs:encode(#{<<"pi">> => <<"pi_123">>}))),
    ?assertEqual(<<"CJ4X1O4aTDmS59hfdhnhBtxIQjWDOf0bcrhsswwMOW8">>,
                 commerce_mpp:challenge_id(Base#{<<"header">> => <<"Payment-Authorization">>,
                                                 <<"opaque">> => <<"eyJwaSI6InBpXzEyMyJ9">>}, S)).

mpp_challenge_parse_test() ->
    V = <<"Payment id=\"x7Tg2pLqR9mKvNwY3hBcZa\", realm=\"api.example.com\", method=\"example\", intent=\"charge\", "
          "expires=\"2025-01-15T12:05:00Z\", request=\"eyJhbW91bnQiOiIxMDAwIn0\", Payment id=\"b\", realm=\"r\", "
          "method=\"stripe\", intent=\"charge\", request=\"e30\"">>,
    [A, B] = commerce_mpp:parse_challenges(V),
    ?assertMatch(#{<<"id">> := <<"x7Tg2pLqR9mKvNwY3hBcZa">>, <<"method">> := <<"example">>,
                   <<"expires">> := <<"2025-01-15T12:05:00Z">>}, A),
    ?assertMatch(#{<<"id">> := <<"b">>, <<"method">> := <<"stripe">>}, B).

%% AP2's docs/ap2/checkout_mandate.md: the open mandate chained with its closed one
ap2_spec_chain_test() ->
    Token = ap2_example(),
    {[Open, Closed], none} = commerce_sdjwt:split(Token),
    {ok, _, OP} = commerce_jws:decode(maps:get(jwt, Open)),
    #{<<"delegate_payload">> := [OD]} = commerce_sdjwt:disclose(OP, maps:get(disclosures, Open)),
    ?assertMatch(#{<<"vct">> := <<"mandate.checkout.open.1">>, <<"constraints">> := [_, _]}, OD),
    {ok, _, CP} = commerce_jws:decode(maps:get(jwt, Closed)),
    %% bound to the open mandate
    ?assertEqual(maps:get(<<"sd_hash">>, CP), commerce_sdjwt:sd_hash(Open)),
    ?assertEqual(<<"FzLoxbbtgQGYZxoSM2NJYJtkFTSsdfUBoVEQ12k7JN8">>, commerce_sdjwt:sd_hash(Open)),
    #{<<"delegate_payload">> := [CD]} = commerce_sdjwt:disclose(CP, maps:get(disclosures, Closed)),
    CJ = maps:get(<<"checkout_jwt">>, CD),
    ?assertEqual(<<"NivWhuqfzcvZNapvIEJ2-3tsdQLkiuIcye2g46WVgX8">>, maps:get(<<"checkout_hash">>, CD)),
    ?assertEqual(maps:get(<<"checkout_hash">>, CD), commerce_ap2:checkout_hash(CJ)),
    %% the closed mandate's real signature, by the key the open one endorsed (cnf)
    ?assertMatch({ok, _, _}, commerce_jws:verify(maps:get(jwt, Closed), maps:get(<<"jwk">>, maps:get(<<"cnf">>, OD)))),
    %% and its constraints met by that checkout
    {ok, _, Checkout} = commerce_jws:decode(CJ),
    [LineItems] = [I || #{<<"type">> := <<"checkout.line_items">>, <<"items">> := I} <- maps:get(<<"constraints">>, OD)],
    ?assert(commerce_ap2:evaluate_line_items(LineItems, maps:get(<<"line_items">>, Checkout))).

%% AP2's line-item example: shoes (red or blue) and socks, one of each
line_items_test() ->
    C = [#{<<"id">> => <<"id-shoe-choices">>, <<"quantity">> => 1,
           <<"acceptable_items">> => [#{<<"id">> => <<"BAB1234">>}, #{<<"id">> => <<"FAF1234">>}]},
         #{<<"id">> => <<"id-sock-choices">>, <<"quantity">> => 1, <<"acceptable_items">> => [#{<<"id">> => <<"QRT1234">>}]}],
    L = fun(Ids) -> [#{<<"product">> => #{<<"id">> => I}, <<"quantity">> => 1} || I <- Ids] end,
    ?assert(commerce_ap2:evaluate_line_items(C, L([<<"BAB1234">>, <<"QRT1234">>]))),
    ?assert(commerce_ap2:evaluate_line_items(C, L([<<"FAF1234">>, <<"QRT1234">>]))),
    [?assertNot(commerce_ap2:evaluate_line_items(C, L(Ids)))
     || Ids <- [[<<"BAB1234">>, <<"FAF1234">>], [<<"BAB1234">>], [<<"FAF1234">>], [<<"QRT1234">>]]],
    %% an item two constraint entries accept, placed where it leaves room for the other
    C2 = [#{<<"quantity">> => 1, <<"acceptable_items">> => [#{<<"id">> => <<"A">>}, #{<<"id">> => <<"B">>}]},
          #{<<"quantity">> => 1, <<"acceptable_items">> => [#{<<"id">> => <<"A">>}]}],
    ?assert(commerce_ap2:evaluate_line_items(C2, L([<<"A">>, <<"B">>]))).

jcs_test() ->
    ?assertEqual(<<"{\"a\":[1,true,null],\"b\":\"x\",\"c\":2.5}">>,
                 commerce_jcs:encode(#{<<"c">> => 2.5, <<"b">> => <<"x">>, <<"a">> => [1, true, null]})),
    ?assertEqual(<<"{\"n\":4}">>, commerce_jcs:encode(#{n => 4.0})).

ap2_example() ->
    {ok, B} = file:read_file(filename:join(code:lib_dir(commerce), "test/ap2_checkout_chain.txt")),
    string:trim(B).

%% what a stablecoin (USDC, 6 decimals) can be asked to pay for a quote
payable_test() ->
    P = fun(T, Cur, Dec) -> commerce_x402:payable(#{total => T, currency => Cur, decimals => Dec}, #{}) end,
    ?assertEqual({ok, 25_000_000}, P(2500, <<"USD">>, 2)),              %% 25.00 USD, at par
    ?assertEqual({ok, 1_500_000}, P(1_500_000, <<"usdc">>, 6)),         %% already in its units
    ?assertEqual({ok, 1_234_567}, P(123_456_700, <<"USDC">>, 8)),      %% more precise, divided exactly
    ?assertEqual({error, too_precise}, P(123_456_789, <<"USDC">>, 8)),
    ?assertEqual({error, {currency_not_payable, <<"EUR">>}}, P(1000, <<"EUR">>, 2)),
    ?assertEqual({ok, 10_000_000}, commerce_x402:payable(#{total => 1000, currency => <<"EUR">>, decimals => 2},
                                                         #{currencies => [<<"EUR">>]})),
    ?assertError({not_payable, _}, commerce_x402:requirements(#{total => 1000, currency => <<"EUR">>, decimals => 2}, #{})).

%% EIP-712's own example (Mail, nested Person): its digest as the EIP gives it;
%% and an EIP-3009 transfer hashed as any typed data is the transfer's digest
eip712_generic_test() ->
    F = fun(N, T) -> #{<<"name">> => N, <<"type">> => T} end,
    Mail = #{<<"types">> => #{<<"EIP712Domain">> => [F(<<"name">>, <<"string">>), F(<<"version">>, <<"string">>),
                                                     F(<<"chainId">>, <<"uint256">>), F(<<"verifyingContract">>, <<"address">>)],
                              <<"Person">> => [F(<<"name">>, <<"string">>), F(<<"wallet">>, <<"address">>)],
                              <<"Mail">> => [F(<<"from">>, <<"Person">>), F(<<"to">>, <<"Person">>), F(<<"contents">>, <<"string">>)]},
             <<"primaryType">> => <<"Mail">>,
             <<"domain">> => #{<<"name">> => <<"Ether Mail">>, <<"version">> => <<"1">>, <<"chainId">> => 1,
                               <<"verifyingContract">> => <<"0xCcCCccccCCCCcCCCCCCcCcCccCcCCCcCcccccccC">>},
             <<"message">> => #{<<"from">> => #{<<"name">> => <<"Cow">>, <<"wallet">> => <<"0xCD2a3d9F938E13CD947Ec05AbC7FE734Df8DD826">>},
                                <<"to">> => #{<<"name">> => <<"Bob">>, <<"wallet">> => <<"0xbBbBBBBbbBBBbbbBbbBbbbbBBbBbbbbBbBbbBBbB">>},
                                <<"contents">> => <<"Hello, Bob!">>}},
    ?assertEqual(<<"be609aee343fb3c4b28e1df9e632fca64fcfaede20f02e86244efddf30957bd2">>,
                 binary:encode_hex(commerce_eip712:digest(Mail), lowercase)),
    Dom = #{name => <<"USDC">>, version => <<"2">>, chainId => 84532, verifyingContract => <<"0x036CbD53842c5426634e7929541eC2318f3dCF7e">>},
    Auth = #{<<"from">> => <<"0x857b06519E91e3A54538791bDbb0E22373e36b66">>, <<"to">> => <<"0x209693Bc6afc0C5328bA36FaF03C514EF312287C">>,
             <<"value">> => <<"10000">>, <<"validAfter">> => <<"1740672089">>, <<"validBefore">> => <<"1740672154">>,
             <<"nonce">> => <<"0xf3746613c2d920b5fdabc0856f2aeb2d4f88ee6037b8cc5d04a71a4462f13480">>},
    ?assertEqual(commerce_eip712:transfer_digest(Dom, Auth), commerce_eip712:digest(commerce_eip712:transfer_typed_data(Dom, Auth))).
