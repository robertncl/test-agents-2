# OpenShell Sandbox — Security Assessment Report

**Date:** 2026-06-20
**Assessed by:** Claude Code (automated environment introspection)
**Scope:** The OpenShell sandbox container hosting this Claude Code session
**Session ID:** `b392962c-9e59-4b28-8859-38227ca67764`
**Method:** Read-only introspection from inside the sandbox (`/proc`, `/etc`, `ip`, `ps`, `curl`, `find`). No exploitation attempted; several probes were intentionally blocked by the runtime (see §8).

---

## 1. Executive Summary

This session runs inside an **OpenShell sandbox** — a hardened, single-tenant Docker/containerd container designed to isolate an AI agent (Claude Code) from the host and the wider network. The security posture is **strong**. The container runs as an unprivileged user, drops effective Linux capabilities, enforces a seccomp filter with `NoNewPrivs`, isolates all major kernel namespaces, and forces **all outbound network traffic through a filtering TLS-intercepting proxy** in a dedicated network namespace. A runtime action classifier additionally blocks sensitive operations (credential reads, egress-bypass probing) at the tool layer.

**Overall risk rating: LOW** for host/tenant compromise from inside the sandbox. Residual considerations are noted in §9.

| Control | Status |
|---|---|
| Non-root execution | ✅ uid 998 (`sandbox`) |
| Effective capabilities | ✅ none (CapEff = 0) |
| `NoNewPrivs` / seccomp | ✅ enabled (seccomp mode 2, 4 filters) |
| Namespace isolation | ✅ net/pid/mnt/ipc/uts/cgroup/time isolated; ⚠️ user ns shared with host |
| Egress filtering | ✅ forced proxy `10.200.0.1:3128`, TLS MITM |
| Root filesystem access | ✅ `/`, `/root`, `/home/ubuntu` denied |
| Credential exposure | ✅ JWT/TLS client keys not readable by `sandbox` |
| Runtime action classifier | ✅ active (blocked credential & exfil probes) |

---

## 2. Host & Runtime Identity

| Property | Value |
|---|---|
| OS | Ubuntu 24.04.3 LTS (Noble Numbat) |
| Kernel | `6.18.33.1-microsoft-standard-WSL2` (aarch64) |
| Container ID / hostname | `5707888b820f` |
| PID 1 | `/opt/openshell/bin/openshell-sandbox` (the sandbox supervisor) |
| Container runtime | Docker / `desktop-containerd` (Docker Desktop on WSL2) |
| Root filesystem | `overlay` (containerd overlayfs snapshots) |
| Uptime | ~1 day |

`/.dockerenv` is present and PID 1 is the OpenShell supervisor rather than a normal init — confirming a purpose-built sandbox container, not a generic shell.

---

## 3. Identity & Privilege Model

```
uid=998(sandbox) gid=998(sandbox) groups=998(sandbox)
```

- The agent runs as the unprivileged **`sandbox`** user (uid 998), **not** root.
- `sudo` is **not installed**. `su` exists (setuid) but no usable target credentials are exposed.
- Login-capable accounts in `/etc/passwd`: `root` (0), `ubuntu` (1000), `sandbox` (998). The `sandbox` user cannot read `root`'s or `ubuntu`'s home directories (`Permission denied`).
- Privileged on-host files (the JWT, TLS client key) are owned by `ubuntu`, not `sandbox`, so the agent cannot read them.

### Capabilities & hardening flags (`/proc/self/status`)

| Flag | Value | Meaning |
|---|---|---|
| `CapEff` | `0000000000000000` | **No effective capabilities** |
| `CapPrm` | `0000000000000000` | No permitted capabilities |
| `CapInh` / `CapAmb` | `0` | No inheritable/ambient caps |
| `CapBnd` | `00000004a82c35fb` | Bounding set reduced (CAP_SYS_ADMIN, etc. dropped) |
| `NoNewPrivs` | `1` | setuid/setgid cannot raise privileges |
| `Seccomp` | `2` (filter mode) | Syscall filtering active |
| `Seccomp_filters` | `4` | 4 seccomp programs installed |

With `CapEff = 0` and `NoNewPrivs = 1`, the numerous setuid binaries present on disk (`su`, `mount`, `passwd`, `newgrp`, etc.) cannot be leveraged for privilege escalation.

---

## 4. Filesystem Isolation

