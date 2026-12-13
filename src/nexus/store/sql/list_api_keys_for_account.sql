-- List all API keys belonging to one account, newest first.
select
  id,
  account_id,
  name,
  key_prefix,
  token_hash,
  role,
  extract(epoch from created_at)::int8 as created_s,
  coalesce(extract(epoch from expires_at)::int8, 0) as expires_s,
  coalesce(extract(epoch from last_used_at)::int8, 0) as last_used_s
from api_key
where account_id = $1
order by created_at desc, id asc
