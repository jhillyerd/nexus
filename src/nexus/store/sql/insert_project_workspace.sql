-- Idempotently insert the single live shared workspace row for a non-deleted
-- project. The `where exists` guard ensures a stray call cannot resurrect a
-- live workspace row for an unknown or soft-deleted project after boot GC has
-- removed its tombstone. Unscoped `on conflict do nothing` suppresses
-- conflicts across `workspace_pkey`, `workspace_path`, and
-- `workspace_project_live`; the caller immediately re-selects the live row
-- via `get_project_workspace.sql` in a fresh READ COMMITTED statement.
insert into workspace (id, kind, root, rel_path, thread_id, bot_id, project_slug, created_at)
select $1, 'project', $2, $3, null, null, $4, to_timestamp($5)
where exists (
  select 1 from project where slug = $4 and deleted_at is null
)
on conflict do nothing
