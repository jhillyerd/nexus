-- Archive and permanently lock every thread belonging to a deleted project
-- (and any channel subtree beneath them), detaching their shared project
-- workspace reference.
with recursive tree as (
  select id from thread where project_slug = $1
  union
  select t.id from thread t join tree on t.parent_thread_id = tree.id
)
update thread
set
  archived_at = coalesce(archived_at, now()),
  pinned = false,
  read_only = true,
  workspace_id = null
where id in (select id from tree)
returning id
