#!/usr/bin/env bash
#
# Upgrade test: data written by the previous Hermes version must survive the
# upgrade to the version pinned in this checkout.
#
#   scripts/test-upgrade.sh          run the test (needs Docker)
#   scripts/test-upgrade.sh --pick   only print the previous version it would use
#
# 1. Picks the previous version: the pin in hermes/Dockerfile on the base branch
#    if this checkout changes it, else the most recent different pin in the git
#    history of that file (so the test always has something to upgrade from).
# 2. Builds the previous image from hermes/ at that commit (what a Railway
#    project runs before the upgrade) and boots it on a fresh volume.
# 3. Creates synthetic data through Hermes (no model provider, no LLM call): a
#    chat session with messages, a cron job, a changed setting, a memory entry.
#    Reads it all back, then stops the container cleanly.
# 4. Boots the image built from this checkout on the same volume, waits until it
#    is healthy and reads the same data back through Hermes.
#
# Exits non-zero on the first failed check, naming both versions. The container
# and volume are removed on exit unless KEEP=1.
#
# Environment:
#   BASE_REF      base branch (default origin/$GITHUB_BASE_REF, else origin/main)
#   TEST_PORT     host port for the Webapp (default 19121)
#   BOOT_TIMEOUT  seconds to wait for each boot (default 300)
#   STOP_TIMEOUT  seconds the old version gets to stop (default 90)
#   KEEP=1        keep the container and volume for inspection
# pass() always returns 0, so `cond && pass .. || fail ..` is a safe if/else.
# shellcheck disable=SC2015
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_PORT="${TEST_PORT:-19121}"
BOOT_TIMEOUT="${BOOT_TIMEOUT:-300}"
STOP_TIMEOUT="${STOP_TIMEOUT:-90}"
RUN_ID="$(head -c4 /dev/urandom | od -An -tx1 | tr -d ' \n')"
NAME="hermes-upgrade-${RUN_ID}"
VOL="hermes-upgrade-data-${RUN_ID}"
OLD_IMAGE="hermes-railway:upgrade-old"
NEW_IMAGE="hermes-railway:upgrade-new"
BASE="http://127.0.0.1:${TEST_PORT}"
FAKE_TS_HOST="hermes.tail0000.ts.net"
WORK=""
UPGRADE="Hermes upgrade" # "Hermes upgrade v1 -> v2" once both versions are known

PASS=0
pass() { PASS=$((PASS + 1)); printf '  \033[32mok\033[0m   %s\n' "$*"; }
fail() {
    printf '  \033[31mFAIL\033[0m %s: %s\n' "$UPGRADE" "$*" >&2
    if command -v docker >/dev/null 2>&1 && docker inspect "$NAME" >/dev/null 2>&1; then
        echo "---- last hermes logs ----" >&2
        docker logs --tail 60 "$NAME" 2>&1 | sed 's/^/  | /' >&2
    fi
    exit 1
}
step() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }

need() { command -v "$1" >/dev/null 2>&1 || { echo "missing dependency: $1" >&2; exit 2; }; }
need git

# --------------------------------------------------------------------------
# "VERSION DIGEST" pinned by the Dockerfile on stdin; empty if either is missing.
pin_of() {
    awk -F= '/^ARG HERMES_VERSION=/ && v == "" {v = $2} /^ARG HERMES_DIGEST=/ && d == "" {d = $2}
             END {if (v != "" && d != "") print v, d}'
}

# Sets OLD_COMMIT, OLD_VERSION and OLD_DIGEST.
pick_previous() {
    local base_ref="${BASE_REF:-origin/${GITHUB_BASE_REF:-main}}" base commit commits pin
    if git -C "$ROOT" rev-parse -q --verify "${base_ref}^{commit}" >/dev/null; then
        # What this checkout is based on, even if the base branch has moved since.
        # On a push to main that is HEAD itself.
        base="$(git -C "$ROOT" merge-base HEAD "$base_ref")" || fail "no common history with $base_ref"
    elif [ -n "${BASE_REF:-}${GITHUB_BASE_REF:-}" ]; then
        fail "base branch $base_ref not found (the checkout needs fetch-depth: 0)"
    else
        base="$(git -C "$ROOT" rev-parse HEAD)"
    fi
    # The base's own pin first, then older ones; the first that differs wins.
    commits="$(git -C "$ROOT" log --first-parent --format=%H "$base" -- hermes/Dockerfile)"
    for commit in "$base" $commits; do
        pin="$(git -C "$ROOT" show "$commit:hermes/Dockerfile" 2>/dev/null | pin_of || true)"
        if [ -n "$pin" ] && [ "$pin" != "$NEW_VERSION $NEW_DIGEST" ]; then
            OLD_COMMIT="$commit"
            read -r OLD_VERSION OLD_DIGEST <<<"$pin"
            return 0
        fi
    done
    fail "no earlier pin than $NEW_VERSION in the history of hermes/Dockerfile (shallow clone? the checkout needs fetch-depth: 0)"
}

