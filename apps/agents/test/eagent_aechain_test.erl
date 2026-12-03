-module(eagent_aechain_test).
-include_lib("eunit/include/eunit.hrl").

% These read the Averato team's test data (test/fixtures/market-tx-v1.json), which is kept
% out of the published tree: without it, they are skipped, saying so.
fixture_test_() ->
    case filelib:is_regular(filename:join(code:lib_dir(agents), "test/fixtures/market-tx-v1.json")) of
        false -> ?debugMsg("SKIPPED: test/fixtures/market-tx-v1.json is not here (kept out of the published tree)"), [];
        true -> [{"addresses", fun addresses/0}, {"signed steps", fun signed_steps/0}, {"refused", fun refused/0}, {"other intent", fun other_intent/0}, {"open without relay", fun open_without_relay/0}]
    end.


%% Decode before sign, against the Averato team's MARKET_TX_VECTORS_v1.json
%% (prepared by their Ledger's encoder, for a test-only key): the six escrow
%% steps are decoded to the vectors' fields and give exactly their
%% sign_bytes, whose signature verifies with the agent's account key; the six
%% transactions eagent must refuse are refused, each for its reason.

vectors() ->
    {ok, B} = file:read_file(filename:join(code:lib_dir(agents), "test/fixtures/market-tx-v1.json")),
    json:decode(B).

cfg(V) ->
    #{account => maps:get(<<"agent_account">>, V), network_id => maps:get(<<"network_id">>, V),
      escrow => maps:get(<<"market_escrow">>, maps:get(<<"pinned">>, V)),
      token => maps:get(<<"aver_token">>, maps:get(<<"pinned">>, V))}.

%% What the agent asked for, from the deal (the vectors' "deal" and accounts).
intent(Step, V) ->
    #{<<"ref">> := Ref, <<"price">> := P, <<"fee">> := F, <<"lock_ms">> := L} = maps:get(<<"deal">>, V),
    Base = #{step => Step, ref => Ref},
    case Step of
        open -> Base#{seller => maps:get(<<"seller_account">>, V), relay => maps:get(<<"relay_account">>, V),
                      price => P, fee => F, lock_ms => L};
        pay -> Base#{amount => P};
        approve -> Base#{outcome => release};
        _ -> Base
    end.

