# https://developers.home-assistant.io/docs/apps/configuration#app-dockerfile
#
# THE DOCKERFILE IS THE SINGLE SOURCE OF TRUTH. build.yaml is gone: since
# Supervisor 2026.04.0 BUILD_FROM is no longer supplied, and the
# home-assistant/builder actions build straight from this file with BuildKit.
#
# Debian, not Alpine, on purpose: Alloy's journal source (loki.source.journal)
# reads the journal through libsystemd, which is glibc-linked. That library is
# what makes this add-on work at all, so it is installed by name below rather
# than relied on as a side effect of the base image.
#
# Pinned tag AND digest of the multi-arch index (amd64 + arm64): a tag can be
# repointed, a digest cannot. Renovate bumps both together as a content change,
# so a new base still passes through the e2e gate.
FROM ghcr.io/home-assistant/base-debian:trixie-2026.12.0@sha256:f64ce2354b2f73aedf2ee1530034adeb35de738bec88d30693c3c4ce36c7e9a9

# Renovate tracks this against grafana/alloy releases and bumps config.yaml's
# version in the same PR: the add-on version IS the Alloy version.
ARG ALLOY_VERSION="1.23.0"

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        bash \
        ca-certificates \
        curl \
        jq \
        libsystemd0 \
        openssl \
        unzip \
    && rm -rf /var/lib/apt/lists/*

# TARGETARCH comes from BuildKit (amd64 | arm64). The release archive is
# verified against Grafana's published SHA256SUMS before it is unpacked; a
# checksum mismatch or a missing entry fails the build. (Integrity, not
# authenticity: Grafana publishes no signature for the archive.) unzip is
# removed again afterwards; curl stays for the HEALTHCHECK, jq and bash for
# the config generator.
ARG TARGETARCH
RUN set -eux; \
    if [ -z "${TARGETARCH}" ]; then \
        echo "TARGETARCH is not set - build with Docker BuildKit." && exit 1; \
    fi; \
    case "${TARGETARCH}" in \
        amd64) asset="alloy-linux-amd64" ;; \
        arm64) asset="alloy-linux-arm64" ;; \
        *) echo "Unsupported TARGETARCH: ${TARGETARCH}" && exit 1 ;; \
    esac; \
    base="https://github.com/grafana/alloy/releases/download/v${ALLOY_VERSION}"; \
    cd /tmp; \
    curl -fsSL -o "${asset}.zip" "${base}/${asset}.zip"; \
    curl -fsSL -o SHA256SUMS "${base}/SHA256SUMS"; \
    grep -E " ${asset}\.zip$" SHA256SUMS > "${asset}.sha256"; \
    test -s "${asset}.sha256"; \
    sha256sum -c "${asset}.sha256"; \
    unzip -q "${asset}.zip" -d extract; \
    install -m 0755 "extract/${asset}" /usr/bin/alloy; \
    rm -rf "${asset}.zip" SHA256SUMS "${asset}.sha256" extract; \
    apt-get purge -y unzip; \
    /usr/bin/alloy --version

COPY rootfs /

# Docker runs this inside the container, so it works with the debug port
# unmapped on the host. When the app's Watchdog is on (it is off by default),
# the Supervisor restarts a container this reports unhealthy. A `watchdog:`
# URL in config.yaml would be a second probe of the same endpoint, polled by
# the Supervisor over the app network, so there is none. /-/ready and not
# /-/healthy: Grafana advises against restarting on component health, which
# a remote endpoint being down already fails.
HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
    CMD curl -fsS -o /dev/null http://127.0.0.1:12345/-/ready || exit 1

LABEL \
    org.opencontainers.image.title="Grafana Alloy for Home Assistant" \
    org.opencontainers.image.description="Ship the Home Assistant OS journal to Loki with Grafana Alloy" \
    org.opencontainers.image.source="https://github.com/dierochade/ha-addon-alloy" \
    org.opencontainers.image.licenses="MIT"
