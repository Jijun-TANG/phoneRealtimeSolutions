#!/usr/bin/env bash
# live-test.sh — the app's Core against relays that are really running.
#
# Runs ios/AskRelayTests/Core/LiveRelayTests.swift (the real AppModel over a real URLSession) twice:
#   1. through the Rust front door (127.0.0.1:8810) with the Python relay behind it (127.0.0.1:8811);
#   2. against the Python relay alone (127.0.0.1:8811), the Rust relay stopped: the Rust relay is
#      the single writer of asks while it runs, so no ask goes straight into Python behind its back.
# Both use the fake model, a database of their own (askrelay_live) and a bucket of their own
# (askrelay-live): the developer database of .env and the test database of pytest are never opened.
# No token, password or code is printed; the relays' logs stay in a temporary folder that is
# removed when everything passed.
# Linux only: on a Mac, Docker Desktop's host network does not reach relays bound to 127.0.0.1.
#
#   ios/Tools/live-test.sh            # needs Docker (Postgres + S3 from docker-compose.yml, the swift image), uv, cargo
#   ASKRELAY_SWIFT_IMAGE=swift:latest ios/Tools/live-test.sh
#   ASKRELAY_LIVE_ONLY=rust ios/Tools/live-test.sh   # or: python
#
# ASKRELAY_SWIFT_VOLUME names the Docker volume that keeps the Swift build, default askrelay-build-live.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
IMAGE=${ASKRELAY_SWIFT_IMAGE:-swift:6.2}
VOLUME=${ASKRELAY_SWIFT_VOLUME:-askrelay-build-live}
ONLY=${ASKRELAY_LIVE_ONLY:-}
FRONT_PORT=8810
PYTHON_PORT=8811
DATABASE=askrelay_live
LOGS=$(mktemp -d "${TMPDIR:-/tmp}/askrelay-live.XXXXXX")
RUN_ID=$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')
PIDS=()

# Prints one line of progress.
# Arguments:
#   $* (string): the words.
say() { printf '%s\n' "live-test: $*"; }

# Ends the script with the reason. The relays' logs are kept, and their folder is named.
# Arguments:
#   $* (string): what went wrong.
# Returns:
#   Never: exits with 1.
fail() { say "FAILED: $*"; say "relay logs: $LOGS"; exit 1; }

