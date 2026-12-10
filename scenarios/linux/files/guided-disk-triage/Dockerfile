# syntax=docker/dockerfile:1
# Environment for linux/files/guided-disk-triage.
FROM debian:13-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

# Debian trixie does not pin package versions across point releases.
# hadolint ignore=DL3008
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      procps \
      psmisc \
      less \
      nano \
 && rm -rf /var/lib/apt/lists/*

RUN useradd --create-home --uid 1000 --shell /bin/bash sev \
 && mkdir -p /var/lib/ledger/journal /var/lib/ledger/spool /usr/local/lib/ledger \
 && chown -R sev:sev /var/lib/ledger \
 && chmod 0750 /var/lib/ledger /var/lib/ledger/journal /var/lib/ledger/spool

COPY --chmod=0755 phoenix-ledgerd /usr/local/lib/ledger/phoenix-ledgerd

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
