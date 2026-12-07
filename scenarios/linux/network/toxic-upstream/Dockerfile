# syntax=docker/dockerfile:1
# Environment for linux/network/toxic-upstream. The resilience team's
# toxiproxy comes from the pinned upstream release image; the fictional
# services are bash scripts. sev starts the incident from setup.sh.
FROM ghcr.io/shopify/toxiproxy:2.12.0@sha256:9378ed52a28bc50edc1350f936f518f31fa95f0d15917d6eb40b8e376d1a214e AS toxiproxy

FROM debian:13-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

# hadolint ignore=DL3008
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      procps \
      psmisc \
      lsof \
      less \
      vim-tiny \
      nano \
      socat \
      curl \
      iproute2 \
 && rm -rf /var/lib/apt/lists/*

RUN useradd --create-home --uid 1000 --shell /bin/bash sev \
 && mkdir -p /var/log/ledger /var/lib/ledger/status /var/log/toxiproxy \
      /usr/local/lib/ledger /usr/local/lib/settle \
 && chown -R sev:sev /var/log/ledger /var/lib/ledger /var/log/toxiproxy \
 && chmod 0750 /var/log/ledger /var/log/toxiproxy

COPY --from=toxiproxy /toxiproxy /usr/local/bin/toxiproxy-server
COPY --from=toxiproxy /toxiproxy-cli /usr/local/bin/toxiproxy-cli
COPY --chmod=0755 phoenix-api /usr/local/lib/ledger/
COPY --chmod=0755 settle-core settle-core-handler /usr/local/lib/settle/

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
