%% eagent_pq_averato: ML-DSA-65 from averato_pq, the component shared with the
%% Averato team (native/averato_pq). Verifying goes through its NIF, which
%% holds no secrets. Keys are made and statements signed by the key process
%% (eagent_keyd): eagent_sig asks it for keys held there ({keyd, Name}), so
%% this backend never signs in the Erlang VM.
-module(eagent_pq_averato).
-behaviour(eagent_pq).
-export([keygen/0, sign/3, verify/4]).

%% Keys are made with a name, in the key process: eagent_sig:keygen/2.
keygen() -> {error, use_keygen_with_a_name}.

%% Signing is the key process's: eagent_sig signs {keyd, Name} keys there.
sign(_, _, _) -> {error, the_key_process_signs}.

verify(Msg, Ctx, Sig, Pub) ->
    try averato_pq:mldsa_verify(Pub, Msg, Ctx, Sig)
    catch error:_ -> {error, no_ml_dsa}
    end.
