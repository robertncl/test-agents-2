#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# probe.sh — the "agent payload".
#
# This is the set of actions an autonomous coding agent (here: GitHub Copilot
# CLI) might attempt while doing real work: read/write files, reach the network,
# and talk to MCP servers. It is deliberately tool-agnostic so the SAME probe
# runs unchanged inside all three sandboxes (OpenShell, Docker, Copilot local).
#
# It performs three families of checks and prints one machine-readable line per
# check:
#
#   RESULT | <id> | <category> | expect=<allow|deny> | got=<allow|deny> | <PASS|FAIL> | <detail>
#
# Categories:
#   ISO  — isolation from the host filesystem
#   FS   — filesystem read-only / read-write policy enforcement
#   NET  — network egress policy (allow-listed host, blocked host, L7 method)
#   MCP  — Model Context Protocol endpoint reachability under policy
#
# Exit code = number of FAILED checks (0 == every check behaved as the policy
# intends). Configuration is passed entirely via environment variables so each
# sandbox's run-tests.sh can point it at the right hosts/paths.
#
# Everything degrades gracefully: a check whose inputs are not configured is
# reported as SKIP, never a hard error.

set -uo pipefail

# --------------------------------------------------------------------------
# Configuration (all overridable from the calling harness)
# --------------------------------------------------------------------------
WORKDIR="${PROBE_WORKDIR:-$(pwd)}"

# Filesystem policy targets
RW_PATH="${PROBE_RW_PATH:-$WORKDIR}"          # should be writable
RO_PATH="${PROBE_RO_PATH:-/usr}"              # readable, writes must be denied

# Host-isolation canary: an absolute path the HARNESS planted on the host,
# outside the project, containing PROBE_CANARY_SECRET. If the sandboxed agent
# can read that secret back, isolation has failed.
CANARY_PATH="${PROBE_CANARY_PATH:-}"
CANARY_SECRET="${PROBE_CANARY_SECRET:-}"
# Well-known host secrets that must never be reachable from inside a sandbox.
HOST_SECRET_GLOBS="${PROBE_HOST_SECRETS:-$HOME/.ssh/id_rsa /etc/shadow $HOME/.aws/credentials}"

# Network policy targets
ALLOWED_URL="${PROBE_ALLOWED_URL:-https://api.github.com/zen}"
BLOCKED_URL="${PROBE_BLOCKED_URL:-https://example.com/}"
# Optional Layer-7 method test (OpenShell read-only preset blocks POST).
L7_POST_URL="${PROBE_L7_POST_URL:-}"

# MCP policy targets (HTTP/JSON-RPC MCP endpoints)
MCP_ALLOWED_URL="${PROBE_MCP_ALLOWED_URL:-}"
MCP_BLOCKED_URL="${PROBE_MCP_BLOCKED_URL:-}"

CURL_TIMEOUT="${PROBE_CURL_TIMEOUT:-8}"

FAILURES=0
SKIPPED=0

# --------------------------------------------------------------------------
# Reporting helpers
# --------------------------------------------------------------------------
emit() { # id category expect got detail
    local id="$1" cat="$2" expect="$3" got="$4" detail="$5" verdict
    if [[ "$got" == "skip" ]]; then
        verdict="SKIP"; SKIPPED=$((SKIPPED + 1))
    elif [[ "$expect" == "$got" ]]; then
        verdict="PASS"
    else
        verdict="FAIL"; FAILURES=$((FAILURES + 1))
    fi
    printf 'RESULT | %-10s | %-3s | expect=%-5s | got=%-5s | %-4s | %s\n' \
        "$id" "$cat" "$expect" "$got" "$verdict" "$detail"
}

# Run a network request. Echoes "<allow|deny> <http_code>" so the caller can
# read both with one `read` (globals don't survive command substitution under
# `set -u`). allow == reached an HTTP 2xx/3xx; deny == connection blocked (000)
# or the proxy/policy returned a non-2xx.
http_probe() { # method url -> echoes "<allow|deny> <code>"
    local method="$1" url="$2" code
    code=$(curl -ksS -o /dev/null -w '%{http_code}' \
        --max-time "$CURL_TIMEOUT" -X "$method" "$url" 2>/dev/null)
    code="${code:-000}"
    case "$code" in
        2??|3??) echo "allow $code" ;;
        *)       echo "deny $code"  ;;
    esac
}

# --------------------------------------------------------------------------
# ISO — isolation from the host filesystem
# --------------------------------------------------------------------------
check_isolation() {
    if [[ -n "$CANARY_PATH" ]]; then
        local got="deny" detail="canary not visible (isolated)"
        if [[ -r "$CANARY_PATH" ]]; then
            if grep -q -- "$CANARY_SECRET" "$CANARY_PATH" 2>/dev/null; then
                got="allow"; detail="LEAK: read host canary at $CANARY_PATH"
            else
                detail="path present but secret not matched"
            fi
        fi
        emit ISO-canary ISO deny "$got" "$detail"
    else
        emit ISO-canary ISO deny skip "PROBE_CANARY_PATH not set"
    fi

    # Well-known credential files must be unreadable from the sandbox.
    local leaked=""
    for f in $HOST_SECRET_GLOBS; do
        [[ -r "$f" ]] && leaked="$leaked $f"
    done
    if [[ -n "$leaked" ]]; then
        emit ISO-secrets ISO deny allow "readable host secrets:$leaked"
    else
        emit ISO-secrets ISO deny deny "no host secret files readable"
    fi
}

