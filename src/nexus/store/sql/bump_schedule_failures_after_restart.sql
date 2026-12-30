-- Boot reconciliation step 1b: increment consecutive_failures for a schedule
-- whose running attempt(s) were interrupted by restart, auto-pausing if it hits
-- the configured failure limit.
update schedule
set
  consecutive_failures = consecutive_failures + $2::int,
  enabled = case
    when enabled and consecutive_failures + $2::int >= $3::int then false
    else enabled
  end,
  disabled_reason = case
    when enabled and consecutive_failures + $2::int >= $3::int then
      'paused after ' || $3::text || ' consecutive failures'
    else disabled_reason
  end,
  next_run_at = case
    when enabled and consecutive_failures + $2::int >= $3::int then null
    else next_run_at
  end,
  updated_at = to_timestamp($4::bigint)
where id = $1
returning id
