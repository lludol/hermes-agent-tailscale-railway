#!/usr/bin/env bash
#
# Local smoke test for hermes-agent-tailscale-railway.
#
#   scripts/test-local.sh
#
# 1. Builds the hermes image (hermes/Dockerfile).
# 2. Boots it WITHOUT Tailscale on 127.0.0.1:$TEST_PORT, with throwaway secrets
#    and a temporary volume.
# 3. Waits for /api/status, then checks the Webapp, the sign-in gate, the
#    session token, the WebSocket endpoints and the ts.net Host header.
#
# 4. Boots the tailscale service and checks the zero-config first boot: a
#    Tailscale login link in the logs, /healthz 503 until sign-in, root-only state.
#
# 5. Outbound tailnet access (TAILNET_ACCESS) against a second Headscale with
#    access rules and a peer running HTTP and SSH: nothing changes when off;
#    when on, `tailnet` works and Hermes's own processes reach the tailnet
#    through the tailnet-router service (plain curl/urllib/httpx, no wrapper)
#    while public traffic, including other tailnets' *.ts.net names, connects
#    directly; TAILNET_DOMAIN scopes names (unset: IPs only); user proxy
#    variables or TAILNET_ROUTE_HERMES=off turn that routing off; a router
#    that cannot start falls back to direct connections; denied rules fail
#    with a readable error.
#
# Optional real-tailnet test: TS_INTERACTIVE=1 prints the login link and waits
# for you to open it (or export TS_AUTHKEY for an unattended run). It then checks
# that `tailscale serve` comes up and, if this machine is on the same tailnet,
# fetches https://<node>.ts.net/api/status. The test machine is logged out at
# the end; remove it from the Tailscale admin console afterwards.
#
# Exits non-zero on the first failed check. Containers and volumes are removed
# on exit unless KEEP=1.
#
# Environment:
#   TEST_PORT     host port for the Webapp (default 19120)
#   BOOT_TIMEOUT  seconds to wait for /api/status (default 300)
#   TS_INTERACTIVE=1  real tailnet test via the login link (optional)
#   TS_AUTHKEY        real tailnet test with an auth key (optional)
#   TS_LOGIN_TIMEOUT  seconds to wait for sign-in (default 600)
#   TS_HOSTNAME   node name for the tailscale part (default hermes-test-<random>)
#   KEEP=1        keep containers/volumes for inspection
# pass() always returns 0, so `cond && pass .. || fail ..` is a safe if/else.
# shellcheck disable=SC2015
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_PORT="${TEST_PORT:-19120}"
BOOT_TIMEOUT="${BOOT_TIMEOUT:-300}"
RUN_ID="$(head -c4 /dev/urandom | od -An -tx1 | tr -d ' \n')"
NAME="hermes-test-${RUN_ID}"
TS_NAME="hermes-ts-test-${RUN_ID}"
NET="hermes-test-net-${RUN_ID}"
VOL="hermes-test-data-${RUN_ID}"
TS_VOL="hermes-test-ts-${RUN_ID}"
HS_NAME="hermes-hs-test-${RUN_ID}"
E2E_NODE="hermes-e2e-node-${RUN_ID}"
E2E_CLIENT="hermes-e2e-client-${RUN_ID}"
E2E_SOCKS_PORT="${E2E_SOCKS_PORT:-11055}"
OUT_HS="hermes-out-hs-${RUN_ID}"
OUT_NODE="hermes-out-node-${RUN_ID}"
OUT_PEER="hermes-out-peer-${RUN_ID}"
OUT_WEB="hermes-out-web-${RUN_ID}"
OUT_HERMES="hermes-out-hermes-${RUN_ID}"
OUT_USERPROXY="hermes-out-userproxy-${RUN_ID}"
OUT_MISMATCH="hermes-out-mismatch-${RUN_ID}"
OUT_BLOCKER="hermes-out-blocker-${RUN_ID}"
OUT_BROKEN="hermes-out-broken-${RUN_ID}"
OUT_DIR=""
# Plain upstream Tailscale image for the e2e client, read from tailscale/Dockerfile.
dockerfile_arg() { sed -n "s/^ARG $2=//p" "$ROOT/$1/Dockerfile" | head -n1; }
TS_UPSTREAM_IMAGE="tailscale/tailscale:$(dockerfile_arg tailscale TS_VERSION)@$(dockerfile_arg tailscale TS_DIGEST)"
# Pinned like the Dockerfiles. Headscale: open-source Tailscale control server.
HEADSCALE_IMAGE="headscale/headscale:v0.29.8@sha256:f549a444481d7ab0ad8b506a7ee43cadb00001a20fbaec34b56f8ccb136735e0"
IMAGE="hermes-railway:test"
TS_IMAGE="hermes-railway-tailscale:test"
BASE="http://127.0.0.1:${TEST_PORT}"
FAKE_TS_HOST="hermes.tail0000.ts.net"

PASS=0
pass() { PASS=$((PASS + 1)); printf '  \033[32mok\033[0m   %s\n' "$*"; }
fail() {
    printf '  \033[31mFAIL\033[0m %s\n' "$*" >&2
    if docker inspect "$NAME" >/dev/null 2>&1; then
        echo "---- last hermes logs ----" >&2
        docker logs --tail 60 "$NAME" 2>&1 | sed 's/^/  | /' >&2
    fi
    exit 1
}
step() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }

cleanup() {
    local rc=$?
    if [ "${KEEP:-0}" = 1 ]; then
        echo "KEEP=1: leaving $NAME ${TS_NAME} $VOL $TS_VOL $NET in place"
        exit "$rc"
    fi
    if docker inspect "$TS_NAME" >/dev/null 2>&1; then
        # Remove the node from the tailnet (ephemeral keys also expire on their own).
        docker exec "$TS_NAME" tailscale logout >/dev/null 2>&1 || true
        docker rm -f "$TS_NAME" >/dev/null 2>&1 || true
    fi
    docker rm -f "$NAME" "$HS_NAME" "$E2E_NODE" "$E2E_CLIENT" >/dev/null 2>&1 || true
    docker rm -f -v "$OUT_WEB" "$OUT_HERMES" "$OUT_USERPROXY" "$OUT_MISMATCH" "$OUT_BROKEN" "$OUT_BLOCKER" "$OUT_NODE" "$OUT_PEER" "$OUT_HS" >/dev/null 2>&1 || true
    [ -n "$OUT_DIR" ] && rm -rf "$OUT_DIR"
    docker volume rm "$VOL" "$TS_VOL" >/dev/null 2>&1 || true
    docker network rm "$NET" >/dev/null 2>&1 || true
    exit "$rc"
}
trap cleanup EXIT INT TERM

need() { command -v "$1" >/dev/null 2>&1 || { echo "missing dependency: $1" >&2; exit 2; }; }
need docker
need curl
need jq
need openssl

# http_code METHOD PATH [curl args...] -> prints the status code ("000" on error)
http_code() {
    local path="$1"; shift
    curl -s -o /dev/null -m 10 -w '%{http_code}' "$@" "${BASE}${path}" || true
}

# ws_code PATH [curl args...] -> status code of a WebSocket upgrade (101 = upgraded)
ws_code() {
    local path="$1"; shift
    curl -s -o /dev/null -m 3 -w '%{http_code}' \
        -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
        -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' \
        "$@" "${BASE}${path}" || true
}

# --------------------------------------------------------------------------
step "Build hermes image"
docker build -q -t "$IMAGE" "$ROOT/hermes" >/dev/null || fail "docker build hermes"
pass "built $IMAGE"

USERNAME="admin"
PASSWORD="$(openssl rand -hex 16)"
SECRET="$(openssl rand -base64 32)"
TOKEN="$(openssl rand -hex 32)"

docker network create "$NET" >/dev/null
docker volume create "$VOL" >/dev/null

# One less than there are, for the HERMES_CPUS check.
TEST_CPUS=$(( $(docker run --rm --entrypoint nproc "$IMAGE") - 1 ))
[ "$TEST_CPUS" -ge 1 ] || fail "this test needs at least 2 processors"

step "Boot hermes (no Tailscale) on ${BASE}"
docker run -d --name "$NAME" \
    --network "$NET" --network-alias hermes \
    -p "127.0.0.1:${TEST_PORT}:9120" \
    -v "$VOL:/opt/data" \
    -e HERMES_DASHBOARD_BASIC_AUTH_USERNAME="$USERNAME" \
    -e HERMES_DASHBOARD_BASIC_AUTH_PASSWORD="$PASSWORD" \
    -e HERMES_DASHBOARD_BASIC_AUTH_SECRET="$SECRET" \
    -e HERMES_DASHBOARD_SESSION_TOKEN="$TOKEN" \
    -e HERMES_CPUS="$TEST_CPUS" \
    "$IMAGE" >/dev/null || fail "docker run hermes"
