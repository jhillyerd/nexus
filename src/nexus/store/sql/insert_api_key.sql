-- Insert a new scoped API key (SHA-256 token hash only).
-- `expires_at` and `last_used_at` use the 0 sentinel -> NULL.
insert into api_key (
  id, account_id, name, key_prefix, token_hash, role, created_at, expires_at, last_used_at
)
values (
  $1,
  $2,
  $3,
  $4,
  $5,
  $6,
  to_timestamp($7),
  to_timestamp(nullif($8, 0::bigint)),
  to_timestamp(nullif($9, 0::bigint))
)
