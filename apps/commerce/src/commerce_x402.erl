%% commerce_x402.erl — x402 version 2 (coinbase/x402, specs/x402-specification-v2,
%% transports-v2/http, schemes/exact EVM): an HTTP request paid with a
%% stablecoin transfer the payer signed (EIP-3009).
%%
%%   seller: offer/1,2 (PaymentRequired for a quote), requirements/2,
%%           steps/2 (#{check, pay} for a sales desk), verify/2 and settle/2
%%           (a facilitator's answers: eSE's `ese.x402.facilitator` module
%%           slot), require/2 (a request's payment, or the 402 to answer)
%%   buyer:  pay/4: the request, the 402, the signature (an external
%%           signer), the request again with PAYMENT-SIGNATURE
%%   wire:   encode/1, decode/1 (base64 JSON headers)
%%
%% Seller settings (opts, else the commerce app's `x402` env map): pay_to,
%% network (eip155:84532), asset (Base Sepolia USDC), extra (#{name, version}),
%% max_timeout_s (120), resource_base.
-module(commerce_x402).
-export([offer/1, offer/2, requirements/2, payable/2, payment_required/3, steps/2, verify/2, settle/2, sell/3,
         require/2, require/3, matches/2, encode/1, decode/1, pay/4, transfer/3]).

-ifdef(TEST).
-export([choose/2, sign/3]).
-endif.

-define(VERSION, 2).
-define(USDC, <<"0x036CbD53842c5426634e7929541eC2318f3dCF7e">>).
-define(UPTO_PROXY, <<"0x4020A4f3b7b90ccA423B9fabCc0CE57C6C240002">>).

%% -- seller -------------------------------------------------------------------------------

%% A quote (#{product, name, price, currency, decimals, qty, total}) as a PaymentRequired.
-spec offer(map()) -> map().
offer(Quote) -> offer(Quote, #{}).

-spec offer(map(), map()) -> map().
offer(Quote, Opts) -> payment_required(Quote, null, Opts).

-spec payment_required(map(), binary() | null, map()) -> map().
payment_required(Quote, Error, Opts) ->
    O = opts(Opts),
    Res = #{<<"url">> => iolist_to_binary([maps:get(resource_base, O, <<"">>), <<"/orders">>]),
            <<"description">> => iolist_to_binary([maps:get(name, Quote, maps:get(product, Quote, <<"order">>)),
                                                   <<" x ">>, integer_to_binary(maps:get(qty, Quote, 1))]),
            <<"mimeType">> => <<"application/json">>},
    %% "upto" beside "exact" when the seller fills what it can (opts upto) and someone settles it
    Upto = [requirements(Quote, O#{scheme => upto}) || maps:get(upto, O, false), upto_extra(O) =/= error],
    M = #{<<"x402Version">> => ?VERSION, <<"resource">> => Res, <<"accepts">> => [requirements(Quote, O) | Upto]},
    case Error of null -> M; _ -> M#{<<"error">> => Error} end.

%% One `accepts` entry: the exact scheme, the quote's total in the asset's atomic units.
-spec requirements(map(), map()) -> map().
requirements(#{total := _} = Quote, Opts) ->
    O = opts(Opts),
    {Scheme, Extra} = case maps:get(scheme, O, exact) of
        upto -> {<<"upto">>, case upto_extra(O) of error -> error(no_upto_facilitator); E -> E end};
        exact -> {<<"exact">>, maps:get(extra, O)}
    end,
    #{<<"scheme">> => Scheme,
      <<"network">> => maps:get(network, O),
      <<"amount">> => integer_to_binary(case payable(Quote, O) of
                                            {ok, N} -> N;
                                            {error, Why} -> error({not_payable, Why})
                                        end),
      <<"asset">> => maps:get(asset, O),
      <<"payTo">> => maps:get(pay_to, O),
      <<"maxTimeoutSeconds">> => maps:get(max_timeout_s, O),
      <<"extra">> => Extra}.

%% upto's extra: the token's name and version, and who settles it
upto_extra(O) ->
    case commerce_rails:upto_facilitator(maps:get(network, O)) of
        {ok, F} -> (maps:get(extra, O))#{<<"facilitatorAddress">> => F};
        error -> error
    end.

%% A quote's total in the stablecoin's atomic units, or why it can't be paid in it:
%%   - only currencies the stablecoin stands for (opts currencies: USDC, and USD at par):
%%     a EUR price would otherwise be charged its number in USDC;
%%   - fewer decimals (US cents, 2) scaled up to the asset's (USDC, 6); more, divided
%%     only when exact: a price more precise than the stablecoin is not sold in it.
-spec payable(map(), map()) -> {ok, non_neg_integer()} | {error, term()}.
payable(#{total := T} = Q, Opts) ->
    O = opts(Opts),
    AD = maps:get(asset_decimals, O),
    Cur = string:uppercase(maps:get(currency, Q, <<"USDC">>)),
    case lists:member(Cur, [string:uppercase(C) || C <- maps:get(currencies, O)]) of
        false -> {error, {currency_not_payable, Cur}};
        true ->
            case maps:get(decimals, Q, AD) of
                D when is_integer(D), D =< AD -> {ok, T * pow10(AD - D)};
                D when is_integer(D) ->
                    Div = pow10(D - AD),
                    case T rem Div of
                        0 -> {ok, T div Div};
                        _ -> {error, too_precise}
                    end;
                _ -> {error, bad_decimals}
            end
    end.

pow10(0) -> 1;
pow10(N) -> 10 * pow10(N - 1).

%% For a sales desk (commerce_shop:buy/3, ese_sales:buy/2): the facilitator's
%% verify before stock is held, its settle while it is. The receipt is the
%% SettlementResponse.
-spec steps(map(), map()) -> #{check := fun(), pay := fun()}.
steps(Payload, Req) ->
    #{check => fun() ->
                   case matches(Payload, Req) of
                       false -> {error, <<"invalid_payment_requirements">>};
                       true ->
                           case verify(Payload, Req) of
                               #{<<"isValid">> := true} -> ok;
                               V -> {error, maps:get(<<"invalidReason">>, V, <<"unexpected_verify_error">>)}
                           end
                   end
               end,
      pay => fun(_Reservation) ->
                 case settle(Payload, Req) of
                     #{<<"success">> := true} = S -> {ok, S};
                     %% it may have been paid: settlement_pending (broadcast, not confirmed), or the answer lost
                     #{<<"errorReason">> := R} = S when R =:= <<"settlement_pending">>; R =:= <<"settlement_unknown">> -> {unknown, S};
                     S -> {error, maps:get(<<"errorReason">>, S, <<"unexpected_settle_error">>)}
                 end
             end}.

%% upto: verified for the most signed while stock is held; settled for Used (what
%% was filled, at most that).
-spec steps_upto(map(), map(), non_neg_integer()) -> #{check := fun(), pay := fun()}.
steps_upto(Payload, Req, Used) ->
    #{check => fun() ->
                   case matches(Payload, Req) of
                       false -> {error, <<"invalid_payment_requirements">>};
                       true ->
                           case verify(Payload, Req) of
                               #{<<"isValid">> := true} -> ok;
                               V -> {error, maps:get(<<"invalidReason">>, V, <<"unexpected_verify_error">>)}
                           end
                   end
               end,
      pay => fun(_Reservation) ->
                 case settle(Payload, Req#{<<"amount">> => integer_to_binary(Used)}) of
                     #{<<"success">> := true} = S -> {ok, S};
                     #{<<"errorReason">> := R} = S when R =:= <<"settlement_pending">>; R =:= <<"settlement_unknown">> -> {unknown, S};
                     S -> {error, maps:get(<<"errorReason">>, S, <<"unexpected_settle_error">>)}
                 end
             end}.

%% The payload is for these requirements (what the buyer accepted is what is asked).
-spec matches(map(), map()) -> boolean().
matches(#{<<"x402Version">> := ?VERSION, <<"accepted">> := A}, Req) ->
    lists:all(fun(K) -> norm(K, maps:get(K, A, undefined)) =:= norm(K, maps:get(K, Req, undefined)) end,
              [<<"scheme">>, <<"network">>, <<"amount">>, <<"asset">>, <<"payTo">>]);
matches(_, _) -> false.

norm(K, V) when (K =:= <<"asset">> orelse K =:= <<"payTo">>), is_binary(V) -> string:lowercase(V);
norm(_, V) -> V.

%% A facilitator's /verify: #{isValid, invalidReason?, payer?}
-spec verify(map(), map()) -> map().
verify(Payload, Req) ->
    case commerce_rails:backend(maps:get(<<"network">>, Req, <<>>)) of
        none -> #{<<"isValid">> => false, <<"invalidReason">> => <<"no_facilitator_for_network">>, <<"payer">> => from(Payload)};
        {http, Url} -> facilitator(Url, "/verify", Payload, Req);
        {module, M} -> M:verify(x402, Payload, Req);
        local ->
            case ledger(verify_transfer, Payload, Req) of
                {ok, Payer} -> #{<<"isValid">> => true, <<"payer">> => Payer};
                {error, Why} -> #{<<"isValid">> => false, <<"invalidReason">> => Why, <<"payer">> => from(Payload)}
            end
    end.

%% A facilitator's /settle: #{success, transaction, network, payer, errorReason?}
-spec settle(map(), map()) -> map().
settle(Payload, Req) ->
    Network = maps:get(<<"network">>, Req),
    case commerce_rails:backend(Network) of
        none -> #{<<"success">> => false, <<"errorReason">> => <<"no_facilitator_for_network">>, <<"transaction">> => <<>>,
                  <<"network">> => Network, <<"payer">> => from(Payload)};
        {http, Url} -> facilitator(Url, "/settle", Payload, Req);
        {module, M} -> M:settle(x402, Payload, Req);
        local ->
            case ledger(settle_transfer, Payload, Req) of
                {ok, #{transaction := Tx, payer := P} = R} ->
                    #{<<"success">> => true, <<"transaction">> => Tx, <<"network">> => Network, <<"payer">> => P,
                      <<"amount">> => case R of #{amount := A} -> integer_to_binary(A); _ -> maps:get(<<"amount">>, Req) end};
                {error, Why} ->
                    #{<<"success">> => false, <<"errorReason">> => Why, <<"transaction">> => <<>>,
                      <<"network">> => Network, <<"payer">> => from(Payload)}
            end
    end.

ledger(F, #{<<"payload">> := #{<<"permit2Authorization">> := Au, <<"signature">> := Sig}}, Req) ->
    T = #{network => maps:get(<<"network">>, Req), asset => maps:get(<<"asset">>, Req),
          pay_to => maps:get(<<"payTo">>, Req), amount => maps:get(<<"amount">>, Req), permit2 => Au, signature => Sig},
    case F of
        verify_transfer -> commerce_ledger:verify_upto(T);
        settle_transfer -> commerce_ledger:settle_upto(T)
    end;
ledger(F, #{<<"payload">> := #{<<"authorization">> := Au, <<"signature">> := Sig}}, Req) ->
    commerce_ledger:F(#{network => maps:get(<<"network">>, Req), asset => maps:get(<<"asset">>, Req),
                        pay_to => maps:get(<<"payTo">>, Req), amount => maps:get(<<"amount">>, Req),
                        authorization => Au, signature => Sig}, #{});
ledger(_, _, _) -> {error, <<"invalid_payload">>}.

facilitator(Url, Path, Payload, Req) ->
    Body = #{<<"x402Version">> => ?VERSION, <<"paymentPayload">> => Payload, <<"paymentRequirements">> => Req},
    case {Path, commerce_http:request(post, Url ++ Path, [], {json, Body}, 60_000)} of
        {_, {ok, M}} -> M;
        {"/verify", {error, {http, _, #{} = M}}} -> M;
        {"/verify", {error, Why}} ->
            #{<<"isValid">> => false, <<"invalidReason">> => <<"facilitator_unreachable">>, <<"detail">> => detail(Why)};
        %% a settle whose answer is lost (or a server error) may have landed: unknown, never a refusal
        {"/settle", {error, {http, S, #{} = M}}} when S < 500 -> M;
        {"/settle", {error, Why}} ->
            #{<<"success">> => false, <<"errorReason">> => <<"settlement_unknown">>, <<"transaction">> => <<>>,
              <<"network">> => maps:get(<<"network">>, Req, null), <<"detail">> => detail(Why)}
    end.

detail(Why) -> iolist_to_binary(io_lib:format("~0p", [Why])).

from(#{<<"payload">> := #{<<"authorization">> := #{<<"from">> := F}}}) -> F;
from(#{<<"payload">> := #{<<"permit2Authorization">> := #{<<"from">> := F}}}) -> F;
from(_) -> null.

%% A request (#{method, path, headers, body}) for this quote: {paid, Payload}
%% when it carries a payment for it, else the 402 to answer: {402, Headers, Body}.
-spec require(map(), map()) -> {paid, map()} | {402, map(), map()}.
require(Request, Quote) -> require(Request, Quote, #{}).

-spec require(map(), map(), map()) -> {paid, map()} | {402, map(), map()}.
require(Request, Quote, Opts) ->
    case commerce_http:header(<<"payment-signature">>, Request) of
        undefined -> {402, #{<<"PAYMENT-REQUIRED">> => encode(payment_required(Quote, <<"PAYMENT-SIGNATURE header is required">>, Opts))}, #{}};
        H ->
            case catch decode(H) of
                #{} = P -> {paid, P};
                _ -> {402, #{<<"PAYMENT-REQUIRED">> => encode(payment_required(Quote, <<"invalid_payload">>, Opts))}, #{}}
            end
    end.

%% A seller's whole endpoint: POST {"sku", "qty"} sold through Shop
%% (commerce_shop): the 402 with what to pay, or the sale with its
%% PAYMENT-RESPONSE. The order id is the payment's own (its payer and nonce),
%% so a payment retried is one order. Opts: as requirements/2.
-spec sell(map(), commerce_shop:shop(), map()) -> {integer(), map(), map()}.
sell(#{body := Body} = Request, Shop, Opts) ->
    case order_request(Body) of
        {ok, Sku, Qty} ->
            case commerce_shop:quote(Shop, Sku, Qty) of
                {ok, Quote0} ->
                    Quote = Quote0#{product => Sku, qty => Qty},
                    %% first whether it can be paid in the stablecoin at all
                    case payable(Quote, Opts) of
                        {error, Why0} -> {409, #{}, #{<<"error">> => <<"not sold over x402">>, <<"reason">> => not_payable(Why0)}};
                        {ok, _} ->
                            case require(Request, Quote, Opts) of
                                {402, H, B} -> {402, H, B};
                                {paid, Payload} -> sell_paid(Payload, Shop, Quote, Sku, Qty, Opts)
                            end
                    end;
                _ -> {404, #{}, #{<<"error">> => <<"unknown product">>}}
            end;
        error -> {400, #{}, #{<<"error">> => <<"a JSON body {\"sku\", \"qty\"} is needed">>}}
    end.

%% upto: the buyer signed for Qty at most; the seller fills what it has (at least
%% one) and settles that much only
sell_paid(#{<<"accepted">> := #{<<"scheme">> := <<"upto">>}} = Payload, Shop, Quote, Sku, Qty, Opts) ->
    case maps:get(upto, opts(Opts), false) of
        false -> {402, #{<<"PAYMENT-REQUIRED">> => encode(payment_required(Quote, <<"unsupported_scheme">>, Opts))}, #{}};
        true ->
            Req = requirements(Quote, Opts#{scheme => upto}),
            Filled = min(Qty, maps:get(available, Quote, Qty)),
            case Filled >= 1 of
                false -> {409, #{}, #{<<"error">> => <<"sold_out">>}};
                true ->
                    Price = maps:get(price, Quote),
                    Order = #{order => order_id(Payload), product => Sku, qty => Filled, price => Price,
                              buyer => to_bin(from(Payload))},
                    {ok, Used} = payable(Quote#{total => Price * Filled}, Opts),
                    case commerce_shop:buy(Shop, Order, steps_upto(Payload, Req, Used)) of
                        {ok, Sale} ->
                            R = maps:get(receipt, Sale, #{}),
                            {201, #{<<"PAYMENT-RESPONSE">> => encode(R)},
                             #{<<"order">> => maps:get(order, Order), <<"product">> => Sku, <<"qty">> => Filled,
                               <<"asked">> => Qty, <<"amount">> => maps:get(<<"amount">>, R, integer_to_binary(Used))}};
                        {error, {payment_outcome_unknown, _}} ->
                            {504, #{}, #{<<"error">> => <<"payment_outcome_unknown">>, <<"order">> => maps:get(order, Order)}};
                        {busy, Ms} -> {503, #{<<"retry-after">> => integer_to_binary(max(1, Ms div 1000))}, #{<<"error">> => <<"busy">>}};
                        {error, Why} ->
                            Rs = reason(Why),
                            {402, #{<<"PAYMENT-REQUIRED">> => encode(payment_required(Quote, Rs, Opts))}, #{<<"error">> => Rs}}
                    end
            end
    end;
sell_paid(Payload, Shop, Quote, Sku, Qty, Opts) ->
    Req = requirements(Quote, Opts),
    Order = #{order => order_id(Payload), product => Sku, qty => Qty,
              price => maps:get(price, Quote), buyer => to_bin(from(Payload))},
    case commerce_shop:buy(Shop, Order, steps(Payload, Req)) of
        {ok, Sale} ->
            {201, #{<<"PAYMENT-RESPONSE">> => encode(maps:get(receipt, Sale, #{}))},
             #{<<"order">> => maps:get(order, Order), <<"product">> => Sku, <<"qty">> => Qty}};
        %% it may have been paid: no new 402 (the buyer would pay again); the order is kept for a person
        {error, {payment_outcome_unknown, _}} ->
            {504, #{}, #{<<"error">> => <<"payment_outcome_unknown">>, <<"order">> => maps:get(order, Order)}};
        {busy, Ms} -> {503, #{<<"retry-after">> => integer_to_binary(max(1, Ms div 1000))}, #{<<"error">> => <<"busy">>}};
        {error, Why} ->
            R = reason(Why),
            {402, #{<<"PAYMENT-REQUIRED">> => encode(payment_required(Quote, R, Opts))}, #{<<"error">> => R}}
    end.

order_request(Body) ->
    case catch commerce_http:json_body(Body) of
        #{<<"sku">> := S, <<"qty">> := Q} when is_binary(S), is_integer(Q), Q > 0, Q =< 10_000 -> {ok, S, Q};
        #{<<"sku">> := S} when is_binary(S) -> {ok, S, 1};
        _ -> error
    end.

%% as eSE names it: x402- and sha256(lowercase(from) ":" nonce)
order_id(#{<<"payload">> := #{<<"authorization">> := #{<<"from">> := F, <<"nonce">> := N}}}) ->
    <<"x402-", (binary:encode_hex(crypto:hash(sha256, [string:lowercase(F), ":", N]), lowercase))/binary>>;
order_id(#{<<"payload">> := #{<<"permit2Authorization">> := #{<<"from">> := F, <<"nonce">> := N}}}) ->
    <<"x402-", (binary:encode_hex(crypto:hash(sha256, [string:lowercase(F), ":permit2:", N]), lowercase))/binary>>;
order_id(_) -> <<"x402-", (binary:encode_hex(crypto:strong_rand_bytes(16), lowercase))/binary>>.

not_payable({currency_not_payable, C}) -> <<"currency ", C/binary, " is not paid in this stablecoin">>;
not_payable(too_precise) -> <<"priced more precisely than the stablecoin can pay">>;
not_payable(W) -> reason(W).

reason({_, B}) when is_binary(B) -> B;
reason(sold_out) -> <<"sold_out">>;
reason(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

to_bin(B) when is_binary(B) -> B;
to_bin(_) -> <<>>.

%% -- wire ------------------------------------------------------------------------------------

-spec encode(map()) -> binary().
encode(M) -> commerce_b64:std(json:encode(M)).

-spec decode(binary()) -> map().
decode(B) -> json:decode(commerce_b64:unstd(string:trim(B))).

%% -- buyer -------------------------------------------------------------------------------------

%% Make a request, paying when asked to. Opts:
%%   signer       {Mod, Opts} (commerce_signer): signs the EIP-712 transfer; eagent holds no key
%%   payload_signer  fun(Accepted, Resource) -> {ok, PaymentPayload}: instead of signer, one
%%                that makes the whole payload (eSE's ese_signer contract)
%%   account      the payer's address (the signer's)
%%   max_amount   at most this many atomic units for one payment (required)
%%   pay_to       [addresses] the payee must be one of (optional)
%%   approve      fun(Requirements) -> ok | {error, Why}: a person's or a policy's yes (optional)
%%   headers, timeout
%% -> {ok, Status, Body, Settlement | none} | {error, Why}
-spec pay(atom(), string(), none | {json, term()}, map()) -> {ok, integer(), term(), map() | none} | {error, term()}.
pay(Method, Url, Body, Opts) ->
    Headers = maps:get(headers, Opts, []),
    T = maps:get(timeout, Opts, 60_000),
    case commerce_http:call(Method, Url, Headers, Body, T) of
        {ok, 402, H, _} ->
            case maps:find(<<"payment-required">>, H) of
                error -> {error, no_payment_required_header};
                {ok, PR} ->
                    PaymentRequired = decode(PR),
                    case choose(maps:get(<<"accepts">>, PaymentRequired, []), Opts) of
                        {ok, Req} ->
                            case sign(PaymentRequired, Req, Opts) of
                                {ok, Payload} ->
                                    case commerce_http:call(Method, Url, [{"payment-signature", binary_to_list(encode(Payload))}
                                                                         | Headers], Body, T) of
                                        {ok, S, H2, B2} ->
                                            Settle = case maps:find(<<"payment-response">>, H2) of
                                                {ok, R} -> decode(R);
                                                error -> none
                                            end,
                                            case S of
                                                402 -> {error, {payment_refused, Settle, commerce_http:json_body(B2)}};
                                                %% signed and sent: a server error may come after the money moved
                                                _ when S >= 500 -> {error, {outcome_unknown, {http, S, commerce_http:json_body(B2)}}};
                                                _ -> {ok, S, commerce_http:json_body(B2), Settle}
                                            end;
                                        %% the payment was sent and its answer lost: it may have been taken
                                        {error, Why} -> {error, {outcome_unknown, Why}}
                                    end;
                                E -> E
                            end;
                        E -> E
                    end
            end;
        {ok, S, _, B} -> {ok, S, commerce_http:json_body(B), none};
        E -> E
    end.

%% A transfer the sender starts itself (a seller's refund): Amount atomic units of
%% the stablecoin to To, signed by the sender's own signer (its key outside
%% eagent) and settled as an x402 payment would be (the facilitator, or the
%% local ledger). Test networks only.
%%   Opts: signer, account (the sender's address), network (default Base Sepolia), asset
%% -> {ok, Transaction} | {unknown, Why} (it may have gone through) | {error, Why}
-spec transfer(binary(), pos_integer(), map()) -> {ok, binary()} | {unknown, term()} | {error, term()}.
transfer(To, Amount, Opts) ->
    O = opts(Opts),
    Network = maps:get(network, O),
    case lists:member(Network, commerce_rails:networks()) of
        false -> {error, {not_a_test_network, Network}};
        true ->
            Req = #{<<"scheme">> => <<"exact">>, <<"network">> => Network, <<"amount">> => integer_to_binary(Amount),
                    <<"asset">> => maps:get(asset, O), <<"payTo">> => To, <<"maxTimeoutSeconds">> => 300,
                    <<"extra">> => maps:get(extra, O)},
            case sign(#{<<"resource">> => null}, Req, Opts) of
                {ok, Payload} ->
                    case catch settle(Payload, Req) of
                        #{<<"success">> := true, <<"transaction">> := Tx} -> {ok, Tx};
                        #{<<"errorReason">> := R} when R =:= <<"settlement_pending">>; R =:= <<"settlement_unknown">> -> {unknown, R};
                        #{<<"errorReason">> := R} -> {error, R};
                        Other -> {unknown, Other}
                    end;
                E -> E
            end
    end.

%% the first requirement of the scheme asked (opts scheme: exact, the default, or
%% upto) on a network allowed here, within the limits (upto: its most)
choose(Accepts, Opts) ->
    Max = maps:get(max_amount, Opts),
    Payees = [string:lowercase(P) || P <- maps:get(pay_to, Opts, [])],
    Scheme = atom_to_binary(maps:get(scheme, Opts, exact)),
    Ok = [R || #{<<"scheme">> := Sc, <<"network">> := N, <<"amount">> := A, <<"payTo">> := P} = R <- Accepts,
               Sc =:= Scheme,
               lists:member(N, commerce_rails:networks()),
               binary_to_integer(A) =< Max,
               Payees =:= [] orelse lists:member(string:lowercase(P), Payees)],
    case Ok of
        [] -> {error, {no_acceptable_requirement, [maps:with([<<"scheme">>, <<"network">>, <<"amount">>], R) || R <- Accepts]}};
        [R | _] ->
            case maps:get(approve, Opts, fun(_) -> ok end) of
                F when is_function(F, 1) -> case F(R) of ok -> {ok, R}; E -> E end
            end
    end.

%% a signer that makes the whole payload (eSE's ese_signer:sign/3 contract):
%% used as it is, unless what it signed is not what was asked
sign(PaymentRequired, Req, #{payload_signer := F}) when is_function(F, 2) ->
    case F(Req, maps:get(<<"resource">>, PaymentRequired, null)) of
        {ok, #{<<"accepted">> := _} = P} ->
            case matches(P, Req) of
                true -> {ok, P};
                false -> {error, signed_something_else}
            end;
        {ok, _} -> {error, bad_payload_from_signer};
        E -> E
    end;
sign(PaymentRequired, #{<<"scheme">> := <<"exact">>, <<"network">> := <<"eip155:", C/binary>>, <<"payTo">> := To, <<"amount">> := A,
                        <<"asset">> := Asset, <<"maxTimeoutSeconds">> := MaxT} = Req, Opts) ->
    Now = erlang:system_time(second),
    Extra = maps:get(<<"extra">>, Req, #{}),
    Auth = #{<<"from">> => maps:get(account, Opts), <<"to">> => To, <<"value">> => A,
             <<"validAfter">> => integer_to_binary(Now - 600), <<"validBefore">> => integer_to_binary(Now + MaxT),
             <<"nonce">> => <<"0x", (binary:encode_hex(crypto:strong_rand_bytes(32), lowercase))/binary>>},
    Domain = #{name => maps:get(<<"name">>, Extra, <<"USDC">>), version => maps:get(<<"version">>, Extra, <<"2">>),
               chainId => binary_to_integer(C), verifyingContract => Asset},
    case commerce_signer:sign_typed_data(maps:get(signer, Opts), commerce_eip712:transfer_typed_data(Domain, Auth),
                                         maps:get(account, Opts)) of
        {ok, Sig} ->
            {ok, #{<<"x402Version">> => ?VERSION, <<"resource">> => maps:get(<<"resource">>, PaymentRequired, null),
                   <<"accepted">> => Req, <<"payload">> => #{<<"signature">> => Sig, <<"authorization">> => Auth}}};
        E -> E
    end;
sign(PaymentRequired, #{<<"scheme">> := <<"upto">>, <<"network">> := <<"eip155:", C/binary>>, <<"payTo">> := To,
                        <<"amount">> := A, <<"asset">> := Asset, <<"maxTimeoutSeconds">> := MaxT,
                        <<"extra">> := #{<<"facilitatorAddress">> := Fac}} = Req, Opts) ->
    Now = erlang:system_time(second),
    Auth = #{<<"from">> => maps:get(account, Opts),
             <<"permitted">> => #{<<"token">> => Asset, <<"amount">> => A},
             <<"spender">> => ?UPTO_PROXY,
             <<"nonce">> => integer_to_binary(binary:decode_unsigned(crypto:strong_rand_bytes(32))),
             <<"deadline">> => integer_to_binary(Now + MaxT),
             <<"witness">> => #{<<"to">> => To, <<"facilitator">> => Fac, <<"validAfter">> => <<"0">>}},
    case commerce_signer:sign_typed_data(maps:get(signer, Opts), commerce_eip712:upto_typed_data(binary_to_integer(C), Auth, #{}),
                                         maps:get(account, Opts)) of
        {ok, Sig} ->
            {ok, #{<<"x402Version">> => ?VERSION, <<"resource">> => maps:get(<<"resource">>, PaymentRequired, null),
                   <<"accepted">> => Req, <<"payload">> => #{<<"signature">> => Sig, <<"permit2Authorization">> => Auth}}};
        E -> E
    end;
%% AVERa on an Averato network: an authorization the signer can read and the gateway settles
%% (commerce_avera); the signer applies its limits to it
sign(PaymentRequired, #{<<"scheme">> := <<"exact">>, <<"network">> := <<"averato:", _/binary>>} = Req, Opts) ->
    Auth = commerce_avera:authorization(Req, maps:get(account, Opts),
                                        #{reference => case maps:get(<<"resource">>, PaymentRequired, null) of
                                                           #{<<"url">> := U} -> U;
                                                           _ -> null
                                                       end}),
    %% one that cannot be written unambiguously (a `|` in a field) is never sent to be signed
    case commerce_avera:signing_input(Auth) of
        {error, _} = NotSignable -> NotSignable;
        {ok, _} ->
            case commerce_signer:sign_authorization(maps:get(signer, Opts), Auth, maps:get(account, Opts)) of
                {ok, Sig} ->
                    {ok, #{<<"x402Version">> => ?VERSION, <<"resource">> => maps:get(<<"resource">>, PaymentRequired, null),
                           <<"accepted">> => Req, <<"payload">> => #{<<"signature">> => Sig, <<"authorization">> => Auth}}};
                E -> E
            end
    end;
sign(_, Req, _) -> {error, {unsupported_network, maps:get(<<"network">>, Req, null)}}.

opts(Opts) ->
    Env = case application:get_env(commerce, x402) of {ok, M} when is_map(M) -> M; _ -> #{} end,
    maps:merge(maps:merge(#{network => <<"eip155:84532">>, asset => ?USDC, max_timeout_s => 120, asset_decimals => 6,
                            currencies => [<<"USDC">>, <<"USD">>],
                            extra => #{<<"name">> => <<"USDC">>, <<"version">> => <<"2">>}, pay_to => null}, Env), Opts).
