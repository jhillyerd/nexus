# Skills

Skills are reusable, task-specific playbooks (following the `agentskills.io` progressive-disclosure model) that bots load on demand through the compiled-in `read_skill(name, path?)` tool.

## How Progressive Disclosure Works

- **Tier 1 (Discovery):** At thread creation, nexus appends a compact `<available_skills>` catalog (`name` + single-line `description`) to the frozen `thread.system_prompt` and includes `read_skill` in `thread_toolset`. Threads with zero skills add zero prompt or tool-schema bytes.
- **Tier 2 (Activation):** Calling `read_skill(name)` appends the skill's markdown body (and a compact `Bundled files:` listing when resource files exist) as a normal tool result at the transcript tail — keeping the KV prefix cache intact across turns.
- **Tier 3 (Resources & Scripts):** Calling `read_skill(name, path)` loads a bundled UTF-8 text file (such as `references/guide.md`). In threads with a local workspace, bundled Postgres `skill_file` rows are also staged read-only outside the writable workspace so sandboxed `bash` can execute scripts safely (built-in skill resources like `builtin:nexus` are served only via `read_skill(name, path)`).

## Postgres & Built-in Skills

- **Postgres skills (`sk<N>`):** Stored in the `skill` and `skill_file` tables and managed in **Settings → Skills** or the `/skills` HTTP API. Deleting a skill detaches it from bots (`ON DELETE CASCADE`) while existing threads degrade cleanly to a tool error.
- **Built-in read-only skills (`builtin:<name>`):** Served directly from bundled package files — starting with `builtin:nexus`, which exposes `priv/docs/INDEX.md` and these topic guides. Built-in names are reserved so user skills cannot shadow them.

## Bot Assignment & Thread Snapshots

Configure skills per bot in **Settings → Bots** (or `POST`/`PATCH /bots`):

- `skill_mode`: `"selected"` (default; uses explicit `skill_ids` — zero skills by default) or `"all"` (snapshots all current Postgres and built-in skills at thread creation).
- `skill_ids`: canonical refs (`"sk<N>"` and `"builtin:<name>"`).
- Chat-only bots (`tools: []` with no MCP servers) cannot enable skills (`400` on save).
- Thread bindings freeze at creation in `thread_skill` (covering both user threads and bot-to-bot DM channels); renaming a Postgres skill keeps existing threads working.

## Bundled Files, Size Caps & Script Staging

- **Limits:** Skill bodies and bundled text files are capped at `NEXUS_SKILL_MAX_BYTES` (default `65536` / 64 KiB); the `Bundled files:` footer carries a separate 4 KiB budget.
- **Local workspace staging:** When a thread has a local workspace and bound Postgres skills with `skill_file` rows, nexus lazily stages those files into a read-only managed directory (`kind = 'skill'`, tombstoned on thread delete) and mounts them read-only at `/skills/<name>/...` under `bwrap` or exposes `$NEXUS_SKILLS_DIR` under `nono`/`none`. Built-in skill files are not staged into workspaces, and scripts are never copied into the writable workspace or pushed to remote `nexus-tui` nodes.

## Importing & Exporting `SKILL.md` Folders

- **HTTP API:** `GET/POST /skills`, `GET/PATCH/DELETE /skills/:id`, `GET /skills/:id/files` (list), `GET/PUT/DELETE /skills/:id/files/*path`, `POST /skills/import`, and `GET /skills/:id/export`.
- **CLI helper:** Import or export `agentskills.io` directories (`SKILL.md` + bundled text files) against a running server:
  - `NEXUS_URL=http://127.0.0.1:8080 NEXUS_API_KEY=... gleam run -m nexus/skill_cli import ./my-skill`
  - `NEXUS_URL=http://127.0.0.1:8080 NEXUS_API_KEY=... gleam run -m nexus/skill_cli export my-skill ./out-dir`
