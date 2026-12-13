-- Update an account's role, refusing to demote the last active admin.
-- Must run inside a transaction that acquired advisory lock 783910422 in an
-- earlier statement so this statement sees a fresh post-lock snapshot.
update account
set role = $2, updated_at = to_timestamp($3)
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
