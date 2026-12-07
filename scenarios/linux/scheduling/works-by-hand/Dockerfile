# syntax=docker/dockerfile:1
# Environment for linux/scheduling/works-by-hand.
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

RUN useradd --create-home --uid 1000 --shell /bin/bash sev \
 && mkdir -p /etc/tickd/jobs.d /var/log/tickd /var/lib/tickd /var/lib/ledger/snapshots /usr/local/lib/tickd \
 && chown -R sev:sev /etc/tickd /var/log/tickd /var/lib/tickd /var/lib/ledger

COPY --chmod=0755 tickd /usr/local/lib/tickd/tickd
COPY --chmod=0755 phoenix-snapshot /usr/local/bin/phoenix-snapshot
COPY --chown=sev:sev --chmod=0644 phoenix-snapshot.job /etc/tickd/jobs.d/phoenix-snapshot.job
RUN ln -s /usr/local/lib/tickd/tickd /usr/local/bin/tickd

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
