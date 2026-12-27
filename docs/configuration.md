# Configuration

All server configuration is driven by environment variables. Syntax and
cross-field constraints are validated at boot (failing fast), while
external runtime dependencies such as sandbox binaries are checked when
used.

## Common footguns

- **`NEXUS_ENCRYPTION_KEY` is required** and must be base64 of **exactly 32
  random bytes** (`openssl rand -base64 32`). It encrypts provider API keys,
  plugin secrets, and MCP OAuth tokens at rest — losing or rotating it without
  migrating rows makes stored secrets unreadable.
- **`DATABASE_URL` vs `NEXUS_PG_*`:** The `nexus` server reads **only**
  `NEXUS_PG_*` (it ignores `DATABASE_URL`). `nexus/store/migrate` prefers
  `DATABASE_URL` and falls back to `NEXUS_PG_*`; `nexus/dev_seed` and
  `squirrel` read `DATABASE_URL`.
- **First-run `/setup` admin bootstrap:** A fresh database starts with zero
  accounts. Opening `/` in a browser redirects (`303`) to `/setup` to create
  the initial administrator account. `NEXUS_UI_TOKEN` is an optional static
  `admin` bearer token for headless automation; it is also accepted on
  protected browser routes but does not create a browser session.
- **`NEXUS_WORKSPACE_SANDBOX` defaults to `none`:** Setting
  `NEXUS_WORKSPACE_ROOT` enables local `bash`, `read_file`, `write_file`, and
  `list_dir`, but `bash` runs **unsandboxed** until `NEXUS_WORKSPACE_SANDBOX`
  is set to `bwrap` (recommended on Linux) or `nono` (also requires
  `NEXUS_WORKSPACE_STATE_DIR`).
- **Removed legacy plugin/MCP env vars fail boot:** `NEXUS_PLUGINS`,
  `NEXUS_SEARXNG_BASE_URL`, `NEXUS_SEARXNG_TOKEN`, and
  `NEXUS_MCP_SERVERS_JSON` are rejected at startup; configure plugins and MCP
  servers in **Settings → Plugins** and **Settings → MCP**.

## Core & HTTP

| Variable | Default | Meaning |
|---|---|---|
| `NEXUS_ENCRYPTION_KEY` | — | **Required.** Master key for encrypting provider API keys at rest (AES-256-GCM): base64 of exactly 32 random bytes (`openssl rand -base64 32`). |
| `NEXUS_HTTP_BIND` | `127.0.0.1` | Server bind address. |
| `NEXUS_HTTP_PORT` | `8080` | Server port. |
| `NEXUS_UI_TOKEN` | unset | Optional static `admin` bearer token (`Authorization: Bearer`) for headless HTTP API automation (e.g. NixOS VM tests and CI). Browser auth always uses Postgres-backed user accounts (`/setup`, `/login`) and `HttpOnly` cookie sessions; for scoped programmatic access, prefer per-account `nxk_...` API keys created in **Settings → Account**. |
| `NEXUS_SESSION_TTL_DAYS` | `30` | Browser session cookie lifetime in days (`1..365`). |
| `NEXUS_SECURE_COOKIES` | `false` | Force `Secure` and `__Host-` prefix on session cookies (also auto-enabled when `X-Forwarded-Proto: https` is present). |
| `NEXUS_PUBLIC_URL` | unset | Optional public origin (e.g. `https://nexus.example.com`) accepted by WebSocket/CSRF `Origin` checks behind reverse proxies, and **required for MCP OAuth 2.1** (used to mint `<origin>/oauth/client.json` and `<origin>/mcp/oauth/callback`; OAuth routes fail closed when unset). |
| `NEXUS_SYSTEM_PROMPT` | built-in concise assistant prompt | Default system prompt frozen onto newly created threads whose bot leaves `system_prompt` blank. The built-in default appends a codemode note while codemode is enabled (the default); explicitly set values are never modified. |
| `NEXUS_LOG_LEVEL` | `info` | Minimum server log level (`debug`, `info`, `warn`/`warning`, `error`). Emitted as single-line `logfmt` via Erlang `:logger`. |

