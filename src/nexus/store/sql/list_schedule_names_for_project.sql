-- Names of all schedules (enabled or disabled) referencing a project.
select name
from schedule
where project_slug = $1
order by lower(name), id
