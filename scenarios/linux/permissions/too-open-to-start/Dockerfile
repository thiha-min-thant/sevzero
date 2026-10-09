# syntax=docker/dockerfile:1
# Environment for linux/permissions/too-open-to-start.
FROM debian:13-slim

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
 && mkdir -p /etc/ledger /var/log/ledger /var/lib/ledger/status /usr/local/lib/ledger \
 && chown -R sev:sev /etc/ledger /var/log/ledger /var/lib/ledger

COPY --chmod=0755 phoenix-api /usr/local/lib/ledger/
# The configuration push wrote the file with the tool's default mode.
COPY --chown=sev:sev --chmod=0644 credentials.ini /etc/ledger/credentials.ini

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
