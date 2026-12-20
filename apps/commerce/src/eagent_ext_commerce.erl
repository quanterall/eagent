-module(eagent_ext_commerce).
-behaviour(eagent_ext).
-export([extension/0, approved/1, rejected/1]).

%% Commerce as an extension of eAgent's core (eagent_ext): what instances sell and buy
%% (eagent_commerce, apps/commerce): its tools, its approval kind, its profile section,
%% the buyers' and the dashboard's routes, and its process.
extension() ->
    #{tools => [{N, S, {eagent_commerce, tool}} || N := S <- eagent_commerce:schemas()],
      approval_kinds => [{<<"commerce">>, ?MODULE}],
      profile_sections =>
          [{<<"commerce">>, {eagent_commerce, valid},
            <<"{sell?: {catalog: [{sku, price, name?, currency?, decimals?, stock?}], protocols?, pay_to?, merchant?}, "
              "buy?: {signer: {url, token_env?}, account?, sellers: [{name, url, protocol}], "
              "limits: {currency: {per_purchase, per_day}}, auto_approve_below?}}">>}],
      routes =>
          [{"/api/profiles/:id/commerce",             commerce_admin_handler, []},
           {"/api/profiles/:id/commerce/:kind/:item", commerce_admin_handler, []},
           {"/commerce/:instance",                    commerce_handler,       catalog},
           {"/commerce/:instance/:protocol/[...]",    commerce_handler,       []},
           %% every instance's commerce, for the dashboard's commerce page
           {"/api/eagents/commerce",                  commerce_admin_handler, all},
           {"/api/eagents/commerce/:what",            commerce_admin_handler, csv}],
      %% buyers pay what instances sell (commerce_handler checks the payment)
      public_prefixes => [<<"/commerce/">>],
      v1_paths => [{<<"commerce">>, <<"/api/eagents/commerce">>}],
      %% a client reads its own instances' commerce (commerce_admin_handler keeps to its prefix)
      client_paths => [{[<<"api">>, <<"eagents">>, <<"commerce">>], [<<"GET">>]}],
      children => [#{id => eagent_commerce, start => {eagent_commerce, start_link, []},
                     restart => permanent, shutdown => 5000, type => worker, modules => [eagent_commerce]}]}.

%% A decided approval of kind commerce: a purchase, a change to what it sells, a new
%% seller, made only now (a purchase never paying more than the amount approved).
approved(Action) -> eagent_commerce:execute(Action).
rejected(Action) -> eagent_commerce:rejected(Action).
