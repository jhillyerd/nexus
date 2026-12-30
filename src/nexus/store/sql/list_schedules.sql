-- All schedules ordered by case-insensitive display name then id.
select
  id,
  name,
  bot_id,
  project_slug,
  prompt,
  trigger_kind,
  cron_expr,
  coalesce(extract(epoch from run_at)::int8, 0) as run_at_s,
  timezone,
  thread_mode,
  persistent_thread_id,
  auto_archive_after_runs,
  enabled,
  disabled_reason,
  consecutive_failures,
  coalesce(extract(epoch from next_run_at)::int8, 0) as next_run_s,
  coalesce(extract(epoch from last_run_at)::int8, 0) as last_run_s,
  extract(epoch from created_at)::int8 as created_s,
  extract(epoch from updated_at)::int8 as updated_s
from schedule
order by lower(name), id
