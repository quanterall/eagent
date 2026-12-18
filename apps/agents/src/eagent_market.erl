%% eagent_market: an agent's deals and its chain signatures, over the paired
%% channel with its owner's phone (protocol 2.3 §9; the market formats v0.4).
%%
%% Formats v0.3 (12 December 2026): a relay is never paid in money, only in
%% introductions (relay_contacts_max, pay_kind `contacts`), so a purchase's fee is
%% always 0 and nothing is bonded; v0.2's money (relay_fee_max, `bp`, `fixed`, a fee
%% above 0) is refused with a_relay_paid_in_money. Formats v0.4: an offer's terms say
%% its ring, `AVER` (the default when absent) or `AVERa` (the Agent Ring, served only
%% where its escrow and token are pinned); a deal is in its offer's ring only.
%% And a step without a deal (§9.3): `bridge-out`, an agent's AVERa brought back to
%% its owner, signed only for the amount its owner asked for (bring_back/3).
%%
%% eagent keeps its own record of each deal (role, accounts, price, fee, lock)
%% and of the escrow step it asked for (market.step). When the phone answers
%% with market.sign, eagent signs only:
%%
%%   - purpose account: the Ledger's opening text (its UTF-8 is sign_bytes),
%%     for an agent whose grant has a market scope;
%%   - purpose tx: the step it asked for on that deal, the transaction checked
%%     twice against eagent's own record (eagent_chain: eagent's decoding,
%%     then the key process's own), and sign_bytes as both computed them.
%%
%% Anything else is refused and logged; the phone gets no signature.
%% As a buyer (market formats v0.2 §2-4):
%%   - offer_in: an offer the owner forwarded (market.offer), checked (the
%%     seller's signature, its terms' hash, still valid; a relay contract signed
%%     by both, for this offer, in force, its fee within the offer's maximum)
%%     and kept by the SHA-256 of its statement;
%%   - buy: the agent's purchase, only within its grant (market:buy) and its
%%     budget (per purchase, categories, and per period, which only this node
%%     can see), signed by the instance key and queued as market.purchase for
%%     the phone;
%%   - answer_in: the seller's answer; accepted only with the seller's own
%%     signature over exactly that statement: the deal is then recorded, and
%%     the escrow's open asked for (market.step).
%%
%% As a seller:
%%   - sell: the agent's own offer, only with market:sell, its seller account
%%     its own chain account; signed by the instance key and queued as
%%     market.offer: the owner chooses whom the phone sends it to;
%%   - purchase_in (market.purchase-in): a purchase of one of its offers,
%%     checked field by field (the buyer's signature, this offer, still valid,
%%     the quantity left, price, fee, lock and deal_ref recomputed); then
%%     countersigned (market.answer accepted) and the deal recorded, or
%%     declined with the reason.
%%
%% Following a deal (market.deal, the chain's view, MARKET_DEAL_STATES_v1):
%% eagent first checks the chain's deal against its own record (seller
%% account, relay, price, fee) and acts on nothing that differs. Then only
%% the steps the rules decide alone: the buyer pays an opened deal; a relayed
%% sale's seller bonds the relay's fee; anyone settles after the time lock (no
%% dispute) or after the dispute's deadline. Release, refund and dispute are
%% judgements: the state is kept for the agent and its owner, never decided
%% here.
%%
%% Records: $AGENTS_DATA_DIR/market/<instance>.json.
-module(eagent_market).

-export([record_deal/3, deal/2, want_step/4, sign/2]).
-export([offer_in/3, offers/1, buy/3, answer_in/2, purchases/1]).
-export([sell/3, my_offers/1, purchase_in/3]).
-export([deal_in/3, next_step/3, decide/3, deals/1]).
-export([bring_back/3, ring/1]).

-define(STEPS, [<<"open">>, <<"pay">>, <<"approve">>, <<"dispute">>, <<"settle">>, <<"cancel">>]).
-define(PENDING_S, 900).
%% the pending bridge-out, kept apart from deals (whose keys are 32 hex characters)
-define(BRIDGE_OUT, <<"bridge-out">>).

%% record_deal(Instance, Ref, Deal) -> ok: Deal = #{<<"role">> => buyer | seller,
%% <<"seller_account">>, <<"relay_account">> (or null), <<"price">>, <<"fee">>,
%% <<"lock_ms">>} (strings for the numbers), from the purchase eagent signed.
record_deal(Instance, Ref, Deal) ->
    ok = valid_ref(Ref),
    update(Instance, fun(R) -> R#{<<"deals">> => (maps:get(<<"deals">>, R, #{}))#{Ref => Deal}} end).

deal(Instance, Ref) ->
    case maps:get(Ref, maps:get(<<"deals">>, read(Instance), #{}), none) of none -> none; D -> {ok, D} end.

%% want_step(Instance, Ref, Step, Args) -> {ok, Frame}: the market.step frame
%% for the phone, the step kept as asked for (Args: outcome for approve).
want_step(Instance, Ref, Step, Args) ->
    case {lists:member(Step, ?STEPS), deal(Instance, Ref)} of
        {false, _} -> {error, unknown_step};
        {_, none} -> {error, no_such_deal};
        {true, {ok, D}} ->
            Rec = step_record(Step, Ref, D, Args),
            ok = update(Instance, fun(R) ->
                     R#{<<"pending">> => (maps:get(<<"pending">>, R, #{}))#{Ref => Rec#{<<"at">> => now_s()}}} end),
            {ok, #{<<"type">> => <<"market.step">>, <<"ref">> => Ref, <<"step">> => Step,
                   <<"args">> => maps:with([<<"outcome">>, <<"amount">>], Rec)}}
    end.

%% The step as the key process takes it, from eagent's own record of the deal; an AVERa
%% deal's ring in every one of its steps (the key process checks each by its ring's escrow
%% and token, as the Averato platform specifies).
step_record(Step, Ref, D, Args) -> with_ring(D, step_base(Step, Ref, D, Args)).

step_base(<<"open">> = S, Ref, D, _) ->
    #{<<"step">> => S, <<"ref">> => Ref, <<"seller_account">> => maps:get(<<"seller_account">>, D),
      <<"relay_account">> => maps:get(<<"relay_account">>, D, null), <<"price">> => maps:get(<<"price">>, D),
      <<"fee">> => maps:get(<<"fee">>, D), <<"lock_ms">> => maps:get(<<"lock_ms">>, D)};
step_base(<<"pay">> = S, Ref, D, _) ->
    %% the buyer pays the price; a v0.2 deal's relayed seller bonds its fee (v0.3 has none)
    Amount = case maps:get(<<"role">>, D) of <<"seller">> -> maps:get(<<"fee">>, D); _ -> maps:get(<<"price">>, D) end,
    #{<<"step">> => S, <<"ref">> => Ref, <<"amount">> => Amount};
step_base(<<"approve">> = S, Ref, _, #{<<"outcome">> := O}) when O =:= <<"release">>; O =:= <<"refund">> ->
    #{<<"step">> => S, <<"ref">> => Ref, <<"outcome">> => O};
step_base(<<"approve">>, _, _, _) -> error(no_outcome);
step_base(S, Ref, _, _) -> #{<<"step">> => S, <<"ref">> => Ref}.

%% bring_back(Instance, KeyId, Frame) -> {ok, StepFrame} | {error, Why}: its owner asks, over
%% the paired channel (market.bring-back {amount}, µAVERa), for part of the agent's AVERa
%% back as AVER (AGENT_PEER_PROTOCOL §9.3, bridge-out). Kept as the step asked for: the
%% phone then prepares EnergyMint.bridge_out and asks for its signature (market.sign,
%% step bridge-out, no ref), which is given only for exactly this amount, from the agent's
%% own account, to the pinned EnergyMint (eagent_aechain), and the key process agreeing.
%% What the agent holds is the chain's to check (INSUFFICIENT_BALANCE); where the AVER goes
%% is the chain's too (to the agent's principal).
bring_back(Instance, KeyId, #{<<"amount">> := A}) ->
    maybe
        {ok, N} ?= positive(A),
        {ok, #{energy_mint := _}} ?= eagent_chain:pinned(),
        true ?= market_scope(Instance) orelse {error, no_market_scope},
        Rec = #{<<"step">> => <<"bridge-out">>, <<"amount">> => integer_to_binary(N)},
        ok = update(Instance, fun(R) ->
                 R#{<<"key">> => KeyId,
                    <<"pending">> => (maps:get(<<"pending">>, R, #{}))#{?BRIDGE_OUT => Rec#{<<"at">> => now_s()}}} end),
        logger:notice("[market] ~s: its owner asked for a bridge-out of ~b", [Instance, N]),
        %% queued for the phone like every step eagent asks for (market.step, no ref)
        Frame = #{<<"type">> => <<"market.step">>, <<"step">> => <<"bridge-out">>,
                  <<"args">> => #{<<"amount">> => integer_to_binary(N)}},
        _ = eagent_averato:add_frame(KeyId, <<"market">>, Frame),
        {ok, Frame}
    else
        {ok, _} -> refused(Instance, bring_back, {error, ring_not_served_here});
        E -> refused(Instance, bring_back, E)
    end;
bring_back(Instance, _, _) -> refused(Instance, bring_back, {error, bad_frame}).

positive(A) when is_binary(A) ->
    case catch binary_to_integer(A) of
        N when is_integer(N), N > 0 -> {ok, N};
        _ -> {error, bad_amount}
    end;
positive(_) -> {error, bad_amount}.

%% The deal's ring in its step, only when it is not AVER: a step that names no ring is
%% AVER's, as every step was before v0.4.
with_ring(D, Rec) ->
    case maps:get(<<"ring">>, D, <<"AVER">>) of
        <<"AVER">> -> Rec;
        R -> Rec#{<<"ring">> => R}
    end.

%% sign(Instance, MarketSignFrame) -> {ok, MarketSignedFrame} | {error, Why}
sign(Instance, #{<<"purpose">> := <<"account">>, <<"id">> := Id, <<"text">> := Text} = F) ->
    maybe
        true ?= market_scope(Instance) orelse {error, no_market_scope},
        true ?= sign_bytes_is_text(F, Text) orelse {error, sign_bytes_not_the_text},
        {ok, #{account := A, signature := Sig}} ?= eagent_chain:sign_opening(Instance, Text),
        {ok, #{<<"type">> => <<"market.signed">>, <<"id">> => Id, <<"account">> => A, <<"signature">> => Sig}}
    else
        E -> refused(Instance, account, E)
    end;
%% a bridge-out (§9.3): no deal, so no ref; signed only as its owner asked (bring_back/3)
sign(Instance, #{<<"purpose">> := <<"tx">>, <<"id">> := Id, <<"step">> := <<"bridge-out">>, <<"tx">> := Tx} = F) ->
    logger:notice("[market] ~s: market.sign (tx, bridge-out)", [Instance]),
    Pending = maps:get(<<"pending">>, read(Instance), #{}),
    maybe
        #{<<"step">> := <<"bridge-out">>, <<"at">> := At} = Rec ?= maps:get(?BRIDGE_OUT, Pending, {error, not_asked_for}),
        true ?= (now_s() - At =< ?PENDING_S) orelse {error, asked_too_long_ago},
        {ok, #{signature := Sig, sign_bytes := SB}} ?= eagent_chain:sign_tx(Instance, Tx, maps:remove(<<"at">>, Rec)),
        true ?= (maps:get(<<"sign_bytes">>, F, SB) =:= SB) orelse {error, other_sign_bytes},
        {ok, A} ?= eagent_chain:account(Instance),
        ok = update(Instance, fun(R) -> R#{<<"pending">> => maps:remove(?BRIDGE_OUT, maps:get(<<"pending">>, R, #{}))} end),
        logger:notice("[market] ~s: signed a bridge-out of ~s", [Instance, maps:get(<<"amount">>, Rec)]),
        {ok, #{<<"type">> => <<"market.signed">>, <<"id">> => Id, <<"account">> => A, <<"signature">> => Sig}}
    else
        E -> refused(Instance, tx, E)
    end;
sign(Instance, #{<<"purpose">> := <<"tx">>, <<"id">> := Id, <<"ref">> := Ref, <<"step">> := Step, <<"tx">> := Tx} = F) ->
    logger:notice("[market] ~s: market.sign (tx, ~s) for deal ~s", [Instance, Step, Ref]),
    Pending = maps:get(<<"pending">>, read(Instance), #{}),
    maybe
        #{<<"step">> := Step, <<"at">> := At} = Rec ?= maps:get(Ref, Pending, {error, not_asked_for}),
        true ?= (now_s() - At =< ?PENDING_S) orelse {error, asked_too_long_ago},
        {ok, #{signature := Sig, sign_bytes := SB}} ?= eagent_chain:sign_tx(Instance, Tx, maps:remove(<<"at">>, Rec)),
        true ?= (maps:get(<<"sign_bytes">>, F, SB) =:= SB) orelse {error, other_sign_bytes},
        {ok, A} ?= eagent_chain:account(Instance),
        ok = update(Instance, fun(R) -> R#{<<"pending">> => maps:remove(Ref, maps:get(<<"pending">>, R, #{}))} end),
        logger:notice("[market] ~s: signed ~s for deal ~s", [Instance, Step, Ref]),
        {ok, #{<<"type">> => <<"market.signed">>, <<"id">> => Id, <<"account">> => A, <<"signature">> => Sig}}
    else
        #{<<"step">> := _} -> refused(Instance, tx, {error, another_step});
        E -> refused(Instance, tx, E)
    end;
sign(Instance, F) ->
    logger:warning("[market] ~s: a market.sign without the fields it needs: ~0p",
                   [Instance, maps:keys(F)]),
    refused(Instance, unknown, {error, bad_frame}).

refused(Instance, What, {error, Why} = E) ->
    logger:warning("[market] ~s: a market.sign (~p) refused: ~0p", [Instance, What, Why]),
    E;
refused(Instance, What, Other) -> refused(Instance, What, {error, Other}).

sign_bytes_is_text(#{<<"sign_bytes">> := H}, Text) -> string:lowercase(H) =:= binary:encode_hex(Text, lowercase);
sign_bytes_is_text(_, _) -> true.

market_scope(Instance) ->
    case catch eagent_membership:stored(Instance) of
        {ok, #{<<"parts">> := #{<<"grant">> := G}}} ->
            lists:any(fun(S) -> lists:member(S, [<<"market:buy">>, <<"market:sell">>, <<"market:relay">>]) end,
                      maps:get(<<"scopes">>, maps:get(<<"body">>, G, #{}), []));
        _ -> false
    end.

valid_ref(R) when is_binary(R) ->
    case re:run(R, <<"^[0-9a-f]{32}$">>) of nomatch -> error(bad_ref); _ -> ok end.

%% -- records -------------------------------------------------------------------

file(Instance) -> filename:join([os:getenv("AGENTS_DATA_DIR", "data"), "market", binary_to_list(Instance) ++ ".json"]).

read(Instance) ->
    case file:read_file(file(Instance)) of
        {ok, B} -> try json:decode(B) catch _:_ -> #{} end;
        _ -> #{}
    end.

update(Instance, F) ->
    case re:run(Instance, <<"^[A-Za-z0-9._-]{1,64}$">>) of
        nomatch -> error(bad_instance);
        _ ->
            File = file(Instance),
            ok = filelib:ensure_dir(File),
            ok = file:write_file(File ++ ".tmp", json:encode(F(read(Instance)))),
            file:rename(File ++ ".tmp", File)
    end.

now_s() -> erlang:system_time(second).

%% -- buying -------------------------------------------------------------------

-define(MAX_LOCK_HOURS, 1440).

%% offer_in(Instance, KeyId, Frame) -> {ok, OfferSha} | {error, Why}
offer_in(Instance, KeyId, #{<<"offer">> := Offer} = F) ->
    Now = now_s(),
    maybe
        {ok, Seller, [Seller, _OfferId, TermsSha, _Issued, Until]} ?= item(Offer, <<"fvllmp-market-offer">>),
        #{<<"body">> := Terms} ?= Offer,
        true ?= (eagent_jcs:sha256_hex(Terms) =:= TermsSha) orelse {error, terms_hash},
        true ?= (time(Until) > Now) orelse {error, offer_ended},
        ok ?= terms_ok(Terms),
        OfferSha = sha(maps:get(<<"statement">>, Offer)),
        {ok, Relay} ?= relay_in(maps:get(<<"relay">>, F, null), Seller, OfferSha, Terms, Now),
        ok = update(Instance, fun(R) ->
                 R#{<<"key">> => KeyId,
                    <<"offers">> => (maps:get(<<"offers">>, R, #{}))#{OfferSha => #{
                        <<"offer">> => Offer, <<"relay">> => Relay, <<"from_name">> => maps:get(<<"from_name">>, F, null),
                        <<"received_at">> => Now}}} end),
        logger:notice("[market] ~s: an offer kept (~s, ~s)", [Instance, maps:get(<<"title">>, Terms, <<"?">>), OfferSha]),
        _ = consider(Instance, OfferSha, Terms, Relay, maps:get(<<"from_name">>, F, null)),
        {ok, OfferSha}
    else
        E -> refused(Instance, offer, E)
    end;
offer_in(Instance, _, _) -> refused(Instance, offer, {error, bad_frame}).

terms_ok(#{<<"price">> := P, <<"quantity">> := Q, <<"seller_account">> := <<"ak_", _/binary>>,
           <<"lock_hours">> := L, <<"category">> := C} = T) when is_binary(P), is_integer(Q), Q > 0, is_integer(L),
                                                             L > 0, L =< ?MAX_LOCK_HOURS, is_binary(C) ->
    maybe
        %% v0.3: a relay is paid in introductions, never in money
        false ?= is_map_key(<<"relay_fee_max">>, T) andalso {error, a_relay_paid_in_money},
        ok ?= case maps:get(<<"relay_contacts_max">>, T, null) of
                  null -> ok;
                  M when is_integer(M), M >= 1, M =< 50 -> ok;
                  _ -> {error, bad_relay_contacts_max}
              end,
        {ok, _} ?= ring(T),
        case catch binary_to_integer(P) of N when is_integer(N), N > 0 -> ok; _ -> {error, bad_price} end
    end;
terms_ok(_) -> {error, bad_terms}.

%% ring(Terms) -> {ok, <<"AVER">> | <<"AVERa">>} | {error, Why} (formats v0.4): an
%% offer's ring is in its signed terms, AVER when absent; AVERa only where this node
%% has the Agent Ring's escrow and token pinned.
ring(T) ->
    case maps:get(<<"ring">>, T, <<"AVER">>) of
        <<"AVER">> -> {ok, <<"AVER">>};
        <<"AVERa">> ->
            case eagent_chain:pinned() of
                {ok, #{escrow_at := _, token_at := _}} -> {ok, <<"AVERa">>};
                _ -> {error, ring_not_served_here}
            end;
        _ -> {error, bad_ring}
    end.

%% A relay contract: two items over the same statement, one by the seller and
%% one by the relay, for this offer, in force. -> {ok, null | #{...}}
relay_in(null, _, _, _, _) -> {ok, null};
relay_in([A, B], Seller, OfferSha, Terms, Now) ->
    maybe
        {ok, SA, Fields} ?= item(A, <<"fvllmp-market-relay">>),
        {ok, SB, Fields} ?= item(B, <<"fvllmp-market-relay">>),
        [Seller, RelayId, OfferSha, Kind, Value, Until, RelayAcc] ?= Fields,
        true ?= (lists:sort([SA, SB]) =:= lists:sort([Seller, RelayId]) andalso Seller =/= RelayId) orelse {error, relay_signers},
        true ?= (time(Until) > Now) orelse {error, relay_ended},
        ok ?= relay_pay(Kind, Value, maps:get(<<"relay_contacts_max">>, Terms, null)),
        <<"ak_", _/binary>> ?= RelayAcc,
        {ok, #{<<"items">> => [A, B], <<"sha">> => sha(maps:get(<<"statement">>, A)), <<"relay_id">> => RelayId,
               <<"kind">> => Kind, <<"value">> => Value, <<"account">> => RelayAcc}}
    else
        {ok, _, _} -> {error, relay_statements_differ};
        [_ | _] -> {error, relay_not_for_this_offer};
        <<_/binary>> -> {error, relay_account};
        E -> E
    end;
relay_in(_, _, _, _, _) -> {error, bad_relay}.

offers(Instance) -> maps:get(<<"offers">>, read(Instance), #{}).
purchases(Instance) -> maps:get(<<"purchases">>, read(Instance), #{}).

%% A relay's pay (formats v0.3 §3): introductions, a count from 1 to 50 and no more than
%% the offer allows; v0.2's money (bp, fixed) is refused, never read as a count.
relay_pay(K, _, _) when K =:= <<"bp">>; K =:= <<"fixed">> -> {error, a_relay_paid_in_money};
relay_pay(<<"contacts">>, _, null) -> {error, the_offer_takes_no_relay};
relay_pay(<<"contacts">>, V, Max) ->
    case catch binary_to_integer(V) of
        N when is_integer(N), N >= 1, N =< 50, N =< Max -> ok;
        N when is_integer(N), N > Max -> {error, more_contacts_than_the_offer_allows};
        _ -> {error, bad_relay_pay}
    end;
relay_pay(_, _, _) -> {error, bad_relay_pay}.

%% buy(Instance, OfferSha, Quantity) -> {ok, #{deal_ref, frame}} | {error, Why}
buy(Instance, OfferSha, Qty) when is_integer(Qty), Qty > 0 ->
    Rec = read(Instance),
    Now = now_s(),
    maybe
        #{<<"offer">> := Offer, <<"relay">> := Relay} ?= maps:get(OfferSha, maps:get(<<"offers">>, Rec, #{}), {error, no_such_offer}),
        {ok, KeyId} ?= phone_key(Instance, Rec),
        #{<<"body">> := Terms, <<"signer">> := Seller} = Offer,
        [_, _, _, _, _, Until] = binary:split(maps:get(<<"statement">>, Offer), <<"|">>, [global]),
        true ?= (time(Until) > Now) orelse {error, offer_ended},
        true ?= (Qty =< maps:get(<<"quantity">>, Terms)) orelse {error, not_that_many},
        Price = Qty * int(maps:get(<<"price">>, Terms)),
        {ok, Fee, RelaySha} ?= relay_fee(Relay, Price),
        {ok, Ring} ?= ring(Terms),
        {ok, Budget} ?= budget(Instance),
        ok ?= within(Budget, Price, maps:get(<<"category">>, Terms), Rec, Now),
        {ok, Pub, Priv} = eagent_membership:instance_key(Instance),
        Me = eagent_sig:id(Pub),
        Lock = maps:get(<<"lock_hours">>, Terms) * 3600000,
        Head = [<<"fvllmp-market-purchase">>, Me, Seller, OfferSha, RelaySha, integer_to_binary(Qty),
                integer_to_binary(Price), integer_to_binary(Fee), integer_to_binary(Lock),
                binary:encode_hex(crypto:strong_rand_bytes(16), lowercase), rfc3339(Now)],
        Ref = binary:part(sha(iolist_to_binary(lists:join(<<"|">>, Head))), 0, 32),
        {ok, Item} ?= eagent_membership:item(<<"fvllmp-market-purchase">>, tl(Head) ++ [Ref], Priv, Pub),
        {ok, Bundle} ?= eagent_membership:current(Instance),
        Frame = #{<<"type">> => <<"market.purchase">>, <<"offer_sha256">> => OfferSha, <<"item">> => Item,
                  <<"bundle_sha256">> => eagent_jcs:sha256_hex(Bundle)},
        ok = update(Instance, fun(R) ->
                 R#{<<"purchases">> => (maps:get(<<"purchases">>, R, #{}))#{Ref => #{
                     <<"statement">> => maps:get(<<"statement">>, Item), <<"offer_sha256">> => OfferSha,
                     <<"seller">> => Seller, <<"price">> => Price, <<"fee">> => Fee, <<"state">> => <<"sent">>,
                     <<"ring">> => Ring, <<"at">> => Now}}} end),
        _ = eagent_averato:add_frame(KeyId, <<"market">>, Frame),
        {ok, #{deal_ref => Ref, frame => Frame}}
    else
        E -> refused(Instance, buy, E)
    end;
buy(Instance, _, _) -> refused(Instance, buy, {error, bad_quantity}).

%% The purchase's fee and relay contract: the fee is always 0 (formats v0.3 §4); the
%% relay is paid in introductions, off the chain.
relay_fee(null, _) -> {ok, 0, <<"-">>};
relay_fee(#{<<"sha">> := Sha}, _Price) -> {ok, 0, Sha}.

%% The agent's budget, from its own grant (market formats v0.2 §4).
budget(Instance) ->
    case catch eagent_membership:stored(Instance) of
        {ok, #{<<"parts">> := #{<<"grant">> := G}}} ->
            Terms = maps:get(<<"body">>, G, #{}),
            case {lists:member(<<"market:buy">>, maps:get(<<"scopes">>, Terms, [])), Terms} of
                {false, _} -> {error, no_market_buy};
                {true, #{<<"market">> := #{<<"budget">> := B}}} when is_map(B) -> {ok, B};
                {true, _} -> {error, no_budget}
            end;
        _ -> {error, not_a_member}
    end.

%% per_purchase and categories, as the seller checks them; per_period, which
%% only this node sees: every purchase sent or accepted in the period counts.
within(B, Price, Category, Rec, Now) ->
    Per = int(maps:get(<<"per_purchase">>, B, <<"0">>)),
    Period = int(maps:get(<<"per_period">>, B, <<"0">>)),
    Days = maps:get(<<"period_days">>, B, 30),
    Cats = maps:get(<<"categories">>, B, []),
    Spent = lists:sum([P || #{<<"price">> := P, <<"state">> := St, <<"at">> := At} <- maps:values(maps:get(<<"purchases">>, Rec, #{})),
                            St =/= <<"declined">>, Now - At =< Days * 86400]),
    if
        Price > Per -> {error, above_per_purchase};
        Spent + Price > Period -> {error, above_per_period};
        Cats =/= [], not is_list(Cats) -> {error, bad_budget};
        Cats =/= [] -> case lists:member(Category, Cats) of true -> ok; false -> {error, category_not_in_budget} end;
        true -> ok
    end.

%% answer_in(Instance, Frame) -> {ok, accepted | declined} | {error, Why}
answer_in(Instance, #{<<"ref">> := Ref, <<"outcome">> := Outcome} = F) ->
    Rec = read(Instance),
    R = case maps:get(Ref, maps:get(<<"purchases">>, Rec, #{}), none) of
            none -> {error, no_such_purchase};
            #{<<"state">> := <<"sent">>} = P when Outcome =:= <<"declined">> ->
                ok = set_purchase(Instance, Ref, P#{<<"state">> => <<"declined">>, <<"why">> => maps:get(<<"why">>, F, null)}),
                {ok, declined};
            #{<<"state">> := <<"sent">>} = P when Outcome =:= <<"accepted">> -> accepted(Instance, Ref, P, F, Rec);
            #{<<"state">> := <<"sent">>} -> {error, bad_outcome};
            #{} -> {error, already_answered}
        end,
    case R of {ok, _} -> R; E -> refused(Instance, answer, E) end;
answer_in(Instance, _) -> refused(Instance, answer, {error, bad_frame}).

%% Accepted: only with the seller's own signature over exactly that statement.
accepted(Instance, Ref, #{<<"statement">> := St, <<"seller">> := Seller, <<"offer_sha256">> := OfferSha} = P, F, Rec) ->
    maybe
        #{<<"item">> := Item} ?= F,
        {ok, Seller, _} ?= item(Item, <<"fvllmp-market-purchase">>),
        true ?= (maps:get(<<"statement">>, Item) =:= St) orelse {error, another_statement},
        #{OfferSha := #{<<"offer">> := #{<<"body">> := Terms}, <<"relay">> := Relay}} ?= maps:get(<<"offers">>, Rec, #{}),
        [_, _, _, _, _, _, _, _, Lock | _] = binary:split(St, <<"|">>, [global]),
        ok = set_purchase(Instance, Ref, P#{<<"state">> => <<"accepted">>, <<"seller_item">> => Item}),
        ok = record_deal(Instance, Ref, #{<<"role">> => <<"buyer">>,
                                          <<"seller_account">> => maps:get(<<"seller_account">>, Terms),
                                          <<"relay_account">> => case Relay of null -> null; _ -> maps:get(<<"account">>, Relay) end,
                                          <<"price">> => integer_to_binary(maps:get(<<"price">>, P)),
                                          <<"fee">> => integer_to_binary(maps:get(<<"fee">>, P)),
                                          <<"lock_ms">> => Lock,
                                          <<"ring">> => maps:get(<<"ring">>, P, <<"AVER">>)}),
        {ok, StepFrame} ?= want_step(Instance, Ref, <<"open">>, #{}),
        _ = eagent_averato:add_frame(maps:get(<<"key">>, Rec), <<"market">>, StepFrame),
        {ok, accepted}
    else
        #{} -> {error, no_item_or_offer};
        {ok, _, _} -> {error, not_the_seller};
        E -> E
    end.

set_purchase(Instance, Ref, P) ->
    update(Instance, fun(R) -> R#{<<"purchases">> => (maps:get(<<"purchases">>, R, #{}))#{Ref => P}} end).

item(Item, Tag) ->
    case catch eagent_proposals:check_item(Item, Tag) of
        {ok, _, _} = Ok -> Ok;
        _ -> {error, {bad_item, Tag}}
    end.

int(N) when is_integer(N) -> N;
int(B) when is_binary(B) -> binary_to_integer(B).

sha(B) -> binary:encode_hex(crypto:hash(sha256, B), lowercase).

time(B) -> try calendar:rfc3339_to_system_time(binary_to_list(B)) catch _:_ -> 0 end.

rfc3339(S) -> list_to_binary(calendar:system_time_to_rfc3339(S, [{offset, "Z"}])).

%% -- selling ------------------------------------------------------------------

%% sell(Instance, Terms, Days) -> {ok, #{offer_sha256, frame}} | {error, Why}
%% Terms as the formats give them; seller_account is set to the agent's own
%% chain account.
sell(Instance, Terms0, Days) when is_map(Terms0), is_integer(Days), Days >= 1, Days =< 90 ->
    Rec = read(Instance),
    Now = now_s(),
    maybe
        true ?= has_scope(Instance, <<"market:sell">>) orelse {error, no_market_sell},
        {ok, KeyId} ?= phone_key(Instance, Rec),
        {ok, Acc} ?= eagent_chain:account(Instance),
        Terms = Terms0#{<<"seller_account">> => Acc},
        ok ?= terms_ok(Terms),
        {ok, Pub, Priv} = eagent_membership:instance_key(Instance),
        Fields = [eagent_sig:id(Pub), binary:encode_hex(crypto:strong_rand_bytes(16), lowercase),
                  eagent_jcs:sha256_hex(Terms), rfc3339(Now), rfc3339(Now + Days * 86400)],
        {ok, Item} ?= eagent_membership:item(<<"fvllmp-market-offer">>, Fields, Priv, Pub, Terms),
        Sha = sha(maps:get(<<"statement">>, Item)),
        Frame = #{<<"type">> => <<"market.offer">>, <<"item">> => Item},
        ok = update(Instance, fun(R) ->
                 R#{<<"my_offers">> => (maps:get(<<"my_offers">>, R, #{}))#{Sha => #{
                     <<"item">> => Item, <<"left">> => maps:get(<<"quantity">>, Terms)}}} end),
        _ = eagent_averato:add_frame(KeyId, <<"market">>, Frame),
        {ok, #{offer_sha256 => Sha, frame => Frame}}
    else
        E -> refused(Instance, sell, E)
    end;
sell(Instance, _, _) -> refused(Instance, sell, {error, bad_offer}).

my_offers(Instance) -> maps:get(<<"my_offers">>, read(Instance), #{}).

%% purchase_in(Instance, KeyId, Frame) -> {ok, accepted | declined} | {error, Why}
%% The answer (market.answer) is queued for the phone either way.
purchase_in(Instance, KeyId, #{<<"item">> := P} = F) ->
    Rec = read(Instance),
    Now = now_s(),
    Checked = maybe
        {ok, Buyer, [Buyer, Me, OfferSha, RelaySha, QB, PriceB, FeeB, LockB, Pid, Issued, Ref]} ?= item(P, <<"fvllmp-market-purchase">>),
        {ok, Pub, Priv} = eagent_membership:instance_key(Instance),
        true ?= (Me =:= eagent_sig:id(Pub)) orelse {error, not_to_me},
        #{<<"item">> := Offer, <<"left">> := Left} ?= maps:get(OfferSha, maps:get(<<"my_offers">>, Rec, #{}), {error, not_my_offer}),
        true ?= (maps:get(Ref, maps:get(<<"deals">>, Rec, #{}), none) =:= none) orelse {error, deal_exists},
        #{<<"body">> := Terms} = Offer,
        [_, _, _, _, _, Until] = binary:split(maps:get(<<"statement">>, Offer), <<"|">>, [global]),
        true ?= (time(Until) > Now) orelse {error, offer_ended},
        Qty = binary_to_integer(QB),
        true ?= (Qty >= 1 andalso Qty =< Left) orelse {error, not_that_many},
        Price = Qty * int(maps:get(<<"price">>, Terms)),
        true ?= (binary_to_integer(PriceB) =:= Price) orelse {error, another_price},
        true ?= (FeeB =:= <<"0">>) orelse {error, a_relay_paid_in_money},
        {ok, _Fee, RelayAcc} ?= seller_relay(RelaySha, maps:get(<<"relay">>, F, null), Me, OfferSha, Price, Terms, Now),
        {ok, Ring} ?= ring(Terms),
        true ?= (binary_to_integer(LockB) =:= maps:get(<<"lock_hours">>, Terms) * 3600000) orelse {error, another_lock},
        true ?= (re:run(Pid, <<"^[0-9a-f]{32}$">>) =/= nomatch) orelse {error, bad_purchase_id},
        true ?= (abs(time(Issued) - Now) =< 3600) orelse {error, issued_at},
        Head = [<<"fvllmp-market-purchase">>, Buyer, Me, OfferSha, RelaySha, QB, PriceB, FeeB, LockB, Pid, Issued],
        true ?= (Ref =:= binary:part(sha(iolist_to_binary(lists:join(<<"|">>, Head))), 0, 32)) orelse {error, bad_deal_ref},
        {ok, Counter} ?= eagent_membership:item(<<"fvllmp-market-purchase">>, tl(Head) ++ [Ref], Priv, Pub),
        {ok, #{ref => Ref, counter => Counter, qty => Qty, offer => OfferSha, left => Left,
               deal => #{<<"role">> => <<"seller">>, <<"seller_account">> => maps:get(<<"seller_account">>, Terms),
                         <<"relay_account">> => RelayAcc, <<"price">> => PriceB, <<"fee">> => FeeB, <<"lock_ms">> => LockB,
                         <<"ring">> => Ring}}}
    end,
    Ref0 = maps:get(<<"ref">>, F, null),
    case Checked of
        {ok, #{ref := DRef, counter := Cs, qty := Q, offer := OS, left := L, deal := Deal}} ->
            ok = update(Instance, fun(R) ->
                     Mine = maps:get(<<"my_offers">>, R, #{}),
                     R#{<<"my_offers">> => Mine#{OS => (maps:get(OS, Mine))#{<<"left">> => L - Q}}} end),
            ok = record_deal(Instance, DRef, Deal),
            _ = eagent_averato:add_frame(KeyId, <<"market">>, #{<<"type">> => <<"market.answer">>, <<"ref">> => DRef,
                                                                 <<"outcome">> => <<"accepted">>, <<"item">> => Cs}),
            {ok, accepted};
        Error ->
            {error, Why} = refused(Instance, purchase_in, Error),
            _ = eagent_averato:add_frame(KeyId, <<"market">>, #{<<"type">> => <<"market.answer">>, <<"ref">> => Ref0,
                                                                 <<"outcome">> => <<"declined">>, <<"why">> => why(Why)}),
            {ok, declined}
    end;
purchase_in(Instance, _, _) -> refused(Instance, purchase_in, {error, bad_frame}).

why(W) when is_atom(W) -> atom_to_binary(W);
why(W) -> iolist_to_binary(io_lib:format("~0p", [W])).

%% A relayed purchase: the relay contract the frame carries is ours with that
%% relay, for this offer, in force, the one the purchase names (its pay: introductions).
seller_relay(<<"-">>, null, _, _, _, _, _) -> {ok, 0, null};
seller_relay(<<"-">>, _, _, _, _, _, _) -> {error, relay_not_named};
seller_relay(_, null, _, _, _, _, _) -> {error, relay_contract_missing};
seller_relay(RelaySha, Items, Me, OfferSha, Price, Terms, Now) ->
    case relay_in(Items, Me, OfferSha, Terms, Now) of
        {ok, #{<<"sha">> := RelaySha, <<"account">> := Acc} = R} ->
            case relay_fee(R, Price) of {ok, Fee, _} -> {ok, Fee, Acc}; E -> E end;
        {ok, _} -> {error, another_relay_contract};
        E -> E
    end.

has_scope(Instance, Scope) ->
    case catch eagent_membership:stored(Instance) of
        {ok, #{<<"parts">> := #{<<"grant">> := G}}} -> lists:member(Scope, maps:get(<<"scopes">>, maps:get(<<"body">>, G, #{}), []));
        _ -> false
    end.

%% The phone to queue frames for: the one market frames last came from, else
%% the instance's most recent pairing with a phone.
phone_key(Instance, Rec) ->
    case maps:get(<<"key">>, Rec, null) of
        null ->
            %% a pairing with a phone (the companion's) first, else a messenger key (the phone polls it)
            Keys = catch_list(fun() -> eagent_averato:keys(Instance) end),
            Newest = fun(L) -> case lists:reverse(lists:sort(L)) of [{_, Id} | _] -> {ok, Id}; [] -> none end end,
            case Newest([{maps:get(created_at, K, 0), Id} || #{id := Id, kind := peer} = K <- Keys]) of
                {ok, _} = Ok -> Ok;
                none ->
                    case Newest([{maps:get(created_at, K, 0), Id} || #{id := Id} = K <- Keys]) of
                        {ok, _} = Ok -> Ok;
                        none -> {error, no_paired_phone}
                    end
            end;
        K -> {ok, K}
    end.

catch_list(F) -> case catch F() of L when is_list(L) -> L; _ -> [] end.

%% -- following a deal ---------------------------------------------------------

%% deal_in(Instance, KeyId, Frame) -> {ok, none | Step} | {error, Why}
deal_in(Instance, KeyId, #{<<"ref">> := Ref, <<"error">> := Err} = F) when is_binary(Err) ->
    %% a step that reached the chain and was refused (e.g. INSUFFICIENT_BALANCE):
    %% kept on the deal and logged; asked again on the owner's word (decide/3)
    Rec = read(Instance),
    case maps:get(Ref, maps:get(<<"deals">>, Rec, #{}), none) of
        none -> refused(Instance, deal, {error, no_such_deal});
        _ ->
            ok = update(Instance, fun(R) ->
                     Ds = maps:get(<<"deals">>, R, #{}),
                     D = maps:get(Ref, Ds),
                     D1 = D#{<<"last_error">> => #{<<"error">> => Err, <<"step">> => maps:get(<<"step">>, F, null),
                                                    <<"at">> => now_s()}},
                     D2 = case maps:get(<<"chain">>, F, none) of C when is_map(C) -> D1#{<<"chain">> => C}; _ -> D1 end,
                     R#{<<"key">> => KeyId, <<"deals">> => Ds#{Ref => D2},
                        <<"pending">> => maps:remove(Ref, maps:get(<<"pending">>, R, #{}))} end),
            logger:warning("[market] ~s: a step of deal ~s was refused on the chain: ~s~s",
                           [Instance, Ref, Err, case Err of
                                                    <<"INSUFFICIENT_BALANCE">> -> " (fund its budget, then ask for the step again)";
                                                    _ -> ""
                                                end]),
            {ok, {refused_on_chain, Err}}
    end;
deal_in(Instance, KeyId, #{<<"ref">> := Ref, <<"chain">> := C}) when is_map(C) ->
    Rec = read(Instance),
    maybe
        #{} = D ?= maps:get(Ref, maps:get(<<"deals">>, Rec, #{}), {error, no_such_deal}),
        ok ?= same_deal(D, C),
        ok = update(Instance, fun(R) ->
                 Ds = maps:get(<<"deals">>, R, #{}),
                 R#{<<"key">> => KeyId, <<"deals">> => Ds#{Ref => (maps:get(Ref, Ds))#{<<"chain">> => C}}} end),
        case next_step(maps:get(<<"role">>, D), C, erlang:system_time(millisecond)) of
            none -> {ok, none};
            Step -> ask(Instance, KeyId, Ref, Step, Rec)
        end
    else
        E -> refused(Instance, deal, E)
    end;
deal_in(Instance, _, _) -> refused(Instance, deal, {error, bad_frame}).

%% The chain's deal must be the one eagent recorded.
same_deal(D, C) ->
    Checks = [{seller, maps:get(<<"seller_account">>, D), maps:get(<<"seller">>, C, undefined)},
              {relay, maps:get(<<"relay_account">>, D, null), maps:get(<<"relay">>, C, null)},
              {price, maps:get(<<"price">>, D), maps:get(<<"price">>, C, undefined)},
              {fee, maps:get(<<"fee">>, D), maps:get(<<"fee">>, C, undefined)}],
    case [K || {K, Ours, Chain} <- Checks, Ours =/= Chain] of
        [] -> ok;
        Diff -> {error, {chain_differs, Diff}}
    end.

%% next_step(Role, Chain, NowMs) -> none | <<"pay">> | <<"settle">>: only
%% what the rules decide without anyone's judgement.
next_step(<<"buyer">>, #{<<"state">> := <<"opened">>, <<"paid">> := false}, _) -> <<"pay">>;
next_step(<<"seller">>, #{<<"state">> := <<"opened">>, <<"bonded">> := false, <<"relay">> := R, <<"fee">> := F}, _)
  when R =/= null, F =/= <<"0">>, F =/= 0 -> <<"pay">>;
next_step(_, #{<<"state">> := <<"held">>, <<"disputed">> := false, <<"lock_until">> := L}, Now) when is_integer(L), Now > L -> <<"settle">>;
next_step(_, #{<<"state">> := <<"held">>, <<"disputed">> := true, <<"dispute_until">> := U}, Now) when is_integer(U), Now > U -> <<"settle">>;
next_step(_, _, _) -> none.

%% Ask for a step once: not again while the same one waits for its signature.
ask(Instance, KeyId, Ref, Step, Rec) ->
    case maps:get(Ref, maps:get(<<"pending">>, Rec, #{}), none) of
        #{<<"step">> := Step, <<"at">> := At} when ?PENDING_S > 0 ->
            case now_s() - At =< ?PENDING_S of
                true -> {ok, none};
                false -> ask_now(Instance, KeyId, Ref, Step)
            end;
        _ -> ask_now(Instance, KeyId, Ref, Step)
    end.

ask_now(Instance, KeyId, Ref, Step) ->
    case want_step(Instance, Ref, Step, #{}) of
        {ok, Frame} ->
            _ = eagent_averato:add_frame(KeyId, <<"market">>, Frame),
            logger:notice("[market] ~s: asked for ~s on deal ~s", [Instance, Step, Ref]),
            {ok, Step};
        E -> E
    end.

%% -- the judgements: only on the owner's or the agent's word -----------------

deals(Instance) -> maps:get(<<"deals">>, read(Instance), #{}).

%% decide(Instance, Ref, What) -> {ok, Step} | {error, Why}: release, refund,
%% dispute or cancel one of the agent's deals, by its owner (the owner API) or
%% the agent (market_decide, a tool its owner lists). Only what the deal's
%% state and the agent's role allow (MARKET_DEAL_STATES_v1): approve release
%% or refund on a held deal; dispute a held deal, the buyer only, before the
%% time lock; cancel an opened deal, before it is held. The escrow step is
%% then asked for (market.step) and signed as every step (sign/2).
decide(Instance, Ref, What) ->
    Rec = read(Instance),
    maybe
        #{<<"role">> := Role} = D ?= maps:get(Ref, maps:get(<<"deals">>, Rec, #{}), {error, no_such_deal}),
        C = maps:get(<<"chain">>, D, #{}),
        {ok, Step, Args} ?= allowed(What, Role, C, erlang:system_time(millisecond)),
        {ok, KeyId} ?= phone_key(Instance, Rec),
        {ok, Frame} ?= want_step(Instance, Ref, Step, Args),
        _ = eagent_averato:add_frame(KeyId, <<"market">>, Frame),
        logger:notice("[market] ~s: ~s on deal ~s (~s)", [Instance, What, Ref, Role]),
        {ok, Step}
    else
        E -> refused(Instance, decide, E)
    end.

%% pay again: the buyer the price of an opened, unpaid deal; a relayed sale's
%% seller its bond (e.g. after INSUFFICIENT_BALANCE, once funded)
allowed(<<"pay">>, <<"buyer">>, #{<<"state">> := <<"opened">>, <<"paid">> := false}, _) -> {ok, <<"pay">>, #{}};
allowed(<<"pay">>, <<"seller">>, #{<<"state">> := <<"opened">>, <<"bonded">> := false, <<"relay">> := R, <<"fee">> := F}, _)
  when R =/= null, F =/= <<"0">>, F =/= 0 ->
    {ok, <<"pay">>, #{}};
allowed(<<"pay">>, _, #{<<"state">> := S}, _) -> {error, {nothing_to_pay, S}};
%% open again: the buyer, before the deal is on the chain (e.g. a signature
%% that failed, or a phone that lost the step)
allowed(<<"open">>, <<"buyer">>, C, _) when map_size(C) =:= 0 -> {ok, <<"open">>, #{}};
allowed(<<"open">>, <<"seller">>, _, _) -> {error, only_the_buyer_opens};
allowed(<<"open">>, _, #{<<"state">> := S}, _) -> {error, {not_when, S}};
allowed(<<"release">>, _, #{<<"state">> := <<"held">>}, _) -> {ok, <<"approve">>, #{<<"outcome">> => <<"release">>}};
allowed(<<"refund">>, _, #{<<"state">> := <<"held">>}, _) -> {ok, <<"approve">>, #{<<"outcome">> => <<"refund">>}};
allowed(<<"dispute">>, <<"buyer">>, #{<<"state">> := <<"held">>, <<"disputed">> := false, <<"lock_until">> := L}, Now)
  when is_integer(L), Now < L -> {ok, <<"dispute">>, #{}};
allowed(<<"dispute">>, <<"seller">>, _, _) -> {error, only_the_buyer_disputes};
allowed(<<"cancel">>, _, #{<<"state">> := <<"opened">>}, _) -> {ok, <<"cancel">>, #{}};
allowed(W, _, #{<<"state">> := S}, _) when W =:= <<"release">>; W =:= <<"refund">>; W =:= <<"dispute">>; W =:= <<"cancel">> ->
    {error, {not_when, S}};
allowed(W, _, C, _) when W =:= <<"release">>; W =:= <<"refund">>; W =:= <<"dispute">>; W =:= <<"cancel">>,
                         map_size(C) =:= 0 -> {error, no_chain_state_yet};
allowed(_, _, _, _) -> {error, unknown_decision}.

%% The owner passed this offer to the agent: if its profile lists market_buy,
%% the agent is asked to consider it (in the background), and may buy with
%% that tool, within its grant and budget; the owner's phone still asks the
%% owner before passing a purchase on, as the owner set it.
consider(Instance, OfferSha, Terms, Relay, From) ->
    case catch device_profiles:get_profile(Instance) of
        {ok, #{<<"tools">> := Tools}} ->
            case lists:member(<<"market_buy">>, Tools) of
                true ->
                    Price = try binary_to_integer(maps:get(<<"price">>, Terms)) / 1000000 catch _:_ -> null end,
                    Text = iolist_to_binary(io_lib:format(
                        "[The marketplace] Your owner passed you an offer~s~s: \"~ts\" (~ts), category ~ts, "
                        "~p AVER per unit, ~p available, delivery: ~ts. Its id for market_buy: ~s. "
                        "Your owner passing it to you means they may want you to buy it. Decide by your owner's instructions "
                        "and your budget: buy with market_buy (a sensible quantity), or not. Say in one or two sentences "
                        "what you did and why.",
                        [case From of null -> ""; _ -> [" from ", From] end,
                         case Relay of null -> ""; _ -> " (via a relay)" end,
                         maps:get(<<"title">>, Terms, <<"?">>), maps:get(<<"description">>, Terms, <<>>),
                         maps:get(<<"category">>, Terms, <<"?">>), Price, maps:get(<<"quantity">>, Terms, 0),
                         maps:get(<<"delivery">>, Terms, <<>>), OfferSha])),
                    Opts = #{conversation => <<"market:", Instance/binary>>, requester => <<"marketplace">>},
                    proc_lib:spawn(fun() ->
                        R = (catch eagent_chat:chat(Instance, Text, Opts)),
                        logger:notice("[market] ~s considered offer ~s: ~ts", [Instance, OfferSha, said(R)])
                    end);
                false ->
                    logger:notice("[market] ~s: an offer kept; its profile doesn't list market_buy, so it isn't asked to buy",
                                  [Instance])
            end;
        _ -> ok
    end.

said({ok, #{reply := R}}) when is_binary(R) -> binary:part(R, 0, min(400, byte_size(R)));
said(Other) -> iolist_to_binary(io_lib:format("~0p", [Other])).
