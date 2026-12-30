-- Update schedule timing/enabled state after a tick advance, skip, or missed one-shot.
update schedule
set
  next_run_at = to_timestamp(nullif($2::bigint, 0)),
  enabled = $3,
  disabled_reason = nullif($4, ''),
  updated_at = to_timestamp($5::bigint)
where id = $1