# Stops every relay this script started: SIGTERM to all, then SIGKILL to one that is still there after 5 seconds.
# The EXIT trap calls it too: a round that fails leaves no relay behind.
stop_relays() {
    for pid in "${PIDS[@]:-}"; do
        [ -n "$pid" ] || continue
        kill "$pid" 2>/dev/null || true
    done
    for pid in "${PIDS[@]:-}"; do
        [ -n "$pid" ] || continue
        for _ in $(seq 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
        kill -9 "$pid" 2>/dev/null || true
    done
    PIDS=()
}
trap stop_relays EXIT

# Runs a command in the live environment.
# Every name the repository's .env may define is set here (empty = "not set"), because a variable
# already in the environment wins over .env: nothing of the developer's setup reaches these relays
# or the command line run below.
# PUBLIC_URL (the address the round uses) must be set before. PORT and LIVE_EXEC are given in front of the
# call: with LIVE_EXEC=exec the command takes the place of the shell that runs it.
# Arguments:
#   $@ (string): the command and its arguments.
# Returns:
#   The status of the command.
live_env() {
    ${LIVE_EXEC:-} env \
        RELAY_SECRET="live-secret-$(printf 'x%.0s' $(seq 32))" \
        DATABASE_URL="postgresql://askrelay:askrelay@127.0.0.1:5432/$DATABASE" \
        S3_ENDPOINT="" S3_ACCESS_KEY="" S3_SECRET_KEY="" S3_BUCKET="askrelay-live" \
        LLM_PROVIDER="fake" EMBED_MODEL="fake" LLM_WARM="off" PRACTICE_SCOPE="own" \
        ANTHROPIC_API_KEY="" ANTHROPIC_AUTH_TOKEN="" ANTHROPIC_BASE_URL="" LLM_API_KEY="" \
        LLM_MODEL="" LLM_BASE_URL="" LLM_STRUCTURED="" REPLY_LANGUAGE="" \
        PROFILE_5="" PROFILE_10="" PROFILE_30="" PROFILE_60="" \
        FAKE_TTFA_S="0.2" FAKE_REVIEW_S="0.8" \
        ASKS_VIA="" EMBED_EVERY_S="0.5" RESPONSE_WAIT_MAX_SECONDS="" REVIEW_GRACE_SECONDS="" \
        MAX_IMAGES_PER_ASK="" MAX_IMAGE_BYTES="" RETENTION_DAYS="" \
        GOOGLE_CLIENT_ID="" APPLE_BUNDLE_ID="" GOOGLE_JWKS_URL="" APPLE_JWKS_URL="" \
        RELAY_NAME="Live Relay" HOST="127.0.0.1" \
        PYTHON_RELAY_URL="http://127.0.0.1:$PYTHON_PORT" PUBLIC_URL="$PUBLIC_URL" \
        "$@"
}

# What a token, and a password made up by the Swift tests, look like. The relays' logs are searched for them too.
TOKEN_SHAPE='[0-9a-f]{32}\.[0-9a-f]{64}'
PASSWORD_SHAPE='pw [0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}'

# Hides tokens and passwords in the text that passes through it, line by line.
# A failed expectation prints the values it compared. A token (and a password this run made up)
# never reaches the terminal: this filter stands between the tests and it.
masked() {
    sed -u -E -e "s/$TOKEN_SHAPE/<token>/g" -e "s/$PASSWORD_SHAPE/<password>/g"
}

# Tells whether nothing listens on a port of this machine.
# Arguments:
#   $1 (port number)
# Returns:
#   0 when a connection to it fails, else 1.
port_is_free() {
    ! (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
}

# Waits until a relay says it is healthy. Ends the script if it stops or stays silent.
# 300 tries, 0.2 s apart: about a minute when nothing listens, more when it is slow to answer (2 s at most for one try).
# Arguments:
#   $1 (URL): its address, without a path.
#   $2 (process id): looked at before each try, so that a relay that refused to start is not waited for.
#   $3 (string): its name, for the message.
# Returns:
#   0 once it is healthy, never anything else.
wait_for() {
    for _ in $(seq 300); do
        kill -0 "$2" 2>/dev/null || fail "the $3 relay stopped while starting"
        [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "$1/healthz" || true)" = 200 ] && return 0
        sleep 0.2
    done
    fail "the $3 relay did not answer at $1"
}

# Starts the Python relay and waits for it. It applies the migrations: start it before the Rust relay.
# Arguments:
#   $1 (string): front or alone, for the name of its log file.
start_python() {
    # `exec`: the pid kept in PIDS is the relay itself, not a shell in front of it.
    (cd "$ROOT/relay-py" && LIVE_EXEC=exec PORT=$PYTHON_PORT live_env "$PYTHON" -m uvicorn app.main:app --host 127.0.0.1 --port "$PYTHON_PORT") \
        >"$LOGS/python-$1.log" 2>&1 &
    PIDS+=($!)
    wait_for "http://127.0.0.1:$PYTHON_PORT" $! Python
}

# Starts the Rust relay, the front door, and waits for it.
start_rust() {
    (cd "$ROOT" && LIVE_EXEC=exec PORT=$FRONT_PORT live_env "$ROOT/relay-rs/target/release/relay-rs") >"$LOGS/rust.log" 2>&1 &
    PIDS+=($!)
    wait_for "http://127.0.0.1:$FRONT_PORT" $! Rust
}

# Runs the relay's command line in the live environment. Capture what it prints, never show it: it holds codes.
# Arguments:
#   $@ (string): what follows `python -m app.account`.
# Returns:
#   The status of the command.
account_cli() {
    (cd "$ROOT/relay-py" && live_env "$PYTHON" -m app.account "$@" 2>&1)
}

# Prints one value from the live database.
# Arguments:
#   $1 (SQL): a query of one row and one column.
sql() {
    docker compose -f "$ROOT/docker-compose.yml" exec -T db psql -U askrelay -d "$DATABASE" -tAc "$1"
}

# Runs one round against the relay that is up, and ends the script at the first thing that is wrong.
# Invites and a reset code from the command line, the Swift live tests in Docker, then what only the
# database can show (the note of each ask, the subject of a session, that a deleted account is gone), and
# that no log holds a token, a password, the reset code or an email.
# Arguments:
#   $1 (string): rust or python, the relay that answers the asks.
#   $2 (URL): its address, without a path.
run_round() {
    local kind=$1 url=$2 invites="" code out status email password reset
    say "round '$kind' at $url"
    for _ in $(seq 12); do
        out=$(account_cli invite) || fail "app.account invite"
        code=$(printf '%s\n' "$out" | sed -n 's/^Invite code: //p')
        [ -n "$code" ] || fail "app.account invite printed no code"
        invites="$invites${invites:+,}$code"
    done
    # An account whose password nobody knows any more, and its reset code from the command line.
    out=$(account_cli invite) || fail "app.account invite"
    code=$(printf '%s\n' "$out" | sed -n 's/^Invite code: //p')
    email="reset-$RUN_ID-$kind@example.org"
    password=$(od -An -N18 -tx1 /dev/urandom | tr -d ' \n')
    status=$(printf '%s' "{\"email\":\"$email\",\"password\":\"$password\",\"name\":\"Forgot It\",\"invite_code\":\"$code\"}" \
        | curl -s -o /dev/null -w '%{http_code}' --max-time 20 -X POST "$url/v1/auth/email/signup" \
            -H 'Content-Type: application/json' --data-binary @-)
    [ "$status" = 201 ] || fail "signing up the account for the reset answered $status"
    out=$(account_cli reset "$email") || fail "app.account reset"
    reset=$(printf '%s\n' "$out" | sed -n "s/^Reset code for .*: //p")
    [ -n "$reset" ] || fail "app.account reset printed no code"

    local photo=()
    [ -f "$ROOT/sample.jpg" ] && photo=(-v "$ROOT/sample.jpg:/photo.jpg:ro" -e ASKRELAY_LIVE_PHOTO=/photo.jpg)
    docker run --rm --network host -v "$ROOT/ios:/work:ro" -v "$VOLUME:/build" -w /work "${photo[@]}" \
        -e ASKRELAY_LIVE_URL="$url" -e ASKRELAY_LIVE_KIND="$kind" -e ASKRELAY_LIVE_RUN="$RUN_ID" \
        -e ASKRELAY_LIVE_INVITES="$invites" -e ASKRELAY_LIVE_RESET_EMAIL="$email" -e ASKRELAY_LIVE_RESET_CODE="$reset" \
        -e ASKRELAY_LIVE_NOT_A_RELAY="http://127.0.0.1:9000" \
        "$IMAGE" swift test --scratch-path /build -Xswiftc -warnings-as-errors --filter LiveRelayTests 2>&1 | masked \
        || fail "the Swift live tests of round '$kind'"

    # Journey h, seen from the database: the notes the relay stored for this run's asks.
    local task="Answer the question(s) in the photo." tag="Live run $RUN_ID $kind"
    [ "$(sql "select count(*) from asks where note = '$task Write the explanations in French. $tag: one word only.'")" = 1 ] \
        || fail "the language and the instruction did not reach the relay as the ask's note ($kind)"
    [ "$(sql "select count(*) from asks where note = '$task fake:ttfa=30 $tag'")" = 1 ] \
        || fail "the instruction that starts with fake: did not reach the relay behind the task sentence ($kind)"
    [ "$(sql "select count(*) from asks where note like 'fake:%'")" = 0 ] \
        || fail "an ask was sent with a note that starts with fake: ($kind)"
    [ "$(sql "select count(*) from sessions where subject = 'Chemistry, $tag'")" -ge 1 ] \
        || fail "the subject did not reach the relay ($kind)"
    [ "$(sql "select count(*) from users where email like '%$RUN_ID-$kind-deleted@example.org'")" = 0 ] \
        || fail "a deleted account is still in the database ($kind)"
    # Nothing the run typed or received is in a relay's log.
    if grep -l -F -e "$password" -e "$reset" -e "$email" "$LOGS"/*.log >/dev/null 2>&1; then
        fail "a relay logged an email, a password or a code ($kind)"
    fi
    if grep -l -E -e "$TOKEN_SHAPE" -e "$PASSWORD_SHAPE" -e '@example\.org' "$LOGS"/python-*.log "$LOGS"/rust.log >/dev/null 2>&1; then
        fail "a relay logged a token, a password or an email ($kind)"
    fi
    say "round '$kind' passed"
}

# ------------------------------------------------------------------------------------ set up

docker info >/dev/null 2>&1 || fail "Docker is not running (start dockerd, then: docker compose up -d)"
docker compose -f "$ROOT/docker-compose.yml" up -d >/dev/null 2>&1 || fail "docker compose up -d"
for _ in $(seq 60); do
    docker compose -f "$ROOT/docker-compose.yml" exec -T db pg_isready -U askrelay >/dev/null 2>&1 && break
    sleep 1
done
# Asked of the maintenance database `postgres`: the developer database is not opened, even for this.
exists=$(docker compose -f "$ROOT/docker-compose.yml" exec -T db psql -U askrelay -d postgres -tAc \
    "select 1 from pg_database where datname = '$DATABASE'") || fail "Postgres does not answer"
if [ "$exists" != 1 ]; then
    docker compose -f "$ROOT/docker-compose.yml" exec -T db psql -U askrelay -d postgres -qc "create database $DATABASE" \
        || fail "create database $DATABASE"
fi

port_is_free $FRONT_PORT || fail "port $FRONT_PORT is in use"
port_is_free $PYTHON_PORT || fail "port $PYTHON_PORT is in use"
[ -x "$ROOT/relay-rs/target/release/relay-rs" ] || (cd "$ROOT/relay-rs" && cargo build --release) || fail "cargo build --release"
PYTHON=$(cd "$ROOT/relay-py" && uv run python -c 'import sys; print(sys.executable)') || fail "uv run (cd relay-py && uv sync)"

# Built once, before any relay runs, so a compile error costs no relay start.
docker run --rm -v "$ROOT/ios:/work:ro" -v "$VOLUME:/build" -w /work "$IMAGE" \
    swift build --build-tests --scratch-path /build -Xswiftc -warnings-as-errors >"$LOGS/swift-build.log" 2>&1 \
    || { tail -40 "$LOGS/swift-build.log"; fail "the Swift package does not build"; }

# ------------------------------------------------------------------------------------ rounds

if [ "$ONLY" != python ]; then
    PUBLIC_URL="http://127.0.0.1:$FRONT_PORT"
    start_python front   # first: it applies the migrations
    start_rust
    run_round rust "http://127.0.0.1:$FRONT_PORT"
    stop_relays
fi
if [ "$ONLY" != rust ]; then
    PUBLIC_URL="http://127.0.0.1:$PYTHON_PORT"
    start_python alone
    run_round python "http://127.0.0.1:$PYTHON_PORT"
    stop_relays
fi

rm -rf "$LOGS"
say "all passed"
