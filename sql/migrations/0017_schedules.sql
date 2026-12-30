-- Scheduled tasks: cron & one-shot recurring bot runs
-- (docs/plans/scheduled-tasks.md, Phase 1).
--
-- Singular, unquoted-safe table/column names, timestamptz timestamps,
-- <parent>_id foreign keys, and <table>_<purpose> indexes per AGENTS.md.

CREATE TABLE schedule (
  id                       text PRIMARY KEY,
  name                     text NOT NULL,
  bot_id                   text NOT NULL REFERENCES bot(id) ON DELETE RESTRICT,
  project_slug             text REFERENCES project(slug) ON DELETE RESTRICT,
  prompt                   text NOT NULL,
  trigger_kind             text NOT NULL CHECK (trigger_kind IN ('cron', 'once')),
  cron_expr                text,
  run_at                   timestamptz,
  timezone                 text NOT NULL DEFAULT 'UTC',
  thread_mode              text NOT NULL DEFAULT 'per_run'
                             CHECK (thread_mode IN ('per_run', 'persistent')),
  persistent_thread_id     text REFERENCES thread(id) ON DELETE SET NULL,
  auto_archive_after_runs  int4 CHECK (auto_archive_after_runs IS NULL OR auto_archive_after_runs >= 1),
  enabled                  boolean NOT NULL DEFAULT true,
  disabled_reason          text,
  consecutive_failures     int4 NOT NULL DEFAULT 0 CHECK (consecutive_failures >= 0),
  next_run_at              timestamptz,
  last_run_at              timestamptz,
  created_at               timestamptz NOT NULL DEFAULT now(),
  updated_at               timestamptz NOT NULL DEFAULT now(),
  CHECK (
    (trigger_kind = 'cron' AND cron_expr IS NOT NULL AND run_at IS NULL)
    OR (trigger_kind = 'once' AND run_at IS NOT NULL AND cron_expr IS NULL)
  ),
  CHECK (thread_mode = 'persistent' OR persistent_thread_id IS NULL)
);

CREATE INDEX schedule_due
  ON schedule (next_run_at)
  WHERE enabled = true AND next_run_at IS NOT NULL;

CREATE INDEX schedule_bot
  ON schedule (bot_id);

CREATE INDEX schedule_project
  ON schedule (project_slug)
  WHERE project_slug IS NOT NULL;

CREATE TABLE schedule_run (
  id           text PRIMARY KEY,
  schedule_id  text NOT NULL REFERENCES schedule(id) ON DELETE CASCADE,
  thread_id    text REFERENCES thread(id) ON DELETE SET NULL,
  trigger      text NOT NULL CHECK (trigger IN ('scheduled', 'manual')),
  status       text NOT NULL CHECK (status IN ('running', 'succeeded', 'failed', 'skipped', 'missed')),
  scheduled_at timestamptz NOT NULL,
  started_at   timestamptz NOT NULL DEFAULT now(),
  finished_at  timestamptz,
  error        text
);

CREATE INDEX schedule_run_history
  ON schedule_run (schedule_id, started_at DESC);

CREATE INDEX schedule_run_thread
  ON schedule_run (thread_id)
  WHERE thread_id IS NOT NULL;

ALTER TABLE thread
  ADD COLUMN schedule_id text REFERENCES schedule(id) ON DELETE SET NULL;

CREATE INDEX thread_schedule
  ON thread (schedule_id)
  WHERE schedule_id IS NOT NULL;