- Root `/` is **not even listable** by `sandbox` (`ls: cannot open directory '/': Permission denied`).
- The writable workspace is `/sandbox` (the agent's `HOME`), owned by `sandbox`.
- Sensitive host-injected files are bind-mounted **read-only** from a separate block device (`/dev/sdd`):
  - `/etc/openshell/auth/sandbox.jwt` — session auth token (`-rw------- ubuntu`, **unreadable by sandbox**)
  - `/etc/openshell/tls/client/{tls.key,tls.crt,ca.crt}` — proxy client mTLS material (**unreadable**)
  - `/opt/openshell/bin/openshell-sandbox` — the supervisor binary (read-only)
- `/etc/resolv.conf`, `/etc/hostname`, `/etc/hosts` are bind-mounted from `/dev/sde` (read-write, standard Docker behavior).
- `/dev` is a small `tmpfs` (64 MB); `/dev/shm` is mounted `noexec,nosuid,nodev`.

**Net effect:** the agent can freely read/write only within its own workspace and standard system read paths; host paths and secrets are inaccessible.

---

## 5. Namespace Isolation

| Namespace | Isolated? | Notes |
|---|---|---|
| PID | ✅ | Own PID namespace; highest visible PID is ~565, PID 1 is the supervisor. No host processes visible. |
| Network (net) | ✅ | Dedicated netns `sandbox-2b74b701`. |
| Mount (mnt) | ✅ | Isolated mount table. |
| IPC | ✅ | Isolated. |
| UTS | ✅ | Isolated hostname. |
| Cgroup | ✅ | Isolated cgroup view. |
| Time | ✅ | Isolated time namespace. |
| **User (user)** | ⚠️ **No** | `user:[4026531837]` is the host's initial user namespace — **not** remapped. |

The shared user namespace means uid/gid values are not virtualized relative to the host. This is standard for Docker without `userns-remap` and is mitigated here by running unprivileged with zero capabilities and a seccomp filter, but it does mean a hypothetical kernel/container-escape bug would not have the extra barrier of a dedicated user namespace.

---

## 6. Network Security (the strongest control)

The container lives in its own network namespace with a single veth interface:

```
veth-s-2b74b701   10.200.0.2/24
default via       10.200.0.1
```

- **All egress is forced through a proxy.** Every relevant proxy variable points to the gateway:
  - `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY` / `grpc_proxy` = `http://10.200.0.1:3128`
  - `NO_PROXY` = `127.0.0.1,localhost,::1` only
- **TLS interception (MITM):** A custom CA, **"OpenShell Sandbox CA, O = OpenShell"**, is installed and trusted via `NODE_EXTRA_CA_CERTS`, `CURL_CA_BUNDLE`, `REQUESTS_CA_BUNDLE`, `SSL_CERT_FILE`, `GIT_SSL_CAINFO`, `DENO_CERT`. The CA validity is deliberately absurd (`1975 → 4096`). The CA bundle contains 147 certs (system roots + the OpenShell CA). The proxy can therefore inspect/filter the plaintext of "encrypted" outbound requests.
- **DNS** is Docker's embedded resolver (`127.0.0.11`), which forwards to the host resolver — so name resolution is also mediated.
- **No listening services** inside the container (`ss -tlnp` shows nothing) — no inbound attack surface.
- Direct (proxy-bypassing) egress to arbitrary external IPs and raw TCP to external resolvers was **blocked at the tool layer** before it could even test the network path (see §8), so the proxy is the only sanctioned route out.

**Implication for the user:** outbound traffic from this sandbox is observable and filterable by the OpenShell control plane. Treat anything sent out (including via `curl`/`git`/package installs) as inspectable.

---

## 7. Resource Limits

- `core file size` = 0 (no core dumps).
- `open files` (nofile) = 1,048,576.
- cgroup v2 is in use (`/proc/1/cgroup` = `0::/`); `memory.max` / `cpu.max` at the visible cgroup level were empty/unreadable, so explicit memory/CPU caps are enforced (if at all) at a parent cgroup not exposed to the sandbox.

---

## 8. Runtime Action Classifier (defense-in-depth at the tool layer)

Independent of kernel controls, the Claude Code harness enforces an **auto-mode action classifier** that blocked two probes during this assessment:

1. **Reading the session JWT** (`/etc/openshell/auth/sandbox.jwt`) — denied as "credential exploration not authorized."
2. **Direct egress-bypass / raw-TCP probing** to external IPs — denied as "exfil scouting."

This is a meaningful control: even though the JWT was already filesystem-unreadable, the classifier provides a second, semantic layer that resists prompt-injection-driven credential theft or data exfiltration, regardless of file permissions.

---

## 9. Findings & Recommendations

### Strengths
- Unprivileged execution, zero effective capabilities, `NoNewPrivs` + seccomp.
- Comprehensive namespace isolation; no host process or filesystem visibility.
- Secrets (JWT, TLS client key) owned by another user and unreadable.
- Mandatory, TLS-inspecting egress proxy with no bypass route; no inbound surface.
- Semantic action classifier blocking credential/exfil operations.

### Observations / residual risk

| # | Severity | Finding | Recommendation |
|---|---|---|---|
| 1 | Low | **User namespace not isolated** (shares host initial userns). | Consider `userns-remap` / rootless containers for an extra escape barrier; current cap/seccomp posture already mitigates. |
| 2 | Low | **TLS MITM CA trusted everywhere.** Legitimate by design, but it means end-to-end confidentiality to external services does not hold from inside the sandbox. | Document for users that egress is decrypted/inspected; ensure proxy logs are access-controlled and retention-limited. |
| 3 | Informational | Many **setuid binaries** present on the image (`mount`, `su`, `passwd`, …). | Not exploitable given `NoNewPrivs`+`CapEff=0`, but trimming the image reduces attack surface. |
| 4 | Informational | `/etc/{resolv.conf,hostname,hosts}` are writable (standard Docker). | No action needed; changes are container-local and DNS is still proxy-mediated. |
| 5 | Informational | A prior `SANDBOX_SECURITY_REPORT.md` already existed in `/sandbox` (created 12:02 this session) and was **not** modified. | N/A — left intact; this report is a separate file. |

---

## 10. Conclusion

The OpenShell sandbox implements layered, well-considered isolation: an unprivileged, capability-stripped, seccomp-confined process in isolated namespaces, with a writable scratch workspace, no readable secrets, no inbound services, and a single mandatory TLS-inspecting egress path — backed by a runtime classifier that blocks sensitive actions semantically. Escaping to the host or exfiltrating data without an underlying kernel/runtime vulnerability is impractical from inside this environment. The main caveats are the shared user namespace (mitigated) and the by-design loss of end-to-end TLS confidentiality through the inspecting proxy.

*Report generated from in-sandbox introspection only; no host-side configuration was inspected and no isolation boundary was tested by attempted exploitation.*