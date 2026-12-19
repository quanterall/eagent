%% eagent_aechain: decode before sign, for an agent's own chain account on
%% the Averato Ledger (Aeternity; protocol 2.3 §9.3, the market formats v0.2
%% §5). Whoever prepares a transaction (the owner's phone, the Ledger) could
%% slip in another one, so eagent decodes each prepared transaction itself
%% and gives the bytes to sign only if it is exactly the step it asked for:
%%
%%   - a contract call (tag 43) from the agent's own account, amount 0;
%%   - to the pinned MarketEscrow, or the pinned AverToken for paying; for a deal in
%%     the Agent Ring (formats v0.4, ring AVERa) its own instances, market_escrow_at and
%%     AgentToken: their function ids are the same as AverToken's, so only the address
%%     says which ring moves, and the address is what is checked;
%%   - a bridge-out (§9.3): the pinned EnergyMint's bridge_out(holder, amount, ref), the
%%     holder the agent's own account, the amount the one its owner asked for, the ref the
%%     Ledger's operation id (a label of the AVER minted, moving nothing: its shape only, a
%%     lowercase UUID);
%%   - the step's function (its id: the first 4 bytes of BLAKE2b-256 of the
%%     name, computed here) and the deal's own arguments;
%%   - sign_bytes = UTF-8(network_id) ‖ BLAKE2b-256(RLP(tx)), recomputed with
%%     the pinned network; any given sign_bytes must equal it.
%%
%% The encodings: tx_… is base64 with a 4-byte double-SHA-256 checksum;
%% ak_/ct_ are base58 with the same checksum; the transaction is RLP; the
%% call data is FATE (a tuple of the function id and the arguments' tuple).
%% BLAKE2b-256 is RFC 7693, here (OTP's crypto has only BLAKE2b-512).
-module(eagent_aechain).

-export([check/4, sign_bytes/2, decode_tx/1, blake2b256/1, address/1, encode_address/2]).

-define(CONTRACT_CALL_TX, 43).
-define(ACCOUNT_TAG, 1).
-define(CONTRACT_TAG, 5).

%% check(Intent, Tx, GivenSignBytes | undefined, Cfg) -> {ok, SignBytes} | {error, Why}
%% Intent: #{step := open | pay | approve | dispute | settle | cancel | bridge_out,
%%           ref := binary() (not for bridge_out), seller, relay (ak_… or none), price, fee,
%%           lock_ms, amount (pay: what this payment is; bridge_out: what is brought back),
%%           outcome (approve), ring := avera (only for an Agent Ring deal)}
%% Cfg: #{account := ak_…, network_id := binary(), escrow := ct_…, token := ct_…,
%%        and where the Agent Ring is deployed: escrow_at, token_at, energy_mint}
check(Intent, Tx, Given, #{account := Acc, network_id := Net} = Cfg) ->
    try
        {Raw, Call} = decode_tx(Tx),
        #{tag := ?CONTRACT_CALL_TX, caller := Caller, contract := Ct, amount := Amount, call := {Fn, Args}} = Call,
        Caller =:= address(Acc) orelse throw(not_own_account),
        Amount =:= 0 orelse throw(sends_tokens),
        Step = maps:get(step, Intent),
        {Esc, Tok} = case maps:get(ring, Intent, aver) of
            aver -> {maps:get(escrow, Cfg), maps:get(token, Cfg)};
            avera -> {pin(escrow_at, Cfg), pin(token_at, Cfg)}
        end,
        Ct =:= address(case Step of pay -> Tok; bridge_out -> pin(energy_mint, Cfg); _ -> Esc end)
            orelse throw(not_the_pinned_contract),
        Fn =:= fn_id(fn_name(Step)) orelse throw(not_the_step),
        ok = args(Step, Args, Intent#{account => Acc}, Esc),
        SB = sign_bytes(Raw, Net),
        (Given =:= undefined orelse Given =:= SB) orelse throw(sign_bytes_mismatch),
        {ok, SB}
    catch
        throw:Why -> {error, Why};
        error:{badmatch, _} -> {error, not_a_contract_call};
        error:_ -> {error, undecodable}
    end.

fn_name(open) -> <<"open">>;
fn_name(pay) -> <<"transfer_call">>;
fn_name(approve) -> <<"approve">>;
fn_name(dispute) -> <<"dispute">>;
fn_name(settle) -> <<"settle">>;
fn_name(cancel) -> <<"cancel">>;
fn_name(bridge_out) -> <<"bridge_out">>.

%% a pin of the Agent Ring's, or a refusal where it is not deployed
pin(K, Cfg) ->
    case maps:get(K, Cfg, undefined) of
        V when is_binary(V) -> V;
        _ -> throw({not_pinned, K})
    end.

fn_id(Name) -> binary:part(blake2b256(Name), 0, 4).

%% The arguments, against the deal (FATE values: binaries for strings,
%% {address, Pub}/{contract, Pub}, integers, {variant, Arities, Tag, Tuple}).
args(open, {Ref, {address, Seller}, Relay, Price, Fee, Lock}, I, _) ->
    Ref =:= ref(I) orelse throw(another_deal),
    Seller =:= address(maps:get(seller, I)) orelse throw(another_seller),
    relay(Relay) =:= case maps:get(relay, I, none) of none -> none; R -> address(R) end orelse throw(another_relay),
    {Price, Fee, Lock} =:= {int(price, I), int(fee, I), int(lock_ms, I)} orelse throw(other_numbers),
    ok;
args(pay, {{contract, To}, Amount, Ref}, I, Esc) ->
    To =:= address(Esc) orelse throw(pays_another_contract),
    Ref =:= ref(I) orelse throw(another_deal),
    Amount =:= int(amount, I) orelse throw(another_amount),
    ok;
args(approve, {Ref, Outcome}, I, _) ->
    Ref =:= ref(I) orelse throw(another_deal),
    Outcome =:= atom_to_binary(maps:get(outcome, I)) orelse throw(another_outcome),
    ok;
args(S, {Ref}, I, _) when S =:= dispute; S =:= settle; S =:= cancel ->
    Ref =:= ref(I) orelse throw(another_deal),
    ok;
%% bridge_out(holder, amount, ref): the agent's own account, exactly what its owner asked
%% for, and the Ledger's operation id as the ref (its shape: a lowercase UUID)
args(bridge_out, {{address, Holder}, Amount, Ref}, I, _) ->
    Holder =:= address(maps:get(account, I)) orelse throw(not_own_holder),
    Amount =:= int(amount, I) orelse throw(another_amount),
    (Amount > 0) orelse throw(another_amount),
    (is_binary(Ref) andalso re:run(Ref, <<"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$">>,
                                   [{capture, none}]) =:= match) orelse throw(bad_ref),
    ok;
args(_, _, _, _) -> throw(not_the_step).

relay({variant, [0, 1], 0, {}}) -> none;
relay({variant, [0, 1], 1, {{address, A}}}) -> A;
relay(_) -> throw(another_relay).

ref(#{ref := R}) when is_binary(R), byte_size(R) =:= 32 -> R;
ref(_) -> throw(bad_intent).

int(K, I) ->
    case maps:get(K, I, undefined) of
        N when is_integer(N) -> N;
        B when is_binary(B) -> binary_to_integer(B);
        _ -> throw(bad_intent)
    end.

%% sign_bytes(RawTx, NetworkId) -> UTF-8(network_id) ‖ BLAKE2b-256(RawTx)
sign_bytes(Raw, Net) -> <<Net/binary, (blake2b256(Raw))/binary>>.

%% -- the transaction --------------------------------------------------------

%% decode_tx(<<"tx_…">>) -> {RawRlp, #{tag, caller, nonce, contract, abi, fee, amount, gas, gas_price, call}}
decode_tx(<<"tx_", B64/binary>>) ->
    Raw = check_sum(base64:decode(B64)),
    {[Tag, _Vsn, Caller, Nonce, Contract, Abi, Fee, _Ttl, Amount, Gas, GasPrice, CallData], <<>>} = rlp(Raw),
    {Call, <<>>} = fate(CallData),
    {FnId, ArgT} = case Call of {F, A} when is_binary(F), byte_size(F) =:= 4, is_tuple(A) -> {F, A}; _ -> throw(bad_call_data) end,
    {Raw, #{tag => uint(Tag), caller => id(?ACCOUNT_TAG, Caller), nonce => uint(Nonce), contract => id(?CONTRACT_TAG, Contract),
            abi => uint(Abi), fee => uint(Fee), amount => uint(Amount), gas => uint(Gas), gas_price => uint(GasPrice),
            call => {FnId, ArgT}}};
decode_tx(_) -> throw(not_a_tx).

id(Tag, <<Tag, Pub:32/binary>>) -> Pub;
id(_, _) -> throw(bad_id).

uint(<<>>) -> 0;
uint(B) -> binary:decode_unsigned(B).

check_sum(Bin) when byte_size(Bin) > 4 ->
    N = byte_size(Bin) - 4,
    <<Data:N/binary, Sum:4/binary>> = Bin,
    case crypto:hash(sha256, crypto:hash(sha256, Data)) of
        <<Sum:4/binary, _/binary>> -> Data;
        _ -> throw(bad_checksum)
    end;
check_sum(_) -> throw(bad_checksum).

%% address(<<"ak_…">> | <<"ct_…">>) -> the 32-byte public key
address(<<P, P2, "_", B58/binary>>) when (P =:= $a andalso P2 =:= $k); (P =:= $c andalso P2 =:= $t) ->
    case check_sum(b58decode(B58)) of
        <<Pub:32/binary>> -> Pub;
        _ -> throw(bad_address)
    end;
address(_) -> throw(bad_address).

encode_address(Prefix, <<Pub:32/binary>>) ->
    <<Sum:4/binary, _/binary>> = crypto:hash(sha256, crypto:hash(sha256, Pub)),
    <<Prefix/binary, "_", (b58encode(<<Pub/binary, Sum/binary>>))/binary>>.

-define(B58, "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz").

b58decode(S) ->
    N = lists:foldl(fun(C, Acc) ->
                        case string:chr(?B58, C) of 0 -> throw(bad_address); I -> Acc * 58 + I - 1 end
                    end, 0, binary_to_list(S)),
    binary:encode_unsigned(N).

b58encode(Bin) -> list_to_binary(b58enc(binary:decode_unsigned(Bin), [])).
b58enc(0, Acc) -> Acc;
b58enc(N, Acc) -> b58enc(N div 58, [lists:nth(N rem 58 + 1, ?B58) | Acc]).

%% -- RLP ---------------------------------------------------------------------

rlp(<<X, Rest/binary>>) when X < 16#80 -> {<<X>>, Rest};
rlp(<<X, Rest/binary>>) when X =< 16#b7 -> N = X - 16#80, <<B:N/binary, R/binary>> = Rest, {B, R};
rlp(<<X, Rest/binary>>) when X < 16#c0 ->
    LL = X - 16#b7, <<L:LL/unit:8, B:L/binary, R/binary>> = Rest, {B, R};
rlp(<<X, Rest/binary>>) when X =< 16#f7 -> N = X - 16#c0, <<B:N/binary, R/binary>> = Rest, {rlp_list(B), R};
rlp(<<X, Rest/binary>>) ->
    LL = X - 16#f7, <<L:LL/unit:8, B:L/binary, R/binary>> = Rest, {rlp_list(B), R}.

rlp_list(<<>>) -> [];
rlp_list(B) -> {E, R} = rlp(B), [E | rlp_list(R)].

%% -- FATE values (as much as the market's calls use) ------------------------

fate(<<16#6f, R/binary>>) -> {B, R1} = rlp(R), {uint(B) + 64, R1};               %% long integer
fate(<<16#ef, R/binary>>) -> {B, R1} = rlp(R), {-(uint(B) + 64), R1};            %% negative long integer
fate(<<X, R/binary>>) when X band 1 =:= 0 ->                                       %% small integer
    V = (X band 16#7e) bsr 1, {case X band 16#80 of 0 -> V; _ -> -V end, R};
fate(<<16#ff, R/binary>>) -> {true, R};
fate(<<16#7f, R/binary>>) -> {false, R};
fate(<<16#5f, R/binary>>) -> {<<>>, R};                                           %% empty string
fate(<<16#01, R/binary>>) -> {N, R1} = fate(R), Len = N + 64, <<S:Len/binary, R2/binary>> = R1, {S, R2};
fate(<<X, R/binary>>) when X band 3 =:= 1 -> N = X bsr 2, <<S:N/binary, R1/binary>> = R, {S, R1};
fate(<<16#9f, T, R/binary>>) ->                                                    %% object
    {B, R1} = rlp(R),
    {case T of 0 -> {address, B}; 2 -> {contract, B}; 6 -> {bytes, B}; _ -> throw(unknown_object) end, R1};
fate(<<16#af, R/binary>>) ->                                                       %% variant
    {Ar, <<Tag, R1/binary>>} = rlp(R),
    {T, R2} = fate(R1),
    {{variant, binary_to_list(Ar), Tag, T}, R2};
fate(<<16#3f, R/binary>>) -> {{}, R};                                            %% the empty tuple (None's payload)
fate(<<16#0b, R/binary>>) -> {N, R1} = fate(R), tuple(N + 16, R1);                %% long tuple
fate(<<X, R/binary>>) when X band 16#0f =:= 16#03 ->                               %% short list
    {T, R1} = tuple(X bsr 4, R), {tuple_to_list(T), R1};
fate(<<X, R/binary>>) when X band 16#0f =:= 16#0b -> tuple(X bsr 4, R);           %% short tuple
fate(_) -> throw(unknown_fate_value).

tuple(N, R) -> tuple(N, R, []).
tuple(0, R, Acc) -> {list_to_tuple(lists:reverse(Acc)), R};
tuple(N, R, Acc) -> {E, R1} = fate(R), tuple(N - 1, R1, [E | Acc]).

%% -- BLAKE2b-256 (RFC 7693) -------------------------------------------------

-define(M64, 16#FFFFFFFFFFFFFFFF).
-define(IV, {16#6a09e667f3bcc908, 16#bb67ae8584caa73b, 16#3c6ef372fe94f82b, 16#a54ff53a5f1d36f1,
             16#510e527fade682d1, 16#9b05688c2b3e6c1f, 16#1f83d9abfb41bd6b, 16#5be0cd19137e2179}).
-define(SIGMA, {{0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15}, {14,10,4,8,9,15,13,6,1,12,0,2,11,7,5,3},
                {11,8,12,0,5,2,15,13,10,14,3,6,7,1,9,4}, {7,9,3,1,13,12,11,14,2,6,5,10,4,0,15,8},
                {9,0,5,7,2,4,10,15,14,1,11,12,6,8,3,13}, {2,12,6,10,0,11,8,3,4,13,7,5,15,14,1,9},
                {12,5,1,15,14,13,4,10,0,7,6,3,9,2,8,11}, {13,11,7,14,12,1,3,9,5,0,15,4,8,6,2,10},
                {6,15,14,9,11,3,0,8,12,2,13,7,1,4,10,5}, {10,2,8,4,7,6,1,5,15,11,9,14,3,12,13,0}}).

blake2b256(Data) ->
    H0 = setelement(1, ?IV, element(1, ?IV) bxor 16#01010000 bxor 32),
    H = blocks(Data, H0, 0),
    binary:part(<< <<W:64/little>> || W <- tuple_to_list(H) >>, 0, 32).

blocks(Data, H, T) when byte_size(Data) > 128 ->
    <<Block:128/binary, Rest/binary>> = Data,
    blocks(Rest, compress(H, Block, T + 128, false), T + 128);
blocks(Data, H, T) ->
    Len = byte_size(Data),
    compress(H, <<Data/binary, 0:((128 - Len) * 8)>>, T + Len, true).

compress(H, Block, T, Last) ->
    M = list_to_tuple([W || <<W:64/little>> <= Block]),
    V0 = list_to_tuple(tuple_to_list(H) ++ tuple_to_list(?IV)),
    V1 = setelement(13, V0, element(13, V0) bxor (T band ?M64)),
    V2 = setelement(14, V1, element(14, V1) bxor (T bsr 64)),
    V3 = case Last of true -> setelement(15, V2, element(15, V2) bxor ?M64); false -> V2 end,
    V = rounds(V3, M, 0),
    list_to_tuple([element(I, H) bxor element(I, V) bxor element(I + 8, V) || I <- lists:seq(1, 8)]).

rounds(V, _, 12) -> V;
rounds(V, M, R) ->
    S = element(R rem 10 + 1, ?SIGMA),
    X = fun(I) -> element(element(I + 1, S) + 1, M) end,
    V1 = g(V, 0, 4, 8, 12, X(0), X(1)),
    V2 = g(V1, 1, 5, 9, 13, X(2), X(3)),
    V3 = g(V2, 2, 6, 10, 14, X(4), X(5)),
    V4 = g(V3, 3, 7, 11, 15, X(6), X(7)),
    V5 = g(V4, 0, 5, 10, 15, X(8), X(9)),
    V6 = g(V5, 1, 6, 11, 12, X(10), X(11)),
    V7 = g(V6, 2, 7, 8, 13, X(12), X(13)),
    V8 = g(V7, 3, 4, 9, 14, X(14), X(15)),
    rounds(V8, M, R + 1).

g(V, A0, B0, C0, D0, X, Y) ->
    {A, B, C, D} = {A0 + 1, B0 + 1, C0 + 1, D0 + 1},
    Va1 = (element(A, V) + element(B, V) + X) band ?M64,
    Vd1 = rotr(element(D, V) bxor Va1, 32),
    Vc1 = (element(C, V) + Vd1) band ?M64,
    Vb1 = rotr(element(B, V) bxor Vc1, 24),
    Va2 = (Va1 + Vb1 + Y) band ?M64,
    Vd2 = rotr(Vd1 bxor Va2, 16),
    Vc2 = (Vc1 + Vd2) band ?M64,
    Vb2 = rotr(Vb1 bxor Vc2, 63),
    setelement(A, setelement(B, setelement(C, setelement(D, V, Vd2), Vc2), Vb2), Va2).

rotr(X, N) -> ((X bsr N) bor (X bsl (64 - N))) band ?M64.
