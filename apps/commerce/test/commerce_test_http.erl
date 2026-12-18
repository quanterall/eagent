%%% commerce_test_http.erl — a cowboy handler for the tests: a request as eSE's
%%% transports hand it over (#{method, path, headers, body}) to a fun, its
%%% {Status, Headers, Body} as the answer.
-module(commerce_test_http).
-export([init/2]).

init(Req0, Fun) ->
    {ok, Body, Req1} = read(Req0, <<>>),
    R = #{method => cowboy_req:method(Req1), path => cowboy_req:path(Req1),
          headers => cowboy_req:headers(Req1), body => Body},
    {Status, Headers, Out} = Fun(R),
    Bin = case Out of B when is_binary(B) -> B; M -> iolist_to_binary(json:encode(M)) end,
    H = maps:from_list([{string:lowercase(K), V} || {K, V} <- maps:to_list(Headers)]),
    {ok, cowboy_req:reply(Status, maps:merge(#{<<"content-type">> => <<"application/json">>}, H), Bin, Req1), Fun}.

read(Req, Acc) ->
    case cowboy_req:read_body(Req) of
        {ok, D, R} -> {ok, <<Acc/binary, D/binary>>, R};
        {more, D, R} -> read(R, <<Acc/binary, D/binary>>)
    end.
