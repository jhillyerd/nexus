# Workspaces & Sandboxing

Local workspace tools let bots run shell commands and manipulate files inside managed directories under `NEXUS_WORKSPACE_ROOT`.

## Tools

When `NEXUS_WORKSPACE_ROOT` is set, four tools join the default bot toolset:

- **`bash`** — run shell commands (wall-clock deadline `NEXUS_ENV_TIMEOUT_MS`, default `60000` ms; output cap `NEXUS_ENV_MAX_OUTPUT_BYTES`, default `262144` bytes).
- **`read_file`** — read files confined to the workspace (same byte cap).
- **`write_file`** — write files confined to the workspace.
- **`list_dir`** — list directory contents confined to the workspace.

Every workspace tool accepts a free-string `target` parameter: `"workspace"` routes to the local managed directory; any other name routes to a paired remote `nexus-tui` node.

When `NEXUS_WORKSPACE_ROOT` is unset, saving a bot or creating a thread that requests workspace tools fails with `400`; existing threads with frozen workspace roots continue using their persisted directories.

## Directory Modes (`workspace_mode`)

- **`thread` (default):** isolated directory per thread (`<root>/threads/<thread_id>`).
- **`bot`:** persistent directory shared across all threads of the same bot (`<root>/bots/<bot_id>`).
- **Project override:** threads in a project share `<root>/projects/<slug>` regardless of `workspace_mode`.
- Every new thread also receives a private ephemeral temp dir (`<root>/tmp/<thread_id>`).

`bash` spawns with an allowlisted environment (`PATH`, `HOME`, `TMPDIR`, `TZ`, `SSL_CERT_FILE`, `SSL_CERT_DIR`) — server secrets such as `DATABASE_URL` and `NEXUS_ENCRYPTION_KEY` are never inherited.

## Sandboxing (`NEXUS_WORKSPACE_SANDBOX`)

| Backend | Behavior |
|---|---|
| `none` (default) | **Unsandboxed** `bash` (dev/container convenience). File tools remain lexically confined. |
| `bwrap` | Linux namespaces (recommended on Linux). Supports immutable `NEXUS_WORKSPACE_TOOLCHAIN`, cgroup v2 `memory.max` / `pids.max` caps, and strict network isolation. |
| `nono` | Landlock/Seatbelt confinement. Requires `NEXUS_WORKSPACE_STATE_DIR` outside `NEXUS_WORKSPACE_ROOT`. |

## Outbound Network Policy (`workspace_net`)

Configured per bot in **Settings → Bots** and resolved live on each turn:

- **`none` (default):** offline inside the sandbox (enforced by OS sandbox under `bwrap`/`nono`).
- **`proxy`:** SSRF-guarded HTTP/HTTPS egress proxy blocking private/loopback/metadata IPs. Optional `workspace_domains` restricts allowed hostnames (exact `example.com` or `*.example.com`; empty allows public internet). Under `bwrap`, uses full `--unshare-net` + Unix socket bridge (requires `python3` in the sandbox toolchain). Under `none`, only exports advisory `HTTP_PROXY`/`HTTPS_PROXY` env vars.
- **`host`:** unrestricted host networking.
