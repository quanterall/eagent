%% commerce_eip712.erl — the EIP-712 digest of an EIP-3009
%% TransferWithAuthorization (x402's "exact" scheme on EVM, MPP's evm
%% "authorization" credential), and the typed data a wallet signs for it.
%% The digest is what the payer's wallet signed: commerce_secp256k1 recovers
%% the payer from it.
%%
%% Any typed data too (digest/1, signer/2: eth_signTypedData_v4's JSON, nested
%% structs included), and the two other messages signed here: a Permit2
%% witness transfer (x402's "upto" scheme: up to an amount, to one payee, for
%% one facilitator) and a payment channel's voucher (MPP's evm "session").
-module(commerce_eip712).
-export([transfer_digest/2, transfer_typed_data/2, verify_transfer/3]).
-export([digest/1, signer/2, upto_typed_data/3, voucher_typed_data/4]).

-define(PERMIT2, <<"0x000000000022D473030F116dDEE9F6B43aC78BA3">>).
-define(UPTO_PROXY, <<"0x4020A4f3b7b90ccA423B9fabCc0CE57C6C240002">>).

-define(DOMAIN_TYPE, <<"EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)">>).
-define(TRANSFER_TYPE, <<"TransferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,"
                         "uint256 validBefore,bytes32 nonce)">>).

