# syntax=docker/dockerfile:1
# Environment for linux/process/runaway-logger. sev runs this image with the
# hardened baseline (non-root, no capabilities, no network) and starts the
# incident from setup.sh, so the image only provides tools and the agent.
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
 && rm -rf /var/lib/apt/lists/*

RUN useradd --create-home --uid 1000 --shell /bin/bash --groups adm sev \
 && mkdir -p /var/log/wren /usr/local/lib/wren \
 && chown sev:adm /var/log/wren \
 && chmod 0750 /var/log/wren

COPY --chmod=0755 wren-agent wren-supervise /usr/local/lib/wren/

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
