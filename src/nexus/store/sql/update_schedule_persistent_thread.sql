-- Rebind a persistent schedule's thread pointer.
update schedule
set
  persistent_thread_id = nullif($2, ''),
  updated_at = to_timestamp($3::bigint)
where id = $1
