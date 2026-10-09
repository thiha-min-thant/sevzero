# syntax=docker/dockerfile:1
# Environment for linux/process/gone-but-not-forgotten. sev runs this image
# with the hardened baseline (non-root, no capabilities, no network) and
# starts the incident from setup.sh.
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
 && mkdir -p /var/lib/phoenix-reconcile/run /var/lib/phoenix-reconcile/status /var/log/phoenix-reconcile /usr/local/lib/phoenix-reconcile \
 && chown -R sev:sev /var/lib/phoenix-reconcile /var/log/phoenix-reconcile

COPY --chmod=0755 phoenix-reconcile /usr/local/lib/phoenix-reconcile/

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
