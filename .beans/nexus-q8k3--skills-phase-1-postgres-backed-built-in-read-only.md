---
# nexus-q8k3
title: 'Skills Phase 1: Postgres-backed & built-in read-only skills via read_skill'
status: completed
type: feature
priority: high
created_at: 2026-12-27T17:33:42Z
updated_at: 2026-12-27T18:09:44Z
---

Implement Phase 1 of docs/plans/skills.md plus the built-in SkillSource seam (starting with the nexus self-knowledge skill backed by priv/docs/).

- [x] Schema & store: add 0014_skills.sql migration, SQL queries (including atomic insert_thread CTE with thread_skill), regenerate sql.gleam with squirrel, update store, store/persist, store_mock, and differential store tests
- [x] Domain, static SkillSource, and registries: implement nexus/skill.gleam, SkillSource/SkillLoader seam + priv/docs/ nexus skill, nexus/skill_registry.gleam, and bot/bot_registry skill validation
- [x] Tool & thread wiring: add read_skill to nexus/tools.gleam, inject ToolCtx.skills, wire thread_create/thread_registry (create_thread_from_bot, create_dm, hydration) keeping KV-cache invariants intact
- [x] HTTP API & Settings UI: add /skills and /bots skill fields in nexus/web.gleam, Settings -> Skills tab, bot skill picker, and thread info pane display
- [x] Verification: offline gleam test, prefix-stability checks, differential store tests, and gleam format --check src test

## Summary of Changes

Implemented Skills Phase 1 plus the read-only built-in `SkillSource` seam (`docs/plans/skills.md` §2, §5a):

- **Schema & store:** Added `sql/migrations/0014_skills.sql` (`skill`, `bot.skill_mode`, `bot_skill`, `bot_static_skill`, `thread_skill` with `source`), SQL queries under `src/nexus/store/sql/` (including atomic `insert_thread.sql` CTE with `thread_skill` and `insert_bot.sql`/`update_bot.sql` CTEs), regenerated `src/nexus/store/sql.gleam` with `squirrel`, updated `store`, `store/persist`, `test/store_mock.gleam`, and added `skills_and_atomic_thread_skills` to `src/nexus/store/contract.gleam`.
- **Domain, static `SkillSource`, and registries:** Implemented pure domain module `src/nexus/skill.gleam`, built-in `priv/docs/` `nexus` self-knowledge skill in `src/nexus/skill_builtin.gleam` (using `nexus_env_ffi` confined reads and `NEXUS_SKILL_MAX_BYTES`), `src/nexus/skill_registry.gleam` (reserving built-in names with 409 and marking static skills read-only with 405), and `bot`/`bot_registry` skill validation (`sk<N>`, `builtin:<name>`, duplicate name conflict refusal, chat-only bot refusal).
- **Tool & thread wiring:** Added `read_skill` to `src/nexus/tools.gleam` (`ToolCtx.skills`, excluded from `default_names`, auto-included when a thread has >= 1 skills), wired `create_thread_from_bot`, `create_dm`, hydration, and live refresh in `src/nexus/thread/thread_registry.gleam`, and wired `skill_registry` in `src/nexus/boot.gleam`.
- **HTTP API & Settings UI:** Added `/skills` CRUD routes and `/bots` `skill_mode`/`skill_ids` fields in `src/nexus/web.gleam`, `Settings -> Skills` tab and `Bot -> Skills` picker in `src/nexus/ui/settings.gleam`, and frozen skill chips in the thread info pane in `src/nexus/ui.gleam`.
- **Verification:** `gleam format --check src test`, `squirrel check`, `nexus/store/verify` (15/15 against Postgres 17), and `gleam test` (1418 passed, 0 failed).