## LLM streaming timeouts

| Variable | Default | Meaning |
|---|---|---|
| `NEXUS_SSE_FIRST_RESPONSE_TIMEOUT_MS` | `30000` | Timeout in ms waiting for the initial SSE HTTP response head. |
| `NEXUS_STREAM_IDLE_TIMEOUT_MS` | `120000` | Receive timeout in ms between SSE events while streaming. |

## Postgres

Persistence is mandatory: boot fails fast if Postgres is unreachable.
Defaults match `docker-compose.yml`.

| Variable | Default | Meaning |
|---|---|---|
| `NEXUS_PG_HOST` | `127.0.0.1` | Postgres host. |
| `NEXUS_PG_PORT` | `5433` | Postgres port. |
| `NEXUS_PG_DATABASE` | `nexus` | Database name. |
| `NEXUS_PG_USER` | `nexus` | Database user. |
| `NEXUS_PG_PASSWORD` | unset | Optional password; never logged or echoed. |

`nexus/store/migrate` prefers `DATABASE_URL` and falls back to
`NEXUS_PG_*` when unset; `nexus/dev_seed` and `squirrel` read
`DATABASE_URL`, e.g.:

```sh
DATABASE_URL=postgres://nexus@127.0.0.1:5433/nexus
```

## Agent & bot loop

| Variable | Default | Meaning |
|---|---|---|
| `NEXUS_MAX_TOOL_ITERATIONS` | `32` | Max model round-trips per user turn before the loop guard trips. |
| `NEXUS_MAX_BOT_HOPS` | `4` | Max hops in an inter-bot delivery chain (`>= 0`). |
| `NEXUS_DEFAULT_CONTEXT_WINDOW` | unset | Optional fallback context window in tokens (`4096..2147483647`) frozen onto threads whose bot leaves `context_window` unset. Blank is treated as unset (usage monitoring stays active without a percentage budget). |
| `NEXUS_COMPACTION_KEEP_TAIL_PCT` | `20` | Target share (`0..40`%) of a thread's `context_window` to keep verbatim after the compaction cut point, clamped to `2000..16000` tokens; threads without a `context_window` use a fixed `4000`-token tail (`0` keeps no tail). |
| `NEXUS_COMPACTION_MAX_TOKENS` | `4096` | `max_completion_tokens` ceiling (`512..2147483647`) for the cache-piggybacked compaction summarization call (further capped to `max(512, context_window / 4)` when a thread has a context budget). |
| `NEXUS_COMPACTION_ENABLED` | `true` | Master switch for post-turn **auto**-compaction; manual `/compact` and overflow recovery stay available when disabled. Accepts `1`/`true`/`yes`/`0`/`false`/`no` (case-insensitive); anything else fails boot. A **blank value disables** auto-compaction (it does not fall back to the default). |
| `NEXUS_COMPACTION_THRESHOLD_PCT` | `80` | Percentage of a thread's `context_window` (`50..95`) that triggers post-turn auto-compaction. The effective trigger is `min(context_window × pct / 100, context_window − reserve)` (`reserve` = summarization `max_completion_tokens` + 512), so small windows trigger below the configured percentage. Threads without a `context_window` (and no `NEXUS_DEFAULT_CONTEXT_WINDOW`) never auto-compact — manual `/compact` and overflow recovery still apply. |
| `NEXUS_COMPACTION_DELAY_MS` | `1500` | Post-turn debounce before spawning the auto-compaction worker; it runs while the KV cache is still warm. A debounce that fires while a new `Send` owns the request slot is invalidated by fire-time re-checks (dropped, or owed and re-armed after the turn); a running worker is cancelled outright. |

## Web fetch & search

