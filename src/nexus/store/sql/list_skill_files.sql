-- All bundled resource files for one Postgres-backed skill, ordered by path.
select
  skill_id,
  path,
  content,
  executable,
  extract(epoch from updated_at)::int8 as updated_s
from skill_file
where skill_id = $1
order by path asc
