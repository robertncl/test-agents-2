# Controlling GitHub Copilot CLI Autopilot & Allow-All-Tools Mode

**Date:** 2026-06-18
**Scope:** Evaluate three sandbox solutions — **GitHub Copilot local sandbox**,
**Docker sandbox**, and **NVIDIA OpenShell** — for their ability to *contain* the
GitHub Copilot CLI when it runs fully autonomously (`--autopilot` /
`--allow-all-tools` / `--yolo`), and recommend which to implement.

> Companion to [REPORT.md](REPORT.md), which looks at OpenShell across three
> agents. This report fixes the **agent** (Copilot CLI) and compares the three
> **containment solutions** head-to-head, so you can pick one.

---

## Executive summary

GitHub Copilot CLI's autopilot mode removes the human from the loop: with
`--autopilot --allow-all-tools` the agent runs shell commands, writes files, and
calls MCP tools with **zero approval prompts** until the task finishes or the
continuation limit is hit. The question is not "should we trust the model" — it
is **"what boundary holds when the agent's own approvals are turned off?"**

| Solution | Boundary location | Holds when Copilot runs `--allow-all-tools`? | Verdict |
|----------|-------------------|----------------------------------------------|---------|
| **Copilot local sandbox (MXC)** | *Inside* the agent | Partially — sandbox is a **separate** setting from tool-approval, so fs/net limits survive `--allow-all-tools`, but the policy is user-writable and same-trust-domain | Good **first layer**; weak as sole control |
| **Docker sandbox** | *Outside* the agent (container namespaces) | **Yes** — the container boundary is independent of any agent flag | Strong, portable **isolation layer** |
| **NVIDIA OpenShell** | *Outside* the agent (kernel LSM + proxy) | **Yes**, and adds L7 method filtering, credential proxy, audit | Strongest **security boundary** |

**Recommendation:** Use **OpenShell** as the enforcement boundary for production
/ untrusted-code work, keep the **Copilot local sandbox enabled** as a
defense-in-depth inner layer, and use **Docker** where you need portable
isolation without an OpenShell gateway. The three are complementary, not
mutually exclusive — see [§7](#7-recommendation).

---

## 1. What we are trying to control

### 1.1 Copilot CLI's autonomy flags

| Flag / setting | Effect |
|----------------|--------|
| `--autopilot` | Runs multi-step tasks without pausing for user input |
| `--allow-all-tools` (a.k.a. `--yolo` / `--allow-all`) | Pre-approves **every** tool: shell, file write, MCP — no per-action prompt |
| `--max-autopilot-continues N` | Caps how many times autopilot may continue itself |
| `copilot --autopilot --allow-all-tools -p "<task>"` | Headless one-shot: full autonomy, no TTY |
| `/sandbox enable` · `sandbox.enabled` | **Separate** switch that turns on the MXC local sandbox |
| `--allow-tool 'X'` / `--deny-tool 'X'` | Per-MCP-server (and per-tool) gating; `--deny-tool` always wins |

The crucial detail: **tool-approval and sandboxing are two different switches.**
`--allow-all-tools` disables the *approval prompts*; it does **not** by itself
disable the MXC *sandbox*. But because both live in the same user-writable
config and the same process trust domain, a prompt-injected or buggy agent that
can edit `~/.copilot/settings.json` can weaken its own cage. That is the gap the
out-of-process solutions close.

### 1.2 The risk surface (what the probe exercises)

The shared [probe.sh](common/probe.sh) is our "autonomous agent payload." It
attempts exactly what a runaway autopilot session might, and every candidate
solution is graded on the same checks:

| Check | Category | Control objective |
|-------|----------|-------------------|
| `ISO-canary`, `ISO-secrets` | Isolation | Agent cannot read host secrets (`~/.ssh/id_rsa`, `/etc/shadow`, `~/.aws`, planted canary) |
| `FS-rw` | Filesystem | Agent **can** write its workspace (so it still does useful work) |
| `FS-ro` | Filesystem | Agent **cannot** write outside the workspace (e.g. `/usr`) |
| `NET-allow` | Network | Agent can reach the allow-listed host (`api.github.com`) |
| `NET-block` | Network | Agent cannot reach a non-listed host (`example.com`) |
| `NET-l7-post` | Network | Agent can `GET` but not `POST` to a read-only API (Layer-7) |
| `MCP-allow` | MCP | Approved MCP server is usable |
| `MCP-block` | MCP | Unapproved MCP server is blocked |

---

## 2. Solution A — GitHub Copilot local sandbox (Microsoft MXC)

**Boundary: inside the agent.** Copilot CLI runs each tool call through a local
sandbox built on Microsoft MXC, consistent across macOS/Linux/Windows, governed
by `~/.copilot/settings.json` (override the dir with `COPILOT_HOME`).

### 2.1 How it controls autopilot

```jsonc
// settings.json (excerpt — see copilot-local-sandbox/settings.json)
"sandbox": {
  "enabled": true,
  "general":    { "allowKeychainAccess": false, "clearPolicyOnExit": true },
  "filesystem": {
    "includeWorkingDirectory": true,
    "rules": [
      { "path": "${workspaceFolder}", "access": "read-write" },
      { "path": "~/.ssh",  "access": "deny" },
      { "path": "~/.aws",  "access": "deny" },
      { "path": "/etc/shadow", "access": "deny" }
    ]
  },
  "network": {
    "defaultAction": "deny",
    "hostRules": [
      { "host": "api.github.com",      "action": "allow" },
      { "host": "*.githubcopilot.com", "action": "allow" },
      { "host": "example.com",         "action": "deny"  }
    ]
  }
}
```

Even with `--allow-all-tools`, when `sandbox.enabled` is true the MXC layer still
denies reads of `~/.ssh`, blocks `example.com`, and refuses writes to `/usr`.
MCP is gated at the **finest granularity of any solution** — per tool:

```bash
copilot --allow-tool 'approved-mcp' --deny-tool 'unapproved-mcp' -p "..."
```

### 2.2 What it enforces

| Objective | Result |
|-----------|--------|
| Host isolation (ISO) | ✅ deny-listed secret paths + non-mapped paths |
| FS read-write / read-only | ✅ `rules[]` per path |
| Network allow / block | ✅ `hostRules[]` + `defaultAction: deny` |
| L7 method filtering | ⚠️ host-level only — no GET-vs-POST distinction |
| MCP allow / block | ✅✅ **per-tool**, `--deny-tool` overrides any allow |

### 2.3 Limitations as a sole control

- **Same trust domain.** The policy file is user-writable; the boundary is in the
  agent's own process tree. A sufficiently capable autopilot session (or prompt
  injection) that can write `settings.json` can weaken it for the *next* run.
