-- All configured plugin rows (boot load), ordered by name.
-- Ciphertext rides along untouched: decryption lives in plugin_registry.
select
  name,
  enabled,
  settings_json,
  secrets_encrypted,
  key_version,
  extract(epoch from created_at)::int8 as created_s,
  extract(epoch from updated_at)::int8 as updated_s
from plugin
order by name
