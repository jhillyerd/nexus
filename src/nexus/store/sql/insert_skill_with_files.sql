-- Atomically insert a Postgres-backed skill row and all its bundled resource
-- files in one statement (used by `skill_registry.import_skill`).
with new_skill as (
  insert into skill (id, name, description, body, created_at, updated_at)
  values ($1, $2, $3, $4, to_timestamp($5), to_timestamp($5))
  returning id
),
new_files as (
  insert into skill_file (skill_id, path, content, executable, updated_at)
  select new_skill.id, f.path, f.content, f.executable, to_timestamp($5)
  from new_skill,
       json_to_recordset($6::json) as f(path text, content text, executable boolean)
)
select id from new_skill