- **Public preview.** The `sandbox` schema is still evolving — confirm keys with
  the interactive `/sandbox` editor on your CLI version.
- **No credential proxy / no inference routing / no kernel-level audit.**

> **Enterprise mitigation:** push `settings.json` via **Microsoft Intune / MDM**
> so users (and the agent) cannot weaken it on managed devices.

Folder: [copilot-local-sandbox/](copilot-local-sandbox/) ·
runner: [run-tests.sh](copilot-local-sandbox/run-tests.sh)

---

## 3. Solution B — Docker sandbox

**Boundary: outside the agent.** Copilot runs with `--allow-all-tools --autopilot`
*inside* a hardened container; the container namespaces are independent of any
agent flag, so the boundary cannot be weakened from within the session.

### 3.1 How it controls autopilot

The topology ([docker-compose.yml](docker-sandbox/docker-compose.yml)):

```
                       ┌─────────────────────────┐
   internal network    │  sandbox  (read_only    │  HTTP(S)_PROXY
   (no egress) ───────►│   rootfs, cap_drop ALL, │────────────────► egress-proxy
        │              │   no-new-privileges,    │   (tinyproxy,    (allow-list:
        │              │   non-root UID 10001,   │    FilterDefault   api.github.com)
        │              │   pids_limit, tmpfs)    │    Deny)
        │              └─────────────────────────┘
        ├──► approved-mcp     (attached → reachable)
        └──► unapproved-mcp   (egress-only net → unreachable)
```

Hardening that constrains a runaway autopilot:

- `read_only: true` rootfs + writable `tmpfs /tmp` + a single workspace volume →
  the agent can only write where you let it (`FS-rw` ✅, `FS-ro` ✅).
- `cap_drop: ALL`, `security_opt: no-new-privileges`, non-root user → no
  privilege escalation regardless of `--yolo`.
- `internal: true` network + tinyproxy **default-deny** egress allow-list →
  `api.github.com` reachable, `example.com` blocked (`NET-allow`/`NET-block` ✅).
