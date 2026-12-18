%% commerce_sdjwt.erl — SD-JWT (RFC 9901) and Delegate SD-JWT chains
%% (draft-ietf-oauth-delegate-sd-jwt-00), as AP2's mandates are written:
%%
%%   <issuer JWT>~<disclosures>~~<KB-SD-JWT 1>~<its disclosures>~~ ... [~<KB-JWT>]
%%
%% The first SD-JWT is checked with the issuer's key (the user, or a trusted
%% agent provider); each KB-SD-JWT after it with the `cnf` key of the payload
%% before it, and bound to it by sd_hash (or issuer_jwt_hash). A KB-SD-JWT's
%% payload is its one disclosed `delegate_payload` element. verify/2 gives
%% the processed payloads in order: an open mandate, then the closed one.
-module(commerce_sdjwt).
-export([verify/2, split/1, sd_hash/1, digest/1, disclose/2, make_disclosure/2, make_disclosure/3]).

-type group() :: #{jwt := binary(), disclosures := [binary()]}.

%% Opts: issuer_key => Jwk | fun((Header, Payload) -> {ok, Jwk} | error) (the
%% first SD-JWT's key), now => unix seconds (default now), aud, nonce (of a
%% final KB-JWT, when checked), key_binding => required | optional (default optional).
-spec verify(binary(), map()) -> {ok, #{payloads := [map()], kb := map() | none}} | {error, term()}.
verify(Token, Opts) ->
    try
        {Groups, Kb} = split(Token),
        Now = maps:get(now, Opts, erlang:system_time(second)),
        [First | Rest] = Groups,
        P0 = check_issuer(First, Opts, Now),
        {Payloads, Last} = lists:foldl(fun(G, {Acc, Prev}) ->
                                           P = check_delegate(G, Prev, hd(Acc), Now),
                                           {[P | Acc], G}
                                       end, {[P0], First}, Rest),
        KbClaims = case {Kb, maps:get(key_binding, Opts, optional)} of
            {none, required} -> throw(key_binding_required);
            {none, _} -> none;
            {KbJwt, _} -> check_kb(KbJwt, Last, hd(Payloads), Opts, Now)
        end,
        {ok, #{payloads => lists:reverse(Payloads), kb => KbClaims}}
    catch
        throw:Why -> {error, Why};
        error:{badmatch, _} -> {error, malformed_sd_jwt};
        error:function_clause -> {error, malformed_sd_jwt}
    end.

%% The groups of a (delegate) SD-JWT and its final KB-JWT, if any.
-spec split(binary()) -> {[group()], binary() | none}.
split(Token) ->
    Parts = binary:split(Token, <<"~">>, [global]),
    {Body, Kb} = case lists:last(Parts) of
        <<>> -> {lists:droplast(Parts), none};
        Last -> {lists:droplast(Parts), Last}
    end,
    {groups(Body, []), Kb}.

groups([], Acc) -> lists:reverse(Acc);
groups([Jwt | Rest], Acc) ->
    {Ds, Rest1} = lists:splitwith(fun(X) -> X =/= <<>> end, Rest),
    Rest2 = case Rest1 of [<<>> | R] -> R; [] -> [] end,
    groups(Rest2, [#{jwt => Jwt, disclosures => Ds} | Acc]).

%% sd_hash of a group: over "<JWT>~<D1>~...~<Dn>~" (RFC 9901 §4.3.1), sha-256.
-spec sd_hash(group()) -> binary().
sd_hash(#{jwt := J, disclosures := Ds}) ->
    commerce_b64:url(crypto:hash(sha256, [J, <<"~">>, [[D, <<"~">>] || D <- Ds]])).

%% a disclosure's digest
-spec digest(binary()) -> binary().
digest(Disclosure) -> commerce_b64:url(crypto:hash(sha256, Disclosure)).

%% For issuing in tests and by external signers: [salt, name, value] / [salt, value].
-spec make_disclosure(binary(), term()) -> binary().
make_disclosure(Salt, Value) -> commerce_b64:url(json:encode([Salt, Value])).
-spec make_disclosure(binary(), binary(), term()) -> binary().
make_disclosure(Salt, Name, Value) -> commerce_b64:url(json:encode([Salt, Name, Value])).

%% -- the checks ---------------------------------------------------------------------

check_issuer(#{jwt := Jwt} = G, Opts, Now) ->
    {ok, H, _} = commerce_jws:decode(Jwt),
    {ok, _, P} = commerce_jws:decode(Jwt),
    Key = case maps:get(issuer_key, Opts, undefined) of
        F when is_function(F, 2) -> case F(H, P) of {ok, K} -> K; _ -> throw(unknown_issuer) end;
        #{} = K -> K;
        undefined -> throw(unknown_issuer)
    end,
    Payload = signed(Jwt, Key),
    Claims = case maps:is_key(<<"delegate_payload">>, Payload) of
        %% an issuer JWT may itself carry its claims as a delegate payload (AP2's agent provider)
        true -> maps:merge(maps:with([<<"iat">>, <<"aud">>, <<"nonce">>], Payload),
                           one_delegate(disclose(Payload, maps:get(disclosures, G))));
        false -> disclose(Payload, maps:get(disclosures, G))
    end,
    fresh(Claims, Now).

check_delegate(#{jwt := Jwt} = G, Prev, PrevPayload, Now) ->
    Key = cnf_key(PrevPayload),
    {ok, H, _} = commerce_jws:decode(Jwt),
    lists:member(maps:get(<<"typ">>, H, undefined), [<<"kb+sd-jwt">>, <<"kb-sd-jwt+kb">>])
        orelse throw({bad_typ, maps:get(<<"typ">>, H, null)}),
    Payload = signed(Jwt, Key),
    bound(Payload, Prev),
    Claims = one_delegate(disclose(Payload, maps:get(disclosures, G))),
    fresh(maps:merge(maps:with([<<"iat">>, <<"aud">>, <<"nonce">>], Payload), Claims), Now).

check_kb(KbJwt, Last, LastPayload, Opts, Now) ->
    Key = cnf_key(LastPayload),
    {ok, H, _} = commerce_jws:decode(KbJwt),
    maps:get(<<"typ">>, H, undefined) =:= <<"kb+jwt">> orelse throw({bad_typ, maps:get(<<"typ">>, H, null)}),
    P = signed(KbJwt, Key),
    maps:get(<<"sd_hash">>, P, undefined) =:= sd_hash(Last) orelse throw(sd_hash_mismatch),
    [maps:get(K, P, undefined) =:= V orelse throw({kb_mismatch, K})
     || {K, V} <- [{<<"aud">>, maps:get(aud, Opts, undefined)}, {<<"nonce">>, maps:get(nonce, Opts, undefined)}],
        V =/= undefined],
    fresh(P, Now).

signed(Jwt, Key) ->
    case commerce_jws:verify(Jwt, Key) of
        {ok, _, P} when is_map(P) -> P;
        {error, Why} -> throw(Why)
    end.

%% bound to the group before it: sd_hash over that group, or issuer_jwt_hash over its JWT
bound(Payload, Prev) ->
    case {maps:get(<<"sd_hash">>, Payload, undefined), maps:get(<<"issuer_jwt_hash">>, Payload, undefined)} of
        {undefined, undefined} -> throw(not_bound);
        {undefined, H} -> H =:= commerce_b64:url(crypto:hash(sha256, maps:get(jwt, Prev))) orelse throw(issuer_jwt_hash_mismatch);
        {H, _} -> H =:= sd_hash(Prev) orelse throw(sd_hash_mismatch)
    end.

one_delegate(#{<<"delegate_payload">> := [D]}) when is_map(D) -> D;
one_delegate(#{<<"delegate_payload">> := _}) -> throw(delegate_payload_not_one);
one_delegate(_) -> throw(no_delegate_payload).

cnf_key(#{<<"cnf">> := #{<<"jwk">> := Jwk}}) -> Jwk;
cnf_key(_) -> throw(no_cnf_key).

fresh(P, Now) ->
    case maps:get(<<"exp">>, P, undefined) of
        E when is_integer(E), E =< Now -> throw(expired);
        _ -> P
    end.

%% -- selective disclosure -------------------------------------------------------------

%% The payload with its disclosures put in place: `_sd` digests become claims,
%% {"...": digest} array elements their values; digests without a disclosure
%% are dropped. A disclosure no digest refers to, or used twice, is an error.
-spec disclose(map(), [binary()]) -> map().
disclose(Payload, Disclosures) ->
    ByDigest = maps:from_list([{digest(D), decode_disclosure(D)} || D <- Disclosures]),
    map_size(ByDigest) =:= length(Disclosures) orelse throw(duplicate_disclosure),
    {Out, Used} = walk(maps:remove(<<"_sd_alg">>, Payload), ByDigest, #{}),
    map_size(Used) =:= map_size(ByDigest) orelse throw(unreferenced_disclosure),
    Out.

decode_disclosure(D) ->
    case json:decode(commerce_b64:unurl(D)) of
        [_Salt, Name, Value] when is_binary(Name) -> {claim, Name, Value};
        [_Salt, Value] -> {element, Value};
        _ -> throw(bad_disclosure)
    end.

walk(M, By, Used) when is_map(M) ->
    {Disclosed, Used1} = lists:foldl(
        fun(Dg, {Acc, U}) ->
            case maps:find(Dg, By) of
                {ok, {claim, Name, V}} ->
                    maps:is_key(Dg, U) andalso throw(duplicate_digest),
                    maps:is_key(Name, M) andalso throw({claim_twice, Name}),
                    {[{Name, V} | Acc], U#{Dg => true}};
                {ok, {element, _}} -> throw(bad_disclosure);
                error -> {Acc, U}
            end
        end, {[], Used}, maps:get(<<"_sd">>, M, [])),
    Base = maps:remove(<<"_sd">>, M),
    lists:foldl(fun({K, V}, {Acc, U}) -> {V1, U1} = walk(V, By, U), {Acc#{K => V1}, U1} end,
                {#{}, Used1}, maps:to_list(Base) ++ Disclosed);
walk(L, By, Used) when is_list(L) ->
    {Rev, U} = lists:foldl(
        fun(#{<<"...">> := Dg} = X, {Acc, U0}) when map_size(X) =:= 1 ->
                case maps:find(Dg, By) of
                    {ok, {element, V}} ->
                        maps:is_key(Dg, U0) andalso throw(duplicate_digest),
                        {V1, U1} = walk(V, By, U0#{Dg => true}),
                        {[V1 | Acc], U1};
                    {ok, {claim, _, _}} -> throw(bad_disclosure);
                    error -> {Acc, U0}
                end;
           (X, {Acc, U0}) -> {X1, U1} = walk(X, By, U0), {[X1 | Acc], U1}
        end, {[], Used}, L),
    {lists:reverse(Rev), U};
walk(V, _, Used) -> {V, Used}.
