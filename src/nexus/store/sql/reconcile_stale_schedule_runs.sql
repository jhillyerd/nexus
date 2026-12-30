-- Boot reconciliation step 1: mark every stale 'running' row as failed.
update schedule_run
set
  status = 'failed',
  finished_at = to_timestamp($1::bigint),
  error = 'interrupted by server restart'
where status = 'running'
returning id, schedule_id