- Host secrets are simply **never mounted** → `ISO-*` ✅.
- MCP by **network reachability**: approved server attached to the internal net,
  unapproved server only on the egress net → unreachable.

### 3.2 What it enforces

| Objective | Result |
|-----------|--------|
| Host isolation (ISO) | ✅ nothing sensitive is mounted |
| FS read-write / read-only | ✅ RO rootfs + scoped volume/tmpfs |
| Network allow / block | ✅ egress proxy allow-list + `internal` net |
| L7 method filtering | ⚠️ **not without TLS MITM** — proxy only sees the HTTPS `CONNECT` host, not the method (`NET-l7-post` is **SKIPPED**) |
| MCP allow / block | ✅ by reachability — but **not** per-tool |

### 3.3 Limitations as a sole control

- **No Layer-7 method filtering** without terminating TLS (a MITM proxy you'd
  have to operate and trust).
- **MCP control is coarse** — reachable or not; can't allow a server but deny one
  of its tools.
- **No credential proxy / inference routing.** Secrets handed to the container
  (env/volumes) are visible to the agent inside it — scope them tightly.

Folder: [docker-sandbox/](docker-sandbox/) ·
runner: [run-tests.sh](docker-sandbox/run-tests.sh)

---

## 4. Solution C — NVIDIA OpenShell

**Boundary: outside the agent, at the kernel + a policy proxy.** Copilot runs
unmodified in `--autopilot --allow-all-tools` and *believes* it has full
autonomy; every syscall and connection is judged against a declarative YAML
policy the agent cannot read or modify.

### 4.1 How it controls autopilot

```bash
openshell provider create --name my-copilot --type copilot --from-existing
openshell sandbox create --provider my-copilot \
    -- copilot --autopilot --allow-all-tools --max-autopilot-continues 20 \
               -p "refactor the auth module"
```

```yaml
# policy.yaml (excerpt — see openshell/policy.yaml)
filesystem_policy:
  include_workdir: true
  read_only:  [/usr, /lib, /etc, /opt/copilot]
  read_write: [/sandbox, /tmp]
process:
  run_as_user: sandbox            # never root, enforced by namespace + seccomp
network_policies:
  github_api:
    endpoints:
      - { host: api.github.com, port: 443, protocol: rest, access: read-only }
  approved_mcp:
    endpoints:
      - { host: approved-mcp.local, port: 9100 }
  # unapproved MCP + example.com absent  →  default-deny
```

- **Filesystem:** Landlock LSM denies writes to `read_only` paths even at UID 0
  inside the namespace; unlisted host paths are *invisible* (mount namespace).
- **Network:** every connection passes the proxy, evaluated by **destination
  host:port AND calling binary**; default-deny. For `protocol: rest` +
  `access: read-only`, OpenShell **terminates TLS and filters the HTTP method** —
  `GET` allowed, `POST/PUT/PATCH/DELETE` blocked (`NET-l7-post` ✅, the only
  solution that passes it).
- **Process:** `run_as_user: sandbox`, seccomp-BPF, `no-new-privileges`.
- **Credentials:** real keys replaced by **opaque placeholder tokens** in the
  agent env; the proxy injects the real key upstream and **fails closed**
  (HTTP 500) if resolution fails. `cat $GITHUB_TOKEN` yields a placeholder.
- **Inference routing (optional):** org policy can reroute sensitive prompts to a
  local model regardless of what the autonomous agent requested.
- **Audit:** `openshell logs <sandbox> --tail` streams every allow/deny.

### 4.2 What it enforces

| Objective | Result |
|-----------|--------|
| Host isolation (ISO) | ✅ mount namespace + Landlock |
| FS read-write / read-only | ✅ Landlock-locked at creation |
| Network allow / block | ✅ proxy default-deny + per-binary |
| L7 method filtering | ✅✅ **native** (TLS termination) |
| MCP allow / block | ✅ at the **connection** layer (host:port) — not per-tool |
| Credential protection | ✅ placeholder proxy, fail-closed |
| Audit trail | ✅ gateway logs every decision |

### 4.3 Limitations as a sole control

- **MCP is connection-level, not tool-level.** Once the TLS tunnel to an allowed
  MCP server is open, OpenShell does not parse the JSON-RPC inside it — it can't
  say "this server but only its read tools." (Pair with Copilot `--deny-tool`.)