pass "container $NAME started"

printf '  ..   waiting for /api/status (up to %ss)' "$BOOT_TIMEOUT"
status=""
deadline=$(( $(date +%s) + BOOT_TIMEOUT ))
while :; do
    if ! docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null | grep -q true; then
        echo; fail "container exited during boot"
    fi
    status="$(curl -s -m 5 "${BASE}/api/status" || true)"
    if printf '%s' "$status" | jq -e '.gateway_running == true and .overall == "ok"' >/dev/null 2>&1; then
        echo; break
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
        echo; fail "/api/status not healthy after ${BOOT_TIMEOUT}s (last: ${status:-<no response>})"
    fi
    printf '.'; sleep 3
done
pass "/api/status healthy: version $(printf '%s' "$status" | jq -r .version), gateway $(printf '%s' "$status" | jq -r .gateway_state)"

# --------------------------------------------------------------------------
step "Boot path and config"
logs="$(docker logs "$NAME" 2>&1)"
printf '%s' "$logs" | grep -q 's6-rc: info: service legacy-services successfully started' \
    && pass "s6-overlay supervision tree started (entrypoint is PID 1)" \
    || fail "s6 supervision tree did not start"
printf '%s' "$logs" | grep -q '\[railway-init\] webapp: host=:: port=9120' \
    && pass "railway-init configured the Webapp" \
    || fail "railway-init log line missing"
printf '%s' "$logs" | grep -q 'not PID 1' && fail "entrypoint fell back to the non-PID-1 path"

# docker exec starts outside of the limit, so ask the running processes.
cpus_of() { docker exec "$NAME" sh -c 'taskset -cp "$1" | sed "s/.*: //" | tr "," "\n" | while IFS=- read -r a b; do seq "$a" "${b:-$a}"; done | wc -l' sh "$1"; }
gateway="$(docker exec "$NAME" pgrep -f '[g]ateway run' || true)"
[ -n "$gateway" ] || fail "no gateway process found"
for pid in 1 $gateway; do
    [ "$(cpus_of "$pid")" = "$TEST_CPUS" ] || fail "process $pid may use $(cpus_of "$pid") processors, not $TEST_CPUS"
done
pass "HERMES_CPUS=$TEST_CPUS limits the supervisor and the gateway"
bad="$(docker run --rm --entrypoint /opt/railway/cpu-limit.sh -e HERMES_CPUS=lots "$IMAGE" 2>&1)" \
    && [[ "$bad" == *"HERMES_CPUS='lots' must be a whole number"* ]] \
    && pass "a bad HERMES_CPUS only warns" || fail "unexpected answer to a bad HERMES_CPUS: $bad"

host="$(docker exec "$NAME" hermes config get webapp.host 2>/dev/null | tail -1 | tr -d "'\" ")"
[ "$host" = "::" ] && pass "config.yaml webapp.host = ::" || fail "webapp.host is '$host'"

owner="$(docker exec "$NAME" stat -c '%U' /opt/data/config.yaml)"
[ "$owner" = "hermes" ] && pass "config.yaml owned by hermes" || fail "config.yaml owned by $owner"

# --------------------------------------------------------------------------
step "Sign-in gate"
printf '%s' "$status" | jq -e '.auth_required == true' >/dev/null \
    && pass "auth_required = true" || fail "auth_required is not true"
printf '%s' "$status" | jq -e '(.auth_providers | index("basic")) and (.auth_providers | index("session-token"))' >/dev/null \
    && pass "auth_providers include basic + session-token: $(printf '%s' "$status" | jq -c .auth_providers)" \
    || fail "unexpected auth_providers: $(printf '%s' "$status" | jq -c .auth_providers)"

# --------------------------------------------------------------------------
step "Webapp"
code="$(http_code / -H "Host: ${FAKE_TS_HOST}")"
[ "$code" = 302 ] && pass "GET / -> 302 (redirect to sign-in)" || fail "GET / -> $code (want 302)"
code="$(http_code /login -H "Host: ${FAKE_TS_HOST}")"
[ "$code" = 200 ] && pass "GET /login -> 200" || fail "GET /login -> $code"
code="$(http_code /api/status -H "Host: ${FAKE_TS_HOST}")"
[ "$code" = 200 ] && pass "ts.net Host header accepted" || fail "ts.net Host header -> $code"
code="$(http_code /api/status -H "Host: healthcheck.railway.app")"
[ "$code" = 200 ] && pass "Railway healthcheck Host accepted" || fail "healthcheck Host -> $code"

# --------------------------------------------------------------------------
step "Credentials"
code="$(http_code /api/auth/me -H "Host: ${FAKE_TS_HOST}")"
[ "$code" = 401 ] && pass "no credential -> 401" || fail "no credential -> $code (want 401)"
code="$(http_code /api/auth/me -H "Host: ${FAKE_TS_HOST}" -H "X-Hermes-Session-Token: ${TOKEN}")"
[ "$code" = 200 ] && pass "X-Hermes-Session-Token -> 200" || fail "X-Hermes-Session-Token -> $code"
code="$(http_code /api/auth/me -H "Host: ${FAKE_TS_HOST}" -H "Authorization: Bearer ${TOKEN}")"
[ "$code" = 200 ] && pass "Authorization: Bearer -> 200" || fail "Bearer -> $code"
code="$(http_code /api/auth/me -H "Host: ${FAKE_TS_HOST}" -H "X-Hermes-Session-Token: wrong-$TOKEN")"
[ "$code" = 401 ] && pass "wrong token -> 401" || fail "wrong token -> $code (want 401)"

body="$(jq -nc --arg u "$USERNAME" '{provider:"basic",username:$u,password:"wrong",next:"/"}')"
code="$(http_code /auth/password-login -X POST -H "Host: ${FAKE_TS_HOST}" -H 'Content-Type: application/json' -d "$body")"
[ "$code" = 401 ] && pass "wrong password -> 401" || fail "wrong password -> $code (want 401)"

# --------------------------------------------------------------------------
step "Browser sign-in (username/password, cookie session)"
JAR="$(mktemp)"
login_body="$(jq -nc --arg u "$USERNAME" --arg p "$PASSWORD" '{provider:"basic",username:$u,password:$p,next:"/"}')"
code="$(http_code /auth/password-login -c "$JAR" -b "$JAR" -X POST -H "Host: ${FAKE_TS_HOST}" -H 'Content-Type: application/json' -d "$login_body")"
[ "$code" = 200 ] && pass "POST /auth/password-login -> 200" || fail "password sign-in -> $code"
code="$(http_code / -b "$JAR" -H "Host: ${FAKE_TS_HOST}")"
[ "$code" = 200 ] && pass "GET / with session cookie -> 200 (Webapp loads)" || fail "GET / with cookie -> $code (want 200)"
code="$(http_code /api/auth/me -b "$JAR" -H "Host: ${FAKE_TS_HOST}")"
[ "$code" = 200 ] && pass "GET /api/auth/me with session cookie -> 200" || fail "/api/auth/me with cookie -> $code"
rm -f "$JAR"

# --------------------------------------------------------------------------
step "Desktop sign-in (native PKCE flow with username/password)"
JAR="$(mktemp)"
verifier="$(openssl rand -hex 32)"
challenge="$(printf '%s' "$verifier" | openssl dgst -sha256 -binary | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
loopback="http://127.0.0.1:53682/callback"
code="$(http_code "/auth/native/authorize?provider=basic&code_challenge=${challenge}&code_challenge_method=S256&redirect_uri=${loopback}&state=st1" \
    -c "$JAR" -b "$JAR" -H "Host: ${FAKE_TS_HOST}")"
[ "$code" = 302 ] && pass "GET /auth/native/authorize -> 302 to /login" || fail "native authorize -> $code (want 302)"
next="$(curl -s -m 10 -c "$JAR" -b "$JAR" -H "Host: ${FAKE_TS_HOST}" -H 'Content-Type: application/json' \
    -d "$login_body" "${BASE}/auth/password-login" | jq -r '.next // empty')"
case "$next" in
    "${loopback}?code="*"&state=st1") pass "sign-in hands a one-time code back to Desktop's loopback URL" ;;
    *) fail "native sign-in did not return a loopback code (next='$next')" ;;
esac
auth_code="$(printf '%s' "$next" | sed 's/.*[?&]code=\([^&]*\).*/\1/')"
tokens="$(curl -s -m 10 -H "Host: ${FAKE_TS_HOST}" -H 'Content-Type: application/json' \
    -d "$(jq -nc --arg c "$auth_code" --arg v "$verifier" '{code:$c,code_verifier:$v}')" "${BASE}/auth/native/token")"
