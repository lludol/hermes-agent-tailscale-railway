#!/bin/sh
# shellcheck shell=sh
# Optional processor limit (HERMES_CPUS=N). Runs as root on every boot, from
# cont-init, before the gateway starts.
#
# Railway shows a container every processor of the host (often 48), and build
# tools start a thread for each. The container may only have 1000 processes and
# threads together, so a few builds at once can use them up, and then Hermes
# can't start threads either. A process passes its processors on to all that it
# starts, so it is enough to limit the supervisors that run now.
#
# Never stops the boot: with a bad value, nothing is limited.
[ -n "${HERMES_CPUS:-}" ] || exit 0
case "$HERMES_CPUS" in
    *[!0-9]* | 0*)
        echo "[railway-init] WARNING: HERMES_CPUS='$HERMES_CPUS' must be a whole number above 0: no processor limit." >&2
        exit 0
        ;;
esac
total="$(nproc)" || exit 0
if [ "$HERMES_CPUS" -ge "$total" ]; then
    echo "[railway-init] HERMES_CPUS=$HERMES_CPUS: there are only $total processors, so nothing is limited."
    exit 0
fi

# The last ones of those that the container may use, such as "0-3,8-11".
cpus="$(taskset -cp $$ | sed 's/.*: //' | tr ',' '\n' | while IFS=- read -r first last; do
    seq "$first" "${last:-$first}"
done | tail -n "$HERMES_CPUS" | paste -sd, -)"

# Twice, for what was started meanwhile. Some processes end before their turn.
for _ in 1 2; do
    for dir in /proc/[0-9]*; do
        taskset -a -cp "$cpus" "${dir#/proc/}" >/dev/null 2>&1 || true
    done
done
now="$(nproc)"
if [ "$now" = "$HERMES_CPUS" ]; then
    echo "[railway-init] Hermes and all it starts use $now of $total processors."
else
    echo "[railway-init] WARNING: could not limit the processors to $HERMES_CPUS." >&2
fi
exit 0
