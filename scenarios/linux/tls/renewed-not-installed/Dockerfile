# syntax=docker/dockerfile:1
# Environment for linux/tls/renewed-not-installed. sev runs this image with the hardened baseline
# (non-root, no capabilities, --network none: loopback only) and starts the
# incident from setup.sh, which also mints the session's PKI.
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
      openssl \
      socat \
      curl \
 && rm -rf /var/lib/apt/lists/*

RUN useradd --create-home --uid 1000 --shell /bin/bash sev \
 && mkdir -p /etc/phoenix-gateway/tls /etc/phoenix-reporter \
      /var/lib/phoenix-reporter/status /var/log/phoenix-reporter /var/lib/wren-certd/staged /var/log/wren-certd \
      /usr/local/lib/phoenix-gateway /usr/local/lib/phoenix-reporter \
 && chown -R sev:sev /var/lib/wren-certd /var/log/wren-certd /etc/phoenix-gateway /etc/phoenix-reporter /var/lib/phoenix-reporter /var/log/phoenix-reporter

COPY --chmod=0755 phoenix-gateway handle /usr/local/lib/phoenix-gateway/
COPY --chmod=0755 phoenix-reporter /usr/local/lib/phoenix-reporter/

USER sev
WORKDIR /home/sev
CMD ["sleep", "infinity"]
