#!/bin/sh
# shellcheck shell=sh
#
# Entrypoint for the tailscale service. Validates the environment, renders the
# `tailscale serve` config (HTTPS on <TS_HOSTNAME>.<tailnet>.ts.net -> Hermes on
# the Railway private network), then execs the image's containerboot.
#
# Environment:
#   TS_AUTHKEY          auth key, needed only until the node state exists on the
#                       volume (TS_AUTH_ONCE=true). Use a tagged, pre-authorized,
#                       single-use key and delete it after the first boot.
#   TS_HOSTNAME         MagicDNS name of the node (default: hermes).
#   HERMES_PRIVATE_HOST Hermes private hostname, e.g. ${{hermes.RAILWAY_PRIVATE_DOMAIN}}.
#   HERMES_PORT         Hermes Webapp port (default: 9120).
#   TS_STATE_DIR        node state directory, on a Railway volume (default /var/lib/tailscale).
set -eu

log() { echo "[hermes-ts] $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

: "${TS_STATE_DIR:=/var/lib/tailscale}"
: "${TS_SOCKET:=/var/run/tailscale/tailscaled.sock}"
: "${TS_SERVE_CONFIG:=/run/hermes-ts/serve.json}"
: "${HERMES_PORT:=9120}"

# ---- state directory: root-only --------------------------------------------
mkdir -p "$TS_STATE_DIR" "$(dirname "$TS_SOCKET")" "$(dirname "$TS_SERVE_CONFIG")"
chown root:root "$TS_STATE_DIR"
chmod 0700 "$TS_STATE_DIR"

# ---- auth -------------------------------------------------------------------
# Accept TS_AUTH_KEY as an alias, like containerboot does.
if [ -z "${TS_AUTHKEY:-}" ] && [ -n "${TS_AUTH_KEY:-}" ]; then
    export TS_AUTHKEY="$TS_AUTH_KEY"
fi
if [ -s "$TS_STATE_DIR/tailscaled.state" ]; then
    log "existing node state found in $TS_STATE_DIR; reusing node identity"
    if [ -n "${TS_AUTHKEY:-}" ]; then
        log "TS_AUTHKEY is still set. With TS_AUTH_ONCE=true it is not used again;"
        log "you can delete the variable (and the key in the Tailscale admin console)."
    fi
elif [ -z "${TS_AUTHKEY:-}" ] && [ -z "${TS_CLIENT_ID:-}" ]; then
    die "no node state in $TS_STATE_DIR and no TS_AUTHKEY. Set TS_AUTHKEY (tagged, pre-authorized, single-use) and redeploy. Is the volume mounted at $TS_STATE_DIR?"
fi

# ---- serve target -----------------------------------------------------------
[ -n "${HERMES_PRIVATE_HOST:-}" ] || die "HERMES_PRIVATE_HOST is empty. Set it to \${{hermes.RAILWAY_PRIVATE_DOMAIN}} (Railway reference variable)."
case "$HERMES_PRIVATE_HOST" in
    *[!A-Za-z0-9.-]*) die "HERMES_PRIVATE_HOST='$HERMES_PRIVATE_HOST' must be a bare hostname (no scheme, port or path)." ;;
esac
case "$HERMES_PORT" in
    ''|*[!0-9]*) die "HERMES_PORT='$HERMES_PORT' is not a number." ;;
esac
target="http://${HERMES_PRIVATE_HOST}:${HERMES_PORT}"

# ${TS_CERT_DOMAIN} is substituted by containerboot with the node's ts.net FQDN.
# tailscale serve keeps the incoming Host header and adds X-Forwarded-Proto/-For.
umask 077
cat > "$TS_SERVE_CONFIG" <<EOF
{
  "TCP": { "443": { "HTTPS": true } },
  "Web": {
    "\${TS_CERT_DOMAIN}:443": {
      "Handlers": { "/": { "Proxy": "${target}" } }
    }
  }
}
EOF
log "serve: https://${TS_HOSTNAME:-hermes}.<tailnet>.ts.net -> ${target}"

exec /usr/local/bin/containerboot "$@"
