-- Bundled resource file paths for one Postgres-backed skill, ordered by path.
select path
from skill_file
where skill_id = $1
order by path asc