| Variable | Default | Meaning |
|---|---|---|
| `NEXUS_HTTP_FETCH_MAX_BYTES` | `20000` | `http_fetch` response body cap per call. |
| `NEXUS_HTTP_FETCH_TIMEOUT_MS` | `15000` | Per-hop connect/receive timeout input in ms for `http_fetch` / `web_fetch`; a derived hard deadline (`2 * timeout + 2000 ms`) bounds the full hop (connect, TLS, response headers, and body streaming). |
| `NEXUS_HTTP_FETCH_ALLOW_PRIVATE` | `false` | Dev/test escape hatch allowing private/loopback targets in `http_fetch` / `web_fetch`. Keep `false` in production. |
| `NEXUS_WEB_FETCH_MAX_RAW_BYTES` | `1048576` | `web_fetch` compressed wire byte cap before decompression (`> 0`). |
| `NEXUS_WEB_FETCH_MAX_DECOMPRESSED_BYTES` | `8388608` | `web_fetch` decompressed byte cap for gzip/deflate responses (`> 0`). |
| `NEXUS_WEB_FETCH_DEFAULT_CHARS` | `12000` | `web_fetch` default `max_length` returned per call in characters (`> 0`). |
| `NEXUS_WEB_FETCH_MAX_CHARS` | `32000` | `web_fetch` hard upper clamp on `max_length` (`>= NEXUS_WEB_FETCH_DEFAULT_CHARS`). |
| `NEXUS_WEB_FETCH_CACHE_TTL_MS` | `600000` | `web_fetch` in-memory extracted-document cache TTL in ms (`0` disables caching). |

## Utility titles & tags

| Variable | Default | Meaning |
|---|---|---|
| `NEXUS_UTILITY_ENABLED` | `true` | Enables once-per-thread model-generated title/tag upgrades branched off the committed transcript's cached prefix. `false` keeps the heuristic first-message title. |
| `NEXUS_UTILITY_DELAY_MS` | `1500` | Debounce in ms after a turn commit before starting the utility side call. |

## Codemode

| Variable | Default | Meaning |
|---|---|---|
| `NEXUS_CODEMODE` | `true` | Registers the `codemode` Lua scripting tool (calls sibling tools and returns one compact result). Set `false` to opt out (keeps the default tool envelope byte-identical to pre-codemode). |
| `NEXUS_CODEMODE_TIMEOUT_MS` | `30000` | Per-script wall-clock deadline in ms (`>= 1000`). |
| `NEXUS_CODEMODE_MAX_OUTPUT_CHARS` | `32768` | Rendered output cap in characters (`>= 0`; head and tail preserved). |

## Plugins & MCP