access="$(printf '%s' "$tokens" | jq -r '.access_token // empty')"
[ -n "$access" ] && pass "POST /auth/native/token -> access + refresh tokens" || fail "native token exchange failed: $tokens"
code="$(http_code /api/auth/me -H "Host: ${FAKE_TS_HOST}" -H "Authorization: Bearer ${access}")"
[ "$code" = 200 ] && pass "Desktop bearer token -> /api/auth/me 200" || fail "Desktop bearer -> $code"
code="$(ws_code "/api/ws?token=${access}" -H "Host: ${FAKE_TS_HOST}")"
[ "$code" = 101 ] && pass "Desktop bearer token -> /api/ws 101" || fail "Desktop bearer /api/ws -> $code (want 101)"
rm -f "$JAR"

# --------------------------------------------------------------------------
step "Desktop WebSocket endpoints"
code="$(ws_code /api/ws -H "Host: ${FAKE_TS_HOST}")"
[ "$code" = 403 ] && pass "/api/ws without credential -> 403" || fail "/api/ws without credential -> $code (want 403)"
code="$(ws_code "/api/ws?token=${TOKEN}" -H "Host: ${FAKE_TS_HOST}" -H "Origin: https://${FAKE_TS_HOST}")"
[ "$code" = 101 ] && pass "/api/ws with session token -> 101 Switching Protocols" || fail "/api/ws with token -> $code (want 101)"
code="$(ws_code /api/pty -H "Host: ${FAKE_TS_HOST}")"
[ "$code" = 403 ] && pass "/api/pty without credential -> 403" || fail "/api/pty without credential -> $code (want 403)"

# --------------------------------------------------------------------------
step "Cron scheduler"
printf '%s' "$logs" | grep -q 'cron scheduler' \
    && pass "gateway started with the cron scheduler" || fail "cron scheduler banner missing"

# --------------------------------------------------------------------------
step "Tailscale service"
TS_HOSTNAME="${TS_HOSTNAME:-hermes-test-${RUN_ID}}"
docker build -q -t "$TS_IMAGE" "$ROOT/tailscale" >/dev/null || fail "docker build tailscale"
pass "built $TS_IMAGE"
docker volume create "$TS_VOL" >/dev/null
ts_env=(-e TS_HOSTNAME="$TS_HOSTNAME" -e HERMES_PRIVATE_HOST=hermes)
[ -n "${TS_AUTHKEY:-}" ] && ts_env+=(-e TS_AUTHKEY)
docker run -d --name "$TS_NAME" --network "$NET" -v "$TS_VOL:/var/lib/tailscale" \
    "${ts_env[@]}" "$TS_IMAGE" >/dev/null || fail "docker run tailscale"
ts_started="$(date +%s)"
pass "container $TS_NAME started"

