-- DB-backed configuration for stdio MCP servers
-- (docs/plans/plugin-config.md, Phase 4).
--
-- Environment variables (which commonly hold API keys and auth tokens) are
-- packed as a JSON object and encrypted in one AES-256-GCM envelope
-- (AAD = "mcp_server:" || name) by mcp_registry; `env_encrypted` is NULL when
-- no env overrides are configured.

CREATE TABLE mcp_server (
  name               text PRIMARY KEY,
  enabled            boolean NOT NULL DEFAULT true,
  command            text NOT NULL,
  args_json          text NOT NULL DEFAULT '[]',
  env_encrypted      bytea,
  timeout_ms         int,
  key_version        int NOT NULL DEFAULT 1,
  created_at         timestamptz NOT NULL DEFAULT now(),
  updated_at         timestamptz NOT NULL DEFAULT now()
);
