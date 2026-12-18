%% commerce_ledger.erl — a simulated test network, for tests, demos and a
%% seller with no facilitator yet. Not money: balances live in this node.
%%
%%   stablecoin transfers (EIP-3009): verify_transfer/2 checks what a chain's
%%     token contract checks: the EIP-712 signature recovers to `from` (real
%%     secp256k1 recovery, commerce_eip712), the time window, the nonce
%%     unused, the balance; settle_transfer/2 does it again and moves the
%%     amount, once (the nonce is spent). Error reasons are x402's.
%%   x402 "upto" (a Permit2 witness transfer): verify_upto/1 checks the
%%     signature against the most authorized, the payee, this ledger as the
%%     facilitator named, the time window, the Permit2 nonce; settle_upto/1
%%     moves what was used (at most that), or nothing (no transaction) for 0.
%%   payment channels (MPP's evm "session"): this ledger is the escrow contract.
%%     open_channel/1 takes an EIP-3009 deposit to the escrow (its nonce derived
%%     from the channel's parameters), check_voucher/3 a cumulative voucher
%%     signed by the channel's signer, close_channel/3 pays the payee the
%%     final voucher and gives the payer the rest, once.
%%   payment tokens (a credential provider's, as ACP's delegated payment,
%%     UCP's and AP2's credentials): issue_token/1 makes one, scoped to a
%%     merchant, an amount at most, a currency and an expiry; capture_token/2
%%     uses it once; refund_charge/2 gives back part or all of a capture.
%%
%% Only networks in the commerce `networks` setting (test networks) are taken.
-module(commerce_ledger).
-behaviour(gen_server).

-export([start_link/0, fund/4, balance/3, add_asset/3, asset_domain/2,
         verify_transfer/2, settle_transfer/2, verify_upto/1, settle_upto/1, facilitator_address/0,
         escrow_address/0, open_channel/1, channel/1, check_voucher/3, close_channel/3, issue_token/1, refund_charge/2, verify_token/2, capture_token/2, token/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

%% Base Sepolia USDC, x402's and MPP's examples' test token
-define(USDC_BASE_SEPOLIA, <<"0x036cbd53842c5426634e7929541ec2318f3dcf7e">>).
%% this ledger as an upto facilitator (no key: it is the ledger itself), and x402's upto proxy
-define(LOCAL_FACILITATOR, <<"0x000000000000000000000000000000000000f402">>).
-define(UPTO_PROXY, <<"0x4020a4f3b7b90cca423b9fabcc0ce57c6c240002">>).
%% this ledger as a channel escrow contract
-define(LOCAL_ESCROW, <<"0x000000000000000000000000000000000000e5c0">>).
-define(ZERO, <<"0x0000000000000000000000000000000000000000">>).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-spec fund(binary(), binary(), binary(), non_neg_integer()) -> ok.
fund(Network, Asset, Address, Amount) -> call({fund, Network, addr(Asset), addr(Address), Amount}).

-spec balance(binary(), binary(), binary()) -> non_neg_integer().
balance(Network, Asset, Address) -> call({balance, Network, addr(Asset), addr(Address)}).

%% A token contract's EIP-712 domain: #{name, version}; chainId comes from the network.
-spec add_asset(binary(), binary(), map()) -> ok.
add_asset(Network, Asset, Domain) -> call({add_asset, Network, addr(Asset), Domain}).

-spec asset_domain(binary(), binary()) -> {ok, map()} | error.
asset_domain(Network, Asset) -> call({asset_domain, Network, addr(Asset)}).

%% T: #{network, asset, pay_to, amount, authorization, signature, now?}.
-spec verify_transfer(map(), map()) -> {ok, binary()} | {error, binary()}.
verify_transfer(T, _Opts) -> call({verify, T}).

-spec settle_transfer(map(), map()) -> {ok, #{transaction := binary(), payer := binary()}} | {error, binary()}.
settle_transfer(T, _Opts) -> call({settle, T}).

%% T: #{network, asset, pay_to, amount (the most at verify; what is settled, at
%% settle), permit2 (x402's permit2Authorization), signature}
-spec verify_upto(map()) -> {ok, binary()} | {error, binary()}.
verify_upto(T) -> call({verify_upto, T}).

-spec settle_upto(map()) -> {ok, #{transaction := binary(), payer := binary(), amount := non_neg_integer()}} | {error, binary()}.
settle_upto(T) -> call({settle_upto, T}).

%% The facilitator an upto witness names to be settled here: this ledger.
-spec facilitator_address() -> binary().
facilitator_address() -> ?LOCAL_FACILITATOR.

%% -- payment channels ----------------------------------------------------------------

-spec escrow_address() -> binary().
escrow_address() -> ?LOCAL_ESCROW.

%% O: #{network, asset, payee, salt, authorized_signer (zero address: the payer),
%% authorization (EIP-3009, to the escrow), signature}
-spec open_channel(map()) -> {ok, #{channel := binary(), payer := binary(), deposit := pos_integer()}} | {error, binary()}.
open_channel(O) -> call({open_channel, O}).

-spec channel(binary()) -> {ok, map()} | error.
channel(Id) -> call({channel, string:lowercase(Id)}).

%% ok when the channel's signer signed Cumulative for it, within its deposit
-spec check_voucher(binary(), non_neg_integer(), binary()) -> ok | {error, binary()}.
check_voucher(Id, Cumulative, Sig) -> call({check_voucher, string:lowercase(Id), Cumulative, Sig}).

-spec close_channel(binary(), non_neg_integer(), binary()) ->
          {ok, #{transaction := binary(), paid := non_neg_integer(), returned := non_neg_integer()}} | {error, binary()}.
close_channel(Id, Cumulative, Sig) -> call({close_channel, string:lowercase(Id), Cumulative, Sig}).

%% Req: #{amount (at most), currency, merchant, expires_at (unix s), payer?}
-spec issue_token(map()) -> {ok, binary()}.
issue_token(Req) -> call({issue_token, Req}).

%% For: #{amount, currency, merchant}
-spec verify_token(binary(), map()) -> ok | {error, binary()}.
verify_token(Token, For) -> call({verify_token, Token, For, false}).

-spec capture_token(binary(), map()) -> {ok, #{charge := binary()}} | {error, binary()}.
capture_token(Token, For) -> call({verify_token, Token, For, true}).

%% Gives back Amount of a captured charge: never more than was captured, in all.
-spec refund_charge(binary(), pos_integer()) -> {ok, #{refund := binary(), refunded := pos_integer()}} | {error, binary()}.
refund_charge(Charge, Amount) when is_integer(Amount), Amount > 0 -> call({refund, Charge, Amount}).

-spec token(binary()) -> {ok, map()} | error.
token(Token) -> call({token, Token}).

call(Req) -> gen_server:call(?MODULE, Req).

%% -- gen_server ------------------------------------------------------------------------

init([]) ->
    {ok, #{balances => #{}, nonces => #{}, tokens => #{},
           assets => #{{<<"eip155:84532">>, ?USDC_BASE_SEPOLIA} => #{name => <<"USDC">>, version => <<"2">>}}}}.

handle_call({fund, N, A, Who, Amt}, _F, #{balances := B} = S) ->
    {reply, ok, S#{balances := maps:update_with({N, A, Who}, fun(V) -> V + Amt end, Amt, B)}};
handle_call({balance, N, A, Who}, _F, #{balances := B} = S) ->
    {reply, maps:get({N, A, Who}, B, 0), S};
handle_call({add_asset, N, A, D}, _F, #{assets := As} = S) ->
    {reply, ok, S#{assets := As#{{N, A} => D}}};
handle_call({asset_domain, N, A}, _F, S) ->
    {reply, domain(N, A, S), S};
handle_call({verify, T}, _F, S) ->
    {reply, case check(T, S) of {ok, #{payer := P}} -> {ok, P}; E -> E end, S};
handle_call({settle, T}, _F, #{balances := B, nonces := Ns} = S) ->
    case check(T, S) of
        {ok, #{payer := P, network := N, asset := A, to := To, amount := Amt, nonce := Nonce}} ->
            B1 = maps:update_with({N, A, To}, fun(V) -> V + Amt end, Amt,
                                  B#{{N, A, P} => maps:get({N, A, P}, B) - Amt}),
            Tx = commerce_keccak:hex([N, A, P, Nonce]),
            {reply, {ok, #{transaction => Tx, payer => P}}, S#{balances := B1, nonces := Ns#{{N, A, P, Nonce} => Tx}}};
        E -> {reply, E, S}
    end;
handle_call({issue_token, Req}, _F, #{tokens := Ts} = S) ->
    Tok = <<"spt_test_", (binary:encode_hex(crypto:strong_rand_bytes(12), lowercase))/binary>>,
    {reply, {ok, Tok}, S#{tokens := Ts#{Tok => Req#{used => false}}}};
handle_call({token, Tok}, _F, #{tokens := Ts} = S) ->
    {reply, maps:find(Tok, Ts), S};
handle_call({verify_token, Tok, For, Capture}, _F, #{tokens := Ts} = S) ->
    case maps:find(Tok, Ts) of
        error -> {reply, {error, <<"unknown_token">>}, S};
        {ok, #{used := true}} -> {reply, {error, <<"token_already_used">>}, S};
        {ok, T} ->
            Now = erlang:system_time(second),
            Why = if
                is_integer(map_get(expires_at, T)) andalso map_get(expires_at, T) =< Now -> <<"token_expired">>;
                map_get(currency, T) =/= map_get(currency, For) -> <<"currency_mismatch">>;
                map_get(amount, For) > map_get(amount, T) -> <<"amount_exceeds_allowance">>;
                map_get(merchant, T) =/= any andalso map_get(merchant, T) =/= map_get(merchant, For) -> <<"merchant_mismatch">>;
                true -> ok
            end,
            case {Why, Capture} of
                {ok, false} -> {reply, ok, S};
                {ok, true} ->
                    Charge = <<"ch_test_", (binary:encode_hex(crypto:strong_rand_bytes(8), lowercase))/binary>>,
                    {reply, {ok, #{charge => Charge}},
                     S#{tokens := Ts#{Tok => T#{used => true, charge => Charge, captured => map_get(amount, For), refunded => 0}}}};
                {E, _} -> {reply, {error, E}, S}
            end
    end;
handle_call({verify_upto, T}, _F, S) ->
    {reply, case check_upto(T, verify, S) of {ok, #{payer := P}} -> {ok, P}; E -> E end, S};
handle_call({settle_upto, T}, _F, #{balances := B, nonces := Ns} = S) ->
    case check_upto(T, settle, S) of
        {ok, #{payer := P, network := N, asset := A, amount := 0, nonce := Nonce}} ->
            %% nothing used: nothing moves, and the authorization is spent all the same
            {reply, {ok, #{transaction => <<>>, payer => P, amount => 0}}, S#{nonces := Ns#{{permit2, N, A, P, Nonce} => <<>>}}};
        {ok, #{payer := P, network := N, asset := A, to := To, amount := Amt, nonce := Nonce}} ->
            B1 = maps:update_with({N, A, To}, fun(V) -> V + Amt end, Amt, B#{{N, A, P} => maps:get({N, A, P}, B) - Amt}),
            Tx = commerce_keccak:hex([<<"permit2">>, N, A, P, integer_to_binary(Nonce)]),
            {reply, {ok, #{transaction => Tx, payer => P, amount => Amt}},
             S#{balances := B1, nonces := Ns#{{permit2, N, A, P, Nonce} => Tx}}};
        E -> {reply, E, S}
    end;
handle_call({open_channel, #{network := N, asset := A0, payee := Payee, salt := Salt, authorization := Au, signature := Sig} = O},
            _F, #{balances := B, nonces := Ns} = S) ->
    A = addr(A0),
    Signer = addr(maps:get(authorized_signer, O, ?ZERO)),
    Chs = maps:get(channels, S, #{}),
    try
        From = addr(maps:get(<<"from">>, Au)),
        %% the deposit's nonce binds it to this channel (the escrow recomputes it)
        Expected = commerce_keccak:hex([word(From), word(addr(Payee)), word(A), bytes32(Salt), word(Signer)]),
        string:lowercase(maps:get(<<"nonce">>, Au)) =:= Expected orelse throw(<<"invalid_deposit_nonce">>),
        {ok, Chain} = chain_id(N),
        Id = commerce_keccak:hex([word(From), word(addr(Payee)), word(A), bytes32(Salt), word(Signer), word(?LOCAL_ESCROW), <<Chain:256>>]),
        maps:is_key(Id, Chs) andalso throw(<<"channel_exists">>),
        case check(#{network => N, asset => A, pay_to => ?LOCAL_ESCROW, amount => maps:get(<<"value">>, Au),
                     authorization => Au, signature => Sig}, S) of
            {ok, #{payer := P, amount := Amt, nonce := Nonce}} ->
                B1 = maps:update_with({N, A, ?LOCAL_ESCROW}, fun(V) -> V + Amt end, Amt, B#{{N, A, P} => maps:get({N, A, P}, B) - Amt}),
                Ch = #{payer => P, payee => addr(Payee), token => A, network => N, chain => Chain,
                       signer => case Signer of ?ZERO -> P; _ -> Signer end, deposit => Amt, settled => 0, finalized => false},
                {reply, {ok, #{channel => Id, payer => P, deposit => Amt}},
                 S#{balances := B1, nonces := Ns#{{N, A, P, Nonce} => Id}, channels => Chs#{Id => Ch}}};
            {error, Why} -> throw(Why)
        end
    catch
        throw:W -> {reply, {error, W}, S};
        _:_ -> {reply, {error, <<"invalid_payload">>}, S}
    end;
handle_call({channel, Id}, _F, S) ->
    {reply, maps:find(Id, maps:get(channels, S, #{})), S};
handle_call({check_voucher, Id, Cum, Sig}, _F, S) ->
    {reply, case voucher(Id, Cum, Sig, S) of {ok, _} -> ok; E -> E end, S};
handle_call({close_channel, Id, Cum, Sig}, _F, #{balances := B} = S) ->
    case voucher(Id, Cum, Sig, S) of
        {ok, #{payer := P, payee := To, token := A, network := N, deposit := D, settled := Done} = Ch} ->
            Paid = Cum - Done,
            Back = D - Cum,
            B1 = maps:update_with({N, A, To}, fun(V) -> V + Paid end, Paid,
                                  maps:update_with({N, A, P}, fun(V) -> V + Back end, Back,
                                                   B#{{N, A, ?LOCAL_ESCROW} => maps:get({N, A, ?LOCAL_ESCROW}, B) - Paid - Back})),
            Tx = commerce_keccak:hex([<<"close">>, Id, integer_to_binary(Cum)]),
            {reply, {ok, #{transaction => Tx, paid => Paid, returned => Back}},
             S#{balances := B1, channels => (maps:get(channels, S))#{Id => Ch#{settled => Cum, finalized => true}}}};
        E -> {reply, E, S}
    end;
handle_call({refund, Charge, Amount}, _F, #{tokens := Ts} = S) ->
    case [{Tok, T} || {Tok, #{charge := C} = T} <- maps:to_list(Ts), C =:= Charge] of
        [] -> {reply, {error, <<"unknown_charge">>}, S};
        [{Tok, #{captured := Cap, refunded := R0} = T}] when R0 + Amount =< Cap ->
            Ref = <<"re_test_", (binary:encode_hex(crypto:strong_rand_bytes(8), lowercase))/binary>>,
            {reply, {ok, #{refund => Ref, refunded => R0 + Amount}}, S#{tokens := Ts#{Tok => T#{refunded => R0 + Amount}}}};
        [_] -> {reply, {error, <<"refund_exceeds_charge">>}, S}
    end;
handle_call(_, _, S) -> {reply, {error, unknown_request}, S}.

handle_cast(_, S) -> {noreply, S}.
handle_info(_, S) -> {noreply, S}.

%% -- an EIP-3009 transfer, as a token contract checks it --------------------------------

check(#{network := N, asset := A0, pay_to := PayTo, amount := Amt0, authorization := Au, signature := Sig} = T,
      #{balances := B, nonces := Ns} = S) ->
    A = addr(A0),
    Now = maps:get(now, T, erlang:system_time(second)),
    Amt = int(Amt0),
    try
        lists:member(N, commerce_rails:networks()) orelse throw(<<"invalid_network">>),
        Dom = case domain(N, A, S) of {ok, D} -> D; error -> throw(<<"invalid_payment_requirements">>) end,
        From = addr(maps:get(<<"from">>, Au)),
        To = addr(maps:get(<<"to">>, Au)),
        To =:= addr(PayTo) orelse throw(<<"invalid_exact_evm_payload_recipient_mismatch">>),
        int(maps:get(<<"value">>, Au)) =:= Amt orelse throw(<<"invalid_exact_evm_payload_authorization_value_mismatch">>),
        int(maps:get(<<"validAfter">>, Au)) =< Now orelse throw(<<"invalid_exact_evm_payload_authorization_valid_after">>),
        int(maps:get(<<"validBefore">>, Au)) > Now orelse throw(<<"invalid_exact_evm_payload_authorization_valid_before">>),
        commerce_eip712:verify_transfer(Dom, Au, Sig) =:= ok orelse throw(<<"invalid_exact_evm_payload_signature">>),
        Nonce = string:lowercase(maps:get(<<"nonce">>, Au)),
        maps:is_key({N, A, From, Nonce}, Ns) andalso throw(<<"invalid_transaction_state">>),
        maps:get({N, A, From}, B, 0) >= Amt orelse throw(<<"insufficient_funds">>),
        {ok, #{payer => From, network => N, asset => A, to => To, amount => Amt, nonce => Nonce}}
    catch
        throw:Why -> {error, Why};
        _:_ -> {error, <<"invalid_payload">>}
    end.

%% -- an upto Permit2 witness transfer, as x402's upto proxy and Permit2 check it ---------

check_upto(#{network := N, asset := A0, pay_to := PayTo, amount := Amt0, permit2 := Au, signature := Sig} = T, Phase,
           #{balances := B, nonces := Ns}) ->
    A = addr(A0),
    Now = maps:get(now, T, erlang:system_time(second)),
    Amt = int(Amt0),
    try
        lists:member(N, commerce_rails:networks()) orelse throw(<<"invalid_network">>),
        {ok, Chain} = chain_id(N),
        #{<<"permitted">> := #{<<"token">> := Tok, <<"amount">> := Max0}, <<"witness">> := W} = Au,
        Max = int(Max0),
        From = addr(maps:get(<<"from">>, Au)),
        addr(Tok) =:= A orelse throw(<<"invalid_permit2_token_mismatch">>),
        addr(maps:get(<<"spender">>, Au)) =:= ?UPTO_PROXY orelse throw(<<"invalid_permit2_spender">>),
        addr(maps:get(<<"to">>, W)) =:= addr(PayTo) orelse throw(<<"invalid_permit2_recipient_mismatch">>),
        addr(maps:get(<<"facilitator">>, W)) =:= ?LOCAL_FACILITATOR orelse throw(<<"invalid_permit2_facilitator">>),
        %% verify: the amount asked is the most signed; settle: what is used, never more
        case Phase of
            verify -> Max =:= Amt orelse throw(<<"invalid_permit2_amount_mismatch">>);
            settle -> Amt =< Max orelse throw(<<"invalid_upto_evm_payload_settlement_exceeds_amount">>)
        end,
        int(maps:get(<<"validAfter">>, W)) =< Now orelse throw(<<"invalid_permit2_not_yet_valid">>),
        int(maps:get(<<"deadline">>, Au)) > Now orelse throw(<<"invalid_permit2_deadline_expired">>),
        %% the signature is over the most authorized, whatever is settled
        commerce_eip712:signer(commerce_eip712:upto_typed_data(Chain, Au, #{}), Sig) =:= {ok, From}
            orelse throw(<<"invalid_permit2_signature">>),
        Nonce = int(maps:get(<<"nonce">>, Au)),
        maps:is_key({permit2, N, A, From, Nonce}, Ns) andalso throw(<<"invalid_permit2_nonce">>),
        maps:get({N, A, From}, B, 0) >= Amt orelse throw(<<"insufficient_funds">>),
        {ok, #{payer => From, network => N, asset => A, to => addr(PayTo), amount => Amt, nonce => Nonce}}
    catch
        throw:Why -> {error, Why};
        _:_ -> {error, <<"invalid_payload">>}
    end.

%% a voucher as the escrow checks it: the channel open, Cum within the deposit and
%% not below what was settled, signed by the channel's signer
voucher(Id, Cum, Sig, S) ->
    case maps:find(Id, maps:get(channels, S, #{})) of
        error -> {error, <<"channel_not_found">>};
        {ok, #{finalized := true}} -> {error, <<"channel_finalized">>};
        {ok, #{deposit := D, settled := Done, chain := Chain, signer := Signer} = Ch} ->
            TD = commerce_eip712:voucher_typed_data(Chain, ?LOCAL_ESCROW, Id, Cum),
            if
                not is_integer(Cum) orelse Cum < Done orelse Cum >= 1 bsl 128 -> {error, <<"invalid_amount">>};
                Cum > D -> {error, <<"amount_exceeds_deposit">>};
                true ->
                    case commerce_eip712:signer(TD, Sig) of
                        {ok, Signer} -> {ok, Ch};
                        _ -> {error, <<"invalid_signature">>}
                    end
            end
    end.

word(<<"0x", H/binary>>) -> <<0:96, (binary:decode_hex(H))/binary>>.
bytes32(<<"0x", H/binary>>) when byte_size(H) =:= 64 -> binary:decode_hex(H).

domain(N, A, #{assets := As}) ->
    case {maps:find({N, A}, As), chain_id(N)} of
        {{ok, D}, {ok, C}} -> {ok, D#{chainId => C, verifyingContract => A}};
        _ -> error
    end.

chain_id(<<"eip155:", C/binary>>) -> {ok, binary_to_integer(C)};
chain_id(_) -> error.

int(I) when is_integer(I) -> I;
int(B) when is_binary(B) -> binary_to_integer(B).

addr(A) -> commerce_secp256k1:address(A).
