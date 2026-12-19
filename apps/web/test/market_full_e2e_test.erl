-module(market_full_e2e_test).
-include_lib("eunit/include/eunit.hrl").

%% The whole path, automatically, on one host: a test phone, a meeting
%% point, the real companion and eagent, the purchase from pairing to release.
%%
%%   test phone (tools/peer test-phone, PHONE_SCRIPT=1, PQ=1)
%%        |  WebRTC data channel, post-quantum layer (ML-KEM-768, AES-256-GCM)
%%   the companion (the real binary, tools/peer)  --  rv_fake (the meeting point)
%%        |  HTTP (/averato-agent/v1/agents/…, /api/v1/averato/pairings)
%%   eagent (its messenger handler, eagent_market, the key process)
%%
%% The phone posts the frames a real phone would and prints every frame it
%% gets; the test plays the owner (pairing, "let it buy", the release), the
%% seller (its offer, its countersignature) and the Ledger (the escrow's
%% transactions, encoded as market_e2e_test checks against the vectors). The
%% agent's model buys with its market_buy tool. Nothing leaves the host
%% (PEER_STUN=none; the meeting point is local).
%%
%% Skipped, saying so, where averato_pq or the companion isn't built:
%% native/build.sh, and tools/peer: go build -o testdata/eagent-peer-bin .

-define(I, <<"e2e-buyer">>).
-define(SELLER_ACC, <<"ak_23RoEkc1EudU4wyscXJ2s1v3ZT23REjAxpSruUkQvBEmz9LBm8">>).

bin() -> filename:join(code:lib_dir(agents), "../../../../tools/peer/testdata/eagent-peer-bin").

