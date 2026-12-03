#!/bin/sh
# eagent's installer: eagent on your Linux computer, built from source in Docker, with a small local model and the
# Averato Messenger companion; a first assistant, paired with your phone if you give its pairing code.
#
#   curl -fsSL https://raw.githubusercontent.com/quanterall/eagent/main/install.sh | sh -s -- --pair AV2-...
#
# Options:
#   --pair CODE         the pairing code the Averato Messenger shows (Chats, AI agent, On my computer)
#   --test-city         use Averato's test city (test-city.averato.com) instead of averato.com
#   --model-url URL     use this OpenAI-compatible model server instead of the small local one,
#   --model NAME          with this model name,
#   --model-key KEY       and this key, if it needs one
#   --dir DIR           where eagent lives (default ~/eagent); run again to upgrade, your data stays
#   --port PORT         eagent's port on this computer (default 8080; only reachable from this computer)
#
# What it needs: Linux, Docker with its compose plugin, about 6 GB of disk, and a few minutes the first time.
# What it does: downloads eagent's source, builds it in Docker, and starts it (docker compose). Nothing is
# installed outside DIR and Docker; nothing listens beyond this computer.
set -eu

# The release this installer belongs to: it installs that release's source, not whatever main is now (updated
# with each release; EAGENT_REF=main for the newest).
RELEASE=v0.3.1
REPO=${EAGENT_REPO:-https://github.com/quanterall/eagent}
REF=${EAGENT_REF:-$RELEASE}
DIR=${EAGENT_DIR:-$HOME/eagent}
PROJECT=${EAGENT_PROJECT:-eagent-home}      # its own compose project: never another stack's containers
PORT=8080
PAIR=""
RV="wss://averato.com/ws/rv"
MODEL_URL=""; MODEL=""; MODEL_KEY=""

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
ok() { printf '   %s\n' "$*"; }
die() { printf '\n\033[1;31mStopped:\033[0m %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --pair) PAIR=${2:?--pair needs the code}; shift 2 ;;
        --test-city) RV="wss://test-city.averato.com/ws/rv"; shift ;;
        --rv) RV=${2:?}; shift 2 ;;
        --model-url) MODEL_URL=${2:?}; shift 2 ;;
        --model) MODEL=${2:?}; shift 2 ;;
        --model-key) MODEL_KEY=${2:?}; shift 2 ;;
        --dir) DIR=${2:?}; shift 2 ;;
        --port) PORT=${2:?}; shift 2 ;;
        -h|--help) sed -n '2,20p' "$0" 2>/dev/null || true; exit 0 ;;
        *) die "unknown option $1 (--help lists them)" ;;
    esac
done

# -- 1. what this computer has -------------------------------------------------------------------
say "Checking this computer"
[ "$(uname -s)" = Linux ] || die "this installer is for Linux. On a Mac, install Docker Desktop and follow the README's quickstart instead."
ok "Linux, $(uname -m)"
command -v docker >/dev/null 2>&1 || die "Docker isn't installed. Install it (https://docs.docker.com/engine/install/), then run this again."
if ! docker info >/dev/null 2>&1; then
    die "Docker is installed, but this user can't use it. Add yourself to the docker group (sudo usermod -aG docker \$USER), log out and in, then run this again."
fi
docker compose version >/dev/null 2>&1 || die "Docker's compose plugin is missing (the package docker-compose-plugin). Install it, then run this again."
ok "Docker $(docker version --format '{{.Server.Version}}' 2>/dev/null), $(docker compose version --short 2>/dev/null)"
command -v curl >/dev/null 2>&1 || die "curl is needed."
command -v tar >/dev/null 2>&1 || die "tar is needed."
mkdir -p "$DIR"
FREE=$(df -Pk "$DIR" | awk 'NR == 2 {print int($4 / 1048576)}')
[ "${FREE:-0}" -ge 6 ] || die "$DIR has ${FREE} GB free; eagent needs about 6 GB (its images and the model)."
ok "$FREE GB free in $DIR"
if [ -n "$PAIR" ]; then
    PAIR=$(printf '%s' "$PAIR" | tr -d ' -' | tr 'a-z' 'A-Z')
    printf '%s' "$PAIR" | grep -Eq '^AV2[A-Z2-7]{26}$' ||
        die "that doesn't look like a pairing code (AV2-XXXX-XXXX-XXXX-XXXX-XXXX-XXXX-XX)."
    ok "pairing code given"
fi

# -- 2. eagent's source ----------------------------------------------------------------------------
say "Downloading eagent ($REF)"
NEW="$DIR/src.new"
rm -rf "$NEW"; mkdir -p "$NEW"
curl -fsSL "$REPO/archive/$REF.tar.gz" | tar -xz -C "$NEW" --strip-components=1 || die "couldn't download $REPO ($REF)."
[ -f "$NEW/examples/quickstart/compose.yml" ] || die "the download has no examples/quickstart/compose.yml."
rm -rf "$DIR/src"; mv "$NEW" "$DIR/src"
ok "$DIR/src"

