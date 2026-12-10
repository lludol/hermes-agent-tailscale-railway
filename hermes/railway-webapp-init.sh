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
# The browser toolset is turned off for every session (agent.disabled_toolsets):
# Railway does not allow Chromium's sandbox for a non-root user, and this
# template does not run Chromium with --no-sandbox. Other entries the user puts
# in agent.disabled_toolsets are kept.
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
# /opt/data ends up root-owned.
hermes_cli() {
    if [ "$(id -u)" = 0 ]; then
        s6-setuidgid hermes hermes "$@"
    else
        hermes "$@"
    fi
}

# --force replaces the whole section.
hermes_cli config set --force webapp "$webapp" >/dev/null
log "webapp: host=:: port=$port"

disabled="$(hermes_cli config get --json agent.disabled_toolsets 2>/dev/null || echo '[]')"
merged="$(printf '%s' "$disabled" | "${HERMES_PYTHON:-/opt/hermes/.venv/bin/python}" -I -c '
import json, sys
try:
    current = json.load(sys.stdin)
except ValueError:
    current = []
if not isinstance(current, list):
    current = []
print(json.dumps(current if "browser" in current else current + ["browser"]))
')"
if [ "$merged" != "$disabled" ]; then
    hermes_cli config set agent.disabled_toolsets "$merged" >/dev/null
fi
log "browser toolset: disabled (agent.disabled_toolsets=$merged)"

if [ -z "${HERMES_DASHBOARD_BASIC_AUTH_USERNAME:-}" ] && [ -z "${HERMES_DASHBOARD_SESSION_TOKEN:-}" ]; then
    log "WARNING: neither HERMES_DASHBOARD_BASIC_AUTH_* nor HERMES_DASHBOARD_SESSION_TOKEN is set."
    log "         Unless config.yaml defines a sign-in provider, the Webapp stays off (fail closed)."
fi

touch "$MARKER" 2>/dev/null || true