blake2b_test() ->
    %% RFC 7693 appendix A ("abc", BLAKE2b-512 there; here the 256-bit form, as Python's hashlib)
    ?assertEqual(<<"bddd813c634239723171ef3fee98579b94964e3bb1cb3e427262c8c068d52319">>,
                 binary:encode_hex(eagent_aechain:blake2b256(<<"abc">>), lowercase)),
    ?assertEqual(<<"0e5751c026e543b2e8ab2eb06099daa1d1e5df47778f7787faab45cdf12fe3a8">>,
                 binary:encode_hex(eagent_aechain:blake2b256(<<>>), lowercase)).

addresses() ->
    V = vectors(),
    [?assertEqual(A, eagent_aechain:encode_address(binary:part(A, 0, 2), eagent_aechain:address(A)))
     || A <- [maps:get(<<"agent_account">>, V), maps:get(<<"seller_account">>, V),
              maps:get(<<"market_escrow">>, maps:get(<<"pinned">>, V))]],
    ?assertThrow(bad_checksum, eagent_aechain:address(<<"ak_2aEF6T7zt2wmioL9Qk3Q62qHFvxrEgc13LcWvw51B1ND1BUHQu">>)).

signed_steps() ->
    V = vectors(), Cfg = cfg(V),
    AccPub = eagent_aechain:address(maps:get(<<"agent_account">>, V)),
    [begin
         Step = binary_to_atom(S),
         Given = binary:decode_hex(SBHex),
         {ok, SB} = eagent_aechain:check(intent(Step, V), Tx, Given, Cfg),
         ?assertEqual(Given, SB),
         %% the vectors' signature is over exactly these bytes, by the account's key
         ?assert(crypto:verify(eddsa, none, SB, binary:decode_hex(Sig), [AccPub, ed25519])),
         %% and the decoded fields are the vectors'
         {_, #{nonce := N, gas := G}} = eagent_aechain:decode_tx(Tx),
         ?assertEqual({maps:get(<<"nonce">>, D), maps:get(<<"gas_limit">>, D)}, {N, G})
     end || #{<<"step">> := S, <<"tx">> := Tx, <<"sign_bytes">> := SBHex, <<"signature">> := Sig, <<"decoded">> := D}
                <- maps:get(<<"sign">>, V)],
    ?assertEqual(6, length(maps:get(<<"sign">>, V))).

refused() ->
    V = vectors(), Cfg = cfg(V),
    Got = [begin
               #{<<"step">> := S} = Asked,
               I0 = intent(binary_to_atom(S), V),
               I = case Asked of
                       #{<<"amount">> := A} -> I0#{amount => A};
                       #{<<"outcome">> := O} -> I0#{outcome => binary_to_atom(O)};
                       _ -> I0
                   end,
               {Why, eagent_aechain:check(I, Tx, binary:decode_hex(SB), Cfg)}
           end || #{<<"why">> := Why, <<"asked">> := Asked, <<"tx">> := Tx, <<"sign_bytes">> := SB} <- maps:get(<<"refuse">>, V)],
    ?assertEqual(6, length(Got)),
    [?assertMatch({_, {error, _}}, G) || G <- Got],
    ?assertEqual([pays_another_contract, not_the_step, another_outcome, another_deal, another_amount, sign_bytes_mismatch],
                 [W || {_, {error, W}} <- Got]).

%% a step asked with other numbers than the transaction carries: refused
other_intent() ->
    V = vectors(), Cfg = cfg(V),
    [#{<<"tx">> := Open} | _] = maps:get(<<"sign">>, V),
    I = intent(open, V),
    ?assertEqual({error, other_numbers}, eagent_aechain:check(I#{fee => <<"1">>}, Open, undefined, Cfg)),
    ?assertEqual({error, another_relay}, eagent_aechain:check(I#{relay => none}, Open, undefined, Cfg)),
    ?assertEqual({error, not_own_account}, eagent_aechain:check(I, Open, undefined, Cfg#{account => maps:get(<<"seller_account">>, V)})),
    %% the network is pinned: bytes made for this network don't pass on another
    [#{<<"sign_bytes">> := DevSB} | _] = maps:get(<<"sign">>, V),
    ?assertEqual({error, sign_bytes_mismatch},
                 eagent_aechain:check(I, Open, binary:decode_hex(DevSB), Cfg#{network_id => <<"ae_mainnet">>})),
    {ok, <<"ae_mainnet", _:32/binary>>} = eagent_aechain:check(I, Open, undefined, Cfg#{network_id => <<"ae_mainnet">>}).

%% The escrow's open without a relay: option(address) is None, the variant
%% with tag 0 and the empty tuple (FATE 0x3f), as the test city's Ledger
%% prepares it. The vectors only had Some(relay); the first real direct
%% purchase (3 December 2026) needed this.
open_without_relay() ->
    V = vectors(), Cfg = cfg(V),
    [#{<<"tx">> := Open} | _] = maps:get(<<"sign">>, V),
    {Raw, _} = eagent_aechain:decode_tx(Open),
    Fields = rlp_items(Raw),
    CallData = lists:last(Fields),
    Some = <<16#af, 16#82, 0, 1, 1, 16#1b, 16#9f, 0, 16#a0>>,
    [Before, AfterSome] = binary:split(CallData, Some),
    <<_Relay:32/binary, After/binary>> = AfterSome,
    None = <<16#af, 16#82, 0, 1, 0, 16#3f>>,
    CD2 = <<Before/binary, None/binary, After/binary>>,
    Tx2 = encode_tx(lists:droplast(Fields) ++ [CD2]),
    I = #{step => open, ref => maps:get(<<"ref">>, maps:get(<<"deal">>, V)), seller => maps:get(<<"seller_account">>, V),
          relay => none, price => <<"7500000">>, fee => <<"375000">>, lock_ms => <<"1209600000">>},
    {ok, <<"ae_dev", _:32/binary>>} = eagent_aechain:check(I, Tx2, undefined, Cfg),
    %% and asked with a relay, the same transaction is refused
    ?assertEqual({error, another_relay}, eagent_aechain:check(I#{relay => maps:get(<<"relay_account">>, V)}, Tx2, undefined, Cfg)).

%% RLP, for re-making a vector's transaction in the test
rlp_items(<<X, R/binary>>) when X >= 16#c0, X =< 16#f7 -> items(binary:part(R, 0, X - 16#c0));
rlp_items(<<X, R/binary>>) when X > 16#f7 -> LL = X - 16#f7, <<L:LL/unit:8, B:L/binary, _/binary>> = R, items(B).
items(<<>>) -> [];
items(<<X, R/binary>>) when X < 16#80 -> [<<X>> | items(R)];
items(<<X, R/binary>>) when X =< 16#b7 -> N = X - 16#80, <<B:N/binary, R1/binary>> = R, [B | items(R1)];
items(<<X, R/binary>>) when X < 16#c0 -> LL = X - 16#b7, <<L:LL/unit:8, B:L/binary, R1/binary>> = R, [B | items(R1)].
enc(L) when is_list(L) -> P = iolist_to_binary([enc(E) || E <- L]), <<(len(16#c0, byte_size(P)))/binary, P/binary>>;
enc(<<X>>) when X < 16#80 -> <<X>>;
enc(B) -> <<(len(16#80, byte_size(B)))/binary, B/binary>>.
len(Off, N) when N =< 55 -> <<(Off + N)>>;
len(Off, N) -> L = binary:encode_unsigned(N), <<(Off + 55 + byte_size(L)), L/binary>>.
encode_tx(Fields) ->
    Raw = enc(Fields),
    <<Sum:4/binary, _/binary>> = crypto:hash(sha256, crypto:hash(sha256, Raw)),
    <<"tx_", (base64:encode(<<Raw/binary, Sum/binary>>))/binary>>.
