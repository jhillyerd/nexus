-- One bundled resource file for a Postgres-backed skill by (skill_id, path).
select
  skill_id,
  path,
  content,
  executable,
  extract(epoch from updated_at)::int8 as updated_s
from skill_file
where skill_id = $1 and path = $2
