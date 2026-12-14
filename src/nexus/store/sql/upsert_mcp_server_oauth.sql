-- Insert or update an MCP server's OAuth 2.1 metadata and encrypted secrets.
-- Nullable columns use empty sentinels (`''` for text, `''::bytea` for bytea,
-- `0::bigint` for epoch seconds) because squirrel parameters cannot be
-- nullable (same pattern as upsert_mcp_server.sql / insert_api_key.sql).
insert into mcp_server_oauth (
  mcp_server_name,
  client_id,
  authorization_endpoint,
  token_endpoint,
  scopes,
  secrets_encrypted,
  token_expires_at,
  key_version,
  updated_at
)
values (
  $1,
  nullif($2, ''),
  nullif($3, ''),
  nullif($4, ''),
  $5,
  nullif($6, ''::bytea),
  to_timestamp(nullif($7, 0::bigint)),
  $8,
  to_timestamp($9::bigint)
)
on conflict (mcp_server_name) do update set
  client_id = excluded.client_id,
  authorization_endpoint = excluded.authorization_endpoint,
  token_endpoint = excluded.token_endpoint,
  scopes = excluded.scopes,
  secrets_encrypted = excluded.secrets_encrypted,
  token_expires_at = excluded.token_expires_at,
  key_version = excluded.key_version,
  updated_at = excluded.updated_at
