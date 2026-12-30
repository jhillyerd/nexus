-- Idempotently insert the single live read-only skill staging workspace row
-- for a thread (`docs/plans/skills.md`, Phase 3). Unscoped `on conflict do
-- nothing` suppresses conflicts across `workspace_pkey` and `workspace_path`;
-- the caller immediately re-selects the live row via `get_skill_workspace.sql`
-- in a fresh READ COMMITTED statement so concurrent first env calls share the
-- winner's row race-free and fail closed if tombstoned or if the thread does
-- not exist (FK violation surfaces as an error).
insert into workspace (id, kind, root, rel_path, thread_id, bot_id, created_at)
values ($1, 'skill', $2, $3, $4, null, to_timestamp($5))
on conflict do nothing
