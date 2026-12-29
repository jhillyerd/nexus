-- Insert or replace one bundled resource file for a Postgres-backed skill.
insert into skill_file (skill_id, path, content, executable, updated_at)
values ($1, $2, $3, $4, to_timestamp($5))
on conflict (skill_id, path) do update set
  content    = excluded.content,
  executable = excluded.executable,
  updated_at = excluded.updated_at
