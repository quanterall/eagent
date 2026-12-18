%% commerce_jcs.erl — the JSON Canonicalization Scheme (RFC 8785): members
%% sorted by their UTF-16 code units, no whitespace, numbers as ECMAScript
%% writes them. MPP binds its challenges to the JCS of the request; UCP's AP2
%% extension signs the JCS of the checkout.
-module(commerce_jcs).
-export([encode/1]).

-spec encode(term()) -> binary().
encode(T) -> iolist_to_binary(enc(T)).

enc(M) when is_map(M) ->
    Keys = lists:sort(fun(A, B) -> utf16(A) =< utf16(B) end, [key(K) || K <- maps:keys(M)]),
    Vals = maps:from_list([{key(K), V} || {K, V} <- maps:to_list(M)]),
    [${, lists:join($,, [[json:encode(K), $:, enc(maps:get(K, Vals))] || K <- Keys]), $}];
enc(L) when is_list(L) -> [$[, lists:join($,, [enc(X) || X <- L]), $]];
enc(true) -> <<"true">>;
enc(false) -> <<"false">>;
enc(null) -> <<"null">>;
enc(B) when is_binary(B) -> json:encode(B);
enc(A) when is_atom(A) -> json:encode(atom_to_binary(A));
enc(I) when is_integer(I) -> integer_to_binary(I);
enc(F) when is_float(F) ->
    %% ECMAScript: integral values without a fraction, otherwise the shortest round trip
    case F == trunc(F) andalso abs(F) < 1.0e21 of
        true -> integer_to_binary(trunc(F));
        false -> float_to_binary(F, [short])
    end.

key(K) when is_binary(K) -> K;
key(K) when is_atom(K) -> atom_to_binary(K).

utf16(B) -> unicode:characters_to_binary(B, utf8, {utf16, big}).
