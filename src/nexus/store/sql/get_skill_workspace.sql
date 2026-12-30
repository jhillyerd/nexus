-- Fetch the single live read-only skill staging workspace row for a thread.
select
  id,
  root,
  rel_path
from workspace
where kind = 'skill'
  and thread_id = $1
  and deleted_at is null
