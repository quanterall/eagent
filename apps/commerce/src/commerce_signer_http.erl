%% commerce_signer_http.erl — a signer reached over HTTP (commerce_signer's
%% contract): a wallet proxy, a key service, a credential provider. Opts:
%% url, token (a Bearer token for it, optional), timeout (ms, default 30000).
-module(commerce_signer_http).
-behaviour(commerce_signer).
-export([sign_jws/3, sign_typed_data/3, sign_authorization/3, payment_token/2]).

sign_jws(Input, Key, O) ->
    case post(O, "/jws", #{<<"key">> => Key, <<"signing_input">> => Input}) of
        {ok, #{<<"signature">> := S}} ->
            case commerce_b64:unurl(S) of
                <<_:512>> = Raw -> {ok, Raw};
                _ -> {error, bad_signature_from_signer}
            end;
        Other -> err(Other)
    end.

sign_typed_data(TypedData, Account, O) ->
    case post(O, "/typed_data", #{<<"account">> => Account, <<"typed_data">> => TypedData}) of
        {ok, #{<<"signature">> := <<"0x", _/binary>> = S}} -> {ok, S};
        Other -> err(Other)
    end.

sign_authorization(Auth, Account, O) ->
    case post(O, "/authorization", #{<<"account">> => Account, <<"authorization">> => Auth}) of
        {ok, #{<<"signature">> := S}} when is_binary(S) -> {ok, S};
        Other -> err(Other)
    end.

payment_token(Req, O) ->
    case post(O, "/payment_token", Req) of
        {ok, #{<<"token">> := _} = T} -> {ok, T};
        Other -> err(Other)
    end.

err({ok, M}) -> {error, {signer, maps:get(<<"error">>, M, M)}};
err(E) -> E.

post(#{url := Url} = O, Path, Body) ->
    commerce_http:request(post, binary_to_list(iolist_to_binary([Url, Path])),
                          [{"authorization", "Bearer " ++ binary_to_list(T)} || T <- [maps:get(token, O, undefined)],
                                                                                is_binary(T)],
                          {json, Body}, maps:get(timeout, O, 30000)).
