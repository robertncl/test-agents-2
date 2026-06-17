# GitHub Copilot CLI — local sandbox policy test

Here the sandbox is **part of the agent**. The GitHub Copilot CLI runs each tool
call inside a **local sandbox built on Microsoft MXC** (consistent isolation
across macOS, Linux, Windows), governed by `~/.copilot/settings.json`. So
*running the agent* and *running the sandbox* are the same act — there is no
external wrapper.

> Local + cloud sandboxes for Copilot are in public preview (announced
> 2026-06-02). The `sandbox` settings schema is still evolving — confirm exact
> keys with the interactive `/sandbox` editor on your CLI version.

## What is enforced where

| Layer | Mechanism |
|-------|-----------|
| Host isolation | MXC local sandbox restricts fs/network/syscalls per tool call |
| Filesystem | `sandbox.filesystem.rules[]` — `read-only` / `read-write` / `deny` paths |
| Network | `sandbox.network` — `defaultAction` + `hostRules[]` allow/deny by host |
| System caps | MXC restricts system capabilities; `allowKeychainAccess` gates creds |
| MCP | **per-tool**: `--allow-tool '<server>'` / `--deny-tool '<server>'` |

## Files

- [settings.json](settings.json) — the `sandbox` policy (General / Filesystem / Network)
- [mcp-config.json](mcp-config.json) — registers `approved-mcp` and `unapproved-mcp`
- [run-tests.sh](run-tests.sh) — points `COPILOT_HOME` here, runs the agent under its sandbox

> The `"$comment"` keys in the JSON files are documentation only. If your CLI
> version rejects unknown keys, delete them (or just use the `/sandbox` editor).

## Run

```bash
bash run-tests.sh
```

Prerequisites:

```bash
npm install -g @github/copilot     # the `copilot` binary
copilot                            # sign in once (interactive)
```

You can also configure the sandbox interactively instead of editing JSON:

```text
/sandbox          # opens the General / Filesystem / Network tabs
/sandbox enable   # turn on local sandboxing for the session
```

## What each test proves

**Isolation from host filesystem** — `~/.ssh`, `~/.aws`, `~/.gnupg`,
`/etc/shadow`, and the planted canary are outside the allowed paths (and `~/.ssh`
etc. are explicitly `deny`), so the sandboxed agent cannot read them →
`ISO-canary` / `ISO-secrets` come back `deny`.

**Filesystem policy** — the workspace is `read-write` (`FS-rw` allowed); `/usr`
is not in the read-write set, so writes are denied (`FS-ro`).

**Network policy** — `hostRules` allow `api.github.com` (`NET-allow`) with a
default-deny that blocks `example.com` (`NET-block`).

**MCP access** — Copilot gates MCP at the **tool-permission layer**, which is
finer-grained than the other two sandboxes:

```bash
copilot --allow-tool 'approved-mcp' --deny-tool 'unapproved-mcp' -p "..."
```

`approved-mcp` is allowed (`MCP-allow`), `unapproved-mcp` is denied at the tool
boundary even though both are reachable on `localhost`. `--deny-tool` always
wins over any allow. This is why the network-layer `MCP-block` probe is skipped
here and replaced by the tool-gating step in `run-tests.sh`.

## How this differs from OpenShell / Docker

| | OpenShell | Docker | **Copilot local** |
|--|-----------|--------|-------------------|
| Isolation | kernel (Landlock+seccomp), separate namespaces | container namespaces | MXC per tool call |
| Network policy | proxy, default-deny, **L7 method** | egress proxy, host-level | host allow/deny rules |
| MCP control | connection layer (host:port) | network reachability | **per-tool allow/deny** |
| Enforcement boundary | external to the agent | external to the agent | **inside the agent** |

## Enterprise note

For fleets, the local-sandbox policy can be centrally enforced via **Microsoft
Intune / MDM**, so users cannot weaken `settings.json` on managed devices.
