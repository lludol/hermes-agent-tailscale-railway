#!/bin/sh
# shellcheck shell=sh
#
# Serve the Hermes gateway Webapp on the Railway private network. Idempotent;
# runs on every boot, before the gateway starts. The gateway Webapp is
# configured only through config.yaml (no environment overrides), so this
# template owns the whole `webapp` section:
#
#   webapp: { enabled: true, host: "::", port: $PORT (default 9120), public_url: "" }
#
# "::" accepts IPv4 and IPv6 (Railway's private network is IPv6-only in legacy
# environments). The listener is reached only by the tailscale service: neither
# service has a public domain.
#
# Sign-in is NOT configured here: the bundled providers read
# HERMES_DASHBOARD_BASIC_AUTH_* and HERMES_DASHBOARD_SESSION_TOKEN from the
# environment. A non-loopback bind always engages the sign-in gate, and the
# gateway refuses to serve the Webapp without a provider (fail closed).
set -eu

log() { echo "[railway-init] $*" >&2; }

MARKER=/run/hermes-railway-init.done
if [ "${1:-}" = "--if-needed" ] && [ -f "$MARKER" ]; then
    exit 0
fi

export HERMES_HOME="${HERMES_HOME:-/opt/data}"
export HOME="$HERMES_HOME"

port="${PORT:-9120}"
case "$port" in
    ''|*[!0-9]*) log "PORT='$port' is not a number; using 9120"; port=9120 ;;
esac

webapp="{\"enabled\": true, \"host\": \"::\", \"port\": $port, \"public_url\": \"\"}"

# Run as the hermes user when we are root (cont-init path), so nothing under
# /opt/data ends up root-owned. --force replaces the whole section.
if [ "$(id -u)" = 0 ]; then
    s6-setuidgid hermes hermes config set --force webapp "$webapp" >/dev/null
else
    hermes config set --force webapp "$webapp" >/dev/null
fi
log "webapp: host=:: port=$port"

if [ -z "${HERMES_DASHBOARD_BASIC_AUTH_USERNAME:-}" ] && [ -z "${HERMES_DASHBOARD_SESSION_TOKEN:-}" ]; then
    log "WARNING: neither HERMES_DASHBOARD_BASIC_AUTH_* nor HERMES_DASHBOARD_SESSION_TOKEN is set."
    log "         Unless config.yaml defines a sign-in provider, the Webapp stays off (fail closed)."
fi

touch "$MARKER" 2>/dev/null || true
