-- Insert a schedule_run audit row.
insert into schedule_run (
  id,
  schedule_id,
  thread_id,
  trigger,
  status,
  scheduled_at,
  started_at,
  finished_at,
  error
)
values (
  $1,
  $2,
  nullif($3, ''),
  $4,
  $5,
  to_timestamp($6::bigint),
  to_timestamp($7::bigint),
  to_timestamp(nullif($8::bigint, 0)),
  nullif($9, '')
)
