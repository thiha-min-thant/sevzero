# syntax=docker/dockerfile:1
# Environment for linux/dns/name-not-found. The scenario declares the root
# privilege because the fix lives in /etc.
FROM debian:13-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

# hadolint ignore=DL3008
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      procps \
      psmisc \
      less \
      vim-tiny \
      nano \
 && rm -rf /var/lib/apt/lists/*

# Someone "simplified" the name service switch during a template cleanup.
RUN sed -i 's/^hosts:.*/hosts: dns/' /etc/nsswitch.conf \
 && useradd --create-home --uid 1000 --shell /bin/bash sev \
 && mkdir -p /var/log/ledger /var/lib/ledger/status /usr/local/lib/ledger

COPY --chmod=0755 phoenix-api /usr/local/lib/ledger/

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
