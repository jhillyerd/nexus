-- Insert or update an MCP server configuration row.
-- `env_encrypted` uses the '' bytea sentinel to write NULL, and `timeout_ms`
-- uses the 0 int sentinel to write NULL (squirrel parameters cannot be
-- nullable — same pattern as upsert_plugin.sql).
-- `created_at` is set on insert and preserved on conflict; `updated_at` is
-- server-side now() on update.
insert into mcp_server (
  name,
  enabled,
  command,
  args_json,
  env_encrypted,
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
  nullif($5, ''::bytea),
  nullif($6, 0),
  $7,
  to_timestamp($8),
  to_timestamp($8)
)
on conflict (name) do update set
  enabled = excluded.enabled,
  command = excluded.command,
  args_json = excluded.args_json,
  env_encrypted = excluded.env_encrypted,
  timeout_ms = excluded.timeout_ms,
  key_version = excluded.key_version,
  updated_at = now()
