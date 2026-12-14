-- All configured MCP server rows (boot load), ordered by name.
-- Ciphertext rides along untouched: decryption lives in mcp_registry.
select
  name,
  enabled,
  transport,
  auth_mode,
  command,
  args_json,
  env_encrypted,
  url,
  headers_encrypted,
  timeout_ms,
  key_version,
  extract(epoch from created_at)::int8 as created_s,
  extract(epoch from updated_at)::int8 as updated_s
from mcp_server
order by name
