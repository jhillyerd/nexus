-- Update a non-deleted project's mutable display name and brief.
update project
set
  name = $2,
  brief = $3,
  updated_at = to_timestamp($4)
where slug = $1
  and deleted_at is null
returning slug