read -r NEW_VERSION NEW_DIGEST <<<"$(pin_of <"$ROOT/hermes/Dockerfile")" || true
[ -n "${NEW_VERSION:-}" ] && [ -n "${NEW_DIGEST:-}" ] || fail "no HERMES_VERSION and HERMES_DIGEST in hermes/Dockerfile"
pick_previous
UPGRADE="Hermes upgrade $OLD_VERSION -> $NEW_VERSION"
echo "$UPGRADE"
echo "  old: $OLD_VERSION@$OLD_DIGEST (hermes/ at ${OLD_COMMIT:0:7})"
echo "  new: $NEW_VERSION@$NEW_DIGEST (this checkout)"
[ "${1:-}" != --pick ] || exit 0

need docker
need curl
need jq
need openssl

cleanup() {
    local rc=$?
    [ -n "$WORK" ] && rm -rf "$WORK"
    if [ "${KEEP:-0}" = 1 ]; then
        echo "KEEP=1: leaving $NAME $VOL in place"
        exit "$rc"
    fi
    docker rm -f "$NAME" >/dev/null 2>&1 || true
    docker volume rm "$VOL" >/dev/null 2>&1 || true
    exit "$rc"
}
trap cleanup EXIT INT TERM

# --------------------------------------------------------------------------
PASSWORD="$(openssl rand -hex 16)"
SECRET="$(openssl rand -base64 32)"
TOKEN="$(openssl rand -hex 32)"

# boot IMAGE VERSION: start it on the volume and wait until /api/status is healthy.
boot() {
    local image="$1" version="$2" status="" deadline
    docker run -d --name "$NAME" \
        -p "127.0.0.1:${TEST_PORT}:9120" \
        -v "$VOL:/opt/data" \
        -e HERMES_DASHBOARD_BASIC_AUTH_USERNAME=admin \
        -e HERMES_DASHBOARD_BASIC_AUTH_PASSWORD="$PASSWORD" \
        -e HERMES_DASHBOARD_BASIC_AUTH_SECRET="$SECRET" \
        -e HERMES_DASHBOARD_SESSION_TOKEN="$TOKEN" \
        "$image" >/dev/null || fail "docker run $version"
    printf '  ..   waiting for /api/status (up to %ss)' "$BOOT_TIMEOUT"
    deadline=$(( $(date +%s) + BOOT_TIMEOUT ))
    while :; do
        if ! docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null | grep -q true; then
            echo; fail "$version exited during boot"
        fi
        status="$(curl -s -m 5 "${BASE}/api/status" || true)"
        if printf '%s' "$status" | jq -e '.gateway_running == true and .overall == "ok"' >/dev/null 2>&1; then
            echo; break
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            echo; fail "$version not healthy after ${BOOT_TIMEOUT}s (last: ${status:-<no response>})"
        fi
        printf '.'; sleep 3
    done
    pass "$version is healthy (reports version $(printf '%s' "$status" | jq -r .version))"
}

# api PATH [curl args...] -> body; non-zero (with the body) on an HTTP error.
api() {
    local path="$1"; shift
    curl -sS --fail-with-body -m 30 -H "Host: ${FAKE_TS_HOST}" -H "X-Hermes-Session-Token: ${TOKEN}" \
        "$@" "${BASE}${path}"
}
post() { api "$1" -H 'Content-Type: application/json' -d "$2"; }
# In the container, as the hermes user. Only stdout is the result; stderr is shown on failure.
on_hermes() { docker exec -u hermes -e HOME=/opt/data -w /opt/hermes "$NAME" "$@" 2>"$WORK/stderr"; }
hermes_python() { on_hermes /opt/hermes/.venv/bin/python -c "$@"; }

# Synthetic data. The values carry the run id, so no default can match them.
SESSION_ID="upgrade-test-${RUN_ID}"
SESSION_TITLE="Upgrade test ${RUN_ID}"
MESSAGES="$(jq -nc --arg id "$RUN_ID" \
    '[{role: "user", content: "question \($id)"}, {role: "assistant", content: "answer \($id)"}]')"
CRON_NAME="upgrade-test-${RUN_ID}"
CRON_PROMPT="synthetic prompt ${RUN_ID}"
CRON_SCHEDULE="0 0 29 2 *" # February 29: never due during the test
SETTING="agent.max_turns"  # unset by default
SETTING_VALUE=$((1000 + 0x${RUN_ID} % 9000))
MEMORY="Upgrade test memory entry ${RUN_ID}"

# The memory tool the agent uses to write; the memory block of its prompt to read.
memory_add='import sys
from tools.memory_tool import load_on_disk_store, memory_tool
print(memory_tool(action="add", target="memory", content=sys.argv[1], store=load_on_disk_store()))'
memory_read='from tools.memory_tool import load_on_disk_store
print(load_on_disk_store().format_for_system_prompt("memory") or "")'

