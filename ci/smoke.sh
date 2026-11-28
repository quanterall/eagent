#!/usr/bin/env bash
# ci/smoke.sh — start the node as the image does (run.sh, what was built
# last) on a free port with throwaway data, and check that it serves:
# health, the API with a token (v1 and an earlier path), the OpenAPI
# description, /metrics, and 401 without a token. Stops the node after.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
PORT="${SMOKE_PORT:-18099}"
TOKEN="smoke-$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
B="http://127.0.0.1:$PORT"

cleanup() { [[ -n "${PID:-}" ]] && kill "$PID" 2>/dev/null; wait "${PID:-}" 2>/dev/null || true; rm -rf "$TMP"; }
trap cleanup EXIT

AGENTS_PORT="$PORT" AGENTS_API_TOKEN="$TOKEN" AGENTS_DATA_DIR="$TMP/data" EAGENT_RUN_DIR="$TMP/run" \
SANDBOX_ENABLED=false MQTT_ENABLED=false VLLM_BASE_URL="http://127.0.0.1:9/v1" \
    "$ROOT/run.sh" --no-build > "$TMP/node.log" 2>&1 &
PID=$!

for _ in $(seq 1 60); do
    curl -sf "$B/api/health" > /dev/null && break
    kill -0 "$PID" 2>/dev/null || { echo "node exited:"; tail -40 "$TMP/node.log"; exit 1; }
    sleep 1
done

fail=0
check() {   # expected-status path [token]
    local auth=()
    [[ -n "${3:-}" ]] && auth=(-H "Authorization: Bearer $3")
    local got
    got=$(curl -s -o /dev/null -w '%{http_code}' "${auth[@]}" "$B$2")
    if [[ "$got" == "$1" ]]; then echo "ok   $got $2"; else echo "FAIL $got $2 (expected $1)"; fail=1; fi
}
check 200 /api/v1/health
check 401 /api/v1/instances
check 200 /api/v1/instances "$TOKEN"
check 200 /api/profiles "$TOKEN"
check 200 /api/v1/openapi.json "$TOKEN"
check 200 /api/v1/alerts "$TOKEN"
check 200 /metrics "$TOKEN"
check 404 /api/v1/nothing "$TOKEN"

# every log line is JSON
if ! python3 - "$TMP/node.log" <<'PY'
import json, sys
bad = [l for l in open(sys.argv[1]) if l.strip() and not l.startswith("==>") and not l.lstrip().startswith("{")]
for l in bad[:5]: print("not JSON:", l.rstrip()[:200])
sys.exit(1 if bad else 0)
PY
then fail=1; fi

[[ $fail == 0 ]] && echo "smoke: ok" || { echo "smoke: FAILED"; tail -40 "$TMP/node.log"; exit 1; }
