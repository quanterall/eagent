-module(eagent_ext_test_ext).
-behaviour(eagent_ext).
-export([extension/0, run/2, valid/1, approved/1, rejected/1]).

%% A domain of its own, for eagent_ext_tests: as Antodon's would register itself.
extension() ->
    #{tools => [{ext_echo, #{<<"name">> => <<"ext_echo">>, <<"description">> => <<"echoes">>,
                             <<"parameters">> => #{<<"type">> => <<"object">>, <<"properties">> => #{}}},
                 {?MODULE, run}}],
      approval_kinds => [{<<"action">>, ?MODULE}],
      profile_sections => [{<<"firewall">>, {?MODULE, valid}, <<"a list of rules">>}],
      public_prefixes => [<<"/ext-public/">>],
      client_paths => [{[<<"api">>, <<"ext">>], [<<"GET">>]}],
      routes => [{"/ext/:x", cowboy_static, []}]}.

run(ext_echo, Args) -> {ok, Args}.
valid(V) -> is_list(V).
approved(A) -> {ok, #{done => A}}.
rejected(_) -> ok.
