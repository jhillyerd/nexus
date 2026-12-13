-- Disable an account and immediately delete all of its active sessions.
-- Refuses to disable the last active admin (returns 0 rows).
-- Must run inside a transaction that acquired advisory lock 783910422 in an
-- earlier statement so this statement sees a fresh post-lock snapshot.
with disabled as (
  update account
  set disabled_at = to_timestamp($2), updated_at = to_timestamp($2)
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
),
revoked as (
  delete from account_session
  where account_id in (select id from disabled)
)
select id from disabled
