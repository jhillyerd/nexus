-- Extend DB-backed MCP server configuration to support Streamable HTTP
-- transport alongside stdio (GitHub issue #258, MCP 2025-06-18).
--
-- Custom HTTP headers (commonly Authorization / API keys) are packed as a JSON
-- object and encrypted in one AES-256-GCM envelope (AAD = "mcp_server:" || name)
-- by mcp_registry; `headers_encrypted` is NULL when no custom headers are set.

ALTER TABLE mcp_server
  ADD COLUMN transport text NOT NULL DEFAULT 'stdio'
    CHECK (transport IN ('stdio', 'http')),
  ADD COLUMN url text,
  ADD COLUMN headers_encrypted bytea,
  ALTER COLUMN command DROP NOT NULL;

ALTER TABLE mcp_server
  ADD CONSTRAINT mcp_server_transport_columns_check CHECK (
    (transport = 'stdio' AND command IS NOT NULL AND url IS NULL AND headers_encrypted IS NULL)
    OR
    (transport = 'http' AND url IS NOT NULL AND command IS NULL AND env_encrypted IS NULL)
  );
