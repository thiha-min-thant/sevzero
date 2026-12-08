# syntax=docker/dockerfile:1
# Environment for linux/process/guided-first-triage.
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
 && mkdir -p /var/lib/ledger /var/log/wren /usr/local/lib/ledger /usr/local/lib/wren \
 && chown sev:sev /var/lib/ledger /var/log/wren \
 && chmod 0750 /var/lib/ledger /var/log/wren

COPY --chmod=0755 phoenix-worker /usr/local/lib/ledger/phoenix-worker
COPY --chmod=0755 wren-burn /usr/local/lib/wren/wren-burn

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
