-- Tombstone the live shared workspace row for a deleted project, clearing
-- project_slug = NULL and returning its path metadata for guarded disk GC.
update workspace
set
  deleted_at = now(),
  project_slug = null
where kind = 'project'
  and project_slug = $1
  and deleted_at is null
returning id, root, rel_path
