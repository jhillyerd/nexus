-- Recent runs for a schedule, newest first.
select
  id,
  schedule_id,
  thread_id,
  trigger,
  status,
  extract(epoch from scheduled_at)::int8 as scheduled_s,
  extract(epoch from started_at)::int8 as started_s,
  coalesce(extract(epoch from finished_at)::int8, 0) as finished_s,
  error
from schedule_run
where schedule_id = $1
order by started_at desc, id desc
limit $2
