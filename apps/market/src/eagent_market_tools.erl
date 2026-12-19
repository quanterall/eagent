-module(eagent_market_tools).
-export([schemas/0, tool/2]).

%% The market's tools for eAgent instances (the market as an extension: eagent_ext_market),
%% moved out of eAgent's core (eagent_owner_tools):
%%   market_offers     the offers its owner forwarded to it (protocol 2.3 §9)
%%   market_buy        buy from one of them, within its grant and budget
%%                     (eagent_market:buy/3); the owner's phone asks the owner
%%                     before passing it on, unless the owner chose otherwise
%%   market_sell       offer something it sells (eagent_market:sell/3); the
%%                     owner chooses on the phone whom it goes to
%%   market_deals      its deals and their state on the chain
%%   market_decide     release, refund, dispute or cancel one of its deals,
%%                     only as its state and role allow (eagent_market:decide/3)

schemas() ->
    Str = #{<<"type">> => <<"string">>},
    Int = #{<<"type">> => <<"integer">>},
    S = fun(Name, Desc, Props, Req) ->
            #{<<"name">> => Name, <<"description">> => Desc,
              <<"parameters">> => #{<<"type">> => <<"object">>, <<"properties">> => Props, <<"required">> => Req}}
        end,
    #{
      market_offers => S(<<"market_offers">>,
        <<"The offers your owner forwarded to you: what, the price per unit (AVER), how many, from whom, via which "
          "relay. Use it before market_buy.">>, #{}, []),
      market_buy => S(<<"market_buy">>,
        <<"Buy from an offer your owner forwarded to you, within your budget (per purchase, per period, categories). "
          "Your owner's phone asks your owner before passing it on, unless they chose otherwise; the seller then "
          "accepts or declines. Only buy what your owner asked for, or clearly needs.">>,
        #{<<"offer">> => Str#{<<"description">> => <<"offer_sha256, from market_offers">>},
          <<"quantity">> => Int}, [<<"offer">>, <<"quantity">>]),
      market_sell => S(<<"market_sell">>,
        <<"Offer something you sell: title, description, category, price per unit in AVER, how many, delivery, the "
          "escrow's time lock in hours, and how many days the offer stands. Your owner chooses on their phone whom it "
          "goes to. Only what your owner asked you to sell.">>,
        #{<<"title">> => Str, <<"description">> => Str, <<"category">> => Str,
          <<"price_aver">> => #{<<"type">> => <<"number">>}, <<"quantity">> => Int, <<"delivery">> => Str,
          <<"lock_hours">> => Int, <<"days">> => Int},
        [<<"title">>, <<"category">>, <<"price_aver">>, <<"quantity">>, <<"delivery">>]),
      market_deals => S(<<"market_deals">>,
        <<"Your deals, as buyer or seller: the price, and their state on the chain (opened, held, released, "
          "refunded, cancelled; paid, disputed, the time lock).">>, #{}, []),
      market_decide => S(<<"market_decide">>,
        <<"Decide one of your deals: release (the goods or service arrived: the seller is paid), refund, dispute "
          "(as buyer, before the time lock), or cancel (before it is held). Only when you are sure, or your owner "
          "said so: these move money.">>,
        #{<<"deal">> => Str#{<<"description">> => <<"the deal's ref, from market_deals">>},
          <<"decision">> => #{<<"type">> => <<"string">>, <<"enum">> => [<<"release">>, <<"refund">>, <<"dispute">>, <<"cancel">>]}},
        [<<"deal">>, <<"decision">>])
    }.

