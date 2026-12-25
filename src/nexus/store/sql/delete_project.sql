-- Permanently soft-delete a project, reserving its slug so it can neither
-- collide with a pending workspace tombstone nor inherit old plugin data.
update project
set
  deleted_at = to_timestamp($2),
  updated_at = to_timestamp($2)
where slug = $1
  and deleted_at is null
returning slug