Compiled-in plugins (such as `searxng`, `exa`, and `example`) and stdio or Streamable
HTTP MCP servers are configured and enabled live in **Settings → Plugins** and
**Settings → MCP** (persisted in Postgres with AES-256-GCM encrypted secrets,
environment variables, HTTP headers, and OAuth tokens). Plugin and MCP tools
never enter the default toolset; attach them via a bot template's explicit
toolset. For OAuth 2.1 setup (including Home Assistant's `/api/mcp/assist`),
see [MCP OAuth 2.1 setup](mcp-oauth.md).

An MCP server child receives only `PATH` (defaulted when the host has none),
`HOME`, `TMPDIR`, `TZ`, and `SSL_CERT_FILE`/`SSL_CERT_DIR` when set in nexus's
environment, with its configured encrypted `env` pairs overriding those values —
nothing else nexus holds (`DATABASE_URL`, `NEXUS_ENCRYPTION_KEY`, etc.) is
inherited (the rest is explicitly unset).

> Note: `NEXUS_PLUGINS`, `NEXUS_SEARXNG_BASE_URL`, `NEXUS_SEARXNG_TOKEN`, and
> `NEXUS_MCP_SERVERS_JSON` have been removed; if any of them are still set to a
> non-empty value at boot, Nexus exits with a clear error so existing installs
> cannot silently lose plugin or MCP server configuration.

| Variable | Default | Meaning |
|---|---|---|
| `NEXUS_PLUGIN_TIMEOUT_MS` | `30000` | Per-call wall-clock deadline in ms for plugins and MCP servers (`>= 100`). |
| `NEXUS_PLUGIN_MAX_OUTPUT_CHARS` | `32768` | Output cap in characters for plugin and MCP tool results/errors (`>= 0`). |

## Workspaces & sandboxing

| Variable | Default | Meaning |
|---|---|---|
| `NEXUS_WORKSPACE_ROOT` | unset | Directory under which workspace-enabled threads store managed workspaces (`threads/<id>` or bot-shared `bots/<bot-id>`) and, for new rows, per-thread temp dirs (`tmp/<id>`), created lazily; thread workspaces and temp dirs are frozen per thread, while bot-shared workspaces are frozen per bot (legacy rows keep `<root>/<thread-id>` and have no managed temp dir). When set, `bash`, `read_file`, `write_file`, and `list_dir` join the default toolset; when unset, saving a bot or creating a thread that requests them fails with `400`. |
| `NEXUS_WORKSPACE_SANDBOX` | `none` | OS sandbox backend for local `bash`: `none`, `bwrap` (Linux namespaces, primary), or `nono` (Landlock/Seatbelt). |
| `NEXUS_WORKSPACE_SANDBOX_BIN` | unset | Optional absolute path to `bwrap` or `nono` (requires sandbox `bwrap` or `nono`; unset searches `PATH`). |
| `NEXUS_WORKSPACE_TOOLCHAIN` | unset | Optional absolute path to an immutable toolchain directory (e.g. Nix `pkgs.buildEnv` with `bin/` and `etc/ssl`; requires sandbox `bwrap` or `nono`). |
| `NEXUS_WORKSPACE_STATE_DIR` | unset | Absolute directory for sandbox state/profiles outside `NEXUS_WORKSPACE_ROOT` (required when `NEXUS_WORKSPACE_SANDBOX=nono`). |
| `NEXUS_WORKSPACE_MAX_MEMORY_MB` | `1024` | Per-command memory cap in MiB (`>= 16`) when sandboxed: Linux cgroup v2 `memory.max` when delegated, otherwise `prlimit --as` when available. `prlimit --fsize` (256 MiB) applies on both paths when available. |
| `NEXUS_WORKSPACE_MAX_PIDS` | `64` | Per-command PID cap (`>= 4`) when sandboxed with Linux cgroup v2 delegation (`Delegate=cpu memory pids`). |
| `NEXUS_ENV_TIMEOUT_MS` | `60000` | Per-call wall-clock deadline in ms for `bash` (`>= 1000`; kills process group on Linux). |
| `NEXUS_ENV_MAX_OUTPUT_BYTES` | `262144` | Byte cap on `bash` output and `read_file` reads (`>= 1024`). |

Per-bot workspace sharing (`workspace_mode`: `thread` | `bot`) and outbound network tiers (`workspace_net`: `none` | `proxy` | `host`, plus optional `workspace_domains`) are configured per bot in **Settings → Bots** or via `POST`/`PATCH /bots`. `workspace_mode` is frozen onto each thread at creation, while `workspace_net` and `workspace_domains` are resolved live from the bot's current config on each turn (falling back to the thread's creation snapshot if the bot is deleted or the bot registry is unreachable). Workspace settings only take effect when `NEXUS_WORKSPACE_ROOT` is set, and OS-level network enforcement for `none` and `proxy` requires `NEXUS_WORKSPACE_SANDBOX=bwrap` or `nono` (under `none`, `bash` runs unsandboxed and `proxy` exports advisory `HTTP_PROXY`/`HTTPS_PROXY` env vars). Under `NEXUS_WORKSPACE_SANDBOX=bwrap`, `proxy` mode enforces full network-namespace isolation via a Unix socket and requires `python3` inside the sandbox mount set / toolchain for the in-namespace bridge. On Linux, `nono` uses Landlock port-only `--allow-connect-port <ephemeral_port>` rules (which block standard ports like 80/443/metadata but cannot restrict destination IP), so `bwrap` is recommended on Linux for strict `proxy` egress confinement.

## Remote nodes

| Variable | Default | Meaning |
|---|---|---|
| `NEXUS_NODE_IDLE_DAYS` | `7` | Delete node credentials unattended for this many days during the boot sweep (`0` disables the sweep). |
