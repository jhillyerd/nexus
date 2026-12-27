---
# nexus-zc74
title: Document built-in/read-only skill sources in skills plan
status: completed
type: task
priority: normal
created_at: 2026-12-27T17:12:08Z
updated_at: 2026-12-27T17:12:46Z
---

Update docs/plans/skills.md to design multi-source SkillLoader/SkillCatalog support for built-in (e.g. priv/docs/ nexus self-knowledge) and future read-only disk skills, including bot/thread binding schema and name collision rules.

## Summary of Changes

Updated `docs/plans/skills.md` to support built-in and future read-only disk skill sources behind `SkillSource`/`SkillLoader`:
- Added `bot_static_skill` beside `bot_skill` (preserving strict NOT NULL FKs on `bot_skill`) and `source` (`db` | `builtin` | `disk`) + check constraint on `thread_skill`.
- Added §5a documenting why static skills use `SkillSource`/`SkillLoader` rather than a hidden plugin API, name collision/precedence rules, canonical ref IDs (`builtin:<name>`), and the first built-in `nexus` self-knowledge skill backed by `priv/docs/`.
- Updated HTTP API, Settings UI, and Phase 1 rollout notes accordingly.
