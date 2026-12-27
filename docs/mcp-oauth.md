# MCP OAuth 2.1 Setup

Nexus supports remote **Streamable HTTP** MCP servers authenticated via
**OAuth 2.1 + PKCE (`S256`)** following the MCP Authorization specification
(2025-06-18 / 2025-11-25): RFC 9728 Protected Resource Metadata discovery,
RFC 8414 Authorization Server Metadata discovery, Client ID Metadata Document
(CIMD), Dynamic Client Registration (RFC 7591), and optional manual client
credentials.

## Prerequisites

1. **Set `NEXUS_PUBLIC_URL`** to the exact public origin where browsers (and
   remote OAuth servers fetching CIMD) reach Nexus, with no trailing slash:

   ```sh
   NEXUS_PUBLIC_URL=https://nexus.example.com
   ```

   Nexus never trusts the incoming `Host` header to mint OAuth URLs. When
   `NEXUS_PUBLIC_URL` is unset, OAuth endpoints fail closed (`503`).
2. **Expose `GET /oauth/client.json` publicly** (no extra reverse-proxy auth in
   front of it). Nexus serves a static, secret-free Client ID Metadata Document
   at `<NEXUS_PUBLIC_URL>/oauth/client.json` declaring its `client_id` and
   `redirect_uris: ["<NEXUS_PUBLIC_URL>/mcp/oauth/callback"]`. Verify it is
   reachable before clicking **Connect**:

   ```sh
   curl -fsS "$NEXUS_PUBLIC_URL/oauth/client.json" | jq .
   ```
3. **Ensure `NEXUS_ENCRYPTION_KEY` is set** (required by Nexus). OAuth access
   tokens, refresh tokens, and optional client secrets are encrypted at rest
   with AES-256-GCM (`AAD = "mcp_server_oauth:" <> name`) and are never
   returned to the browser UI.

## Connecting Home Assistant (`/api/mcp/assist`)

Home Assistant's built-in **Model Context Protocol Server** integration
(`mcp_server`) exposes `https://<your-ha>/api/mcp/assist` and natively supports
URL-based client IDs (IndieAuth / CIMD), so **no manual OAuth client
registration is needed**:

1. In Home Assistant, enable the **Model Context Protocol Server** integration
   (Settings → Devices & Services → Add Integration → Model Context Protocol
   Server).
2. In Nexus, open **Settings → MCP** and click **Add MCP server**.
3. Fill in:
   - **Server name:** e.g. `home_assistant`
   - **Transport:** `HTTP (Streamable HTTP)`
   - **Endpoint URL:** `https://<your-ha>/api/mcp/assist`
   - **Authentication:** `OAuth 2.1`
   - Leave **Advanced (optional manual client overrides)** empty.
4. Click **Add server**. The server card appears with a `needs auth` badge.
5. Click **Connect** on the server card. Nexus discovers Home Assistant's OAuth
   endpoints and redirects your browser to Home Assistant to log in and approve
   access.
6. After approval, Home Assistant redirects back to
   `<NEXUS_PUBLIC_URL>/mcp/oauth/callback`, Nexus exchanges the authorization
   code with PKCE `S256`, probes `tools/list`, and returns you directly to
   **Settings → MCP** (`/?settings=mcp`) with the server `enabled` and
   connected.
7. Attach the `home_assistant` MCP server to any bot in **Settings → Bots**.

> **Reachability note:** Home Assistant must be able to reach
> `<NEXUS_PUBLIC_URL>/oauth/client.json` if it validates metadata documents, and
> Nexus must be able to reach `https://<your-ha>` over HTTPS (or loopback
> `127.0.0.1` / `::1` for local development).

## Other OAuth 2.1 MCP Servers (CIMD, DCR, or Manual Credentials)

When you click **Connect**, Nexus resolves the OAuth client identity in order:

1. **Manual overrides** (if you filled in `Client ID` / optional `Client Secret`
   under **Advanced** in the Add/Edit dialog). When a `Client Secret` is set,
   token and refresh requests authenticate with `client_secret_post`.
2. **CIMD:** `<NEXUS_PUBLIC_URL>/oauth/client.json` (used automatically when
   the server supports URL client IDs, including Home Assistant and MCP
   2025-11-25 servers).
3. **Dynamic Client Registration (RFC 7591):** used automatically if the
   authorization server advertises a `registration_endpoint` and CIMD is not
   used.

## Token Lifecycle, Refresh, and Reconnecting

- **Automatic single-flight refresh:** Nexus proactively refreshes expiring
  access tokens (60 seconds before `token_expires_at`, e.g. Home Assistant's
  30-minute tokens) and retries once on HTTP `401`. Concurrent tool calls
  coalesce onto a single `refresh_token` exchange so rotating refresh tokens
  are never double-spent.
- **Revoked tokens (`needs auth`):** If a refresh token is revoked in Home
  Assistant or the provider returns `invalid_grant`, the server transitions to
  `NeedsAuth` (rather than crash-looping). Existing threads hydrate cleanly and
  surface an honest tool error pointing to **Settings → MCP**. Click
  **Connect** / **Reconnect** on the server card to re-authorize.
- **Disconnect:** Clicking **Disconnect** clears stored access and refresh
  tokens (preserving any manual Advanced client overrides) and transitions the
  server to `NeedsAuth`.
- **KV-cache safe:** OAuth tokens live strictly in the HTTP transport layer and
  never alter frozen thread toolsets or LLM request bytes.
