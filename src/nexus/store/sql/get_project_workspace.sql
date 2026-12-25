-- Fetch the single live shared workspace row for a non-deleted project.
select
  w.id,
  w.root,
  w.rel_path
from workspace w
join project p on p.slug = w.project_slug and p.deleted_at is null
where w.kind = 'project'
  and w.project_slug = $1
  and w.deleted_at is null