%% Domain: #{name, version, chainId (integer), verifyingContract (the token)};
%% Auth: #{from, to, value, validAfter, validBefore, nonce} as x402 writes it
%% (strings for the numbers, 0x-hex for addresses and the nonce).
-spec transfer_digest(map(), map()) -> <<_:256>>.
transfer_digest(Domain, Auth) ->
    commerce_keccak:hash([<<16#19, 16#01>>, domain_separator(Domain), struct_hash(Auth)]).

%% The eth_signTypedData_v4 JSON a wallet (or eagent's external signer) signs.
-spec transfer_typed_data(map(), map()) -> map().
transfer_typed_data(#{name := N, version := V, chainId := C, verifyingContract := T}, Auth) ->
    #{<<"types">> => #{<<"EIP712Domain">> => [f(<<"name">>, <<"string">>), f(<<"version">>, <<"string">>),
                                              f(<<"chainId">>, <<"uint256">>), f(<<"verifyingContract">>, <<"address">>)],
                       <<"TransferWithAuthorization">> =>
                           [f(<<"from">>, <<"address">>), f(<<"to">>, <<"address">>), f(<<"value">>, <<"uint256">>),
                            f(<<"validAfter">>, <<"uint256">>), f(<<"validBefore">>, <<"uint256">>),
                            f(<<"nonce">>, <<"bytes32">>)]},
      <<"primaryType">> => <<"TransferWithAuthorization">>,
      <<"domain">> => #{<<"name">> => N, <<"version">> => V, <<"chainId">> => C, <<"verifyingContract">> => T},
      <<"message">> => maps:with([<<"from">>, <<"to">>, <<"value">>, <<"validAfter">>, <<"validBefore">>, <<"nonce">>],
                                 Auth)}.

%% ok when the signature recovers to the authorization's `from`.
-spec verify_transfer(map(), map(), binary()) -> ok | {error, term()}.
verify_transfer(Domain, #{<<"from">> := From} = Auth, SigHex) ->
    try
        Sig = hex(SigHex, 65),
        case commerce_secp256k1:recover_address(transfer_digest(Domain, Auth), Sig) of
            {ok, Addr} ->
                case commerce_secp256k1:address(From) of
                    Addr -> ok;
                    _ -> {error, signer_mismatch}
                end;
            {error, _} = E -> E
        end
    catch _:_ -> {error, bad_signature}
    end.

domain_separator(#{name := N, version := V, chainId := C, verifyingContract := T}) ->
    commerce_keccak:hash([commerce_keccak:hash(?DOMAIN_TYPE), commerce_keccak:hash(N), commerce_keccak:hash(V),
                          uint(C), address(T)]).

struct_hash(A) ->
    commerce_keccak:hash([commerce_keccak:hash(?TRANSFER_TYPE),
                          address(maps:get(<<"from">>, A)), address(maps:get(<<"to">>, A)),
                          uint(maps:get(<<"value">>, A)), uint(maps:get(<<"validAfter">>, A)),
                          uint(maps:get(<<"validBefore">>, A)), hex(maps:get(<<"nonce">>, A), 32)]).

f(Name, Type) -> #{<<"name">> => Name, <<"type">> => Type}.

uint(N) when is_integer(N), N >= 0 -> <<N:256>>;
uint(B) when is_binary(B) -> uint(binary_to_integer(B)).

address(A) -> <<0:96, (hex(A, 20))/binary>>.

hex(<<"0x", H/binary>>, Size) -> hex(H, Size);
hex(<<"0X", H/binary>>, Size) -> hex(H, Size);
hex(H, Size) when byte_size(H) =:= 2 * Size -> binary:decode_hex(H).

%% -- any typed data -------------------------------------------------------------------

%% The digest a wallet signs for eth_signTypedData_v4's JSON
%% (#{types, primaryType, domain, message}).
-spec digest(map()) -> <<_:256>>.
digest(#{<<"types">> := Types, <<"primaryType">> := P, <<"domain">> := D, <<"message">> := M}) ->
    commerce_keccak:hash([<<16#19, 16#01>>, hash_struct(<<"EIP712Domain">>, D, Types), hash_struct(P, M, Types)]).

%% Who signed typed data: {ok, Address} (lowercase 0x hex) or {error, Why}.
-spec signer(map(), binary()) -> {ok, binary()} | {error, term()}.
signer(TypedData, SigHex) ->
    try commerce_secp256k1:recover_address(digest(TypedData), hex(SigHex, 65))
    catch _:_ -> {error, bad_signature}
    end.

hash_struct(Type, Value, Types) ->
    commerce_keccak:hash([commerce_keccak:hash(encode_type(Type, Types)) |
                          [encode_value(T, maps:get(N, Value), Types) || #{<<"name">> := N, <<"type">> := T} <- maps:get(Type, Types)]]).

%% the type, then the structs it uses, in alphabetical order
encode_type(Type, Types) ->
    Deps = lists:usort(deps(Type, Types, [])) -- [Type],
    iolist_to_binary([one_type(T, Types) || T <- [Type | Deps]]).

one_type(T, Types) ->
    [T, "(", lists:join(",", [[Ty, " ", N] || #{<<"name">> := N, <<"type">> := Ty} <- maps:get(T, Types)]), ")"].

deps(T, Types, Seen) ->
    case lists:member(T, Seen) orelse not maps:is_key(T, Types) of
        true -> Seen;
        false -> lists:foldl(fun(#{<<"type">> := Ty}, Acc) -> deps(base(Ty), Types, Acc) end, [T | Seen], maps:get(T, Types))
    end.

base(Ty) -> hd(binary:split(Ty, <<"[">>)).

encode_value(<<"string">>, V, _) -> commerce_keccak:hash(V);
encode_value(<<"bytes">>, V, _) -> commerce_keccak:hash(binary:decode_hex(strip(V)));
encode_value(<<"address">>, V, _) -> address(V);
encode_value(<<"bool">>, V, _) -> uint(case V of true -> 1; false -> 0 end);
encode_value(<<"bytes32">>, V, _) -> hex(V, 32);
encode_value(<<"uint", _/binary>>, V, _) -> uint(V);
encode_value(T, V, Types) ->
    case binary:split(T, <<"[">>) of
        [Base, _] -> commerce_keccak:hash([encode_value(Base, X, Types) || X <- V]);
        [_] -> hash_struct(T, V, Types)
    end.

strip(<<"0x", H/binary>>) -> H;
strip(H) -> H.

%% -- x402 upto: a Permit2 witness transfer --------------------------------------------

%% Auth: x402's permit2Authorization (#{from, permitted #{token, amount}, spender,
%% nonce, deadline, witness #{to, facilitator, validAfter}}); signed against the
%% canonical Permit2 (opts permit2 otherwise).
-spec upto_typed_data(integer(), map(), map()) -> map().
upto_typed_data(ChainId, Auth, Opts) ->
    #{<<"types">> => #{<<"EIP712Domain">> => [f(<<"name">>, <<"string">>), f(<<"chainId">>, <<"uint256">>),
                                              f(<<"verifyingContract">>, <<"address">>)],
                       <<"PermitWitnessTransferFrom">> =>
                           [f(<<"permitted">>, <<"TokenPermissions">>), f(<<"spender">>, <<"address">>),
                            f(<<"nonce">>, <<"uint256">>), f(<<"deadline">>, <<"uint256">>), f(<<"witness">>, <<"Witness">>)],
                       <<"TokenPermissions">> => [f(<<"token">>, <<"address">>), f(<<"amount">>, <<"uint256">>)],
                       <<"Witness">> => [f(<<"to">>, <<"address">>), f(<<"facilitator">>, <<"address">>),
                                         f(<<"validAfter">>, <<"uint256">>)]},
      <<"primaryType">> => <<"PermitWitnessTransferFrom">>,
      <<"domain">> => #{<<"name">> => <<"Permit2">>, <<"chainId">> => ChainId,
                        <<"verifyingContract">> => maps:get(permit2, Opts, ?PERMIT2)},
      <<"message">> => maps:with([<<"permitted">>, <<"spender">>, <<"nonce">>, <<"deadline">>, <<"witness">>],
                                 maps:merge(#{<<"spender">> => ?UPTO_PROXY}, Auth))}.

%% -- MPP evm session: a channel's voucher ---------------------------------------------

-spec voucher_typed_data(integer(), binary(), binary(), binary() | integer()) -> map().
voucher_typed_data(ChainId, Escrow, ChannelId, Cumulative) ->
    #{<<"types">> => #{<<"EIP712Domain">> => [f(<<"name">>, <<"string">>), f(<<"version">>, <<"string">>),
                                              f(<<"chainId">>, <<"uint256">>), f(<<"verifyingContract">>, <<"address">>)],
                       <<"Voucher">> => [f(<<"channelId">>, <<"bytes32">>), f(<<"cumulativeAmount">>, <<"uint128">>)]},
      <<"primaryType">> => <<"Voucher">>,
      <<"domain">> => #{<<"name">> => <<"EVM Payment Channel">>, <<"version">> => <<"1">>, <<"chainId">> => ChainId,
                        <<"verifyingContract">> => Escrow},
      <<"message">> => #{<<"channelId">> => ChannelId,
                         <<"cumulativeAmount">> => case Cumulative of I when is_integer(I) -> integer_to_binary(I); B -> B end}}.
