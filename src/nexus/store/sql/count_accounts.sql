-- Total number of user accounts (0 means first-run /setup is still open).
select count(*)::int8 as account_count
from account
