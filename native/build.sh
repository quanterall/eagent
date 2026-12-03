#!/usr/bin/env bash
# Builds averato_pq's NIF and key process for eagent, in Docker (rust:1.90, the
# image the Averato team builds with), and puts them in the agents
# application's priv directory:
#   apps/agents/priv/libaverato_pq_nif.so   ML-DSA verifying (no private keys)
#   apps/agents/priv/averato-pq-keyd        the key process (signs; holds the keys)
#   apps/agents/priv/averato-pq-sign        a person's signer: a passphrase key, one signature per run
# and, for the tests only, a revocation-feed mirror in native/averato_pq/target.
# Nothing is installed on the host.
#   PQ_CARGO_VOLUME  a Docker volume for the crate registry (default eagent-cargo)
#   PQ_OFFLINE=1     build only from that volume, without the network
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
[[ -d $ROOT/native/averato_pq ]] || { echo "native/averato_pq is not here (it isn't published): eagent runs without the ML-DSA backend"; exit 0; }
VOL=${PQ_CARGO_VOLUME:-eagent-cargo}
NET=(); OFF=()
[[ ${PQ_OFFLINE:-0} == 1 ]] && { NET=(--network none); OFF=(--offline); }
docker run --rm "${NET[@]}" -v "$VOL":/usr/local/cargo/registry -v "$ROOT/native/averato_pq":/src -w /src \
    rust:1.90.0-slim-bookworm sh -c "cargo build --release --locked ${OFF[*]} -p averato_pq_nif -p averato_pq_keyd -p averato_pq_mirror -p averato_pq_sign \
        && chown -R $(id -u):$(id -g) /src/target"
mkdir -p "$ROOT/apps/agents/priv"
cp "$ROOT/native/averato_pq/target/release/libaverato_pq_nif.so" "$ROOT/apps/agents/priv/"
cp "$ROOT/native/averato_pq/target/release/averato_pq_keyd" "$ROOT/apps/agents/priv/averato-pq-keyd"
cp "$ROOT/native/averato_pq/target/release/averato-pq-sign" "$ROOT/apps/agents/priv/averato-pq-sign"
echo "built: apps/agents/priv/libaverato_pq_nif.so, averato-pq-keyd, averato-pq-sign"
echo "       (and, for the tests, a feed mirror: native/averato_pq/target/release/averato_pq_mirror)"
