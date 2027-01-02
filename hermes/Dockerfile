# Hermes Agent (Nous Research) for Railway, reached privately through the
# sibling "tailscale" service. Minimal layer on top of the official image:
# the ENTRYPOINT (entrypoint-dispatch.sh -> s6-overlay /init) and the s6
# supervision tree are kept as-is.
#
# Bump both values together. The digest is the multi-arch index digest of the
# tag on Docker Hub (amd64 + arm64).
ARG HERMES_VERSION=v1.1.3
ARG HERMES_DIGEST=sha256:321d1f195d57d4662b7a3677216017ee38ca0fd461e5a01ac2ccb5cac0545527

FROM nousresearch/hermes-agent:${HERMES_VERSION}@${HERMES_DIGEST}

ARG HERMES_VERSION
LABEL org.opencontainers.image.title="hermes-agent-tailscale-railway (hermes)" \
      org.opencontainers.image.description="Hermes Agent gateway + Webapp for Railway, private over Tailscale" \
      org.opencontainers.image.licenses="MIT" \
      io.hermes.upstream-version="${HERMES_VERSION}"

# Writes the webapp section (enabled, host "::", port) into /opt/data/config.yaml.
# The gateway Webapp has no environment-variable overrides, so this must run
# on every boot before the gateway starts:
#   - as a cont-init step (s6 path, entrypoint is PID 1): it sorts after the
#     image's 01-hermes-setup (bootstrap + config migrations) and 015-supervise-perms,
#     and before 02-reconcile-profiles (which may start the gateway);
#   - from the CMD wrapper (fallback path when the runtime owns PID 1 and
#     cont-init.d never runs).
COPY railway-webapp-init.sh start.sh /opt/railway/
COPY cont-init.sh /etc/cont-init.d/016-railway-webapp
# Optional processor limit (HERMES_CPUS), applied by cont-init on each boot.
COPY cpu-limit.sh /opt/railway/
# Opt-in outbound tailnet access (TAILNET_ACCESS=on): sources only; cont-init
# installs or removes them on each boot.
COPY tailnet-init.sh /opt/railway/
COPY tailnet.py /opt/railway/tailnet/tailnet.py
COPY tailnet-ssh_config /opt/railway/tailnet/ssh_config
COPY tailnet-skill.md /opt/railway/tailnet/SKILL.md
RUN chmod 0755 /opt/railway/railway-webapp-init.sh /opt/railway/start.sh \
        /opt/railway/tailnet-init.sh /opt/railway/cpu-limit.sh \
        /etc/cont-init.d/016-railway-webapp
# Router for Hermes's own connections when TAILNET_ACCESS=on (s6-rc longrun, as
# the hermes user; stays down when off). It starts after cont-init, and the
# gateway (run by profile-gateways) and the dashboard start only once it listens
# (or once it gave up: see tailnet-router/run). The build fails here if the
# upstream s6-rc layout changes.
COPY tailnet-router/ /etc/s6-overlay/s6-rc.d/tailnet-router/
RUN set -e; cd /etc/s6-overlay/s6-rc.d; \
    mkdir tailnet-router/dependencies.d; \
    touch tailnet-router/dependencies.d/base tailnet-router/dependencies.d/legacy-cont-init \
        user/contents.d/tailnet-router \
        profile-gateways/dependencies.d/tailnet-router dashboard/dependencies.d/tailnet-router; \
    chmod 0755 tailnet-router/run tailnet-router/finish

# Webapp port (Desktop API: /api/status, /api/ws, /api/pty). Private network only.
EXPOSE 9120

# main-wrapper.sh sees an executable, drops to the hermes user (UID 10000) and
# runs it. start.sh then execs `hermes gateway run` (s6-supervised gateway with
# the cron scheduler and the Webapp listener).
CMD ["/opt/railway/start.sh"]
