---
title: Nexus — MCP OAuth 2.1 Authorization (Streamable HTTP MCP Servers)
status: completed
tags: [computing, self-hosting, mcp, oauth, gleam, beam, security]
updated: 2026-12-17
---

# MCP OAuth 2.1 Authorization for Remote Streamable HTTP Servers

Related: `nexus-mvo7` (MCP Streamable HTTP transport, #258), `docs/plans/completed/plugin-config.md` (DB-backed MCP registry & Settings UI), `docs/plans/completed/auth.md` (nexus session auth & CSRF).

**Thesis.** Nexus already speaks Streamable HTTP (`src/nexus/tools/mcp_http.gleam`, MCP 2025-06-18) with AES-256-GCM encrypted static headers (`headers_encrypted`). That works for static bearer tokens (including Home Assistant Long-Lived Access Tokens), but cannot authenticate against OAuth-protected remote MCP servers — such as Home Assistant's native `mcp_server` browser login (`https://<ha>/api/mcp/assist`), Linear, Notion, or Cloudflare MCP servers — which issue short-lived access tokens (e.g. 30 minutes in HA) via OAuth 2.1 + PKCE and rotate refresh tokens.

Because nexus is already a self-hosted web application with Mist HTTP routes (`src/nexus/web.gleam`), `NEXUS_PUBLIC_URL` (`src/nexus/config.gleam`), Postgres + `NEXUS_ENCRYPTION_KEY`, and an admin-gated Settings → MCP UI, it can implement the **MCP Authorization specification (2025-06-18 / 2025-11-25)** natively on the server without ephemeral localhost callback listeners:

- **Zero manual client registration for Home Assistant:** Nexus serves a public Client ID Metadata Document (CIMD) at `<origin>/oauth/client.json` and uses that URL as `client_id`. Home Assistant's IndieAuth-flavored OAuth API accepts URL client IDs natively when `redirect_uri` shares the origin or appears in the metadata document.
- **Broad MCP ecosystem compatibility:** Discovery follows RFC 9728 (Protected Resource Metadata) → RFC 8414 (Authorization Server Metadata), with client identity resolution falling back cleanly across **CIMD → Dynamic Client Registration (RFC 7591) → optional manual `client_id`/`client_secret`**.
- **KV-cache & frozen-toolset safe by construction:** OAuth tokens live strictly at the HTTP transport layer (`mcp_http` / `mcp_registry`), never in `thread_toolset` or LLM request envelopes. Token refreshes and re-authorizations change zero request bytes on existing threads.

---

## Vocabulary

- **Auth mode (`mcp_server.auth_mode`)** — `'headers'` (default; static encrypted headers, unchanged) or `'oauth'` (OAuth 2.1 browser authorization + automatic refresh).
- **CIMD (Client ID Metadata Document)** — public JSON document served at `GET /oauth/client.json` declaring nexus's `client_id`, `client_name`, and `redirect_uris`, used directly as `client_id` for Home Assistant and MCP 2025-11-25 servers.
- **Pending auth state** — short-lived (10 min), single-use in-memory record keyed by random `state` binding `(server_name, admin_user_id, code_verifier, redirect_uri, resource_url, token_endpoint, client_id, client_secret)` across the browser redirect round-trip.
- **`NeedsAuth` status** — new `mcp_registry.ServerStatus` variant for an enabled OAuth server that has not yet been authorized or whose refresh token was rejected (`invalid_grant`). Distinct from `Errored(reason)` so Settings → MCP renders a clear **Connect / Reconnect** action rather than a generic crash error.

---

## Design summary

### 1. Schema (`sql/migrations/0012_mcp_oauth.sql`)

Singular, unquoted-safe table/column names; `timestamptz` read as epoch seconds via `extract(epoch from x)::int8`.

```sql
ALTER TABLE mcp_server
  ADD COLUMN auth_mode text NOT NULL DEFAULT 'headers'
    CHECK (auth_mode IN ('headers', 'oauth'));

ALTER TABLE mcp_server
  ADD CONSTRAINT mcp_server_auth_mode_transport_check CHECK (
    (transport = 'stdio' AND auth_mode = 'headers')
    OR
    (transport = 'http')
  );

CREATE TABLE mcp_server_oauth (
  -- Parent PK is mcp_server(name) rather than an id column, so this FK
  -- deliberately uses mcp_server_name instead of <parent>_id.
  mcp_server_name        text PRIMARY KEY
                           REFERENCES mcp_server(name) ON DELETE CASCADE,
  client_id              text,
  authorization_endpoint text,
  token_endpoint         text,
  scopes                 text NOT NULL DEFAULT '',
  secrets_encrypted      bytea,
  token_expires_at       timestamptz,
  key_version            int NOT NULL DEFAULT 1,
  updated_at             timestamptz NOT NULL
);
```

Why a child table `mcp_server_oauth` instead of adding nullable columns to `mcp_server`:
- Avoids widening `mcp_server_transport_columns_check` with a third matrix of nullability rules.
- Token refreshes update only `mcp_server_oauth` without rewriting `mcp_server` configuration rows.
- `ON DELETE CASCADE` removes OAuth credentials atomically when a server is deleted.
- `secrets_encrypted` packs `{ "access_token", "refresh_token", "client_secret" }` as one AES-256-GCM envelope with `AAD = "mcp_server_oauth:" <> name`. Keeping `token_expires_at` and `client_id` unencrypted lets masked UI reads and boot status checks inspect expiry without decrypting secrets.

### 2. OAuth 2.1 Discovery & Codecs (`src/nexus/tools/mcp_oauth.gleam`)

Pure sans-I/O codecs + bounded HTTP discovery over an injectable `HttpClient` seam (offline-testable in `gleam test`, zero live network calls).

> **Library check (P2):** Evaluate `flwr_oauth2` against nexus's current `gleam.toml` bounds (`gleam_http >= 4.3.0`, `gleam_json >= 3.1.0`, `gleam_crypto >= 1.6.0`). Use it for RFC 6749 / 7235 / 7636 / 8414 codecs if its dependency bounds align cleanly; otherwise implement the small pure codec surface directly on `gleam_crypto` + `gleam_http` + `gleam_json` with zero new dependencies.

Discovery sequence for an MCP URL (e.g. `https://homeassistant.example.com/api/mcp/assist`):
1. **Protected Resource Metadata (RFC 9728):**
   - Probe the MCP URL (or inspect a `401` response's `WWW-Authenticate: Bearer resource_metadata="..."` parameter).
   - Fallback when `resource_metadata` is absent: try path-inserted `https://<host>/.well-known/oauth-protected-resource<path>` then root `https://<host>/.well-known/oauth-protected-resource`.
   - Extract `authorization_servers[0]` (defaulting to the MCP URL's origin if omitted) and optional `scopes_supported`.
2. **Authorization Server Metadata (RFC 8414):**
   - Fetch `https://<as-host>/.well-known/oauth-authorization-server` (and path-inserted variant if `<as>` has a path).
   - Extract `authorization_endpoint`, `token_endpoint`, optional `registration_endpoint`, and `code_challenge_methods_supported`.
3. **Client ID resolution (in order):**
   - Manual `client_id` (and optional `client_secret`) if configured by the admin.
   - **CIMD:** `<nexus_origin>/oauth/client.json` (works natively with Home Assistant and MCP 2025-11-25 servers).
   - **DCR (RFC 7591):** POST to `registration_endpoint` if advertised and CIMD is not supported / rejected.
   - When a manual or DCR-issued `client_secret` is present, both the authorization-code and `refresh_token` exchanges authenticate using `client_secret_post` (pinned so P2's codec has one well-defined branch; public CIMD clients use `token_endpoint_auth_method: "none"` + PKCE).
4. **URL & body safety:**
   - All discovered URLs (`authorization_endpoint`, `token_endpoint`, `registration_endpoint`, `resource_metadata`) must pass HTTP URL validation extending the existing `net.validate_url` (`https://`, or `http://` with loopback IP literals `127.0.0.0/8` / `::1` only — never hostname-resolved private/link-local ranges; no embedded credentials).
   - All discovery and token responses enforce a tight byte cap (e.g. 64 KiB) while reading.

### 3. Browser Authorization Flow (`src/nexus/web.gleam`)

Three new Mist routes:

| Route | Auth | Purpose |
|---|---|---|
| `GET /oauth/client.json` | Public (unauthenticated) | Serves the CIMD JSON document (`client_id`, `client_name: "nexus"`, `redirect_uris: ["<origin>/mcp/oauth/callback"]`, `grant_types`, `response_types`, `token_endpoint_auth_method: "none"`). Contains no secrets. |
| `GET /mcp/<name>/oauth/start` | Admin (`protected_browser` extended with an admin role check — `protected_browser` currently authenticates only and takes no `RequiredPerm`) | Runs discovery if endpoints aren't cached, generates 32-byte random `state` + PKCE `code_verifier`/`S256` `code_challenge`, stores pending auth entry (10-min TTL, bounded table), responds `303` to `authorization_endpoint` with `resource=<mcp_url>`. |
| `GET /mcp/oauth/callback` | Admin (`protected_browser` + admin role check) | Validates `state` exists, is unexpired, matches the authenticated admin's `user_id`, and matches the stored redirect origin (consumes `state` single-use). Exchanges `code` + `code_verifier` at `token_endpoint`, persists encrypted tokens via `mcp_registry.complete_oauth`, and redirects `303` back to Settings → MCP. |

Origin resolution for `client_id` / `redirect_uri`:
- Uses `cfg.public_url` (`NEXUS_PUBLIC_URL`) when set; otherwise **fails closed** with an admin-visible error instructing the operator to set `NEXUS_PUBLIC_URL` (the request `Host` header is client-controlled and must never mint `client_id` / `redirect_uri`; `pair_base` uses boot config only). The callback re-validates the redirect origin against the one stored in the pending-auth state.
- Nexus's session cookie already uses `SameSite=Lax` (`src/nexus/web.gleam:2096`), so top-level `302/303` redirects from Home Assistant back to `/mcp/oauth/callback` carry the admin session cookie cleanly.

### 4. Dynamic Auth Header & Single-Flight Refresh (`mcp_http` + `mcp_registry`)

Home Assistant access tokens expire every 30 minutes (`expires_in: 1800`).

- **Dynamic header seam in `mcp_http.gleam`:**
  - Add an optional `auth_provider: Option(fn(Bool) -> Result(String, String))` (`force_refresh: Bool -> Result(bearer_value, reason)`) alongside static `headers`.
  - Before each `POST` / `DELETE`, resolve the current `Authorization: Bearer <token>` header from `auth_provider(False)`.
  - On `HTTP 401` (when `auth_provider` is `Some`), call `auth_provider(True)` once and retry the POST once. If refresh fails or the retry still returns `401`, emit the error and let `mcp_registry` mark the server `NeedsAuth`.
- **Single-flight refresh in `mcp_registry.gleam`:**
  - `mcp_registry` (or a small helper actor owned by it) serializes refresh per server name so concurrent `tools/call` workers hitting an expiring token coalesce onto a single `grant_type=refresh_token` request — never double-spending a rotating refresh token.
  - Proactive refresh triggers when `now >= token_expires_at - 60`.
  - Rotated `access_token` / `refresh_token` / `token_expires_at` are encrypted and persisted to `mcp_server_oauth` before replying to waiters.
  - On `invalid_grant` (revoked in HA) or missing tokens at boot, the server enters `NeedsAuth` (not `Errored` crash-looping). Its `ForeignServer` registration stays mounted if enabled so frozen threads hydrate cleanly and surface an honest tool error ("MCP server '<name>' requires OAuth re-authorization in Settings → MCP") until reconnected.

### 5. Settings → MCP UI (`src/nexus/ui/settings.gleam`)

- When transport is **HTTP**, show an **Authentication** selector: `Static headers` (existing UI) vs `OAuth 2.1`.
- In `OAuth 2.1` mode:
  - Hide the raw headers editor (or keep non-Authorization custom headers optional).
  - Provide a collapsible **Advanced** section for optional manual `Client ID`, `Client Secret`, and `Scopes` overrides (empty by default for Home Assistant / CIMD / DCR).
  - On the server card:
    - `NeedsAuth` badge + **Connect** (or **Reconnect**) link (`href="/mcp/<name>/oauth/start"`, full-page navigation out of the Lustre shadow DOM so the browser follows the `303` redirect to HA).
    - When connected: muted expiry/status line + **Reconnect** and **Disconnect** actions.
- Never render or transmit access tokens, refresh tokens, or client secrets to the UI.

---

## Phases

1. **P1: Schema migration, store queries, and `mcp_server_oauth` persistence**
   - `sql/migrations/0012_mcp_oauth.sql`, SQL queries (`upsert_mcp_server_oauth.sql`, `get_mcp_server_oauth.sql`, `delete_mcp_server_oauth.sql`, updated `list_mcp_servers.sql` & `upsert_mcp_server.sql`), `squirrel` regen, `store.gleam` + `test/store_mock.gleam`, `migrate_test.gleam`.
2. **P2: OAuth 2.1 discovery, PKCE, and token exchange (`nexus/tools/mcp_oauth`)**
   - Evaluate `flwr_oauth2` compatibility; implement RFC 9728 / RFC 8414 discovery, PKCE `S256`, CIMD/DCR/manual client resolution, auth URL builder, and code/refresh token exchange with full offline unit tests.
3. **P3: Dynamic auth header provider & single-flight refresh (`mcp_http` + `mcp_registry`)**
   - `mcp_http` dynamic `auth_provider` + single `401` retry; `mcp_registry` `NeedsAuth` status, encrypted `mcp_server_oauth` read/write, single-flight proactive & reactive refresh, `complete_oauth` / `disconnect_oauth` mutations, offline tests.
4. **P4: Mist HTTP OAuth routes & CIMD endpoint (`web.gleam`)**
   - `GET /oauth/client.json`, `GET /mcp/<name>/oauth/start`, `GET /mcp/oauth/callback`, bounded TTL `state` store, admin + session-binding checks, offline `web_test` suite.
5. **P5: Settings → MCP UI (OAuth mode, Connect/Reconnect/Disconnect)**
   - Transport auth selector, collapsible manual client overrides, `NeedsAuth` badge, Connect/Reconnect/Disconnect actions, offline `ui_test.gleam` coverage.
6. **P6: Offline loopback mock-server e2e test & Home Assistant setup docs**
   - Offline e2e test (loopback-only mock server, no external network) with a mock OAuth 2.1 + Streamable HTTP MCP server covering discovery → PKCE callback → tool call → token expiry + automatic refresh → revoked refresh token → `NeedsAuth`.
   - Document `NEXUS_PUBLIC_URL` + Home Assistant `https://<ha>/api/mcp/assist` setup.

---

## As-built deltas

- **P2 (Zero new dependencies):** `flwr_oauth2` was evaluated and declined in favor of implementing the small pure RFC 9728 / RFC 8414 / RFC 7591 / PKCE `S256` / token exchange surface directly on `gleam_crypto`, `gleam_http`, and `gleam_json` in `src/nexus/tools/mcp_oauth.gleam`.
- **P4 (Race & URL-replacement guards):** `CompleteOAuthParams` carries `expected_url` so a callback cannot overwrite tokens if an admin edited the server's endpoint URL while the browser redirect was in flight; `GET /mcp/oauth/callback` redirects `303` to `/?settings=mcp`.
- **P5 (`/?settings=<tab>` deep-link):** Wired `?settings=<tab>` through `src/nexus/ui/page.gleam` (`thread_js`), `src/nexus/ui/runtime.gleam`, and `src/nexus/ui.gleam` (`Flags.settings_tab`) with admin role gating so returning from `/mcp/oauth/callback` opens **Settings → MCP** directly.
- **P6 (Offline loopback e2e & docs):** Added `test/mcp_oauth_e2e_test.gleam` exercising two real `127.0.0.1:0` Mist servers (mock OAuth 2.1 + Streamable HTTP MCP server and real Nexus handler + `mcp_registry` + `mcp_http`) across discovery, CIMD/PKCE callback, tool calls, proactive refresh, `invalid_grant` → `NeedsAuth`, and reconnect; added `docs/mcp-oauth.md` and updated `docs/configuration.md`.