healthz() {
    { docker exec "$TS_NAME" wget -q -S -O /dev/null http://127.0.0.1:9002/healthz 2>&1 || true; } \
        | awk '/HTTP\//{print $2; exit}'
}

login_url=""
if [ -z "${TS_AUTHKEY:-}" ]; then
    for _ in $(seq 1 30); do
        login_url="$(docker logs "$TS_NAME" 2>&1 | grep -A4 'ACTION NEEDED: add this machine' \
            | grep -o 'https://login.tailscale.com/a/[A-Za-z0-9]*' | tail -n1 || true)"
        [ -n "$login_url" ] && break
        sleep 2
    done
    [ -n "$login_url" ] && pass "first boot prints a Tailscale login link (zero config)" \
        || { docker logs --tail 40 "$TS_NAME" >&2; fail "no login link in the tailscale logs"; }
    code="$(healthz)"
    [ "$code" = 503 ] && pass "/healthz -> 503 until signed in" || fail "/healthz before login -> $code (want 503)"

    # containerboot's default boot timeout (60s) would restart the container and
    # replace the link every minute; TS_BOOT_TIMEOUT keeps one link valid.
    printf '  ..   checking the login link survives past 60s'
    while [ $(( $(date +%s) - ts_started )) -lt 75 ]; do printf '.'; sleep 5; done; echo
    urls="$(docker logs "$TS_NAME" 2>&1 | grep -c 'login.tailscale.com/a/' || true)"
    running="$(docker inspect -f '{{.State.Running}}' "$TS_NAME")"
    [ "$running" = true ] && [ "$(docker inspect -f '{{.RestartCount}}' "$TS_NAME")" = 0 ] \
        && pass "no restart after 75s: the login link stays valid" \
        || fail "container restarted or stopped within 75s"
    [ "$urls" = 1 ] && pass "the logs show the login link exactly once (in the ACTION NEEDED box)" \
        || fail "login link appears $urls times in the logs (want exactly 1)"
fi

perms="$(docker exec "$TS_NAME" stat -c '%a %U' /var/lib/tailscale)"
[ "$perms" = "700 root" ] && pass "state dir is 0700 root" || fail "state dir perms: $perms"

# --------------------------------------------------------------------------
step "Tailscale end-to-end (local Headscale, no Tailscale account)"
# client node --tailnet--> our tailscale image (tailscale serve) --private net--> hermes.
# Headscale cannot issue ts.net certificates, so serve listens on HTTP here
# (TS_SERVE_ARGS=--http=80); production uses --https=443.
docker run -d --name "$HS_NAME" --network "$NET" --network-alias headscale \
    -v "$ROOT/scripts/e2e/headscale.yaml:/etc/headscale/config.yaml:ro" \
    "$HEADSCALE_IMAGE" serve >/dev/null || fail "docker run headscale"
hs_key=""
for _ in $(seq 1 30); do
    if docker exec "$HS_NAME" headscale users create e2e >/dev/null 2>&1 \
        || docker exec "$HS_NAME" headscale users list -o json 2>/dev/null | jq -e '.[] | select(.name=="e2e")' >/dev/null 2>&1; then
        uid="$(docker exec "$HS_NAME" headscale users list -o json | jq -r '.[] | select(.name=="e2e") | .id')"
        hs_key="$(docker exec "$HS_NAME" headscale preauthkeys create --user "$uid" --reusable --expiration 1h 2>/dev/null | tail -n1)"
        break
    fi
    sleep 1
done
[ -n "$hs_key" ] && pass "Headscale up, pre-auth key created" || fail "could not start Headscale"

docker run -d --name "$E2E_NODE" --network "$NET" \
    -e TS_AUTHKEY="$hs_key" -e TS_EXTRA_ARGS=--login-server=http://headscale:8080 \
    -e TS_SERVE_ARGS=--http=80 -e HERMES_PRIVATE_HOST=hermes \
    "$TS_IMAGE" >/dev/null || fail "docker run e2e node"
docker run -d --name "$E2E_CLIENT" --network "$NET" -p "127.0.0.1:${E2E_SOCKS_PORT}:1055" \
    -e TS_AUTHKEY="$hs_key" -e TS_EXTRA_ARGS=--login-server=http://headscale:8080 \
    -e TS_HOSTNAME=client -e TS_SOCKS5_SERVER=:1055 -e TS_STATE_DIR=/tmp/ts \
    "$TS_UPSTREAM_IMAGE" >/dev/null \
    || fail "docker run e2e client"

ready=0
for _ in $(seq 1 60); do
    docker logs "$E2E_NODE" 2>&1 | grep -q 'Hermes is ready on your tailnet' && { ready=1; break; }
    sleep 2
done
[ "$ready" = 1 ] && pass "our tailscale image joined the tailnet and configured serve" \
    || { docker logs --tail 40 "$E2E_NODE" >&2; fail "e2e node did not become ready"; }

TAILNET_URL="http://hermes.hermes-e2e.test"
socks=(--socks5-hostname "127.0.0.1:${E2E_SOCKS_PORT}")
st=""
for _ in $(seq 1 40); do
    st="$(curl -s -m 10 "${socks[@]}" "${TAILNET_URL}/api/status" || true)"
    printf '%s' "$st" | jq -e '.overall == "ok"' >/dev/null 2>&1 && break
    st=""; sleep 3
done
[ -n "$st" ] && pass "client -> tailnet -> serve -> hermes: /api/status 200" \
    || fail "Hermes not reachable through the tailnet"
printf '%s' "$st" | jq -e '.auth_required == true' >/dev/null \
    && pass "sign-in gate is on through the tailnet" || fail "auth_required not true through the tailnet"
code="$(curl -s -o /dev/null -m 10 -w '%{http_code}' "${socks[@]}" -H 'Content-Type: application/json' \
    -d "$login_body" "${TAILNET_URL}/auth/password-login" || true)"
[ "$code" = 200 ] && pass "password sign-in through the tailnet -> 200" || fail "password sign-in through the tailnet -> $code"
code="$(curl -s -o /dev/null -m 5 -w '%{http_code}' "${socks[@]}" \
    -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
    -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' "${TAILNET_URL}/api/ws?token=${TOKEN}" || true)"
[ "$code" = 101 ] && pass "Desktop WebSocket through the tailnet -> 101" || fail "WebSocket through the tailnet -> $code (want 101)"
code="$(curl -s -o /dev/null -m 10 -w '%{http_code}' "${socks[@]}" "${TAILNET_URL}/api/auth/me" || true)"
[ "$code" = 401 ] && pass "no credential through the tailnet -> 401" || fail "no credential through the tailnet -> $code"

# --------------------------------------------------------------------------
step "Outbound tailnet access: setup (Headscale with access rules, one peer)"
OUT_DIR="$(mktemp -d)"
chmod 755 "$OUT_DIR"
sed -e 's/base_domain: .*/base_domain: hermes-e2e.ts.net/' -e 's|path: ""|path: /etc/headscale/e2e/policy.hujson|' \
    "$ROOT/scripts/e2e/headscale.yaml" >"$OUT_DIR/config.yaml"
cp "$ROOT/scripts/e2e/policy.hujson" "$OUT_DIR/policy.hujson"
chmod 644 "$OUT_DIR"/*
docker run -d --name "$OUT_HS" --network "$NET" --network-alias headscale-out \
    -v "$OUT_DIR:/etc/headscale/e2e:ro" "$HEADSCALE_IMAGE" serve -c /etc/headscale/e2e/config.yaml \
    >/dev/null || fail "docker run headscale (outbound)"
# server_url must match the alias the nodes use.
sed -i 's|server_url: .*|server_url: http://headscale-out:8080|' "$OUT_DIR/config.yaml"
docker restart "$OUT_HS" >/dev/null
out_ready=0
for _ in $(seq 1 30); do
    docker exec "$OUT_HS" headscale -c /etc/headscale/e2e/config.yaml users create e2e >/dev/null 2>&1 && { out_ready=1; break; }
    sleep 1
done
[ "$out_ready" = 1 ] && pass "Headscale with access rules up" || { docker logs --tail 20 "$OUT_HS" >&2; fail "could not start Headscale (outbound)"; }

out_key() {
    docker exec "$OUT_HS" headscale -c /etc/headscale/e2e/config.yaml preauthkeys create \
        --user 1 --tags "tag:$1" --expiration 1h 2>/dev/null | tail -n1
}
# out_node TAG TAILSCALE_HOSTNAME EXTRA_UP_ARGS [docker args...]
out_node() {
    local tag="$1" host="$2" up="$3"; shift 3
    docker run -d -e TS_AUTHKEY="$(out_key "$tag")" \
        -e TS_EXTRA_ARGS="--login-server=http://headscale-out:8080 $up" \
        -e TS_HOSTNAME="$host" "$@" >/dev/null
}
ts_ip() { docker exec "$1" tailscale --socket="$2" ip -4 2>/dev/null; }
node_ready() {
    for _ in $(seq 1 60); do
        grep -q 'Hermes is ready on your tailnet' <<<"$(docker logs "$1" 2>&1)" && return 0
        sleep 2
    done
    docker logs --tail 40 "$1" >&2
    return 1
}

# The peer: Tailscale SSH, plus an HTTP server in the same network namespace
# (userspace tailscaled forwards tailnet connections to 127.0.0.1).
out_node server peer --ssh --name "$OUT_PEER" --network "$NET" -e TS_STATE_DIR=/tmp/ts "$TS_UPSTREAM_IMAGE" \
    || fail "docker run peer"
docker run -d --name "$OUT_WEB" --network "container:$OUT_PEER" --entrypoint /bin/sh "$IMAGE" -c \
    'mkdir /tmp/w && cd /tmp/w && echo peer-ok >index.html && head -c 5000000 /dev/urandom >big &&
     exec /usr/bin/python3 -m http.server 8000 --bind 127.0.0.1' >/dev/null || fail "docker run peer web server"
peer_ip=""
for _ in $(seq 1 30); do
    peer_ip="$(ts_ip "$OUT_PEER" /tmp/tailscaled.sock || true)"
    [ -n "$peer_ip" ] && break
    sleep 2
done
[ -n "$peer_ip" ] && pass "peer joined the tailnet (HTTP + SSH)" || fail "peer did not join"
PEER_NAME="peer.hermes-e2e.ts.net"

# on_hermes CONTAINER CMD... : run as the hermes user, like the agent's terminal.
on_hermes() { local c="$1"; shift; docker exec -u hermes "$c" "$@"; }
artifacts() {
    docker exec "$1" sh -c 'ls -d /usr/local/bin/tailnet /etc/hermes-tailnet.conf \
        /etc/ssh/ssh_config.d/50-hermes-tailnet.conf /opt/data/skills/tailnet-access 2>/dev/null' || true
}
proxy_ports() { docker exec "$1" netstat -tln | grep -cE ':(1055|1080) ' || true; }
# Gateway routing (tailnet-router service + proxy variables for every Hermes process).
ROUTER_URL="http://127.0.0.1:1081"
NO_PROXY_LIST="localhost,127.0.0.1,::1,.railway.internal"
TAILNET_DOMAIN="hermes-e2e.ts.net" # Headscale base_domain = the tailnet's MagicDNS suffix
ROUTER_RE='^/usr/bin/python3 -I /usr/local/bin/tailnet serve'
PROXY_RE='^(http|https|all|no)_proxy'
# as_gateway CONTAINER CMD... : as the hermes user, with the environment s6 gives
# every Hermes process (the gateway, its terminal, the services).
as_gateway() {
    local c="$1"; shift
    docker exec -u hermes "$c" env PATH=/command:/usr/bin:/bin with-contenv env HOME=/opt/data "$@"
}
# Proxy variables cont-init left for Hermes's processes, as NAME=value lines.
contenv_proxy() {
    docker exec "$1" sh -c 'cd /run/s6/container_environment && for f in *; do echo "$f=$(cat "$f")"; done' \
        | grep -iE "${PROXY_RE}=" || true
}
# Gateway processes: the CMD's `hermes gateway run` and the profile-gateways
# slots, whichever exist.
gateway_pids() { docker exec "$1" pgrep -f '[g]ateway run' || true; }
# Environment of process $2 (read as hermes: no CAP_SYS_PTRACE).
proc_env() { docker exec -u hermes "$1" sh -c 'tr "\0" "\n" <"/proc/$0/environ"' "$2" || true; }
# check_gateways CONTAINER WANT: every gateway process has exactly these proxy
# variables (sorted NAME=value lines; empty = none). Prints the pids checked.
check_gateways() {
    local c="$1" want="$2" pids pid env_out
    pids="$(gateway_pids "$c")"
    [ -n "$pids" ] || { echo "no gateway process"; return 1; }
    for pid in $pids; do
        env_out="$(proc_env "$c" "$pid")"
        grep -q '^HERMES_HOME=' <<<"$env_out" || { echo "pid $pid: environment unreadable"; return 1; }
        [ "$(grep -iE "${PROXY_RE}=" <<<"$env_out" | sort)" = "$want" ] \
            || { echo "pid $pid: $(grep -iE "${PROXY_RE}=" <<<"$env_out" | tr '\n' ' ')"; return 1; }
    done
    echo "pids $(tr '\n' ' ' <<<"$pids")"
}
# Hermes's logs: container output plus the gateway logs s6-log writes to the volume.
hermes_logs() {
    docker logs "$1" 2>&1
    docker exec "$1" sh -c 'cat /opt/data/logs/gateways/*/current /opt/data/logs/*.log 2>/dev/null' || true
}
wait_router_ready() {
    for _ in $(seq 1 30); do
        case "$(router_state "$1")" in up*", ready "*) return 0 ;; esac
        sleep 1
    done
    return 1
}
router_state() { docker exec "$1" /command/s6-svstat /run/service/tailnet-router 2>&1 || true; }
down_seconds() { sed -n 's/^down ([^)]*) \([0-9]*\) seconds.*/\1/p' <<<"$1"; }
# Local addresses listening on port 1081 (hex 0439), from /proc.
router_listen() { docker exec "$1" cat /proc/net/tcp /proc/net/tcp6 | awk '$4 == "0A" && $2 ~ /:0439$/ {print $2}'; }
urlopen='import sys, urllib.request
print(urllib.request.urlopen(sys.argv[1], timeout=30).read().decode().strip())'

# --------------------------------------------------------------------------
step "Outbound tailnet access: off (default)"
out_node hermes hermes-off "" --name "$OUT_NODE" --network "$NET" \
    -e TS_SERVE_ARGS=--http=80 -e HERMES_PRIVATE_HOST=hermes "$TS_IMAGE" || fail "docker run node (off)"
node_ready "$OUT_NODE" && pass "tailscale node ready with TAILNET_ACCESS unset" || fail "node (off) not ready"
[ "$(proxy_ports "$OUT_NODE")" = 0 ] && pass "no proxy listens" || fail "proxy ports open while off"
out_logs="$(docker logs "$OUT_NODE" 2>&1)"
grep -qi 'outbound tailnet access' <<<"$out_logs" \
    && fail "logs mention outbound access while off" || pass "banner and logs unchanged"
[ -z "$(artifacts "$NAME")" ] && pass "hermes: no tailnet command, ssh config or skill" \
    || fail "artifacts present while off: $(artifacts "$NAME")"
on_hermes "$NAME" curl -s -m 8 -o /dev/null "http://${peer_ip}:8000/" \
    && fail "hermes reached the peer directly" || pass "hermes can't reach the peer directly"
on_hermes "$NAME" curl -s -m 8 -o /dev/null -x "socks5h://${OUT_NODE}:1055" "http://${PEER_NAME}:8000/" \
    && fail "hermes reached the peer through the node" || pass "hermes can't reach the peer through the node"
msg="$(on_hermes "$NAME" /usr/bin/python3 -I /opt/railway/tailnet/tailnet.py status 2>&1 || true)"
case "$msg" in
    *"outbound tailnet access is off"*) pass "status explains that access is off" ;;
    *) fail "unexpected status while off: $msg" ;;
