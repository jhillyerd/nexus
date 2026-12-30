-- Update a schedule row. When project_slug ($4) is non-empty, lock the live
-- project row FOR SHARE to serialize against concurrent project soft-delete.
-- Returns 0 rows if the schedule is missing or the project is missing/deleted.
with live_project as (
  select slug
  from project
  where slug = nullif($4, '')
    and deleted_at is null
  for share
)
update schedule
set
  name = $2,
  bot_id = $3,
  project_slug = nullif($4, ''),
  prompt = $5,
  trigger_kind = $6,
  cron_expr = nullif($7, ''),
  run_at = to_timestamp(nullif($8::bigint, 0)),
  timezone = $9,
  thread_mode = $10,
  persistent_thread_id = nullif($11, ''),
  auto_archive_after_runs = nullif($12::int, 0),
  enabled = $13,
  disabled_reason = nullif($14, ''),
  consecutive_failures = $15,
  next_run_at = to_timestamp(nullif($16::bigint, 0)),
  last_run_at = to_timestamp(nullif($17::bigint, 0)),
  updated_at = to_timestamp($18::bigint)
where id = $1
  and ($4 = '' or exists (select 1 from live_project))
returning id