# -- 3. its settings (kept across upgrades) ---------------------------------------------------------
ENV="$DIR/.env"
if [ ! -f "$ENV" ]; then
    say "Settings"
    umask 077
    TOKEN=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
    {
        echo "# eagent's settings, made by install.sh. Keep this file private: the token is the operator's."
        echo "EAGENT_API_TOKEN=$TOKEN"
        echo "EAGENT_PORT=$PORT"
        echo "AVERATO_RV_URL=$RV"
        if [ -n "$MODEL_URL" ]; then
            echo "LLM_BASE_URL=$MODEL_URL"
            [ -n "$MODEL" ] && echo "LLM_MODEL=$MODEL"
            [ -n "$MODEL_KEY" ] && echo "LLM_API_KEY=$MODEL_KEY"
            echo "EAGENT_LOCAL_ONLY=false"
        fi
    } > "$ENV"
    umask 022
    ok "$ENV (the operator's token is in it)"
else
    ok "keeping $ENV"
fi
TOKEN=$(sed -n 's/^EAGENT_API_TOKEN=//p' "$ENV")
PORT=$(sed -n 's/^EAGENT_PORT=//p' "$ENV"); PORT=${PORT:-8080}
grep -q '^LLM_BASE_URL=' "$ENV" && OWN_MODEL=1 || OWN_MODEL=0

# -- 4. build and start -----------------------------------------------------------------------------
if curl -fs -o /dev/null "http://127.0.0.1:$PORT/" 2>/dev/null && ! docker ps --format '{{.Names}}' | grep -q "^$PROJECT-eagent"; then
    die "something else already uses port $PORT on this computer: run this again with --port <another>."
fi
say "Building and starting eagent (the first time takes several minutes)"
cd "$DIR/src/examples/quickstart"
DC="docker compose -p $PROJECT --env-file $ENV --profile averato"
if [ "$OWN_MODEL" = 1 ]; then
    $DC up -d --build --no-deps eagent peer
else
    ok "with a small local model (Qwen2.5-3B, on the CPU; about 2 GB to download): fine to try, slow and simple."
    ok "For better answers, run this again with --model-url (any OpenAI-compatible server)."
    $DC up -d --build
fi
URL="http://127.0.0.1:$PORT"
printf '   waiting for eagent'
i=0
until curl -fs -o /dev/null "$URL/api/health"; do
    i=$((i + 1)); [ $i -lt 300 ] || die "eagent didn't start; see: cd $DIR/src/examples/quickstart && $DC logs eagent"
    printf '.'; sleep 3
done
printf ' up\n'

api() { curl -fsS -H "authorization: Bearer $TOKEN" -H 'content-type: application/json' "$@"; }

# -- 5. a first assistant, and the pairing ----------------------------------------------------------
say "Your assistant"
if ! api -o /dev/null "$URL/api/v1/instances/assistant" 2>/dev/null; then
    api -o /dev/null -X PUT "$URL/api/v1/instances/assistant" -d '{"name": "My assistant", "kind": "person",
      "description": "A personal assistant on this computer.",
      "owner": {"name": "owner"},
      "instructions": "You are the personal assistant of the person who installed eagent on this computer. Answer helpfully, briefly and plainly. Say so when you are not sure."}' \
        || die "couldn't create the assistant."
    ok "created: assistant"
else
    ok "already there: assistant"
fi
if [ -n "$PAIR" ]; then
    BODY=$(printf '{"pairing_code": "%s", "person": "owner"}' "$PAIR")
    api -o /dev/null -X POST "$URL/api/v1/instances/assistant/averato-keys" -d "$BODY" \
        || die "the pairing code was refused: check it, and that it is the code this phone shows now."
    ok "paired with your phone"
fi

# -- 6. done ------------------------------------------------------------------------------------------
say "Done"
cat <<EOF
   eagent runs at $URL (this computer only).
EOF
if [ -n "$PAIR" ]; then
    echo "   In the Averato Messenger, your assistant shows as online within a minute: write to it."
else
    echo "   To chat from your phone: in the Averato Messenger, Chats, AI agent, On my computer, then run this"
    echo "   again with --pair <the code it shows>."
fi
cat <<EOF

   Stop:       cd $DIR/src/examples/quickstart && $DC down
   Start:      cd $DIR/src/examples/quickstart && $DC up -d
   Upgrade:    run this installer again (your settings and data stay)
   Uninstall:  cd $DIR/src/examples/quickstart && $DC down -v && rm -rf $DIR
EOF
