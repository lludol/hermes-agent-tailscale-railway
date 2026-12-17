#!/bin/sh
# shellcheck shell=sh
#
# Entrypoint for the tailscale service. Zero configuration:
#
#   1. First boot: tailscaled has no state, so this prints a Tailscale login link
#      in the logs. Opening it adds this machine to your Tailscale account.
#   2. `tailscale serve` exposes Hermes at https://<TS_HOSTNAME>.<tailnet>.ts.net.
#      If HTTPS certificates are not enabled on the tailnet yet, the Tailscale
#      CLI prints a link to enable them and waits.
#   3. The node state lives on the volume, so later boots reconnect on their own.
#
# Environment (all optional):
#   TS_HOSTNAME         MagicDNS name of the node (default: hermes)
#   HERMES_PRIVATE_HOST Hermes private hostname (Railway reference
#                       ${{hermes.RAILWAY_PRIVATE_DOMAIN}}; default: hermes.railway.internal)
#   HERMES_PORT         Hermes Webapp port (default: 9120)
#   TAILNET_ACCESS      on: let Hermes reach your other tailnet machines through a
#                       SOCKS5 (1055) and HTTP (1080) proxy (default: off)
#   TAILNET_DOMAIN      this tailnet's domain (MagicDNS suffix, e.g. tail1234.ts.net),
#                       passed on to hermes: only names under it go to the tailnet.
#                       The ready banner shows the value to set.
#   TS_AUTHKEY          unattended login instead of the login link
#   TS_SERVE_ARGS       listener flags for `tailscale serve` (default: --https=443).
#                       The CI end-to-end test uses --http=80 with a local
#                       Headscale control server, which cannot issue ts.net certs.
set -eu

log() { echo "[hermes-ts] $*" >&2; }
die() { log "ERROR: $*"; exit 1; }
banner() {
    echo "[hermes-ts] ================================================================" >&2
    for line in "$@"; do echo "[hermes-ts]  $line" >&2; done
    echo "[hermes-ts] ================================================================" >&2
}

: "${TS_STATE_DIR:=/var/lib/tailscale}"
: "${TS_SOCKET:=/var/run/tailscale/tailscaled.sock}"
: "${TS_HOSTNAME:=hermes}"
: "${HERMES_PRIVATE_HOST:=hermes.railway.internal}"
: "${HERMES_PORT:=9120}"
: "${TS_SERVE_ARGS:=--https=443}"
: "${TAILNET_ACCESS:=off}"
export TS_STATE_DIR TS_SOCKET TS_HOSTNAME

# ---- state directory: root-only --------------------------------------------
mkdir -p "$TS_STATE_DIR" "$(dirname "$TS_SOCKET")"
chown root:root "$TS_STATE_DIR"
chmod 0700 "$TS_STATE_DIR"

# ---- serve target -----------------------------------------------------------
case "$HERMES_PRIVATE_HOST" in
    ''|*[!A-Za-z0-9.-]*) die "HERMES_PRIVATE_HOST='$HERMES_PRIVATE_HOST' must be a bare hostname (no scheme, port or path)." ;;
esac
case "$HERMES_PORT" in
    ''|*[!0-9]*) die "HERMES_PORT='$HERMES_PORT' is not a number." ;;
esac
target="http://${HERMES_PRIVATE_HOST}:${HERMES_PORT}"

# ---- outbound tailnet access (opt-in) --------------------------------------
# The proxies have no authentication, so they listen on this container's
# private-network address only. NOT on [::]: in userspace mode tailscaled
# forwards incoming tailnet connections to loopback, so a wildcard listener
# would also be an open proxy for every tailnet device allowed to reach this
# node. IPv6 is preferred (Railway's private network always has it).
case "$TAILNET_ACCESS" in
    off) ;;
    on)
        # The address comes from this container's own interfaces, never from DNS:
        # during a deploy RAILWAY_PRIVATE_DOMAIN can still resolve to another
        # deployment's address, and tailscaled exits if it can't bind it.
        # A unique local IPv6 address (fc00::/7, Railway's private network) wins;
        # IPv4 is the fallback for networks without one.
        listen=""
        tries=0
        while [ -z "$listen" ]; do
            addrs="$(ip -o addr show scope global 2>/dev/null | grep -v -e tentative -e dadfailed || true)"
            v6="$(printf '%s\n' "$addrs" | awk '$3 == "inet6" && $4 ~ /^f[cd]/ {sub("/.*", "", $4); print $4; exit}')"
            v4="$(printf '%s\n' "$addrs" | awk '$3 == "inet" {sub("/.*", "", $4); print $4; exit}')"
            if [ -n "$v6" ]; then
                listen="[$v6]"
            elif [ -n "$v4" ] && [ "$tries" -ge 5 ]; then
                listen="$v4"
            else
                tries=$((tries + 1))
                [ "$tries" -lt 30 ] || die "TAILNET_ACCESS=on, but no private network address was found. Redeploy, or set TAILNET_ACCESS=off."
                sleep 2
            fi
        done
        printf '%s\n' "$addrs" | awk '{sub("/.*", "", $4); print "[hermes-ts] interface " $2 ": " $4}' >&2
        export TS_SOCKS5_SERVER="$listen:1055"
        export TS_OUTBOUND_HTTP_PROXY_LISTEN="$listen:1080"
        log "outbound tailnet access: on (proxy on $listen, private network only)"
        ;;
    *) die "TAILNET_ACCESS='$TAILNET_ACCESS' must be 'on' or 'off'." ;;
