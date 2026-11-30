-- Idempotently insert the single live shared workspace row for a bot
-- (workspace-sandbox plan Phase 3, Option B). Unscoped `on conflict do
-- nothing` suppresses conflicts across `workspace_pkey`, `workspace_path`,
-- and `workspace_bot_live`; the caller immediately re-selects the live row
-- via `get_bot_workspace.sql` in a fresh READ COMMITTED statement so
-- concurrent thread creates share the winner's row race-free and fail
-- closed if no live row exists.
insert into workspace (id, kind, root, rel_path, thread_id, bot_id, created_at)
values ($1, 'bot', $2, $3, null, $4, to_timestamp($5))
on conflict do nothing
