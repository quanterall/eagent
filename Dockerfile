# eagent — one Erlang node (run.sh): the instances, their API and dashboard,
# and agentlearn.
#
#   docker build -t eagent:0.1.0 .
#
# Code runs (apps/sandbox) need namespace creation, which Docker's default
# seccomp profile blocks: run with --security-opt
# seccomp=docker/seccomp-sandbox.json (the compose service does), else the
# sandbox stays off and everything else works.
#
# NCM (apps/ncm) runs its models in Python/PyTorch (CPU) behind a port: the
# image has a venv with them (/opt/ncm/venv), so it is Debian-based (glibc;
# PyTorch has no musl builds). Checkpoints are downloaded on first use into
# /data/ncm.
#
# Every setting is an env var; see run.sh and the compose service. State
# lives in /data (AGENTS_DATA_DIR).

# ── Build ─────────────────────────────────────────────────────────────────────
# averato_pq (native/averato_pq): ML-DSA-65 for hybrid signatures, the
# component shared with the Averato team. Its NIF verifies (no secrets); its
# key process signs, holding the keys outside the Erlang VM. Built in Rust;
# the crates come from its Cargo.lock.
FROM rust:1.90.0-slim-bookworm AS pq
WORKDIR /src
# Built only where the component is present (it isn't in the published tree):
# then /out holds the NIF and the key process; otherwise /out is empty.
COPY native /native
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    mkdir -p /out && if [ -d /native/averato_pq ]; then \
      cd /native/averato_pq && cargo build --release --locked -p averato_pq_nif -p averato_pq_keyd \
      && cp target/release/libaverato_pq_nif.so /out/ && cp target/release/averato_pq_keyd /out/averato-pq-keyd; \
    else echo "native/averato_pq not here: eagent without the ML-DSA backend"; fi

FROM erlang:27 AS builder

# emqtt's optional QUIC NIF is not needed.
ENV BUILD_WITHOUT_QUIC=1

WORKDIR /app

COPY rebar.config rebar.lock ./
RUN rebar3 get-deps
COPY apps apps
COPY config config
RUN rebar3 compile
# the coding tools (apps/tools/src/code_mcp.erl) as one escript: /app/_build/code_mcp
RUN erl -noshell -pa _build/default/lib/tools/ebin -eval 'ok = code_mcp:build("/app/_build/code_mcp"), halt().'
COPY run.sh ./

# ── Sandbox runtime root (apps/sandbox) ──────────────────────────────────────
# What code runs see after chroot: the language runtimes, nothing of eagent.
# Root-owned, so read-only to the runs; work/ (1733) holds each run's
# directory. Fewer languages: --build-arg SANDBOX_PACKAGES="busybox python3".
FROM erlang:27-alpine AS sandbox-root

ARG SANDBOX_PACKAGES="busybox python3 lua5.4 erlang elixir"
RUN R=/opt/sandbox/root && mkdir -p $R \
 && apk add --no-cache --root $R --initdb --no-scripts --keys-dir /etc/apk/keys \
      --repositories-file /etc/apk/repositories $SANDBOX_PACKAGES \
 && chroot $R /bin/busybox --install -s \
 && rm -rf $R/lib/apk $R/etc/apk $R/var/cache/apk \
 && mkdir -p $R/work $R/tmp $R/dev $R/etc \
 && printf 'root:x:0:0::/:/sbin/nologin\nsandbox:x:1000:1000::/work:/bin/sh\n' > $R/etc/passwd \
 && printf 'root:x:0:\nsandbox:x:1000:\n' > $R/etc/group \
 && printf '127.0.0.1 localhost sandbox\n::1 localhost sandbox\n' > $R/etc/hosts \
 && printf 'nameserver 127.0.0.1\noptions timeout:1 attempts:1\n' > $R/etc/resolv.conf \
 && for d in null:3 zero:5 full:7 random:8 urandom:9; do \
      mknod -m 666 $R/dev/${d%:*} c 1 ${d#*:}; done \
 && chown -R root:root $R && chmod 1733 $R/work && chmod 0555 $R/tmp

# ── NCM's Python (apps/ncm) ──────────────────────────────────────────────────
# A venv on the runtime's own base and Python, PyTorch for CPU. Versions as
# tested; NCM's code itself is in apps/ncm/priv/ncm.
FROM erlang:27-slim AS ncm-python

RUN apt-get update && apt-get install -y --no-install-recommends python3 python3-venv \
 && rm -rf /var/lib/apt/lists/* \
 && python3 -m venv /opt/ncm/venv \
 && /opt/ncm/venv/bin/pip install --no-cache-dir --upgrade pip \
 && /opt/ncm/venv/bin/pip install --no-cache-dir torch==2.14.1+cpu \
      --index-url https://download.pytorch.org/whl/cpu --extra-index-url https://pypi.org/simple \
 && /opt/ncm/venv/bin/pip install --no-cache-dir numpy==2.4.6 omegaconf==2.3.1 \
      hydra-core==1.3.7 transformers==5.20.2 huggingface_hub==2.2.0 regex==2026.9.29 \
 && find /opt/ncm/venv -name '__pycache__' -prune -exec rm -rf {} +

# ── Run ───────────────────────────────────────────────────────────────────────
FROM erlang:27-slim

# uid 100 / gid 101 as in the earlier Alpine image: /data keeps its owner.
RUN apt-get update && apt-get install -y --no-install-recommends bash curl ca-certificates python3 git \
 && rm -rf /var/lib/apt/lists/* \
 && groupadd -g 101 eagent && useradd -u 100 -g 101 -d /app -M -s /usr/sbin/nologin eagent \
 && mkdir -p /data /app/_run && chown eagent:eagent /data /app/_run

WORKDIR /app
# rebar3 links each app's priv/ into _build, so the sources come along.
COPY --from=builder --chown=eagent:eagent /app /app
COPY --from=pq --chown=eagent:eagent /out/ /app/apps/agents/priv/
COPY --from=sandbox-root /opt/sandbox/root /opt/sandbox/root
COPY --from=ncm-python /opt/ncm/venv /opt/ncm/venv

USER eagent

ENV AGENTS_DATA_DIR=/data \
    AGENTS_PORT=8080 \
    AGENTS_BIND=0.0.0.0 \
    MQTT_ENABLED=false

EXPOSE 8080

HEALTHCHECK --interval=15s --timeout=5s --start-period=30s --retries=3 \
    CMD curl -sf http://127.0.0.1:8080/api/health || exit 1

ENTRYPOINT ["/app/run.sh", "--no-build"]
