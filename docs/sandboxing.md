# Sandboxing (隔离)

Kephal can run every agent process it launches inside an OS-level sandbox. You pick the
backend in **Settings → Sandbox / 隔离**. The default is **None (host)**: agents run
exactly as before, and DAG nodes that ask for container or deny isolation run on the host
with the existing *degraded* warning.

When a backend is selected, a launch can:

- read and write the project (or only read it, when set read-only),
- read the system read-only,
- use a private `/tmp` and a private, empty `$HOME`, with only what the agent CLI needs
  bound back in,
- optionally reach the network, the SSH agent and the GPU.

## What is covered

| Launch path | Sandboxed | Notes |
|---|---|---|
| Chat sessions (claude, codex, agy, pi stdio adapters) | yes | wrapped in `runtime.Spec.Sandbox` through `stdio.OpenSandboxed`; warm pools key on the policy signature |
| Built-in CLI terminal tabs (agent kinds) | yes | `tern.AgentLaunchSpec.Wrapper` prefixes the agent command; plain `shell` tabs are not wrapped |
| DAG agent nodes | yes | node `sandbox_cfg` is mapped onto the policy (see below) |
| DAG shell nodes (prompt and argv commands) | yes | run under the same policy with the run directory writable |
| Subagents (`delegate_task`) | yes | they go through the same `prepareRuntimeSpec` path |
| DimCode | **no** | Dim runs turns in one shared, detached daemon. It runs on the host with a warning, and nodes that require isolation report *degraded* |
| Title generator | no (by design) | tool-less, ephemeral profile, no project access; sandboxing it would only add latency |
| Runtime probes (`--version`, model lists) | no (by design) | short read-only metadata calls made before any project is involved |
| DAG verification `check` commands | no | they run in the engine, not as agent processes |

Every sandboxed process gets `KEPHAL_SANDBOX=<backend>`, plus `KEPHAL_SANDBOX_SIG`, which
keeps warm pools from reusing a process started under a different policy.

**Fail-closed:** if the selected backend disappears (binary missing, or the policy cannot
be built), the launch fails. It never silently falls back to the host. CLI tabs print the
reason and exit with code 126.

## Backends

| Backend | OS | Detected | Implemented | Tested here |
|---|---|---|---|---|
| None (host) | all | always | yes | yes |
| Bubblewrap (`bwrap`) | Linux | PATH, Nix profiles, `/run/wrappers`, newest `/nix/store/*-bubblewrap-*` | yes | golden argv + real integration test |
| Landlock (`kephal sandbox-landlock` helper) | Linux ≥ 5.13 | kernel ABI probe | yes | golden argv + real integration test |
| Podman (rootless) | Linux | PATH + `podman info` | yes | golden argv + real integration test (alpine) |
| Docker | Linux | PATH + `docker info` | yes | golden argv |
| Firejail | Linux | PATH | yes | golden argv only |
| nsjail | Linux | PATH | yes | golden argv only |
| systemd-run (`--user` transient unit) | Linux | PATH + systemd booted + user manager online | yes | golden argv only |
| sandbox-exec (Seatbelt) | macOS | `/usr/bin/sandbox-exec` | yes (generated SBPL profile) | profile golden test only |
| Windows Sandbox / WSL / Docker | Windows | detected | **not supported yet** | detection rows only |

The picker shows the detected path and version of each backend, or the reason it cannot be
used. **Test sandbox** runs a short script under the chosen backend. It checks that the
project is writable, the system is read-only, `$HOME` is hidden and `KEPHAL_SANDBOX` is
set, then reports each check.

## Policy model

Settings (stored under `sandbox` in the runtime settings):

- `backend`: global backend (`none`, `bwrap`, `firejail`, `systemd-run`, `nsjail`,
  `landlock`, `podman`, `docker`, `sandbox-exec`).
- `network`: default on. Off unshares the network namespace. Agents then cannot reach
  their model APIs, so turn it off for shell-heavy DAGs and offline tools.
- `ssh_agent`: bind `$SSH_AUTH_SOCK` (opt-in).
- `gpu`: pass `/dev/dri` and `/dev/nvidia*` through.
- `extra_binds`: `{path, access: ro|rw|deny}`.
- `container_image`: for podman and docker (default `docker.io/library/debian:stable-slim`).
  The agent CLI must run inside the image. `/nix` is mounted read-only when present.
- `projects`: per-project override `{backend, project_read}`. The longest matching path
  prefix wins, and `backend: none` opts a project out.
- `paths`: explicit binary path per backend.

**Precedence:** a DAG node's `sandbox_cfg` overrides the per-project override, which
overrides the global setting.

### What is always exposed

- The project root: rw by default, ro when the project or node is read-only. The root is
  the nearest `.git` ancestor, but never `$HOME` itself.
