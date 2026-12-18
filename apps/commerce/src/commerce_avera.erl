%% commerce_avera.erl — paying in AVERa, the Averato Agent Ring's currency on the Averato
%% Ledger (an æternity-based chain), over x402 with the Averato gateway as the facilitator
%% (their proposal of 17 December 2026; the test city only).
%%
%% The agent does not sign a chain transaction it cannot read. It signs an authorization:
%%   #{from, to, amount, asset, network, reference, validBefore, nonce}   (all strings)
%% the signing input is "averato-x402-v1:" followed by the authorization's JCS (RFC 8785),
%% as the Averato platform's contract builds it (AgentToken.transfer_with_authorization; its
%% answer of 17 December 2026, which settled the encoding: a `|`-joined line had been
%% proposed and was briefly used). Its SHA-256 is what is signed, with ed25519.
%% The contract's rules, applied here before anything is signed, so that its text and this
%% one are byte for byte the same: no field holds `"`, `\` or a control character (the only
%% characters JCS would escape); the reference at most 512 bytes (it may be empty); the nonce
%% 64 lowercase hex characters; the amount whole millionths, decimal, no leading zeros; the
%% expiry decimal unix seconds. The signer (eagent-signer) reads the amount, payee and network from it and
%% applies its limits before signing; the gateway checks it against the chain (the agent
%% registered, within its principal's ceiling) and settles the transfer.
%%
%% Accounts are æternity's: "ak_" and the base58check of the ed25519 public key.
-module(commerce_avera).
-export([network/1, authorization/3, signing_input/1, digest/1, sign/2, verify/3, account_id/1, public_key/1, fields/0,
         base58/1, unbase58/1]).

-define(DOMAIN, <<"averato-x402-v1:">>).
-define(FIELDS, [<<"from">>, <<"to">>, <<"amount">>, <<"asset">>, <<"network">>, <<"reference">>, <<"validBefore">>, <<"nonce">>]).

%% An Averato network: "averato:<chain>" (whether it is allowed is commerce_rails's).
-spec network(binary()) -> boolean().
network(<<"averato:", _/binary>>) -> true;
network(_) -> false.

%% The authorization for one x402 requirement, paid from Account; Reference names what is
%% bought (the resource), Now in seconds.
-spec authorization(map(), binary(), map()) -> map().
authorization(#{<<"network">> := N, <<"payTo">> := To, <<"amount">> := A, <<"asset">> := Asset,
                <<"maxTimeoutSeconds">> := MaxT}, Account, O) ->
    Now = maps:get(now, O, erlang:system_time(second)),
    #{<<"from">> => Account, <<"to">> => To, <<"amount">> => A, <<"asset">> => Asset, <<"network">> => N,
      <<"reference">> => case maps:get(reference, O, null) of null -> <<>>; R -> R end,
      <<"validBefore">> => integer_to_binary(Now + MaxT),
      <<"nonce">> => binary:encode_hex(maps:get(nonce, O, crypto:strong_rand_bytes(32)), lowercase)}.

%% The fields, in their order in the signing input.
-spec fields() -> [binary()].
fields() -> ?FIELDS.

%% {ok, Input} | {error, Why}: every field present and as the contract takes it; nothing else
-spec signing_input(map()) -> {ok, binary()} | {error, term()}.
signing_input(Auth) ->
    Bad = [F || F <- ?FIELDS, not field_ok(F, maps:get(F, Auth, undefined))],
    Extra = maps:keys(Auth) -- ?FIELDS,
    case {Bad, Extra} of
        {[], []} -> {ok, <<?DOMAIN/binary, (commerce_jcs:encode(Auth))/binary>>};
        {[_ | _], _} -> {error, {not_signable, Bad}};
        {[], _} -> {error, {unknown_fields, Extra}}
    end.

%% a field as the contract takes it: a string JCS would not escape, and its own form
field_ok(F, V) when is_binary(V) ->
    plain(V) andalso case F of
        <<"reference">> -> byte_size(V) =< 512;
        <<"nonce">> -> re:run(V, <<"^[0-9a-f]{64}$">>, [{capture, none}]) =:= match;
        <<"amount">> -> re:run(V, <<"^[1-9][0-9]*$">>, [{capture, none}]) =:= match;
        <<"validBefore">> -> re:run(V, <<"^[1-9][0-9]*$">>, [{capture, none}]) =:= match;
        _ -> V =/= <<>>
    end;
field_ok(_, _) -> false.

%% no character JCS escapes: `"`, `\`, or one below U+0020
plain(V) -> not lists:any(fun(C) -> C =:= $" orelse C =:= $\\ orelse C < 16#20 end, binary_to_list(V)).

-spec digest(map()) -> {ok, <<_:256>>} | {error, term()}.
digest(Auth) ->
    case signing_input(Auth) of
        {ok, In} -> {ok, crypto:hash(sha256, In)};
        E -> E
    end.

%% ed25519 over the digest with a 32-byte private seed: {ok, base64url} | {error, Why}
-spec sign(map(), <<_:256>>) -> {ok, binary()} | {error, term()}.
sign(Auth, Seed) ->
    case digest(Auth) of
        {ok, D} -> {ok, commerce_b64:url(crypto:sign(eddsa, none, D, [Seed, ed25519]))};
        E -> E
    end.

-spec verify(map(), binary(), <<_:256>>) -> boolean().
verify(Auth, Sig, Pub) ->
    try
        {ok, D} = digest(Auth),
        crypto:verify(eddsa, none, D, commerce_b64:unurl(Sig), [Pub, ed25519])
    catch _:_ -> false
    end.

-spec public_key(<<_:256>>) -> <<_:256>>.
public_key(Seed) ->
    {Pub, _} = crypto:generate_key(eddsa, ed25519, Seed),
    Pub.

%% "ak_" ++ base58check(Pub): the 4 check bytes are the start of SHA-256(SHA-256(Pub))
-spec account_id(<<_:256>>) -> binary().
account_id(Pub) ->
    <<Check:4/binary, _/binary>> = crypto:hash(sha256, crypto:hash(sha256, Pub)),
    <<"ak_", (base58(<<Pub/binary, Check/binary>>))/binary>>.

-define(ALPHABET, <<"123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz">>).

-spec base58(binary()) -> binary().
base58(Bin) ->
    Zeros = length(lists:takewhile(fun(B) -> B =:= 0 end, binary_to_list(Bin))),
    N = binary:decode_unsigned(Bin),
    iolist_to_binary([lists:duplicate(Zeros, $1), b58(N, [])]).

b58(0, Acc) -> Acc;
b58(N, Acc) -> b58(N div 58, [binary:at(?ALPHABET, N rem 58) | Acc]).

-spec unbase58(binary()) -> binary().
unbase58(Text) ->
    Zeros = length(lists:takewhile(fun(C) -> C =:= $1 end, binary_to_list(Text))),
    N = lists:foldl(fun(C, Acc) -> {I, 1} = binary:match(?ALPHABET, <<C>>), Acc * 58 + I end, 0, binary_to_list(Text)),
    Body = case N of 0 -> <<>>; _ -> binary:encode_unsigned(N) end,
    <<(binary:copy(<<0>>, Zeros))/binary, Body/binary>>.
