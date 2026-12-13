-- Insert the first admin account during /setup.
-- Must run inside a transaction that acquired advisory lock 783910421 in an
-- earlier statement so this statement sees a fresh post-lock snapshot.
insert into account (id, username, password_hash, role, created_at, updated_at)
select $1, $2, $3, 'admin', to_timestamp($4), to_timestamp($4)
where not exists (select 1 from account)
returning id
