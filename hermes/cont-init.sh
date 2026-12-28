#!/command/with-contenv sh
# shellcheck shell=sh
# s6-overlay cont-init step (installed as /etc/cont-init.d/016-railway-webapp).
# Runs as root after 01-hermes-setup and before 02-reconcile-profiles.
/opt/railway/cpu-limit.sh
/opt/railway/railway-webapp-init.sh || exit $?
exec /opt/railway/tailnet-init.sh
