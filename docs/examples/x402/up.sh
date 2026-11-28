#!/usr/bin/env bash
# Start the x402 demo next to eagent:   bash docs/examples/x402/up.sh
# Run the story (after up):             EAGENT_TOKEN_FILE=<file with the operator token> \
#                                           bash docs/examples/x402/up.sh demo [--keep]
# Stop it:                              bash docs/examples/x402/up.sh down
set -euo pipefail
cd "$(dirname "$0")"
if [[ ${1:-} == down ]]; then
    docker rm -f x402-demo >/dev/null 2>&1 || true
    docker network disconnect eagent-x402 eagent >/dev/null 2>&1 || true
    docker network rm eagent-x402 >/dev/null 2>&1 || true
    echo "x402 demo stopped"; exit 0
fi
if [[ ${1:-} == demo ]]; then
    shift
    : "${EAGENT_TOKEN_FILE:?set EAGENT_TOKEN_FILE to a file holding the eagent operator token}"
    # the token goes in on stdin: no mount, nothing in the container's settings
    exec docker run --rm -i --network eagent-x402 -v "$PWD/run_demo.py":/run_demo.py:ro \
        python:3.12-slim python3 -u /run_demo.py "$@" < "$EAGENT_TOKEN_FILE"
fi
docker build -q -t eagent-x402-demo . >/dev/null
docker network inspect eagent-x402 >/dev/null 2>&1 || docker network create eagent-x402 >/dev/null
docker rm -f x402-demo >/dev/null 2>&1 || true
docker run -d --name x402-demo --network eagent-x402 --memory 256m --cpus 0.5 \
    --read-only --cap-drop ALL --security-opt no-new-privileges eagent-x402-demo >/dev/null
# eagent joins the demo's network (until eagent's container is recreated)
docker network connect eagent-x402 eagent 2>/dev/null || true
sleep 2
docker logs x402-demo
