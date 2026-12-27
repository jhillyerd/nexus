# NixOS Deployment

Nexus ships a Nix flake with a packaged Erlang shipment (`nexus` and
`nexus-migrate`), an overlay, a hardened NixOS module
(`services.nexus-agent`), and Linux evaluation/VM checks.

## Flake outputs

| Output | Description |
|---|---|
| `packages.<system>.default` / `.nexus` | Packaged server (`bin/nexus`) and migration runner (`bin/nexus-migrate`), including `priv/` assets and `sql/migrations/`. |
| `overlays.default` | Adds `pkgs.nexus-agent`. |
| `nixosModules.default` / `.nexus-agent` | Configures `services.nexus-agent` (`nexus-agent.service`). |
| `checks.<linux-system>.nixos-module-hardening` | Pure evaluation check verifying systemd hardening flags across sandbox modes. |
| `checks.<linux-system>.nixos-service` | End-to-end NixOS VM test covering PostgreSQL provisioning, migrations, bearer auth, cgroup v2 delegation, and `bwrap` workspace execution. |

## Quickstart

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    nexus.url = "github:jhillyerd/nexus";
  };

  outputs = { nixpkgs, nexus, ... }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        nexus.nixosModules.default
        {
          services.nexus-agent = {
            enable = true;

            # Pass quoted string paths (or sops-nix / agenix paths) so secrets
            # are never copied into the world-readable /nix/store.
            environmentFile = "/run/secrets/nexus.env";

            database = {
              createLocally = true;
              passwordFile = "/run/secrets/nexus-pg-password";
            };

            workspace = {
              enable = true;
              sandbox = "bwrap";
            };
          };
        }
      ];
    };
  };
}
```

## Secrets

Never pass an unquoted Nix path literal (such as `/run/secrets/nexus.env`)
to `environmentFile` or `database.passwordFile`, because Nix copies
unquoted paths into `/nix/store`. Use quoted strings or paths exposed by
`sops-nix` / `agenix`.

- **`environmentFile`** — systemd `EnvironmentFile` holding runtime
  secrets:
  - `NEXUS_ENCRYPTION_KEY` (**required**): base64 of exactly 32 random bytes
    (`openssl rand -base64 32`), used to encrypt provider API keys, plugin
    secrets, and MCP OAuth tokens at rest.
  - `NEXUS_UI_TOKEN` (optional): static `admin` bearer token
    (`Authorization: Bearer`) for headless HTTP API automation. Browser auth
    always uses Postgres-backed user accounts (`/setup`, `/login`) and
    `HttpOnly` cookie sessions; for scoped API access, prefer per-account
    `nxk_...` keys minted in **Settings → Account**.
  - > **Upgrading:** `NEXUS_PLUGINS`, `NEXUS_SEARXNG_BASE_URL`,
    > `NEXUS_SEARXNG_TOKEN`, and `NEXUS_MCP_SERVERS_JSON` have been removed.
    > If any of them are still set in this file, Nexus refuses to boot; remove
    > them and configure plugins and MCP servers in **Settings → Plugins** and
    > **Settings → MCP**.
- **`database.passwordFile`** — single-line PostgreSQL password loaded via
  systemd `LoadCredential` (`pg-password`) and exported as
  `NEXUS_PG_PASSWORD` to both `nexus-migrate` and `nexus`. (Both binaries
  consume `NEXUS_PG_*` wired by the module; do not set `DATABASE_URL` in
  `environmentFile`.)

## PostgreSQL & migrations

- **Local database (`database.createLocally = true`, default):** enables
  `services.postgresql` (default port `5432`), creates the database and
  role, fixes database ownership when `database.name != database.user`,
  and synchronizes `database.passwordFile` onto the local Postgres role in
  a root `ExecStartPre` step. Requires a local `database.host`
  (`127.0.0.1`, `localhost`, or `::1`) and `[a-zA-Z0-9_-]+` names for
  `database.user` and `database.name`.
- **External database (`database.createLocally = false`):** configure
  `database.host`, `database.port`, `database.name`, `database.user`, and
  `database.passwordFile` (if password auth is used).
- **Migrations (`database.runMigrations = true`, default):** runs
  `nexus-migrate` in `ExecStartPre` before starting the server.

## Workspace sandboxing & toolchain

When `workspace.enable = true` (default), Nexus exposes the local
workspace tools (`bash`, `read_file`, `write_file`, `list_dir`) under
`workspace.root` (default `/var/lib/nexus/workspaces`), organized into
per-thread (`threads/<id>`), bot-shared (`bots/<bot_id>`), and ephemeral
temp (`tmp/<id>`) directories.

| Option | Default | Notes |
|---|---|---|
| `workspace.sandbox` | `"bwrap"` | `"bwrap"` (recommended on Linux), `"nono"`, or `"none"`. |
| `workspace.sandboxPackage` | `pkgs.bubblewrap` / `pkgs.nono` | Override to supply a custom sandbox package. |
| `workspace.root` | `"/var/lib/nexus/workspaces"` | `NEXUS_WORKSPACE_ROOT`. Paths outside `/var/lib/nexus` automatically get `tmpfiles.rules` (`0750`) and `ReadWritePaths`. |
| `workspace.stateDir` | `"/var/lib/nexus/sandbox-state"` | `NEXUS_WORKSPACE_STATE_DIR`. Required for `"nono"`; must not overlap `workspace.root`. |
| `workspace.packages` | Curated CLI set | Built with `pkgs.buildEnv` (linking `/bin` and `/etc`) into an immutable `NEXUS_WORKSPACE_TOOLCHAIN`. Applies only to workspace `bash` commands, not stdio MCP servers (use `mcpPackages` for those). |
| `workspace.maxMemoryMb` | `1024` | Per-command memory cap in MiB (`16..1048576`). |
| `workspace.maxPids` | `64` | Per-command PID cap (`4..65536`, enforced via cgroup v2 delegation). |
| `workspace.timeoutMs` | `60000` | Per-call `bash` wall-clock timeout in ms (`1000..3600000`). |
| `workspace.maxOutputBytes` | `262144` | Per-call byte cap for `bash` output and `read_file` reads. |

### Customizing `workspace.packages`

Setting `workspace.packages` replaces the module default, so keep `bash`
(required by the `bash` tool), `cacert` (TLS certificates for HTTPS), and
`python3` (required by the in-namespace proxy bridge when any bot uses
`workspace_net = "proxy"` under `bwrap`):

```nix
services.nexus-agent.workspace.packages = with pkgs; [
  bash
  coreutils
  gnugrep
  gnused
  gawk
  findutils
  jq
  curl
  gitMinimal
  ripgrep
  python3
  sqlite
  cacert
  util-linux
  procps
  # Additional tools for your bots:
  fd
  yq-go
];
```

Per-bot workspace sharing (`workspace_mode`: `thread` | `bot`) and
outbound network tiers (`workspace_net`: `none` | `proxy` | `host`, plus
optional `workspace_domains`) are configured per bot in **Settings → Bots**
or via `POST`/`PATCH /bots` (see [docs/api.md](api.md#bots) and
[docs/configuration.md](configuration.md#workspaces--sandboxing)).

## Systemd hardening & cgroup v2 delegation

`nexus-agent.service` runs as a dedicated `nexus:nexus` system user with
`StateDirectory = "nexus"` (`0750`), `ProtectSystem = "strict"`,
`ProtectHome = true`, `PrivateTmp = true`, `NoNewPrivileges = true`,
`ProtectKernelModules = true`, `ProtectClock = true`,
`LockPersonality = true`, `RestrictRealtime = true`, and
`RestrictSUIDSGID = true`.

A few directives are deliberately relaxed only when required:

- **`MemoryDenyWriteExecute = false`** — required by the Erlang/OTP BEAM
  JIT.
- **`Delegate = "cpu memory pids"` and `ProtectControlGroups = false`**
  (when `workspace.enable` and `workspace.sandbox != "none"`) — lets Nexus
  rehome the BEAM into a `beam/` leaf cgroup and isolate each sandboxed
  `bash` command in a transient `ws-*` sub-cgroup with `memory.max` and
  `pids.max`.
- **`RestrictNamespaces = false`, `ProtectKernelTunables = false`,
  `ProtectKernelLogs = false`, `ProtectHostname = false`** (only when
  `workspace.sandbox = "bwrap"`) — `bwrap` creates unprivileged
  user/mount/PID/net namespaces and mounts a fresh `--proc /proc`. The
  three `Protect*` directives leave locked read-only child mounts under
  `/proc`, which causes the kernel's `mount_too_revealing()` check to
  reject `--proc /proc` with `EPERM`.

## Optional integrations & reverse proxy

Additional module options cover `publicUrl`, `mcpPackages`, `codemode`,
`utility`, `nodeIdleDays`, `logLevel`, `systemPrompt`, `openFirewall`, and
`extraEnvironment` (see [nix/module.nix](../nix/module.nix) for all options and
[docs/configuration.md](configuration.md) for environment variable semantics).
Compiled-in plugins (`searxng`, `example`) and stdio MCP servers are enabled
and configured live in **Settings → Plugins** and **Settings → MCP** (persisted
in Postgres with encrypted secrets/env) rather than via NixOS module options.
Stdio MCP servers run with an allowlisted child environment (`PATH`, `HOME`,
`TMPDIR`, `TZ`, `SSL_CERT_FILE`, `SSL_CERT_DIR`, plus their configured `env`
entries) so BEAM secrets never leak to MCP subprocesses.

Bare stdio MCP server commands (`npx`, `uvx`, etc.) are resolved against the
`nexus-agent.service` unit `PATH`, which on NixOS only includes minimal system
utilities by default and does **not** include `workspace.packages`. To make
MCP server launchers available to Nexus, add their packages to `mcpPackages`:

```nix
services.nexus-agent.mcpPackages = with pkgs; [
  nodejs # provides npx
  # uv   # provides uvx
];
```

By default Nexus binds to `127.0.0.1:8080`. When placing it behind a
reverse proxy, set `publicUrl` (exports `NEXUS_PUBLIC_URL`, accepted by
WebSocket/CSRF `Origin` checks and required for MCP OAuth 2.1), enable
WebSocket upgrades for `/ws` (web UI) and `/node/ws` (remote node TUIs),
and forward `X-Forwarded-Proto: https` (or set `NEXUS_SECURE_COOKIES=true`
in `extraEnvironment`) so session cookies use `Secure` and `__Host-`:

```nix
services.nexus-agent.publicUrl = "https://nexus.example.com";

