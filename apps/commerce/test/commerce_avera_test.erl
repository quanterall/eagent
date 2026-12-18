-module(commerce_avera_test).
-include_lib("eunit/include/eunit.hrl").

%% Paying in AVERa (commerce_avera): the authorization, what is signed, the account ids,
%% and the x402 buyer's side; settling is the Averato gateway's (a facilitator).

seed() -> binary:decode_hex(<<"9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60">>).

req() ->
    #{<<"scheme">> => <<"exact">>, <<"network">> => <<"averato:test-city">>, <<"amount">> => <<"40000000">>,
      <<"asset">> => <<"AVERa">>, <<"payTo">> => <<"ak_pzM3irqC1RTDuggLBK1LzGNbmsg4SbX8VE5FYdxCkC8ZDGbcb">>,
      <<"maxTimeoutSeconds">> => 120, <<"extra">> => #{}}.

%% RFC 8032's first test key: its public key, and an account id that decodes back to it
account_test() ->
    Pub = commerce_avera:public_key(seed()),
    ?assertEqual(<<"d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a">>, binary:encode_hex(Pub, lowercase)),
    <<"ak_", T/binary>> = Id = commerce_avera:account_id(Pub),
    ?assertMatch(<<Pub:32/binary, _:4/binary>>, commerce_avera:unbase58(T)),
    ?assertEqual(Id, commerce_avera:account_id(Pub)),
    ?assertEqual(<<"1112">>, commerce_avera:base58(<<0, 0, 0, 1>>)),
    ?assertEqual(<<0, 0, 0, 1>>, commerce_avera:unbase58(<<"1112">>)).

