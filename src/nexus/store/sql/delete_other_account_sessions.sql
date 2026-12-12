-- Delete all sessions for an account except the current session (self password
-- change / "Sign out other sessions").
delete from account_session
where account_id = $1 and id <> $2
