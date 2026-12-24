-- Idempotently insert the single live shared workspace row for a non-deleted
-- project. `for share` locks the live project row so a concurrent
-- `delete_project` update serializes with provisioning and cannot leave a live
-- workspace orphaned on a deleted project. Unscoped `on conflict do nothing`
-- suppresses conflicts across `workspace_pkey`, `workspace_path`, and
-- `workspace_project_live`; the caller immediately re-selects the live row
-- via `get_project_workspace.sql` in a fresh READ COMMITTED statement.
with live_project as materialized (
  select slug
  from project
  where slug = $4
    and deleted_at is null
  for share
)
insert into workspace (id, kind, root, rel_path, thread_id, bot_id, project_slug, created_at)
select $1, 'project', $2, $3, null, null, $4, to_timestamp($5)
from live_project
on conflict do nothing
