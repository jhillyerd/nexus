-- Skills Phase 1 (`docs/plans/skills.md`): Postgres-backed skills with
-- progressive disclosure via `read_skill`, plus bot-to-skill links for both
-- DB skills (`bot_skill`) and read-only static skills (`bot_static_skill`),
-- and frozen per-thread skill bindings (`thread_skill`).

create table skill (
  id          text primary key,
  name        text not null unique,
  description text not null,
  body        text not null,
  created_at  timestamptz not null,
  updated_at  timestamptz not null,
  check (name = lower(name))
);

alter table bot
  add column skill_mode text not null default 'selected'
    check (skill_mode in ('selected', 'all'));

create table bot_skill (
  bot_id   text not null references bot(id) on delete cascade,
  skill_id text not null references skill(id) on delete cascade,
  primary key (bot_id, skill_id)
);

-- FK lookup index so DELETE FROM skill never seq-scans bot_skill.
create index bot_skill_skill on bot_skill (skill_id);

-- Bot assignments to non-DB read-only skills (compiled-in/priv docs or
-- future NixOS disk skills). Kept separate from bot_skill so bot_skill
-- keeps a strict NOT NULL FK to skill(id) with zero nullable PK columns.
create table bot_static_skill (
  bot_id text not null references bot(id) on delete cascade,
  source text not null check (source in ('builtin', 'disk')),
  name   text not null,
  primary key (bot_id, source, name),
  check (name = lower(name))
);

-- Per-thread frozen skill bindings: maps the frozen name placed into
-- thread.system_prompt to its source and (for DB skills) skill row so a
-- later rename keeps working and a deletion degrades cleanly to a tool error.
create table thread_skill (
  thread_id text not null references thread(id) on delete cascade,
  name      text not null,
  source    text not null default 'db'
    check (source in ('db', 'builtin', 'disk')),
  skill_id  text references skill(id) on delete set null,
  primary key (thread_id, name),
  check (source = 'db' or skill_id is null)
);

-- FK lookup index so DELETE FROM skill never seq-scans thread_skill.
create index thread_skill_skill on thread_skill (skill_id)
  where skill_id is not null;
