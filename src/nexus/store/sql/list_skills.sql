-- All Postgres-backed skill rows, ordered by name then id, including the
-- number of bots explicitly referencing each skill in `bot_skill`.
select
  skill.id,
  skill.name,
  skill.description,
  skill.body,
  (select count(*)::int8 from bot_skill bs where bs.skill_id = skill.id) as bot_count,
  extract(epoch from skill.created_at)::int8 as created_s,
  extract(epoch from skill.updated_at)::int8 as updated_s
from skill
order by skill.name asc, skill.id asc