esac
[ -z "$(contenv_proxy "$NAME")" ] && pass "hermes: no proxy variables in /run/s6/container_environment" \
    || fail "proxy variables while off: $(contenv_proxy "$NAME")"
msg="$(check_gateways "$NAME" "")" && pass "hermes: gateway processes have no proxy variables ($msg)" \
    || fail "gateway environment while off: $msg"
state1="$(router_state "$NAME")"; sleep 4; state2="$(router_state "$NAME")"
s1="$(down_seconds "$state1")"; s2="$(down_seconds "$state2")"
[ -n "$s1" ] && [ -n "$s2" ] && [ "$s2" -gt "$s1" ] \
    && pass "tailnet-router service is down and not restarting ($state2)" \
    || fail "tailnet-router while off: '$state1' then '$state2'"
[ -z "$(router_listen "$NAME")" ] && pass "nothing listens on port 1081" || fail "port 1081 open while off"
docker rm -f "$OUT_NODE" >/dev/null
msg="$(docker run --rm -e TAILNET_ACCESS=yes "$TS_IMAGE" 2>&1)" && fail "TAILNET_ACCESS=yes was accepted"
case "$msg" in
    *"TAILNET_ACCESS='yes' must be 'on' or 'off'"*) pass "any other TAILNET_ACCESS value stops startup with a clear message" ;;
    *) fail "unexpected output for an invalid TAILNET_ACCESS: $msg" ;;
esac

# --------------------------------------------------------------------------
step "Outbound tailnet access: on"
out_node hermes hermes-on "" --name "$OUT_NODE" --network "$NET" -e TAILNET_ACCESS=on \
    -e TS_SERVE_ARGS=--http=80 -e HERMES_PRIVATE_HOST=hermes "$TS_IMAGE" || fail "docker run node (on)"
node_ready "$OUT_NODE" && pass "tailscale node ready with TAILNET_ACCESS=on" || fail "node (on) not ready"
out_logs="$(docker logs "$OUT_NODE" 2>&1)"
grep -q 'Outbound tailnet access is ENABLED' <<<"$out_logs" \
    && pass "ready banner says outbound access is enabled" || fail "banner line missing"
grep -q "TAILNET_DOMAIN=${TAILNET_DOMAIN}\$" <<<"$out_logs" \
    && pass "ready banner shows the value to set: TAILNET_DOMAIN=${TAILNET_DOMAIN}" \
    || fail "banner does not show TAILNET_DOMAIN=${TAILNET_DOMAIN}"
out_node hermes hermes-mismatch "" --name "$OUT_MISMATCH" --network "$NET" -e TAILNET_ACCESS=on \
    -e TAILNET_DOMAIN=other-tailnet.ts.net -e TS_SERVE_ARGS=--http=80 -e HERMES_PRIVATE_HOST=hermes "$TS_IMAGE" \
    || fail "docker run node (domain mismatch)"
node_ready "$OUT_MISMATCH" || fail "node (domain mismatch) not ready"
grep -q "WARNING: TAILNET_DOMAIN=other-tailnet.ts.net but this tailnet is ${TAILNET_DOMAIN}" <<<"$(docker logs "$OUT_MISMATCH" 2>&1)" \
    && pass "a TAILNET_DOMAIN that is not this tailnet's gets a warning" || fail "no warning for a wrong TAILNET_DOMAIN"
docker rm -f "$OUT_MISMATCH" >/dev/null
[ "$(proxy_ports "$OUT_NODE")" = 2 ] && pass "SOCKS5 and HTTP proxies listen" || fail "proxies not listening"

# The proxies must not be reachable from the tailnet, even by an allowed device.
node_ip="$(ts_ip "$OUT_NODE" /var/run/tailscale/tailscaled.sock)"
# $1 = port; request on stdin, reply on stdout.
from_peer() { docker exec -i "$OUT_PEER" timeout 8 tailscale --socket=/tmp/tailscaled.sock nc "$node_ip" "$1" 2>/dev/null || true; }
reply="$( { printf 'GET /api/status HTTP/1.0\r\nHost: hermes-on.hermes-e2e.ts.net\r\n\r\n'; sleep 4; } | from_peer 80 )"
case "$reply" in *"200 OK"*) pass "control: the peer is allowed to reach the node" ;; *) fail "peer cannot reach the node: $reply" ;; esac
reply="$( { printf '\005\001\000'; sleep 4; } | from_peer 1055 | od -An -tx1 )"
case "$reply" in *"05 00"*) fail "SOCKS proxy is reachable from the tailnet" ;; *) pass "SOCKS proxy is not reachable from the tailnet" ;; esac
reply="$( { printf 'CONNECT example.com:443 HTTP/1.1\r\nHost: example.com\r\n\r\n'; sleep 4; } | from_peer 1080 )"
case "$reply" in *"200"*) fail "HTTP proxy is reachable from the tailnet" ;; *) pass "HTTP proxy is not reachable from the tailnet" ;; esac

docker run -d --name "$OUT_HERMES" --network "$NET" -e TAILNET_ACCESS=on -e TAILNET_PROXY_HOST="$OUT_NODE" \
    -e TAILNET_DOMAIN="$TAILNET_DOMAIN" "$IMAGE" >/dev/null || fail "docker run hermes (on)"
installed=0
for _ in $(seq 1 90); do
    out_logs="$(docker logs "$OUT_HERMES" 2>&1)"
    grep -q 'cron scheduler' <<<"$out_logs" && { installed=1; break; }
    sleep 2
done
[ "$installed" = 1 ] && grep -q '\[railway-init\] outbound tailnet access: on' <<<"$out_logs" \
    && pass "hermes installed outbound access at boot" || { docker logs --tail 40 "$OUT_HERMES" >&2; fail "hermes (on) did not boot"; }
[ "$(artifacts "$OUT_HERMES" | wc -l)" = 4 ] && pass "tailnet command, config, ssh config and skill installed" \
    || fail "missing artifacts: $(artifacts "$OUT_HERMES")"
[ "$(docker exec "$OUT_HERMES" stat -c '%U %a' /usr/local/bin/tailnet)" = "root 755" ] \
    && pass "tailnet is owned by root, executable by hermes" || fail "wrong tailnet ownership or mode"
skills="$(on_hermes "$OUT_HERMES" hermes skills list 2>&1 || true)"
grep -q 'tailnet-access' <<<"$skills" \
    && pass "Hermes lists the tailnet-access skill" || fail "skill not listed by Hermes"

grep -q "\[railway-init\] Hermes's own connections: .*tailnet-router" <<<"$out_logs" \
    && pass "boot log: Hermes's own connections go through the tailnet-router" || fail "gateway routing log line missing"
grep -q "\[railway-init\] tailnet names: ${TAILNET_DOMAIN} and \*.${TAILNET_DOMAIN}" <<<"$out_logs" \
    && pass "boot log: tailnet names are scoped to TAILNET_DOMAIN" || fail "TAILNET_DOMAIN log line missing"
[ "$(docker exec "$OUT_HERMES" cat /etc/hermes-tailnet.conf)" = "$(printf '%s\ndomain=%s' "$OUT_NODE" "$TAILNET_DOMAIN")" ] \
    && pass "config: proxy host, then domain=${TAILNET_DOMAIN}" || fail "config: $(docker exec "$OUT_HERMES" cat /etc/hermes-tailnet.conf)"
