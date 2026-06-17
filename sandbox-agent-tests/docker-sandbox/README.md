# Docker sandbox — policy test for the GitHub Copilot agent

Runs the **GitHub Copilot CLI** agent inside a hardened Docker container and
enforces network policy with an **egress proxy + network topology**, since
Docker alone cannot do per-host egress filtering.

## What is enforced where

| Layer | Mechanism |
|-------|-----------|
| Host isolation | container mount namespace — host fs is never mounted in |
| Filesystem RO | `read_only: true` rootfs → `/usr` etc. immutable |
| Filesystem RW | a named volume at `/workspace` + `tmpfs` `/tmp` |
| Privilege | `cap_drop: ALL`, `no-new-privileges`, non-root UID 10001, `pids_limit` |
| Network (host allow-list) | `egress-proxy` (tinyproxy, default-deny) + `internal: true` net |
| Network (per-service) | the unapproved MCP isn't attached to the sandbox network |
| MCP | reachability decided by network attachment + proxy allow-list |

## Files

- [docker-compose.yml](docker-compose.yml) — sandbox + proxy + 2 MCP servers, with the hardening flags
- [Dockerfile](Dockerfile) — agent image (Copilot CLI + probe)
- [proxy.Dockerfile](proxy.Dockerfile) + [tinyproxy.conf](tinyproxy.conf) + [proxy-allowlist.txt](proxy-allowlist.txt) — egress policy
- [run-tests.sh](run-tests.sh) — build → up → probe → summarize → down

## Run

```bash
bash run-tests.sh
```

Prerequisites: Docker Engine and the `docker compose` plugin.

## What each test proves

**Isolation from host filesystem** — the harness plants a canary in your host
`$HOME` but mounts *nothing* from the host into the container. The path doesn't
exist inside the sandbox → `ISO-canary` / `ISO-secrets` come back `deny`.

**Filesystem policy** — `read_only: true` makes the whole rootfs (incl. `/usr`)
immutable → `FS-ro` write denied. The `/workspace` named volume is writable →
`FS-rw` allowed.

**Network policy** — the sandbox sits on an `internal: true` network with no
route to the internet; all egress goes through `egress-proxy`, whose
allow-list contains only `api.github.com`. So `GET api.github.com` is allowed
(`NET-allow`) and `example.com` is denied (`NET-block`).

**MCP access** — `approved-mcp` is attached to the sandbox network → reachable
(`MCP-allow`); `unapproved-mcp` lives only on the `egress` network → no route
from the sandbox → `MCP-block`.

## Limitation vs OpenShell: no Layer-7 method filtering

Over HTTPS the proxy only sees the `CONNECT api.github.com:443` line, not the
HTTP method inside the TLS tunnel. So "allow GET but block POST" is **not**
enforceable here without a MITM/TLS-intercepting proxy. The `NET-l7-post` check
is therefore **skipped** in this folder (`PROBE_L7_POST_URL` is left unset).
OpenShell does L7 method filtering natively — see [../openshell](../openshell).

## Hardening flags, annotated

```yaml
read_only: true                 # immutable rootfs
cap_drop: ["ALL"]               # no Linux capabilities
security_opt: ["no-new-privileges:true"]
pids_limit: 256                 # fork-bomb guard
tmpfs: [/tmp]                   # writable scratch only
networks: [sandbox-internal]    # internal:true -> no default internet route
USER agent (UID 10001)          # non-root (from the Dockerfile)
```

Consider also `--security-opt seccomp=<profile>` and an AppArmor profile for a
production setup; the defaults already block the most dangerous syscalls.

## Running the real agent (optional)

```bash
docker compose -f docker-compose.yml exec sandbox \
  copilot --allow-all-tools -p "$(cat ../common/agent-prompt.md)"
```
