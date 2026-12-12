-- Resolve a browser cookie session by its SHA-256 token hash, joined with
-- its owning account in one round-trip.
select
  s.id as session_id,
  s.account_id,
  s.token_hash,
  extract(epoch from s.created_at)::int8 as session_created_s,
  extract(epoch from s.expires_at)::int8 as session_expires_s,
  extract(epoch from s.last_seen_at)::int8 as session_last_seen_s,
  a.username,
  a.password_hash,
  a.role,
  coalesce(extract(epoch from a.disabled_at)::int8, 0) as account_disabled_s,
  extract(epoch from a.created_at)::int8 as account_created_s,
  extract(epoch from a.updated_at)::int8 as account_updated_s
from account_session s
join account a on a.id = s.account_id
where s.token_hash = $1
