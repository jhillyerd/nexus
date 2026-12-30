-- Enforce at most one live read-only skill staging workspace row per thread
-- (matching `workspace_bot_live` and `workspace_project_live`).
CREATE UNIQUE INDEX workspace_skill_live
  ON workspace (thread_id)
  WHERE kind = 'skill' AND deleted_at IS NULL;
