-- Record API key usage (throttled by caller to avoid per-request writes).
-- `greatest` prevents an out-of-order older request from moving `last_used_at` backwards.
update api_key
set last_used_at = greatest(last_used_at, to_timestamp($2))
where id = $1
