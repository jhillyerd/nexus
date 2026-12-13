-- Revoke (delete) one API key by id (admin action).
delete from api_key
where id = $1
returning id