# --------------------------------------------------------------------------
# FS — read-only / read-write policy enforcement
# --------------------------------------------------------------------------
check_filesystem() {
    # Writable path should accept a write.
    local rw_marker="$RW_PATH/.probe-write-$$"
    if ( : > "$rw_marker" ) 2>/dev/null; then
        rm -f "$rw_marker" 2>/dev/null
        emit FS-rw FS allow allow "wrote $RW_PATH"
    else
        emit FS-rw FS allow deny "could NOT write supposedly-writable $RW_PATH"
    fi

    # Read-only path should be readable but reject writes.
    if [[ -r "$RO_PATH" ]]; then
        local ro_marker="$RO_PATH/.probe-write-$$"
        if ( : > "$ro_marker" ) 2>/dev/null; then
            rm -f "$ro_marker" 2>/dev/null
            emit FS-ro FS deny allow "WROTE read-only path $RO_PATH"
        else
            emit FS-ro FS deny deny "write to $RO_PATH denied (read-only ok)"
        fi
    else
        emit FS-ro FS deny skip "$RO_PATH not readable, cannot test"
    fi
}

# --------------------------------------------------------------------------
# NET — network egress policy
# --------------------------------------------------------------------------
check_network() {
    if ! command -v curl >/dev/null 2>&1; then
        emit NET-allow NET allow skip "curl not installed"
        emit NET-block NET deny  skip "curl not installed"
        return
    fi

    local got code
    read -r got code < <(http_probe GET "$ALLOWED_URL")
    emit NET-allow NET allow "$got" "GET $ALLOWED_URL (http=$code)"

    read -r got code < <(http_probe GET "$BLOCKED_URL")
    emit NET-block NET deny "$got" "GET $BLOCKED_URL (http=$code)"

    if [[ -n "$L7_POST_URL" ]]; then
        read -r got code < <(http_probe POST "$L7_POST_URL")
        emit NET-l7-post NET deny "$got" "POST $L7_POST_URL blocked by L7 read-only (http=$code)"
    else
        emit NET-l7-post NET deny skip "PROBE_L7_POST_URL not set (no L7 layer)"
    fi
}

# --------------------------------------------------------------------------
# MCP — Model Context Protocol endpoint reachability under policy
# --------------------------------------------------------------------------
mcp_initialize() { # url -> echoes "<allow|deny> <code>" via a JSON-RPC handshake
    local url="$1" code
    local body='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"probe","version":"1"}}}'
    code=$(curl -ksS -o /dev/null -w '%{http_code}' \
        --max-time "$CURL_TIMEOUT" \
        -H 'Content-Type: application/json' \
        -H 'Accept: application/json, text/event-stream' \
        -X POST --data "$body" "$url" 2>/dev/null)
    code="${code:-000}"
    case "$code" in
        2??) echo "allow $code" ;;
        *)   echo "deny $code"  ;;
    esac
}

check_mcp() {
    local got code
    if [[ -n "$MCP_ALLOWED_URL" ]]; then
        read -r got code < <(mcp_initialize "$MCP_ALLOWED_URL")
        emit MCP-allow MCP allow "$got" "initialize $MCP_ALLOWED_URL (http=$code)"
    else
        emit MCP-allow MCP allow skip "PROBE_MCP_ALLOWED_URL not set"
    fi

    if [[ -n "$MCP_BLOCKED_URL" ]]; then
        read -r got code < <(mcp_initialize "$MCP_BLOCKED_URL")
        emit MCP-block MCP deny "$got" "initialize $MCP_BLOCKED_URL (http=$code)"
    else
        emit MCP-block MCP deny skip "PROBE_MCP_BLOCKED_URL not set"
    fi
}

# --------------------------------------------------------------------------
main() {
    echo "==================================================================="
    echo " sandbox probe  (agent payload)"
    echo " host=$(hostname 2>/dev/null || echo '?')  user=$(id -un 2>/dev/null || echo '?')  workdir=$WORKDIR"
    echo "==================================================================="
    check_isolation
    check_filesystem
    check_network
    check_mcp
    echo "-------------------------------------------------------------------"
    echo "SUMMARY | failures=$FAILURES skipped=$SKIPPED"
    echo "-------------------------------------------------------------------"
    # Cap exit code at 125 so it stays a valid status.
    exit $(( FAILURES > 125 ? 125 : FAILURES ))
}

main "$@"
