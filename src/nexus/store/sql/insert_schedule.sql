-- Insert a schedule row. When project_slug ($4) is non-empty, lock the live
-- project row FOR SHARE to serialize against concurrent project soft-delete
-- (FOR UPDATE). Returns 0 rows if the referenced project is missing or deleted.
with live_project as (
  select slug
  from project
  where slug = nullif($4, '')
    and deleted_at is null
  for share
)
insert into schedule (
  id,
  name,
  bot_id,
  project_slug,
  prompt,
  trigger_kind,
  cron_expr,
  run_at,
  timezone,
  thread_mode,
  persistent_thread_id,
  auto_archive_after_runs,
  enabled,
  disabled_reason,
  consecutive_failures,
  next_run_at,
  last_run_at,
  created_at,
  updated_at
)
select
  $1,
  $2,
  $3,
  nullif($4, ''),
  $5,
  $6,
  nullif($7, ''),
  to_timestamp(nullif($8::bigint, 0)),
  $9,
  $10,
  nullif($11, ''),
  nullif($12::int, 0),
  $13,
  nullif($14, ''),
  $15,
  to_timestamp(nullif($16::bigint, 0)),
  to_timestamp(nullif($17::bigint, 0)),
  to_timestamp($18::bigint),
  to_timestamp($19::bigint)
where $4 = ''
   or exists (select 1 from live_project)
returning id
