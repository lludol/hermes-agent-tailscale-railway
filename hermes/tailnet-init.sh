#!/bin/sh
# shellcheck shell=sh
#
# Outbound tailnet access (opt-in). Runs as root on every boot, from cont-init.
#
#   TAILNET_ACCESS=on   installs the `tailnet` command, an ssh config for
#                       tailnet hosts and a Hermes skill that explains both.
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

if [ "$access" = off ]; then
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
