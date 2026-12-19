#!/bin/sh
# shellcheck shell=sh
#
# Outbound tailnet access (opt-in). Runs as root on every boot, from cont-init.
#
#   TAILNET_ACCESS=on   installs the `tailnet` command, an ssh config for
#                       tailnet hosts and a Hermes skill that explains both,
#                       and decides whether Hermes's own connections go
#                       through the tailnet-router service.
#   off (default)       removes them.
#
#   TAILNET_DOMAIN       the tailnet's MagicDNS suffix (e.g. tail1234.ts.net):
#                        only names under it are sent to the tailnet. Unset:
#                        Hermes's own connections reach Tailscale IPs only.
#   TAILNET_ROUTE_HERMES off: keep the `tailnet` command, leave Hermes's own
#                        connections alone (default: on).
#
# TAILNET_ACCESS, TAILNET_PROXY_HOST and TAILNET_DOMAIN are Railway reference
# variables to the tailscale service (see .railway/railway.ts). A reference is
# used rather than probing the proxy: on first boot the tailscale service can
# still be waiting for the Tailscale sign-in, so a probe would answer "off".
#
# Routing Hermes's own connections: this script only decides, and stores the
# decision and the variable values in $STATE. tailnet-router/run writes
# HTTP(S)_PROXY and NO_PROXY into $ENV_DIR (read by every Hermes process
# through with-contenv) just before it starts the router, so no cont-init step
# sees them, and services that use them (the gateway, the dashboard) start
# only once the router listens.
#
#   tailnet-init.sh --unroute   remove the variables the router wrote (used by
#                               tailnet-router/run when the router cannot start)
#
# Switching off at runtime (`TAILNET_ACCESS=off tailnet-init.sh`, as the tests
# do) removes the files and variables, but neither stops a running router nor
# changes the environment of processes already running. On Railway, changing a
# variable redeploys, and every boot starts from a fresh $ENV_DIR.
set -eu
PATH="/command:$PATH" # s6-setuidgid

log() { echo "[railway-init] $*" >&2; }

SRC=/opt/railway/tailnet
BIN=/usr/local/bin/tailnet
CONF=/etc/hermes-tailnet.conf
SSH_CONF=/etc/ssh/ssh_config.d/50-hermes-tailnet.conf
SKILL_DIR="${HERMES_HOME:-/opt/data}/skills/tailnet-access"
# s6-overlay rebuilds this directory from the real environment on every boot.
ENV_DIR=/run/s6/container_environment
# Root-only: route (decision), env/ (values to write), orig/ (user NO_PROXY),
# failures and fallback (tailnet-router/run and finish).
STATE=/run/hermes-tailnet-router
# tailnet-router listens here; keep in sync with tailnet.py and tailnet-router/run.
ROUTER_URL=http://127.0.0.1:1081
# No "[::1]" entry, although urllib bypasses bracketed IPv6 hosts only for a
# bracketed entry: httpx (Hermes's LLM transport) then fails every request with
# "InvalidURL: Invalid port". A request to [::1] reaches the router, which
# connects it directly, so it still works.
NO_PROXY_LIST="localhost,127.0.0.1,::1,.railway.internal"
PROXY_NAMES="HTTP_PROXY HTTPS_PROXY http_proxy https_proxy"

env_get() { printenv "$1" || true; }

# Put back what tailnet-router/run wrote: a variable whose value is still the
# one this template wrote gets the user's original value again, or goes away.
unroute() {
    [ -d "$ENV_DIR" ] && [ -d "$STATE/env" ] || return 0
    for name in $PROXY_NAMES NO_PROXY no_proxy; do
        file="$ENV_DIR/$name"
        if [ ! -f "$file" ] || [ ! -f "$STATE/env/$name" ]; then continue; fi
        [ "$(cat "$file")" = "$(cat "$STATE/env/$name")" ] || continue
        if [ -f "$STATE/orig/$name" ]; then
            cp "$STATE/orig/$name" "$file"
        else
            rm -f "$file"
        fi
    done
}

if [ "${1:-}" = --unroute ]; then
    unroute
    exit 0
fi

access="${TAILNET_ACCESS:-off}"
host="${TAILNET_PROXY_HOST:-tailscale.railway.internal}"
route="${TAILNET_ROUTE_HERMES:-on}"
domain="$(printf '%s' "${TAILNET_DOMAIN:-}" | tr '[:upper:]' '[:lower:]')"
domain="${domain%.}"
case "$access" in
    on|off) ;;
    *) log "ERROR: TAILNET_ACCESS='$access' must be 'on' or 'off'; leaving outbound tailnet access off."; access=off ;;
esac
case "$host" in
    ''|*[!A-Za-z0-9.-]*) log "ERROR: TAILNET_PROXY_HOST='$host' must be a bare hostname; leaving outbound tailnet access off."; access=off ;;
esac
case "$route" in
    on|off) ;;
    *) log "ERROR: TAILNET_ROUTE_HERMES='$route' must be 'on' or 'off'; not routing Hermes's own connections."; route=off ;;
