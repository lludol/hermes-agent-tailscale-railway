#!/bin/sh
# shellcheck shell=sh
# Container CMD. main-wrapper.sh has already dropped to the hermes user.
#
# On the normal s6 path the cont-init step already wrote the Webapp config and
# this is a no-op. When the runtime owns PID 1, the image skips /init and
# cont-init.d, so the config is written here instead.
set -eu
/opt/railway/railway-webapp-init.sh --if-needed
# Outbound tailnet access is installed by cont-init (as root) only.
if [ "${TAILNET_ACCESS:-off}" = on ] && [ ! -x /usr/local/bin/tailnet ]; then
    echo "[railway-init] WARNING: TAILNET_ACCESS=on, but cont-init did not run; the tailnet command is not installed." >&2
fi
exec hermes gateway run "$@"
