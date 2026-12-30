-- Mark a schedule_run finished with its terminal status and optional error.
update schedule_run
set
  status = $2,
  finished_at = to_timestamp($3::bigint),
  error = nullif($4, '')
where id = $1
