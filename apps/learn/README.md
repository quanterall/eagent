# learn

eagent's learning layer (a port of agentlearn): it traces every request to
an instance, scores the runs from their outcomes, and turns what failed or
worked into rules that are added to later requests. It runs in the same
node as the agents app (`run.sh`); built and tested from the top level
(`make test`).

## How eagent uses it

`learn_profile_runner` is the entry point (`eagent_chat` calls it when the
learn application runs):

- a request answered by a learned procedure is traced as a fast run, so its
  outcome counts towards the procedure's maturity (`fast_path`);
- anything else goes to the instance's agent with the learned rules added
  to the message (`learn_engine:trace_call/4`), traced with the device id;
- `learn_metrics_signal` scores a run from the target's metrics after it
  (range goals from the profile's `min`/`max`, or per run `metric_goals`):
  the run is *pending* until `settle_ms` (60 s) have passed and is compared
  against `baseline_ms` (5 min) before it; `learn_deferred` finishes pending
  runs. Feedback (`/feedback`) settles a run at once;
- once `profile_learn_threshold` (10) runs are scored, a learn cycle
  analyses the failures (`learn_vllm_analyzer`), validates candidate rules
  (`learn_human_validator`: auto-approves while there are fewer than 5
  evaluation cases, then `learn_statistical_validator`'s A/B test) and
  promotes them; `learn_mem0_injector` selects the rules for a request.

The engine is registered as `learn_profile_engine`, started on first use
under `learn_sup`. Its model: `learn_llm_cfg` (`AGENTLEARN_LLM_*`, else
`VLLM_*` and `LLM_MODEL`).

## State

`learn_mem0_store` keeps traces, evaluation cases and runs, and the rules
(knowledge) in ETS, persisted through the agents app's `ets_snapshot`: in
eagent's Mnesia store when it runs (`AGENTS_DB_DIR`), else as files in
`AGENTLEARN_DATA_DIR`. Rules stay local by default (`knowledge_backend`
local); mem0 is optional. `learn_kb_index` indexes them in the local vector
store, tagged with the instances they came from.

## Modules

| Module | What |
|---|---|
| `learn`, `learn_app`, `learn_sup` | API, application, supervisor |
| `learn_engine` | traces, learn cycles, promotion (gen_server; in-flight traces in ETS) |
| `learn_store`, `learn_mem0_store`, `learn_mem0`, `learn_mem0_cfg` | the store (local, or mem0) |
| `learn_profile_runner` | eagent's runs (above) |
| `learn_tracer`, `learn_signal`, `learn_analyzer`, `learn_validator`, `learn_injector` | the plug-in behaviours |
| `learn_generic_llm_tracer` | tracer (default) |
| `learn_metrics_signal`, `learn_vllm_judge` | outcome from metrics; a model's judgement for runs without a device (`metrics_signal_fallback`) |
| `learn_vllm_analyzer` | failure analysis by the local model |
| `learn_human_validator`, `learn_statistical_validator` | validation of candidate rules |
| `learn_mem0_injector`, `learn_kb_index` | selecting rules for a request |
| `learn_deferred`, `learn_evaluator` | pending runs; evaluation runs |
| `learn_llm`, `learn_llm_cfg`, `learn_utils` | model client and helpers |

Each plug-in is a behaviour: another module can be given in
`#engine_config{}` (`tracer_mod`, `signal_mod`, `analyzer_mod`,
`validator_mod`, `injector_mod`).

## Tests

`make test` runs its eunit tests and the Common Test suites
`learn_mem0_store_SUITE` and `learn_engine_SUITE` (mem0 mocked, no
services needed).
