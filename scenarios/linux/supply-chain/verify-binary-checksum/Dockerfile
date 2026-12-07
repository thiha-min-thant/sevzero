# syntax=docker/dockerfile:1
# Environment for linux/supply-chain/verify-binary-checksum.
# Hardened Debian 13 image (--network none, non-root, multi-arch).
FROM debian:13-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

# Debian trixie does not pin package versions across point releases.
# hadolint ignore=DL3008
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      procps \
      psmisc \
      less \
      vim-tiny \
      nano \
 && rm -rf /var/lib/apt/lists/*

RUN useradd --create-home --uid 1000 --shell /bin/bash sev \
 && mkdir -p /opt/ledger/bin /opt/ledger/release /var/lib/ledger/releases /usr/local/lib/ledger

COPY --chmod=0755 phoenix-cli wren-ctl /tmp/release-stage/
COPY --chmod=0755 wren-audit /usr/local/lib/ledger/wren-audit

WORKDIR /tmp/release-stage
RUN set -eu; \
    touch -d '2026-04-01T00:00:00Z' phoenix-cli wren-ctl; \
    sha256sum phoenix-cli wren-ctl > /opt/ledger/release/SHA256SUMS; \
    chmod 0444 /opt/ledger/release/SHA256SUMS; \
    tar -czf /var/lib/ledger/releases/ledger-tools.tar.gz phoenix-cli wren-ctl; \
    chmod 0644 /var/lib/ledger/releases/ledger-tools.tar.gz; \
    cp -p phoenix-cli /opt/ledger/bin/phoenix-cli; \
    chown -R sev:sev /opt/ledger/bin; \
    touch -d '2026-04-01T00:00:00Z' /opt/ledger/bin/phoenix-cli; \
    rm -rf /tmp/release-stage

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
