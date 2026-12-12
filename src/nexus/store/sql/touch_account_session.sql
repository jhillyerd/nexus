-- Update a session's last_seen_at timestamp (throttled by caller).
update account_session
set last_seen_at = to_timestamp($2)
where id = $1