# The variables appear only when the router starts (after cont-init) and
# nothing connects to it before it listens.
grep -qiE 'refused|errno 111' <<<"$(grep -iE '1081' <<<"$(hermes_logs "$OUT_HERMES")" || true)" \
    && fail "something reached 127.0.0.1:1081 before the router listened" \
    || pass "no 'connection refused' on 127.0.0.1:1081 in the hermes or gateway logs"
case "$(router_state "$OUT_HERMES")" in
    up*", ready "*) pass "tailnet-router service up and ready" ;;
    *) fail "tailnet-router not up: $(router_state "$OUT_HERMES")" ;;
esac
[ "$(docker exec "$OUT_HERMES" ps -o user= -p "$(docker exec "$OUT_HERMES" pgrep -of '[t]ailnet serve')")" = hermes ] \
    && pass "the router runs as the hermes user" || fail "router not running as hermes"
want="$(printf '%s\n' "HTTPS_PROXY=$ROUTER_URL" "HTTP_PROXY=$ROUTER_URL" "NO_PROXY=$NO_PROXY_LIST" \
    "http_proxy=$ROUTER_URL" "https_proxy=$ROUTER_URL" "no_proxy=$NO_PROXY_LIST" | sort)"
msg="$(check_gateways "$OUT_HERMES" "$want")" \
    && pass "gateway processes ($msg): HTTP(S)_PROXY=$ROUTER_URL, NO_PROXY=$NO_PROXY_LIST (both cases)" \
    || fail "gateway proxy variables: $msg"
[ "$(router_listen "$OUT_HERMES")" = "0100007F:0439" ] && pass "router listens on 127.0.0.1:1081 only (not 0.0.0.0 or ::)" \
    || fail "router listens on: $(router_listen "$OUT_HERMES" | tr '\n' ' ')"

# Everything below runs with the gateway's environment, as the agent's terminal does.
t() { as_gateway "$OUT_HERMES" tailnet "$@"; }
st=""
for _ in $(seq 1 30); do
    st="$(t curl -s -m 10 "http://${PEER_NAME}:8000/" 2>/dev/null || true)"
    [ "$st" = peer-ok ] && break
    sleep 2
done
msg="$(t status)" && pass "tailnet status: $msg" || fail "tailnet status failed"
[ "$st" = peer-ok ] && pass "tailnet curl by *.ts.net name" || fail "tailnet curl by name: '$st'"
[ "$(t curl -s -m 20 "http://${peer_ip}:8000/")" = peer-ok ] && pass "tailnet curl by 100.x IP" || fail "tailnet curl by IP"
[ "$(t env curl -s -m 20 "http://${PEER_NAME}:8000/")" = peer-ok ] && pass "tailnet env: HTTP proxy variables" || fail "tailnet env (http)"
[ "$(t env sh -c "env -u HTTP_PROXY -u http_proxy curl -s -m 20 http://${PEER_NAME}:8000/")" = peer-ok ] \
    && pass "tailnet env: ALL_PROXY alone" || fail "tailnet env (ALL_PROXY)"
size="$(t curl -s -m 60 "http://${PEER_NAME}:8000/big" | wc -c)"
[ "$size" = 5000000 ] && pass "5 MB download through the proxy (MTU 1200)" || fail "download truncated: $size bytes"
[ "$(on_hermes "$OUT_HERMES" tailnet curl -s -m 20 "http://${PEER_NAME}:8000/")" = peer-ok ] \
    && pass "tailnet curl also works without the global proxy variables" || fail "tailnet curl without global variables"

# Hermes's own connections: plain programs, no wrapper (group chats, MCP, models).
[ "$(as_gateway "$OUT_HERMES" /usr/bin/python3 -c "$urlopen" "http://${PEER_NAME}:8000/" 2>&1)" = peer-ok ] \
    && pass "plain python urllib reaches the peer by *.ts.net name" || fail "plain urllib by name"
[ "$(as_gateway "$OUT_HERMES" /usr/bin/python3 -c "$urlopen" "http://${peer_ip}:8000/" 2>&1)" = peer-ok ] \
    && pass "plain python urllib reaches the peer by 100.x IP" || fail "plain urllib by IP"
[ "$(as_gateway "$OUT_HERMES" /opt/hermes/.venv/bin/python -c 'import sys, httpx
print(httpx.get(sys.argv[1], timeout=30).text.strip())' "http://${PEER_NAME}:8000/" 2>&1)" = peer-ok ] \
    && pass "Hermes's own venv Python, httpx (env proxy), reaches the peer by name" || fail "httpx by name"
[ "$(as_gateway "$OUT_HERMES" curl -s -m 20 "http://${PEER_NAME}:8000/")" = peer-ok ] \
    && pass "plain curl reaches the peer by name" || fail "plain curl by name"
# Failed once in CI for an unknown reason: on failure, show everything that can tell
# which hop broke (curl, the router, the tailscale node, the peer's web server).
rc=0
st="$(as_gateway "$OUT_HERMES" curl -sSv -p -m 20 -w '\nconnect=%{http_connect} code=%{http_code} time=%{time_total}s' \
    "http://${PEER_NAME}:8000/" 2>"$OUT_DIR/connect.err")" || rc=$?
if [ "$rc" = 0 ] && [ "$(head -n1 <<<"$st")" = peer-ok ]; then
    pass "plain curl through a CONNECT tunnel (how HTTPS goes) by name"
else
    {
        echo "---- curl: exit code $rc, stdout ----"; echo "$st"
        echo "---- curl: stderr (-v) ----"; cat "$OUT_DIR/connect.err"
        echo "---- router: $(router_state "$OUT_HERMES") ----"
        docker logs "$OUT_HERMES" 2>&1 | grep -E '^(tailnet:|\[tailnet-router\])' | tail -n 20 || true
        echo "---- tailscale node, last lines ----"; docker logs --tail 15 "$OUT_NODE" 2>&1 || true
        echo "---- peer web server, last requests ----"; docker logs --tail 5 "$OUT_WEB" 2>&1 || true
    } | sed 's/^/  | /' >&2
    fail "plain curl CONNECT by name (curl exit code $rc)"
fi
size="$(as_gateway "$OUT_HERMES" curl -s -m 60 "http://${PEER_NAME}:8000/big" | wc -c)"
[ "$size" = 5000000 ] && pass "5 MB download with plain curl" || fail "plain curl download truncated: $size bytes"
# A local server (this container runs no Webapp: no sign-in variables).
docker exec -d -u hermes "$OUT_HERMES" /usr/bin/python3 -m http.server 18080 --bind 127.0.0.1 --directory /tmp
sleep 2
verbose="$(as_gateway "$OUT_HERMES" curl -sv -m 10 -o /dev/null -w 'code=%{http_code}\n' http://127.0.0.1:18080/ 2>&1 || true)"
docker exec "$OUT_HERMES" pkill -f 'http.server 18080' || true
grep -q '^code=200$' <<<"$verbose" && ! grep -q ':1081' <<<"$verbose" \
    && pass "NO_PROXY: local addresses skip the router (200)" || fail "local request: $(tail -1 <<<"$verbose")"

# Other tailnets' *.ts.net names (e.g. Funnel) are public: never sent to the tailscale service.
FOREIGN="node.other-tailnet.ts.net"
msg="$(as_gateway "$OUT_HERMES" curl -s -m 30 -w ' %{http_code}' "http://${FOREIGN}:8000/" || true)"
case "$msg" in
    *"cannot reach ${FOREIGN}:8000"*"not a tailnet address, so it was tried directly"*" 502")
        pass "another tailnet's *.ts.net name is connected directly by the router, not via the proxy" ;;
    *) fail "router with another tailnet's name: $msg" ;;
esac
msg="$(t curl -sS -m 30 "http://${FOREIGN}:8000/" 2>&1 || true)"
case "$msg" in
    *"cannot reach ${FOREIGN}:8000"*"tried directly"*) pass "tailnet curl also connects it directly (TAILNET_DOMAIN set)" ;;
    *) fail "tailnet curl with another tailnet's name: $msg" ;;
esac

# The router stops: s6 starts it again, ready. Restarted without TAILNET_DOMAIN,
# Hermes's own connections reach Tailscale IPs only; `tailnet` keeps *.ts.net.
docker exec "$OUT_HERMES" sed -i '/^domain=/d' /etc/hermes-tailnet.conf
docker exec "$OUT_HERMES" pkill -f "$ROUTER_RE" || true
sleep 1
wait_router_ready "$OUT_HERMES" && pass "router killed: s6 brings it back, ready ($(router_state "$OUT_HERMES"))" \
    || fail "router not back: $(router_state "$OUT_HERMES")"
grep -q '^tailnet: TAILNET_DOMAIN is not set: Hermes reaches tailnet machines by 100.x IP only' <<<"$(docker logs "$OUT_HERMES" 2>&1)" \
    && pass "TAILNET_DOMAIN unset: the router says names need it" || fail "no TAILNET_DOMAIN warning from the router"
[ "$(as_gateway "$OUT_HERMES" /usr/bin/python3 -c "$urlopen" "http://${peer_ip}:8000/" 2>&1)" = peer-ok ] \
    && pass "TAILNET_DOMAIN unset: 100.x IP still reaches the peer" || fail "unset domain: by IP"
msg="$(as_gateway "$OUT_HERMES" curl -s -m 30 -w ' %{http_code}' "http://${PEER_NAME}:8000/" || true)"
case "$msg" in
    *"tried directly"*" 502") pass "TAILNET_DOMAIN unset: names are not routed by the router" ;;
    *) fail "unset domain: name through the router: $msg" ;;
esac
msg="$(t curl -sS -m 30 "http://${PEER_NAME}:8000/" 2>&1 || true)"
case "$msg" in
    *"TAILNET_DOMAIN is not set"*peer-ok*|*peer-ok*"TAILNET_DOMAIN is not set"*)
        pass "TAILNET_DOMAIN unset: tailnet curl still routes *.ts.net names, with a hint" ;;
    *) fail "unset domain: tailnet curl: $msg" ;;
esac
docker exec "$OUT_HERMES" sh -c "echo domain=$TAILNET_DOMAIN >>/etc/hermes-tailnet.conf"

ssh_opts=(-o StrictHostKeyChecking=accept-new -o BatchMode=yes -o ConnectTimeout=20)
[ "$(t ssh "${ssh_opts[@]}" "root@${PEER_NAME}" echo ssh-ok)" = ssh-ok ] && pass "tailnet ssh" || fail "tailnet ssh"
[ "$(on_hermes "$OUT_HERMES" ssh "${ssh_opts[@]}" "root@${peer_ip}" echo ssh-ok)" = ssh-ok ] \
    && pass "plain ssh to a 100.x IP uses the proxy (ssh config)" || fail "ssh config for 100.*"
size="$(on_hermes "$OUT_HERMES" sh -c "head -c 5000000 /dev/urandom | ssh ${ssh_opts[*]} root@${PEER_NAME} 'wc -c'")"
[ "$size" = 5000000 ] && pass "5 MB upload over ssh" || fail "upload truncated: $size bytes"
on_hermes "$OUT_HERMES" sh -c 'echo scp-ok >/tmp/scp.txt'
t scp "${ssh_opts[@]}" /tmp/scp.txt "root@${PEER_NAME}:/tmp/scp.txt" >/dev/null 2>&1 \
    && [ "$(docker exec "$OUT_PEER" cat /tmp/scp.txt)" = scp-ok ] && pass "tailnet scp" || fail "tailnet scp"
msg="$(t ssh "${ssh_opts[@]}" root@example.com true 2>&1 || true)"
case "$msg" in *"is not a tailnet address"*) pass "tailnet ssh refuses a non-tailnet host" ;; *) fail "tailnet ssh to a public host: $msg" ;; esac

