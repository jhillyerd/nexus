-- Names of all schedules (enabled or disabled) referencing a bot.
select name
from schedule
where bot_id = $1
order by lower(name), id
