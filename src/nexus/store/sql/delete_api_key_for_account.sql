-- Revoke (delete) one API key belonging to a specific account (self-service).
delete from api_key
where id = $1 and account_id = $2
returning id
