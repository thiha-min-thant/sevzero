# syntax=docker/dockerfile:1
# Environment for linux/network/port-nobody-wrote-down. sev runs this image
# with the hardened baseline (non-root, no capabilities, --network none:
# loopback only) and starts the incident from setup.sh.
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
      iproute2 \
      socat \
      curl \
 && rm -rf /var/lib/apt/lists/*

RUN useradd --create-home --uid 1000 --shell /bin/bash sev \
 && mkdir -p /etc/phoenix-admin /usr/local/lib/phoenix-admin

COPY --chmod=0755 phoenix-admin handle /usr/local/lib/phoenix-admin/
COPY --chown=root:sev --chmod=0640 admin.conf /etc/phoenix-admin/admin.conf

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
