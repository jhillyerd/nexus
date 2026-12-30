-- Valid IANA timezone names known to Postgres (cached by schedule_registry at boot).
select name
from pg_timezone_names
order by name
