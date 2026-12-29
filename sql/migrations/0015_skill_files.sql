-- Skills Phase 2 (`docs/plans/skills.md`): bundled UTF-8 text resource files
-- attached to Postgres-backed skills (`references/`, `scripts/`, `assets/`).

create table skill_file (
  skill_id   text not null references skill(id) on delete cascade,
  path       text not null,
  content    text not null,
  executable boolean not null default false,
  updated_at timestamptz not null,
  primary key (skill_id, path)
);
