#!/bin/sh
# shellcheck shell=sh
#
# Outbound tailnet access (opt-in). Runs as root on every boot, from cont-init.
#
#   TAILNET_ACCESS=on   installs the `tailnet` command, an ssh config for
#                       tailnet hosts and a Hermes skill that explains both,
#                       and points Hermes's own processes at the tailnet-router
#                       service (HTTP_PROXY, HTTPS_PROXY, NO_PROXY), unless the
#                       user set proxy variables on the service.
#   off (default)       removes them.
#
# TAILNET_ACCESS and TAILNET_PROXY_HOST are Railway reference variables to the
# tailscale service (see .railway/railway.ts). A reference is used rather than
# probing the proxy: on first boot the tailscale service can still be waiting
# for the Tailscale sign-in, so a probe would answer "off" by mistake.
set -eu
PATH="/command:$PATH" # s6-setuidgid

log() { echo "[railway-init] $*" >&2; }

SRC=/opt/railway/tailnet
BIN=/usr/local/bin/tailnet
CONF=/etc/hermes-tailnet.conf
SSH_CONF=/etc/ssh/ssh_config.d/50-hermes-tailnet.conf
SKILL_DIR="${HERMES_HOME:-/opt/data}/skills/tailnet-access"
# Every s6 service and the CMD start through with-contenv, which reads this
# directory. s6-overlay rebuilds it from the real environment on every boot.
ENV_DIR=/run/s6/container_environment
# tailnet-router listens here; keep in sync with tailnet.py and tailnet-router/run.
ROUTER_URL=http://127.0.0.1:1081
NO_PROXY_LIST=localhost,127.0.0.1,::1,.railway.internal

access="${TAILNET_ACCESS:-off}"
host="${TAILNET_PROXY_HOST:-tailscale.railway.internal}"
case "$access" in
    on|off) ;;
    *) log "ERROR: TAILNET_ACCESS='$access' must be 'on' or 'off'; leaving outbound tailnet access off."; access=off ;;
esac
case "$host" in
    ''|*[!A-Za-z0-9.-]*) log "ERROR: TAILNET_PROXY_HOST='$host' must be a bare hostname; leaving outbound tailnet access off."; access=off ;;
esac

# /opt/data belongs to the agent: never write or delete there as root, or a
# symlink planted there could redirect it.
as_hermes() {
    if [ "$(id -u)" = 0 ]; then s6-setuidgid hermes "$@"; else "$@"; fi
}

env_get() { eval "printf '%s' \"\${$1:-}\""; }

# NO_PROXY without this template's entries (they always come first).
strip_ours() {
    case "$1" in
        "$NO_PROXY_LIST") ;;
        "$NO_PROXY_LIST",*) printf '%s' "${1#"$NO_PROXY_LIST",}" ;;
        *) printf '%s' "$1" ;;
    esac
}

routing_on() {
    for name in HTTP_PROXY HTTPS_PROXY http_proxy https_proxy; do
        printf '%s' "$ROUTER_URL" >"$ENV_DIR/$name"
    done
    # Keep the user's own NO_PROXY entries, after ours, in both spellings.
    extra="$(strip_ours "${no_proxy:-}")"
    other="$(strip_ours "${NO_PROXY:-}")"
    if [ -z "$extra" ]; then
        extra="$other"
    elif [ -n "$other" ] && [ "$other" != "$extra" ]; then
        extra="$extra,$other"
    fi
    for name in NO_PROXY no_proxy; do
        printf '%s' "$NO_PROXY_LIST${extra:+,$extra}" >"$ENV_DIR/$name"
    done
}

# Undo routing_on: put back the value the container was started with. Values
# are recognized by content, so a variable this script did not write is never
# touched. (At boot there is nothing to undo: the directory is fresh.)
routing_off() {
    [ -d "$ENV_DIR" ] || return 0
    for name in HTTP_PROXY HTTPS_PROXY http_proxy https_proxy NO_PROXY no_proxy; do
        file="$ENV_DIR/$name"
        [ -f "$file" ] || continue
        current="$(cat "$file")"
        original="$(env_get "$name")"
        case "$current" in
            "$original") continue ;;
            "$ROUTER_URL"|"$NO_PROXY_LIST"|"$NO_PROXY_LIST",*) ;;
            *) continue ;;
        esac
        if [ -n "$original" ]; then printf '%s' "$original" >"$file"; else rm -f "$file"; fi
    done
}

if [ "$access" = off ]; then
    routing_off
    rm -f "$BIN" "$CONF" "$SSH_CONF"
    # Only remove the skill this template installed.
    if as_hermes grep -qs 'hermes-agent-tailscale-railway' "$SKILL_DIR/SKILL.md"; then
        as_hermes rm -rf "$SKILL_DIR"
    fi
    exit 0
fi

echo "$host" > "$CONF"
chmod 0644 "$CONF"
install -m 0755 -o root -g root "$SRC/tailnet.py" "$BIN"
install -m 0644 -o root -g root "$SRC/ssh_config" "$SSH_CONF"
as_hermes mkdir -p "$SKILL_DIR"
as_hermes cp "$SRC/SKILL.md" "$SKILL_DIR/SKILL.md"
log "outbound tailnet access: on (proxy host $host)"

# Hermes's own connections (gateway, group chats, MCP servers, model endpoints).
# Proxy variables set by the user win: they may need them for public traffic.
user_proxy=""
for name in HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy; do
    value="$(env_get "$name")"
    if [ -n "$value" ] && [ "$value" != "$ROUTER_URL" ]; then
        user_proxy="$user_proxy $name"
    fi
done
if [ -n "$user_proxy" ]; then
    routing_off
    log "WARNING: proxy variables are set on this service (${user_proxy# }), so Hermes's own"
    log "         connections keep using them and do not reach the tailnet (the tailnet command"
    log "         still works). Remove them to let Hermes reach *.ts.net names and 100.x IPs."
elif [ ! -d "$ENV_DIR" ]; then
    log "WARNING: $ENV_DIR is missing; Hermes's own connections do not reach the tailnet (the tailnet command still works)."
else
    routing_on
    log "Hermes's own connections: *.ts.net names and 100.x IPs through the tailnet-router ($ROUTER_URL), everything else directly"
fi
