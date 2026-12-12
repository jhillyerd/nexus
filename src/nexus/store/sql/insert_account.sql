-- Insert a new user account (admin creation via Settings -> Users).
insert into account (id, username, password_hash, role, created_at, updated_at)
values ($1, $2, $3, $4, to_timestamp($5), to_timestamp($6))
