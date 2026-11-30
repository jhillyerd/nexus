-- Idempotently insert the single live shared workspace row for a bot
-- (workspace-sandbox plan Phase 3, Option B). Conflicts on the partial
-- unique index `workspace_bot_live` (bot_id where kind = 'bot' and
-- deleted_at is null) are ignored; the caller immediately re-selects via
-- `get_bot_workspace.sql` in a fresh READ COMMITTED statement so concurrent
-- thread creates share the winner's row race-free.
insert into workspace (id, kind, root, rel_path, thread_id, bot_id, created_at)
values ($1, 'bot', $2, $3, null, $4, to_timestamp($5))
on conflict (bot_id) where kind = 'bot' and deleted_at is null do nothing
