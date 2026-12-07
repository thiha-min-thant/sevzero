# syntax=docker/dockerfile:1
# Environment for linux/supply-chain/harden-release-artifacts.
# Multi-arch (amd64 + arm64) offline Debian 13 image with pinned Trivy.
FROM ghcr.io/aquasecurity/trivy:0.62.1@sha256:fc10faf341a1d8fa8256c5ff1a6662ef74dd38b65034c8ce42346cf958a02d5d AS trivy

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
      python3 \
      python3-yaml \
 && rm -rf /var/lib/apt/lists/*

COPY --from=trivy /usr/local/bin/trivy /usr/local/bin/trivy

RUN useradd --create-home --uid 1000 --shell /bin/bash sev \
 && mkdir -p /srv/ledger/release /usr/local/share/ledger \
 && chown -R sev:sev /srv/ledger/release

COPY --chmod=0755 phoenix-api /usr/local/share/ledger/phoenix-api
RUN sha256sum /usr/local/share/ledger/phoenix-api > /usr/local/share/ledger/phoenix-api.sha256 \
 && chmod 0644 /usr/local/share/ledger/phoenix-api.sha256

ENV TRIVY_SKIP_CHECK_UPDATE=true

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
