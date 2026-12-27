-- All frozen skill bindings for one thread, ordered by frozen name.
select
  name,
  source,
  skill_id
from thread_skill
where thread_id = $1
order by name asc
