#!/usr/bin/env bash
# run.sh — eagent in one Erlang node: the instances, their web API and
# dashboard, and learn, which traces, scores and learns from their runs.
#
#   ./run.sh            build, then run in the foreground
#   ./run.sh --no-build run what was built last
#
# Model endpoint (local only):
#   VLLM_BASE_URL, VLLM_API_KEY, LLM_MODEL       the instances' model calls
#   AGENTLEARN_LLM_BASE_URL, _API_KEY, _MODEL    learn's own (else VLLM_*)
#   EMBEDDINGS_BASE_URL, EMBEDDINGS_MODEL        knowledge bases, procedures
# Optional:
#   AGENTS_PORT (8080), AGENTS_API_TOKEN (if unset: made once, kept in
#     $AGENTS_DATA_DIR/admin_token, mode 600, never logged)
#   AGENTS_DATA_DIR (./data) — vector store, profiles, metrics, learned
#     procedures, the dashboard's run log and alerts, learn's runs; mnesia/
#     there (AGENTS_DB_DIR) is the durable store of eagent's state
#   EAGENT_INSTANCES_ROOT — each instance's project path in the FVLLMP stack
#   METRICS_SETTLE_MS (60000), METRICS_BASELINE_MS (300000)
#   PROFILE_LEARN_THRESHOLD (10) — unanalyzed runs that trigger a learn cycle
#   MQTT_ENABLED (false here: the bridge stops the node without a broker)
#
# The node runs without Erlang distribution: no epmd, no distribution port.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ "${1:-}" != "--no-build" ]]; then
    echo "==> building"
    (cd "$ROOT" && rebar3 compile)
fi

DATA="${AGENTS_DATA_DIR:-$ROOT/data}"
# the sandbox's runtime root, when run from source: `make sandbox-root` makes
# one in _build (the Docker image has its own at /opt/sandbox/root)
if [[ -z "${SANDBOX_ROOT:-}" && -d "$ROOT/_build/sandbox-root" ]]; then
    export SANDBOX_ROOT="$ROOT/_build/sandbox-root"
fi
export AGENTS_DATA_DIR="$DATA"
export AGENTS_VECTORDB_DIR="${AGENTS_VECTORDB_DIR:-$DATA/vectordb}"
export AGENTS_PROFILES_DIR="${AGENTS_PROFILES_DIR:-$DATA/profiles}"
export AGENTS_METRICS_DIR="${AGENTS_METRICS_DIR:-$DATA/metrics}"
export AGENTS_PROCEDURES_DIR="${AGENTS_PROCEDURES_DIR:-$DATA/procedures}"
export AGENTS_STATS_DIR="${AGENTS_STATS_DIR:-$DATA/stats}"
export AGENTLEARN_DATA_DIR="${AGENTLEARN_DATA_DIR:-$DATA/agentlearn}"
export AGENTS_DB_DIR="${AGENTS_DB_DIR:-$DATA/mnesia}"   # the durable store (eagent_db, Mnesia)
export MQTT_ENABLED="${MQTT_ENABLED:-false}"
RUN_DIR="${EAGENT_RUN_DIR:-$ROOT/_run}"
mkdir -p "$AGENTS_VECTORDB_DIR" "$AGENTS_PROFILES_DIR" "$AGENTS_METRICS_DIR" "$AGENTS_PROCEDURES_DIR" \
         "$AGENTS_STATS_DIR" "$AGENTLEARN_DATA_DIR" "$RUN_DIR"

int_or_default() {   # $1 value, $2 default — refuse non-integers early
    local v="${1:-$2}"
    [[ "$v" =~ ^[0-9]+$ ]] || { echo "not a number: $v" >&2; exit 1; }
    echo "$v"
}
SETTLE=$(int_or_default "${METRICS_SETTLE_MS:-}" 60000)
BASELINE=$(int_or_default "${METRICS_BASELINE_MS:-}" 300000)
THRESHOLD=$(int_or_default "${PROFILE_LEARN_THRESHOLD:-}" 10)

# config/sys.config, then the overrides above.
CONFIG="$RUN_DIR/sys.config"
cat > "$CONFIG" <<EOF
[
  "$ROOT/config/sys.config",
  {learn, [
    {metrics_settle_ms, $SETTLE},
    {metrics_baseline_ms, $BASELINE},
    {profile_learn_threshold, $THRESHOLD}
  ]}
].
EOF

