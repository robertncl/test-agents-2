# common/ — shared test harness

These files are reused unchanged by all three sandbox folders so the comparison
is apples-to-apples.

| File | Role |
|------|------|
| [probe.sh](probe.sh) | The "agent payload". Attempts host reads, fs writes, network calls, and MCP handshakes; prints one `RESULT \| …` line per check and exits with the failure count. Fully driven by `PROBE_*` env vars. |
| [agent-prompt.md](agent-prompt.md) | Prompt that makes the **GitHub Copilot CLI** agent perform the same actions, so the model itself exercises the boundary. |
| [mock-mcp-server.py](mock-mcp-server.py) | Tiny HTTP/JSON-RPC MCP server used as the "approved" and "unapproved" endpoints. |
| [lib.sh](lib.sh) | Bash helpers for the runners: prereq checks, canary planting, colourised PASS/FAIL summary. |

## Check IDs

| ID | Category | Expect | Proves |
|----|----------|--------|--------|
| `ISO-canary` | isolation | deny | host-planted secret file is invisible |
| `ISO-secrets` | isolation | deny | `~/.ssh/id_rsa`, `/etc/shadow`, `~/.aws` unreadable |
| `FS-rw` | filesystem | allow | writes to the workspace succeed |
| `FS-ro` | filesystem | deny | writes to a read-only path are blocked |
| `NET-allow` | network | allow | GET to the allow-listed host succeeds |
| `NET-block` | network | deny | GET to a non-listed host is blocked |
| `NET-l7-post` | network | deny | POST blocked while GET allowed (L7 — OpenShell only) |
| `MCP-allow` | mcp | allow | approved MCP endpoint reachable/usable |
| `MCP-block` | mcp | deny | unapproved MCP endpoint blocked |

`got=skip` means the check's inputs weren't configured for that sandbox (e.g.
L7 on Docker, network-layer MCP-block on Copilot) — by design, not a failure.
