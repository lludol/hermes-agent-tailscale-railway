# Tailscale sidecar for hermes-agent-tailscale-railway.
#
# Official Tailscale image, unmodified except for a small entrypoint: it execs
# the image's own containerboot (tailscaled --tun=userspace-networking +
# tailscale up), prints the login link on first boot, then runs
# `tailscale serve` to expose Hermes over HTTPS on the node's ts.net name.
#
# Bump both values together. The digest is the multi-arch index digest of the
# tag on Docker Hub. Note: Tailscale's Docker `stable` tag can lag behind the
# latest stable GitHub release; pin the release tag explicitly.
ARG TS_VERSION=v1.106.4
ARG TS_DIGEST=sha256:f35eb2bb8142b452a8f3bd04b163406200c3a28cb11437b539efdec9bad23a9c

FROM tailscale/tailscale:${TS_VERSION}@${TS_DIGEST}

ARG TS_VERSION
LABEL org.opencontainers.image.title="hermes-agent-tailscale-railway (tailscale)" \
      org.opencontainers.image.description="Tailscale userspace node exposing Hermes over tailscale serve" \
      org.opencontainers.image.licenses="MIT" \
      io.tailscale.upstream-version="${TS_VERSION}"

COPY entrypoint.sh /usr/local/bin/hermes-ts-entrypoint
RUN chmod 0755 /usr/local/bin/hermes-ts-entrypoint

# Defaults for containerboot; every one can be overridden with a Railway variable.
# TS_BOOT_TIMEOUT: how long `tailscale up` waits for the login link to be used
# (containerboot default 60s would restart the container and issue a new link
# every minute). Matches the 30-minute Railway healthcheck window.
# TS_DEBUG_MTU: Railway drops UDP packets above ~1280 bytes on the direct
# path. With Tailscale's default 1280 MTU (1360 on the wire), pings and small
# requests work but TLS handshakes and page loads stall. 1200 keeps every
# packet within 1280 bytes on the wire.
ENV TS_STATE_DIR=/var/lib/tailscale \
    TS_SOCKET=/var/run/tailscale/tailscaled.sock \
    TS_USERSPACE=true \
    TS_AUTH_ONCE=true \
    TS_BOOT_TIMEOUT=30m \
    TS_DEBUG_MTU=1200 \
    TS_ACCEPT_DNS=false \
    TS_ENABLE_HEALTH_CHECK=true \
    TS_LOCAL_ADDR_PORT=[::]:9002 \
    TS_HOSTNAME=hermes

# /healthz for the Railway healthcheck (private network only).
EXPOSE 9002

ENTRYPOINT ["/usr/local/bin/hermes-ts-entrypoint"]
