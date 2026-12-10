# Tailscale sidecar for hermes-agent-tailscale-railway.
#
# Official Tailscale image, unmodified except for a small entrypoint that
# renders the `tailscale serve` config and then execs the image's own
# containerboot (tailscaled --tun=userspace-networking + tailscale up + serve).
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
ENV TS_STATE_DIR=/var/lib/tailscale \
    TS_SOCKET=/var/run/tailscale/tailscaled.sock \
    TS_USERSPACE=true \
    TS_AUTH_ONCE=true \
    TS_ACCEPT_DNS=false \
    TS_ENABLE_HEALTH_CHECK=true \
    TS_LOCAL_ADDR_PORT=[::]:9002 \
    TS_SERVE_CONFIG=/run/hermes-ts/serve.json \
    TS_HOSTNAME=hermes

# /healthz for the Railway healthcheck (private network only).
EXPOSE 9002

ENTRYPOINT ["/usr/local/bin/hermes-ts-entrypoint"]
