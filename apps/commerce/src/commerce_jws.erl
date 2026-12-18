%% commerce_jws.erl — compact JWS with ES256 (ECDSA P-256, SHA-256), as AP2's
%% mandates and receipts and UCP's merchant_authorization use it.
%%
%% Verifying needs only a public key (a JWK {kty EC, crv P-256, x, y}).
%% Signing goes to a signer (commerce_signer): eagent holds no private key.
%% The signature is JOSE's raw r ‖ s (64 bytes), not DER.
-module(commerce_jws).
-export([signing_input/2, compact/3, detached/1, verify/2, verify_detached/3, decode/1,
         der_to_raw/1, raw_to_der/1, jwk_thumbprint/1]).

%% <<base64url(header)>>.<<base64url(payload)>>; Payload a map (JSON) or a binary.
-spec signing_input(map(), map() | binary()) -> binary().
signing_input(Header, Payload) ->
    P = case Payload of B when is_binary(B) -> B; M -> iolist_to_binary(json:encode(M)) end,
    <<(commerce_b64:url(json:encode(Header)))/binary, ".", (commerce_b64:url(P))/binary>>.

%% signing input + raw signature -> compact JWS
-spec compact(binary(), binary(), binary()) -> binary().
compact(SigningInput, _Alg, RawSig) ->
    <<SigningInput/binary, ".", (commerce_b64:url(RawSig))/binary>>.

%% A compact JWS with its payload left out: header..signature (RFC 7515 appendix F).
-spec detached(binary()) -> binary().
detached(Compact) ->
    [H, _, S] = binary:split(Compact, <<".">>, [global]),
    <<H/binary, "..", S/binary>>.

%% {ok, Header, Payload} when the signature is good for this key.
-spec verify(binary(), map()) -> {ok, map(), map() | binary()} | {error, term()}.
verify(Compact, Jwk) ->
    case binary:split(Compact, <<".">>, [global]) of
        [H, P, S] -> check(H, P, S, Jwk);
        _ -> {error, malformed_jws}
    end.

%% A detached JWS over this payload (its JSON or bytes, as signed).
-spec verify_detached(binary(), binary(), map()) -> {ok, map()} | {error, term()}.
verify_detached(Detached, PayloadBytes, Jwk) ->
    case binary:split(Detached, <<".">>, [global]) of
        [H, <<>>, S] ->
            case check(H, commerce_b64:url(PayloadBytes), S, Jwk) of
                {ok, Header, _} -> {ok, Header};
                E -> E
            end;
        _ -> {error, malformed_jws}
    end.

%% Header and payload, unchecked (to find the key to check it with).
-spec decode(binary()) -> {ok, map(), map() | binary()} | {error, term()}.
decode(Compact) ->
    try
        [H, P | _] = binary:split(Compact, <<".">>, [global]),
        {ok, json:decode(commerce_b64:unurl(H)), payload(commerce_b64:unurl(P))}
    catch _:_ -> {error, malformed_jws}
    end.

check(H, P, S, Jwk) ->
    try
        Header = json:decode(commerce_b64:unurl(H)),
        case maps:get(<<"alg">>, Header, undefined) of
            <<"ES256">> ->
                Der = raw_to_der(commerce_b64:unurl(S)),
                Key = {{'ECPoint', ec_point(Jwk)}, {namedCurve, secp256r1}},
                case public_key:verify(<<H/binary, ".", P/binary>>, sha256, Der, Key) of
                    true -> {ok, Header, payload(commerce_b64:unurl(P))};
                    false -> {error, bad_signature}
                end;
            Alg -> {error, {unsupported_alg, Alg}}
        end
    catch _:_ -> {error, malformed_jws}
    end.

payload(Bytes) -> try json:decode(Bytes) catch _:_ -> Bytes end.

ec_point(#{<<"kty">> := <<"EC">>, <<"crv">> := <<"P-256">>, <<"x">> := X, <<"y">> := Y}) ->
    <<4, (pad32(commerce_b64:unurl(X)))/binary, (pad32(commerce_b64:unurl(Y)))/binary>>.

pad32(B) when byte_size(B) < 32 -> <<0:((32 - byte_size(B)) * 8), B/binary>>;
pad32(B) -> B.

-spec der_to_raw(binary()) -> <<_:512>>.
der_to_raw(Der) ->
    {'ECDSA-Sig-Value', R, S} = public_key:der_decode('ECDSA-Sig-Value', Der),
    <<R:256, S:256>>.

-spec raw_to_der(binary()) -> binary().
raw_to_der(<<R:256, S:256>>) -> public_key:der_encode('ECDSA-Sig-Value', {'ECDSA-Sig-Value', R, S}).

%% RFC 7638 thumbprint of an EC JWK: a key's stable id.
-spec jwk_thumbprint(map()) -> binary().
jwk_thumbprint(#{<<"crv">> := C, <<"kty">> := K, <<"x">> := X, <<"y">> := Y}) ->
    commerce_b64:url(crypto:hash(sha256, commerce_jcs:encode(#{<<"crv">> => C, <<"kty">> => K,
                                                               <<"x">> => X, <<"y">> => Y}))).
