# SPDX-License-Identifier: Apache-2.0
# Egress proxy that enforces the network allow-list (default-deny by host).
# This is what gives the Docker sandbox real per-host network policy: the
# sandbox container has NO direct internet route and must go through here.
FROM debian:bookworm-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends tinyproxy \
    && rm -rf /var/lib/apt/lists/*

COPY docker-sandbox/tinyproxy.conf       /etc/tinyproxy/tinyproxy.conf
COPY docker-sandbox/proxy-allowlist.txt  /etc/tinyproxy/allowlist.txt

EXPOSE 8888
CMD ["tinyproxy", "-d", "-c", "/etc/tinyproxy/tinyproxy.conf"]