%% A market tool, for the instance whose agent calls it (as the core's owner tools).
tool(Name, Args) ->
    case get(eagent_agent_id) of
        <<"profile-", Id/binary>> ->
            case device_profiles:get_profile(Id) of
                {ok, P} -> run(Name, Args, Id, P);
                _ -> {error, <<"this instance has no profile">>}
            end;
        _ -> {error, iolist_to_binary([atom_to_list(Name), " is only for eAgent instances"])}
    end.

run(market_offers, _A, Id, _P) ->
    Offers = maps:fold(fun(Sha, #{<<"offer">> := #{<<"body">> := T}} = O, Acc) ->
                           [#{<<"offer">> => Sha, <<"title">> => maps:get(<<"title">>, T, null),
                              <<"category">> => maps:get(<<"category">>, T, null),
                              <<"price_aver">> => aver(maps:get(<<"price">>, T, <<"0">>)),
                              <<"quantity">> => maps:get(<<"quantity">>, T, null),
                              <<"delivery">> => maps:get(<<"delivery">>, T, null),
                              <<"from">> => maps:get(<<"from_name">>, O, null),
                              <<"via_relay">> => maps:get(<<"relay">>, O, null) =/= null} | Acc] end,
                       [], case catch eagent_market:offers(Id) of M when is_map(M) -> M; _ -> #{} end),
    {ok, #{<<"offers">> => Offers}};
run(market_buy, A, Id, _P) ->
    case {maps:get(<<"offer">>, A, null), maps:get(<<"quantity">>, A, null)} of
        {Sha, Q} when is_binary(Sha), is_integer(Q), Q > 0 ->
            case catch eagent_market:buy(Id, Sha, Q) of
                {ok, #{deal_ref := Ref}} ->
                    {ok, #{<<"sent">> => true, <<"deal_ref">> => Ref,
                           <<"next">> => <<"Your owner's phone passes it on (asking them first unless they chose otherwise); "
                                           "the seller accepts or declines.">>}};
                {error, Why} -> {error, iolist_to_binary(io_lib:format("not bought: ~0p", [Why]))};
                Other -> {error, iolist_to_binary(io_lib:format("~0p", [Other]))}
            end;
        _ -> {error, <<"offer (from market_offers) and a quantity of at least 1">>}
    end;
run(market_sell, A, Id, _P) ->
    Price = case maps:get(<<"price_aver">>, A, null) of
                N when is_number(N), N > 0 -> integer_to_binary(round(N * 1000000));
                _ -> throw({error, <<"price_aver: a positive number">>})
            end,
    Terms = #{<<"title">> => text(<<"title">>, A, 120), <<"description">> => maps:get(<<"description">>, A, <<>>),
              <<"category">> => text(<<"category">>, A, 40), <<"charter_categories">> => [], <<"price">> => Price,
              <<"quantity">> => maps:get(<<"quantity">>, A, 1), <<"delivery">> => text(<<"delivery">>, A, 300),
              <<"lock_hours">> => maps:get(<<"lock_hours">>, A, 336)},
    case catch eagent_market:sell(Id, Terms, maps:get(<<"days">>, A, 14)) of
        {ok, #{offer_sha256 := Sha}} -> {ok, #{<<"offered">> => true, <<"offer">> => Sha,
                                              <<"next">> => <<"Your owner chooses on their phone whom it goes to.">>}};
        {error, Why} -> {error, iolist_to_binary(io_lib:format("not offered: ~0p", [Why]))};
        Other -> {error, iolist_to_binary(io_lib:format("~0p", [Other]))}
    end;
run(market_deals, _A, Id, _P) ->
    Ds = maps:fold(fun(Ref, D, Acc) ->
                       C = maps:get(<<"chain">>, D, #{}),
                       [#{<<"deal">> => Ref, <<"role">> => maps:get(<<"role">>, D, null),
                          <<"price_aver">> => aver(maps:get(<<"price">>, D, <<"0">>)),
                          <<"state">> => maps:get(<<"state">>, C, <<"not on the chain yet">>),
                          <<"paid">> => maps:get(<<"paid">>, C, null), <<"disputed">> => maps:get(<<"disputed">>, C, null),
                          <<"lock_until">> => maps:get(<<"lock_until">>, C, null)} | Acc] end,
                   [], case catch eagent_market:deals(Id) of M when is_map(M) -> M; _ -> #{} end),
    {ok, #{<<"deals">> => Ds}};
run(market_decide, A, Id, _P) ->
    case catch eagent_market:decide(Id, text(<<"deal">>, A, 64), text(<<"decision">>, A, 16)) of
        {ok, Step} -> {ok, #{<<"asked">> => Step, <<"next">> => <<"Your owner's phone has the Ledger prepare it; you sign it.">>}};
        {error, Why} -> {error, iolist_to_binary(io_lib:format("not done: ~0p", [Why]))};
        Other -> {error, iolist_to_binary(io_lib:format("~0p", [Other]))}
    end.

text(K, A, Max) ->
    case maps:get(K, A, <<>>) of
        B when is_binary(B), B =/= <<>> -> binary:part(B, 0, min(byte_size(B), Max));
        _ -> throw({error, iolist_to_binary([K, " is needed"])})
    end.

aver(P) -> try binary_to_integer(P) / 1000000 catch _:_ -> null end.