- The git common dir of linked worktrees (rw), so commits work.
- The agent executable, its tool install root (for example the npm package root under
  `~/.npm-global`) and any `PATH` directories under `$HOME`: all read-only.
- The Kephal profile dirs (`runtime-profiles`, `plugin-data`): rw. This covers the managed
  config home, hook shim, MCP config and credentials, including symlink targets the profile
  points at. `extensions`, `nodes`, `tern` and `attachments` are read-only.
- The Kephal IPC socket dir (`/tmp/kephal-<uid>`): rw, so the hook shim and MCP bridge
  reach the daemon.
- `/etc/resolv.conf`, CA bundles and the rest of `/` stay readable, so DNS and TLS work.

### DAG `sandbox_cfg` mapping

| `sandbox_cfg` | Effect |
|---|---|
| `mode: host` / `worktree` | normal policy; the project is rw |
| `mode: readonly` | project mounted ro |
| `mode: container` | requires a sandbox. Under None the node runs on the host as **degraded** (warning on the run and node card) |
| `mounts: [{path: ".", access: ro}]` | project ro |
| `mounts: [{path: "sub", access: rw}]` (narrow rw) | project ro, `sub` rw |
| `mounts: [{access: deny}]` | path hidden. Under None this is degraded; under Landlock deny inside an allowed tree is not enforceable, so it is also degraded |
| `gpu: true` | GPU devices passed through |
| `image: …` | container image for podman and docker |

### Policy → backend mapping

| Policy | bwrap | firejail | systemd-run | nsjail | podman/docker | Landlock | sandbox-exec |
|---|---|---|---|---|---|---|---|
| read-only system | `--ro-bind / /` | `--read-only=/` | `ProtectSystem=strict` | `--chroot / -Mo` (ro) | image rootfs | read-only access rights | `(deny file-write*)` |
| private `/tmp` | `--tmpfs /tmp` | `--private-tmp` | `PrivateTmp=yes` | `--tmpfsmount /tmp` | container `/tmp` | **shared** (rw) | shared |
| hidden `$HOME` | `--tmpfs $HOME` | `--private` / `--whitelist` | `ProtectHome=tmpfs` | `--tmpfsmount $HOME` | tmpfs home | home excluded from read rules | `(deny file-read* (subpath $HOME))` |
| rw path | `--bind-try` | `--whitelist` + `--read-write=` | `BindPaths=-` | `--bindmount` | `-v p:p:rw` | rw rule | `(allow file-write* …)` |
| ro path | `--ro-bind-try` | `--whitelist` + `--read-only=` | `BindReadOnlyPaths=-` | `--bindmount_ro` | `-v p:p:ro` | ro rule | `(allow file-read* …)` |
| deny dir / file | `--perms 0000 --tmpfs` / `--ro-bind /dev/null` | `--blacklist=` | `InaccessiblePaths=-` | tmpfs mode 0000 / `/dev/null` | tmpfs mode 000 / `/dev/null` | only outside allowed trees | `(deny file-read* file-write*)` |
| network off | `--unshare-net` | `--net=none` | `PrivateNetwork=yes` | default (new netns) | `--network=none` | `--no-net`: TCP bind/connect only, needs Landlock ABI ≥ 4 | `(deny network*)` |
| GPU | `--dev-bind-try` | omit `--no3d` | omit `PrivateDevices` | `--bindmount` | `--device` (+ `--gpus all` on docker) | n/a | n/a |
| privilege drop | user namespace, `--new-session` for non-TTY | `--nonewprivs --caps.drop=all --seccomp --noroot` | `NoNewPrivileges`, `PrivateUsers` | user namespace | `--cap-drop=all`, `no-new-privileges` | `no_new_privs` | n/a |

## Limitations

- **Linux**
  - Firejail, nsjail and systemd-run are verified by golden argv only. They were not run
    on the development machine (no firejail or nsjail installed; runit as PID 1, so there
    is no systemd user manager).
  - Landlock cannot hide a path inside an allowed tree. Network off only blocks TCP, and
    only on kernels with Landlock ABI ≥ 4 (6.7+). `/tmp` is shared with the host, and
    there is no PID or mount namespace. Treat it as a light, rootless fallback.
  - Container backends need the agent CLI inside the image, and the agent's UID must map
    to your user (`--userns=keep-id` / `--user uid:gid`).
  - The git common dir of a linked worktree is exposed rw, which covers every worktree of
    that repository.
- **macOS:** `sandbox-exec` is deprecated by Apple but still shipped. The generated SBPL
  profile has not been run on a real Mac in this change.
- **Windows:** backends are detected, but launches are not wrapped yet. The page marks them
  "Not supported yet", and selecting them is refused.
- **DimCode** is never sandboxed (shared daemon).
- Sandboxed CLI tabs skip OSC 7577 program-resume replay, because the replayed command
  would bypass the wrapper. They resume through their launch command instead.
