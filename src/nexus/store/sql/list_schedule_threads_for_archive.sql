-- Non-archived threads created by a schedule, newest first (for auto-archive retention).
select id
from thread
where schedule_id = $1
  and archived_at is null
order by created_at desc, id desc
