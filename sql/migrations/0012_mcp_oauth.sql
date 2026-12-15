-- Add OAuth 2.1 authorization support for Streamable HTTP MCP servers
-- (docs/plans/mcp-oauth.md, Phase 1).
--
-- `mcp_server.auth_mode` selects static encrypted headers ('headers', default)
-- or OAuth 2.1 browser authorization + automatic refresh ('oauth', HTTP only).
--
-- OAuth metadata and encrypted token/client secrets live in the child table
-- `mcp_server_oauth` (ON DELETE CASCADE) so token refreshes never rewrite
-- `mcp_server` rows and `mcp_server_transport_columns_check` stays simple.
-- `secrets_encrypted` packs {"access_token", "refresh_token", "client_secret"}
-- in one AES-256-GCM envelope (AAD = "mcp_server_oauth:" || mcp_server_name);
-- NULL when no secrets are stored yet.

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
