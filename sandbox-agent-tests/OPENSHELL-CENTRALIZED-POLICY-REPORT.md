# OpenShell Centralized Policy Enforcement vs Local Sandbox Override

**Date:** 2026-06-18
**Scope:** Verify whether NVIDIA OpenShell provides centralized policy enforcement
that a local sandbox (Copilot MXC) cannot override, with evidence from official
documentation.

---

## Verdict

**Yes, confirmed.** OpenShell's policy enforcement is structurally unreachable
from inside the sandbox. It is not that the agent *shouldn't* edit the policy —
it is that the policy doesn't exist in any filesystem, memory space, or API the
agent can access. The MXC local sandbox's policy, by contrast, is a JSON file on
a filesystem the agent's tools can write to.

---

## 1. Global policy overrides sandbox-level policy

The [Customize Sandbox Policies](https://docs.nvidia.com/openshell/latest/sandboxes/policies)
docs state:

> *"Use a global policy when you want one policy payload to apply to every
> sandbox. **Sandbox-level policy updates are rejected until the global policy
> is removed.**"*

```bash
openshell policy set --global --policy ./global-policy.yaml
```

An enterprise admin sets a global policy, and **no individual sandbox — and no
agent running inside one — can weaken it**. Per-sandbox customization is locked
out entirely while a global policy is active.

---

## 2. Policy lives outside the agent's reach (out-of-process)

From NVIDIA's
[technical blog](https://developer.nvidia.com/blog/run-autonomous-self-evolving-agents-more-safely-with-nvidia-openshell/):

> *"Tools like Claude Code and Cursor ship with valuable internal guardrails and
> system prompts, but those protections live inside the agent. **OpenShell wraps
> those harnesses, moving the ultimate control point entirely outside the
> agent's reach.**"*

And:

> *"Instead of relying on behavioral prompts, it enforces constraints on the
> environment the agent runs in — meaning the **agent cannot override them, even
> if compromised.**"*

From the
[Cisco integration blog](https://blogs.cisco.com/ai/securing-enterprise-agents-with-nvidia-and-cisco-ai-defense):

> *"We are not trusting the model to do the right thing. We are constraining it
> so that the right thing is the only thing it **can** do."*

---

## 3. Immutable static policy — locked at creation

From the
[Policy Schema Reference](https://docs.nvidia.com/openshell/reference/policy-schema)
and
[Security Best Practices](https://docs.nvidia.com/openshell/latest/security/best-practices):

| Policy section | Mutability | Enforcement |
|---|---|---|
| `filesystem_policy` | **Locked at creation** — requires destroy + recreate to change | Landlock LSM (kernel) |
| `landlock` | **Locked at creation** | Kernel LSM |
| `process` | **Locked at creation** | seccomp-BPF + namespaces |
| `network_policies` | Hot-reloadable by **operator only** | Proxy + OPA policy engine |

> *"Static fields are set at sandbox creation time. Changing them requires
> destroying and recreating the sandbox."*

The agent cannot destroy its own sandbox — that is an operator action outside
the sandbox process tree.

---

## 4. Kernel-level enforcement — unbypassable from userspace

From the
[Security Best Practices](https://docs.nvidia.com/openshell/latest/security/best-practices):

- **Landlock LSM** — enforces filesystem access *below* UNIX permissions. Even
  UID 0 inside the namespace can't write to `read_only` paths.
- **Seccomp-BPF** — blocks `mount`, `pivot_root`, `umount2`, `bpf` and other
  dangerous syscalls. Sets `PR_SET_NO_NEW_PRIVS` so the agent can't escalate.
- **Network namespace** — all traffic routes through a veth pair to the proxy.
  *"Even if a process ignores proxy environment variables, it can only reach the
  proxy."*
- **Binary hash pinning** — *"SHA256-hashes each binary on trust-on-first-use.
  If someone replaces a binary mid-session, the hash mismatch triggers an
  immediate deny."*

---

## 5. Agent can only propose, never set

The docs describe a **Policy Advisor** feature:

> *"Policy advisor lets the sandboxed agent submit a narrow proposal through
> `policy.local` while a developer still approves or rejects."*

The agent can request more access, but a **human operator** must approve. The
agent has no API or mechanism to self-approve.

---

## 6. Credentials never enter the sandbox

> *"The agent never receives the provider API key."*

Real keys are replaced with placeholder tokens; the proxy injects real
credentials on the host side. A compromised agent that dumps its environment
gets placeholders, not secrets.

---

## 7. Direct comparison: MXC local sandbox vs OpenShell

| Property | Copilot MXC local sandbox | OpenShell |
|---|---|---|
| Policy file location | `~/.copilot/settings.json` — **on the agent's filesystem** | Gateway — **outside the sandbox mount namespace** |
| Agent can read the policy? | Yes | No (not mounted) |
| Agent can edit the policy? | Yes, if path is `read-write` | No (no mechanism exists) |
| Agent can disable the sandbox? | Yes (`/sandbox` off, or edit `enabled: false`) | No (locked at creation, operator-only destroy) |
| Agent can relaunch without sandbox? | Yes (spawn `copilot --no-sandbox` via shell tool) | No (seccomp blocks `mount`/`pivot_root`; binary hash pinning; network namespace survives child processes) |
| Global fleet policy? | Via MDM/Intune (pushes the JSON, but agent *can* still edit its local copy at runtime) | `openshell policy set --global` — **sandbox-level overrides are rejected** |
| Enforcement layer | Application (same process trust domain) | Kernel (Landlock + seccomp + namespaces) |
| Binary integrity | None | SHA256 trust-on-first-use; hash mismatch = immediate deny |
| Credential protection | Keychain gate (optional) | Placeholder proxy, fail-closed; keys never enter sandbox |
| Audit trail | Agent-internal logs | Gateway logs every allow/deny decision |
| Policy change by agent | Edit JSON → relaunch → weakened policy | Agent can only *propose* via Policy Advisor; human approves |

---

## 8. The architectural reason this gap exists

The MXC local sandbox and OpenShell sit at **fundamentally different points
relative to the agent's process**:

```
┌──────────────────────────────────────────────────────────┐
│  Copilot CLI  --autopilot --allow-all-tools               │
│  ┌────────────────────────────────────────────────────┐  │
│  │  MXC local sandbox                                  │  │
│  │  Policy: ~/.copilot/settings.json  ← REACHABLE      │  │
│  └────────────────────────────────────────────────────┘  │
└──────────────────────────────────────────────────────────┘
                          ▲ agent can edit its own cage

┌──────────────────────────────────────────────────────────┐
│  OpenShell gateway + kernel enforcement                   │
│  Policy: gateway-side YAML  ← NOT MOUNTED IN SANDBOX     │
│  ┌────────────────────────────────────────────────────┐  │
│  │  Landlock LSM        (filesystem — locked)          │  │
│  │  seccomp-BPF         (syscalls — locked)            │  │
│  │  network namespace   (all traffic → proxy)          │  │
│  │  binary hash pinning (integrity — TOFU)             │  │
│  │  credential proxy    (keys never inside)            │  │
│  └────────────────────────────────────────────────────┘  │
│  ┌────────────────────────────────────────────────────┐  │
│  │  Agent process  ← CANNOT REACH POLICY               │  │
│  └────────────────────────────────────────────────────┘  │
└──────────────────────────────────────────────────────────┘
```

The MXC sandbox enforces policy **from within the same trust domain as the
agent**. A sufficiently capable autopilot session — or a prompt injection — that
gains access to the `write` and `shell` tools can:

1. Rewrite `settings.json` to disable the sandbox or widen permissions
2. Set `COPILOT_HOME` to a directory with a permissive config
3. Spawn a new `copilot` process that reads the weakened policy
4. Launch arbitrary binaries (`curl`, `python`) that are not subject to MXC

OpenShell prevents **all four vectors**:

1. The policy YAML is not on any filesystem the agent can see
2. Environment variable manipulation doesn't matter — enforcement is kernel-level,
   not config-file-driven at runtime
3. Child processes inherit the Landlock/seccomp/namespace restrictions; a new
   `copilot` runs under the same kernel constraints
4. Binary hash pinning means swapping or introducing new binaries triggers an
   immediate deny

---

## 9. Recommendation

Use **OpenShell as the centralized enforcement boundary** and keep the **MXC
local sandbox enabled as an inner defense-in-depth layer** (it still provides
per-tool MCP gating that OpenShell lacks). But never rely on the MXC sandbox as
the sole control — its policy is structurally reachable and editable by the
agent it is meant to contain.

For enterprise fleets: `openshell policy set --global` gives a single policy
that applies to every sandbox and **rejects sandbox-level overrides**, which is
the centralized enforcement guarantee that MDM-pushed `settings.json` cannot
fully match (MDM prevents user edits but not runtime agent edits within the
same session).

---

## Sources

- [Customize Sandbox Policies — NVIDIA OpenShell](https://docs.nvidia.com/openshell/latest/sandboxes/policies)
- [Security Best Practices — NVIDIA OpenShell](https://docs.nvidia.com/openshell/latest/security/best-practices)
- [Policy Schema Reference — NVIDIA OpenShell](https://docs.nvidia.com/openshell/reference/policy-schema)
- [Run Autonomous Agents More Safely with OpenShell — NVIDIA Developer Blog](https://developer.nvidia.com/blog/run-autonomous-self-evolving-agents-more-safely-with-nvidia-openshell/)
- [Secure AI Agents by Design — NVIDIA Blog](https://blogs.nvidia.com/blog/secure-autonomous-ai-agents-openshell/)
- [Securing Enterprise Agents with OpenShell and Cisco AI Defense — Cisco Blog](https://blogs.cisco.com/ai/securing-enterprise-agents-with-nvidia-and-cisco-ai-defense)
- [OpenShell — NVIDIA Build](https://build.nvidia.com/openshell)