create_data() {
    local out
    out="$(post /api/sessions/import "$(jq -nc --arg id "$SESSION_ID" --arg title "$SESSION_TITLE" --argjson messages "$MESSAGES" \
        '{request_id: $id, expected_revision: 0, sessions: [{id: $id, source: "cli", title: $title, messages: $messages}]}')" 2>&1)" \
        && jq -e '.imported == 1' <<<"$out" >/dev/null 2>&1 || fail "$OLD_VERSION did not create the chat session: $out"
    out="$(post /api/cron/jobs "$(jq -nc --arg name "$CRON_NAME" --arg prompt "$CRON_PROMPT" --arg schedule "$CRON_SCHEDULE" \
        '{name: $name, prompt: $prompt, schedule: $schedule, deliver: "local"}')" 2>&1)" \
        || fail "$OLD_VERSION did not create the cron job: $out"
    out="$(on_hermes hermes config set "$SETTING" "$SETTING_VALUE")" \
        || fail "$OLD_VERSION did not change the setting: $out $(cat "$WORK/stderr")"
    out="$(hermes_python "$memory_add" "$MEMORY")" && tail -n1 <<<"$out" | jq -e '.success == true and .staged != true' >/dev/null 2>&1 \
        || fail "$OLD_VERSION did not save the memory entry: $out $(cat "$WORK/stderr")"
}

# check_data VERSION: every item reads back through Hermes with exactly the
# value written. Empty output, an error or a missing item fails.
check_data() {
    local version="$1" out got
    out="$(api "/api/sessions/${SESSION_ID}" 2>&1)" || fail "$version cannot read the chat session: $out"
    got="$(jq -r '.title // empty' <<<"$out" 2>/dev/null || true)"
    [ "$got" = "$SESSION_TITLE" ] || fail "wrong chat session title in $version: '$got' (want '$SESSION_TITLE')"
    out="$(api "/api/sessions/${SESSION_ID}/messages" 2>&1)" || fail "$version cannot read the chat messages: $out"
    got="$(jq -c '[.messages[] | {role, content}]' <<<"$out" 2>/dev/null || true)"
    [ "$got" = "$MESSAGES" ] && pass "$version reads the chat session and its 2 messages" \
        || fail "wrong chat messages in $version: '$got' (want '$MESSAGES')"

    out="$(api /api/cron/jobs 2>&1)" || fail "$version cannot list the cron jobs: $out"
    got="$(jq -c --arg name "$CRON_NAME" \
        '[.[] | select(.name == $name) | [.prompt, .schedule.expr, .enabled, (.next_run_at != null)]]' <<<"$out" 2>/dev/null || true)"
    [ "$got" = "$(jq -nc --arg prompt "$CRON_PROMPT" --arg schedule "$CRON_SCHEDULE" '[[$prompt, $schedule, true, true]]')" ] \
        && pass "$version lists the cron job, enabled and scheduled" || fail "cron job missing or changed in $version: '$got' in: $out"

    # With a broken config.yaml, `config get` answers from a backup and only warns.
    out="$(on_hermes hermes config check)" || fail "$version finds config.yaml broken: $out $(cat "$WORK/stderr")"
    out="$(on_hermes hermes config get "$SETTING")" || fail "$version cannot read $SETTING: $out $(cat "$WORK/stderr")"
    got="$(tail -n1 <<<"$out" | tr -d "'\" ")"
    [ "$got" = "$SETTING_VALUE" ] && pass "$version uses the changed setting ($SETTING = $got)" \
        || fail "wrong $SETTING in $version: '$got' (want $SETTING_VALUE)"

    out="$(hermes_python "$memory_read")" || fail "$version cannot read the memory: $out $(cat "$WORK/stderr")"
    grep -qF -- "$MEMORY" <<<"$out" && pass "$version puts the memory entry in the agent's prompt" \
        || fail "memory entry missing in $version: ${out:-<empty>}"
}

# --------------------------------------------------------------------------
step "Build $OLD_VERSION and $NEW_VERSION"
WORK="$(mktemp -d)"
git -C "$ROOT" archive "$OLD_COMMIT" hermes | tar -x -C "$WORK" || fail "cannot export hermes/ at $OLD_COMMIT"
docker build -q -t "$OLD_IMAGE" "$WORK/hermes" >/dev/null || fail "docker build of $OLD_VERSION"
docker build -q -t "$NEW_IMAGE" "$ROOT/hermes" >/dev/null || fail "docker build of $NEW_VERSION"
pass "built both images"

step "$OLD_VERSION on a fresh volume"
docker volume create "$VOL" >/dev/null
boot "$OLD_IMAGE" "$OLD_VERSION"
create_data
check_data "$OLD_VERSION"
docker stop -t "$STOP_TIMEOUT" "$NAME" >/dev/null || fail "docker stop of $OLD_VERSION"
code="$(docker inspect -f '{{.State.ExitCode}}' "$NAME")"
[ "$code" != 137 ] && pass "$OLD_VERSION stopped cleanly (exit code $code)" \
    || fail "$OLD_VERSION did not stop within ${STOP_TIMEOUT}s and was killed"
docker rm "$NAME" >/dev/null

step "$NEW_VERSION on the same volume"
boot "$NEW_IMAGE" "$NEW_VERSION"
check_data "$NEW_VERSION"

printf '\n\033[32m%s: all %d checks passed.\033[0m\n' "$UPGRADE" "$PASS"
