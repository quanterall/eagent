-module(market_e2e_test).
-include_lib("eunit/include/eunit.hrl").

%% The marketplace end to end, as on the test city on 3 December 2026, run
%% without anyone stepping in except where the rules need a person (the
%% release). Through eagent's real messenger endpoint (what the companion
%% calls), with the real key process (averato-pq-keyd: the agent's hybrid key
%% and its chain key) and the real checks; standing in for the others:
%%
%%   the owner's phone  posts the frames it would (market.offer, .answer,
%%                      .sign, .deal) and reads what eagent queues for it
%%   the seller         a party with its own key, signing its offer and
%%                      countersigning the agent's purchase
%%   the Ledger         prepares each escrow step as a contract-call
%%                      transaction from the agent's account; its encoder is
%%                      checked first against the Averato team's vectors,
%%                      byte for byte
%%   the agent's model  decides to buy by calling its market_buy tool
%%
%% Who does what, step by step (the same table as docs/market-flow.md):
%%
%%   1 offer in            phone -> eagent            automatic: checked, kept, the agent asked
%%   2 the agent buys      the agent's model          automatic (within grant and budget)
%%   3 "Let it buy"        the owner, on the phone    (the phone's setting)
%%   4 the seller accepts  the seller                 -
%%   5 open asked          eagent                     automatic, on the accepted answer
%%   6 open signed         eagent (key process)       automatic, after both checks
%%   7 pay asked           eagent                     automatic, on the chain's "opened, unpaid"
%%   8 pay signed          eagent (key process)       automatic
%%   9 release             the owner (or the agent, if told)   a judgement: never automatic
%%  10 approve signed      eagent (key process)       automatic, once asked
%%  11 settle              eagent                     automatic after the time lock, if no one released
%%
%% Skipped, saying so, where averato_pq isn't built (native/build.sh).

%% for market_full_e2e_test, which runs the same purchase through the real
%% companion and a test phone
-export([vectors/0, member/0, party/1, offer/4, calldata/3, tx/3, ts/1, sha/1]).

-define(L, market_e2e_listener).
-define(I, <<"e2e-buyer">>).
-define(V1, <<"9ec14806151afae3aa51a8861ca4788cfe39727d32c22fab8d1f92f30daae3eb">>).

%% averato_pq (the Averato team's library) is not part of eagent (2026-12-17): its tests run only where it is
%% installed, the module as well as its built files; files left from an old build are not enough.
built() -> code:which(averato_pq) =/= non_existing andalso built_files().

built_files() ->
    P = code:priv_dir(agents),
    lists:all(fun(F) -> filelib:is_regular(filename:join(P, F)) end, ["averato-pq-keyd", "libaverato_pq_nif.so"]).

market_e2e_test_() ->
    case built() of
        false -> ?debugMsg("SKIPPED: averato_pq is not built (native/build.sh)"), [];
        true ->
            {setup, fun setup/0, fun cleanup/1,
             fun(W) -> [{timeout, 120, {N, fun() -> F(W) end}} || {N, F} <- [
                 {"the test's Ledger encodes exactly as the Averato team's vectors", fun ledger_matches_vectors/1},
                 {"a purchase, end to end: offer, buy, accept, open, pay, held, release", fun purchase/1},
                 {"refused on the way: another amount, a step not asked, no balance then pay again", fun refusals/1},
                 {"bought through a relay (formats v0.3: paid in introductions): fee 0, Some(relay) in the open, held on the price alone", fun relayed/1},
                 {"a dispute, then settle asked by itself after the dispute's deadline", fun disputed/1},
                 {"no one releases: settle asked by itself after the time lock", fun settled/1},
                 {"the agent sells: its offer, a buyer's purchase countersigned, the escrow as seller", fun sells/1}]] end}
    end.

%% -- the world ------------------------------------------------------------------

setup() ->
    T = "/tmp/eagent-market-e2e-" ++ integer_to_list(erlang:unique_integer([positive])),
    ok = filelib:ensure_path(T ++ "/keys"), file:change_mode(T ++ "/keys", 8#700),
    [os:putenv(V, T ++ D) || {V, D} <- [{"AGENTS_DATA_DIR", "/data"}, {"AGENTS_PROFILES_DIR", "/profiles"},
                                        {"AGENTS_STATS_DIR", "/stats"}]],
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    application:set_env(agents, pq_backend, eagent_pq_averato),
    application:set_env(agents, keyd_dir, T ++ "/keys"),
    V = vectors(),
    #{<<"pinned">> := #{<<"market_escrow">> := E, <<"aver_token">> := Tk}, <<"network_id">> := Net} = V,
    ok = file:write_file(T ++ "/keys/chain.json",
                         json:encode(#{network_id => Net, market_escrow => E, aver_token => Tk, max_fee => <<"2000000000000000">>})),
    {ok, _} = eagent_keyd:start_link(#{dir => T ++ "/keys", socket => T ++ ".sock"}),
    [catch gen_server:stop(N) || N <- [agent_tools, device_profiles, eagent_averato], whereis(N) =/= undefined],
    [begin {ok, P} = F(), unlink(P) end || F <- [fun() -> agent_tools:start_link(#{}) end, fun device_profiles:start_link/0,
                                                 fun eagent_averato:start_link/0]],
    {ok, _} = device_profiles:put_profile(#{<<"id">> => ?I, <<"name">> => <<"Buyer">>, <<"kind">> => <<"person">>,
                                            <<"tools">> => [<<"market_offers">>, <<"market_buy">>, <<"market_deals">>]}),
    member(),
    {ok, Acc} = eagent_chain:open_account(?I),
    {ok, Key, #{id := KeyId}} = eagent_averato:create_key(?I, <<"owner">>, false),
    %% the agent's model: told of an offer, it buys one with its market_buy tool
    meck:new(eagent_chat, [passthrough, no_link]),
    meck:expect(eagent_chat, chat, fun(I, Text, _) ->
        case re:run(Text, <<"Its id for market_buy: ([0-9a-f]{64})">>, [{capture, all_but_first, binary}]) of
            {match, [Sha]} ->
                put(eagent_agent_id, <<"profile-", I/binary>>),
                R = eagent_market_tools:tool(market_buy, #{<<"offer">> => Sha, <<"quantity">> => 1}),
                {ok, #{reply => iolist_to_binary(io_lib:format("~0p", [R]))}};
            nomatch -> {ok, #{reply => <<"ok">>}}
        end end),
    Routes = [{"/averato-agent/v1/agents/:agent/messages", averato_handler, messages},
              {"/api/profiles/:id/market/:what", averato_handler, market_admin}],
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', Routes}])}}),
    #{dir => T, key => Key, key_id => KeyId, account => Acc, vectors => V, seller => party(<<"e2e-seller">>)}.

cleanup(#{dir := T}) ->
    cowboy:stop_listener(?L), meck:unload(),
    [catch gen_server:stop(N) || N <- [eagent_averato, device_profiles, agent_tools]],
    eagent_keyd:stop(),
    [application:unset_env(agents, K) || K <- [pq_backend, keyd_dir]],
    [os:unsetenv(V) || V <- ["AGENTS_DATA_DIR", "AGENTS_PROFILES_DIR", "AGENTS_STATS_DIR"]],
    os:cmd("rm -rf " ++ T).

vectors() ->
    {ok, B} = file:read_file(filename:join(code:lib_dir(agents), "test/fixtures/market-tx-v1.json")),
    json:decode(B).

%% The agent made a member: market:buy, a budget for food.
member() ->
    {ok, OpPub, OpPriv} = eagent_sig:keygen(ed25519, <<"e2e-op">>),
    {ok, AgPub, _} = eagent_membership:instance_key(?I),
    Terms = #{<<"class">> => <<"owner-agent">>, <<"scopes">> => [<<"dm">>, <<"market:buy">>], <<"max_delegation_depth">> => 3,
              <<"operator_accepts">> => ?V1,
              <<"market">> => #{<<"budget">> => #{<<"per_purchase">> => <<"10000000">>, <<"per_period">> => <<"20000000">>,
                                                  <<"period_days">> => 30, <<"categories">> => [<<"food">>]}}},
    {ok, G} = eagent_membership:grant({OpPub, OpPriv}, eagent_sig:id(AgPub), Terms, ts(-60), ts(86400), #{}),
    {ok, OA} = eagent_membership:operator_acceptance({OpPub, OpPriv}, ?V1, ts(-60), <<"Op">>, #{}),
    ok = eagent_membership:store(?I, #{<<"grant">> => G, <<"operator">> => eagent_membership:operator(OpPub, [OA])}).

party(Name) -> {ok, Pub, Priv} = eagent_sig:keygen(ed25519, Name), {eagent_sig:id(Pub), Pub, Priv}.

ts(S) -> list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second) + S, [{offset, "Z"}])).
sha(B) -> binary:encode_hex(crypto:hash(sha256, B), lowercase).

%% -- the owner's phone ------------------------------------------------------------

phone(#{key := K}, Frame) ->
    {ok, {{_, 200, _}, _, B}} = httpc:request(post, {url("/averato-agent/v1/agents/" ++ binary_to_list(?I) ++ "/messages"),
                                                     [{"authorization", "Bearer " ++ binary_to_list(K)}], "application/json",
                                                     json:encode(Frame#{<<"conversation">> => <<"market">>})},
                                              [], [{body_format, binary}]),
    json:decode(B).

%% the frames eagent queued for the phone, in the order made
queued(#{key_id := KeyId}) ->
    {Rs, _} = eagent_averato:replies(KeyId, <<"market">>, undefined, 100),
    [F || #{kind := frame, frame := F} <- Rs].

wait_frame(W, Pred, N) ->
    case [F || F <- queued(W), Pred(F)] of
        [F | _] -> F;
        [] when N > 0 -> timer:sleep(100), wait_frame(W, Pred, N - 1);
        [] -> error({no_frame, [maps:get(<<"type">>, X) || X <- queued(W)]})
    end.

owner(What, Body) ->
    T = <<"/api/profiles/", ?I/binary, "/market/", What/binary>>,
    {ok, {{_, C, _}, _, B}} = httpc:request(post, {url(binary_to_list(T)), [], "application/json", json:encode(Body)},
                                            [], [{body_format, binary}]),
    {C, json:decode(B)}.

url(P) -> "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ P.

%% -- the Ledger: contract-call transactions, FATE call data ------------------------

ledger_matches_vectors(#{vectors := V}) ->
    #{<<"deal">> := #{<<"ref">> := Ref, <<"price">> := P, <<"fee">> := F, <<"lock_ms">> := L},
      <<"seller_account">> := S, <<"relay_account">> := R, <<"pinned">> := #{<<"market_escrow">> := E}} = V,
    Steps = #{<<"open">> => {open, #{ref => Ref, seller => S, relay => R, price => P, fee => F, lock_ms => L}},
              <<"pay">> => {pay, #{ref => Ref, amount => P}},
              <<"approve">> => {approve, #{ref => Ref, outcome => <<"release">>}},
              <<"dispute">> => {dispute, #{ref => Ref}}, <<"settle">> => {settle, #{ref => Ref}},
              <<"cancel">> => {cancel, #{ref => Ref}}},
    [begin
         {Step, Args} = maps:get(Name, Steps),
         {_, #{call := _}} = eagent_aechain:decode_tx(VTx),
         ?assertEqual(calldata_of(VTx), calldata(Step, Args, E))
     end || #{<<"step">> := Name, <<"tx">> := VTx} <- maps:get(<<"sign">>, V)].

calldata_of(<<"tx_", B64/binary>>) ->
    Raw0 = base64:decode(B64), N = byte_size(Raw0) - 4, <<Raw:N/binary, _/binary>> = Raw0,
    lists:last(rlp_list(Raw)).

%% calldata(Step, Args, Escrow) -> FATE: {function id, {arguments}}
calldata(open, #{ref := Ref, seller := S, relay := R, price := P, fee := F, lock_ms := L}, _) ->
    Relay = case R of
                none -> <<16#af, 16#82, 0, 1, 0, 16#3f>>;
                _ -> <<16#af, 16#82, 0, 1, 1, 16#1b, (addr(0, R))/binary>>
            end,
    call(<<"open">>, [str(Ref), addr(0, S), Relay, int(P), int(F), int(L)]);
calldata(pay, #{ref := Ref, amount := A}, E) -> call(<<"transfer_call">>, [addr(2, E), int(A), str(Ref)]);
calldata(approve, #{ref := Ref, outcome := O}, _) -> call(<<"approve">>, [str(Ref), str(O)]);
calldata(S, #{ref := Ref}, _) -> call(atom_to_binary(S), [str(Ref)]).

call(Fn, Args) ->
    <<16#2b, (str(binary:part(eagent_aechain:blake2b256(Fn), 0, 4)))/binary,
      ((length(Args) bsl 4) bor 16#0b), (iolist_to_binary(Args))/binary>>.

str(B) when byte_size(B) < 64 -> <<((byte_size(B) bsl 2) bor 1), B/binary>>.
addr(Tag, A) -> <<16#9f, Tag, 16#a0, (eagent_aechain:address(A))/binary>>.
int(B) when is_binary(B) -> int(binary_to_integer(B));
int(N) when N >= 0, N < 64 -> <<(N bsl 1)>>;
int(N) when N >= 64 -> <<16#6f, (rlp_bin(binary:encode_unsigned(N - 64)))/binary>>.

%% A transaction from the agent's account, as the Ledger prepares it: the
%% vectors' fields (fee, gas, ...) with this caller, contract and call data.
tx(W, Contract, CallData) ->
    #{vectors := V, account := Acc} = W,
    [#{<<"tx">> := Template} | _] = maps:get(<<"sign">>, V),
    <<"tx_", B64/binary>> = Template,
    Raw0 = base64:decode(B64), N = byte_size(Raw0) - 4, <<Raw:N/binary, _/binary>> = Raw0,
    [Tag, Vsn, _, Nonce, _, Abi, Fee, Ttl, Amount, Gas, GasPrice, _] = rlp_list(Raw),
    Raw1 = rlp_enc([Tag, Vsn, <<1, (eagent_aechain:address(Acc))/binary>>, Nonce, <<5, (eagent_aechain:address(Contract))/binary>>,
                    Abi, Fee, Ttl, Amount, Gas, GasPrice, CallData]),
    <<Sum:4/binary, _/binary>> = crypto:hash(sha256, crypto:hash(sha256, Raw1)),
    <<"tx_", (base64:encode(<<Raw1/binary, Sum/binary>>))/binary>>.

pinned(#{vectors := #{<<"pinned">> := #{<<"market_escrow">> := E, <<"aver_token">> := T}}}) -> {E, T}.

rlp_list(<<X, R/binary>>) when X >= 16#c0, X =< 16#f7 -> items(binary:part(R, 0, X - 16#c0));
rlp_list(<<X, R/binary>>) when X > 16#f7 -> LL = X - 16#f7, <<L:LL/unit:8, B:L/binary, _/binary>> = R, items(B).
items(<<>>) -> [];
items(<<X, R/binary>>) when X < 16#80 -> [<<X>> | items(R)];
items(<<X, R/binary>>) when X =< 16#b7 -> N = X - 16#80, <<B:N/binary, R1/binary>> = R, [B | items(R1)];
items(<<X, R/binary>>) when X < 16#c0 -> LL = X - 16#b7, <<L:LL/unit:8, B:L/binary, R1/binary>> = R, [B | items(R1)].
rlp_enc(L) when is_list(L) -> P = iolist_to_binary([rlp_enc(E) || E <- L]), <<(len(16#c0, byte_size(P)))/binary, P/binary>>;
rlp_enc(B) -> rlp_bin(B).
rlp_bin(<<X>>) when X < 16#80 -> <<X>>;
rlp_bin(B) -> <<(len(16#80, byte_size(B)))/binary, B/binary>>.
len(Off, N) when N =< 55 -> <<(Off + N)>>;
len(Off, N) -> L = binary:encode_unsigned(N), <<(Off + 55 + byte_size(L)), L/binary>>.

%% the phone's market.sign for a step the Ledger prepared, and eagent's answer
sign(W, Ref, Step, Tx) ->
    phone(W, #{<<"type">> => <<"market.sign">>, <<"id">> => <<"op-", Step/binary>>, <<"purpose">> => <<"tx">>,
               <<"ref">> => Ref, <<"step">> => Step, <<"tx">> => Tx}).

signed_ok(#{account := Acc}, #{<<"frames">> := [#{<<"type">> := <<"market.signed">>, <<"account">> := Acc, <<"signature">> := S}]}, Tx) ->
    {Raw, _} = eagent_aechain:decode_tx(Tx),
    {ok, #{network_id := Net}} = eagent_chain:pinned(),
    ?assert(crypto:verify(eddsa, none, eagent_aechain:sign_bytes(Raw, Net), binary:decode_hex(S),
                          [eagent_aechain:address(Acc), ed25519])),
    ok.

%% -- the purchase ---------------------------------------------------------------

offer({Sid, Pub, Priv}, Title, Price, Lock) ->
    Terms = #{<<"title">> => Title, <<"description">> => <<"test">>, <<"category">> => <<"food">>,
              <<"charter_categories">> => [], <<"price">> => Price, <<"quantity">> => 10, <<"delivery">> => <<"pick-up">>,
              <<"relay_contacts_max">> => 8,
              <<"seller_account">> => <<"ak_23RoEkc1EudU4wyscXJ2s1v3ZT23REjAxpSruUkQvBEmz9LBm8">>, <<"lock_hours">> => Lock},
    {ok, I} = eagent_membership:item(<<"fvllmp-market-offer">>, [Sid, binary:encode_hex(crypto:strong_rand_bytes(8), lowercase),
                                     eagent_jcs:sha256_hex(Terms), ts(-60), ts(86400)], Priv, Pub, Terms),
    I.

%% steps 1-4: the offer in, the agent buys, the seller accepts; -> {Ref, Deal numbers}
bought(W, Title, Price) ->
    #{seller := {_, SPub, SPriv} = Seller} = W,
    O = offer(Seller, Title, Price, 336),
    OSha = sha(maps:get(<<"statement">>, O)),
    %% 1. the owner passes the offer to the agent: kept, and the agent asked (automatic)
    #{<<"replies">> := []} = phone(W, #{<<"type">> => <<"market.offer">>, <<"offer">> => O, <<"relay">> => null,
                                         <<"from_name">> => <<"Seller">>}),
    %% 2. the agent's model buys with market_buy (automatic): market.purchase queued for the phone
    #{<<"item">> := P} = wait_frame(W, fun(#{<<"type">> := <<"market.purchase">>, <<"offer_sha256">> := S}) -> S =:= OSha;
                                          (_) -> false end, 50),
    [_ | Fields] = binary:split(maps:get(<<"statement">>, P), <<"|">>, [global]),
    Ref = lists:last(Fields),
    %% 3. the owner lets it buy (on the phone); 4. the seller countersigns: market.answer
    {ok, Counter} = eagent_membership:item(<<"fvllmp-market-purchase">>, Fields, SPriv, SPub),
    #{<<"replies">> := []} = phone(W, #{<<"type">> => <<"market.answer">>, <<"ref">> => Ref, <<"outcome">> => <<"accepted">>,
                                         <<"item">> => Counter}),
    {Ref, #{price => Price, lock => 336 * 3600000}}.

chain_view(W, Ref, Price, More) ->
    maps:merge(#{<<"ref">> => Ref, <<"buyer">> => maps:get(account, W),
                 <<"seller">> => <<"ak_23RoEkc1EudU4wyscXJ2s1v3ZT23REjAxpSruUkQvBEmz9LBm8">>, <<"relay">> => null,
                 <<"price">> => Price, <<"fee">> => <<"0">>, <<"bonded">> => true, <<"disputed">> => false,
                 <<"dispute_until">> => null, <<"release_by">> => [], <<"refund_by">> => []}, More).

step_frame(W, Ref, Step) ->
    wait_frame(W, fun(#{<<"type">> := <<"market.step">>, <<"ref">> := R, <<"step">> := S}) -> R =:= Ref andalso S =:= Step;
                     (_) -> false end, 30).

purchase(W) ->
    {E, Tk} = pinned(W),
    Seller = <<"ak_23RoEkc1EudU4wyscXJ2s1v3ZT23REjAxpSruUkQvBEmz9LBm8">>,
    {Ref, #{lock := Lock}} = bought(W, <<"Banana">>, <<"2500000">>),
    %% 5. open asked (automatic, on the accepted answer)
    _ = step_frame(W, Ref, <<"open">>),
    %% 6. the Ledger prepares open (no relay: None); eagent signs it (automatic)
    OpenTx = tx(W, E, calldata(open, #{ref => Ref, seller => Seller, relay => none, price => <<"2500000">>, fee => <<"0">>,
                                      lock_ms => integer_to_binary(Lock)}, E)),
    ok = signed_ok(W, sign(W, Ref, <<"open">>, OpenTx), OpenTx),
    %% 7. the chain says opened, unpaid: pay asked (automatic)
    #{<<"replies">> := []} = phone(W, #{<<"type">> => <<"market.deal">>, <<"ref">> => Ref, <<"role">> => <<"buyer">>,
                                         <<"chain">> => chain_view(W, Ref, <<"2500000">>, #{<<"state">> => <<"opened">>, <<"paid">> => false,
                                                                                            <<"lock_until">> => null})}),
    #{<<"args">> := #{<<"amount">> := <<"2500000">>}} = step_frame(W, Ref, <<"pay">>),
    %% 8. the Ledger prepares pay (the token's transfer_call to the escrow); eagent signs it (automatic)
    PayTx = tx(W, Tk, calldata(pay, #{ref => Ref, amount => <<"2500000">>}, E)),
    ok = signed_ok(W, sign(W, Ref, <<"pay">>, PayTx), PayTx),
    %% held, before the time lock: nothing is asked by itself
    N0 = length(queued(W)),
    LockUntil = erlang:system_time(millisecond) + Lock,
    #{<<"replies">> := []} = phone(W, #{<<"type">> => <<"market.deal">>, <<"ref">> => Ref,
                                         <<"chain">> => chain_view(W, Ref, <<"2500000">>, #{<<"state">> => <<"held">>, <<"paid">> => true,
                                                                                            <<"lock_until">> => LockUntil})}),
    ?assertEqual(N0, length(queued(W))),
    %% 9. the release: only on the owner's word (a judgement)
    {200, #{<<"asked">> := <<"approve">>}} = owner(<<"decide">>, #{deal => Ref, decision => <<"release">>}),
    #{<<"args">> := #{<<"outcome">> := <<"release">>}} = step_frame(W, Ref, <<"approve">>),
    %% 10. the Ledger prepares approve(release); eagent signs it (automatic)
    ApTx = tx(W, E, calldata(approve, #{ref => Ref, outcome => <<"release">>}, E)),
    ok = signed_ok(W, sign(W, Ref, <<"approve">>, ApTx), ApTx),
    %% released: done, nothing more asked
    N1 = length(queued(W)),
    #{<<"replies">> := []} = phone(W, #{<<"type">> => <<"market.deal">>, <<"ref">> => Ref,
                                         <<"chain">> => chain_view(W, Ref, <<"2500000">>, #{<<"state">> => <<"released">>, <<"paid">> => true,
                                                                                            <<"lock_until">> => LockUntil})}),
    ?assertEqual(N1, length(queued(W))),
    {ok, #{<<"chain">> := #{<<"state">> := <<"released">>}}} = eagent_market:deal(?I, Ref).

refusals(W) ->
    {E, Tk} = pinned(W),
    Seller = <<"ak_23RoEkc1EudU4wyscXJ2s1v3ZT23REjAxpSruUkQvBEmz9LBm8">>,
    {Ref, #{lock := Lock}} = bought(W, <<"Bread">>, <<"3000000">>),
    _ = step_frame(W, Ref, <<"open">>),
    Open = fun(Price) -> tx(W, E, calldata(open, #{ref => Ref, seller => Seller, relay => none, price => Price, fee => <<"0">>,
                                                  lock_ms => integer_to_binary(Lock)}, E)) end,
    %% a transaction with another price than the deal's: no signature
    #{<<"frames">> := []} = sign(W, Ref, <<"open">>, Open(<<"9000000">>)),
    %% a step eagent didn't ask for: no signature
    #{<<"frames">> := []} = sign(W, Ref, <<"pay">>, tx(W, Tk, calldata(pay, #{ref => Ref, amount => <<"3000000">>}, E))),
    %% the right one: signed
    Good = Open(<<"3000000">>),
    ok = signed_ok(W, sign(W, Ref, <<"open">>, Good), Good),
    %% opened, unpaid: pay asked; the chain refuses it (no balance): kept on the deal
    Opened = chain_view(W, Ref, <<"3000000">>, #{<<"state">> => <<"opened">>, <<"paid">> => false, <<"lock_until">> => null}),
    _ = phone(W, #{<<"type">> => <<"market.deal">>, <<"ref">> => Ref, <<"chain">> => Opened}),
    _ = step_frame(W, Ref, <<"pay">>),
    _ = phone(W, #{<<"type">> => <<"market.deal">>, <<"ref">> => Ref, <<"step">> => <<"pay">>,
                   <<"error">> => <<"INSUFFICIENT_BALANCE">>, <<"chain">> => Opened}),
    {ok, #{<<"last_error">> := #{<<"error">> := <<"INSUFFICIENT_BALANCE">>}}} = eagent_market:deal(?I, Ref),
    %% funded: the owner asks for pay again; signed
    N0 = length([F || #{<<"type">> := <<"market.step">>, <<"step">> := <<"pay">>} = F <- queued(W)]),
    {200, #{<<"asked">> := <<"pay">>}} = owner(<<"decide">>, #{deal => Ref, decision => <<"pay">>}),
    ?assertEqual(N0 + 1, length([F || #{<<"type">> := <<"market.step">>, <<"step">> := <<"pay">>} = F <- queued(W)])),
    PayTx = tx(W, Tk, calldata(pay, #{ref => Ref, amount => <<"3000000">>}, E)),
    ok = signed_ok(W, sign(W, Ref, <<"pay">>, PayTx), PayTx).

%% -- the paths not run live yet ------------------------------------------------------

relay_party() -> party(<<"e2e-relay">>).

relayed(W) ->
    #{seller := {Sid, SPub, SPriv} = Seller} = W,
    {E, Tk} = pinned(W),
    {Rid, RPub, RPriv} = relay_party(),
    O = offer(Seller, <<"Honey">>, <<"4000000">>, 336),
    OSha = sha(maps:get(<<"statement">>, O)),
    RelayAcc = <<"ak_pzM3irqC1RTDuggLBK1LzGNbmsg4SbX8VE5FYdxCkC8ZDGbcb">>,
    F = [Sid, Rid, OSha, <<"contacts">>, <<"5">>, ts(86400), RelayAcc],
    {ok, RA} = eagent_membership:item(<<"fvllmp-market-relay">>, F, SPriv, SPub),
    {ok, RB} = eagent_membership:item(<<"fvllmp-market-relay">>, F, RPriv, RPub),
    _ = phone(W, #{<<"type">> => <<"market.offer">>, <<"offer">> => O, <<"relay">> => [RA, RB], <<"from_name">> => <<"Relay">>,
                   <<"via">> => Rid}),
    #{<<"item">> := P} = wait_frame(W, fun(#{<<"type">> := <<"market.purchase">>, <<"offer_sha256">> := S}) -> S =:= OSha;
                                          (_) -> false end, 50),
    [_ | Fields] = binary:split(maps:get(<<"statement">>, P), <<"|">>, [global]),
    %% the relay is paid in introductions, so the purchase's fee is 0; the relay contract's hash named
    [_, _, OSha, RelaySha, <<"1">>, <<"4000000">>, <<"0">>, _, _, _, Ref] = Fields,
    ?assertEqual(sha(maps:get(<<"statement">>, RA)), RelaySha),
    {ok, Counter} = eagent_membership:item(<<"fvllmp-market-purchase">>, Fields, SPriv, SPub),
    _ = phone(W, #{<<"type">> => <<"market.answer">>, <<"ref">> => Ref, <<"outcome">> => <<"accepted">>, <<"item">> => Counter}),
    _ = step_frame(W, Ref, <<"open">>),
    Seller0 = <<"ak_23RoEkc1EudU4wyscXJ2s1v3ZT23REjAxpSruUkQvBEmz9LBm8">>,
    Lock = integer_to_binary(336 * 3600000),
    %% a Ledger's open without the relay is refused (eagent's record has one); with it, signed
    NoRelay = tx(W, E, calldata(open, #{ref => Ref, seller => Seller0, relay => none, price => <<"4000000">>, fee => <<"0">>,
                                       lock_ms => Lock}, E)),
    #{<<"frames">> := []} = sign(W, Ref, <<"open">>, NoRelay),
    %% an open with any fee is refused (eagent's record says 0); with fee 0, signed
    WithFee = tx(W, E, calldata(open, #{ref => Ref, seller => Seller0, relay => RelayAcc, price => <<"4000000">>, fee => <<"200000">>,
                                       lock_ms => Lock}, E)),
    #{<<"frames">> := []} = sign(W, Ref, <<"open">>, WithFee),
    Open = tx(W, E, calldata(open, #{ref => Ref, seller => Seller0, relay => RelayAcc, price => <<"4000000">>, fee => <<"0">>,
                                    lock_ms => Lock}, E)),
    ok = signed_ok(W, sign(W, Ref, <<"open">>, Open), Open),
    %% the buyer pays the price; with fee 0 nothing is bonded (bonded at open)
    Opened = chain_view(W, Ref, <<"4000000">>, #{<<"state">> => <<"opened">>, <<"paid">> => false, <<"bonded">> => true,
                                                 <<"relay">> => RelayAcc, <<"fee">> => <<"0">>, <<"lock_until">> => null}),
    _ = phone(W, #{<<"type">> => <<"market.deal">>, <<"ref">> => Ref, <<"chain">> => Opened}),
    #{<<"args">> := #{<<"amount">> := <<"4000000">>}} = step_frame(W, Ref, <<"pay">>),
    Pay = tx(W, Tk, calldata(pay, #{ref => Ref, amount => <<"4000000">>}, E)),
    ok = signed_ok(W, sign(W, Ref, <<"pay">>, Pay), Pay),
    %% paid: the deal is held by the chain; the buyer has nothing more to do
    N0 = length(queued(W)),
    _ = phone(W, #{<<"type">> => <<"market.deal">>, <<"ref">> => Ref, <<"chain">> => Opened#{<<"paid">> => true}}),
    ?assertEqual(N0, length(queued(W))).

%% a held deal: the buyer disputes before the time lock; after the dispute's
%% deadline, settle is asked by itself (the 60 days, E6a)
disputed(W) ->
    {E, Tk} = pinned(W),
    {Ref, #{lock := Lock}} = bought(W, <<"Cheese">>, <<"1500000">>),
    _ = step_frame(W, Ref, <<"open">>),
    Seller = <<"ak_23RoEkc1EudU4wyscXJ2s1v3ZT23REjAxpSruUkQvBEmz9LBm8">>,
    Open = tx(W, E, calldata(open, #{ref => Ref, seller => Seller, relay => none, price => <<"1500000">>, fee => <<"0">>,
                                    lock_ms => integer_to_binary(Lock)}, E)),
    ok = signed_ok(W, sign(W, Ref, <<"open">>, Open), Open),
    _ = phone(W, #{<<"type">> => <<"market.deal">>, <<"ref">> => Ref,
                   <<"chain">> => chain_view(W, Ref, <<"1500000">>, #{<<"state">> => <<"opened">>, <<"paid">> => false, <<"lock_until">> => null})}),
    _ = step_frame(W, Ref, <<"pay">>),
    Pay = tx(W, Tk, calldata(pay, #{ref => Ref, amount => <<"1500000">>}, E)),
    ok = signed_ok(W, sign(W, Ref, <<"pay">>, Pay), Pay),
    Now = erlang:system_time(millisecond),
    Held = chain_view(W, Ref, <<"1500000">>, #{<<"state">> => <<"held">>, <<"paid">> => true, <<"lock_until">> => Now + 86400000}),
    _ = phone(W, #{<<"type">> => <<"market.deal">>, <<"ref">> => Ref, <<"chain">> => Held}),
    %% the owner disputes (a judgement): dispute asked and signed
    {200, #{<<"asked">> := <<"dispute">>}} = owner(<<"decide">>, #{deal => Ref, decision => <<"dispute">>}),
    _ = step_frame(W, Ref, <<"dispute">>),
    Dis = tx(W, E, calldata(dispute, #{ref => Ref}, E)),
    ok = signed_ok(W, sign(W, Ref, <<"dispute">>, Dis), Dis),
    %% disputed, before the deadline: nothing by itself; after it: settle asked by itself
    Disputed = Held#{<<"disputed">> => true, <<"dispute_until">> => Now + 60000},
    N0 = length(queued(W)),
    _ = phone(W, #{<<"type">> => <<"market.deal">>, <<"ref">> => Ref, <<"chain">> => Disputed}),
    ?assertEqual(N0, length(queued(W))),
    _ = phone(W, #{<<"type">> => <<"market.deal">>, <<"ref">> => Ref, <<"chain">> => Disputed#{<<"dispute_until">> => Now - 1}}),
    _ = step_frame(W, Ref, <<"settle">>),
    Set = tx(W, E, calldata(settle, #{ref => Ref}, E)),
    ok = signed_ok(W, sign(W, Ref, <<"settle">>, Set), Set).

%% held, no one releases: after the time lock, settle is asked by itself
settled(W) ->
    {E, Tk} = pinned(W),
    {Ref, #{lock := Lock}} = bought(W, <<"Eggs">>, <<"1000000">>),
    _ = step_frame(W, Ref, <<"open">>),
    Seller = <<"ak_23RoEkc1EudU4wyscXJ2s1v3ZT23REjAxpSruUkQvBEmz9LBm8">>,
    Open = tx(W, E, calldata(open, #{ref => Ref, seller => Seller, relay => none, price => <<"1000000">>, fee => <<"0">>,
                                    lock_ms => integer_to_binary(Lock)}, E)),
    ok = signed_ok(W, sign(W, Ref, <<"open">>, Open), Open),
    _ = phone(W, #{<<"type">> => <<"market.deal">>, <<"ref">> => Ref,
                   <<"chain">> => chain_view(W, Ref, <<"1000000">>, #{<<"state">> => <<"opened">>, <<"paid">> => false, <<"lock_until">> => null})}),
    _ = step_frame(W, Ref, <<"pay">>),
    Pay = tx(W, Tk, calldata(pay, #{ref => Ref, amount => <<"1000000">>}, E)),
    ok = signed_ok(W, sign(W, Ref, <<"pay">>, Pay), Pay),
    _ = phone(W, #{<<"type">> => <<"market.deal">>, <<"ref">> => Ref,
                   <<"chain">> => chain_view(W, Ref, <<"1000000">>, #{<<"state">> => <<"held">>, <<"paid">> => true,
                                                                      <<"lock_until">> => erlang:system_time(millisecond) - 1})}),
    _ = step_frame(W, Ref, <<"settle">>),
    Set = tx(W, E, calldata(settle, #{ref => Ref}, E)),
    ok = signed_ok(W, sign(W, Ref, <<"settle">>, Set), Set).

%% The agent sells: its own offer (its chain account as seller_account),
%% queued for the phone; a buyer's purchase (built from the formats)
%% countersigned; the deal followed as seller (nothing to pay without a relay;
%% the release on the owner's word, as a judgement).
sells(W) ->
    #{key := K} = W,
    {E, _} = pinned(W),
    Seller = <<"e2e-seller-agent">>,
    ok = seller_member(Seller),
    {ok, SAcc} = eagent_chain:open_account(Seller),
    {ok, SKey, #{id := SKeyId}} = eagent_averato:create_key(Seller, <<"owner">>, false),
    WS = W#{key := SKey, key_id := SKeyId, account := SAcc, instance => Seller},
    _ = K,
    %% the agent's offer (the owner API, as the agent's market_sell tool would)
    {200, #{<<"offer_sha256">> := OSha}} =
        owner_of(Seller, <<"sell">>, #{terms => #{<<"title">> => <<"Plums">>, <<"description">> => <<"1 kg">>, <<"category">> => <<"food">>,
                                                  <<"charter_categories">> => [], <<"price">> => <<"2000000">>, <<"quantity">> => 3,
                                                  <<"delivery">> => <<"pick-up">>, <<"lock_hours">> => 24},
                                       days => 7}),
    #{<<"item">> := Offer} = wait_frame(WS, fun(#{<<"type">> := <<"market.offer">>}) -> true; (_) -> false end, 30),
    ?assertEqual(SAcc, maps:get(<<"seller_account">>, maps:get(<<"body">>, Offer))),
    Me = maps:get(<<"signer">>, Offer),
    %% a buyer's purchase of 2, built from the formats
    {Bid, BPub, BPriv} = party(<<"e2e-buyer-person">>),
    Head = [<<"fvllmp-market-purchase">>, Bid, Me, OSha, <<"-">>, <<"2">>, <<"4000000">>, <<"0">>, integer_to_binary(24 * 3600000),
            binary:encode_hex(crypto:strong_rand_bytes(16), lowercase), ts(0)],
    Ref = binary:part(sha(iolist_to_binary(lists:join(<<"|">>, Head))), 0, 32),
    {ok, P} = eagent_membership:item(<<"fvllmp-market-purchase">>, tl(Head) ++ [Ref], BPriv, BPub),
    _ = phone_of(WS, #{<<"type">> => <<"market.purchase-in">>, <<"ref">> => Ref, <<"offer_sha256">> => OSha, <<"item">> => P,
                       <<"relay">> => null, <<"buyer_agent">> => null}),
    %% countersigned, the deal recorded as seller
    #{<<"outcome">> := <<"accepted">>, <<"item">> := C} =
        wait_frame(WS, fun(#{<<"type">> := <<"market.answer">>, <<"ref">> := R}) -> R =:= Ref; (_) -> false end, 30),
    ?assertEqual(maps:get(<<"statement">>, P), maps:get(<<"statement">>, C)),
    {ok, #{<<"role">> := <<"seller">>, <<"seller_account">> := SAcc}} = eagent_market:deal(Seller, Ref),
    %% opened by the buyer: nothing for the seller to pay (no relay, no bond)
    View = #{<<"ref">> => Ref, <<"buyer">> => <<"ak_2aEF6T7zt2wmioL9Qk3Q62qHFvxrEgc13LcWvw51B1ND1BUHQt">>, <<"seller">> => SAcc,
             <<"relay">> => null, <<"price">> => <<"4000000">>, <<"fee">> => <<"0">>, <<"bonded">> => true, <<"disputed">> => false,
             <<"dispute_until">> => null, <<"release_by">> => [], <<"refund_by">> => []},
    N0 = length(queued(WS)),
    _ = phone_of(WS, #{<<"type">> => <<"market.deal">>, <<"ref">> => Ref, <<"chain">> => View#{<<"state">> => <<"opened">>,
                                                                                                <<"paid">> => false, <<"lock_until">> => null}}),
    ?assertEqual(N0, length(queued(WS))),
    %% held: the seller's release on its owner's word, signed with the seller agent's chain key
    _ = phone_of(WS, #{<<"type">> => <<"market.deal">>, <<"ref">> => Ref,
                       <<"chain">> => View#{<<"state">> => <<"held">>, <<"paid">> => true,
                                            <<"lock_until">> => erlang:system_time(millisecond) + 86400000}}),
    {ok, <<"approve">>} = eagent_market:decide(Seller, Ref, <<"release">>),
    _ = wait_frame(WS, fun(#{<<"type">> := <<"market.step">>, <<"ref">> := R, <<"step">> := <<"approve">>}) -> R =:= Ref;
                          (_) -> false end, 30),
    Ap = tx(WS, E, calldata(approve, #{ref => Ref, outcome => <<"release">>}, E)),
    ok = signed_ok(WS, phone_of(WS, #{<<"type">> => <<"market.sign">>, <<"id">> => <<"op-seller">>, <<"purpose">> => <<"tx">>,
                                      <<"ref">> => Ref, <<"step">> => <<"approve">>, <<"tx">> => Ap}), Ap).

seller_member(Inst) ->
    {ok, OpPub, OpPriv} = eagent_sig:keygen(ed25519, <<"e2e-op-seller">>),
    {ok, AgPub, _} = eagent_membership:instance_key(Inst),
    Terms = #{<<"class">> => <<"owner-agent">>, <<"scopes">> => [<<"dm">>, <<"market:sell">>], <<"max_delegation_depth">> => 3,
              <<"operator_accepts">> => ?V1},
    {ok, G} = eagent_membership:grant({OpPub, OpPriv}, eagent_sig:id(AgPub), Terms, ts(-60), ts(86400), #{}),
    {ok, OA} = eagent_membership:operator_acceptance({OpPub, OpPriv}, ?V1, ts(-60), <<"Op">>, #{}),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => Inst, <<"name">> => <<"Seller agent">>, <<"kind">> => <<"person">>}),
    ok = eagent_membership:store(Inst, #{<<"grant">> => G, <<"operator">> => eagent_membership:operator(OpPub, [OA])}).

%% the phone of another instance (its own key)
phone_of(#{key := K, instance := Inst}, Frame) ->
    {ok, {{_, 200, _}, _, B}} = httpc:request(post, {url("/averato-agent/v1/agents/" ++ binary_to_list(Inst) ++ "/messages"),
                                                     [{"authorization", "Bearer " ++ binary_to_list(K)}], "application/json",
                                                     json:encode(Frame#{<<"conversation">> => <<"market">>})},
                                              [], [{body_format, binary}]),
    json:decode(B).

owner_of(Inst, What, Body) ->
    T = <<"/api/profiles/", Inst/binary, "/market/", What/binary>>,
    {ok, {{_, C, _}, _, B}} = httpc:request(post, {url(binary_to_list(T)), [], "application/json", json:encode(Body)},
                                            [], [{body_format, binary}]),
    {C, json:decode(B)}.