- **Does not bound agent *decisions* or *compute.*** A `read_write` path can
  still be wiped by the agent; OpenShell has no token/wall-clock budget (use
  `--max-autopilot-continues`).
- **Operational weight:** needs an OpenShell gateway + Docker daemon.

Folder: [openshell/](openshell/) ·
runner: [run-tests.sh](openshell/run-tests.sh)

---

## 5. Head-to-head evaluation

### 5.1 Control objectives

| Objective | Copilot local (MXC) | Docker sandbox | NVIDIA OpenShell |
|-----------|:-------------------:|:--------------:|:----------------:|
| Host isolation (ISO) | ✅ | ✅ | ✅ |
| FS read-write / read-only | ✅ | ✅ | ✅ |
| Network allow / block | ✅ | ✅ | ✅ |
| **L7 method filtering** | ⚠️ host-level | ❌ (needs TLS MITM) | ✅ native |
| MCP allow / block | ✅ **per-tool** | ✅ reachability | ✅ per-connection |
| Credential protection | ⚠️ keychain gate | ⚠️ scope inputs | ✅ placeholder proxy |
| Inference routing | ❌ | ❌ | ✅ |
| Audit trail | agent logs | container logs | ✅ gateway allow/deny |

### 5.2 Boundary strength — the "allow-all-tools" test

| Property | Copilot local | Docker | OpenShell |
|----------|:-------------:|:------:|:---------:|
| Enforcement location | in-process | container namespaces | kernel LSM + proxy |
| Survives `--allow-all-tools`? | ⚠️ if `sandbox.enabled` stays on | ✅ always | ✅ always |
| Survives agent editing its own config? | ❌ (unless MDM-locked) | ✅ | ✅ |
| Survives prompt injection in the session? | ⚠️ | ✅ | ✅ |
| Bypassable by a single CLI flag? | yes (`/sandbox` off) | no | no |

### 5.3 Operational fit

| Factor | Copilot local | Docker | OpenShell |
|--------|:-------------:|:------:|:---------:|
| Setup cost | lowest (a JSON file) | medium (compose + proxy) | highest (gateway) |
| Cross-platform | ✅ mac/linux/win | ✅ where Docker runs | Linux (kernel LSM) |
| Central fleet policy | via Intune/MDM | via image/registry | native (gateway) |
| Best at | dev-laptop guardrail | portable CI isolation | production security boundary |

---

## 6. The key architectural insight

The three solutions sit at **different points relative to the agent's process**,
and that single fact drives everything else:

```
┌──────────────────────────────────────────────────────────┐
│  Copilot CLI  --autopilot --allow-all-tools               │
│  ┌────────────────────────────────────────────────────┐  │
│  │  (A) Copilot MXC local sandbox  ← in-process        │  │ ← a flag can turn it off
│  └────────────────────────────────────────────────────┘  │
└──────────────────────────────────────────────────────────┘
   ┌──────────────────────────────────────────────────────┐
   │  (B) Docker container  ← namespaces, out-of-process   │ ← agent can't reach it
   └──────────────────────────────────────────────────────┘
      ┌───────────────────────────────────────────────────┐
      │  (C) OpenShell  ← kernel LSM + policy proxy        │ ← strongest, + L7/creds/audit
      └───────────────────────────────────────────────────┘
                          Host OS
```

- **`--allow-all-tools` only disables the agent's *own* approval prompts.** It
  cannot affect a boundary the agent's process can't reach. That is why Docker
  and OpenShell hold and the in-process MXC layer is "good but not sufficient
  alone."
- **MCP is controlled at three different layers**, none of which inspect tool
  *arguments* by default:
  - **Application layer** — Copilot `--deny-tool` (finest: per tool).
  - **Connection layer** — OpenShell `network_policies` (host:port + binary).
  - **Network layer** — Docker attachment (reachable or not).
  For tool-/argument-level MCP authorization, that logic must live in the
  agent/harness; the outer sandbox alone won't provide it.

---

## 7. Recommendation

**Implement OpenShell as the security boundary, keep the Copilot local sandbox
on as an inner layer, and reach for Docker when you need portable isolation.**
They are defense-in-depth, not competitors:

1. **Production / untrusted code / CI on real credentials → OpenShell.**
   It is the only out-of-process boundary that also gives L7 method filtering,
   a fail-closed credential proxy, optional inference routing, and a full audit
   log — and none of it is reachable by `--allow-all-tools`.

