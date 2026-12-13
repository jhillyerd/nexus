-- Re-enable a disabled account.
update account
set disabled_at = null, updated_at = to_timestamp($2)
where id = $1
returning id