%% averato_pq (the Averato team's library) is not part of eagent (2026-12-17): its tests run only where it is
%% installed, the module as well as its built files; files left from an old build are not enough.
built() -> code:which(averato_pq) =/= non_existing andalso built_files().

built_files() ->
    P = code:priv_dir(agents),
    lists:all(fun(F) -> filelib:is_regular(filename:join(P, F)) end, ["averato-pq-keyd", "libaverato_pq_nif.so"])
        andalso filelib:is_regular(bin()).

full_test_() ->
    case built() of
        false -> ?debugMsg("SKIPPED: averato_pq or the companion binary is not built"), [];
        true -> {timeout, 240, fun full/0}
    end.

full() ->
    W0 = setup(),
    Ref = make_ref(), Self = self(),
    %% run/1 adds the phone and the companion to the world; cleanup needs them even if it fails
    Pid = spawn_link(fun() -> Self ! {Ref, catch run(W0, fun(W) -> Self ! {Ref, world, W} end)} end),
    R = receive {Ref, Res} -> Res after 230000 -> timeout end,
    W = world(Ref, W0),
    unlink(Pid), exit(Pid, kill),
    cleanup(W),
    case R of ok -> ok; Other -> error(Other) end.

world(Ref, W) -> receive {Ref, world, W1} -> world(Ref, W1) after 0 -> W end.

%% -- the world -------------------------------------------------------------------

setup() ->
    T = "/tmp/eagent-full-e2e-" ++ integer_to_list(erlang:unique_integer([positive])),
    ok = filelib:ensure_path(T ++ "/keys"), file:change_mode(T ++ "/keys", 8#700),
    [os:putenv(V, T ++ D) || {V, D} <- [{"AGENTS_DATA_DIR", "/data"}, {"AGENTS_PROFILES_DIR", "/profiles"},
                                        {"AGENTS_STATS_DIR", "/stats"}]],
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    application:set_env(agents, pq_backend, eagent_pq_averato),
    application:set_env(agents, keyd_dir, T ++ "/keys"),
    V = market_e2e_test:vectors(),
    #{<<"pinned">> := #{<<"market_escrow">> := E, <<"aver_token">> := Tk}, <<"network_id">> := Net} = V,
    ok = file:write_file(T ++ "/keys/chain.json",
                         json:encode(#{network_id => Net, market_escrow => E, aver_token => Tk, max_fee => <<"2000000000000000">>})),
    {ok, _} = eagent_keyd:start_link(#{dir => T ++ "/keys", socket => T ++ ".sock"}),
    [catch gen_server:stop(N) || N <- [agent_tools, device_profiles, eagent_averato, eagent_jobs], whereis(N) =/= undefined],
    [begin {ok, P} = F(), unlink(P) end || F <- [fun() -> agent_tools:start_link(#{}) end, fun device_profiles:start_link/0,
                                                 fun eagent_averato:start_link/0, fun eagent_jobs:start_link/0]],
    {ok, _} = device_profiles:put_profile(#{<<"id">> => ?I, <<"name">> => <<"Buyer">>, <<"kind">> => <<"person">>,
                                            <<"tools">> => [<<"market_offers">>, <<"market_buy">>, <<"market_deals">>]}),
    market_e2e_test:member(),
    {ok, Acc} = eagent_chain:open_account(?I),
    meck:new(eagent_chat, [passthrough, no_link]),
    meck:expect(eagent_chat, chat, fun(I, Text, _) ->
        case re:run(Text, <<"Its id for market_buy: ([0-9a-f]{64})">>, [{capture, all_but_first, binary}]) of
            {match, [Sha]} ->
                put(eagent_agent_id, <<"profile-", I/binary>>),
                R = eagent_market_tools:tool(market_buy, #{<<"offer">> => Sha, <<"quantity">> => 1}),
                {ok, #{reply => iolist_to_binary(io_lib:format("~0p", [R]))}};
            nomatch -> {ok, #{reply => <<"Hello from the agent.">>}}
        end end),
    Routes = [{"/ws/rv", rv_fake, []},
              {"/api/v1/averato/pairings", averato_handler, pairings},
              {"/averato-agent/v1/agents/:agent", averato_handler, agent},
              {"/averato-agent/v1/agents/:agent/messages", averato_handler, messages},
              {"/averato-agent/v1/agents/:agent/membership", averato_handler, membership},
              {"/averato-agent/v1/agents/:agent/membership/proof", averato_handler, membership_proof}],
    {ok, _} = cowboy:start_clear(full_e2e, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', Routes}])}}),
    Port = integer_to_list(ranch:get_port(full_e2e)),
    ok = file:write_file(T ++ "/token", <<"test-token">>),
    Env = [{"AVERATO_RV_URL", "ws://127.0.0.1:" ++ Port ++ "/ws/rv"}, {"PEER_STUN", "none"}],
    #{dir => T, port => Port, env => Env, vectors => V, account => Acc,
      seller => market_e2e_test:party(<<"full-e2e-seller">>)}.

cleanup(W) ->
    %% stop the phone and the companion whatever happened (a failed run must not leave them running)
    [case catch erlang:port_info(P, os_pid) of
         {os_pid, OsPid} -> os:cmd("kill " ++ integer_to_list(OsPid));
         _ -> ok
     end || P <- [maps:get(phone, W, undefined), maps:get(companion, W, undefined)], is_port(P)],
    [catch port_close(P) || P <- [maps:get(phone, W, undefined), maps:get(companion, W, undefined)], is_port(P)],
    [catch exit(C, kill) || C <- [maps:get(phone_out, W, undefined), maps:get(companion_out, W, undefined)], is_pid(C)],
    cowboy:stop_listener(full_e2e), meck:unload(),
    [catch gen_server:stop(N) || N <- [eagent_jobs, eagent_averato, device_profiles, agent_tools]],
    eagent_keyd:stop(),
    [application:unset_env(agents, K) || K <- [pq_backend, keyd_dir]],
    [os:unsetenv(V) || V <- ["AGENTS_DATA_DIR", "AGENTS_PROFILES_DIR", "AGENTS_STATS_DIR"]],
    os:cmd("rm -rf " ++ maps:get(dir, W)).

%% A program as a port, its output lines kept by a collector process.
start(Args, Env) ->
    Me = self(),
    Out = spawn(fun() -> collect(Me, []) end),
    P = open_port({spawn_executable, bin()}, [{args, Args}, {env, Env}, {line, 4000000}, binary, use_stdio,
                                               exit_status, stderr_to_stdout]),
    erlang:port_connect(P, Out), unlink(P),
    {P, Out}.

collect(Test, Lines) ->
    receive
        {_, {data, {eol, L}}} -> collect(Test, [L | Lines]);
        {_, {data, {noeol, L}}} -> collect(Test, [L | Lines]);
        {_, {exit_status, S}} -> collect(Test, [<<"exit: ", (integer_to_binary(S))/binary>> | Lines]);
        {lines, From} -> From ! {lines, lists:reverse(Lines)}, collect(Test, Lines)
    end.

lines(Out) -> Out ! {lines, self()}, receive {lines, L} -> L after 5000 -> [] end.

wait_line(Out, Pred, What) -> wait_line(Out, Pred, What, 600).
wait_line(Out, _Pred, What, 0) -> error({timeout, What, lists:sublist(lists:reverse(lines(Out)), 15)});
wait_line(Out, Pred, What, N) ->
    case [L || L <- lines(Out), Pred(L)] of
        [L | _] -> L;
        [] -> timer:sleep(100), wait_line(Out, Pred, What, N - 1)
    end.

%% the frames the phone got from the agent
frames(Out) -> [json:decode(J) || <<"frame: ", J/binary>> <- lines(Out)].

wait_frame(W, Pred, What) -> wait_frame(W, Pred, What, 600).
wait_frame(#{phone_out := Out} = W, _Pred, What, 0) ->
    error({timeout, What, [maps:get(<<"type">>, F, null) || F <- frames(Out)], lists:sublist(lists:reverse(lines(maps:get(companion_out, W))), 10)});
wait_frame(#{phone_out := Out} = W, Pred, What, N) ->
    case [F || F <- frames(Out), Pred(F)] of
        [F | _] -> F;
        [] -> timer:sleep(100), wait_frame(W, Pred, What, N - 1)
    end.

phone_send(#{phone := P}, Frame) -> port_command(P, [json:encode(Frame), $\n]).

%% -- the run ---------------------------------------------------------------------

run(W0, Tell) ->
    #{env := Env, port := Port, dir := T} = W0,
    %% the phone shows a pairing code; the owner pairs the agent with it
    {Phone, PhoneOut} = start(["test-phone"], [{"PQ", "1"}, {"PHONE_SCRIPT", "1"} | Env]),
    W1 = W0#{phone => Phone, phone_out => PhoneOut},
    Tell(W1),
    <<"pairing code: ", Code/binary>> = wait_line(PhoneOut, fun(<<"pairing code: ", _/binary>>) -> true; (_) -> false end, code),
    {ok, _} = eagent_averato:pair(?I, string:trim(Code), <<"owner">>, false),
    %% the companion, as deployed: eagent's pairings, the meeting point
    {Comp, CompOut} = start([], [{"EAGENT_URL", "http://127.0.0.1:" ++ Port}, {"EAGENT_TOKEN_FILE", T ++ "/token"} | Env]),
    W = W1#{companion => Comp, companion_out => CompOut},
    Tell(W),
    %% connected: the data channel, the post-quantum layer, the agent's card, its membership
    _ = wait_line(PhoneOut, fun(L) -> L =:= <<"phone: ready">> end, ready),
    _ = wait_line(PhoneOut, fun(L) -> L =:= <<"phone: post-quantum layer on (ML-KEM-768, AES-256-GCM)">> end, pq),
    #{<<"bundle">> := _, <<"proof">> := _} = wait_frame(W, fun(F) -> maps:get(<<"type">>, F) =:= <<"membership">> end, membership),
    %% 1. the owner passes an offer to the agent (market.offer, no conversation, as §9.1)
    #{seller := {_, SPub, SPriv} = Seller} = W,
    O = market_e2e_test:offer(Seller, <<"Banana">>, <<"2500000">>, 336),
    OSha = market_e2e_test:sha(maps:get(<<"statement">>, O)),
    phone_send(W, #{<<"type">> => <<"market.offer">>, <<"offer">> => O, <<"relay">> => null, <<"from_name">> => <<"Seller">>}),
    %% 2. the agent buys (automatic): market.purchase reaches the phone
    #{<<"item">> := P} = wait_frame(W, fun(#{<<"type">> := <<"market.purchase">>, <<"offer_sha256">> := S}) -> S =:= OSha;
                                         (_) -> false end, purchase),
    [_ | Fields] = binary:split(maps:get(<<"statement">>, P), <<"|">>, [global]),
    Ref = lists:last(Fields),
    %% 3. the owner lets it buy; 4. the seller accepts (its countersignature)
    {ok, Counter} = eagent_membership:item(<<"fvllmp-market-purchase">>, Fields, SPriv, SPub),
    phone_send(W, #{<<"type">> => <<"market.answer">>, <<"ref">> => Ref, <<"outcome">> => <<"accepted">>, <<"item">> => Counter}),
    %% 5. open asked (automatic)
    _ = wait_frame(W, step(Ref, <<"open">>), open),
    {E, Tk} = pinned(W),
    Lock = integer_to_binary(336 * 3600000),
    %% 6. the Ledger prepares open; the phone brings it; eagent signs (automatic)
    OpenTx = market_e2e_test:tx(W, E, market_e2e_test:calldata(open, #{ref => Ref, seller => ?SELLER_ACC, relay => none,
                                                                       price => <<"2500000">>, fee => <<"0">>, lock_ms => Lock}, E)),
    signed(W, Ref, <<"open">>, OpenTx),
    %% 7. the chain: opened, unpaid -> pay asked (automatic)
    Chain = fun(More) -> maps:merge(#{<<"ref">> => Ref, <<"buyer">> => maps:get(account, W), <<"seller">> => ?SELLER_ACC,
                                      <<"relay">> => null, <<"price">> => <<"2500000">>, <<"fee">> => <<"0">>, <<"bonded">> => true,
                                      <<"disputed">> => false, <<"dispute_until">> => null, <<"release_by">> => [],
                                      <<"refund_by">> => []}, More) end,
    phone_send(W, #{<<"type">> => <<"market.deal">>, <<"ref">> => Ref, <<"role">> => <<"buyer">>,
                    <<"chain">> => Chain(#{<<"state">> => <<"opened">>, <<"paid">> => false, <<"lock_until">> => null})}),
    _ = wait_frame(W, step(Ref, <<"pay">>), pay),
    %% 8. pay signed (automatic)
    PayTx = market_e2e_test:tx(W, Tk, market_e2e_test:calldata(pay, #{ref => Ref, amount => <<"2500000">>}, E)),
    signed(W, Ref, <<"pay">>, PayTx),
    %% held: nothing asked by itself
    phone_send(W, #{<<"type">> => <<"market.deal">>, <<"ref">> => Ref,
                    <<"chain">> => Chain(#{<<"state">> => <<"held">>, <<"paid">> => true,
                                           <<"lock_until">> => erlang:system_time(millisecond) + 86400000})}),
    timer:sleep(1500),
    ?assertEqual([], [F || F <- frames(maps:get(phone_out, W)), (step(Ref, <<"approve">>))(F) orelse (step(Ref, <<"settle">>))(F)]),
    %% 9. the owner releases (a judgement); 10. approve signed (automatic)
    {ok, <<"approve">>} = eagent_market:decide(?I, Ref, <<"release">>),
    _ = wait_frame(W, step(Ref, <<"approve">>), approve),
    ApTx = market_e2e_test:tx(W, E, market_e2e_test:calldata(approve, #{ref => Ref, outcome => <<"release">>}, E)),
    signed(W, Ref, <<"approve">>, ApTx),
    %% released
    phone_send(W, #{<<"type">> => <<"market.deal">>, <<"ref">> => Ref,
                    <<"chain">> => Chain(#{<<"state">> => <<"released">>, <<"paid">> => true, <<"lock_until">> => 0})}),
    ok = wait_until(fun() -> case eagent_market:deal(?I, Ref) of
                                 {ok, #{<<"chain">> := #{<<"state">> := <<"released">>}}} -> true;
                                 _ -> false
                             end end, 50),
    %% and the companion logged each market frame, both ways
    CL = lines(maps:get(companion_out, W)),
    [?assert(lists:any(fun(L) -> binary:match(L, X) =/= nomatch end, CL))
     || X <- [<<"market.offer from the phone">>, <<"market.answer from the phone">>, <<"market.sign from the phone">>,
              <<"market.signed to the phone">>, <<"market.deal from the phone">>]],
    ok.

step(Ref, Step) ->
    fun(#{<<"type">> := <<"market.step">>, <<"ref">> := R, <<"step">> := S}) -> R =:= Ref andalso S =:= Step;
       (_) -> false end.

%% the phone brings the Ledger's transaction (market.sign); the companion
%% sends back eagent's market.signed, whose signature verifies by the agent's key
signed(W, Ref, Step, Tx) ->
    Id = <<"op-", Step/binary, "-", (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
    phone_send(W, #{<<"type">> => <<"market.sign">>, <<"id">> => Id, <<"purpose">> => <<"tx">>, <<"ref">> => Ref,
                    <<"step">> => Step, <<"tx">> => Tx}),
    #{<<"account">> := Acc, <<"signature">> := S} =
        wait_frame(W, fun(#{<<"type">> := <<"market.signed">>, <<"id">> := I}) -> I =:= Id; (_) -> false end, {signed, Step}),
    ?assertEqual(maps:get(account, W), Acc),
    {Raw, _} = eagent_aechain:decode_tx(Tx),
    {ok, #{network_id := Net}} = eagent_chain:pinned(),
    ?assert(crypto:verify(eddsa, none, eagent_aechain:sign_bytes(Raw, Net), binary:decode_hex(S),
                          [eagent_aechain:address(Acc), ed25519])).

pinned(#{vectors := #{<<"pinned">> := #{<<"market_escrow">> := E, <<"aver_token">> := T}}}) -> {E, T}.

wait_until(_, 0) -> error(timeout);
wait_until(F, N) -> case F() of true -> ok; false -> timer:sleep(100), wait_until(F, N - 1) end.
