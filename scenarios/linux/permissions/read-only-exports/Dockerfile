# syntax=docker/dockerfile:1
# Environment for linux/permissions/read-only-exports. sev runs this image
# with the hardened baseline (non-root, no capabilities, no network) and
# starts the task from setup.sh, so the image only provides tools, the
# accounts and the two fictional programs.
FROM debian:13-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

# Debian trixie does not pin package versions across point releases.
# hadolint ignore=DL3008
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      acl \
      procps \
      psmisc \
      less \
      vim-tiny \
      nano \
 && rm -rf /var/lib/apt/lists/*

RUN useradd --create-home --uid 1000 --shell /bin/bash sev \
 && useradd --uid 2001 --shell /usr/sbin/nologin auditor \
 && useradd --uid 2002 --shell /usr/sbin/nologin intern \
 && mkdir -p /var/lib/ledger /usr/local/lib/ledger \
 && chown sev:sev /var/lib/ledger

COPY --chmod=0755 phoenix-reporter wren-soak /usr/local/lib/ledger/

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