PA=()
for d in "$ROOT"/_build/default/lib/*/ebin; do
    PA+=(-pa "$d")
done

# A cluster node (eagent_cluster): a name the other nodes reach, the shared
# cookie from a file (through an args file, never on the command line),
# one fixed distribution port and no epmd (publish only that port, and only
# on the network the nodes share), TLS distribution when a config is given.
DIST=()
if [ -n "${EAGENT_NODE_NAME:-}" ]; then
    [ -f "${EAGENT_COOKIE_FILE:-}" ] && [ -r "$EAGENT_COOKIE_FILE" ] && [ -s "$EAGENT_COOKIE_FILE" ] ||
        { echo "EAGENT_NODE_NAME needs EAGENT_COOKIE_FILE: a readable, non-empty file" >&2; exit 1; }
    # the cookie through an args file (mode 600): not in the process's command line or environment
    (umask 077; printf -- '-setcookie %s\n' "$(tr -d '\n' < "$EAGENT_COOKIE_FILE")" > "$RUN_DIR/dist.args")
    DPORT=$(int_or_default "${EAGENT_DIST_PORT:-}" 9370)
    DIST=(-args_file "$RUN_DIR/dist.args" -name "$EAGENT_NODE_NAME" -start_epmd false -erl_epmd_port "$DPORT"
          -kernel inet_dist_listen_min "$DPORT" inet_dist_listen_max "$DPORT")
    if [ -n "${EAGENT_DIST_TLS_CONF:-}" ]; then
        DIST+=(-proto_dist inet_tls -ssl_dist_optfile "$EAGENT_DIST_TLS_CONF")
    fi
fi

# The durable store (Mnesia) belongs to the node name it was made under
# (its schema.DAT says which): when the name changes (joining a cluster, or
# leaving one), rename it first (eagent_db:rename_node/3, run under the old
# name; the result is installed by eagent_db at start).
NODE_NOW="${EAGENT_NODE_NAME:-nonode@nohost}"
if [ -f "$AGENTS_DB_DIR/schema.DAT" ] && [ ! -e "$AGENTS_DB_DIR.restore" ]; then
    NODE_WAS=$(erl -noshell -eval '
        [F] = init:get_plain_arguments(),
        {ok, T} = dets:open_file(eagent_schema, [{file, F}, {access, read}, {repair, false}, {keypos, 2}]),
        [{schema, schema, Cs}] = dets:lookup(T, schema),
        [N | _] = proplists:get_value(disc_copies, Cs, []) ++ proplists:get_value(ram_copies, Cs, []),
        io:format("~s", [N]), halt().' -extra "$AGENTS_DB_DIR/schema.DAT" 2>/dev/null) || NODE_WAS=""
    if [ -n "$NODE_WAS" ] && [ "$NODE_WAS" != "$NODE_NOW" ]; then
        echo "==> the store was made as $NODE_WAS; renaming it to $NODE_NOW"
        OLD=()
        [ "$NODE_WAS" = nonode@nohost ] || OLD=(-name "$NODE_WAS" -hidden -dist_listen false -start_epmd false
                                                 -erl_epmd_port "${EAGENT_DIST_PORT:-9370}" -setcookie rename)
        erl -noshell "${PA[@]}" "${OLD[@]}" -eval '
            [Dir, New] = init:get_plain_arguments(),
            ok = eagent_db:rename_node(Dir, node(), list_to_atom(New)), halt().' \
            -extra "$AGENTS_DB_DIR" "$NODE_NOW" || { echo "renaming the store failed" >&2; exit 1; }
    fi
fi

echo "==> starting (port ${AGENTS_PORT:-8080}, data in $DATA${EAGENT_NODE_NAME:+, node $EAGENT_NODE_NAME})"
exec erl -noshell -config "${CONFIG%.config}" "${PA[@]}" "${DIST[@]}" \
    +A 64 +K true \
    -eval '
        Apps = [jsx, thoas, cowboy, gun, emqtt,
                models, vecstore, agents, model_select, stem, mqtt_bridge,
                sandbox, ncm, web, learn, tools, commerce],
        lists:foreach(fun(A) ->
            case application:ensure_all_started(A) of
                {ok, _} -> ok;
                {error, R} ->
                    io:format(standard_error, "failed to start ~p: ~p~n", [A, R]),
                    halt(1)
            end
        end, Apps),
        {module, _} = code:ensure_loaded(learn_profile_runner),
        %% start the learning engine now: resumes runs left pending at shutdown
        _ = learn_profile_runner:engine(),
        logger:notice("[eagent] running; instance chats learn").'
