-- Restore an archived non-deleted project back to active status.
update project
set
  archived_at = null,
  updated_at = to_timestamp($2)
where slug = $1
  and deleted_at is null
returning slug
