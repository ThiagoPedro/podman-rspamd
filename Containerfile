# syntax=docker/dockerfile:1
# podman-rspamd — metadata-only OCI derivative of the official Rspamd image.
#
# Runtime payload is NOT modified: the official Debian-based Rspamd 4.3.5 image
# is pinned by digest and used as-is. Only OCI labels are added so the derived
# image has a stable project identity that can be pinned by digest and verified
# against images/rspamd/image.lock. No packages are installed, no user, entrypoint,
# command, environment, port or layer is changed, and Redis/Unbound are never
# embedded in this image.
#
# Build through scripts/build-rspamd-image.sh (or `make image`) so the recipe
# label and build timestamp match the lock. A bare `podman build` without the
# PODMAN_RSPAMD_RECIPE_SHA256 build argument will not match the lock.
ARG RSPAMD_BASE=docker.io/rspamd/rspamd@sha256:1a6c426af1f1c3fa61f1e5d9e46d31ddda49b98dce0508a3811220b0b481ecf7
FROM ${RSPAMD_BASE}

ARG PODMAN_RSPAMD_VERSION=4.3.5-r04
ARG PODMAN_RSPAMD_REVISION=R04
ARG PODMAN_RSPAMD_CREATED=2026-12-28T00:00:00Z
ARG PODMAN_RSPAMD_RECIPE_SHA256=unknown

LABEL org.opencontainers.image.title="podman-rspamd" \
      org.opencontainers.image.description="Rspamd 4.3.5 anti-spam engine for rootless Podman: metadata-only derivative of the official Debian-based rspamd/rspamd image; Redis and Unbound are separate containers" \
      org.opencontainers.image.version="${PODMAN_RSPAMD_VERSION}" \
      org.opencontainers.image.revision="${PODMAN_RSPAMD_REVISION}" \
      org.opencontainers.image.created="${PODMAN_RSPAMD_CREATED}" \
      org.opencontainers.image.source="https://github.com/ThiagoPedro/podman-rspamd" \
      org.opencontainers.image.documentation="https://github.com/ThiagoPedro/podman-rspamd/blob/main/README.md" \
      org.opencontainers.image.vendor="podman-rspamd contributors" \
      org.opencontainers.image.licenses="Apache-2.0" \
      io.github.thiagopedro.podman-rspamd.revision="${PODMAN_RSPAMD_REVISION}" \
      io.github.thiagopedro.podman-rspamd.base-image="docker.io/rspamd/rspamd@sha256:1a6c426af1f1c3fa61f1e5d9e46d31ddda49b98dce0508a3811220b0b481ecf7" \
      io.github.thiagopedro.podman-rspamd.recipe-sha256="${PODMAN_RSPAMD_RECIPE_SHA256}"

# No RUN, COPY, config or secret is added. Redis and Unbound are separate
# containers on the private Podman network (see quadlet/ and docs/ARCHITECTURE.md).
