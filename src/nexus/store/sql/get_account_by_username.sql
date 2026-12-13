-- Fetch one user account by case-insensitive username (login lookup).
select
  id,
  username,
  password_hash,
  role,
  coalesce(extract(epoch from disabled_at)::int8, 0) as disabled_s,
  extract(epoch from created_at)::int8 as created_s,
  extract(epoch from updated_at)::int8 as updated_s
from account
where lower(username) = lower($1)