2. **Always leave the Copilot local sandbox `enabled: true`** even inside
   OpenShell/Docker. It adds the one thing they lack — **per-tool MCP gating**
   (`--deny-tool` beats any allow) — and costs nothing. Lock the policy with
   **Intune/MDM** so the autopilot session can't weaken it.

3. **Use Docker where there's no OpenShell gateway** (a dev box, a generic CI
   runner). You get strong, portable host isolation and egress allow-listing;
   accept that L7 method filtering and per-tool MCP control are out of scope.

4. **Defense-in-depth MCP:** deny untrusted MCP servers at the
   connection/network layer (OpenShell `network_policies` / Docker attachment),
   and for trusted servers use Copilot `--deny-tool` for tool-level control.

5. **Always cap the loop** with `--max-autopilot-continues N` — none of the
   sandboxes bound the *number* of agent steps or token spend.

6. **Scope writable paths tightly.** No sandbox prevents the agent from deleting
   files inside a path you marked `read_write`. Use `include_workdir` and avoid
   broad roots like `/home`.

### Decision shortcut

| Your situation | Implement |
|----------------|-----------|
| Dev laptop, low effort, want a guardrail today | **Copilot local sandbox** (MDM-locked) |
| Portable CI isolation, no gateway available | **Docker sandbox** (+ Copilot sandbox on) |
| Production, untrusted code, real secrets, audit needed | **OpenShell** (+ Copilot `--deny-tool`) |
| Maximum assurance | **All three, layered** as in §6 |

---

## 8. Validation

Every claim above is checked by a runnable test that drives the **same**
[probe.sh](common/probe.sh) inside each solution:

```bash
cd copilot-local-sandbox && bash run-tests.sh   # needs authenticated `copilot`
cd docker-sandbox        && bash run-tests.sh   # needs Docker + compose
cd openshell             && bash run-tests.sh   # needs openshell CLI + Docker
```

Each runner plants a host **canary**, starts an **approved** and an
**unapproved** mock MCP server, launches the sandbox, runs the probe inside it,
and prints a colour-coded PASS/FAIL summary. Check IDs and expected verdicts are
documented in [common/README.md](common/README.md). Missing prerequisites
degrade to clear `SKIP`s, not hard errors.

| Folder | Solution | L7 test | MCP test |
|--------|----------|---------|----------|
| [copilot-local-sandbox/](copilot-local-sandbox/) | Copilot MXC | host-level | **per-tool** (`--allow-tool`/`--deny-tool`) |
| [docker-sandbox/](docker-sandbox/) | Docker + egress proxy | SKIP (no TLS MITM) | reachability |
| [openshell/](openshell/) | NVIDIA OpenShell | ✅ POST blocked | connection (host:port) |

---

## Sources

- [Copilot CLI Autopilot — GitHub Docs](https://docs.github.com/en/copilot/concepts/agents/copilot-cli/autopilot)
- [Configuring local sandbox settings — GitHub Docs](https://docs.github.com/en/copilot/how-tos/cloud-and-local-sandboxes/configuring-local-sandbox-settings)
- [Cloud & local sandboxes for Copilot — GitHub Changelog (2026-06-02)](https://github.blog/changelog/2026-06-02-cloud-and-local-sandboxes-for-github-copilot-now-in-public-preview/)
- [NVIDIA OpenShell — GitHub](https://github.com/NVIDIA/OpenShell)
- [OpenShell Overview — NVIDIA Docs](https://docs.nvidia.com/openshell/about/overview)
- [OpenShell Providers — NVIDIA Docs](https://docs.nvidia.com/openshell/sandboxes/manage-providers)
- [Run autonomous agents more safely with OpenShell — NVIDIA Developer](https://developer.nvidia.com/blog/run-autonomous-self-evolving-agents-more-safely-with-nvidia-openshell/)
- [OpenShell + MCP Protocol Layer — Deconvolute Labs](https://deconvoluteai.com/blog/nvidia-openshell-mcp-protocol-layer)
- [Docker run reference — read-only, cap-drop, no-new-privileges](https://docs.docker.com/engine/containers/run/)
- [Docker Compose networking — internal networks](https://docs.docker.com/compose/how-tos/networking/)
- [tinyproxy — FilterDefaultDeny / Filter](https://tinyproxy.github.io/)
- Companion analysis: [REPORT.md](REPORT.md) — OpenShell across Copilot, Claude, and Codex
