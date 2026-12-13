-- Resolve a scoped API key by its SHA-256 token hash, joined with its
-- owning account in one round-trip.
select
  k.id as key_id,
  k.account_id,
  k.name as key_name,
  k.key_prefix,
  k.token_hash,
  k.role as key_role,
  extract(epoch from k.created_at)::int8 as key_created_s,
  coalesce(extract(epoch from k.expires_at)::int8, 0) as key_expires_s,
  coalesce(extract(epoch from k.last_used_at)::int8, 0) as key_last_used_s,
  a.username,
  a.password_hash,
  a.role as account_role,
  coalesce(extract(epoch from a.disabled_at)::int8, 0) as account_disabled_s,
  extract(epoch from a.created_at)::int8 as account_created_s,
  extract(epoch from a.updated_at)::int8 as account_updated_s
from api_key k
join account a on a.id = k.account_id
where k.token_hash = $1
