-- Insert a new project row. `on conflict (slug) do nothing returning slug`
-- detects both live and soft-deleted (tombstoned) slug collisions atomically
-- across instances.
insert into project (slug, name, brief, created_at, updated_at)
values ($1, $2, $3, to_timestamp($4), to_timestamp($5))
on conflict (slug) do nothing
returning slug
