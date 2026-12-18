%%% commerce_test_signer.erl — the external signer's part, for the tests only:
%%% throwaway keys (secp256k1 for EIP-712, P-256 for JWS) and a credential
%%% provider's tokens (commerce_ledger). eagent itself holds no key.
-module(commerce_test_signer).
-behaviour(commerce_signer).
-export([new/0, account/1, jwk/2, sign_jws/3, sign_typed_data/3, sign_authorization/3, payment_token/2, avera_account/1]).

%% A signer: {commerce_test_signer, #{evm := Priv, jws := #{Kid => {Priv, Jwk}}}}
new() ->
    Evm = crypto:strong_rand_bytes(32),
    {?MODULE, #{evm => Evm, avera => crypto:strong_rand_bytes(32),
                jws => #{<<"user">> => p256(), <<"agent">> => p256(), <<"merchant">> => p256()}}}.

%% the AVERa account (commerce_avera): ak_ of the ed25519 key
avera_account({_, #{avera := Seed}}) -> commerce_avera:account_id(commerce_avera:public_key(Seed)).

sign_authorization(Auth, _Account, #{avera := Seed}) -> commerce_avera:sign(Auth, Seed).

account({_, #{evm := Priv}}) ->
    {Pub, _} = crypto:generate_key(ecdh, secp256k1, Priv),
    commerce_secp256k1:pub_to_address(Pub).

jwk({_, #{jws := J}}, Kid) -> element(2, maps:get(Kid, J)).

p256() ->
    {<<4, X:32/binary, Y:32/binary>>, Priv} = crypto:generate_key(ecdh, secp256r1),
    {Priv, #{<<"kty">> => <<"EC">>, <<"crv">> => <<"P-256">>, <<"x">> => commerce_b64:url(X), <<"y">> => commerce_b64:url(Y)}}.

sign_jws(Input, Kid, #{jws := J}) ->
    case maps:find(Kid, J) of
        {ok, {Priv, _}} -> {ok, commerce_jws:der_to_raw(crypto:sign(ecdsa, sha256, Input, [Priv, secp256r1]))};
        error -> {error, unknown_key}
    end.

sign_typed_data(TD, _Account, #{evm := Priv}) ->
    Digest = commerce_eip712:digest(TD),
    {'ECDSA-Sig-Value', R, S0} = public_key:der_decode('ECDSA-Sig-Value',
                                                       crypto:sign(ecdsa, sha256, {digest, Digest}, [Priv, secp256k1])),
    N = 16#FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141,
    S = case S0 > N div 2 of true -> N - S0; false -> S0 end,
    {Pub, _} = crypto:generate_key(ecdh, secp256k1, Priv),
    Me = commerce_secp256k1:pub_to_address(Pub),
    [V] = [V || V <- [27, 28], commerce_secp256k1:recover_address(Digest, <<R:256, S:256, V>>) =:= {ok, Me}],
    {ok, <<"0x", (binary:encode_hex(<<R:256, S:256, V>>, lowercase))/binary>>}.

payment_token(#{<<"amount">> := A, <<"currency">> := C} = Req, _) ->
    {ok, T} = commerce_ledger:issue_token(#{amount => A, currency => string:lowercase(C),
                                            merchant => maps:get(<<"merchant">>, Req, any),
                                            expires_at => maps:get(<<"expires_at">>, Req, erlang:system_time(second) + 600)}),
    {ok, #{<<"token">> => T, <<"type">> => <<"spt">>}}.
