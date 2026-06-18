# OpenShell Policy Control Over Agent Autopilot Modes

**Date:** 2026-06-18
**Scope:** Can NVIDIA OpenShell's sandbox policy govern the autonomous/autopilot
execution of GitHub Copilot CLI, Claude Code CLI, and OpenAI Codex CLI?

---

## Executive summary

**Yes.** OpenShell enforces policy **externally** — at the kernel and network
proxy level — so it constrains what an autonomous agent can *do* regardless of
the agent's own permission flags. The agent runs unmodified and believes it has
full autonomy, but every filesystem access, network connection, process spawn,
and inference API call is evaluated against a declarative YAML policy that the
agent cannot read, modify, or bypass.

This is fundamentally different from the agents' built-in sandboxes (Claude's
bubblewrap/Seatbelt, Codex's bwrap, Copilot's MXC), which are **in-process** or
**co-process** — a `--yolo` flag can weaken or skip them. OpenShell sits
*outside* the agent's process tree.

---

## 1. Each agent's autopilot mode

### 1.1 GitHub Copilot CLI

| Setting | Value |
|---------|-------|
| Autopilot flag | `--autopilot` (multi-step without user input) |
| Full permissions | `--yolo` or `--allow-all` (all tools, paths, URLs) |
| Loop guard | `--max-autopilot-continues N` |
| Programmatic one-shot | `copilot --autopilot --yolo -p "prompt"` |
| Built-in sandbox | `/sandbox enable` — Microsoft MXC (macOS/Linux/Windows) |
| MCP gating | `--allow-tool 'name'` / `--deny-tool 'name'` per server |

In autopilot+yolo, the agent executes shell commands, writes files, and calls
MCP tools with zero user prompts until the task completes or the continuation
limit is hit.

