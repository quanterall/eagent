-module(eagent_aechain_ring_test).
-include_lib("eunit/include/eunit.hrl").

%% for eagent_chain_test: a bridge_out transaction as the Ledger encodes it
-export([bridge_out/4, bridge_out/5, pay_tx/5, approve_tx/4]).

%% Decode before sign for the Agent Ring (market formats v0.4) and the bridge-out
%% (AGENT_PEER_PROTOCOL §9.3), on transactions made here: a contract call encoded as the
%% Ledger encodes it (RLP, FATE call data, the tx_ checksum), checked by eagent_aechain.
%% Needs nothing from averato_pq: this is eagent's own check, the first of the two.

-define(CALL, 43).

pub(N) -> crypto:hash(sha256, <<"test key ", (integer_to_binary(N))/binary>>).
ak(N) -> eagent_aechain:encode_address(<<"ak">>, pub(N)).
ct(N) -> eagent_aechain:encode_address(<<"ct">>, pub(N)).

cfg() ->
    #{account => ak(1), network_id => <<"ae_test">>,
      escrow => ct(10), token => ct(11),                       %% AVER: MarketEscrow, AverToken
      escrow_at => ct(20), token_at => ct(21),                 %% AVERa: its MarketEscrow, AgentToken
      energy_mint => ct(30)}.

ref() -> <<"0123456789abcdef0123456789abcdef">>.

%% -- what the tests encode --------------------------------------------------------

tx(Caller, Contract, Fn, Args) ->
    Call = fate({binary:part(eagent_aechain:blake2b256(Fn), 0, 4), list_to_tuple(Args)}),
    Raw = iolist_to_binary(rlp([uint(?CALL), uint(1), <<1, (pub_of(Caller))/binary>>, uint(7), <<5, (pub_of(Contract))/binary>>,
               uint(3), uint(100000), uint(0), uint(0), uint(50000), uint(1000000000), Call])),
    <<Sum:4/binary, _/binary>> = crypto:hash(sha256, crypto:hash(sha256, Raw)),
    <<"tx_", (base64:encode(<<Raw/binary, Sum/binary>>))/binary>>.

pub_of(Address) -> eagent_aechain:address(Address).

uint(0) -> <<>>;
uint(N) -> binary:encode_unsigned(N).

