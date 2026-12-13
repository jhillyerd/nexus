-- Delete one session by id.
delete from account_session
where id = $1
