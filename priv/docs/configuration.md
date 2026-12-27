# Operator Configuration & Auth

Server configuration is driven by environment variables validated at boot. For the full variable table and NixOS/Docker guides, see `docs/configuration.md`, `docs/nixos.md`, and `docs/deploy.md` in the nexus repository.

## Required & Core Settings

- **`NEXUS_ENCRYPTION_KEY`** *(required)* — base64 of exactly 32 random bytes (`openssl rand -base64 32`). Encrypts provider API keys, plugin secrets, and MCP OAuth tokens at rest. Back it up: losing it makes encrypted rows unreadable.
- **`NEXUS_HTTP_BIND`** (`127.0.0.1`) / **`NEXUS_HTTP_PORT`** (`8080`) — HTTP listen address. Health check: `GET /healthz` → `200 {"ok":true}`.
- **`NEXUS_PUBLIC_URL`** — optional public origin (`https://nexus.example.com`, no trailing slash) accepted by WebSocket/CSRF `Origin` checks behind a reverse proxy (when unset, an `Origin` matching `Host` is accepted); required for MCP OAuth 2.1.
- **`NEXUS_SECURE_COOKIES`** (`false`) — forces `Secure` and `__Host-` session cookies (also auto-enabled when `X-Forwarded-Proto: https` is forwarded).

## Postgres (`DATABASE_URL` vs `NEXUS_PG_*`)

Persistence is mandatory; boot fails fast if Postgres is unreachable.

- The **`nexus` server** reads only `NEXUS_PG_HOST` (`127.0.0.1`), `NEXUS_PG_PORT` (`5433`), `NEXUS_PG_DATABASE` (`nexus`), `NEXUS_PG_USER` (`nexus`), and `NEXUS_PG_PASSWORD`. It ignores `DATABASE_URL`.
- **`nexus/store/migrate`** prefers `DATABASE_URL` and falls back to `NEXUS_PG_*`.
- **`nexus/dev_seed`** and **`squirrel`** read `DATABASE_URL`.

## Authentication & Roles

- **First run:** a fresh database has zero accounts. Visiting `/` redirects (`303`) to `/setup` to create the initial administrator account.
- **Roles:** `admin` (full access including Providers, Bots, Plugins, MCP, Users), `member` (threads and `/nodes`), `readonly` (permitted read-only UI and API routes; e.g. `GET /nodes` requires `member`).
- **Credentials:**
  - Browser `HttpOnly` cookie sessions (`/setup`, `/login`, `POST /logout`; lifetime `NEXUS_SESSION_TTL_DAYS`, default `30`).
  - Per-account scoped API keys (`Authorization: Bearer nxk_...`) minted in **Settings → Account**.
  - Optional static `NEXUS_UI_TOKEN` (`admin` bearer token for headless automation; also accepted on protected browser routes but does not create a browser session).

## High-Impact Runtime Flags

- `NEXUS_WORKSPACE_ROOT` (unset) / `NEXUS_WORKSPACE_SANDBOX` (`none` | `bwrap` | `nono`) — defaults to `none` (unsandboxed `bash`); use `bwrap` on Linux for production confinement.
- `NEXUS_CODEMODE` (`true`) — enables the Lua `codemode` tool (`false` opts out).
- `NEXUS_MAX_TOOL_ITERATIONS` (`32`) / `NEXUS_MAX_BOT_HOPS` (`4`) — loop and inter-bot delegation guards.
- `NEXUS_UTILITY_ENABLED` (`true`) — once-per-thread model-generated title/tag upgrades.
