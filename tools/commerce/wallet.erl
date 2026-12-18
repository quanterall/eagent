%% wallet.erl — a test-network key, for the tools beside it (x402-live,
%% eagent-signer): eagent itself never loads this module and holds no key.
%% The key is a file of 64 hex characters, made with new_key/1 (mode 600).
%% It signs EIP-3009 transfers (EIP-712, secp256k1, low s, v 27/28), whose
%% digest and checks are apps/commerce's (commerce_eip712, commerce_secp256k1).
-module(wallet).
-export([new_key/1, load_key/1, address/1, sign_transfer/2, sign_typed_data/2]).

-define(N, 16#FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141).

%% A new key in File (refused if File exists): its address.
-spec new_key(file:filename()) -> {ok, binary()} | {error, term()}.
new_key(File) ->
    case filelib:is_file(File) of
        true -> {error, exists};
        false ->
            Priv = crypto:strong_rand_bytes(32),
            ok = filelib:ensure_dir(File),
            ok = file:write_file(File, [binary:encode_hex(Priv, lowercase), "\n"]),
            ok = file:change_mode(File, 8#600),
            {ok, address(Priv)}
    end.

-spec load_key(file:filename()) -> {ok, <<_:256>>} | {error, term()}.
load_key(File) ->
    case file:read_file(File) of
        {ok, B} ->
            case string:trim(B) of
                <<"0x", H:64/binary>> -> {ok, binary:decode_hex(H)};
                <<H:64/binary>> -> {ok, binary:decode_hex(H)};
                _ -> {error, not_a_key_file}
            end;
        E -> E
    end.

-spec address(<<_:256>>) -> binary().
address(Priv) ->
    {Pub, _} = crypto:generate_key(ecdh, secp256k1, Priv),
    commerce_secp256k1:pub_to_address(Pub).

%% An EIP-3009 TransferWithAuthorization: Domain #{name, version, chainId,
%% verifyingContract}, Auth as x402 writes it. -> "0x" ‖ r ‖ s ‖ v
-spec sign_transfer(<<_:256>>, {map(), map()}) -> binary().
sign_transfer(Priv, {Domain, Auth}) ->
    Digest = commerce_eip712:transfer_digest(Domain, Auth),
    {'ECDSA-Sig-Value', R, S0} = public_key:der_decode('ECDSA-Sig-Value',
                                                       crypto:sign(ecdsa, sha256, {digest, Digest}, [Priv, secp256k1])),
    S = case S0 > ?N div 2 of true -> ?N - S0; false -> S0 end,
    Me = address(Priv),
    [V] = [V || V <- [27, 28], commerce_secp256k1:recover_address(Digest, <<R:256, S:256, V>>) =:= {ok, Me}],
    Sig = <<"0x", (binary:encode_hex(<<R:256, S:256, V>>, lowercase))/binary>>,
    %% checked as a token contract would, before it leaves
    ok = commerce_eip712:verify_transfer(Domain, Auth, Sig),
    Sig.

%% The eth_signTypedData_v4 JSON of a transfer (commerce_eip712:transfer_typed_data/2),
%% or of other typed data (an upto Permit2 transfer, a channel's voucher).
-spec sign_typed_data(<<_:256>>, map()) -> binary().
sign_typed_data(Priv, #{<<"domain">> := D, <<"message">> := M, <<"primaryType">> := <<"TransferWithAuthorization">>}) ->
    sign_transfer(Priv, {#{name => maps:get(<<"name">>, D), version => maps:get(<<"version">>, D),
                           chainId => maps:get(<<"chainId">>, D), verifyingContract => maps:get(<<"verifyingContract">>, D)},
                         M});
sign_typed_data(Priv, TD) ->
    Digest = commerce_eip712:digest(TD),
    {'ECDSA-Sig-Value', R, S0} = public_key:der_decode('ECDSA-Sig-Value',
                                                       crypto:sign(ecdsa, sha256, {digest, Digest}, [Priv, secp256k1])),
    S = case S0 > ?N div 2 of true -> ?N - S0; false -> S0 end,
    Me = address(Priv),
    [V] = [V || V <- [27, 28], commerce_secp256k1:recover_address(Digest, <<R:256, S:256, V>>) =:= {ok, Me}],
    Sig = <<"0x", (binary:encode_hex(<<R:256, S:256, V>>, lowercase))/binary>>,
    {ok, Me} = commerce_eip712:signer(TD, Sig),
    Sig.