**Source:** [Copilot CLI Autopilot — GitHub Docs](https://docs.github.com/en/copilot/concepts/agents/copilot-cli/autopilot)

### 1.2 Claude Code CLI

| Setting | Value |
|---------|-------|
| Skip all prompts | `--dangerously-skip-permissions` (alias: `--permission-mode bypassPermissions`) |
| Auto mode | Model-based classifiers decide approvals; `/sandbox` auto-allow for Bash |
| Built-in sandbox | `/sandbox` — bubblewrap (Linux), Seatbelt (macOS) |
| Sandbox config | `settings.json` → `sandbox.enabled`, `sandbox.filesystem.*`, `sandbox.allowedDomains` |
| Nested sandbox | `enableWeakerNestedSandbox: true` for unprivileged containers |
| MCP gating | Permission rules in `settings.json`; managed settings can lock down |

With `--dangerously-skip-permissions`, Claude bypasses all tool approvals. The
name includes "dangerously" because Anthropic intends it for use only inside an
isolation boundary (container, VM, or OpenShell sandbox).

**Source:** [Claude Code Sandboxing Docs](https://code.claude.com/docs/en/sandboxing)

### 1.3 OpenAI Codex CLI

| Setting | Value |
|---------|-------|
| Full auto | `--full-auto` (deprecated alias for `--sandbox workspace-write -a never`) |
| Bypass everything | `--yolo` (alias: `--dangerously-bypass-approvals-and-sandbox`) |
| Sandbox modes | `read-only`, `workspace-write` (default), `danger-full-access` |
| Network | Off by default in `workspace-write`; enable with `sandbox_workspace_write.network_access = true` |
| Approval policy | `on-request` (default), `never`, `untrusted`, `granular` |
| Auto-review | `approvals_reviewer = "auto_review"` — an LLM reviewer evaluates risk |
| Config file | `config.toml` → `sandbox_mode`, `approval_policy`, `writable_roots` |

In `--full-auto`, Codex writes to the workspace and runs commands without
prompting but blocks network by default. `--yolo` removes even the sandbox
boundary.

**Source:** [Codex Approvals & Security](https://developers.openai.com/codex/agent-approvals-security),
[Codex Sandboxing](https://developers.openai.com/codex/concepts/sandboxing)

---

## 2. How OpenShell constrains each autopilot mode

### 2.1 Architecture

```
┌───────────────────────────────────────────────────┐
│  Agent in autopilot mode                          │
│  (thinks it has unrestricted access)              │
├───────────────────────────────────────────────────┤
│  Agent's own sandbox (optional — can be skipped   │
│  with --yolo / --dangerously-skip-permissions)    │
├───────────────────────────────────────────────────┤
│  OpenShell sandbox                                │
│  ┌─────────────────────────────────────────────┐  │
│  │ Landlock LSM      → filesystem policy       │  │
│  │ seccomp-BPF       → syscall filter          │  │
│  │ mount namespace   → host isolation          │  │
│  │ network proxy     → default-deny egress     │  │
│  │ privacy router    → inference routing       │  │
│  │ credential proxy  → key injection           │  │
│  └─────────────────────────────────────────────┘  │
├───────────────────────────────────────────────────┤
│  Host OS                                          │
└───────────────────────────────────────────────────┘
```

The critical property: OpenShell's enforcement is **out-of-process** and uses
**kernel primitives** (Landlock, seccomp, namespaces). No amount of
`--dangerously-skip-permissions` or `--yolo` changes what the kernel allows.

### 2.2 The four policy domains

#### Filesystem (locked at sandbox creation)

```yaml
filesystem_policy:
  include_workdir: true
  read_only:  [/usr, /lib, /etc, /opt/agent, /var/log]
  read_write: [/sandbox, /tmp]
```

- Enforced by **Landlock LSM** — the kernel denies writes to `read_only` paths
  even if the agent process has UID 0 inside the namespace.
- Paths not listed are **invisible** (separate mount namespace). The host's
  `~/.ssh`, `~/.aws`, `/etc/shadow` are never mounted, so they don't exist
  inside the sandbox regardless of the agent's permission mode.
- Even Claude's `--dangerously-skip-permissions` cannot write to `/usr` when the
  policy marks it `read_only`.

#### Network (hot-reloadable, default-deny)

```yaml
network_policies:
  github_api:
    endpoints:
      - host: api.github.com
        port: 443
        protocol: rest
        enforcement: enforce
        access: read-only       # GET/HEAD/OPTIONS only
    binaries:
      - { path: /usr/local/bin/claude }
      - { path: /usr/local/bin/codex }
      - { path: /usr/bin/copilot }
```

- Every outbound connection goes through the OpenShell proxy, which evaluates
  the **destination host:port** AND the **calling binary** against the policy.
- Connections not matching any policy block are **denied** (default-deny).
- **Layer 7 filtering**: for `protocol: rest`, OpenShell terminates TLS and
  inspects the HTTP method. `access: read-only` blocks POST/PUT/PATCH/DELETE
  while allowing GET. This works even when the agent is in full-auto mode.
- A Copilot agent in `--yolo` mode trying to `curl https://evil.com` gets a
  connection-refused error, not a permission prompt.

#### Process (locked at sandbox creation)

```yaml
process:
  run_as_user: sandbox
  run_as_group: sandbox
```

- The agent always runs as a **non-root** user inside the sandbox.
- seccomp-BPF blocks dangerous syscalls (e.g., `ptrace`, `mount`, `reboot`).
- `no-new-privileges` prevents setuid escalation.
- Even Codex's `--dangerously-bypass-approvals-and-sandbox` cannot gain root if
  the process policy says `sandbox`.

#### Inference routing (hot-reloadable)

```bash
openshell inference set --provider nim --model nvidia/nemotron-3-super-120b
openshell inference set --provider ollama --model codellama:34b
```

```yaml
inference:
  routes:
    - pattern: '*.py'
      backend: local/nemotron       # sensitive code stays local
    - pattern: '*'
      backend: anthropic/claude-sonnet
```

- The agent calls `https://inference.local/v1` — OpenShell intercepts.
- **Routing is decided by organizational policy, not the agent.** A fully
  autonomous Claude sending proprietary code to the Anthropic API can be
  rerouted to a local Nemotron model if policy says so.
- API keys are injected by the gateway into upstream requests — they never
  appear on the sandbox filesystem or in environment variables accessible to
  the agent. A compromised agent cannot extract them.

### 2.3 Launching each agent in OpenShell

```bash
# Provider setup (one-time, credentials stored outside the sandbox)
openshell provider create --name my-claude  --type claude  --from-existing
openshell provider create --name my-codex   --type codex   --from-existing
openshell provider create --name my-copilot --type copilot --from-existing

# Claude Code — full autonomy, policy-bounded
openshell sandbox create \
    --provider my-claude \
    -- claude --dangerously-skip-permissions

# OpenAI Codex — full-auto, policy-bounded
openshell sandbox create \
    --provider my-codex \
    -- codex --full-auto

# GitHub Copilot — autopilot + yolo, policy-bounded
openshell sandbox create \
    --provider my-copilot \
    -- copilot --autopilot --yolo --max-autopilot-continues 20 -p "refactor auth module"
```

The default OpenShell policy ships with pre-configured `network_policies`
for each recognized agent:

```yaml
network_policies:
  claude_code: { binaries: [{path: /usr/local/bin/claude}], ... }
  codex:       { binaries: [{path: /usr/local/bin/codex}],  ... }
  copilot:     { binaries: [{path: /usr/bin/gh}],           ... }
```

The CLI auto-discovers credentials for Claude, Codex, Copilot, and OpenCode
from the host shell environment via `--from-existing`.

### 2.4 Credential handling

OpenShell replaces each real credential with an **opaque placeholder token** in
the agent's environment. When the agent makes an HTTP request, the proxy
resolves the placeholder in headers/query params and injects the real key
upstream.

- Credentials never touch the sandbox filesystem.
- If resolution fails, the proxy returns **HTTP 500** (fail-closed) rather than
  forwarding the raw placeholder.
- A prompt-injection attack that tricks the agent into `cat $ANTHROPIC_API_KEY`
  sees a placeholder, not the key.

---

## 3. What OpenShell can and cannot control

### 3.1 What it CAN enforce on an autonomous agent

| Guarantee | Mechanism | Bypassable by agent? |
|-----------|-----------|---------------------|
| Cannot read host files outside policy | mount namespace + Landlock | No |
| Cannot write to read-only paths | Landlock LSM | No |
| Cannot reach non-allowed network hosts | proxy default-deny | No |
| Cannot POST to a read-only API | L7 method filtering (TLS termination) | No |
| Cannot run as root | process policy + seccomp | No |
| Cannot escalate privileges | `no-new-privileges` + seccomp | No |
| Cannot access non-allowed MCP servers | network policy on MCP host:port | No |
| Cannot extract API keys from env/fs | credential proxy + placeholder tokens | No |
| Inference routed per org policy | privacy router intercept | No |
| Full audit trail of allow/deny decisions | gateway logging | No |

### 3.2 What it CANNOT enforce

| Limitation | Why | Mitigation |
|------------|-----|------------|
| MCP tool-level authorization | OpenShell gates the TCP connection to the MCP server, not the JSON-RPC methods inside it. Once connected, the agent can call any tool the server exposes. | Use the agent's own tool gating: Copilot `--deny-tool`, Claude permission rules, Codex approval policy. |
| Agent reasoning/decisions | OpenShell doesn't inspect what the model decides — only what the process does. If the agent decides to delete every file in `/workspace` and the policy says `read_write`, the delete succeeds. | Scope `read_write` tightly. Use the agent's auto-review (Codex) or classifier (Claude auto mode) as a second layer. |
| Agent's own config self-modification | Not enforced by OpenShell directly. | Add the agent's config dirs to `read_only` (e.g., `~/.claude/`, `.codex/`). Claude and Codex already self-protect these. |
| Limiting which model the agent calls | Inference routing controls the *backend*, not the *prompt*. The agent can still send any prompt to `inference.local`. | Combine with a guardrail layer (NeMo Guardrails, Cisco AI Defense) for content filtering. |
| Capping compute / wall-clock time | OpenShell has no built-in token or time budget. | Use the agent's own loop guards (`--max-autopilot-continues`) or external orchestration. |

### 3.3 MCP: three layers, three tools

Each sandbox technology controls MCP at a **different layer**:

```
Application layer   ── Copilot --deny-tool 'server-name'
                       Claude permission rules per MCP server
                       Codex approval_policy for MCP calls
                                    │
Connection layer    ── OpenShell network_policies (host:port + binary)
                                    │
Network layer       ── Docker compose network attachment
                       (sandbox-internal vs egress)
```

- **OpenShell** allows or denies the *connection*. It cannot see inside the
  JSON-RPC once the TLS tunnel is established.
- **Docker** decides by *network reachability* — attach the MCP container to the
  sandbox network or don't.
- **Copilot/Claude/Codex** can gate *per-tool* — the finest granularity, but
  this is the agent's own enforcement and can be weakened by `--yolo`.

For defense in depth, combine OpenShell (connection-layer deny for untrusted MCP
servers) with the agent's tool gating (method-level deny for specific tools on
trusted servers).

---

## 4. Comparison matrix: agent sandbox vs OpenShell

| Dimension | Agent built-in sandbox | OpenShell |
|-----------|----------------------|-----------|
| **Enforcement** | In-process or co-process | Out-of-process (kernel + proxy) |
| **Bypassable by `--yolo`?** | Yes (that's what the flag does) | No |
| **Filesystem** | bubblewrap/Seatbelt/MXC | Landlock LSM + mount namespace |
| **Network** | Domain allowlist (no TLS inspection) | Proxy with TLS termination + L7 |
| **MCP** | Per-tool allow/deny | Per-connection allow/deny |
| **Inference routing** | None | Privacy router (local vs cloud) |
| **Credential protection** | Env scrubbing (partial) | Placeholder proxy (fail-closed) |
| **Audit trail** | Agent-internal logs | Gateway audit log (every allow/deny) |
| **Config protection** | Agent self-protects its settings | Policy adds `read_only` for config dirs |
| **Policy hot-reload** | Restart required | Network + inference hot-reload on running sandbox |

---

## 5. Recommendations

1. **Always run autonomous agents inside OpenShell** when operating on
   production code or infrastructure. The agent's own `--yolo` flag is a
   *convenience* that removes prompts; OpenShell is the *security boundary*
   that survives prompt injection and agent bugs.

2. **Scope `read_write` tightly.** OpenShell cannot prevent the agent from
   deleting files inside writable paths. Use `include_workdir: true` and avoid
   adding broad paths like `/home`.

3. **Use both layers for MCP.** Put untrusted MCP servers outside
   `network_policies` (connection denied). For trusted servers where you want
   tool-level control, use the agent's `--deny-tool` / permission rules.

4. **Enable inference routing** for code that contains trade secrets or PII.
   The privacy router forces sensitive context to a local model regardless of
   what the autonomous agent requests.

5. **Set `--max-autopilot-continues`** (Copilot) or equivalent loop guards.
   OpenShell does not cap the number of agent steps or token spend.

6. **Monitor the audit log.** `openshell logs <sandbox> --tail` streams every
   allow/deny decision in real time — use it to tune policies and detect
   anomalies.

---

## 6. Test suite

The [sandbox-agent-tests/](.) directory in this repository contains runnable
test scripts for three sandbox implementations:

| Folder | Sandbox | Tests |
|--------|---------|-------|
| [openshell/](openshell/) | NVIDIA OpenShell | filesystem + network + L7 + MCP connection |
| [docker-sandbox/](docker-sandbox/) | Docker + egress proxy | filesystem + network + MCP reachability |
| [copilot-local-sandbox/](copilot-local-sandbox/) | Copilot built-in MXC | filesystem + network + MCP per-tool |

Each runs the same [shared probe](common/probe.sh) inside its sandbox and
reports PASS/FAIL for isolation, filesystem policy, network policy, and MCP
access control.

---

## Sources

- [NVIDIA OpenShell — GitHub](https://github.com/NVIDIA/OpenShell)
- [OpenShell Overview — NVIDIA Docs](https://docs.nvidia.com/openshell/about/overview)
- [OpenShell Providers — NVIDIA Docs](https://docs.nvidia.com/openshell/sandboxes/manage-providers)
- [OpenShell Technical Blog — NVIDIA Developer](https://developer.nvidia.com/blog/run-autonomous-self-evolving-agents-more-safely-with-nvidia-openshell/)
- [OpenShell Policy Blog — vietanh.dev](https://www.vietanh.dev/blog/2026-03-17-nvidia-openshell-agent-sandboxes)
- [OpenShell Hands-on Tutorial — Archit Dwivedi](https://blog.archit0.com/2026/05/06/openshell-tutorial/)
- [OpenShell + MCP Protocol Layer — Deconvolute Labs](https://deconvoluteai.com/blog/nvidia-openshell-mcp-protocol-layer)
- [OpenShell + Red Hat AI](https://www.redhat.com/en/blog/bringing-claude-self-hosted-sandboxes-to-openshell-on-red-hat-ai)
- [Claude Code Sandboxing — Anthropic Docs](https://code.claude.com/docs/en/sandboxing)
- [Claude Code Auto Mode — Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode)
- [Codex Sandboxing — OpenAI Developers](https://developers.openai.com/codex/concepts/sandboxing)
- [Codex Approvals & Security — OpenAI Developers](https://developers.openai.com/codex/agent-approvals-security)
- [Copilot CLI Autopilot — GitHub Docs](https://docs.github.com/en/copilot/concepts/agents/copilot-cli/autopilot)
- [Copilot Local Sandbox Settings — GitHub Docs](https://docs.github.com/en/copilot/how-tos/cloud-and-local-sandboxes/configuring-local-sandbox-settings)
- [Copilot Cloud & Local Sandboxes — GitHub Changelog](https://github.blog/changelog/2026-06-02-cloud-and-local-sandboxes-for-github-copilot-now-in-public-preview/)
