# Plugins & MCP Servers

Compiled-in plugins and external MCP servers are configured live in **Settings → Plugins** and **Settings → MCP** (persisted in Postgres with AES-256-GCM encrypted secrets). They are never added to the default toolset — attach them explicitly on a bot in **Settings → Bots**.

## Compiled-In Plugins

- **`searxng`** — web search against a self-hosted SearXNG instance.
- **`exa`** — web search via the Exa API.
- **`example`** — minimal reference plugin.

Plugin tools are namespaced as `<plugin>__<tool>` and receive trusted project context (`slug`/`name`) when called inside a project thread.

## MCP Servers

Nexus supports two MCP transports:

- **Stdio:** spawns a local child process with an allowlisted environment (`PATH`, `HOME`, `TMPDIR`, `TZ`, `SSL_CERT_FILE`, `SSL_CERT_DIR`, plus the server's configured encrypted `env` pairs). Server secrets (`DATABASE_URL`, `NEXUS_ENCRYPTION_KEY`) are never inherited. On NixOS, add launcher packages (`nodejs`, `uv`, etc.) to `services.nexus-agent.mcpPackages`.
- **Streamable HTTP:** connects to remote HTTP MCP endpoints with optional static headers or **OAuth 2.1 + PKCE (`S256`)**.

### MCP OAuth 2.1

- Requires `NEXUS_PUBLIC_URL` (no trailing slash) and public reachability of `GET <NEXUS_PUBLIC_URL>/oauth/client.json` (Client ID Metadata Document).
- Supports manual client overrides, CIMD (used automatically by Home Assistant `/api/mcp/assist`), and Dynamic Client Registration (RFC 7591).
- Access tokens refresh automatically in single-flight before expiry; revoked tokens transition the server to `needs auth` with a clear tool error rather than crash-looping.

## Limits & Runtime Toggles

- `NEXUS_PLUGIN_TIMEOUT_MS` (default `30000`) and `NEXUS_PLUGIN_MAX_OUTPUT_CHARS` (default `32768`) govern both plugins and MCP servers.
- Disabling a plugin or MCP server in Settings filters its tools out of live and hydrated threads between turns.
- Legacy env vars (`NEXUS_PLUGINS`, `NEXUS_SEARXNG_BASE_URL`, `NEXUS_SEARXNG_TOKEN`, `NEXUS_MCP_SERVERS_JSON`) are removed and fail boot if set.
