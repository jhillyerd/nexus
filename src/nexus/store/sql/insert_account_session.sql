-- Insert a new browser cookie session (SHA-256 token hash only).
insert into account_session (
  id, account_id, token_hash, created_at, expires_at, last_seen_at
)
values (
  $1, $2, $3, to_timestamp($4), to_timestamp($5), to_timestamp($6)
)
