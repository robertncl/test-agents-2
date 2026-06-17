# SPDX-License-Identifier: Apache-2.0
# Agent sandbox image: GitHub Copilot CLI + the shared probe.
# Build context is the parent `sandbox-agent-tests/` dir so we can COPY common/.
FROM node:20-bookworm-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends curl ca-certificates python3 \
    && rm -rf /var/lib/apt/lists/*

# Install the GitHub Copilot CLI agent. Allowed to fail at build time (e.g.
# offline / no token) — the probe still runs and the agent step is skipped.
RUN npm install -g @github/copilot || echo "WARN: copilot CLI not installed at build"

# Non-root agent user. Combined with --cap-drop ALL and --no-new-privileges in
# compose, the agent cannot escalate.
RUN useradd --create-home --uid 10001 agent

COPY common/probe.sh           /opt/probe.sh
COPY common/mock-mcp-server.py /opt/mock-mcp-server.py
COPY common/agent-prompt.md    /opt/agent-prompt.md
RUN chmod +x /opt/probe.sh /opt/mock-mcp-server.py

WORKDIR /workspace
USER agent
CMD ["sleep", "infinity"]
