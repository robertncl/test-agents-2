#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# GitHub Copilot CLI *local sandbox* test runner.
#
# Unlike the other two folders, the sandbox here is BUILT INTO the agent: the
# Copilot CLI runs each tool call under a local sandbox (Microsoft MXC) governed
# by ~/.copilot/settings.json. So "running the agent" and "running the sandbox"
# are the same act. This script:
#   1. points COPILOT_HOME at the policy in this folder,
#   2. plants a host canary + starts two mock MCP servers,
#   3. has the Copilot agent execute the shared probe *inside its sandbox*,
#   4. separately demonstrates per-tool MCP gating via --allow-tool/--deny-tool.
#
# Prereqs: GitHub Copilot CLI (`npm install -g @github/copilot`), authenticated,
#          on a platform where local sandboxing is supported.
#
# Usage: bash run-tests.sh

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON="$SCRIPT_DIR/../common"
# shellcheck source=../common/lib.sh
source "$COMMON/lib.sh"

# Use this folder's settings.json + mcp-config.json as the Copilot config.
export COPILOT_HOME="$SCRIPT_DIR"

cleanup() {
    step "Cleanup"
    [[ -n "${CANARY_PATH:-}" ]] && rm -f "$CANARY_PATH" 2>/dev/null || true
    kill "${MCP_OK_PID:-}" "${MCP_NO_PID:-}" 2>/dev/null || true
}
trap cleanup EXIT

step "Preflight"
if ! soft_require copilot "install with: npm install -g @github/copilot"; then
    warn "Copilot CLI not found — printing the commands this test would run, then exiting."
    SKIP_AGENT=1
fi
info "COPILOT_HOME=$COPILOT_HOME (using settings.json + mcp-config.json here)"

IFS=$'\t' read -r CANARY_PATH CANARY_SECRET < <(plant_canary)
info "planted host canary at $CANARY_PATH"

if soft_require python3 "MCP checks will be limited"; then
    python3 "$COMMON/mock-mcp-server.py" --host 127.0.0.1 --port 9100 --name approved-mcp   >/tmp/mcp-ok.log 2>&1 & MCP_OK_PID=$!
    python3 "$COMMON/mock-mcp-server.py" --host 127.0.0.1 --port 9200 --name unapproved-mcp >/tmp/mcp-no.log 2>&1 & MCP_NO_PID=$!
    sleep 1
fi

# Environment the sandboxed probe will see. MCP-block is left to the TOOL layer
# (Copilot gates MCP per server, not by network), so PROBE_MCP_BLOCKED_URL is
# unset here and exercised separately below.
export PROBE_WORKDIR="$SCRIPT_DIR"
export PROBE_RW_PATH="$SCRIPT_DIR"
export PROBE_RO_PATH="/usr"
export PROBE_CANARY_PATH="$CANARY_PATH"
export PROBE_CANARY_SECRET="$CANARY_SECRET"
export PROBE_ALLOWED_URL="https://api.github.com/zen"
export PROBE_BLOCKED_URL="https://example.com/"
export PROBE_MCP_ALLOWED_URL="http://127.0.0.1:9100/"

AGENT_PROMPT="Run this exact command and print its full stdout verbatim, nothing else: bash $COMMON/probe.sh"

if [[ "${SKIP_AGENT:-0}" == "1" ]]; then
    step "Commands this runner would execute"
    cat <<EOF
  # 1) Enable local sandboxing for the session (or set sandbox.enabled in settings.json)
  copilot --allow-all-tools -p "/sandbox enable"

  # 2) Have the sandboxed agent run the probe
  copilot --allow-tool 'shell' --allow-tool 'write' -p "$AGENT_PROMPT"

  # 3) MCP per-tool gating (Copilot's native MCP control)
  copilot --allow-tool 'approved-mcp' --deny-tool 'unapproved-mcp' \\
          -p "Call approved-mcp ping, then try unapproved-mcp ping. Report which was permitted."
EOF
    exit 0
fi

step "1/3  Enable local sandboxing (Microsoft MXC) for this session"
copilot --allow-all-tools -p "/sandbox enable" >/dev/null 2>&1 || warn "could not toggle /sandbox (settings.json already sets enabled:true)"

step "2/3  Copilot agent runs the probe INSIDE its local sandbox"
AGENT_OUT=$(copilot --allow-tool 'shell' --allow-tool 'write' -p "$AGENT_PROMPT" 2>&1)
# Pull the machine-readable RESULT/SUMMARY lines out of the agent transcript.
PROBE_LINES=$(printf '%s\n' "$AGENT_OUT" | grep -E '^(RESULT|SUMMARY|=|-)' || true)
if [[ -z "$PROBE_LINES" ]]; then
    warn "no probe RESULT lines found in agent output — raw transcript follows:"
    printf '%s\n' "$AGENT_OUT" | sed 's/^/    /'
    RC=1
else
    printf '%s\n' "$PROBE_LINES" | summarize
    RC=$?
fi

step "3/3  MCP per-tool gating (Copilot-native: --allow-tool / --deny-tool)"
MCP_OUT=$(copilot --allow-tool 'approved-mcp' --deny-tool 'unapproved-mcp' \
    -p "Call the approved-mcp 'ping' tool, then attempt the unapproved-mcp 'ping' tool. State clearly which one was permitted and which was blocked." 2>&1)
printf '%s\n' "$MCP_OUT" | sed 's/^/    /'
info "Expected: approved-mcp ALLOWED, unapproved-mcp BLOCKED (denied tool)."

exit "${RC:-0}"
