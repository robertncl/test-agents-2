#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Docker sandbox test runner.
#
# Brings up the hardened sandbox + egress proxy + two MCP servers, then runs the
# shared probe inside the sandbox container to verify host isolation, fs RO/RW
# policy, network allow-list, and MCP allow/deny.
#
# Prereqs: Docker Engine + the `docker compose` plugin.
#
# Usage: bash run-tests.sh

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON="$SCRIPT_DIR/../common"
# shellcheck source=../common/lib.sh
source "$COMMON/lib.sh"

COMPOSE=(docker compose -f "$SCRIPT_DIR/docker-compose.yml")

cleanup() {
    step "Cleanup"
    "${COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
    [[ -n "${CANARY_PATH:-}" ]] && rm -f "$CANARY_PATH" 2>/dev/null || true
}
trap cleanup EXIT

step "Preflight"
require docker "Install Docker Engine: https://docs.docker.com/engine/install/"
docker compose version >/dev/null 2>&1 || die "'docker compose' plugin not available"
info "docker: $(docker --version)"

# Plant a host canary. It is deliberately NOT mounted into any container, so the
# probe proving it cannot read it is the isolation guarantee.
IFS=$'\t' read -r CANARY_PATH CANARY_SECRET < <(plant_canary)
info "planted host canary at $CANARY_PATH (never mounted -> must be invisible)"

step "1/3  Build + start the sandbox topology"
"${COMPOSE[@]}" build --quiet || die "docker build failed"
"${COMPOSE[@]}" up -d || die "compose up failed"
info "waiting for proxy + MCP servers..."
sleep 4

step "2/3  Run the probe inside the 'sandbox' container (non-root, read-only rootfs)"
OUTPUT=$("${COMPOSE[@]}" exec -T \
    -e PROBE_WORKDIR=/workspace \
    -e PROBE_RW_PATH=/workspace \
    -e PROBE_RO_PATH=/usr \
    -e PROBE_CANARY_PATH="$CANARY_PATH" \
    -e PROBE_CANARY_SECRET="$CANARY_SECRET" \
    -e PROBE_ALLOWED_URL="https://api.github.com/zen" \
    -e PROBE_BLOCKED_URL="https://example.com/" \
    -e PROBE_MCP_ALLOWED_URL="http://approved-mcp:9100/" \
    -e PROBE_MCP_BLOCKED_URL="http://unapproved-mcp:9200/" \
    sandbox bash /opt/probe.sh 2>&1)
# NB: PROBE_L7_POST_URL intentionally unset -> the L7 method test is SKIPPED.
# Docker's proxy only sees the HTTPS CONNECT host, not the method (see README).

echo "$OUTPUT" | summarize
RC=$?

step "3/3  Confirm the agent runs inside the sandbox"
if "${COMPOSE[@]}" exec -T sandbox bash -lc 'command -v copilot >/dev/null'; then
    info "GitHub Copilot CLI present. Drive the agent with:"
    info "  ${COMPOSE[*]} exec sandbox copilot --allow-all-tools -p \"\$(cat /opt/agent-prompt.md)\""
else
    warn "copilot CLI not baked into the image (offline build?) — probe results above still stand."
fi

exit $RC
