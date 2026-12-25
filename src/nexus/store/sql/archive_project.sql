-- Soft-hide a non-deleted project from compose-new pickers (idempotent).
update project
set
  archived_at = coalesce(archived_at, to_timestamp($2)),
  updated_at = to_timestamp($2)
where slug = $1
  and deleted_at is null
returning slug
