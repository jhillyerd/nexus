-- Hard-delete one Postgres-backed skill row. Cascades `bot_skill` and
-- sets `thread_skill.skill_id = NULL` so existing threads degrade cleanly.
delete from skill
where id = $1
returning id
