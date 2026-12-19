%% commerce_admin_handler.erl — what an instance sells and buys, for its owner
%% and the dashboard (eagent_commerce), and the decisions only a person makes:
%%
%%   GET  /api/profiles/:id/commerce     (/api/v1/instances/:id/commerce): catalog, stock,
%%        sales, orders whose payment may have gone through (unknown), purchases
%%   POST /api/profiles/:id/commerce/orders/:order       {"outcome": "paid" | "not_paid", "note"?, "by"?}
%%        a sale whose payment's answer was lost: paid (the sale recorded) or not (let go)
%%   GET  /api/eagents/commerce (/api/v1/commerce): every instance that sells or buys, with a summary
%%   GET  /api/eagents/commerce/{sales,purchases}.csv ?from=&to=&instance= (/api/v1/commerce/...): for accounting
%%   POST /api/profiles/:id/commerce/products/:sku {"price"?, "stock"?, "name"?}: a person's change, at once
%%   POST /api/profiles/:id/commerce/purchases/:purchase {"outcome": "paid" | "not_paid", "note"?, "by"?}
%%        a purchase whose outcome was unknown: paid, or failed (no longer counted toward the day)
%%   POST /api/profiles/:id/commerce/refunds/:order {"reason", "amount"?, "restock"?, "transaction"?, "by"?}
%%        money back for a sale, the way it was paid (eagent_commerce:refund/3)
%%
%% Decided from the chain (a block explorer), never by trying again. A client
%% token reaches its own instances only (nova_auth).
-module(commerce_admin_handler).
-export([init/2]).

init(Req0, State) ->
    Id = cowboy_req:binding(id, Req0),
    Kind0 = case State of all -> all; csv -> csv; _ -> cowboy_req:binding(kind, Req0) end,
    {Status, Body, Req} = case {cowboy_req:method(Req0), Kind0} of
        {<<"GET">>, undefined} ->
            case eagent_commerce:overview(Id) of
                {ok, O} -> {200, O, Req0};
                {error, not_found} -> {404, #{<<"error">> => <<"no such instance">>}, Req0}
            end;
        %% /api/eagents/commerce/{sales,purchases}.csv: for accounting
        {<<"GET">>, csv} -> csv(cowboy_req:binding(what, Req0), Req0);
        %% /api/eagents/commerce (/api/v1/commerce): every instance's, for the dashboard's commerce page
        {<<"GET">>, all} ->
            Scope = case nova_auth:client(Req0) of #{prefix := P} -> {prefix, P}; _ -> all end,
            %% every node's instances (in a cluster, each node keeps its own)
            Peers = lists:append([L || {_, L} <- eagent_cluster:on_peers(eagent_commerce, all, [Scope]), is_list(L)]),
            {200, #{<<"instances">> => eagent_commerce:all(Scope) ++ Peers}, Req0};
        %% a person changes what an instance sells: at once (no approval: they are the one deciding)
        {<<"POST">>, <<"products">>} ->
            {ok, B, Req1} = eagent_cluster_route:read_body(Req0),
            product(Id, cowboy_req:binding(item, Req1), B, Req1);
        {<<"POST">>, <<"refunds">>} ->
            {ok, B, Req1} = eagent_cluster_route:read_body(Req0),
            refund(Id, cowboy_req:binding(item, Req1), B, Req1);
        {<<"POST">>, Kind} when Kind =:= <<"orders">>; Kind =:= <<"purchases">> ->
            {ok, B, Req1} = eagent_cluster_route:read_body(Req0),
            decide(Id, Kind, cowboy_req:binding(item, Req1), B, Req1);
        _ -> {405, #{<<"error">> => <<"method not allowed">>}, Req0}
    end,
    case Body of
        {csv, Name, Data} ->
            {ok, cowboy_req:reply(Status, #{<<"content-type">> => <<"text/csv; charset=utf-8">>,
                                            <<"content-disposition">> => <<"attachment; filename=\"", Name/binary, "\"">>}, Data, Req), State};
        _ -> {ok, cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Body), Req), State}
    end.

