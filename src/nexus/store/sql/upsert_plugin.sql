-- Insert or update a plugin's configuration row.
-- `secrets_encrypted` uses the '' bytea sentinel to write NULL (squirrel
-- parameters cannot be nullable — same pattern as insert_provider.sql).
-- `created_at` is set on insert and preserved on conflict; `updated_at` is
-- server-side now() on update.
insert into plugin (
  name,
  enabled,
  settings_json,
  secrets_encrypted,
  key_version,
  created_at,
  updated_at
)
values (
  $1,
  $2,
  $3,
  nullif($4, ''::bytea),
  $5,
  to_timestamp($6),
  to_timestamp($6)
)
on conflict (name) do update set
  enabled = excluded.enabled,
  settings_json = excluded.settings_json,
  secrets_encrypted = excluded.secrets_encrypted,
  key_version = excluded.key_version,
  updated_at = now()
