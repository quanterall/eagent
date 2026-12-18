%% commerce_signer.erl — what a buyer's (or a merchant's) keys are asked to
%% do. eagent holds no key: a signer is another process, wallet or service.
%%
%% A signer is {Module, Opts}; Module implements this behaviour.
%% commerce_signer_http talks to one over HTTP:
%%
%%   POST <url>/jws            {"key", "signing_input"}         -> {"signature": base64url raw r‖s}
%%   POST <url>/typed_data     {"account", "typed_data"}        -> {"signature": "0x…65 bytes"}
%%   POST <url>/authorization  {"account", "authorization"}     -> {"signature": base64url ed25519}
%%                             (AVERa on an Averato network: commerce_avera)
%%   POST <url>/payment_token  {"provider", "amount", "currency", "merchant", "expires_at", ...}
%%                                                              -> {"token", "type", ...}
%%   GET  <url>/accounts                                        -> {"accounts": [...], "jwk": {...}}
%%
%% The signer applies its own limits (per payment, per day, known payees) and
%% may refuse: {error, Why} is passed on as it is.
-module(commerce_signer).
-export([sign_jws/3, sign_typed_data/3, sign_authorization/3, payment_token/2, jwt/3]).

-callback sign_jws(SigningInput :: binary(), Key :: binary(), Opts :: map()) -> {ok, <<_:512>>} | {error, term()}.
-callback sign_typed_data(TypedData :: map(), Account :: binary(), Opts :: map()) -> {ok, binary()} | {error, term()}.
-callback payment_token(Request :: map(), Opts :: map()) -> {ok, map()} | {error, term()}.
-callback sign_authorization(Authorization :: map(), Account :: binary(), Opts :: map()) -> {ok, binary()} | {error, term()}.
-optional_callbacks([sign_authorization/3]).

-type signer() :: {module(), map()}.
-export_type([signer/0]).

-spec sign_jws(signer(), binary(), binary()) -> {ok, <<_:512>>} | {error, term()}.
sign_jws({M, O}, SigningInput, Key) -> M:sign_jws(SigningInput, Key, O).

-spec sign_typed_data(signer(), map(), binary()) -> {ok, binary()} | {error, term()}.
sign_typed_data({M, O}, TypedData, Account) -> M:sign_typed_data(TypedData, Account, O).

%% An Averato authorization (commerce_avera), signed by the account's ed25519 key
-spec sign_authorization(signer(), map(), binary()) -> {ok, binary()} | {error, term()}.
sign_authorization({M, O}, Auth, Account) ->
    case erlang:function_exported(M, sign_authorization, 3) orelse
         (code:ensure_loaded(M) =:= {module, M} andalso erlang:function_exported(M, sign_authorization, 3)) of
        true -> M:sign_authorization(Auth, Account, O);
        false -> {error, {signer_cannot, sign_authorization}}
    end.

-spec payment_token(signer(), map()) -> {ok, map()} | {error, term()}.
payment_token({M, O}, Request) -> M:payment_token(Request, O).

%% A compact ES256 JWT signed by the signer's Key.
-spec jwt(signer(), map(), map() | binary()) -> {ok, binary()} | {error, term()}.
jwt(Signer, #{<<"kid">> := Key} = Header, Payload) ->
    Input = commerce_jws:signing_input(Header#{<<"alg">> => <<"ES256">>}, Payload),
    case sign_jws(Signer, Input, Key) of
        {ok, Raw} -> {ok, commerce_jws:compact(Input, <<"ES256">>, Raw)};
        E -> E
    end.
