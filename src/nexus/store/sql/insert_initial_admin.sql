-- Atomically insert the first admin account during /setup.
-- Serialized with a transaction-scoped advisory lock so two concurrent
-- POST /setup requests cannot both succeed. Returns the inserted id only
-- if zero accounts existed; returns 0 rows once setup is closed.
with lock as (
  select pg_advisory_xact_lock(783910421)
)
insert into account (id, username, password_hash, role, created_at, updated_at)
select $1, $2, $3, 'admin', to_timestamp($4), to_timestamp($4)
from lock
where not exists (select 1 from account)
returning id