# --------------------------------------------------------------------------
step "Outbound tailnet access: public internet"
# Recorded behavior: the proxy itself does reach public addresses. If this
# changes, revisit the routing in hermes/tailnet.py and the README.
code="$(on_hermes "$OUT_HERMES" curl -s -o /dev/null -m 30 -w '%{http_code}' -x "socks5h://${OUT_NODE}:1055" https://example.com/ || true)"
[ "$code" = 200 ] && pass "observed: the SOCKS proxy also reaches the public internet (https://example.com -> 200)" \
    || fail "behavior changed: public URL through the proxy -> $code"
code="$(as_gateway "$OUT_HERMES" curl -s -o /dev/null -m 30 -w '%{http_code}' https://example.com/ || true)"
[ "$code" = 200 ] && pass "plain curl to a public HTTPS URL through the router -> 200" || fail "plain curl public -> $code"
# With the proxy host broken, public traffic must still work and tailnet must not.
docker exec "$OUT_HERMES" sed -i '1s/.*/no-such-host.invalid/' /etc/hermes-tailnet.conf
code="$(as_gateway "$OUT_HERMES" curl -s -o /dev/null -m 30 -w '%{http_code}' https://example.com/ || true)"
[ "$code" = 200 ] && pass "proxy host broken: the router still connects public URLs directly (curl -> 200)" \
    || fail "router public with broken proxy -> $code"
msg="$(as_gateway "$OUT_HERMES" /usr/bin/python3 -c 'import urllib.request; print(urllib.request.urlopen("https://example.com/", timeout=30).status)' 2>&1 || true)"
[ "$msg" = 200 ] && pass "proxy host broken: plain python urllib to a public URL -> 200" || fail "urllib public with broken proxy: $msg"
msg="$(as_gateway "$OUT_HERMES" curl -sS -m 30 -w ' %{http_code}' "http://${PEER_NAME}:8000/" 2>&1 || true)"
case "$msg" in
    *"tailnet: proxy not reachable at no-such-host.invalid:1055"*" 502") pass "proxy host broken: tailnet destinations fail with 502 and a readable error" ;;
    *) fail "tailnet destination with a broken proxy: $msg" ;;
esac
code="$(t curl -s -o /dev/null -m 30 -w '%{http_code}' https://example.com/ || true)"
[ "$code" = 200 ] && pass "tailnet curl connects public URLs directly, not through the proxy" || fail "tailnet curl public -> $code"
code="$(t env curl -s -o /dev/null -m 30 -w '%{http_code}' https://example.com/ || true)"
[ "$code" = 200 ] && pass "tailnet env connects public URLs directly, not through the proxy" || fail "tailnet env public -> $code"
msg="$(t status 2>&1 || true)"
case "$msg" in *"proxy not reachable"*) pass "status explains an unreachable proxy" ;; *) fail "status with a broken proxy: $msg" ;; esac
docker exec "$OUT_HERMES" sed -i "1s/.*/$OUT_NODE/" /etc/hermes-tailnet.conf

# --------------------------------------------------------------------------
step "Outbound tailnet access: denied by access rules"
# Drop tag:hermes -> tag:server; the peer stays visible through the other rule.
sed -i '/"src": \["tag:hermes"\], "dst": \["tag:server"\], "ip"/d' "$OUT_DIR/policy.hujson"
docker kill -s HUP "$OUT_HS" >/dev/null
denied=0
for _ in $(seq 1 30); do
    t curl -s -m 5 -o /dev/null "http://${PEER_NAME}:8000/" 2>/dev/null || { denied=1; break; }
    sleep 2
done
[ "$denied" = 1 ] && pass "removing the rule blocks tag:hermes -> peer" || fail "peer still reachable after removing the rule"
msg="$(t curl -sS -m 60 "http://${PEER_NAME}:8000/" 2>&1 || true)"
case "$msg" in
    *"tailnet: cannot reach ${PEER_NAME}:8000"*"access rules"*) pass "readable error: $(printf '%s' "$msg" | grep '^tailnet:')" ;;
    *) fail "no readable error when denied: $msg" ;;
esac
msg="$(as_gateway "$OUT_HERMES" curl -s -m 60 -w ' %{http_code}' "http://${PEER_NAME}:8000/" || true)"
case "$msg" in
    *"tailnet: cannot reach ${PEER_NAME}:8000 on the tailnet"*"access rules"*" 502") pass "plain curl when denied: 502 with the same readable error" ;;
    *) fail "plain curl when denied: $msg" ;;
esac
grep -q "^tailnet: cannot reach ${PEER_NAME}:8000 on the tailnet" <<<"$(docker logs "$OUT_HERMES" 2>&1)" \
    && pass "the router logs the failed tailnet connection" || fail "router did not log the denied connection"

# --------------------------------------------------------------------------
step "Outbound tailnet access: user proxy variables turn gateway routing off"
docker run -d --name "$OUT_USERPROXY" --network "$NET" -e TAILNET_ACCESS=on -e TAILNET_PROXY_HOST="$OUT_NODE" \
    -e HTTPS_PROXY=http://example.invalid:1 "$IMAGE" >/dev/null || fail "docker run hermes (user proxy)"
booted=0
for _ in $(seq 1 60); do
    up_logs="$(docker logs "$OUT_USERPROXY" 2>&1)"
    grep -q 'service legacy-services successfully started' <<<"$up_logs" && { booted=1; break; }
    sleep 2
