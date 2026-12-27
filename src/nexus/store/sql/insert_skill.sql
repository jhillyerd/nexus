-- Insert a new Postgres-backed skill row.
insert into skill (id, name, description, body, created_at, updated_at)
values ($1, $2, $3, $4, to_timestamp($5), to_timestamp($5))