%% the signing input is fixed: the domain, then the JCS (members sorted, no spaces), as the
%% Averato platform's contract builds it (its answer of 17 December 2026)
signing_input_test() ->
    Auth = commerce_avera:authorization(req(), <<"ak_me">>, #{now => 1000, nonce => <<1:256>>, reference => <<"https://shop/orders">>}),
    ?assertEqual({ok, <<"averato-x402-v1:{\"amount\":\"40000000\",\"asset\":\"AVERa\",\"from\":\"ak_me\",\"network\":\"averato:test-city\","
                        "\"nonce\":\"0000000000000000000000000000000000000000000000000000000000000001\",\"reference\":\"https://shop/orders\","
                        "\"to\":\"ak_pzM3irqC1RTDuggLBK1LzGNbmsg4SbX8VE5FYdxCkC8ZDGbcb\",\"validBefore\":\"1120\"}">>},
                 commerce_avera:signing_input(Auth)),
    %% the reference may be empty; | is an ordinary character in JCS
    ?assertMatch({ok, _}, commerce_avera:signing_input(Auth#{<<"reference">> => <<>>})),
    ?assertMatch({ok, _}, commerce_avera:signing_input(Auth#{<<"reference">> => <<"https://shop/orders?a|b">>})).

%% the contract's rules: what it would build differently, or refuse, is not signed here
not_signable_test() ->
    Auth = commerce_avera:authorization(req(), <<"ak_me">>, #{reference => <<"https://shop/orders">>}),
    Bad = fun(K, V) -> commerce_avera:signing_input(Auth#{K => V}) end,
    %% the characters JCS escapes, in any field
    ?assertEqual({error, {not_signable, [<<"reference">>]}}, Bad(<<"reference">>, <<"say \"hi\"">>)),
    ?assertEqual({error, {not_signable, [<<"reference">>]}}, Bad(<<"reference">>, <<"a\\b">>)),
    ?assertEqual({error, {not_signable, [<<"reference">>]}}, Bad(<<"reference">>, <<"line\nbreak">>)),
    ?assertEqual({error, {not_signable, [<<"to">>]}}, Bad(<<"to">>, <<"ak_\"x">>)),
    %% the reference's length, the nonce's and the amount's and the expiry's forms
    ?assertEqual({error, {not_signable, [<<"reference">>]}}, Bad(<<"reference">>, binary:copy(<<"r">>, 513))),
    ?assertMatch({ok, _}, Bad(<<"reference">>, binary:copy(<<"r">>, 512))),
    ?assertEqual({error, {not_signable, [<<"nonce">>]}}, Bad(<<"nonce">>, binary:copy(<<"A">>, 64))),
    ?assertEqual({error, {not_signable, [<<"nonce">>]}}, Bad(<<"nonce">>, binary:copy(<<"a">>, 63))),
    ?assertEqual({error, {not_signable, [<<"amount">>]}}, Bad(<<"amount">>, <<"040000000">>)),
    ?assertEqual({error, {not_signable, [<<"amount">>]}}, Bad(<<"amount">>, <<"0">>)),
    ?assertEqual({error, {not_signable, [<<"amount">>]}}, Bad(<<"amount">>, <<"4.5">>)),
    ?assertEqual({error, {not_signable, [<<"validBefore">>]}}, Bad(<<"validBefore">>, <<"2026-12-17">>)),
    %% a field missing, or one not in the list
    ?assertEqual({error, {not_signable, [<<"nonce">>]}}, commerce_avera:signing_input(maps:remove(<<"nonce">>, Auth))),
    ?assertEqual({error, {unknown_fields, [<<"memo">>]}}, commerce_avera:signing_input(Auth#{<<"memo">> => <<"hi">>})),
    ?assertMatch({error, _}, commerce_avera:sign(Auth#{<<"reference">> => <<"a\"b">>}, seed())),
    %% and the buyer never asks its signer for one
    {_, _} = Signer = commerce_test_signer:new(),
    PR = #{<<"resource">> => #{<<"url">> => <<"https://shop/orders\"x">>}, <<"accepts">> => [req()]},
    ?assertEqual({error, {not_signable, [<<"reference">>]}},
                 commerce_x402:sign(PR, req(), #{signer => Signer, account => commerce_test_signer:avera_account(Signer)})).

%% signed with the seed, checked with its public key; any change to what was signed fails
sign_verify_test() ->
    Auth = commerce_avera:authorization(req(), <<"ak_me">>, #{}),
    {ok, Sig} = commerce_avera:sign(Auth, seed()),
    Pub = commerce_avera:public_key(seed()),
    ?assert(commerce_avera:verify(Auth, Sig, Pub)),
    ?assertNot(commerce_avera:verify(Auth#{<<"amount">> => <<"40000001">>}, Sig, Pub)),
    ?assertNot(commerce_avera:verify(Auth#{<<"to">> => <<"ak_someone_else">>}, Sig, Pub)),
    ?assertNot(commerce_avera:verify(Auth, Sig, commerce_avera:public_key(crypto:strong_rand_bytes(32)))),
    ?assertNot(commerce_avera:verify(Auth, <<"not a signature">>, Pub)).

%% the test city is a test network; an Averato network is settled by its own facilitator only,
%% never the local ledger
rails_test() ->
    ?assert(commerce_rails:test_network(<<"averato:test-city">>)),
    ?assertNot(commerce_rails:test_network(<<"averato:live">>)),
    application:unset_env(commerce, facilitators),
    ?assertEqual(none, commerce_rails:backend(<<"averato:test-city">>)),
    #{<<"isValid">> := false, <<"invalidReason">> := <<"no_facilitator_for_network">>} =
        commerce_x402:verify(#{<<"payload">> => #{<<"authorization">> => #{<<"from">> => <<"ak_me">>}}}, req()),
    #{<<"success">> := false, <<"errorReason">> := <<"no_facilitator_for_network">>} =
        commerce_x402:settle(#{<<"payload">> => #{<<"authorization">> => #{<<"from">> => <<"ak_me">>}}}, req()),
    application:set_env(commerce, facilitators, #{<<"averato:test-city">> => <<"http://gateway.test/x402/">>}),
    try ?assertEqual({http, "http://gateway.test/x402"}, commerce_rails:backend(<<"averato:test-city">>))
    after application:unset_env(commerce, facilitators)
    end.

%% the buyer's x402 payload: the authorization for exactly what was asked, signed by the
%% signer (eagent holds no key), verifiable with the account's public key
buyer_payload_test() ->
    {_, #{avera := Seed}} = Signer = commerce_test_signer:new(),
    Me = commerce_test_signer:avera_account(Signer),
    PR = #{<<"resource">> => #{<<"url">> => <<"https://shop/orders">>}, <<"accepts">> => [req()]},
    application:set_env(commerce, networks, [<<"averato:test-city">>]),
    try
        {ok, R} = commerce_x402_choose(PR),
        {ok, #{<<"payload">> := #{<<"authorization">> := Auth, <<"signature">> := Sig}} = P} =
            commerce_x402_sign(PR, R, #{signer => Signer, account => Me}),
        ?assert(commerce_x402:matches(P, req())),
        ?assertMatch(#{<<"from">> := Me, <<"amount">> := <<"40000000">>, <<"asset">> := <<"AVERa">>,
                       <<"network">> := <<"averato:test-city">>, <<"reference">> := <<"https://shop/orders">>}, Auth),
        ?assert(commerce_avera:verify(Auth, Sig, commerce_avera:public_key(Seed)))
    after application:unset_env(commerce, networks)
    end.

%% the module's own buyer steps (choose, then sign), as pay/4 runs them
commerce_x402_choose(#{<<"accepts">> := A}) -> commerce_x402:choose(A, #{max_amount => 100000000}).
commerce_x402_sign(PR, R, O) -> commerce_x402:sign(PR, R, O).

%% the seller's side, with the options an instance's commerce.sell.x402 gives for the test city:
%% a price in AVERa asked in its millionths; a price in USD never asked as AVERa
seller_requirements_test() ->
    O = #{network => <<"averato:test-city">>, asset => <<"AVERa">>, currencies => [<<"AVERa">>], asset_decimals => 6,
          extra => #{}, pay_to => <<"ak_pzM3irqC1RTDuggLBK1LzGNbmsg4SbX8VE5FYdxCkC8ZDGbcb">>},
    #{<<"network">> := <<"averato:test-city">>, <<"asset">> := <<"AVERa">>, <<"amount">> := <<"2500000">>} =
        commerce_x402:requirements(#{total => 250, currency => <<"AVERa">>, decimals => 2, qty => 1}, O),
    ?assertEqual({error, {currency_not_payable, <<"USD">>}},
                 commerce_x402:payable(#{total => 250, currency => <<"USD">>, decimals => 2}, O)).

%% AVERA_X402_VECTOR_v1.json for the Averato team (written when AVERA_X402_VECTOR names a
%% file): RFC 8032's first test key, a fixed authorization, its exact signing input, digest
%% and signature, so both sides hash and verify the same bytes. Checked here either way.
vector_test() ->
    Pub = commerce_avera:public_key(seed()),
    From = commerce_avera:account_id(Pub),
    Auth = commerce_avera:authorization(req(), From, #{now => 1000, nonce => <<1:256>>, reference => <<"https://shop/orders">>}),
    {ok, In} = commerce_avera:signing_input(Auth),
    {ok, D} = commerce_avera:digest(Auth),
    {ok, Sig} = commerce_avera:sign(Auth, seed()),
    ?assert(commerce_avera:verify(Auth, Sig, Pub)),
    V = #{<<"format">> => <<"averato-x402-vector/1">>, <<"made_by">> => <<"eagent (commerce_avera_test, vector_test/0)">>,
          <<"warning">> => <<"TEST-ONLY key: RFC 8032's first test vector. Never use it.">>,
          <<"key">> => #{<<"seed_hex">> => binary:encode_hex(seed(), lowercase), <<"public_key_hex">> => binary:encode_hex(Pub, lowercase),
                         <<"account">> => From},
          <<"authorization">> => Auth, <<"fields">> => commerce_avera:fields(),
          <<"signing_input">> => In, <<"signing_input_hex">> => binary:encode_hex(In, lowercase),
          <<"sha256_hex">> => binary:encode_hex(D, lowercase),
          <<"signature_base64url">> => Sig, <<"signature_hex">> => binary:encode_hex(commerce_b64:unurl(Sig), lowercase),
          <<"rule">> => <<"signing_input = \"averato-x402-v1:\" followed by the authorization's JCS (RFC 8785); "
                          "no field holds a quote, a backslash or a control character; "
                          "sign ed25519 over SHA-256(signing_input); Sophia: Crypto.verify_sig(sha256, pubkey, sig)">>},
    case os:getenv("AVERA_X402_VECTOR") of
        F when is_list(F), F =/= "" -> ok = file:write_file(F, json:format(V)), ?debugFmt("vector written to ~s", [F]);
        _ -> ok
    end.

