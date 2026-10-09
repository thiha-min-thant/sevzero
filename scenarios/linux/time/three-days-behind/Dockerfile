# syntax=docker/dockerfile:1
# Environment for linux/time/three-days-behind. QA's time-travel kit is the
# distribution's libfaketime package; the fictional Ledger services are bash
# scripts. sev runs this image with the hardened baseline (non-root, no
# capabilities, no network) and starts the incident from setup.sh.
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
      faketime \
 && rm -rf /var/lib/apt/lists/*

RUN useradd --create-home --uid 1000 --shell /bin/bash sev \
 && mkdir -p /etc/ledger /var/lib/ledger/tokens /var/lib/ledger/status \
      /var/log/ledger /usr/local/lib/ledger \
 && chown -R sev:sev /etc/ledger /var/lib/ledger /var/log/ledger \
 && chmod 0750 /var/log/ledger

COPY --chmod=0755 phoenix-issuer phoenix-signer signer-run signer-supervise /usr/local/lib/ledger/

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
