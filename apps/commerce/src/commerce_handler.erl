%% commerce_handler.erl — what an instance sells, served to buyers (people's
%% agents, other eagents, the swarm engine) over the protocol they choose:
%%
%%   GET  /commerce/:instance                      its catalog, for buyers finding suppliers: products, price,
%%                                                 what is available, and where to buy over each protocol
%%   POST /commerce/:instance/x402                 {"sku", "qty"}: 402, then PAYMENT-SIGNATURE (commerce_x402:sell/3)
%%   POST /commerce/:instance/mpp                  {"sku", "qty"}: 402, then Authorization: Payment (commerce_mpp:sell/3)
%%   *    /commerce/:instance/acp/checkout_sessions[/...]   ACP (commerce_acp:handle/2)
%%   *    /commerce/:instance/ucp/.well-known/ucp, /checkout-sessions[/...]   UCP (commerce_ucp:handle/2)
%%
%% No eagent token: a buyer pays, and the payment is checked (nova_auth leaves
%% /commerce/ open). Only for an instance whose profile has commerce.sell,
%% and only the protocols it lists. Sold from its own shop (eagent_commerce).
-module(commerce_handler).
-export([init/2]).

-define(MAX_BODY, 1_000_000).

init(Req0, catalog) ->
    Inst = cowboy_req:binding(instance, Req0),
    {Status, Out} = case cowboy_req:method(Req0) of
        <<"GET">> ->
            case eagent_commerce:public_catalog(Inst) of
                {ok, C} ->
                    {200, C#{<<"protocols">> => [#{<<"protocol">> => P, <<"url">> => base(Req0, Inst, P)}
                                                 || P <- maps:get(<<"protocols">>, C)]}};
                {error, Why} -> {404, #{<<"error">> => Why}}
            end;
        _ -> {405, #{<<"error">> => <<"GET only">>}}
    end,
    {ok, cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Out), Req0), catalog};
init(Req0, State) ->
    Inst = cowboy_req:binding(instance, Req0),
    Proto = cowboy_req:binding(protocol, Req0),
    {ok, Body, Req1} = read(Req0, <<>>),
    R = #{method => cowboy_req:method(Req1), path => cowboy_req:path(Req1), headers => cowboy_req:headers(Req1), body => Body},
    {Status, Headers, Out} =
        case eagent_commerce:sell_opts(Inst, Proto) of
            {error, Why} -> {404, #{}, #{<<"error">> => Why}};
            {ok, Opts} ->
                Shop = maps:get(shop, Opts),
                case Proto of
                    %% the instance's own network and asset when its profile names them (AVERa: commerce_avera)
                    <<"x402">> -> commerce_x402:sell(R, Shop, maps:merge(maps:with([network, asset, currencies, asset_decimals, extra], Opts),
                                                                         #{pay_to => maps:get(pay_to, Opts), upto => maps:get(upto, Opts),
                                                                           resource_base => base(Req1, Inst, Proto)}));
                    <<"mpp">> -> commerce_mpp:sell(R, Shop, Opts#{method => hd(maps:get(methods, Opts))});
                    <<"acp">> -> commerce_acp:handle(R, Opts#{base => <<"/commerce/", Inst/binary, "/acp">>});
                    <<"ucp">> -> commerce_ucp:handle(R, Opts#{endpoint => base(Req1, Inst, Proto)})
                end
        end,
    H = maps:from_list([{string:lowercase(K), V} || {K, V} <- maps:to_list(Headers)]),
    Bin = case Out of B when is_binary(B) -> B; M -> jsx:encode(M) end,
    {ok, cowboy_req:reply(Status, maps:merge(#{<<"content-type">> => <<"application/json">>}, H), Bin, Req1), State}.

base(Req, Inst, Proto) ->
    iolist_to_binary([cowboy_req:scheme(Req), "://", cowboy_req:host(Req), ":", integer_to_binary(cowboy_req:port(Req)),
                      "/commerce/", Inst, "/", Proto]).

read(Req0, Acc) ->
    case eagent_cluster_route:read_body(Req0) of
        {_, D, Req1} when byte_size(Acc) + byte_size(D) > ?MAX_BODY -> {ok, <<>>, Req1};
        {ok, D, Req1} -> {ok, <<Acc/binary, D/binary>>, Req1};
        {more, D, Req1} -> read(Req1, <<Acc/binary, D/binary>>)
    end.
