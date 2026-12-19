-module(eagent_chain_test).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

%% An agent's own AVER account (protocol 2.3 §9.3), with the Averato team's
%% key process (averato-pq-keyd, chain.rs): the chain key made once and
%% apart; only the Ledger's opening text signed; the escrow steps of their
%% MARKET_TX_VECTORS_v1.json, re-made as from this agent's own account,
%% signed only after both checks (eagent's and the key process's) and
%% verifying by the account's key; everything else refused. Skipped where
%% averato_pq isn't built (native/build.sh).

%% averato_pq (the Averato team's library) is not part of eagent (2026-12-17): its tests run only where it is
%% installed, the module as well as its built files; files left from an old build are not enough.
built() -> code:which(averato_pq) =/= non_existing andalso built_files().

built_files() -> filelib:is_regular(filename:join(code:priv_dir(agents), "averato-pq-keyd")).

chain_test_() ->
    case built() of
        false -> ?debugMsg("SKIPPED: averato_pq is not built (native/build.sh)"), [];
        true ->
            {setup, fun setup/0, fun cleanup/1,
             fun(W) -> [{timeout, 60, {N, fun() -> F(W) end}} || {N, F} <- [
                 {"the chain key: made once, its account", fun key/1},
                 {"only the Ledger's opening text is signed", fun opening/1},
                 {"the six steps, from this account: signed after both checks", fun steps/1},
                 {"refused: another account, other numbers, another step", fun refused/1},
                 {"market.sign, purpose account: only with a market scope", fun market_account/1},
                 {"market.sign, purpose tx: only the step eagent asked for, on its own deal", fun market_tx/1},
                 {"an offer in, checked: the seller's, its terms, the relay contract by both", fun offer_in/1},
                 {"buying: within the grant and budget, the purchase signed, deal_ref as specified", fun buying/1},
                 {"the seller's answer: only its own signature over that statement; the deal, then open", fun answered/1},
                 {"market vectors for the Averato team (EAGENT_MARKET_VECTORS=<file>)", fun market_vectors/1},
                 {"selling: the agent's offer, a buyer's purchase checked, countersigned or declined", fun selling/1},
                 {"the market tools: offers listed, a purchase within the budget", fun market_tools/1},
                 {"market.deal: checked against eagent's record; pay asked for once", fun deal_followed/1},
                 {"decisions: release, refund, dispute, cancel only as the state and role allow", fun decisions/1},
                 {"an offer passed to an agent with market_buy: it is asked to consider it", fun considered/1},
                 {"bridge-out (§9.3): only as its owner asked, from its own account, to the pinned EnergyMint", fun bridge_out/1},
                 {"an AVERa deal: its ring in every step it asks for (the key process checks each)", fun avera_steps/1},
                 {"an AVERa deal's steps signed after both checks; the other ring's token or escrow refused", fun avera_signed/1}]] end}
    end.

vectors() ->
    {ok, B} = file:read_file(filename:join(code:lib_dir(agents), "test/fixtures/market-tx-v1.json")),
    json:decode(B).

setup() ->
    T = "/tmp/eagent-chain-" ++ integer_to_list(erlang:unique_integer([positive])),
    ok = filelib:ensure_path(T ++ "/keys"), file:change_mode(T ++ "/keys", 8#700),
    V = vectors(),
    #{<<"pinned">> := #{<<"market_escrow">> := E, <<"aver_token">> := Tk}, <<"network_id">> := N} = V,
    ok = file:write_file(T ++ "/keys/chain.json",
                         json:encode(#{network_id => N, market_escrow => E, aver_token => Tk, max_fee => <<"2000000000000000">>})),
    application:set_env(agents, keyd_dir, T ++ "/keys"),
    application:set_env(agents, pq_backend, eagent_pq_averato),
    os:putenv("AGENTS_DATA_DIR", T ++ "/data"), os:putenv("AGENTS_STATS_DIR", T ++ "/stats"),
    {ok, _} = eagent_keyd:start_link(#{dir => T ++ "/keys", socket => T ++ ".sock"}),
    {ok, Acc} = eagent_chain:open_account(<<"chain-agent">>),
    catch gen_server:stop(eagent_averato),
    {ok, Av} = eagent_averato:start_link(), unlink(Av),
    #{dir => T, account => Acc, vectors => V}.

cleanup(#{dir := T}) ->
    eagent_keyd:stop(), application:unset_env(agents, keyd_dir), application:unset_env(agents, pq_backend),
    catch gen_server:stop(eagent_averato),
    os:unsetenv("AGENTS_DATA_DIR"), os:unsetenv("AGENTS_STATS_DIR"), os:cmd("rm -rf " ++ T).

-define(V1, <<"9ec14806151afae3aa51a8861ca4788cfe39727d32c22fab8d1f92f30daae3eb">>).

%% The agent made a member with these scopes (the operator's grant and acceptance).
member(Inst, Scopes) -> member(Inst, Scopes, #{}).
member(Inst, Scopes, More) ->
    {ok, OpPub, OpPriv} = eagent_sig:keygen(ed25519, <<"op-", Inst/binary>>),
    {ok, AgPub, _} = eagent_membership:instance_key(Inst),
    T = fun(S) -> list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second) + S, [{offset, "Z"}])) end,
    Terms = maps:merge(#{<<"class">> => <<"owner-agent">>, <<"scopes">> => Scopes, <<"max_delegation_depth">> => 3,
                         <<"operator_accepts">> => ?V1}, More),
    {ok, G} = eagent_membership:grant({OpPub, OpPriv}, eagent_sig:id(AgPub), Terms, T(-60), T(86400), #{}),
    {ok, OA} = eagent_membership:operator_acceptance({OpPub, OpPriv}, ?V1, T(-60), <<"Op">>, #{}),
    ok = eagent_membership:store(Inst, #{<<"grant">> => G, <<"operator">> => eagent_membership:operator(OpPub, [OA])}).

key(#{account := Acc, dir := T}) ->
    <<"ak_", _/binary>> = Acc,
    ?assertEqual({ok, Acc}, eagent_chain:account(<<"chain-agent">>)),
    ?assertEqual({ok, Acc}, eagent_chain:open_account(<<"chain-agent">>)),
    ?assertEqual({error, {keyd, <<"key_exists">>}}, eagent_keyd:chain_new(<<"chain-agent-chain">>)),
    {ok, #file_info{mode = M}} = file:read_file_info(T ++ "/keys/chain-agent-chain.chain.key"),
    ?assertEqual(8#600, M band 8#777).

opening(#{account := Acc}) ->
    Text = <<"Averato Ledger: open an AVER account for an agent of did:fvllmp:ab5d; nonce 42">>,
    {ok, #{account := Acc, signature := Sig}} = eagent_chain:sign_opening(<<"chain-agent">>, Text),
    ?assert(crypto:verify(eddsa, none, Text, binary:decode_hex(Sig), [eagent_aechain:address(Acc), ed25519])),
    ?assertEqual({error, not_an_opening_text}, eagent_chain:sign_opening(<<"chain-agent">>, <<"pay me">>)),
    %% the key process refuses it too, asked directly
    ?assertEqual({error, {keyd, <<"not_an_opening_text">>}}, eagent_keyd:chain_sign_text(<<"chain-agent-chain">>, <<"pay me">>)).

%% The step as eagent's records give it to the key process.
step(Name, V) ->
    #{<<"deal">> := #{<<"ref">> := Ref, <<"price">> := P, <<"fee">> := F, <<"lock_ms">> := L}} = V,
    case Name of
        <<"open">> -> #{<<"step">> => Name, <<"ref">> => Ref, <<"seller_account">> => maps:get(<<"seller_account">>, V),
                        <<"relay_account">> => maps:get(<<"relay_account">>, V), <<"price">> => P, <<"fee">> => F,
                        <<"lock_ms">> => L};
        <<"pay">> -> #{<<"step">> => Name, <<"ref">> => Ref, <<"amount">> => P};
        <<"approve">> -> #{<<"step">> => Name, <<"ref">> => Ref, <<"outcome">> => <<"release">>};
        _ -> #{<<"step">> => Name, <<"ref">> => Ref}
    end.

steps(#{account := Acc, vectors := V}) ->
    Pub = eagent_aechain:address(Acc),
    [begin
         Tx = from(Acc, VTx),
         {ok, #{signature := Sig, sign_bytes := SB}} = eagent_chain:sign_tx(<<"chain-agent">>, Tx, step(S, V)),
         ?assert(crypto:verify(eddsa, none, binary:decode_hex(SB), binary:decode_hex(Sig), [Pub, ed25519])),
         <<"ae_dev", _:32/binary>> = binary:decode_hex(SB)
     end || #{<<"step">> := S, <<"tx">> := VTx} <- maps:get(<<"sign">>, V)].

refused(#{account := Acc, vectors := V}) ->
    [#{<<"tx">> := Open0}, #{<<"tx">> := Pay0} | _] = maps:get(<<"sign">>, V),
    %% the vectors' own transaction is from another account: eagent refuses first
    ?assertEqual({error, not_own_account}, eagent_chain:sign_tx(<<"chain-agent">>, Open0, step(<<"open">>, V))),
    %% and the key process refuses it by itself
    ?assertMatch({error, {keyd, <<"not_from_this_account">>}},
                 eagent_keyd:chain_sign_tx(<<"chain-agent-chain">>, Open0, step(<<"open">>, V))),
    Open = from(Acc, Open0),
    %% other numbers than eagent's records
    ?assertEqual({error, other_numbers}, eagent_chain:sign_tx(<<"chain-agent">>, Open, (step(<<"open">>, V))#{<<"fee">> => <<"1">>})),
    ?assertMatch({error, {keyd, _}}, eagent_keyd:chain_sign_tx(<<"chain-agent-chain">>, Open, (step(<<"open">>, V))#{<<"fee">> => <<"1">>})),
    %% a payment presented as another step
    ?assertEqual({error, not_the_pinned_contract},
                 eagent_chain:sign_tx(<<"chain-agent">>, from(Acc, Pay0), step(<<"settle">>, V))),
    %% an unknown agent has no chain key
    ?assertMatch({error, _}, eagent_chain:sign_tx(<<"nobody">>, Open, step(<<"open">>, V))).

%% A vector transaction re-made as from Acc: its RLP fields with the caller
%% replaced, encoded again (tx_: base64 with a double-SHA-256 checksum).
from(Acc, <<"tx_", B64/binary>>) ->
    Raw0 = base64:decode(B64),
    N = byte_size(Raw0) - 4, <<Raw:N/binary, _/binary>> = Raw0,
    [Tag, Vsn, _Caller | Rest] = rlp_list(Raw),
    Raw1 = rlp_enc([Tag, Vsn, <<1, (eagent_aechain:address(Acc))/binary>> | Rest]),
    <<Sum:4/binary, _/binary>> = crypto:hash(sha256, crypto:hash(sha256, Raw1)),
    <<"tx_", (base64:encode(<<Raw1/binary, Sum/binary>>))/binary>>.

rlp_list(<<X, R/binary>>) when X >= 16#c0, X =< 16#f7 -> items(binary:part(R, 0, X - 16#c0));
rlp_list(<<X, R/binary>>) when X > 16#f7 ->
    LL = X - 16#f7, <<L:LL/unit:8, B:L/binary, _/binary>> = R, items(B).

items(<<>>) -> [];
items(<<X, R/binary>>) when X < 16#80 -> [<<X>> | items(R)];
items(<<X, R/binary>>) when X =< 16#b7 -> N = X - 16#80, <<B:N/binary, R1/binary>> = R, [B | items(R1)];
items(<<X, R/binary>>) when X < 16#c0 -> LL = X - 16#b7, <<L:LL/unit:8, B:L/binary, R1/binary>> = R, [B | items(R1)].

rlp_enc(L) when is_list(L) -> P = iolist_to_binary([rlp_enc(E) || E <- L]), <<(len(16#c0, byte_size(P)))/binary, P/binary>>;
rlp_enc(<<X>>) when X < 16#80 -> <<X>>;
rlp_enc(B) -> <<(len(16#80, byte_size(B)))/binary, B/binary>>.

len(Off, N) when N =< 55 -> <<(Off + N)>>;
len(Off, N) -> L = binary:encode_unsigned(N), <<(Off + 55 + byte_size(L)), L/binary>>.

market_account(#{account := Acc}) ->
    Text = <<"Averato Ledger: open an AVER account for an agent of did:fvllmp:ab5d; nonce 7">>,
    F = #{<<"type">> => <<"market.sign">>, <<"id">> => <<"s1">>, <<"purpose">> => <<"account">>, <<"text">> => Text,
          <<"sign_bytes">> => binary:encode_hex(Text, lowercase)},
    %% not a member with a market scope: nothing signed
    ?assertEqual({error, no_market_scope}, eagent_market:sign(<<"chain-agent">>, F)),
    ok = member(<<"chain-agent">>, [<<"dm">>, <<"market:buy">>]),
    {ok, #{<<"type">> := <<"market.signed">>, <<"id">> := <<"s1">>, <<"account">> := Acc, <<"signature">> := Sig}} =
        eagent_market:sign(<<"chain-agent">>, F),
    ?assert(crypto:verify(eddsa, none, Text, binary:decode_hex(Sig), [eagent_aechain:address(Acc), ed25519])),
    %% sign_bytes that aren't the text
    ?assertEqual({error, sign_bytes_not_the_text}, eagent_market:sign(<<"chain-agent">>, F#{<<"sign_bytes">> => <<"00ff">>})).

market_tx(#{account := Acc, vectors := V}) ->
    #{<<"deal">> := #{<<"ref">> := Ref, <<"price">> := P, <<"fee">> := Fee, <<"lock_ms">> := L}} = V,
    [#{<<"tx">> := Open0}, #{<<"tx">> := Pay0}, #{<<"tx">> := Appr0} | _] = maps:get(<<"sign">>, V),
    Sign = fun(Id, Step, Tx) -> eagent_market:sign(<<"chain-agent">>, #{<<"type">> => <<"market.sign">>, <<"id">> => Id,
                                   <<"purpose">> => <<"tx">>, <<"ref">> => Ref, <<"step">> => Step, <<"tx">> => from(Acc, Tx)}) end,
    %% no deal, no step asked for: nothing signed
    ?assertEqual({error, no_such_deal}, eagent_market:want_step(<<"chain-agent">>, Ref, <<"open">>, #{})),
    ?assertEqual({error, not_asked_for}, Sign(<<"t0">>, <<"open">>, Open0)),
    ok = eagent_market:record_deal(<<"chain-agent">>, Ref,
                                   #{<<"role">> => <<"buyer">>, <<"seller_account">> => maps:get(<<"seller_account">>, V),
                                     <<"relay_account">> => maps:get(<<"relay_account">>, V),
                                     <<"price">> => P, <<"fee">> => Fee, <<"lock_ms">> => L}),
    %% eagent asks for open: the phone's market.sign for it is signed, once
    {ok, #{<<"type">> := <<"market.step">>, <<"step">> := <<"open">>}} = eagent_market:want_step(<<"chain-agent">>, Ref, <<"open">>, #{}),
    {ok, #{<<"type">> := <<"market.signed">>, <<"id">> := <<"t1">>, <<"account">> := Acc}} = Sign(<<"t1">>, <<"open">>, Open0),
    ?assertEqual({error, not_asked_for}, Sign(<<"t2">>, <<"open">>, Open0)),
    %% the buyer pays the price
    {ok, #{<<"args">> := #{<<"amount">> := P}}} = eagent_market:want_step(<<"chain-agent">>, Ref, <<"pay">>, #{}),
    {ok, _} = Sign(<<"t3">>, <<"pay">>, Pay0),
    %% asked to release; the phone brings a settle, or a refund: refused
    {ok, _} = eagent_market:want_step(<<"chain-agent">>, Ref, <<"approve">>, #{<<"outcome">> => <<"release">>}),
    ?assertEqual({error, another_step}, Sign(<<"t4">>, <<"settle">>, Appr0)),
    {ok, _} = Sign(<<"t5">>, <<"approve">>, Appr0),
    %% a transaction for the step, but with other numbers than eagent's record
    ok = eagent_market:record_deal(<<"chain-agent">>, Ref, #{<<"role">> => <<"buyer">>,
                                   <<"seller_account">> => maps:get(<<"seller_account">>, V), <<"relay_account">> => null,
                                   <<"price">> => P, <<"fee">> => Fee, <<"lock_ms">> => L}),
    {ok, _} = eagent_market:want_step(<<"chain-agent">>, Ref, <<"open">>, #{}),
    ?assertEqual({error, another_relay}, Sign(<<"t6">>, <<"open">>, Open0)).

%% -- buying (market formats v0.2 §2-4; protocol 2.3 §9.1) -------------------

-define(KEY, <<"avk_market_test">>).

ts(S) -> list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second) + S, [{offset, "Z"}])).

party(Name) -> {ok, Pub, Priv} = eagent_sig:keygen(ed25519, Name), {eagent_sig:id(Pub), Pub, Priv}.

terms(Category) ->
    #{<<"title">> => <<"Bread, 1 kg">>, <<"description">> => <<"Rye">>, <<"category">> => Category,
      <<"charter_categories">> => [], <<"price">> => <<"2500000">>, <<"quantity">> => 20,
      <<"delivery">> => <<"pick-up, Varna centre">>, <<"relay_contacts_max">> => 8,
      <<"seller_account">> => <<"ak_23RoEkc1EudU4wyscXJ2s1v3ZT23REjAxpSruUkQvBEmz9LBm8">>, <<"lock_hours">> => 336}.

offer({Sid, Pub, Priv}, Terms) ->
    {ok, I} = eagent_membership:item(<<"fvllmp-market-offer">>, [Sid, uuid(), eagent_jcs:sha256_hex(Terms), ts(-60), ts(86400)],
                                     Priv, Pub, Terms),
    I.

%% a relay contract (formats v0.3): paid in introductions, `contacts` and a count
relay(Seller, Relay, OfferSha, Count) -> relay(Seller, Relay, OfferSha, <<"contacts">>, Count).
relay({Sid, SPub, SPriv}, {Rid, RPub, RPriv}, OfferSha, Kind, Value) ->
    F = [Sid, Rid, OfferSha, Kind, Value, ts(86400), <<"ak_pzM3irqC1RTDuggLBK1LzGNbmsg4SbX8VE5FYdxCkC8ZDGbcb">>],
    {ok, A} = eagent_membership:item(<<"fvllmp-market-relay">>, F, SPriv, SPub),
    {ok, B} = eagent_membership:item(<<"fvllmp-market-relay">>, F, RPriv, RPub),
    [A, B].

uuid() -> binary:encode_hex(crypto:strong_rand_bytes(8), lowercase).
sha(B) -> binary:encode_hex(crypto:hash(sha256, B), lowercase).

market_frames() ->
    {Rs, _} = eagent_averato:replies(?KEY, <<"market">>, undefined, 100),
    [F || #{kind := frame, frame := F} <- Rs].

offer_in(_) ->
    Budget = #{<<"budget">> => #{<<"per_purchase">> => <<"8000000">>, <<"per_period">> => <<"10000000">>,
                                 <<"period_days">> => 30, <<"categories">> => [<<"food">>]}},
    ok = member(<<"buyer-agent">>, [<<"dm">>, <<"market:buy">>], #{<<"market">> => Budget}),
    Seller = party(<<"seller">>), Relay = party(<<"relay">>),
    O = offer(Seller, terms(<<"food">>)),
    Sha = sha(maps:get(<<"statement">>, O)),
    {ok, Sha} = eagent_market:offer_in(<<"buyer-agent">>, ?KEY, #{<<"offer">> => O, <<"relay">> => relay(Seller, Relay, Sha, <<"5">>),
                                                                  <<"from_name">> => <<"Ivan">>, <<"via">> => element(1, Relay)}),
    %% terms changed after signing; a relay contract signed twice by the seller; for another offer
    ?assertEqual({error, terms_hash}, eagent_market:offer_in(<<"buyer-agent">>, ?KEY,
                     #{<<"offer">> => O#{<<"body">> := (terms(<<"food">>))#{<<"price">> => <<"1">>}}})),
    [A, _] = relay(Seller, Relay, Sha, <<"5">>),
    ?assertEqual({error, relay_signers}, eagent_market:offer_in(<<"buyer-agent">>, ?KEY, #{<<"offer">> => O, <<"relay">> => [A, A]})),
    ?assertEqual({error, relay_not_for_this_offer},
                 eagent_market:offer_in(<<"buyer-agent">>, ?KEY, #{<<"offer">> => O, <<"relay">> => relay(Seller, Relay, sha(<<"x">>), <<"5">>)})),
    %% formats v0.3: a relay is never paid in money; no more introductions than the offer allows
    ?assertEqual({error, a_relay_paid_in_money},
                 eagent_market:offer_in(<<"buyer-agent">>, ?KEY, #{<<"offer">> => O, <<"relay">> => relay(Seller, Relay, Sha, <<"bp">>, <<"500">>)})),
    ?assertEqual({error, a_relay_paid_in_money},
                 eagent_market:offer_in(<<"buyer-agent">>, ?KEY, #{<<"offer">> => O, <<"relay">> => relay(Seller, Relay, Sha, <<"fixed">>, <<"1">>)})),
    ?assertEqual({error, more_contacts_than_the_offer_allows},
                 eagent_market:offer_in(<<"buyer-agent">>, ?KEY, #{<<"offer">> => O, <<"relay">> => relay(Seller, Relay, Sha, <<"9">>)})),
    V2 = offer(Seller, maps:remove(<<"relay_contacts_max">>, (terms(<<"food">>))#{<<"relay_fee_max">> => #{<<"kind">> => <<"bp">>, <<"value">> => <<"800">>}})),
    ?assertEqual({error, a_relay_paid_in_money}, eagent_market:offer_in(<<"buyer-agent">>, ?KEY, #{<<"offer">> => V2, <<"relay">> => null})),
    NoRelay = offer(Seller, (terms(<<"food">>))#{<<"relay_contacts_max">> => null}),
    NoRelaySha = sha(maps:get(<<"statement">>, NoRelay)),
    ?assertEqual({error, the_offer_takes_no_relay},
                 eagent_market:offer_in(<<"buyer-agent">>, ?KEY, #{<<"offer">> => NoRelay, <<"relay">> => relay(Seller, Relay, NoRelaySha, <<"1">>)})),
    %% formats v0.4: the ring in the signed terms; AVERa only where the Agent Ring is pinned (not here)
    ?assertEqual({error, ring_not_served_here},
                 eagent_market:offer_in(<<"buyer-agent">>, ?KEY, #{<<"offer">> => offer(Seller, (terms(<<"food">>))#{<<"ring">> => <<"AVERa">>})})),
    ?assertEqual({error, bad_ring},
                 eagent_market:offer_in(<<"buyer-agent">>, ?KEY, #{<<"offer">> => offer(Seller, (terms(<<"food">>))#{<<"ring">> => <<"aver">>})})),
    %% a tools offer, and the relayed bread offer, kept
    T = offer(Seller, terms(<<"tools">>)),
    {ok, _} = eagent_market:offer_in(<<"buyer-agent">>, ?KEY, #{<<"offer">> => T, <<"relay">> => null}),
    ?assertEqual(2, map_size(eagent_market:offers(<<"buyer-agent">>))).

buying(_) ->
    Offers = eagent_market:offers(<<"buyer-agent">>),
    [Bread] = [S || S := #{<<"relay">> := R} <- Offers, R =/= null],
    [Tools] = [S || S := #{<<"relay">> := null} <- Offers],
    %% 4 loaves: 10 AVER, above per_purchase (8); tools: not in the budget's categories
    ?assertEqual({error, above_per_purchase}, eagent_market:buy(<<"buyer-agent">>, Bread, 4)),
    ?assertEqual({error, category_not_in_budget}, eagent_market:buy(<<"buyer-agent">>, Tools, 1)),
    ?assertEqual({error, not_that_many}, eagent_market:buy(<<"buyer-agent">>, Bread, 21)),
    %% 3 loaves: 7.5 AVER, the relay's 5 %: 0.375 AVER
    {ok, #{deal_ref := Ref, frame := #{<<"item">> := Item}}} = eagent_market:buy(<<"buyer-agent">>, Bread, 3),
    St = maps:get(<<"statement">>, Item),
    [<<"fvllmp-market-purchase">>, Buyer, _Seller, Bread, RelaySha, <<"3">>, <<"7500000">>, <<"0">>, <<"1209600000">>,
     Pid, _Issued, Ref] = Fields = binary:split(St, <<"|">>, [global]),
    ?assertEqual(Buyer, id_of_agent(<<"buyer-agent">>)),
    ?assertMatch(<<_:64/binary>>, RelaySha),
    ?assertMatch(<<_:32/binary>>, Pid),
    %% deal_ref: the first 32 hex of the SHA-256 of the fields before it, joined with |
    ?assertEqual(Ref, binary:part(sha(iolist_to_binary(lists:join(<<"|">>, lists:droplast(Fields)))), 0, 32)),
    {ok, Buyer, _} = eagent_proposals:check_item(Item, <<"fvllmp-market-purchase">>),
    %% queued for the phone
    [#{<<"type">> := <<"market.purchase">>, <<"offer_sha256">> := Bread, <<"item">> := Item, <<"bundle_sha256">> := _}] = market_frames(),
    %% another 3 loaves: 15 AVER in the period, above per_period (10)
    ?assertEqual({error, above_per_period}, eagent_market:buy(<<"buyer-agent">>, Bread, 3)),
    %% the same purchase made again is a new deal (another purchase_id)
    {ok, #{deal_ref := Ref2}} = eagent_market:buy(<<"buyer-agent">>, Bread, 1),
    ?assertNotEqual(Ref, Ref2).

id_of_agent(I) -> {ok, P, _} = eagent_membership:instance_key(I), eagent_sig:id(P).

answered(_) ->
    Ps = eagent_market:purchases(<<"buyer-agent">>),
    [{Ref, #{<<"statement">> := St}}, {Ref2, _}] = lists:sort(fun({_, A}, {_, B}) -> maps:get(<<"price">>, A) > maps:get(<<"price">>, B) end,
                                                              maps:to_list(Ps)),
    [_Tag | Fields] = binary:split(St, <<"|">>, [global]),
    {_, SPub, SPriv} = party_again(<<"seller">>), {_, RPub, RPriv} = party_again(<<"relay">>),
    {ok, ByRelay} = eagent_membership:item(<<"fvllmp-market-purchase">>, Fields, RPriv, RPub),
    ?assertEqual({error, not_the_seller}, eagent_market:answer_in(<<"buyer-agent">>, #{<<"ref">> => Ref, <<"outcome">> => <<"accepted">>,
                                                                                    <<"item">> => ByRelay})),
    Other = lists:droplast(Fields) ++ [<<"00000000000000000000000000000000">>],
    {ok, Wrong} = eagent_membership:item(<<"fvllmp-market-purchase">>, Other, SPriv, SPub),
    ?assertEqual({error, another_statement}, eagent_market:answer_in(<<"buyer-agent">>, #{<<"ref">> => Ref, <<"outcome">> => <<"accepted">>,
                                                                                        <<"item">> => Wrong})),
    {ok, Counter} = eagent_membership:item(<<"fvllmp-market-purchase">>, Fields, SPriv, SPub),
    {ok, accepted} = eagent_market:answer_in(<<"buyer-agent">>, #{<<"ref">> => Ref, <<"outcome">> => <<"accepted">>, <<"item">> => Counter}),
    {ok, #{<<"role">> := <<"buyer">>, <<"price">> := <<"7500000">>, <<"fee">> := <<"0">>,
           <<"relay_account">> := <<"ak_pzM3", _/binary>>}} = eagent_market:deal(<<"buyer-agent">>, Ref),
    [_, _, #{<<"type">> := <<"market.step">>, <<"ref">> := Ref, <<"step">> := <<"open">>}] = market_frames(),
    ?assertEqual({error, already_answered}, eagent_market:answer_in(<<"buyer-agent">>, #{<<"ref">> => Ref, <<"outcome">> => <<"accepted">>,
                                                                                       <<"item">> => Counter})),
    {ok, declined} = eagent_market:answer_in(<<"buyer-agent">>, #{<<"ref">> => Ref2, <<"outcome">> => <<"declined">>, <<"why">> => <<"sold out">>}).

%% the same test party's keys again (the key process keeps them by name)
party_again(Name) ->
    {ok, Pub} = eagent_keyd_pub(Name), {eagent_sig:id(Pub), Pub, {keyd, Name}}.

eagent_keyd_pub(Name) -> case eagent_keyd:pub(Name) of {ok, P, _} -> {ok, P}; E -> E end.

%% eagent's market vectors (formats v0.3), for the Averato team's marketfmt.js: a
%% relayed offer (its relay paid in introductions), the agent's purchase exactly as eagent
%% signs it (fee 0), and the seller's countersignature, with every number the formats
%% define (price, fee, lock_ms, deal_ref). Test-only keys, made for this run. Written when
%% EAGENT_MARKET_VECTORS names a file; otherwise only checked.
market_vectors(_) ->
    Budget = #{<<"budget">> => #{<<"per_purchase">> => <<"9000000">>, <<"per_period">> => <<"9000000">>,
                                 <<"period_days">> => 30, <<"categories">> => [<<"food">>]}},
    ok = member(<<"vec-buyer">>, [<<"dm">>, <<"market:buy">>], #{<<"market">> => Budget}),
    Seller = party(<<"vec-seller">>), Relay = party(<<"vec-relay">>),
    O = offer(Seller, terms(<<"food">>)),
    OSha = sha(maps:get(<<"statement">>, O)),
    R = relay(Seller, Relay, OSha, <<"5">>),
    {ok, OSha} = eagent_market:offer_in(<<"vec-buyer">>, ?KEY, #{<<"offer">> => O, <<"relay">> => R}),
    {ok, #{deal_ref := Ref, frame := #{<<"item">> := P}}} = eagent_market:buy(<<"vec-buyer">>, OSha, 3),
    [_ | Fields] = binary:split(maps:get(<<"statement">>, P), <<"|">>, [global]),
    {Sid, SPub, SPriv} = Seller,
    {ok, Counter} = eagent_membership:item(<<"fvllmp-market-purchase">>, Fields, SPriv, SPub),
    {ok, accepted} = eagent_market:answer_in(<<"vec-buyer">>, #{<<"ref">> => Ref, <<"outcome">> => <<"accepted">>, <<"item">> => Counter}),
    Pub = fun({Id, K, _}) -> #{<<"id">> => Id, <<"public">> => eagent_membership:party(K)} end,
    V = #{<<"format">> => <<"fvllmp-market-vectors/2">>, <<"formats">> => <<"market formats v0.3">>,
          <<"made_by">> => <<"eagent (eagent_chain_test, market_vectors/1)">>,
          <<"warning">> => <<"TEST-ONLY keys, made for this run. Never use them.">>,
          <<"parties">> => #{<<"seller">> => Pub(Seller), <<"relay">> => Pub(Relay),
                             <<"buyer_agent">> => #{<<"id">> => id_of_agent(<<"vec-buyer">>)}},
          <<"offer">> => O, <<"offer_sha256">> => OSha,
          <<"relay_contract">> => R, <<"relay_contract_sha256">> => sha(maps:get(<<"statement">>, hd(R))),
          <<"purchase">> => P, <<"seller_countersignature">> => Counter,
          <<"expect">> => #{<<"quantity">> => 3, <<"price">> => <<"7500000">>, <<"fee">> => <<"0">>,
                            <<"fee_rule">> => <<"always 0 (formats v0.3: a relay is paid in introductions, never money)">>,
                            <<"relay_pay">> => #{<<"pay_kind">> => <<"contacts">>, <<"pay_value">> => <<"5">>,
                                                 <<"relay_contacts_max">> => 8},
                            <<"lock_ms">> => <<"1209600000">>, <<"deal_ref">> => Ref,
                            <<"deal_ref_rule">> => <<"first 32 hex of SHA-256 of the statement's fields before it, joined with |">>},
          <<"seller">> => Sid,
          %% formats v0.4: an offer in the Agent Ring, the ring inside the signed terms
          <<"v0_4_avera_offer">> => begin
              AO = offer(Seller, (terms(<<"services">>))#{<<"ring">> => <<"AVERa">>, <<"title">> => <<"An hour of inference">>,
                                                          <<"price">> => <<"250000">>, <<"delivery">> => <<"over the network">>}),
              #{<<"offer">> => AO, <<"offer_sha256">> => sha(maps:get(<<"statement">>, AO)),
                <<"expect">> => #{<<"ring">> => <<"AVERa">>, <<"escrow">> => <<"market_escrow_at">>, <<"token">> => <<"agent_token">>,
                                  <<"where_not_pinned">> => <<"ring_not_served_here">>}}
          end},
    case os:getenv("EAGENT_MARKET_VECTORS") of
        F when is_list(F), F =/= "" -> ok = file:write_file(F, json:format(V)), ?debugFmt("market vectors written to ~s", [F]);
        _ -> ok
    end.

%% A purchase as any buyer makes it (built here from the formats, not by eagent).
purchase({Bid, BPub, BPriv}, Seller, OfferSha, RelaySha, Qty, Price, Fee, Lock) ->
    Head = [<<"fvllmp-market-purchase">>, Bid, Seller, OfferSha, RelaySha, integer_to_binary(Qty), integer_to_binary(Price),
            integer_to_binary(Fee), integer_to_binary(Lock), binary:encode_hex(crypto:strong_rand_bytes(16), lowercase),
            ts(0)],
    Ref = binary:part(sha(iolist_to_binary(lists:join(<<"|">>, Head))), 0, 32),
    {ok, I} = eagent_membership:item(<<"fvllmp-market-purchase">>, tl(Head) ++ [Ref], BPriv, BPub),
    {I, Ref}.

selling(#{dir := T}) ->
    ok = member(<<"seller-agent">>, [<<"dm">>, <<"market:sell">>]),
    Sell = (terms(<<"food">>))#{<<"quantity">> => 5},
    %% no chain account yet, then no phone paired
    ?assertMatch({error, _}, eagent_market:sell(<<"seller-agent">>, Sell, 7)),
    {ok, Acc} = eagent_chain:open_account(<<"seller-agent">>),
    ?assertEqual({error, no_paired_phone}, eagent_market:sell(<<"seller-agent">>, Sell, 7)),
    ok = file:write_file(T ++ "/data/market/seller-agent.json", json:encode(#{<<"key">> => ?KEY})),
    ?assertEqual({error, no_market_sell}, eagent_market:sell(<<"buyer-agent">>, Sell, 7)),
    {ok, #{offer_sha256 := OSha, frame := #{<<"type">> := <<"market.offer">>, <<"item">> := Offer}}} =
        eagent_market:sell(<<"seller-agent">>, Sell, 7),
    %% its own account as seller_account, whatever the terms said
    ?assertEqual(Acc, maps:get(<<"seller_account">>, maps:get(<<"body">>, Offer))),
    Me = maps:get(<<"signer">>, Offer),
    Buyer = party(<<"a-buyer">>),
    Answers = fun() -> [F || #{<<"type">> := <<"market.answer">>} = F <- market_frames()] end,
    N0 = length(Answers()),
    %% a good purchase of 2: countersigned, the deal recorded, 3 left
    {P1, Ref1} = purchase(Buyer, Me, OSha, <<"-">>, 2, 5000000, 0, 1209600000),
    {ok, accepted} = eagent_market:purchase_in(<<"seller-agent">>, ?KEY, #{<<"ref">> => Ref1, <<"item">> => P1, <<"relay">> => null}),
    [#{<<"outcome">> := <<"accepted">>, <<"item">> := C1}] = lists:nthtail(N0, Answers()),
    ?assertEqual(maps:get(<<"statement">>, P1), maps:get(<<"statement">>, C1)),
    {ok, Me, _} = eagent_proposals:check_item(C1, <<"fvllmp-market-purchase">>),
    {ok, #{<<"role">> := <<"seller">>, <<"seller_account">> := Acc, <<"price">> := <<"5000000">>}} = eagent_market:deal(<<"seller-agent">>, Ref1),
    #{OSha := #{<<"left">> := 3}} = eagent_market:my_offers(<<"seller-agent">>),
    %% declined, each with its reason: a wrong price, more than is left, a forged deal_ref, the same deal again
    Decline = fun(Item, Ref) ->
                  {ok, declined} = eagent_market:purchase_in(<<"seller-agent">>, ?KEY, #{<<"ref">> => Ref, <<"item">> => Item, <<"relay">> => null}),
                  maps:get(<<"why">>, lists:last(Answers()))
              end,
    {P2, R2} = purchase(Buyer, Me, OSha, <<"-">>, 2, 4000000, 0, 1209600000),
    ?assertEqual(<<"another_price">>, Decline(P2, R2)),
    {P3, R3} = purchase(Buyer, Me, OSha, <<"-">>, 4, 10000000, 0, 1209600000),
    ?assertEqual(<<"not_that_many">>, Decline(P3, R3)),
    {P4, R4} = purchase(Buyer, Me, OSha, <<"-">>, 1, 2500000, 0, 1209600000),
    [_ | F4] = binary:split(maps:get(<<"statement">>, P4), <<"|">>, [global]),
    {_, BPub, BPriv} = Buyer,
    {ok, Forged} = eagent_membership:item(<<"fvllmp-market-purchase">>, lists:droplast(F4) ++ [binary:copy(<<"a">>, 32)], BPriv, BPub),
    ?assertEqual(<<"bad_deal_ref">>, Decline(Forged, R4)),
    ?assertEqual(<<"deal_exists">>, Decline(P1, Ref1)),
    {P5, R5} = purchase(Buyer, Me, OSha, <<"rrrr">>, 1, 2500000, 0, 1209600000),
    ?assertEqual(<<"relay_contract_missing">>, Decline(P5, R5)).

market_tools(#{dir := T}) ->
    os:putenv("AGENTS_PROFILES_DIR", T ++ "/profiles"),
    [catch gen_server:stop(N) || N <- [device_profiles, agent_tools]],
    {ok, AT} = agent_tools:start_link(#{}), unlink(AT),
    {ok, DP} = device_profiles:start_link(), unlink(DP),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"buyer-agent">>, <<"name">> => <<"Buyer">>, <<"kind">> => <<"person">>,
                                            <<"tools">> => [<<"market_offers">>, <<"market_buy">>]}),
    put(eagent_agent_id, <<"profile-buyer-agent">>),
    try
        {ok, #{<<"offers">> := Os}} = eagent_market_tools:tool(market_offers, #{}),
        [#{<<"offer">> := Bread, <<"price_aver">> := 2.5, <<"via_relay">> := true}] = [O || #{<<"category">> := <<"food">>} = O <- Os],
        %% 7.5 AVER accepted earlier (the declined one doesn't count): one more loaf reaches the period's 10 exactly
        {ok, #{<<"sent">> := true, <<"deal_ref">> := _}} = eagent_market_tools:tool(market_buy, #{<<"offer">> => Bread, <<"quantity">> => 1}),
        %% then the period is spent: refused, with the reason
        {error, E} = eagent_market_tools:tool(market_buy, #{<<"offer">> => Bread, <<"quantity">> => 1}),
        ?assertNotEqual(nomatch, binary:match(E, <<"above_per_period">>)),
        {error, _} = eagent_market_tools:tool(market_buy, #{<<"offer">> => Bread, <<"quantity">> => 0})
    after
        erase(eagent_agent_id), [catch gen_server:stop(N) || N <- [device_profiles, agent_tools]],
        os:unsetenv("AGENTS_PROFILES_DIR")
    end.

deal_followed(_) ->
    [{Ref, D}] = [{R, D} || R := #{<<"role">> := <<"buyer">>, <<"price">> := <<"7500000">>} = D
                              <- maps:get(<<"deals">>, element(2, {ok, read_market(<<"buyer-agent">>)}), #{})],
    Chain = #{<<"ref">> => Ref, <<"state">> => <<"opened">>, <<"paid">> => false, <<"bonded">> => false,
              <<"seller">> => maps:get(<<"seller_account">>, D), <<"relay">> => maps:get(<<"relay_account">>, D),
              <<"price">> => <<"7500000">>, <<"fee">> => <<"0">>, <<"lock_until">> => null,
              <<"disputed">> => false, <<"dispute_until">> => null, <<"release_by">> => [], <<"refund_by">> => []},
    Steps = fun() -> [F || #{<<"type">> := <<"market.step">>, <<"ref">> := R} = F <- market_frames(), R =:= Ref] end,
    N0 = length(Steps()),
    %% the chain's deal with another price: nothing done
    ?assertEqual({error, {chain_differs, [price]}},
                 eagent_market:deal_in(<<"buyer-agent">>, ?KEY, #{<<"ref">> => Ref, <<"chain">> => Chain#{<<"price">> => <<"9">>}})),
    ?assertEqual(N0, length(Steps())),
    %% opened, not paid: the buyer asks for pay (the price), once
    {ok, <<"pay">>} = eagent_market:deal_in(<<"buyer-agent">>, ?KEY, #{<<"ref">> => Ref, <<"role">> => <<"buyer">>, <<"chain">> => Chain}),
    [#{<<"step">> := <<"pay">>, <<"args">> := #{<<"amount">> := <<"7500000">>}}] = lists:nthtail(N0, Steps()),
    {ok, none} = eagent_market:deal_in(<<"buyer-agent">>, ?KEY, #{<<"ref">> => Ref, <<"chain">> => Chain}),
    ?assertEqual(N0 + 1, length(Steps())),
    %% held, before the lock: nothing; the chain's view is kept
    {ok, none} = eagent_market:deal_in(<<"buyer-agent">>, ?KEY, #{<<"ref">> => Ref, <<"chain">> =>
                     Chain#{<<"state">> => <<"held">>, <<"paid">> => true, <<"bonded">> => true,
                            <<"lock_until">> => erlang:system_time(millisecond) + 86400000}}),
    {ok, #{<<"chain">> := #{<<"state">> := <<"held">>}}} = eagent_market:deal(<<"buyer-agent">>, Ref).

read_market(I) ->
    {ok, B} = file:read_file(filename:join([os:getenv("AGENTS_DATA_DIR"), "market", binary_to_list(I) ++ ".json"])),
    json:decode(B).

decisions(_) ->
    [{Ref, _}] = [{R, D} || R := #{<<"role">> := <<"buyer">>, <<"chain">> := #{<<"state">> := <<"held">>}} = D
                              <- eagent_market:deals(<<"buyer-agent">>)],
    Steps = fun() -> [F || #{<<"type">> := <<"market.step">>, <<"ref">> := R} = F <- market_frames(), R =:= Ref] end,
    %% held, before the lock: the buyer may release, refund or dispute; not cancel
    {ok, <<"approve">>} = eagent_market:decide(<<"buyer-agent">>, Ref, <<"release">>),
    #{<<"step">> := <<"approve">>, <<"args">> := #{<<"outcome">> := <<"release">>}} = lists:last(Steps()),
    {ok, <<"dispute">>} = eagent_market:decide(<<"buyer-agent">>, Ref, <<"dispute">>),
    ?assertEqual({error, {not_when, <<"held">>}}, eagent_market:decide(<<"buyer-agent">>, Ref, <<"cancel">>)),
    ?assertEqual({error, unknown_decision}, eagent_market:decide(<<"buyer-agent">>, Ref, <<"pay me">>)),
    ?assertEqual({error, no_such_deal}, eagent_market:decide(<<"buyer-agent">>, binary:copy(<<"0">>, 32), <<"release">>)),
    %% a seller can't dispute
    [{SRef, _}] = [{R, D} || R := #{<<"role">> := <<"seller">>} = D <- eagent_market:deals(<<"seller-agent">>)],
    ?assertEqual({error, only_the_buyer_disputes}, eagent_market:decide(<<"seller-agent">>, SRef, <<"dispute">>)),
    %% a deal not yet on the chain: nothing to decide
    ?assertEqual({error, no_chain_state_yet}, eagent_market:decide(<<"seller-agent">>, SRef, <<"release">>)),
    %% open again: only the buyer, only before the deal is on the chain
    ?assertEqual({error, only_the_buyer_opens}, eagent_market:decide(<<"seller-agent">>, SRef, <<"open">>)),
    ?assertEqual({error, {not_when, <<"held">>}}, eagent_market:decide(<<"buyer-agent">>, Ref, <<"open">>)),
    ?assertEqual({error, {nothing_to_pay, <<"held">>}}, eagent_market:decide(<<"buyer-agent">>, Ref, <<"pay">>)),
    %% a step refused on the chain: kept on the deal, the pending step cleared; pay asked again once opened, unpaid
    {ok, {refused_on_chain, <<"INSUFFICIENT_BALANCE">>}} =
        eagent_market:deal_in(<<"buyer-agent">>, ?KEY, #{<<"ref">> => Ref, <<"step">> => <<"pay">>, <<"error">> => <<"INSUFFICIENT_BALANCE">>,
                                                       <<"chain">> => (maps:get(<<"chain">>, maps:get(Ref, eagent_market:deals(<<"buyer-agent">>))))#{
                                                           <<"state">> => <<"opened">>, <<"paid">> => false}}),
    #{<<"last_error">> := #{<<"error">> := <<"INSUFFICIENT_BALANCE">>}} = maps:get(Ref, eagent_market:deals(<<"buyer-agent">>)),
    {ok, <<"pay">>} = eagent_market:decide(<<"buyer-agent">>, Ref, <<"pay">>).

considered(_) ->
    Me = self(),
    meck:new(device_profiles, [passthrough, no_link]),
    meck:new(eagent_chat, [passthrough, no_link]),
    meck:expect(eagent_chat, chat, fun(I, Text, _) -> Me ! {asked, I, Text}, {ok, #{reply => <<"Bought 1.">>}} end),
    try
        Seller = party_again(<<"seller">>),
        meck:expect(device_profiles, get_profile, fun(<<"buyer-agent">>) -> {ok, #{<<"tools">> => [<<"market_buy">>]}} end),
        O = offer(Seller, (terms(<<"food">>))#{<<"title">> => <<"Honey, 1 jar">>}),
        {ok, Sha} = eagent_market:offer_in(<<"buyer-agent">>, ?KEY, #{<<"offer">> => O, <<"relay">> => null, <<"from_name">> => <<"Ivan">>}),
        receive {asked, <<"buyer-agent">>, Text} ->
            ?assertNotEqual(nomatch, binary:match(Text, Sha)),
            ?assertNotEqual(nomatch, binary:match(Text, <<"Honey, 1 jar">>)),
            ?assertNotEqual(nomatch, binary:match(Text, <<"market_buy">>))
        after 5000 -> error(not_asked)
        end,
        %% without market_buy in its profile: kept, not asked
        meck:expect(device_profiles, get_profile, fun(_) -> {ok, #{<<"tools">> => []}} end),
        O2 = offer(Seller, (terms(<<"food">>))#{<<"title">> => <<"Apples">>}),
        {ok, _} = eagent_market:offer_in(<<"buyer-agent">>, ?KEY, #{<<"offer">> => O2, <<"relay">> => null}),
        receive {asked, _, _} -> error(asked_without_market_buy) after 500 -> ok end
    after
        meck:unload(eagent_chat), meck:unload(device_profiles)
    end.

%% bridge-out (AGENT_PEER_PROTOCOL §9.3): the owner asks over the paired channel for part of
%% the agent's AVERa back; the step is kept; a signature is asked for with no deal ref and
%% given only for exactly that amount, from the agent's own account, to the pinned
%% EnergyMint, and only once the key process agrees too.
bridge_out(#{dir := T}) ->
    ok = member(<<"bo-agent">>, [<<"dm">>, <<"market:buy">>]),
    {ok, Acc} = eagent_chain:open_account(<<"bo-agent">>),
    %% where the Agent Ring isn't pinned: refused
    ?assertEqual({error, ring_not_served_here}, eagent_market:bring_back(<<"bo-agent">>, ?KEY, #{<<"amount">> => <<"250000">>})),
    Pins = T ++ "/keys/chain.json",
    {ok, Old} = file:read_file(Pins),
    Em = eagent_aechain:encode_address(<<"ct">>, crypto:hash(sha256, <<"energy mint">>)),
    ok = file:write_file(Pins, json:encode((json:decode(Old))#{<<"energy_mint">> => Em,
        <<"market_escrow_at">> => eagent_aechain:encode_address(<<"ct">>, crypto:hash(sha256, <<"escrow at">>)),
        <<"agent_token">> => eagent_aechain:encode_address(<<"ct">>, crypto:hash(sha256, <<"agent token">>))})),
    try
        %% not asked for yet, by its owner: nothing signed
        Tx = eagent_aechain_ring_test:bridge_out(Acc, Em, Acc, 250000),
        ?assertEqual({error, not_asked_for},
                     eagent_market:sign(<<"bo-agent">>, #{<<"purpose">> => <<"tx">>, <<"id">> => <<"1">>, <<"step">> => <<"bridge-out">>, <<"tx">> => Tx})),
        ?assertEqual({error, bad_amount}, eagent_market:bring_back(<<"bo-agent">>, ?KEY, #{<<"amount">> => <<"-5">>})),
        %% the owner asks: the step kept, the phone asked to prepare it
        Step = #{<<"type">> => <<"market.step">>, <<"step">> => <<"bridge-out">>, <<"args">> => #{<<"amount">> => <<"250000">>}},
        ?assertEqual({ok, Step}, eagent_market:bring_back(<<"bo-agent">>, ?KEY, #{<<"amount">> => <<"250000">>})),
        %% and queued for the phone in "market", as every step is (not only in the answer)
        {Queued, _} = eagent_averato:replies(?KEY, <<"market">>, undefined, 100),
        ?assert(lists:member(Step, [F || #{frame := F} <- Queued])),
        Sign = fun(X) -> eagent_market:sign(<<"bo-agent">>, #{<<"purpose">> => <<"tx">>, <<"id">> => <<"2">>,
                                                             <<"step">> => <<"bridge-out">>, <<"tx">> => X}) end,
        %% another amount, another holder, another contract: eagent's own check refuses
        ?assertEqual({error, another_amount}, Sign(eagent_aechain_ring_test:bridge_out(Acc, Em, Acc, 250001))),
        ?assertEqual({error, not_own_holder},
                     Sign(eagent_aechain_ring_test:bridge_out(Acc, Em, <<"ak_pzM3irqC1RTDuggLBK1LzGNbmsg4SbX8VE5FYdxCkC8ZDGbcb">>, 250000))),
        ?assertEqual({error, not_the_pinned_contract},
                     Sign(eagent_aechain_ring_test:bridge_out(Acc, eagent_aechain:encode_address(<<"ct">>, crypto:hash(sha256, <<"x">>)), Acc, 250000))),
        %% exactly what was asked: eagent's check passes; the signature then needs the key
        %% process to agree (an averato-pq-keyd that knows bridge-out), or nothing is signed
        case Sign(Tx) of
            {ok, #{<<"type">> := <<"market.signed">>, <<"account">> := Acc}} -> ok;
            {error, Why} -> ?debugFmt("bridge-out passed eagent's check; the key process here refused it: ~0p", [Why])
        end
    after
        ok = file:write_file(Pins, Old)
    end.

%% An AVERa deal's ring goes with every step eagent asks for, not only open and pay: the key
%% process (and eagent's own check) send each to the Agent Ring's escrow and token by it.
%% An AVER deal's steps name no ring, as before v0.4.
avera_steps(_) ->
    Ref = <<"0123456789abcdef0123456789abcdee">>,
    Aver = <<"0123456789abcdef0123456789abcded">>,
    Deal = #{<<"role">> => <<"buyer">>, <<"seller_account">> => <<"ak_23RoEkc1EudU4wyscXJ2s1v3ZT23REjAxpSruUkQvBEmz9LBm8">>,
             <<"relay_account">> => null, <<"price">> => <<"7500000">>, <<"fee">> => <<"0">>, <<"lock_ms">> => <<"1209600000">>},
    ok = eagent_market:record_deal(<<"ring-agent">>, Ref, Deal#{<<"ring">> => <<"AVERa">>}),
    ok = eagent_market:record_deal(<<"ring-agent">>, Aver, Deal),
    Steps = [{<<"open">>, #{}}, {<<"pay">>, #{}}, {<<"approve">>, #{<<"outcome">> => <<"release">>}},
             {<<"dispute">>, #{}}, {<<"settle">>, #{}}, {<<"cancel">>, #{}}],
    Pending = fun(R) -> maps:get(R, maps:get(<<"pending">>, read_market(<<"ring-agent">>))) end,
    [begin
         {ok, _} = eagent_market:want_step(<<"ring-agent">>, Ref, S, A),
         ?assertMatch(#{<<"step">> := S, <<"ring">> := <<"AVERa">>}, Pending(Ref)),
         {ok, _} = eagent_market:want_step(<<"ring-agent">>, Aver, S, A),
         ?assertNot(is_map_key(<<"ring">>, Pending(Aver)))
     end || {S, A} <- Steps].

%% An AVERa deal's pay and approve go through both checks (eagent's, then the key process's)
%% to the Agent Ring's token and escrow; the same step to AVER's token or escrow is refused.
%% Needs a key process that knows the Agent Ring (averato_pq at 988a4c9 or later).
avera_signed(#{dir := T}) ->
    {ok, Acc} = eagent_chain:account(<<"chain-agent">>),
    Pins = T ++ "/keys/chain.json",
    {ok, Old} = file:read_file(Pins),
    #{<<"market_escrow">> := Esc, <<"aver_token">> := Tok} = Pinned0 = json:decode(Old),
    EscAt = eagent_aechain:encode_address(<<"ct">>, crypto:hash(sha256, <<"escrow at">>)),
    TokAt = eagent_aechain:encode_address(<<"ct">>, crypto:hash(sha256, <<"agent token">>)),
    ok = file:write_file(Pins, json:encode(Pinned0#{<<"market_escrow_at">> => EscAt, <<"agent_token">> => TokAt,
                                                    <<"energy_mint">> => eagent_aechain:encode_address(<<"ct">>, crypto:hash(sha256, <<"energy mint">>))})),
    try
        Ref = <<"0123456789abcdef0123456789abcdea">>,
        Pay = #{<<"step">> => <<"pay">>, <<"ref">> => Ref, <<"amount">> => <<"2500000">>, <<"ring">> => <<"AVERa">>},
        Approve = #{<<"step">> => <<"approve">>, <<"ref">> => Ref, <<"outcome">> => <<"release">>, <<"ring">> => <<"AVERa">>},
        Sign = fun(Tx, Step) -> eagent_chain:sign_tx(<<"chain-agent">>, Tx, Step) end,
        case Sign(eagent_aechain_ring_test:pay_tx(Acc, TokAt, EscAt, 2500000, Ref), Pay) of
            {ok, #{signature := _, sign_bytes := _}} ->
                {ok, _} = Sign(eagent_aechain_ring_test:approve_tx(Acc, EscAt, Ref, <<"release">>), Approve),
                %% AVER's token, or AVER's escrow, for an AVERa deal: refused
                ?assertMatch({error, _}, Sign(eagent_aechain_ring_test:pay_tx(Acc, Tok, EscAt, 2500000, Ref), Pay)),
                ?assertMatch({error, _}, Sign(eagent_aechain_ring_test:pay_tx(Acc, TokAt, Esc, 2500000, Ref), Pay)),
                ?assertMatch({error, _}, Sign(eagent_aechain_ring_test:approve_tx(Acc, Esc, Ref, <<"release">>), Approve));
            {error, {keyd, Why}} ->
                ?debugFmt("SKIPPED: this key process doesn't know the Agent Ring yet (~s); averato_pq 988a4c9 does", [Why])
        end
    after
        ok = file:write_file(Pins, Old)
    end.

