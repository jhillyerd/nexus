-- One stored MCP server OAuth row by server name.
-- Ciphertext rides along untouched: decryption lives in mcp_registry.
-- `token_expires_at` uses the 0 sentinel when NULL (same pattern as
-- get_account.sql / list_api_keys_for_account.sql).
select
  mcp_server_name,
  client_id,
  authorization_endpoint,
  token_endpoint,
  scopes,
  secrets_encrypted,
  coalesce(extract(epoch from token_expires_at)::int8, 0) as token_expires_s,
  key_version,
  extract(epoch from updated_at)::int8 as updated_s
from mcp_server_oauth
where mcp_server_name = $1
