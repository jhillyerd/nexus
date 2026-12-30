-- Update schedule failure counter, last_run_at, and optional auto-pause state after run completion.
update schedule
set
  consecutive_failures = $2,
  last_run_at = coalesce(to_timestamp(nullif($3::bigint, 0)), last_run_at),
  enabled = $4,
  disabled_reason = nullif($5, ''),
  next_run_at = to_timestamp(nullif($6::bigint, 0)),
  updated_at = to_timestamp($7::bigint)
where id = $1
