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
  nullif($4, ''),
  $5,
  nullif($6, ''::bytea),
  nullif($7, ''),
  nullif($8, ''::bytea),
  nullif($9, 0),
  $10,
  to_timestamp($11),
  to_timestamp($11)
)
on conflict (name) do update set
  enabled = excluded.enabled,
  transport = excluded.transport,
  command = excluded.command,
  args_json = excluded.args_json,
  env_encrypted = excluded.env_encrypted,
  url = excluded.url,
  headers_encrypted = excluded.headers_encrypted,
  timeout_ms = excluded.timeout_ms,
  key_version = excluded.key_version,
  updated_at = now()
