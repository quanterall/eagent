%% commerce_keccak.erl — Keccak-256 as Ethereum uses it (the original
%% Keccak padding 0x01, not SHA3-256's 0x06, so crypto:hash(sha3_256, _)
%% gives another value). For EIP-712 digests, addresses, and MPP's EVM
%% challenge nonce.
-module(commerce_keccak).
-export([hash/1, hex/1]).

-define(RATE, 136).                         %% bytes: 1088-bit rate for a 256-bit output
-define(M64, 16#FFFFFFFFFFFFFFFF).

-define(RC, {16#0000000000000001, 16#0000000000008082, 16#800000000000808A, 16#8000000080008000,
             16#000000000000808B, 16#0000000080000001, 16#8000000080008081, 16#8000000000008009,
             16#000000000000008A, 16#0000000000000088, 16#0000000080008009, 16#000000008000000A,
             16#000000008000808B, 16#800000000000008B, 16#8000000000008089, 16#8000000000008003,
             16#8000000000008002, 16#8000000000000080, 16#000000000000800A, 16#800000008000000A,
             16#8000000080008081, 16#8000000000008080, 16#0000000080000001, 16#8000000080008008}).

%% rotation offsets, lane x + 5y
-define(ROT, {0, 1, 62, 28, 27, 36, 44, 6, 55, 20, 3, 10, 43, 25, 39, 41, 45, 15, 21, 8, 18, 2, 61, 56, 14}).

-spec hash(iodata()) -> <<_:256>>.
hash(Data) ->
    Msg = iolist_to_binary(Data),
    Padded = pad(Msg),
    State = absorb(Padded, erlang:make_tuple(25, 0)),
    <<Out:32/binary, _/binary>> = << <<L:64/little>> || L <- tuple_to_list(State) >>,
    Out.

%% "0x"-prefixed lowercase hex of the hash
-spec hex(iodata()) -> binary().
hex(Data) -> <<"0x", (binary:encode_hex(hash(Data), lowercase))/binary>>.

pad(Msg) ->
    Q = ?RATE - (byte_size(Msg) rem ?RATE),
    case Q of
        1 -> <<Msg/binary, 16#81>>;
        _ -> <<Msg/binary, 16#01, 0:((Q - 2) * 8), 16#80>>
    end.

absorb(<<>>, S) -> S;
absorb(<<Block:?RATE/binary, Rest/binary>>, S) ->
    Lanes = [L || <<L:64/little>> <= Block],
    S1 = lists:foldl(fun({I, L}, Acc) -> setelement(I, Acc, element(I, Acc) bxor L) end,
                     S, lists:zip(lists:seq(1, 17), Lanes)),
    absorb(Rest, f(S1)).

f(S) -> f(S, 1).
f(S, 25) -> S;
f(S0, Round) ->
    %% theta
    C = list_to_tuple([lane(S0, X, 0) bxor lane(S0, X, 1) bxor lane(S0, X, 2) bxor lane(S0, X, 3) bxor lane(S0, X, 4)
                       || X <- lists:seq(0, 4)]),
    D = list_to_tuple([element(((X + 4) rem 5) + 1, C) bxor rot(element(((X + 1) rem 5) + 1, C), 1)
                       || X <- lists:seq(0, 4)]),
    S1 = list_to_tuple([element(I + 1, S0) bxor element((I rem 5) + 1, D) || I <- lists:seq(0, 24)]),
    %% rho and pi: B[y, 2x + 3y] = rot(A[x, y], r[x, y])
    B = lists:foldl(fun(I, Acc) ->
                        X = I rem 5, Y = I div 5,
                        setelement(Y + 5 * ((2 * X + 3 * Y) rem 5) + 1, Acc,
                                   rot(element(I + 1, S1), element(I + 1, ?ROT)))
                    end, erlang:make_tuple(25, 0), lists:seq(0, 24)),
    %% chi
    S2 = list_to_tuple([begin
                            X = I rem 5, Y = I div 5,
                            element(I + 1, B) bxor ((bnot lane(B, (X + 1) rem 5, Y)) band ?M64 band lane(B, (X + 2) rem 5, Y))
                        end || I <- lists:seq(0, 24)]),
    %% iota
    f(setelement(1, S2, element(1, S2) bxor element(Round, ?RC)), Round + 1).

lane(S, X, Y) -> element(X + 5 * Y + 1, S).

rot(V, 0) -> V;
rot(V, N) -> ((V bsl N) bor (V bsr (64 - N))) band ?M64.
