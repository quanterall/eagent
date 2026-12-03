%% eagent_chain: an agent's own AVER account on the Averato Ledger (protocol
%% 2.3 §9.3): its chain key in the key process (eagent_keyd), the account's
%% opening, and the escrow steps, each signed only after two independent
%% checks: eagent's own decoding (eagent_aechain:check/4) against the step from
%% eagent's own records, then the key process's, which decodes and re-encodes
%% the call itself. The phone and the Ledger only carry what is signed.
-module(eagent_chain).

-export([account/1, open_account/1, sign_opening/2, sign_tx/3, pinned/0]).

-define(OPENING, <<"Averato Ledger: open an AVER account for an agent of ">>).

key(Instance) -> <<Instance/binary, "-chain">>.

%% account(Instance) -> {ok, <<"ak_…">>} | {error, _}: the agent's account, if made.
account(Instance) -> eagent_keyd:chain_pub(key(Instance)).

%% open_account(Instance) -> {ok, Account}: its chain key, made once.
open_account(Instance) ->
    case account(Instance) of
        {ok, A} -> {ok, A};
        _ -> eagent_keyd:chain_new(key(Instance))
    end.

%% sign_opening(Instance, Text) -> {ok, #{account, signature}}: the answer to
%% market.sign (purpose account). Only the Ledger's opening text.
sign_opening(Instance, <<Prefix:(byte_size(?OPENING))/binary, _/binary>> = Text) when Prefix =:= ?OPENING ->
    maybe
        {ok, A} ?= open_account(Instance),
        {ok, Sig} ?= eagent_keyd:chain_sign_text(key(Instance), Text),
        {ok, #{account => A, signature => Sig}}
    end;
sign_opening(_, _) -> {error, not_an_opening_text}.

%% sign_tx(Instance, Tx, Step) -> {ok, #{signature, sign_bytes}} | {error, Why}:
%% Step from eagent's own records of the deal (never the phone's frame), as
%% the key process takes it: #{<<"step">>, <<"ref">>, ...} with string numbers.
sign_tx(Instance, Tx, Step) ->
    maybe
        {ok, A} ?= account(Instance),
        {ok, Cfg} ?= pinned(),
        {ok, SB} ?= eagent_aechain:check(intent(Step), Tx, undefined, Cfg#{account => A}),
        {ok, #{sign_bytes := SBHex} = R} ?= eagent_keyd:chain_sign_tx(key(Instance), Tx, Step),
        %% both checks computed the same bytes, or nothing is used
        true ?= (binary:decode_hex(SBHex) =:= SB) orelse {error, checks_disagree},
        {ok, R}
    end.

intent(#{<<"step">> := S} = St) ->
    I = #{step => step(S), ref => maps:get(<<"ref">>, St)},
    maps:merge(I, maps:from_list(
        [{K, V} || {J, K} <- [{<<"seller_account">>, seller}, {<<"price">>, price}, {<<"fee">>, fee},
                              {<<"lock_ms">>, lock_ms}, {<<"amount">>, amount}],
                   V <- [maps:get(J, St, undefined)], V =/= undefined]
        ++ case St of
               #{<<"relay_account">> := null} -> [{relay, none}];
               #{<<"relay_account">> := R} -> [{relay, R}];
               _ -> []
           end
        ++ case St of #{<<"outcome">> := O} -> [{outcome, outcome(O)}]; _ -> [] end)).

%% The step's and the outcome's names, mapped explicitly: an atom made from a
%% binary need not exist yet in a running node (binary_to_existing_atom/1 is
%% badarg before the module that names it is loaded).
step(<<"open">>) -> open;
step(<<"pay">>) -> pay;
step(<<"approve">>) -> approve;
step(<<"dispute">>) -> dispute;
step(<<"settle">>) -> settle;
step(<<"cancel">>) -> cancel;
step(_) -> error(unknown_step).

outcome(<<"release">>) -> release;
outcome(<<"refund">>) -> refund;
outcome(_) -> error(unknown_outcome).

%% pinned() -> {ok, #{network_id, escrow, token}}: the same pins the key
%% process reads, <keys dir>/chain.json, written once by the operator from the
%% Ledger's deployment.
pinned() ->
    Dir = case application:get_env(agents, keyd_dir) of
              {ok, D} -> D;
              _ -> filename:join(os:getenv("AGENTS_DATA_DIR", "data"), "keys")
          end,
    case file:read_file(filename:join(Dir, "chain.json")) of
        {ok, B} ->
            #{<<"network_id">> := N, <<"market_escrow">> := E, <<"aver_token">> := T} = json:decode(B),
            {ok, #{network_id => N, escrow => E, token => T}};
        _ -> {error, no_pinned_contracts}
    end.
