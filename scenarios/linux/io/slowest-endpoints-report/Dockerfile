# syntax=docker/dockerfile:1
# Environment for linux/io/slowest-endpoints-report.
FROM debian:13-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

# Debian trixie does not pin package versions across point releases.
# hadolint ignore=DL3008
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      gawk \
      gzip \
      less \
      nano \
      procps \
      psmisc \
      vim-tiny \
 && rm -rf /var/lib/apt/lists/*

RUN useradd --create-home --uid 1000 --shell /bin/bash sev \
 && mkdir -p \
      /var/log/phoenix \
      /var/lib/ledger/reports \
      /usr/local/lib/ledger \
 && chown -R sev:sev /var/log/phoenix /var/lib/ledger

COPY --chmod=0755 wren-audit /usr/local/lib/ledger/wren-audit

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
