-- Non-archived threads created by a schedule beyond the newest $2 retained
-- runs, bounded to a batch of 100 rows per pass (for auto-archive retention).
select id
from thread
where schedule_id = $1
  and archived_at is null
order by created_at desc, id desc
offset $2::int
limit 100
