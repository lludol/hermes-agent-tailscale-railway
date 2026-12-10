#!/bin/sh
# shellcheck shell=sh
# Container CMD. main-wrapper.sh has already dropped to the hermes user.
#
# On the normal s6 path the cont-init step already wrote the Webapp config and
# this is a no-op. When the runtime owns PID 1, the image skips /init and
# cont-init.d, so the config is written here instead.
set -eu
/opt/railway/railway-webapp-init.sh --if-needed
exec hermes gateway run "$@"
