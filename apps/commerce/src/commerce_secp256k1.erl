%% commerce_secp256k1.erl — who signed an Ethereum message: the public key
%% recovered from a secp256k1 signature (r, s, v) over a 32-byte digest, and
%% its address. A seller checks an EIP-3009 authorization with it (the
%% signer recovered must be the payer); eagent never signs here, and holds
%% no key.
%%
%% Affine arithmetic with Erlang's integers; inverses by Fermat (crypto:mod_pow).
-module(commerce_secp256k1).
-export([recover/2, address/1, recover_address/2, pub_to_address/1]).

-define(P, 16#FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F).
-define(N, 16#FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141).
-define(G, {16#79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798,
            16#483ADA7726A3C4655DA4FBFC0E1108A8FD17B448A68554199C47D08FFB10D4B8}).

%% The signer's uncompressed public key (64 bytes, X ‖ Y), from a digest and
%% a 65-byte signature r ‖ s ‖ v (v 27/28 or 0/1).
-spec recover(<<_:256>>, binary()) -> {ok, <<_:512>>} | {error, term()}.
recover(<<Z:256>>, <<R:256, S:256, V0>>) ->
    V = case V0 of 27 -> 0; 28 -> 1; 0 -> 0; 1 -> 1; _ -> bad end,
    if
        V =:= bad -> {error, bad_v};
        R < 1; R >= ?N; S < 1; S >= ?N -> {error, bad_signature};
        %% EIP-2: a high s is malleable; Ethereum's tokens refuse it
        S > ?N div 2 -> {error, high_s};
        true ->
            case lift_x(R, V) of
                error -> {error, bad_signature};
                Rp ->
                    Rinv = inv(R, ?N),
                    U1 = mod(-Z * Rinv, ?N),
                    U2 = mod(S * Rinv, ?N),
                    case add(mul(U1, ?G), mul(U2, Rp)) of
                        infinity -> {error, bad_signature};
                        {X, Y} -> {ok, <<X:256, Y:256>>}
                    end
            end
    end;
recover(_, _) ->
    {error, bad_signature}.

%% The address that signed: "0x" and 40 lowercase hex digits.
-spec recover_address(<<_:256>>, binary()) -> {ok, binary()} | {error, term()}.
recover_address(Digest, Sig) ->
    case recover(Digest, Sig) of
        {ok, Pub} -> {ok, pub_to_address(Pub)};
        E -> E
    end.

%% The address of a public key: the last 20 bytes of its Keccak-256.
-spec pub_to_address(binary()) -> binary().
pub_to_address(<<4, Pub:64/binary>>) -> pub_to_address(Pub);
pub_to_address(<<Pub:64/binary>>) ->
    <<_:12/binary, A:20/binary>> = commerce_keccak:hash(Pub),
    <<"0x", (binary:encode_hex(A, lowercase))/binary>>.

%% An address in one spelling: "0x" and lowercase hex (EIP-55's capitals are a checksum only).
-spec address(binary()) -> binary().
address(<<"0x", Hex:40/binary>>) -> <<"0x", (string:lowercase(Hex))/binary>>;
address(<<"0X", Hex:40/binary>>) -> address(<<"0x", Hex/binary>>);
address(Other) -> Other.

%% -- the curve: y² = x³ + 7 over F_P ----------------------------------------------

lift_x(X, Parity) when X < ?P ->
    C = mod(X * X * X + 7, ?P),
    Y = pow(C, (?P + 1) div 4, ?P),
    case mod(Y * Y, ?P) =:= C of
        false -> error;
        true -> {X, case Y band 1 of Parity -> Y; _ -> ?P - Y end}
    end;
lift_x(_, _) -> error.

add(infinity, Q) -> Q;
add(Q, infinity) -> Q;
add({X, Y1}, {X, Y2}) when (Y1 + Y2) rem ?P =:= 0 -> infinity;
add({X, Y} = Pt, {X, Y}) -> double(Pt);
add({X1, Y1}, {X2, Y2}) ->
    L = mod((Y2 - Y1) * inv(X2 - X1, ?P), ?P),
    X3 = mod(L * L - X1 - X2, ?P),
    {X3, mod(L * (X1 - X3) - Y1, ?P)}.

double(infinity) -> infinity;
double({_, 0}) -> infinity;
double({X, Y}) ->
    L = mod(3 * X * X * inv(2 * Y, ?P), ?P),
    X3 = mod(L * L - 2 * X, ?P),
    {X3, mod(L * (X - X3) - Y, ?P)}.

mul(K, Pt) -> mul(K, Pt, infinity).
mul(0, _, Acc) -> Acc;
mul(K, Pt, Acc) ->
    Acc1 = case K band 1 of 1 -> add(Acc, Pt); 0 -> Acc end,
    mul(K bsr 1, double(Pt), Acc1).

mod(A, M) -> ((A rem M) + M) rem M.

inv(A, M) -> pow(mod(A, M), M - 2, M).

pow(B, E, M) -> binary:decode_unsigned(crypto:mod_pow(B, E, M)).
