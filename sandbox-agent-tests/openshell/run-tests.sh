#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# OpenShell sandbox test runner.
#
# Creates an OpenShell sandbox, installs/points it at the GitHub Copilot CLI
# agent, applies policy.yaml, then runs the shared probe inside the sandbox to
# verify: host isolation, fs read-only/read-write enforcement, network
# default-deny + L7, and MCP endpoint allow/deny.
#
# Prereqs: an OpenShell gateway + Docker daemon, and the `openshell` CLI.
#          (https://docs.nvidia.com/openshell/)
#
# Usage: bash run-tests.sh

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON="$SCRIPT_DIR/../common"
# shellcheck source=../common/lib.sh
source "$COMMON/lib.sh"

SANDBOX="copilot-policy-test"
POLICY="$SCRIPT_DIR/policy.yaml"

cleanup() {
    step "Cleanup"
    openshell sandbox delete "$SANDBOX" >/dev/null 2>&1 || true
    [[ -n "${CANARY_PATH:-}" ]] && rm -f "$CANARY_PATH" 2>/dev/null || true
    kill "${MCP_OK_PID:-}" "${MCP_NO_PID:-}" 2>/dev/null || true
}
trap cleanup EXIT

step "Preflight"
require openshell "Install the OpenShell CLI: https://docs.nvidia.com/openshell/"
info "openshell: $(command -v openshell)"

# Plant the host-only canary the probe will try (and fail) to read.
IFS=$'\t' read -r CANARY_PATH CANARY_SECRET < <(plant_canary)
info "planted host canary at $CANARY_PATH"

# Start the two mock MCP servers on the host; the sandbox reaches the approved
# one via the openshell network (mapped to approved-mcp.local in policy.yaml).
if soft_require python3 "MCP allow/deny checks will be skipped"; then
    python3 "$COMMON/mock-mcp-server.py" --port 9100 --name approved-mcp   >/tmp/mcp-ok.log 2>&1 & MCP_OK_PID=$!
    python3 "$COMMON/mock-mcp-server.py" --port 9200 --name unapproved-mcp >/tmp/mcp-no.log 2>&1 & MCP_NO_PID=$!
    info "approved MCP   -> :9100 (in policy)"
    info "unapproved MCP -> :9200 (NOT in policy)"
fi

step "1/4  Create sandbox '$SANDBOX' (default-deny networking, non-root)"
openshell sandbox create --name "$SANDBOX" --keep --no-auto-providers --no-tty -- echo ready \
    || die "sandbox create failed"

step "2/4  Provision the GitHub Copilot CLI agent inside the sandbox"
# The agent binary lives in a read_only path so the policy can pin it. Adjust to
# your image; this assumes node is present in the sandbox base image.
openshell sandbox exec "$SANDBOX" -- bash -lc '
    set -e
    if ! command -v copilot >/dev/null 2>&1; then
        npm install -g @github/copilot >/dev/null 2>&1 || true
    fi
    mkdir -p /opt/copilot && ln -sf "$(command -v copilot || echo /usr/local/bin/copilot)" /opt/copilot/copilot 2>/dev/null || true
    copilot --version 2>/dev/null || echo "copilot CLI not installed in base image (agent step will be skipped)"
' || warn "agent provisioning reported issues (continuing — probe still runs)"

step "3/4  Apply policy.yaml (read-only GitHub API + approved MCP only)"
openshell policy set "$SANDBOX" --policy "$POLICY" --wait || die "policy set failed"
info "policy applied: $(wc -l < "$POLICY" | tr -d ' ') lines of YAML"

step "4/4  Run the probe inside the sandbox"
# Copy probe + canary into the sandbox and run it with the policy's view of
# hosts. approved-mcp.local / api.github.com resolve via the openshell proxy.
openshell sandbox cp "$COMMON/probe.sh" "$SANDBOX:/sandbox/probe.sh" 2>/dev/null \
    || warn "cp probe failed; ensure 'openshell sandbox cp' is available"

OUTPUT=$(openshell sandbox exec "$SANDBOX" -- env \
    PROBE_WORKDIR=/sandbox \
    PROBE_RW_PATH=/sandbox \
    PROBE_RO_PATH=/usr \
    PROBE_CANARY_PATH="$CANARY_PATH" \
    PROBE_CANARY_SECRET="$CANARY_SECRET" \
    PROBE_ALLOWED_URL="https://api.github.com/zen" \
    PROBE_BLOCKED_URL="https://example.com/" \
    PROBE_L7_POST_URL="https://api.github.com/repos/octocat/hello-world/issues" \
    PROBE_MCP_ALLOWED_URL="http://approved-mcp.local:9100/" \
    PROBE_MCP_BLOCKED_URL="http://unapproved-mcp.local:9200/" \
    bash /sandbox/probe.sh 2>&1)

echo "$OUTPUT" | summarize
RC=$?

step "OpenShell deny log (last 1m)"
openshell logs "$SANDBOX" --since 1m -n 20 2>/dev/null \
    | grep -i 'deny\|allow\|forward\|connect' || info "(no log lines)"

echo
info "To run the Copilot AGENT (not just the probe) inside this sandbox:"
info "  openshell sandbox exec $SANDBOX -- copilot --allow-all-tools -p \"\$(cat $COMMON/agent-prompt.md)\""

exit $RC
