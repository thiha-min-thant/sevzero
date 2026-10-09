# syntax=docker/dockerfile:1
# Environment for linux/disk/phantom-space.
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
 && rm -rf /var/lib/apt/lists/*

RUN useradd --create-home --uid 1000 --shell /bin/bash sev \
 && mkdir -p /var/log/ledger /usr/local/lib/ledger \
 && chown sev:sev /var/log/ledger \
 && chmod 0750 /var/log/ledger

COPY --chmod=0755 phoenix-audit /usr/local/lib/ledger/

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
