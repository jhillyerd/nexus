-- Insert or update an MCP server configuration row.
-- Nullable columns use empty sentinels (`''` for text, `''::bytea` for bytea,
-- `0` for int) because squirrel parameters cannot be nullable (same pattern
-- as upsert_plugin.sql).
-- `created_at` is set on insert and preserved on conflict; `updated_at` is
-- server-side now() on update.
insert into mcp_server (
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
  created_at,
  updated_at
)
values (
  $1,
  $2,
  $3,
  $4,
  nullif($5, ''),
  $6,
  nullif($7, ''::bytea),
  nullif($8, ''),
  nullif($9, ''::bytea),
  nullif($10, 0),
  $11,
  to_timestamp($12),
  to_timestamp($12)
)
on conflict (name) do update set
  enabled = excluded.enabled,
  transport = excluded.transport,
  auth_mode = excluded.auth_mode,
  command = excluded.command,
  args_json = excluded.args_json,
  env_encrypted = excluded.env_encrypted,
  url = excluded.url,
  headers_encrypted = excluded.headers_encrypted,
  timeout_ms = excluded.timeout_ms,
  key_version = excluded.key_version,
  updated_at = now()
