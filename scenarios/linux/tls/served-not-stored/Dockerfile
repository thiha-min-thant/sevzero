# syntax=docker/dockerfile:1
# Environment for linux/tls/served-not-stored. sev runs this image with the
# hardened baseline (non-root, no capabilities, --network none: loopback
# only) and starts the incident from setup.sh, which also mints the
# session's PKI.
FROM debian:13-slim

# hadolint ignore=DL3008
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      procps \
      psmisc \
      lsof \
      less \
      vim-tiny \
      nano \
      openssl \
      socat \
      curl \
 && rm -rf /var/lib/apt/lists/*

RUN useradd --create-home --uid 1000 --shell /bin/bash sev \
 && mkdir -p /etc/ledger-gateway/tls /usr/local/lib/ledger-gateway \
 && chown -R sev:sev /etc/ledger-gateway

COPY --chmod=0755 ledger-gateway handle /usr/local/lib/ledger-gateway/

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
