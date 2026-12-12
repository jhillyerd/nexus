-- Hard-delete an account (cascades to account_session), refusing to delete
-- the last active admin (returns 0 rows).
with lock as (
  select pg_advisory_xact_lock(783910422)
)
delete from account
using lock
where account.id = $1
  and (
    account.role <> 'admin'
    or account.disabled_at is not null
    or exists (
      select 1 from account other
      where other.role = 'admin'
        and other.disabled_at is null
        and other.id <> $1
    )
  )
returning account.id