done
[ "$booted" = 1 ] && pass "hermes with HTTPS_PROXY set booted" || { docker logs --tail 40 "$OUT_USERPROXY" >&2; fail "hermes (user proxy) did not boot"; }
grep -q '\[railway-init\] WARNING: proxy variables are set on this service (HTTPS_PROXY)' <<<"$up_logs" \
    && pass "boot log warns that gateway routing is off because of user proxy variables" || fail "user proxy warning missing"
[ "$(contenv_proxy "$OUT_USERPROXY")" = "HTTPS_PROXY=http://example.invalid:1" ] \
    && pass "the user's HTTPS_PROXY is kept, nothing added" || fail "proxy variables: $(contenv_proxy "$OUT_USERPROXY" | tr '\n' ' ')"
case "$(router_state "$OUT_USERPROXY")" in
    down*) pass "tailnet-router stays down" ;;
    *) fail "tailnet-router with user proxy variables: $(router_state "$OUT_USERPROXY")" ;;
esac
[ "$(artifacts "$OUT_USERPROXY" | wc -l)" = 4 ] && pass "the tailnet command, ssh config and skill are still installed" \
    || fail "missing artifacts: $(artifacts "$OUT_USERPROXY")"
# The same decision without the user's proxy (cont-init run again, as at boot).
init_again() { docker exec -e HTTPS_PROXY= "$@" "$OUT_USERPROXY" /opt/railway/tailnet-init.sh 2>&1; }
msg="$(init_again -e TAILNET_ROUTE_HERMES=off)"
grep -q "TAILNET_ROUTE_HERMES=off: Hermes's own connections do not go through the tailnet router" <<<"$msg" \
    && ! docker exec "$OUT_USERPROXY" test -e /run/hermes-tailnet-router/route \
    && pass "TAILNET_ROUTE_HERMES=off: no routing, said in the log" || fail "TAILNET_ROUTE_HERMES=off: $msg"
msg="$(init_again -e 'NO_PROXY=localhost, *')"
grep -q "WARNING: NO_PROXY contains '\*'" <<<"$msg" && docker exec "$OUT_USERPROXY" test -e /run/hermes-tailnet-router/route \
    && pass "a '*' in the user's NO_PROXY gets a warning (routing stays on)" || fail "NO_PROXY=*: $msg"
docker rm -f "$OUT_USERPROXY" >/dev/null

# --------------------------------------------------------------------------
step "Outbound tailnet access: a router that cannot start does not block Hermes"
# Port 1081 taken before boot: a helper owns the network namespace and listens there.
docker run -d --name "$OUT_BLOCKER" --network "$NET" --entrypoint /usr/bin/python3 "$IMAGE" -c \
    'import socket, time; s = socket.create_server(("127.0.0.1", 1081)); time.sleep(10**6)' >/dev/null \
    || fail "docker run port blocker"
sleep 2
docker run -d --name "$OUT_BROKEN" --network "container:$OUT_BLOCKER" -e TAILNET_ACCESS=on \
    -e TAILNET_PROXY_HOST="$OUT_NODE" -e TAILNET_DOMAIN="$TAILNET_DOMAIN" "$IMAGE" >/dev/null \
    || fail "docker run hermes (router blocked)"
booted=0
for _ in $(seq 1 90); do
    broken_logs="$(docker logs "$OUT_BROKEN" 2>&1)"
    grep -q 'cron scheduler' <<<"$broken_logs" && { booted=1; break; }
    sleep 2
done
[ "$booted" = 1 ] && pass "the gateway still boots" || { docker logs --tail 40 "$OUT_BROKEN" >&2; fail "hermes with a blocked router did not boot"; }
grep -q "\[tailnet-router\] WARNING: Hermes's own connections do not reach the tailnet: the router failed to start" <<<"$broken_logs" \
    && pass "the log says the router failed to start and Hermes connects directly" || fail "router failure warning missing"
case "$(router_state "$OUT_BROKEN")" in
    down*) pass "the router stays down (no restart loop)" ;;
    *) fail "router with port 1081 taken: $(router_state "$OUT_BROKEN")" ;;
esac
[ -z "$(contenv_proxy "$OUT_BROKEN")" ] && pass "its proxy variables were removed again" \
    || fail "proxy variables left: $(contenv_proxy "$OUT_BROKEN")"
msg="$(check_gateways "$OUT_BROKEN" "")" && pass "gateway processes have no proxy variables ($msg)" || fail "gateway env: $msg"
code="$(as_gateway "$OUT_BROKEN" curl -s -o /dev/null -m 30 -w '%{http_code}' https://example.com/ || true)"
[ "$code" = 200 ] && pass "public traffic works (direct)" || fail "public traffic with a blocked router -> $code"
docker rm -f "$OUT_BROKEN" "$OUT_BLOCKER" >/dev/null

# --------------------------------------------------------------------------
step "Outbound tailnet access: switched off again"
docker exec -e TAILNET_ACCESS=off "$OUT_HERMES" /opt/railway/tailnet-init.sh
[ -z "$(artifacts "$OUT_HERMES")" ] && pass "switching off removes the command, configs and skill" \
    || fail "artifacts left behind: $(artifacts "$OUT_HERMES")"
[ -z "$(contenv_proxy "$OUT_HERMES")" ] && ! docker exec "$OUT_HERMES" test -e /run/hermes-tailnet-router \
    && pass "switching off removes the proxy variables and the routing state" \
    || fail "left behind: $(contenv_proxy "$OUT_HERMES")"
docker exec "$OUT_HERMES" pkill -f "$ROUTER_RE" || true
sleep 3
case "$(router_state "$OUT_HERMES")" in
    down*) pass "once switched off, a stopped router is not restarted" ;;
    *) fail "router after switching off: $(router_state "$OUT_HERMES")" ;;
esac

step "Real Tailscale account (optional)"
if [ -z "${TS_AUTHKEY:-}" ] && [ "${TS_INTERACTIVE:-0}" != 1 ]; then
    echo "  note real tailnet test skipped: set TS_INTERACTIVE=1 (sign in with the link) or TS_AUTHKEY."
else
    if [ -n "$login_url" ]; then
        printf '\n  >>> Open this link to add the test machine to your tailnet:\n\n      %s\n\n' "$login_url"
        printf '  ..   waiting for sign-in (up to %ss)' "${TS_LOGIN_TIMEOUT:-600}"
    fi
    fqdn=""
    deadline=$(( $(date +%s) + ${TS_LOGIN_TIMEOUT:-600} ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        st="$(docker exec "$TS_NAME" tailscale status --json --peers=false 2>/dev/null || true)"
        if printf '%s' "$st" | jq -e '.BackendState == "Running"' >/dev/null 2>&1; then
            fqdn="$(printf '%s' "$st" | jq -r '.Self.DNSName' | sed 's/\.$//')"
            break
        fi
        [ -n "$login_url" ] && printf '.'
        sleep 3
    done
    [ -n "$login_url" ] && echo
    [ -n "$fqdn" ] && pass "node Running as $fqdn" || { docker logs --tail 40 "$TS_NAME" >&2; fail "tailscale node not Running"; }

    serve=""
    for _ in $(seq 1 100); do
        serve="$(docker exec "$TS_NAME" tailscale serve status --json 2>/dev/null || true)"
        printf '%s' "$serve" | jq -e --arg h "${fqdn}:443" '.Web[$h].Handlers["/"].Proxy == "http://hermes:9120"' >/dev/null 2>&1 && break
        serve=""; sleep 3
    done
    [ -n "$serve" ] && pass "tailscale serve: https://${fqdn} -> http://hermes:9120" \
        || { docker logs --tail 40 "$TS_NAME" >&2; fail "tailscale serve not applied (HTTPS certificates enabled on the tailnet?)"; }

    code="$(healthz)"
    [ "$code" = 200 ] && pass "/healthz -> 200 once signed in" || fail "/healthz after login -> $code"
    code="$({ docker exec "$TS_NAME" wget -q -S -O /dev/null "http://hermes:9120/api/status" 2>&1 || true; } | awk '/HTTP\//{print $2; exit}')"
    [ "$code" = 200 ] && pass "tailscale container reaches hermes over the private network" || fail "tailscale -> hermes: $code"
    docker logs "$TS_NAME" 2>&1 | grep -q 'Hermes is ready on your tailnet' \
        && pass "logs show the ready banner with the ts.net URL" || fail "ready banner missing"

    code="$(curl -s -o /dev/null -m 90 -w '%{http_code}' "https://${fqdn}/api/status" || true)"
    if [ "$code" = 200 ]; then
        pass "https://${fqdn}/api/status -> 200 over the tailnet (valid ts.net cert)"
    else
        echo "  note this machine could not reach https://${fqdn} (HTTP $code)."
        echo "       Expected if it is not on the same tailnet."
    fi
fi

printf '\n\033[32mAll %d checks passed.\033[0m\n' "$PASS"