%% ?from=YYYY-MM-DD&to=YYYY-MM-DD (to: its whole day), ?instance=: sales or purchases, every one
csv(What0, Req) ->
    Qs = maps:from_list(cowboy_req:parse_qs(Req)),
    Day = fun(K, Add) ->
              case maps:get(K, Qs, <<>>) of
                  <<Y:4/binary, "-", M:2/binary, "-", D:2/binary>> ->
                      calendar:rfc3339_to_system_time(binary_to_list(<<Y/binary, "-", M/binary, "-", D/binary, "T00:00:00Z">>),
                                                      [{unit, millisecond}]) + Add;
                  _ -> undefined
              end
          end,
    Scope = case {nova_auth:client(Req), maps:get(<<"instance">>, Qs, <<>>)} of
        {#{prefix := P}, I} when I =/= <<>> -> case eagent_scope:match({prefix, P}, I) of true -> {instance, I}; false -> {instance, <<>>} end;
        {#{prefix := P}, _} -> {prefix, P};
        {_, I} when I =/= <<>> -> {instance, I};
        _ -> all
    end,
    case What0 of
        W when W =:= <<"sales.csv">>; W =:= <<"purchases.csv">> ->
            What = binary_to_existing_atom(hd(binary:split(W, <<".">>))),
            {200, {csv, W, eagent_commerce:csv(What, Scope, {Day(<<"from">>, 0), Day(<<"to">>, 86_400_000 - 1)})}, Req};
        _ -> {404, #{<<"error">> => <<"sales.csv or purchases.csv">>}, Req}
    end.

decide(Id, Kind, Item, B, Req) ->
    case catch jsx:decode(B, [return_maps]) of
        #{<<"outcome">> := O} = M when O =:= <<"paid">>; O =:= <<"not_paid">> ->
            Who = #{by => by(M, Req), note => maps:get(<<"note">>, M, null)},
            Outcome = binary_to_existing_atom(O),
            R = case Kind of
                <<"orders">> -> eagent_commerce:resolve_order(Id, Item, Outcome, Who);
                <<"purchases">> -> eagent_commerce:resolve_purchase(Id, Item, Outcome, Who)
            end,
            case R of
                {ok, Done} -> {200, maps:from_list([{atom_to_binary(K), V} || {K, V} <- maps:to_list(Done)]), Req};
                {error, not_found} -> {404, #{<<"error">> => <<"no such order or purchase awaiting a decision">>}, Req};
                {error, not_unknown} -> {409, #{<<"error">> => <<"its outcome is known: nothing to decide">>}, Req}
            end;
        _ -> {400, #{<<"error">> => <<"{\"outcome\": \"paid\" | \"not_paid\", \"note\"?} is needed">>}, Req}
    end.

refund(Id, Order, B, Req) ->
    case catch jsx:decode(B, [return_maps]) of
        #{<<"reason">> := Why} = M when is_binary(Why), Why =/= <<>> ->
            Ok = lists:all(fun({<<"amount">>, V}) -> is_integer(V) andalso V > 0;
                              ({<<"restock">>, V}) -> is_integer(V) andalso V >= 0;
                              ({<<"transaction">>, V}) -> is_binary(V) andalso byte_size(V) =< 200;
                              (_) -> true end, maps:to_list(M)),
            case Ok of
                false -> {400, #{<<"error">> => <<"amount (above 0), restock (0 or more), transaction (text)">>}, Req};
                true ->
                    R = maps:from_list([{binary_to_atom(K), V} || {K, V} <- maps:to_list(maps:with([<<"amount">>, <<"restock">>, <<"transaction">>], M))]),
                    case eagent_commerce:refund(Id, Order, R#{reason => Why, by => by(M, Req)}) of
                        {ok, Sale} -> {200, maps:from_list([{atom_to_binary(K), V} || {K, V} <- maps:to_list(Sale), K =/= refunding]), Req};
                        {error, <<"no such sale">> = E} -> {404, #{<<"error">> => E}, Req};
                        {error, E} -> {409, #{<<"error">> => E}, Req}
                    end
            end;
        _ -> {400, #{<<"error">> => <<"{\"reason\": \"...\", \"amount\"?, \"restock\"?, \"transaction\"?} is needed">>}, Req}
    end.

product(Id, Sku, B, Req) ->
    case catch jsx:decode(B, [return_maps]) of
        #{} = M ->
            Change = maps:with([<<"name">>, <<"price">>, <<"stock">>], M),
            Ok = map_size(Change) > 0 andalso
                 lists:all(fun({<<"name">>, V}) -> is_binary(V) andalso V =/= <<>>;
                              ({<<"price">>, V}) -> is_integer(V) andalso V > 0;
                              ({<<"stock">>, V}) -> is_integer(V) andalso V >= 0 end, maps:to_list(Change)),
            case Ok of
                false -> {400, #{<<"error">> => <<"price (above 0), stock (0 or more) or name to change">>}, Req};
                true ->
                    case eagent_commerce:execute(#{<<"op">> => <<"sell">>, <<"instance">> => Id, <<"sku">> => Sku,
                                                   <<"change">> => Change, <<"by">> => by(M, Req)}) of
                        {ok, P} -> {200, P, Req};
                        {error, Why} when is_binary(Why) -> {400, #{<<"error">> => Why}, Req}
                    end
            end;
        _ -> {400, #{<<"error">> => <<"a JSON object is needed">>}, Req}
    end.

by(M, Req) ->
    case nova_auth:person(Req) of
        P when is_binary(P) -> P;
        _ -> case maps:get(<<"by">>, M, undefined) of B when is_binary(B), B =/= <<>> -> B; _ -> <<"operator">> end
    end.
