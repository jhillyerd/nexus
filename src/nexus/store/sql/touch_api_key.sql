-- Record API key usage (throttled by caller to avoid per-request writes).
update api_key
set last_used_at = to_timestamp($2)
where id = $1
