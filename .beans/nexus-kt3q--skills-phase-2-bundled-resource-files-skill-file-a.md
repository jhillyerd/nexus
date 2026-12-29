---
# nexus-kt3q
title: 'Skills Phase 2: bundled resource files (skill_file) and agentskills.io import/export'
status: completed
type: feature
priority: high
created_at: 2026-12-29T19:17:53Z
updated_at: 2026-12-29T19:27:48Z
---

Implement Phase 2 of docs/plans/skills.md:

- [x] Schema & store: add 0015_skill_files.sql migration, skill_file SQL queries, regenerate sql.gleam via squirrel, update store, store/persist, test/store_mock.gleam, and differential store contract tests
- [x] Domain & registry: path/size validation, SKILL.md frontmatter parser/formatter, wire read_skill(name, path) and Bundled files footer in build_loader, add file CRUD & import to skill_registry
- [x] HTTP API & CLI: add /skills/:id/files/*path, /skills/import, /skills/:id/export routes in web.gleam, and nexus/skill_cli import/export helper
- [x] Settings UI: bundled file list/editor inside Skills settings view (hostile text safe, read-only for static skills)
- [x] Verification: offline gleam test, migration + squirrel check + differential Postgres store verify, and gleam format --check src test


## Summary of Changes

Implemented Skills Phase 2 (`docs/plans/skills.md`):

- **Schema & store**: Added `sql/migrations/0015_skill_files.sql` (`skill_file` table with `ON DELETE CASCADE`), 5 SQL queries under `src/nexus/store/sql/` (`list_skill_files`, `list_skill_file_paths`, `get_skill_file`, `upsert_skill_file`, `delete_skill_file`), regenerated `src/nexus/store/sql.gleam` with `squirrel`, wired `store`, `store/persist`, `test/store_mock.gleam`, and extended `skills_and_atomic_thread_skills` in `src/nexus/store/contract.gleam`.
- **Domain, tool & registry**: Added `StoredSkillFile`, `SkillFileInput`, `SkillFileView`, `DbSkillReader`, strict POSIX path/size validation (`validate_skill_file_path`, `validate_file_content`, per-skill count & total-bytes caps), `parse_skill_md` / `format_skill_md` for `agentskills.io` YAML frontmatter, wired `read_skill(name, path)` + `Bundled files:` footer in `skill.build_loader` and `thread_registry`, and added `ListFiles` / `GetFile` / `UpsertFile` / `DeleteFile` / `ImportSkill` / `ExportSkill` to `src/nexus/skill_registry.gleam`.
- **HTTP API & CLI**: Added `GET /skills/:id/files`, `GET/PUT/DELETE /skills/:id/files/*path`, `POST /skills/import`, and `GET /skills/:id/export` in `src/nexus/web.gleam`, plus `src/nexus/skill_cli.gleam` (`gleam run -m nexus/skill_cli import <dir>` / `export <name-or-id> <dir>`).
- **Settings UI**: Added bundled files list and inline file editor inside `skill_edit_form` plus a read-only viewer for static skills in `src/nexus/ui/settings.gleam` (all rendered as Lustre text nodes).
- **Verification**: `gleam test` (1426 passed, 0 failed), `squirrel check` (All good), `nexus/store/verify` (15 passed, 0 failed against Postgres), and `gleam format --check src test`.
