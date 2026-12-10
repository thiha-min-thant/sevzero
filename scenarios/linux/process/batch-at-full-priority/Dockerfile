# syntax=docker/dockerfile:1
# Environment for linux/process/batch-at-full-priority. sev runs this image with the hardened baseline
# (non-root, no capabilities, no network) and starts the incident from
# setup.sh, so the image only provides tools, the API and the batch.
FROM debian:13-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

# Debian trixie does not pin package versions across point releases in a
# way that is useful here; the image is rebuilt from scratch on every change.
# hadolint ignore=DL3008
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      procps \
      psmisc \
      lsof \
      less \
      vim-tiny \
      nano \
      stress-ng \
 && rm -rf /var/lib/apt/lists/*

RUN useradd --create-home --uid 1000 --shell /bin/bash sev \
 && mkdir -p /var/lib/ledger/status /var/lib/ledger/batch /var/log/ledger /usr/local/lib/ledger \
 && chown sev:sev /var/lib/ledger/status /var/lib/ledger/batch /var/log/ledger \
 && chmod 0750 /var/log/ledger

COPY --chmod=0755 phoenix-api wren-soak /usr/local/lib/ledger/
# The wrapper is the trainee's to edit; the programs it starts are not.
COPY --chown=sev:sev --chmod=0755 ledger-batch /usr/local/bin/ledger-batch
RUN chown sev:sev /usr/local/bin

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
