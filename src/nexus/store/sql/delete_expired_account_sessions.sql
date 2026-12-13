-- Sweep expired sessions (boot / login hygiene).
delete from account_session
where expires_at <= to_timestamp($1)
