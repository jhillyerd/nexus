-- Per-bot workspace policies and frozen per-thread network tiers
-- (docs/plans/workspace-sandbox.md, Phase 3).
--
-- Bots gain three creation-time workspace policy columns:
-- - `workspace_mode`: 'thread' (fresh directory per thread) or 'bot' (one
--   shared persistent directory across all threads of this bot; each thread
--   still receives its own isolated ephemeral `/tmp`).
-- - `workspace_net`: 'none' (offline bash, default), 'proxy' (SSRF-guarded
--   HTTP/HTTPS egress proxy + optional domain allowlist), or 'host' (explicit
--   opt-in unrestricted host networking).
-- - `workspace_domains`: optional domain allowlist for `workspace_net = 'proxy'`
--   (`'{}'` = public internet via SSRF-checked proxy).
--
-- Threads freeze `workspace_net` and `workspace_domains` at creation (matching
-- `system_prompt` and `workspace_root`) so editing or deleting a bot never
-- alters existing threads.

ALTER TABLE bot
  ADD COLUMN workspace_mode    text   NOT NULL DEFAULT 'thread'
    CHECK (workspace_mode IN ('thread', 'bot')),
  ADD COLUMN workspace_net     text   NOT NULL DEFAULT 'none'
    CHECK (workspace_net IN ('none', 'proxy', 'host')),
  ADD COLUMN workspace_domains text[] NOT NULL DEFAULT '{}';

ALTER TABLE thread
  ADD COLUMN workspace_net     text   NOT NULL DEFAULT 'none'
    CHECK (workspace_net IN ('none', 'proxy', 'host')),
  ADD COLUMN workspace_domains text[] NOT NULL DEFAULT '{}';
