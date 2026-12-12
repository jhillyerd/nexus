-- Update an account's role, refusing to demote the last active admin.
-- Returns the updated id if the update applied, or 0 rows if the account
-- does not exist or would leave zero active admins.
with lock as (
  select pg_advisory_xact_lock(783910422)
)
update account
set role = $2, updated_at = to_timestamp($3)
from lock
where account.id = $1
  and (
    $2 = 'admin'
    or account.role <> 'admin'
    or account.disabled_at is not null
    or exists (
      select 1 from account other
      where other.role = 'admin'
        and other.disabled_at is null
        and other.id <> $1
    )
  )
returning account.id