esac
# A bare domain name: labels of a-z, 0-9 and -, at least two of them.
valid_domain() {
    case "$1" in
        *[!a-z0-9.-]*|.*|*.|*..*|-*|*-|*.-*|*-.*) return 1 ;;
        *.*) return 0 ;;
        *) return 1 ;;
    esac
}
if [ -n "$domain" ] && ! valid_domain "$domain"; then
    log "ERROR: TAILNET_DOMAIN='${TAILNET_DOMAIN:-}' must be your tailnet's domain, like tail1234.ts.net (the tailscale service logs show it); ignoring it."
    domain=""
fi

# /opt/data belongs to the agent: never write or delete there as root, or a
# symlink planted there could redirect it.
as_hermes() {
    if [ "$(id -u)" = 0 ]; then s6-setuidgid hermes "$@"; else "$@"; fi
}

if [ "$access" = off ]; then
    unroute
    rm -rf "$STATE"
    rm -f "$BIN" "$CONF" "$SSH_CONF"
    # Only remove the skill this template installed.
    if as_hermes grep -qs 'hermes-agent-tailscale-railway' "$SKILL_DIR/SKILL.md"; then
        as_hermes rm -rf "$SKILL_DIR"
    fi
    exit 0
fi

{ echo "$host"; [ -z "$domain" ] || echo "domain=$domain"; } >"$CONF"
chmod 0644 "$CONF"
install -m 0755 -o root -g root "$SRC/tailnet.py" "$BIN"
install -m 0644 -o root -g root "$SRC/ssh_config" "$SSH_CONF"
as_hermes mkdir -p "$SKILL_DIR"
as_hermes cp "$SRC/SKILL.md" "$SKILL_DIR/SKILL.md"
log "outbound tailnet access: on (proxy host $host)"
if [ -n "$domain" ]; then
    log "tailnet names: $domain and *.$domain (other *.ts.net names connect directly)"
else
    log "WARNING: TAILNET_DOMAIN is not set: Hermes's own connections reach tailnet machines by 100.x IP"
    log "         only, and the tailnet command accepts any *.ts.net name. Set it on the tailscale service"
    log "         (its logs show the value) and redeploy both services."
fi

# ---- Hermes's own connections (gateway, group chats, MCP servers, models) --
unroute # a previous decision, when run again at runtime
rm -rf "$STATE"
mkdir -m 0700 "$STATE" "$STATE/env" "$STATE/orig"

# Proxy variables set by the user win: they may need them for public traffic.
user_proxy=""
for name in $PROXY_NAMES ALL_PROXY all_proxy; do
    value="$(env_get "$name")"
    if [ -n "$value" ] && [ "$value" != "$ROUTER_URL" ]; then
        user_proxy="$user_proxy $name"
    fi
done
if [ "$route" = off ]; then
    log "TAILNET_ROUTE_HERMES=off: Hermes's own connections do not go through the tailnet router (the tailnet command still works)."
    exit 0
fi
if [ -n "$user_proxy" ]; then
    log "WARNING: proxy variables are set on this service (${user_proxy# }), so Hermes's own"
    log "         connections keep using them and do not reach the tailnet (the tailnet command"
    log "         still works). Remove them to let Hermes reach your tailnet."
    exit 0
fi
if [ ! -d "$ENV_DIR" ]; then
    # e.g. S6_KEEP_ENV=1: s6-overlay then keeps no container environment to add variables to.
    log "WARNING: $ENV_DIR is missing (S6_KEEP_ENV=1?); Hermes's own connections do not reach the tailnet (the tailnet command still works)."
    exit 0
fi

# NO_PROXY: ours first, then the user's own entries (both spellings merged).
strip_ours() {
    case "$1" in
        "$NO_PROXY_LIST") ;;
        "$NO_PROXY_LIST",*) printf '%s' "${1#"$NO_PROXY_LIST",}" ;;
        *) printf '%s' "$1" ;;
    esac
}
extra=""
for name in no_proxy NO_PROXY; do
    value="$(strip_ours "$(env_get "$name")")"
    [ -n "$value" ] || continue
    printf '%s' "$value" >"$STATE/orig/$name"
    if [ -z "$extra" ]; then
        extra="$value"
    elif [ "$value" != "$extra" ]; then
        extra="$extra,$value"
    fi
    case ",$(printf '%s' "$value" | tr -d ' ')," in
        *,\*,*) log "WARNING: $name contains '*': programs that honor it skip the router, so those connections do not reach the tailnet." ;;
    esac
done
for name in $PROXY_NAMES; do
    printf '%s' "$ROUTER_URL" >"$STATE/env/$name"
done
for name in NO_PROXY no_proxy; do
    printf '%s' "$NO_PROXY_LIST${extra:+,$extra}" >"$STATE/env/$name"
done
: >"$STATE/route"
log "Hermes's own connections: through the tailnet-router ($ROUTER_URL) once it listens; tailnet destinations go to the tailscale service, everything else directly"
