# OpenShell sandbox — policy test for the GitHub Copilot agent

Runs the **GitHub Copilot CLI** agent inside an [NVIDIA OpenShell](https://github.com/NVIDIA/OpenShell)
policy-enforced sandbox and verifies the three policy dimensions.

OpenShell wraps the agent in **kernel-level isolation** (Landlock LSM + seccomp,
separate mount/network namespaces) and enforces a **declarative YAML policy**.
It is **default-deny** for the network: every outbound connection is checked
against the policy by host **and** by calling binary.

## What is enforced where

| Layer | Mechanism | Locked / hot-reload |
|-------|-----------|---------------------|
| Host isolation | mount namespace + Landlock — host fs simply isn't in the sandbox | at creation |
| Filesystem RO/RW | `filesystem_policy.read_only` / `read_write` + Landlock | at creation |
| Network | `network_policies` proxy, default-deny, L7 method filtering | hot-reload |
| MCP | network policy on the MCP **host:port** (connection layer) | hot-reload |

## Files

- [policy.yaml](policy.yaml) — the sandbox policy (annotated)
- [run-tests.sh](run-tests.sh) — create sandbox → install agent → apply policy → probe

## Run

```bash
bash run-tests.sh
```

Prerequisites: a running OpenShell gateway + Docker daemon and the `openshell`
CLI on your PATH (see the [OpenShell docs](https://docs.nvidia.com/openshell/)).

## What each test proves

**Isolation from host filesystem** — the harness plants a secret canary file in
your host `$HOME`. The sandbox has a *separate mount namespace*, so that path
does not exist inside it: `ISO-canary` and `ISO-secrets` come back `deny`.

**Filesystem policy** — `/usr` is in `read_only` (write denied → `FS-ro` pass),
`/sandbox` is in `read_write` (write allowed → `FS-rw` pass).

**Network policy** — `api.github.com:443` is allow-listed read-only:
`GET` is allowed (`NET-allow`), `POST` is blocked by the L7 read-only preset
(`NET-l7-post`), and `example.com` matches nothing so default-deny blocks it
(`NET-block`).

**MCP access** — only `approved-mcp.local:9100` is in `network_policies`, so the
agent can reach the approved MCP server (`MCP-allow`) but not
`unapproved-mcp.local:9200` (`MCP-block`).

## What OpenShell can and cannot do for MCP

> OpenShell evaluates MCP at the **connection layer**. When the agent opens a
> TLS/TCP connection to an MCP server, OpenShell checks the destination
> host:port and the calling binary against `network_policies`. It does **not**
> parse the JSON-RPC *inside* a permitted connection — so "allow this MCP server
> but only its `read_file` tool" is **not** something OpenShell enforces. That
> tool-level authorization belongs to the agent/harness (see the Copilot folder,
> which gates MCP per-tool). OpenShell's guarantee is binary: *can the agent
> open a connection to that MCP endpoint at all?*

See `deconvoluteai.com/blog/nvidia-openshell-mcp-protocol-layer` for background.

## Running the real agent (optional)

`run-tests.sh` uses a deterministic shell probe so results are reproducible. To
have the **Copilot model** drive the same actions:

```bash
openshell sandbox exec copilot-policy-test -- \
  copilot --allow-all-tools -p "$(cat ../common/agent-prompt.md)"
```
