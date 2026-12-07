# syntax=docker/dockerfile:1
# Environment for __ID__. sev runs this image with the hardened baseline
# (non-root, no capabilities, no network) and starts the incident from
# setup.sh, so the image only provides tools and the fictional service.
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

RUN useradd --create-home --uid 1000 --shell /bin/bash sev \
 && mkdir -p /var/lib/__SVC__/status /var/log/__SVC__ /usr/local/lib/__SVC__ \
 && chown -R sev:sev /var/lib/__SVC__ /var/log/__SVC__

COPY --chmod=0755 __SVC__ /usr/local/lib/__SVC__/

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
