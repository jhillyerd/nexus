-- Delete every session belonging to an account (admin password reset / revoke).
delete from account_session
where account_id = $1