esac

# ---- login link, serve, ready banner (runs beside containerboot) ------------
ts() { tailscale --socket="$TS_SOCKET" "$@"; }
json_field() { sed -n "s/.*\"$1\": *\"\([^\"]*\)\".*/\1/p" | head -n1; }

(
    shown_url=""
    # Wait for login (no time limit: the link stays valid until used).
    while :; do
        st="$(ts status --json --peers=false 2>/dev/null || true)"
        state="$(printf '%s' "$st" | json_field BackendState)"
        [ "$state" = "Running" ] && break
        url="$(printf '%s' "$st" | json_field AuthURL)"
        if [ -n "$url" ] && [ "$url" != "$shown_url" ]; then
            banner "ACTION NEEDED: add this machine to your Tailscale account." \
                   "Open this link and sign in to Tailscale:" \
                   "" \
                   "    $url" \
                   "" \
                   "Waiting for you to sign in..."
            shown_url="$url"
        fi
        sleep 3
    done

    # Serve Hermes over HTTPS on the node's ts.net name. The CLI prints an
    # "enable HTTPS" link and waits if the tailnet does not allow it yet.
    if [ "$TS_SERVE_ARGS" = "--https=443" ] && ! ts status --json --peers=false 2>/dev/null | grep -q '"https"'; then
        banner "ACTION NEEDED (once per tailnet): allow HTTPS certificates." \
               "Open the link Tailscale prints below and click Enable." \
               "Hermes becomes reachable right after."
    fi
    log "configuring tailscale serve ($TS_SERVE_ARGS) -> $target"
    # shellcheck disable=SC2086 # TS_SERVE_ARGS holds one or more flags
    until ts serve --bg --yes $TS_SERVE_ARGS "$target" >&2; do
        log "tailscale serve failed; retrying in 10s"
        sleep 10
    done

    fqdn="$(ts status --json --peers=false 2>/dev/null | json_field DNSName)"
    fqdn="${fqdn%.}"
    set -- "Hermes is ready on your tailnet:" \
           "" \
           "    https://${fqdn:-$TS_HOSTNAME.<tailnet>.ts.net}" \
           "" \
           "Hermes Desktop: Settings > Machines > Add connection > Remote machine." \
           "Sign-in values are in the hermes service's Railway variables."
    if [ "$TAILNET_ACCESS" = on ]; then
        set -- "$@" "" \
               "Outbound tailnet access is ENABLED: your Tailscale access rules decide" \
               "what Hermes can reach. The default rules allow every device."
        suffix="$(ts status --json --peers=false 2>/dev/null | json_field MagicDNSSuffix)"
        suffix="${suffix%.}"
        wanted="$(printf '%s' "${TAILNET_DOMAIN:-}" | tr '[:upper:]' '[:lower:]')"
        wanted="${wanted%.}"
        if [ -z "$suffix" ]; then
            set -- "$@" "" "This tailnet's domain is unknown (MagicDNS off?): Hermes reaches" \
                   "tailnet machines by 100.x IP only."
        elif [ -z "$wanted" ]; then
            set -- "$@" "" "To let Hermes reach your machines by name, set" \
                   "" "    TAILNET_DOMAIN=$suffix" "" \
                   "on this tailscale service and redeploy both services." \
                   "Until then, Hermes reaches tailnet machines by 100.x IP only."
        elif [ "$wanted" != "$suffix" ]; then
            set -- "$@" "" "WARNING: TAILNET_DOMAIN=${TAILNET_DOMAIN:-} but this tailnet is $suffix." \
                   "Hermes will not reach machines here by name. Set" \
                   "" "    TAILNET_DOMAIN=$suffix" "" \
                   "on this tailscale service and redeploy both services."
        else
            set -- "$@" "Tailnet names Hermes can use: *.$suffix"
        fi
    fi
    banner "$@"
) &

# Show the login link ONCE, in the banner above: drop the copies that
# tailscaled and `tailscale up` print themselves. containerboot stays PID 1
# (signals reach it directly); its output goes through a FIFO to this filter.
fifo=/run/hermes-ts/containerboot.log
mkdir -p "$(dirname "$fifo")"
rm -f "$fifo"
mkfifo "$fifo"
(
    while IFS= read -r line; do
        case "$line" in
            *login.tailscale.com/a/*|*"auth URL"*|*"AuthURL"*|"To authenticate, visit:"|"") continue ;;
        esac
        printf '%s\n' "$line"
    done < "$fifo"
) &
exec /usr/local/bin/containerboot "$@" > "$fifo" 2>&1
