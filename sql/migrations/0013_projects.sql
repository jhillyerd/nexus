-- Projects: shared managed workspaces, frozen briefs, and plugin partitioning
-- (docs/plans/projects.md, Phase 1).
--
-- A project is identified by an immutable lowercase slug (`project.slug`),
-- has a mutable display `name` and optional `brief` frozen into new threads,
-- supports reversible archiving (`archived_at`), and permanent soft-deletion
-- (`deleted_at`) that reserves the slug while preserving display provenance
-- on archived read-only threads.

CREATE TABLE project (
  slug        text PRIMARY KEY,
  name        text NOT NULL,
  brief       text NOT NULL DEFAULT '',
  archived_at timestamptz,
  deleted_at  timestamptz,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX project_active
  ON project (archived_at, lower(name))
  WHERE deleted_at IS NULL;

ALTER TABLE workspace
  ADD COLUMN project_slug text REFERENCES project(slug) ON DELETE SET NULL;

CREATE INDEX workspace_project
  ON workspace (project_slug);

CREATE UNIQUE INDEX workspace_project_live
  ON workspace (project_slug)
  WHERE kind = 'project' AND deleted_at IS NULL;

ALTER TABLE thread
  ADD COLUMN project_slug text REFERENCES project(slug) ON DELETE SET NULL,
  ADD COLUMN read_only    boolean NOT NULL DEFAULT false;

CREATE INDEX thread_project
  ON thread (project_slug)
  WHERE project_slug IS NOT NULL;
