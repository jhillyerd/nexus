-- Attach a created/resolved thread_id to an active schedule_run row.
update schedule_run
set thread_id = $2
where id = $1
  and status = 'running'
  and thread_id is null
