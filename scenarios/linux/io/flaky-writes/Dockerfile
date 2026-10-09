# syntax=docker/dockerfile:1
# Environment for linux/io/flaky-writes. sev runs this image with the
# hardened baseline (non-root, no capabilities, no network) and starts the
# incident from setup.sh; the image only provides the tools, the exporter
# with its launcher, and the resilience team's fault-injection kit.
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
      fiu-utils \
      strace \
 && rm -rf /var/lib/apt/lists/*

RUN useradd --create-home --uid 1000 --shell /bin/bash sev \
 && mkdir -p /var/lib/ledger/export /var/log/ledger /usr/local/lib/ledger \
 && chown sev:sev /var/lib/ledger/export /var/log/ledger \
 && chmod 0750 /var/log/ledger

COPY --chmod=0755 phoenix-export start-export /usr/local/lib/ledger/

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
