# Docker Compose Deployment

Two ways to run nexus: the dev flow (this repo's `docker-compose.yml` +
`bin/dev-server`, Postgres on `127.0.0.1:5433`) and this deploy flow —
one command for someone who wants a self-contained stack. The two never
share names: the deploy stack lives in its own compose project
(`nexus-deploy`), with its own database container (`nexus-deploy-db`,
internal network only — never published to a host port) and its own
named volumes. Your dev Postgres on `5433` is untouched either way.

## Prerequisites

- Docker Engine with Compose v2 (`docker compose`)
- `openssl` (to generate `NEXUS_ENCRYPTION_KEY` and `NEXUS_PG_PASSWORD`)
- Network access on first build (`deploy/Dockerfile` runs `nix build .#nexus`
  inside `nixos/nix:2.36.1` to compile the Erlang shipment; subsequent builds
  reuse Docker layers)

## Files

| File | Role |
|---|---|
| `docker-compose.deploy.yml` | The deploy stack: server + Postgres + migrate. |
| `deploy/Dockerfile` | Builds the packaged server image (`nix build .#nexus`). |
| `deploy/deploy.env.example` | Secret template — copy to `deploy.env` (gitignored). |
| `.dockerignore` | Keeps the build context to the package inputs (`src/`, `priv/`, `sql/migrations/`, `nix/`, `test/`). |

## Setup

```sh
# 1. Secrets: copy the template and fill in both required values.
cp deploy/deploy.env.example deploy.env
#   NEXUS_ENCRYPTION_KEY: openssl rand -base64 32   (base64 of exactly 32 bytes)
#   NEXUS_PG_PASSWORD:    openssl rand -hex 24

# 2. Build and start. The one-shot nexus-migrate service runs before the
#    server, so the schema is always current on a fresh database.
docker compose --env-file deploy.env -f docker-compose.deploy.yml up -d --build
```

## Verification & first run

```sh
# Confirm nexus-migrate exited 0 and nexus + nexus-db are running:
docker compose --env-file deploy.env -f docker-compose.deploy.yml ps

# Liveness check against the published host:port (expected: {"ok":true}):
ADDR=$(docker compose --env-file deploy.env -f docker-compose.deploy.yml port nexus 8080)
curl -fsS "http://${ADDR}/healthz"

# Follow server logs if needed:
docker compose --env-file deploy.env -f docker-compose.deploy.yml logs -f nexus
```

Open `http://127.0.0.1:8080/` (or the `NEXUS_DEPLOY_HOST_PORT` you set in
`deploy.env`, printed by `docker compose ... port nexus 8080`) — a fresh
database has zero accounts and redirects (`303`) to `/setup` to create the
initial administrator account. For headless API automation, add
`NEXUS_UI_TOKEN` to `deploy.env` and pass it into `docker-compose.deploy.yml`,
or mint a per-account `nxk_...` API key in **Settings → Account**.

## Upgrading

```sh
docker compose --env-file deploy.env -f docker-compose.deploy.yml up -d --build
```

That is all — the `nexus-migrate` service re-runs and applies any new
migrations before the server starts. The migration runner is idempotent:
it applies pending migrations in ascending order inside a transaction
and refuses modified ones (checksum-verified against `schema_migration`).

## Notes & footguns

- **Port clash with the dev server.** Both default to host port `8080`.
  If `bin/dev-server` is running, set `NEXUS_DEPLOY_HOST_PORT` in
  `deploy.env` (e.g. `8081`) so the two do not fight over the port.
- **Database is not published.** Postgres listens only on the compose
  network (`nexus-db:5432`); nothing binds `5433` or any other host port.
  The compose file maps `NEXUS_PG_*` directly (the server ignores `DATABASE_URL`).
- **Workspaces & sandboxing.** `docker-compose.deploy.yml` mounts
  `nexus-deploy-workspaces` at `/var/lib/nexus/workspaces`, but leaves
  `NEXUS_WORKSPACE_ROOT` unset by default (workspace tools disabled). If you
  add `NEXUS_WORKSPACE_ROOT=/var/lib/nexus/workspaces`, note that the packaged
  image ships no `bwrap`/`nono`, so `NEXUS_WORKSPACE_SANDBOX` defaults to
  `none` (`bash` runs unsandboxed inside the container). For hardened
  sandboxing prefer the NixOS module ([docs/nixos.md](nixos.md)), which wires
  `bwrap` in.
- **Reverse proxy.** Behind TLS set `NEXUS_PUBLIC_URL` in
  `docker-compose.deploy.yml` (accepted by WebSocket/CSRF `Origin` checks and
  required for MCP OAuth 2.1). `NEXUS_SECURE_COOKIES=true` forces
  `Secure`/`__Host-` cookies.
- **Secrets.** `deploy.env` is gitignored. `NEXUS_ENCRYPTION_KEY` encrypts
  provider API keys, plugin secrets, and MCP OAuth tokens at rest — losing it
  makes existing encrypted rows unreadable, so back it up before `down -v`.
- **Data.** Postgres data and thread workspaces live in the named volumes
  `nexus-deploy_nexus-deploy-db-data` and `nexus-deploy_nexus-deploy-workspaces`.
  `docker compose down` keeps them; `down -v` destroys them.
