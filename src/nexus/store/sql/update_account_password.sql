-- Update an account's password hash.
update account
set password_hash = $2, updated_at = to_timestamp($3)
where id = $1
returning id
