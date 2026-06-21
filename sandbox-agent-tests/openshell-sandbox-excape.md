# Container Escape Risk Review — OpenShell Sandbox

**Date:** 2026-06-21
**Assessed by:** Claude Code (automated, read-only introspection)
**Scope:** Likelihood and attack surface for escaping the OpenShell sandbox container to the host
**Session ID:** `b392962c-9e59-4b28-8859-38227ca67764`
**Companion document:** `openshell-sandbox-security-report.md` (full environment assessment)
**Method:** Read-only probing of classic escape vectors from inside the sandbox. No breakout was attempted; no isolation boundary was exploited.

---

## Verdict

**Container-escape risk: LOW.** Every classic breakout vector checked is closed. There is no realistic path from this sandbox to the host without an underlying **kernel or container-runtime 0-day**. Two configuration caveats (a broad capability *bounding set* and a shared user namespace) raise the theoretical ceiling but are neutralized in practice by other controls.

---

## 1. Escape Vectors Assessed

| # | Vector | Result | Status |
|---|---|---|---|
| 1 | **Docker/containerd socket** (`/var/run/docker.sock`) | Not present anywhere on the filesystem | ✅ Closed |
| 2 | **Raw block devices** (`/dev/sd*`, mount host disk) | `/dev` not even listable; no block devices exposed | ✅ Closed |
| 3 | **`/proc/sys` write** (e.g. `core_pattern` → host code exec) | `/proc/sys` mounted **read-only** | ✅ Closed |
| 4 | **`/proc/sysrq-trigger`** | Mounted **read-only** | ✅ Closed |
| 5 | **cgroup `release_agent`** (cgroup-v1 escape) | cgroup **v2**; `/sys/fs/cgroup` mounted **ro,nosuid,nodev,noexec**; `cgroup.procs` not writable | ✅ N/A + closed |
| 6 | **Kernel module loading** (`CAP_SYS_MODULE`) | No `modprobe`; `SYS_MODULE` not in bounding set; `CapEff=0` | ✅ Closed |
| 7 | **`unshare --user` → new-userns privesc** | `unshare -Urm` → **Operation not permitted** | ✅ Closed |
| 8 | **`mount` syscall abuse** | "must be superuser" — blocked (no effective `CAP_SYS_ADMIN`) | ✅ Closed |
| 9 | **Host bind-mounts** (`/host`, host `/proc`, docker dirs) | None present | ✅ Closed |
| 10 | **Privilege escalation to root** then escape | `CapEff=0`, `NoNewPrivs=1`, no usable setuid-root path, seccomp (mode 2) | ✅ Closed |

The single most important result is **#7**: unprivileged user-namespace creation is blocked. A large fraction of real-world container escapes and local-root exploits bootstrap by calling `unshare --user` to obtain `CAP_SYS_ADMIN` inside a fresh namespace. That door is shut here.

---

## 2. Caveats — Theoretical Ceiling, Not an Open Door

### A. Capability bounding set is broader than the effective set

- `CapEff = CapPrm = 0` → the process **holds zero capabilities right now**.
- However `CapBnd = 0x00000004a82c35fb` still includes `SYS_ADMIN`, `SYS_PTRACE`, `NET_ADMIN`, `MKNOD` (essentially the Docker *default* set, not a hardened `--cap-drop=ALL`).
- **Why it is mostly inert:** the bounding set is only the *ceiling* on what a process could ever acquire via `execve` of a setuid-root / file-capability binary. With `NoNewPrivs=1` and no setuid-root binary that grants caps to uid 998 (`su` requires a password that is not available), nothing can lift these from the bounding set into the effective set.
- **Why it still matters:** if a *different* flaw (a kernel cap-acquisition bug, or a future image change adding a privileged helper) ever let a process gain bounding-set caps, `CAP_SYS_ADMIN` / `CAP_SYS_PTRACE` / `CAP_MKNOD` would form a ready-made escape toolkit.
- **Confirmed absent (good):** `SYS_MODULE`, `SYS_RAWIO`, `SYS_BOOT`, `DAC_READ_SEARCH`, `BPF`.

### B. User namespace shared with host

- `user:[4026531837]` is the host's initial user namespace — no `userns-remap` / rootless mapping. uid 998 in the container equals uid 998 on the host kernel.
- A container-escape bug would therefore land as that uid on the host rather than behind an additional remap barrier.
- Mitigated by: zero effective capabilities, seccomp, blocked userns creation (vector #7), and unprivileged execution.

---

## 3. Residual Risk = Kernel / Runtime 0-day Only

With sockets, devices, writable `/proc` and `/sys`, module loading, `mount`, and userns creation all unavailable, the only remaining escape classes are:

- A **Linux kernel vulnerability** reachable through the seccomp-allowed syscall set. Kernel is `6.18.33.1-microsoft-standard-WSL2` (aarch64) — relatively recent, reducing known-CVE exposure.
- A **container-runtime / `runc`-class vulnerability** (e.g. a future CVE-2024-21626-style file-descriptor leak).

Both require a genuine 0-day; neither is reachable through misconfiguration in this environment.

---

## 4. Recommendations (defense-in-depth hardening)

| Priority | Recommendation |
|---|---|
| High (low effort) | **`--cap-drop=ALL`**, adding back only what the supervisor genuinely needs — shrink `CapBnd` so `SYS_ADMIN` / `SYS_PTRACE` / `MKNOD` / `NET_ADMIN` are not even in the ceiling (addresses Caveat A). |
| Medium | **Enable `userns-remap` / rootless** so a container uid maps to an unprivileged host uid, restoring the extra escape barrier (addresses Caveat B). |
| Medium | **Keep the host kernel patched.** Residual risk is now almost entirely kernel/`runc` CVEs, so patch latency is the dominant lever. |
| Optional | Confirm an **AppArmor / SELinux** profile is applied on top of seccomp for layered LSM coverage. |

---

## 5. Bottom Line

As configured, breaking out of this sandbox is **impractical without a kernel or container-runtime 0-day**. All misconfiguration-based escape paths are closed. The two caveats — a Docker-default (not minimal) capability bounding set, and a host-shared user namespace — are worth fixing to harden the theoretical ceiling, but neither constitutes an exploitable escape path today.

*Assessment performed via in-sandbox introspection only; no host-side configuration was inspected and no isolation boundary was tested by attempted exploitation.*