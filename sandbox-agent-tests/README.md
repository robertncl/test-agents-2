# Sandbox agent policy tests

Test scripts — modeled on NVIDIA OpenShell's
[`examples/sandbox-policy-quickstart`](https://github.com/NVIDIA/OpenShell/tree/main/examples/sandbox-policy-quickstart)
— that run the **GitHub Copilot CLI agent** inside three different sandboxes and
verify the same three policy guarantees in each:

1. **Isolation** from the host PC filesystem
2. **Policy control** over filesystem and network access
3. **Policy control** over MCP (Model Context Protocol) access

Each sandbox gets its own folder with the vendor's real policy format, a runner,
and a README. A shared, tool-agnostic [probe](common/probe.sh) (the "agent
payload") runs unchanged in all three so results are directly comparable.

```
sandbox-agent-tests/
├── common/                  # shared probe, agent prompt, mock MCP server, helpers
├── openshell/               # NVIDIA OpenShell  — policy.yaml + run-tests.sh
├── docker-sandbox/          # Docker + egress proxy — compose + run-tests.sh
└── copilot-local-sandbox/   # Copilot's built-in MXC sandbox — settings.json + run-tests.sh
```

## Quick start

Each folder is self-contained:

```bash
cd openshell            && bash run-tests.sh     # needs openshell CLI + Docker
cd docker-sandbox       && bash run-tests.sh     # needs Docker + compose plugin
cd copilot-local-sandbox && bash run-tests.sh    # needs authenticated `copilot`
```

Every runner: plants a host **canary**, starts two **mock MCP servers** (approved
/ unapproved), launches the sandbox, runs the probe inside it, and prints a
colour-coded PASS/FAIL summary. Missing prerequisites degrade to clear `SKIP`s
rather than hard errors.

## How the three sandboxes enforce policy

| Dimension | OpenShell | Docker sandbox | Copilot local |
|-----------|-----------|----------------|---------------|
| **Isolation tech** | Landlock + seccomp, separate mount/net namespaces | container namespaces, `read_only` rootfs, `cap_drop ALL` | Microsoft MXC, per tool call |
| **Filesystem policy** | `filesystem_policy.read_only` / `read_write` (locked at creation) | RO rootfs + writable volumes/tmpfs | `sandbox.filesystem.rules[]` |
| **Network policy** | proxy, **default-deny**, host + **L7 method** filtering, hot-reload | egress proxy allow-list + `internal` network | `sandbox.network.hostRules[]` |
| **MCP control** | connection layer — host:port in `network_policies` | network reachability (attach vs not) | **per-tool** `--allow-tool` / `--deny-tool` |
| **Boundary** | external to agent | external to agent | inside the agent |
| **L7 method block** | ✅ native | ⚠️ not without TLS MITM | ⚠️ host-level |

### The key insight about MCP

The three tools control MCP at **different layers**, and none of them inspect
MCP tool *arguments* by default:

- **OpenShell** allows/denies the *connection* to an MCP server's host:port. It
  does not parse the JSON-RPC inside a permitted TLS tunnel — so it can't say
  "this server, but only its read tools."
- **Docker** decides MCP access by *network reachability* — what the sandbox
  container is attached to and what the egress proxy permits.
- **Copilot** is the finest-grained: it gates MCP at the **tool-permission**
  layer, so it can permit a server while withholding specific tools, and
  `--deny-tool` overrides any allow.

If you need tool-/argument-level MCP authorization under OpenShell or Docker,
that must live in the agent/harness above the sandbox — the sandbox alone won't
provide it.

## Relationship to the OpenShell quickstart

The [openshell](openshell) folder mirrors NVIDIA's original quickstart (default-
deny → blocked request → apply read-only GitHub policy → GET allowed → POST
blocked by L7 → audit log) and extends it with the filesystem-isolation and MCP
checks, then the other two folders reproduce the *same* checks on Docker and
Copilot's native sandbox.

## Caveats

- Scripts are written to be **safe and reproducible**: read-only probes, planted
  canaries cleaned up on exit, sandboxes torn down in a `trap`.
- The vendor schemas (Copilot's `sandbox` block especially) are evolving in
  public preview; verify exact field names against your installed versions. Each
  folder's README links the source docs.
