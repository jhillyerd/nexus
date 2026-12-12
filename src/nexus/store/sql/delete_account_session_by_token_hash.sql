-- Delete one session by its SHA-256 token hash (POST /logout).
delete from account_session
where token_hash = $1