services.nginx = {
  enable = true;
  virtualHosts."nexus.example.com" = {
    forceSSL = true;
    enableACME = true;
    locations."/" = {
      proxyPass = "http://127.0.0.1:8080";
      proxyWebsockets = true;
    };
  };
};
```

## Verification & troubleshooting

- **Run the flake checks on Linux:**
  ```sh
  nix build .#checks.x86_64-linux.nixos-module-hardening
  nix build .#checks.x86_64-linux.nixos-service
  ```
- **Inspect the running service & first-run bootstrap:**
  ```sh
  systemctl status nexus-agent
  journalctl -u nexus-agent -f
  curl -fsS http://127.0.0.1:8080/healthz   # expected: {"ok":true}
  ```
  On a fresh database, open your Nexus URL in a browser: `/` redirects (`303`)
  to `/setup` to create the initial `admin` account.
- **Confirm cgroup v2 delegation is active:**
  ```sh
  cat /sys/fs/cgroup/system.slice/nexus-agent.service/cgroup.controllers
  # should include: memory pids
  stat -c %U /sys/fs/cgroup/system.slice/nexus-agent.service/cgroup.subtree_control | grep -qx nexus
  ```
  (`cgroup.controllers` lists available controllers and systemd chowns `cgroup.subtree_control` to `services.nexus-agent.user` — `nexus` by default — when `Delegate=` is active; Nexus enables `+memory +pids` lazily on the first sandboxed `bash` call.)
- **Run live Linux sandbox escape probes from a source checkout:**
  ```sh
  NEXUS_VERIFY_SANDBOX=bwrap gleam run -m nexus/workspace/verify
  ```
