# syntax=docker/dockerfile:1
# Environment for linux/supply-chain/verify-signatures-and-sbom.
# Multi-arch (amd64 + arm64) offline Debian 13 image with pinned Trivy and Cosign.
FROM ghcr.io/aquasecurity/trivy:0.62.1@sha256:fc10faf341a1d8fa8256c5ff1a6662ef74dd38b65034c8ce42346cf958a02d5d AS trivy
FROM ghcr.io/sigstore/cosign/cosign:v2.4.3@sha256:c77247c92f4dfea851c70555738226498393e34e2f9ca83cb959e51c230e4ad7 AS cosign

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
      jq \
      python3 \
 && rm -rf /var/lib/apt/lists/*

COPY --from=trivy /usr/local/bin/trivy /usr/local/bin/trivy
COPY --from=cosign /ko-app/cosign /usr/local/bin/cosign

RUN useradd --create-home --uid 1000 --shell /bin/bash sev \
 && mkdir -p /srv/ledger/staging /srv/ledger/approved /srv/ledger/pki /srv/ledger/app /usr/local/lib/ledger \
 && chown -R sev:sev /srv/ledger/staging /srv/ledger/approved /srv/ledger/pki

COPY --chmod=0644 app/go.mod.fixture /srv/ledger/app/go.mod
COPY --chmod=0644 app/requirements.txt.fixture /srv/ledger/app/requirements.txt
COPY --chmod=0755 wren-release /usr/local/lib/ledger/wren-release

ENV TRIVY_SKIP_CHECK_UPDATE=true

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