rlp(L) when is_list(L) -> P = iolist_to_binary([rlp(E) || E <- L]), [len(16#c0, P), P];
rlp(<<X>>) when X < 16#80 -> <<X>>;
rlp(B) when is_binary(B) -> [len(16#80, B), B].

len(Off, B) when byte_size(B) =< 55 -> Off + byte_size(B);
len(Off, B) -> L = binary:encode_unsigned(byte_size(B)), [Off + 55 + byte_size(L), L].

fate(I) when is_integer(I), I >= 0, I < 64 -> <<(I bsl 1)>>;
fate(I) when is_integer(I), I >= 64 -> <<16#6f, (iolist_to_binary(rlp(uint(I - 64))))/binary>>;
fate({address, P}) -> <<16#9f, 0, (iolist_to_binary(rlp(P)))/binary>>;
fate({contract, P}) -> <<16#9f, 2, (iolist_to_binary(rlp(P)))/binary>>;
fate(<<>>) -> <<16#5f>>;                                                             %% the empty string
fate(B) when is_binary(B), byte_size(B) < 64 -> <<((byte_size(B) bsl 2) bor 1), B/binary>>;
fate(T) when is_tuple(T), tuple_size(T) < 16 ->
    <<((tuple_size(T) bsl 4) bor 16#0b), (<< <<(fate(E))/binary>> || E <- tuple_to_list(T) >>)/binary>>.

%% bridge_out(holder, amount, ref): the ref is the Ledger's operation id (a lowercase UUID)
-define(OP_ID, <<"123e4567-e89b-42d3-a456-426614174000">>).
bridge_out(Caller, Holder, Amount) -> bridge_out(Caller, ct(30), Holder, Amount).
bridge_out(Caller, Contract, Holder, Amount) -> bridge_out(Caller, Contract, Holder, Amount, ?OP_ID).
bridge_out(Caller, Contract, Holder, Amount, Ref) ->
    tx(Caller, Contract, <<"bridge_out">>, [{address, pub_of(Holder)}, Amount, Ref]).

pay(Token, Escrow, Amount) ->
    tx(ak(1), Token, <<"transfer_call">>, [{contract, pub_of(Escrow)}, Amount, ref()]).

%% -- the encoder is the decoder's inverse ---------------------------------------

encoder_test() ->
    {_, #{caller := C, contract := K, call := {Fn, {{address, H}, 250000, ?OP_ID}}}} = eagent_aechain:decode_tx(bridge_out(ak(1), ak(1), 250000)),
    ?assertEqual({pub(1), pub(30), pub(1)}, {C, K, H}),
    ?assertEqual(binary:part(eagent_aechain:blake2b256(<<"bridge_out">>), 0, 4), Fn).

%% -- bridge-out -----------------------------------------------------------------

bo(Amount) -> #{step => bridge_out, amount => Amount}.

bridge_out_signed_only_as_asked_test() ->
    C = cfg(),
    ?assertMatch({ok, <<"ae_test", _:32/binary>>}, eagent_aechain:check(bo(250000), bridge_out(ak(1), ak(1), 250000), undefined, C)),
    %% another holder, another amount, nothing, another contract, another function
    ?assertEqual({error, not_own_holder}, eagent_aechain:check(bo(250000), bridge_out(ak(1), ak(2), 250000), undefined, C)),
    ?assertEqual({error, another_amount}, eagent_aechain:check(bo(250000), bridge_out(ak(1), ak(1), 250001), undefined, C)),
    ?assertEqual({error, another_amount}, eagent_aechain:check(bo(0), bridge_out(ak(1), ak(1), 0), undefined, C)),
    ?assertEqual({error, not_the_pinned_contract},
                 eagent_aechain:check(bo(250000), bridge_out(ak(1), ct(10), ak(1), 250000), undefined, C)),
    ?assertEqual({error, not_the_step},
                 eagent_aechain:check(bo(250000), tx(ak(1), ct(30), <<"bridge_in">>, [{address, pub(1)}, 250000, ?OP_ID]), undefined, C)),
    %% the ref: the Ledger's operation id, a lowercase UUID, and nothing else
    ?assertEqual({error, bad_ref}, eagent_aechain:check(bo(250000), bridge_out(ak(1), ct(30), ak(1), 250000, <<"123E4567-E89B-42D3-A456-426614174000">>), undefined, C)),
    ?assertEqual({error, bad_ref}, eagent_aechain:check(bo(250000), bridge_out(ak(1), ct(30), ak(1), 250000, <<"deal-ref">>), undefined, C)),
    ?assertEqual({error, bad_ref}, eagent_aechain:check(bo(250000), bridge_out(ak(1), ct(30), ak(1), 250000, <<>>), undefined, C)),
    %% two arguments (the old assumption): not bridge_out as deployed
    ?assertEqual({error, not_the_step},
                 eagent_aechain:check(bo(250000), tx(ak(1), ct(30), <<"bridge_out">>, [{address, pub(1)}, 250000]), undefined, C)),
    %% from another account
    ?assertEqual({error, not_own_account}, eagent_aechain:check(bo(250000), bridge_out(ak(2), ak(1), 250000), undefined, C)),
    %% where the Agent Ring isn't pinned, nothing is signed
    ?assertEqual({error, {not_pinned, energy_mint}},
                 eagent_aechain:check(bo(250000), bridge_out(ak(1), ak(1), 250000), undefined, maps:remove(energy_mint, C))),
    %% sign_bytes given must be the network's, for this transaction
    Tx = bridge_out(ak(1), ak(1), 250000),
    {ok, SB} = eagent_aechain:check(bo(250000), Tx, undefined, C),
    ?assertEqual({ok, SB}, eagent_aechain:check(bo(250000), Tx, SB, C)),
    ?assertEqual({error, sign_bytes_mismatch}, eagent_aechain:check(bo(250000), Tx, <<"ae_mainnet", (binary:part(SB, 7, 32))/binary>>, C)).

%% -- the rings: only the address says which token moves -----------------------

pay_intent(Ring) -> maps:merge(#{step => pay, ref => ref(), amount => 2500000}, case Ring of aver -> #{}; avera -> #{ring => avera} end).

rings_test() ->
    C = cfg(),
    %% an AVER deal pays AverToken into the AVER escrow
    ?assertMatch({ok, _}, eagent_aechain:check(pay_intent(aver), pay(ct(11), ct(10), 2500000), undefined, C)),
    %% an AVERa deal pays AgentToken into its own escrow
    ?assertMatch({ok, _}, eagent_aechain:check(pay_intent(avera), pay(ct(21), ct(20), 2500000), undefined, C)),
    %% the same function id, the other token: refused either way
    ?assertEqual({error, not_the_pinned_contract}, eagent_aechain:check(pay_intent(aver), pay(ct(21), ct(20), 2500000), undefined, C)),
    ?assertEqual({error, not_the_pinned_contract}, eagent_aechain:check(pay_intent(avera), pay(ct(11), ct(10), 2500000), undefined, C)),
    %% the right token into the other ring's escrow
    ?assertEqual({error, pays_another_contract}, eagent_aechain:check(pay_intent(avera), pay(ct(21), ct(10), 2500000), undefined, C)),
    %% an AVERa deal where the Agent Ring isn't pinned
    ?assertEqual({error, {not_pinned, escrow_at}},
                 eagent_aechain:check(pay_intent(avera), pay(ct(21), ct(20), 2500000), undefined, maps:without([escrow_at, token_at], C))).

%% The encoder above against the Ledger's own transactions (the Averato team's
%% MARKET_TX_VECTORS_v1, test fixture): every one whose arguments it can encode is
%% re-encoded byte for byte, the RLP and the FATE call data. Skipped where the fixture
%% is not here (the published tree).
real_transactions_test() ->
    F = filename:join([code:lib_dir(agents), "..", "..", "..", "..", "apps", "agents", "test", "fixtures", "market-tx-v1.json"]),
    case file:read_file(F) of
        {error, _} -> ?debugMsg("SKIPPED: market-tx-v1.json is not here");
        {ok, B} ->
            Signs = maps:get(<<"sign">>, json:decode(B)),
            Done = [Step || #{<<"step">> := Step, <<"tx">> := Tx} <- Signs, reencodes(Tx)],
            ?assert(length(Done) >= 3),
            ?debugFmt("re-encoded byte for byte: ~p", [Done])
    end.

reencodes(<<"tx_", B64/binary>>) ->
    Bin = base64:decode(B64),
    Raw = binary:part(Bin, 0, byte_size(Bin) - 4),
    {Fields, <<>>} = unrlp(Raw),
    CallData = lists:last(Fields),
    {_, #{call := {Fn, Args}}} = eagent_aechain:decode_tx(<<"tx_", B64/binary>>),
    try fate({Fn, Args}) of
        CallData -> ?assertEqual(Raw, iolist_to_binary(rlp(Fields))), true;
        Other -> ?assertEqual(CallData, Other)
    catch error:function_clause -> false       %% an argument this encoder doesn't make (open's option)
    end.

unrlp(<<X, R/binary>>) when X < 16#80 -> {<<X>>, R};
unrlp(<<X, R/binary>>) when X =< 16#b7 -> N = X - 16#80, <<B:N/binary, R1/binary>> = R, {B, R1};
unrlp(<<X, R/binary>>) when X < 16#c0 -> LL = X - 16#b7, <<L:LL/unit:8, B:L/binary, R1/binary>> = R, {B, R1};
unrlp(<<X, R/binary>>) when X =< 16#f7 -> N = X - 16#c0, <<B:N/binary, R1/binary>> = R, {unlist(B), R1};
unrlp(<<X, R/binary>>) -> LL = X - 16#f7, <<L:LL/unit:8, B:L/binary, R1/binary>> = R, {unlist(B), R1}.
unlist(<<>>) -> [];
unlist(B) -> {E, R} = unrlp(B), [E | unlist(R)].

%% A bridge-out transaction for the Averato team (EAGENT_BRIDGE_OUT_VECTOR names a file):
%% made with the encoder checked above against the Ledger's own transactions, on the test
%% city's pins, signed by a TEST-ONLY ed25519 key over sign_bytes (UTF-8(network_id) ‖
%% BLAKE2b-256(tx)), as the chain requires, and the five checks' expected outcomes.
bridge_out_vector_test() ->
    Seed = crypto:hash(sha256, <<"eagent bridge-out vector: TEST ONLY">>),
    {Pub, _} = crypto:generate_key(eddsa, ed25519, Seed),
    Agent = eagent_aechain:encode_address(<<"ak">>, Pub),
    %% made-up addresses here (nothing of the test city is published); the vector for the Averato
    %% team takes the test city's own from EAGENT_PINS (TEST_CITY_CHAIN_PINS.json) when it is given
    Pins = maps:merge(#{account => Agent, network_id => <<"ae_dev">>,
                        escrow => ct(10), token => ct(11), escrow_at => ct(20), token_at => ct(21), energy_mint => ct(30)},
                      pins_file(os:getenv("EAGENT_PINS"))),
    Em = maps:get(energy_mint, Pins),
    Tx = bridge_out(Agent, Em, Agent, 250000),
    {ok, SB} = eagent_aechain:check(#{step => bridge_out, amount => 250000}, Tx, undefined, Pins),
    Sig = crypto:sign(eddsa, none, SB, [Seed, ed25519]),
    ?assert(crypto:verify(eddsa, none, SB, Sig, [Pub, ed25519])),
    Other = eagent_aechain:encode_address(<<"ak">>, crypto:hash(sha256, <<"someone else">>)),
    Refuse = [{<<"another holder">>, bridge_out(Agent, Em, Other, 250000), 250000},
              {<<"more than the owner asked">>, bridge_out(Agent, Em, Agent, 250001), 250000},
              {<<"not EnergyMint (the AVER escrow)">>, bridge_out(Agent, maps:get(escrow, Pins), Agent, 250000), 250000},
              {<<"from another account">>, bridge_out(Other, Em, Agent, 250000), 250000}],
    V = #{<<"format">> => <<"fvllmp-bridge-out-vector/1">>, <<"made_by">> => <<"eagent (eagent_aechain_ring_test)">>,
          <<"warning">> => <<"TEST-ONLY key. Never use it.">>,
          <<"pins">> => maps:map(fun(_, X) -> X end, maps:without([account], Pins)),
          <<"agent">> => #{<<"account">> => Agent, <<"seed_hex">> => binary:encode_hex(Seed, lowercase),
                           <<"public_key_hex">> => binary:encode_hex(Pub, lowercase)},
          <<"owner_asked">> => #{<<"frame">> => #{<<"type">> => <<"market.bring-back">>, <<"amount">> => <<"250000">>}},
          <<"call">> => #{<<"contract">> => Em, <<"function">> => <<"bridge_out">>,
                          <<"function_id">> => binary:encode_hex(binary:part(eagent_aechain:blake2b256(<<"bridge_out">>), 0, 4), lowercase),
                          <<"args">> => [Agent, <<"250000">>, ?OP_ID], <<"signature">> => <<"bridge_out(holder : address, amount : int, ref : string)">>},
          <<"tx">> => Tx, <<"sign_bytes_hex">> => binary:encode_hex(SB, lowercase),
          <<"signature_hex">> => binary:encode_hex(Sig, lowercase),
          <<"market_sign">> => #{<<"type">> => <<"market.sign">>, <<"purpose">> => <<"tx">>, <<"step">> => <<"bridge-out">>,
                                 <<"tx">> => Tx, <<"sign_bytes">> => binary:encode_hex(SB, lowercase), <<"ref">> => null},
          <<"refused">> => [#{<<"why">> => W, <<"tx">> => X,
                              <<"eagent_says">> => iolist_to_binary(io_lib:format("~0p", [element(2, eagent_aechain:check(#{step => bridge_out, amount => A}, X, undefined, Pins))]))}
                            || {W, X, A} <- Refuse]},
    [?assertMatch({error, _}, eagent_aechain:check(#{step => bridge_out, amount => A}, X, undefined, Pins)) || {_, X, A} <- Refuse],
    case os:getenv("EAGENT_BRIDGE_OUT_VECTOR") of
        F when is_list(F), F =/= "" -> ok = file:write_file(F, json:format(V)), ?debugFmt("bridge-out vector written to ~s", [F]);
        _ -> ok
    end.

%% the test city's pins from a file (TEST_CITY_CHAIN_PINS.json), only to write the vector for it
pins_file(F) when is_list(F), F =/= "" ->
    {ok, B} = file:read_file(F),
    J = json:decode(B),
    maps:from_list([{K, V} || {JK, K} <- [{<<"network_id">>, network_id}, {<<"market_escrow">>, escrow}, {<<"aver_token">>, token},
                                          {<<"market_escrow_at">>, escrow_at}, {<<"agent_token">>, token_at},
                                          {<<"energy_mint">>, energy_mint}], V <- [maps:get(JK, J, undefined)], is_binary(V)]);
pins_file(_) -> #{}.

%% -- the Averato team's own vectors (test fixtures, not published) ------------------------
%% Every step they signed with their key process goes through eagent's own path to the same
%% sign_bytes, and their signature verifies with the agent's key; every one they refuse,
%% eagent refuses too. Skipped where the fixtures are not here (the published tree).

fixture(Name) ->
    F = filename:join([code:lib_dir(agents), "..", "..", "..", "..", "apps", "agents", "test", "fixtures", Name]),
    case file:read_file(F) of {ok, B} -> json:decode(B); _ -> none end.

cfg_of(#{<<"network_id">> := N, <<"agent_account">> := A, <<"pinned">> := P}) ->
    maps:from_list([{account, A}, {network_id, N}]
                   ++ [{K, V} || {J, K} <- [{<<"market_escrow">>, escrow}, {<<"aver_token">>, token},
                                            {<<"market_escrow_at">>, escrow_at}, {<<"agent_token">>, token_at},
                                            {<<"energy_mint">>, energy_mint}], V <- [maps:get(J, P, undefined)], V =/= undefined]
                   %% a vector that pins neither (the bridge-out's) still needs them in the config: made up
                   ++ [{escrow, ct(10)} || not is_map_key(<<"market_escrow">>, P)]
                   ++ [{token, ct(11)} || not is_map_key(<<"aver_token">>, P)]).

signed_as_theirs(V, Asked, Tx, SBHex, SigHex) ->
    Cfg = cfg_of(V),
    {ok, SB} = eagent_aechain:check(eagent_chain:intent(Asked), Tx, undefined, Cfg),
    ?assertEqual(string:lowercase(SBHex), binary:encode_hex(SB, lowercase)),
    Pub = eagent_aechain:address(maps:get(account, Cfg)),
    ?assert(crypto:verify(eddsa, none, SB, binary:decode_hex(SigHex), [Pub, ed25519])).

averato_market_avera_vectors_test() ->
    case fixture("averato-market-avera-v1.json") of
        none -> ?debugMsg("SKIPPED: averato-market-avera-v1.json is not here");
        V ->
            Signed = [begin signed_as_theirs(V, A, Tx, SB, Sig), maps:get(<<"step">>, A) end
                      || #{<<"asked">> := A, <<"tx">> := Tx, <<"sign_bytes">> := SB, <<"signature">> := Sig} <- maps:get(<<"sign">>, V)],
            ?assertEqual(6, length(Signed)),
            [?assertMatch({error, _}, eagent_aechain:check(eagent_chain:intent(A), Tx, undefined, cfg_of(V)))
             || #{<<"asked">> := A, <<"tx">> := Tx} <- maps:get(<<"refuse">>, V)],
            ?assertEqual(4, length(maps:get(<<"refuse">>, V)))
    end.

averato_bridge_out_vectors_test() ->
    case fixture("averato-bridge-out-v1.json") of
        none -> ?debugMsg("SKIPPED: averato-bridge-out-v1.json is not here");
        V ->
            Asked = maps:get(<<"asked">>, V),
            [signed_as_theirs(V, Asked, Tx, SB, Sig)
             || #{<<"tx">> := Tx, <<"sign_bytes">> := SB, <<"signature">> := Sig} <- maps:get(<<"sign">>, V)],
            Refused = [{maps:get(<<"why">>, R), eagent_aechain:check(eagent_chain:intent(maps:get(<<"asked">>, R, Asked)),
                                                                     maps:get(<<"tx">>, R), undefined, cfg_of(V))}
                       || R <- maps:get(<<"refuse">>, V)],
            [?assertMatch({_, {error, _}}, X) || X <- Refused],
            ?assertEqual(6, length(Refused)),
            ?debugFmt("their refusals, eagent's reasons: ~p", [[{W, E} || {W, {error, E}} <- Refused]])
    end.

%% for eagent_chain_test: an escrow step of a deal, as the Ledger encodes it
pay_tx(Caller, Token, Escrow, Amount, Ref) ->
    tx(Caller, Token, <<"transfer_call">>, [{contract, pub_of(Escrow)}, Amount, Ref]).
approve_tx(Caller, Escrow, Ref, Outcome) ->
    tx(Caller, Escrow, <<"approve">>, [Ref, Outcome]).

