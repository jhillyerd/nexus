-- Delete one bundled resource file for a Postgres-backed skill.
delete from skill_file
where skill_id = $1 and path = $2
returning path
