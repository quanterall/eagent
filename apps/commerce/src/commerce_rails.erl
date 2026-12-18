%% commerce_rails.erl — where money may move: test networks only (the commerce
%% `networks` setting, and nothing that is not a known test network), and the
%% settlement backend a seller uses:
%%
%%   local            commerce_ledger, this node's simulated test network
%%   {http, Url}      an x402 facilitator: POST <Url>/verify, /settle; GET <Url>/supported
%%                    (e.g. https://x402.org/facilitator, Base Sepolia, no key). It
%%                    sees the payment (payer, payee, amount, asset), nothing else.
%%   {module, Mod}    Mod:verify(Kind, Proof, Req), Mod:settle(Kind, Proof, Req)
%%
%% COMMERCE_FACILITATOR_URL, when set, is {http, Url}, whatever the app env
%% says: the operator's explicit choice, so local-only mode (outbound_policy,
%% for prompts and documents) does not stop it. COMMERCE_NETWORKS (comma
%% separated) overrides `networks`; a network not on the test list is dropped.
-module(commerce_rails).
-export([networks/0, backend/0, backend/1, test_network/1, supported/0, upto_facilitator/1]).

-define(TEST_NETWORKS, [<<"eip155:84532">>,          %% Base Sepolia
                        <<"eip155:11155111">>,       %% Sepolia
                        <<"eip155:421614">>,         %% Arbitrum Sepolia
                        <<"eip155:42431">>,          %% Tempo testnet (Moderato)
                        <<"solana:EtWTRABZaYq6iMfeYKouRu166VU2xqa1">>,   %% Solana devnet
                        <<"averato:test-city">>]).   %% the Averato Ledger's test city (AVERa; commerce_avera)

-spec networks() -> [binary()].
networks() ->
    Asked = case os:getenv("COMMERCE_NETWORKS") of
        V when is_list(V), V =/= "" -> [list_to_binary(string:trim(N)) || N <- string:lexemes(V, ",")];
        _ ->
            case application:get_env(commerce, networks) of
                {ok, L} when is_list(L) -> [iolist_to_binary(N) || N <- L];
                _ -> [<<"eip155:84532">>]
            end
    end,
    {Test, Real} = lists:partition(fun test_network/1, Asked),
    Real =:= [] orelse warn_once(Real),
    Test.

-spec backend() -> local | {http, string()} | {module, module()}.
backend() ->
    case os:getenv("COMMERCE_FACILITATOR_URL") of
        U when is_list(U), U =/= "" -> {http, string:trim(U, trailing, "/")};
        _ ->
            case application:get_env(commerce, backend) of
                {ok, B} -> B;
                undefined -> local
            end
    end.

%% A network's backend: its own facilitator (the commerce `facilitators` map, #{Network => Url}),
%% else the node's. An Averato network is settled by the Averato gateway only: without its own
%% facilitator it has none, never the local ledger (which knows EVM transfers only).
-spec backend(binary()) -> local | {http, string()} | {module, module()} | none.
backend(Network) ->
    Own = case application:get_env(commerce, facilitators) of
        {ok, M} when is_map(M) -> maps:get(Network, M, undefined);
        _ -> undefined
    end,
    case {Own, commerce_avera:network(Network)} of
        {U, _} when is_binary(U); is_list(U) -> {http, string:trim(unicode:characters_to_list(U), trailing, "/")};
        {undefined, true} -> none;
        {undefined, false} -> backend()
    end.

%% A known test network (a real network is never one).
-spec test_network(binary()) -> boolean().
test_network(N) -> lists:member(N, ?TEST_NETWORKS).

%% What the facilitator settles: its /supported kinds, x402 v2 only, on the
%% networks allowed here. {error, local} without a facilitator.
-spec supported() -> {ok, [map()]} | {error, term()}.
supported() ->
    case backend() of
        {http, Url} ->
            case commerce_http:request(get, Url ++ "/supported", [], none, 15_000) of
                {ok, #{<<"kinds">> := Kinds}} ->
                    Nets = networks(),
                    {ok, [K || #{<<"x402Version">> := 2, <<"network">> := N} = K <- Kinds, lists:member(N, Nets)]};
                {ok, Other} -> {error, {unexpected, Other}};
                E -> E
            end;
        B -> {error, B}
    end.

%% The address that settles x402 "upto" payments on Network: the buyer's Permit2
%% witness names it, so no one else can settle it. The local ledger's own, or the
%% facilitator's (its /supported, asked once a node). error: upto not settled there.
-spec upto_facilitator(binary()) -> {ok, binary()} | error.
upto_facilitator(Network) ->
    case backend() of
        local -> {ok, commerce_ledger:facilitator_address()};
        {module, M} ->
            case erlang:function_exported(M, upto_facilitator, 1) of
                true -> M:upto_facilitator(Network);
                false -> error
            end;
        {http, Url} ->
            case persistent_term:get({?MODULE, upto, Url, Network}, undefined) of
                undefined ->
                    R = case supported() of
                        {ok, Kinds} ->
                            case [A || #{<<"scheme">> := <<"upto">>, <<"network">> := N, <<"extra">> := #{<<"facilitatorAddress">> := A}} <- Kinds,
                                       N =:= Network, is_binary(A)] of
                                [A | _] -> {ok, A};
                                [] -> error
                            end;
                        _ -> error
                    end,
                    %% a failure is asked again next time; an answer is kept
                    _ = R =/= error andalso persistent_term:put({?MODULE, upto, Url, Network}, R),
                    R;
                R -> R
            end
    end.

warn_once(Real) ->
    case persistent_term:get({?MODULE, warned}, false) of
        true -> ok;
        false ->
            persistent_term:put({?MODULE, warned}, true),
            logger:warning("[commerce] not test networks, so not used: ~p (test networks only for now)", [Real])
    end.
