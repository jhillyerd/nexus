---
title: Nexus — Scheduled Tasks (cron & one-shot recurring bot runs)
status: active
tags: [computing, self-hosting, local-llm, agents, gleam, beam, schedules, cron, postgres, ui]
updated: 2026-12-30
---

# Scheduled Tasks: Cron & One-Shot Bot Runs

Related: `docs/plans/completed/bots.md` (bot-only threads), `docs/plans/completed/projects.md` (shared project workspaces & briefs), `docs/plans/completed/bot-channels.md` (non-human thread creation & utility-title skip), `docs/plans/completed/workspace-sandbox.md` (unattended execution & per-bot network policies).

**Thesis.** A Nexus **schedule** binds a `(bot, optional project, prompt)` to a time trigger — either a 5-field cron expression or a one-shot timestamp — in an explicit IANA timezone. On each due tick, a supervised `schedule_registry` actor triggers an ordinary Nexus thread (either a fresh thread per run or a persistent thread reused across runs), records the attempt in `schedule_run`, and surfaces status and run history in **Settings → Schedules** over `/ws` (no new REST/JSON routes).

Key properties:

- **KV-cache safe by construction:** Scheduled threads are ordinary bot-sourced threads. Per-run schedules freeze a clean thread per execution; persistent-thread schedules append turns to a single thread and reuse its KV-cache prefix across runs (relying on normal context compaction). `thread.schedule_id` is pure routing/display metadata and never enters request bytes.
- **Strict bot inheritance:** Schedules carry no model, toolset, or workspace overrides — execution policy stays on the bot template (e.g., a dedicated scheduled-task bot with a tightened `workspace_net` policy).
- **Single-node BEAM reliability:** Persisted `next_run_at` + `schedule_run` state in Postgres survives restarts cleanly, with deterministic missed-run rules, per-schedule overlap skipping, a global concurrency cap, and automatic pause after consecutive failures.
- **Forward-compatible DDL:** `thread_mode` is a `CHECK`-constrained `text` column (not a boolean or Postgres `ENUM`), and `schedule_run` indexes `(schedule_id, started_at DESC)` with `thread_id`, so a future `"carry_forward"` mode (summarizing the previous run into the next run with an optional custom prompt) requires only a trivial constraint update and nullable prompt column — no table rewrite.

---

## Vocabulary

- **Schedule** — a persisted automation rule in the `schedule` table binding `(name, bot_id, project_slug, prompt)` to a trigger (`cron` or `once`), an IANA `timezone`, a `thread_mode` (`per_run` or `persistent`), and operational limits (`auto_archive_after_runs`, failure counter).
- **Trigger** — either `cron` (standard 5-field expression: `minute hour dom month dow`) or `once` (a single `timestamptz` wall-clock instant).
- **Thread mode (`schedule.thread_mode`)** — how runs map to threads:
  - `'per_run'` *(default)*: creates a fresh thread for every run, titled `<Schedule Name> — <YYYY-MM-DD HH:MM>`.
  - `'persistent'`: reuses `schedule.persistent_thread_id`, titled `<Schedule Name>`, appending each tick's `prompt` as a new turn. If the user archives or deletes that thread, the next tick silently creates a fresh persistent thread and rebinds `persistent_thread_id`.
- **Schedule run (`schedule_run`)** — an immutable-after-completion audit row for every firing attempt (scheduled tick or manual "Run now"), recording `status` (`running`, `succeeded`, `failed`, `skipped`, `missed`), timestamps, linked `thread_id`, and any error/skip reason.
- **Disabled reason (`schedule.disabled_reason`)** — optional human-readable explanation set when the system auto-disables a schedule (e.g., `"completed one-shot"`, `"missed one-shot"`, `"paused after 5 consecutive failures"`), cleared when the user manually re-enables it.

---

## Design summary

### 1. KV-cache & thread invariants (zero amendments required)

1. **`thread.schedule_id` is display/routing metadata only.** It never enters `transcript` or request JSON.
2. **Deterministic titles; utility titles/tags skipped.** Scheduled threads receive their title at creation (`NewThread.title` non-empty), and `thread.arm_utility` no-ops whenever `spec.schedule_id` is `Some(_)` (matching `spec.parent_thread_id` for bot channels).
3. **Hostile text invariant holds.** Schedule names, prompts, cron expressions, and run error/skip reasons render strictly as Lustre text nodes — no `innerHTML` anywhere.
4. **One frozen toolset & project binding per thread.** Creating a scheduled thread goes through the exact same `thread_registry.create` path as human-created threads, resolving the bot's provider, model, toolset, MCP servers, skills, workspace mode/policy, and optional project workspace/brief.
5. **Turn origin stamp.** Scheduled prompts are delivered with display-only origin author `Some("schedule")` (via the existing transcript origin sidecar, never affecting request bytes) so the chat log distinguishes scheduled prompts from manual human messages on persistent threads. Mirroring the existing `"system"` reservation in `nexus/bot.gleam`, bot name validation reserves `"schedule"` (`Error(ReservedName)`) so a real bot can never collide with the scheduled-prompt stamp, and `ui.gleam` renders `Some("schedule")` with a scheduled-prompt badge rather than a collapsed bot-DM turn.

---

### 2. Schema (`sql/migrations/0017_schedules.sql`)

Singular, unquoted-safe table and column names, `timestamptz` timestamps (read as `extract(epoch from x)::int8`, written via `to_timestamp($1)` or `now()`), `<parent>_id` foreign keys, and `<table>_<purpose>` indexes per `AGENTS.md`:

```sql
CREATE TABLE schedule (
  id                       text PRIMARY KEY,               -- 'sch<N>', minted by schedule_registry
  name                     text NOT NULL,                  -- trimmed display name, 1..120 chars
  bot_id                   text NOT NULL REFERENCES bot(id) ON DELETE RESTRICT,
  project_slug             text REFERENCES project(slug) ON DELETE RESTRICT,
  prompt                   text NOT NULL,                  -- user prompt delivered on each run
  trigger_kind             text NOT NULL CHECK (trigger_kind IN ('cron', 'once')),
  cron_expr                text,                           -- required when trigger_kind = 'cron'
  run_at                   timestamptz,                    -- required when trigger_kind = 'once'
  timezone                 text NOT NULL DEFAULT 'UTC',    -- validated IANA zone name
  thread_mode              text NOT NULL DEFAULT 'per_run'
                             CHECK (thread_mode IN ('per_run', 'persistent')),
  persistent_thread_id     text REFERENCES thread(id) ON DELETE SET NULL,
  auto_archive_after_runs  int4 CHECK (auto_archive_after_runs IS NULL OR auto_archive_after_runs >= 1),
  enabled                  boolean NOT NULL DEFAULT true,
  disabled_reason          text,                           -- NULL when enabled or manually disabled
  consecutive_failures     int4 NOT NULL DEFAULT 0 CHECK (consecutive_failures >= 0),
  next_run_at              timestamptz,                    -- NULL when disabled or completed one-shot
  last_run_at              timestamptz,
  created_at               timestamptz NOT NULL DEFAULT now(),
  updated_at               timestamptz NOT NULL DEFAULT now(),
  CHECK (
    (trigger_kind = 'cron' AND cron_expr IS NOT NULL AND run_at IS NULL)
    OR (trigger_kind = 'once' AND run_at IS NOT NULL AND cron_expr IS NULL)
  ),
  CHECK (thread_mode = 'persistent' OR persistent_thread_id IS NULL)
);

CREATE INDEX schedule_due
  ON schedule (next_run_at)
  WHERE enabled = true AND next_run_at IS NOT NULL;

CREATE INDEX schedule_bot
  ON schedule (bot_id);

CREATE INDEX schedule_project
  ON schedule (project_slug)
  WHERE project_slug IS NOT NULL;

CREATE TABLE schedule_run (
  id           text PRIMARY KEY,                           -- 'sr<N>', minted by schedule_registry
  schedule_id  text NOT NULL REFERENCES schedule(id) ON DELETE CASCADE,
  thread_id    text REFERENCES thread(id) ON DELETE SET NULL,
  trigger      text NOT NULL CHECK (trigger IN ('scheduled', 'manual')),
  status       text NOT NULL CHECK (status IN ('running', 'succeeded', 'failed', 'skipped', 'missed')),
  scheduled_at timestamptz NOT NULL,                       -- the tick time (or now() for manual)
  started_at   timestamptz NOT NULL DEFAULT now(),
  finished_at  timestamptz,
  error        text                                        -- failure or skip/miss explanation
);

CREATE INDEX schedule_run_history
  ON schedule_run (schedule_id, started_at DESC);

CREATE INDEX schedule_run_thread
  ON schedule_run (thread_id)
  WHERE thread_id IS NOT NULL;

ALTER TABLE thread
  ADD COLUMN schedule_id text REFERENCES schedule(id) ON DELETE SET NULL;

CREATE INDEX thread_schedule
  ON thread (schedule_id)
  WHERE schedule_id IS NOT NULL;
```

**Schema notes:**
- **Deletion guards (`ON DELETE RESTRICT` + transactional row locks):**
  - `schedule.bot_id` uses `ON DELETE RESTRICT`, backed by an explicit check in `bot_registry.delete_bot` (via `store.list_schedule_names_for_bot`) so the UI surfaces a clear message naming the referencing schedule(s) regardless of whether they are enabled or disabled.
  - Projects use soft-delete (`project.deleted_at`), so an FK alone cannot prevent a concurrent schedule create/update from binding to a project being soft-deleted. Serialize both sides on the `project` row lock inside a single Postgres transaction: `project_registry.delete_project` locks the live project (`SELECT slug FROM project WHERE slug = $1 AND deleted_at IS NULL FOR UPDATE`), checks `schedule` references inside that transaction, and only sets `deleted_at = now()` if none exist; symmetrically, `create_schedule` / `update_schedule` with `project_slug = Some(slug)` locks the live project (`SELECT slug FROM project WHERE slug = $1 AND deleted_at IS NULL FOR SHARE`) in the same transaction before writing `schedule`, refusing missing or soft-deleted projects. Archiving a project (`project.archived_at`) remains allowed — archived projects keep their workspaces and threads usable.
  - Deleting a schedule (`DELETE FROM schedule`) cascades to `schedule_run` and `SET NULL`s `thread.schedule_id` so existing run threads are preserved intact. If a run is in flight or queued when a schedule is deleted, `schedule_registry` removes it from the waiting queue, demonitors/detaches its active watcher, and releases the concurrency slot immediately (draining the waiting queue); any in-flight thread turn finishes as an ordinary thread, and late `RunFinished` / `DOWN` messages for a deleted or already-released `run_id` are ignored idempotently without touching deleted DB rows or leaking capacity.
- **Extensibility for future carry-forward summarization:** `thread_mode` is plain `text` with a `CHECK` constraint, and `schedule_run` already indexes `(schedule_id, started_at DESC)` with `thread_id`. Supporting a future `'carry_forward'` mode will only add `'carry_forward'` to the `CHECK` constraint and a nullable `summary_prompt text` column.
- **Boot prune safety:** Scheduled threads keep `title_source = 'auto'` at creation (matching `create_dm`: the deterministic `NewThread.title` is persisted directly, `arm_utility` no-ops on `spec.schedule_id`, and users can still rename them manually). Because `src/nexus/store/sql/select_never_used_threads.sql` selects sweep candidates with `title_source = 'auto'` and `message_count <= 1` (or `<= 2` with a workspace roster line), add `AND schedule_id IS NULL` to `select_never_used_threads.sql` so a scheduled thread that crashed before its first turn committed is not silently swept before boot reconciliation marks its run failed.

---

### 3. Cron parser & IANA timezone semantics (`nexus/schedule.gleam`)

Pure domain module (zero network, actor, or store imports, matching `nexus/bot.gleam` and `nexus/skill.gleam`):

- **5-field cron grammar:** `minute (0-59) hour (0-23) dom (1-31) month (1-12) dow (0-7, where 0 and 7 both mean Sunday)`.
  - Supports `*`, single values, comma lists (`1,15`), ranges (`1-5`), steps (`*/15`, `1-30/5`), and standard case-insensitive month/day names (`JAN`–`DEC`, `SUN`–`SAT`).
  - Standard Vixie/POSIX DOM/DOW semantics: if both `dom` and `dow` are restricted (neither is `*`), a date matches if **either** matches; if only one is restricted, it must match.
- **DST-aware IANA timezone handling:**
  - Timezone names are validated against Postgres's `pg_timezone_names` (cached in `schedule_registry` at boot) — zero extra Hex dependencies and always aligned with the host/Postgres IANA tzdb (including NixOS deployments).
  - Next-fire computation runs behind a small injectable `TzResolver` seam (`local_parts(epoch, tz)` / `resolve_local(y, m, d, h, min, tz)`):
    - In production, backed by Postgres `AT TIME ZONE` queries (batched or single-query next-tick lookup) — cheap because ticks are computed only on schedule create/edit/fire/boot, never in a hot loop.
    - In `gleam test` (offline, no DB), backed by a deterministic fake resolver covering UTC, fixed offsets, spring-forward gaps (non-existent wall-clock times like 02:30 on DST start — skipped or advanced cleanly to the next valid tick), and fall-back folds (ambiguous 01:30 on DST end — fires once on the first occurrence, never twice).
- **One-shot validation:**
  - On create/edit of an enabled one-shot schedule, `run_at` must be in the future (or rejected with a validation error so typos don't silently misfire immediately).

---

### 4. Execution semantics, missed runs, overlap & failure handling

#### Configuration (`nexus/config.gleam`)
- `NEXUS_SCHEDULE_MAX_CONCURRENT` — global concurrency cap on simultaneous scheduled runs (default `2`, `>= 1`). Protects single-GPU / local LLM backends from thundering herds when multiple schedules align on `:00`.
- `NEXUS_SCHEDULE_FAILURE_LIMIT` — consecutive failures before auto-pausing a schedule (default `5`, `>= 1`).
- `NEXUS_SCHEDULE_ONCE_GRACE_SECONDS` — overdue grace window for one-shot schedules across server downtime (default `3600` = 1 hour).
- `NEXUS_SCHEDULE_DEFAULT_TIMEZONE` — fallback IANA timezone when browser TZ is unavailable (default `"UTC"`).

#### Boot reconciliation (missed runs & interrupted runs)
On `schedule_registry` startup (after `thread_registry` is live):
1. **Stale `running` runs (with failure accounting):** Atomically in a single transaction, mark every `schedule_run` row still in `status = 'running'` from before a crash/restart as `status = 'failed'`, `finished_at = now()`, `error = 'interrupted by server restart'`, increment each affected schedule's `consecutive_failures` by its interrupted run count, and for any enabled schedule whose updated `consecutive_failures >= NEXUS_SCHEDULE_FAILURE_LIMIT`, set `enabled = false`, `disabled_reason = "paused after " <> limit <> " consecutive failures"`, `next_run_at = NULL`.
2. **Overdue enabled schedules (`next_run_at <= now`):** Runs only on schedules still `enabled = true` after step 1:
   - **Cron:** Skip all missed ticks; compute and persist the next strictly future `next_run_at > now`. (No catch-up storm after downtime.)
   - **One-shot:**
     - If `now - run_at <= NEXUS_SCHEDULE_ONCE_GRACE_SECONDS`: queue for immediate one-time execution on boot.
     - Otherwise: atomically insert a `schedule_run` row with `status = 'missed'`, `error = 'missed during downtime (past grace window)'` and update `schedule` (`enabled = false`, `disabled_reason = 'missed during downtime'`, `next_run_at = NULL`).

#### Tick dispatch, overlap & concurrency
- `schedule_registry` maintains an in-memory map of schedules, active in-flight runs (`Dict(schedule_id, ActiveRun(run_id, watcher_pid, monitor_ref))` + active count), and a deduplicated waiting FIFO (`List(#(schedule_id, run_id))`).
- Instead of polling every second, `schedule_registry` arms a single BEAM timer (`process.send_after`) to the earliest `next_run_at` across all enabled schedules (clamped to a max sleep interval, e.g., 60s, to guard against clock adjustments), re-arming whenever a schedule is created, updated, enabled, disabled, or fired.
- When a schedule is due (or triggered via manual **"Run now"**):
  1. **Per-schedule overlap check:** If `schedule_id` already has an active run in flight or a claimed run waiting in the concurrency queue:
     - Atomically in one transaction: advance the schedule tick (for scheduled cron/one-shot ticks; manual "Run now" leaves timing unchanged) AND insert a `schedule_run` row with `status = 'skipped'` (`error = 'previous run still in progress'` or `'queued run still pending'`). Do not start a second turn and do not increment `consecutive_failures`.
  2. **Atomic tick advance + claim `schedule_run`:** Atomically in a single Postgres transaction:
     - Advance the schedule for scheduled ticks — cron: compute and persist the next strictly future `next_run_at`; one-shot: set `enabled = false`, `disabled_reason = 'completed one-shot'`, `next_run_at = NULL` (for manual "Run now", leave `next_run_at` and `enabled` unchanged).
     - Insert the `schedule_run` row with `status = 'running'`, `thread_id = NULL`, `scheduled_at`, `started_at = now()`.
     - Because the tick advance and run-row insert commit together, a crash at any point after claiming leaves an auditable `running` row (reconciled on boot) and never silently drops a firing.
  3. **Global concurrency cap check:** If `active_runs >= NEXUS_SCHEDULE_MAX_CONCURRENT`, append `#(schedule_id, run_id)` to the waiting FIFO and wait until an active slot frees up; otherwise claim a slot and dispatch immediately.
  4. **Resolve thread & attach `thread_id`:**
     - `per_run`: call `thread_registry.create` with the bot's resolved template, optional `project_slug` + `project_brief`, `schedule_id = Some(id)`, and `title = "<name> — <YYYY-MM-DD HH:MM>"` (formatted in the schedule's timezone).
     - `persistent`: if `persistent_thread_id` is `Some(tid)`, check if it exists and is not archived (via `thread_registry`); if missing or archived, create a fresh thread titled `<name>` with `schedule_id = Some(id)` and persist the new `persistent_thread_id` on `schedule`.
     - If thread creation fails (e.g., provider down or unknown toolset), report `RunFinished(run_id, Failed(reason))` immediately so the already-inserted `schedule_run` row is marked `failed` with normal failure accounting and slot release.
     - On success, persist `UPDATE schedule_run SET thread_id = $2 WHERE id = $1`.
  5. **Deliver turn & observe completion:**
     - Spawn a lightweight monitored **run watcher** process that joins the target thread, delivers `prompt` (with display-only `author = Some("schedule")`), waits for the terminal thread event (`TurnDone`, `TurnStopped`, or `TurnFailed`) or thread `DOWN`, and reports `RunFinished(run_id, outcome)` back to `schedule_registry`.
     - If `SendResult.Busy` occurs on a persistent thread (e.g., a human is mid-turn in that persistent thread), mark the run `status = 'skipped'`, `error = 'thread busy with active turn'` (does not increment `consecutive_failures`).

#### Completion, failure tracking & retention
When `RunFinished(run_id, outcome)` (or a watcher `DOWN`) arrives at `schedule_registry`:
- **Idempotency guard (deleted schedule / already released):** Look up `run_id` in the active-runs map; if absent (e.g., the schedule was deleted mid-run and its slot was already released), ignore the message without touching the database.
- **Success (`TurnDone`):**
  - Update `schedule_run` (`status = 'succeeded'`, `finished_at = now()`).
  - Reset `schedule.consecutive_failures = 0`, update `last_run_at = now()`.
  - **Auto-archive retention (`per_run` only):** If `auto_archive_after_runs = Some(n)`, query the schedule's non-archived run threads ordered newest-first, and archive any past the newest `n` via `thread_registry.archive` (respecting the persistence-first archive cascade).
- **Stopped (`TurnStopped`):**
  - Update `schedule_run` (`status = 'failed'`, `finished_at = now()`, `error = 'stopped by user'`); do not increment `consecutive_failures` on manual stop.
- **Failure (`TurnFailed(reason)` / create error / crash):**
  - Update `schedule_run` (`status = 'failed'`, `finished_at = now()`, `error = reason`).
  - Increment `schedule.consecutive_failures`. If `>= NEXUS_SCHEDULE_FAILURE_LIMIT` (and still enabled), set `enabled = false`, `disabled_reason = "paused after " <> n <> " consecutive failures"`, `next_run_at = NULL`.
- Release the concurrency slot and drain the waiting queue if non-empty.

---

### 5. Supervision & module layout

`boot.gleam` places `schedule_registry` **after `thread_registry`** and **before `mist`** in the `OneForAll` root supervisor:
- `store` → `plugin_*` → `mcp_*` → `provider_registry` → `skill_registry` → `bot_registry` → `project_registry` → thread factory supervisor (`thread_registry.factory_builder`) → `thread_registry` → **`schedule_registry`** → `mist`.
- Cross-registry calls follow the existing named-subject + `rescue.rescue` discipline (`bot_registry`, `project_registry`, `thread_registry`), never holding direct actor references across restarts.
- `bot_registry` and `project_registry` check referencing schedules directly via `store` (matching `bot_registry.store_validate_skills`), avoiding any circular registry dependency.

New modules:
- `src/nexus/schedule.gleam` — pure domain types (`Schedule`, `ScheduleRun`, `Trigger`, `ThreadMode`, `RunStatus`, `ScheduleParams`, `ScheduleUpdate`), 5-field cron parser & matcher, validation, title formatting.
- `src/nexus/schedule_registry.gleam` — OTP actor managing CRUD, timer scheduling, boot reconciliation, concurrency cap, run watchers, and auto-archive retention.
- `src/nexus/store/sql/*schedule*.sql` — squirrel queries for `schedule` and `schedule_run`.

Modified modules:
- `sql/migrations/0017_schedules.sql` — schema migration.
- `src/nexus/store.gleam` & `src/nexus/store/persist.gleam` — store seam methods + `test/store_mock.gleam` stubs.
- `src/nexus/config.gleam` — scheduler env vars.
- `src/nexus/bot.gleam`, `src/nexus/bot_registry.gleam` & `src/nexus/project_registry.gleam` — reserve `"schedule"` in bot name validation (alongside `"system"`), and add delete guards blocking deletion when any schedule references the bot or project.
- `src/nexus/thread.gleam` & `src/nexus/thread/thread_registry.gleam` — `schedule_id` on `NewThread` / `ThreadSummary`, skip `arm_utility` when `schedule_id` is `Some(_)`, allow `author = Some("schedule")` on send.
- `src/nexus/boot.gleam` — wire `schedule_registry` into the supervision tree and pass its name to `web`/`ui`.
- `src/nexus/ui.gleam` & `src/nexus/ui/settings.gleam` — **Settings → Schedules** tab + sidebar schedule badge & filter.

---

### 6. UI specification (Lustre `/ws` only, Pico-first)

1. **Settings → Schedules (`SettingsTab.SchedulesTab`):**
   - Follows the exact `BotsTab` / `ProjectsTab` / `SkillsTab` layout, RBAC, and two-step delete confirmation.
   - **Schedule list:** Each row shows name, target bot (+ optional project chip), trigger summary (cron expression or one-shot time + timezone), thread mode (`Per run` / `Persistent`), enabled toggle, next run time, last run status badge, and any `disabled_reason` alert banner (e.g., auto-paused after 5 failures).
   - **Actions per schedule:** Enable/Disable toggle, **"Run now"** button (disabled while a run is in flight), Edit, Delete (two-step confirmation).
   - **Create / Edit form:**
     - Name, Bot picker (required), Project picker (optional, active projects), Prompt textarea.
     - Trigger kind toggle (`Cron` vs `One-shot`):
       - Cron: 5-field expression input with live human-readable preview / next 3 run times (or inline validation error).
       - One-shot: date/time input (`datetime-local`).
     - Timezone selector (defaults to browser `Intl.DateTimeFormat().resolvedOptions().timeZone` passed via `ui.Flags`, falling back to server default).
     - Thread mode (`Fresh thread per run` / `Persistent thread`).
     - Optional `Auto-archive after N runs` numeric input (shown for `per_run` mode).
   - **Run history drawer/section:** Expanding a schedule shows recent `schedule_run` entries (status badge, scheduled/started/duration, clickable link that closes Settings and opens `thread_id`, and error/skip reason if present).
2. **Main sidebar (`src/nexus/ui.gleam`):**
   - Scheduled threads render with a quiet schedule badge (reusing existing badge/chip styling).
   - Add a sidebar filter toggle (e.g., All / Manual / Scheduled, alongside the existing project filter) so high-frequency scheduled runs can be hidden or isolated with one click.

---

## Phased rollout

### Phase 1 — Schema, pure domain & store seam
- Migration `sql/migrations/0017_schedules.sql` (`schedule`, `schedule_run`, `thread.schedule_id`).
- Squirrel queries + `store.gleam` / `persist.gleam` / `store_mock.gleam`.
- Pure `nexus/schedule.gleam`: types, validation, 5-field cron parser/matcher, next-tick calculator with `TzResolver` seam, title formatting.
- Bot & project deletion guards (`bot_registry.delete_bot`, `project_registry.delete_project`).
- Unit tests: cron parsing/matching (including DOM/DOW OR rule, ranges, steps, month/dow names), DST spring-forward & fall-back transitions, validation, mock store round-trips, and bot/project delete refusal.

### Phase 2 — `schedule_registry` actor, thread integration & boot wiring
- `thread.gleam` & `thread_registry.gleam`: `schedule_id` provenance on `NewThread`/`ThreadSummary`, skip `arm_utility`, scheduled send author stamp.
- `schedule_registry.gleam`: CRUD, single-timer scheduler loop, boot reconciliation (stale running → failed, cron skip, one-shot grace window), per-schedule overlap skip, global concurrency cap + waiting queue, persistent-thread recreation on missing/archived, run watcher, consecutive failure auto-pause, and per-run auto-archive retention.
- `config.gleam` & `boot.gleam` wiring.
- Offline actor tests covering every lifecycle path (cron fire, one-shot fire & auto-disable, boot missed-run handling, overlap skip, concurrency cap queuing, persistent thread recreation after archive/delete, failure auto-pause & reset on success, auto-archive retention).

### Phase 3 — UI (Settings → Schedules & sidebar integration)
- `SettingsTab.SchedulesTab` in `src/nexus/ui/settings.gleam` (list, create/edit form, enable/disable, "Run now", run history with thread links, failure banners).
- Pass browser timezone in `ui.Flags` (from `page.gleam`) as default for new schedules.
- Sidebar schedule badge + filter in `src/nexus/ui.gleam`.
- Offline `test/ui_test.gleam` coverage (including hostile-text XSS regression for schedule names, prompts, and error strings).

---

## Deferred / future follow-ups

- **Carry-forward / summarized runs:** A third `thread_mode = 'carry_forward'` that summarizes/compacts the previous completed run's thread (optionally using a custom `summary_prompt`) and seeds the next run's fresh thread with that summary. The v1 schema (`text` `thread_mode` + indexed `schedule_run(schedule_id, started_at DESC)`) is intentionally shaped so this lands with a minimal additive migration.
- **Persistent thread auto-restore:** Re-evaluate after using the UI whether an archived persistent thread should be automatically restored instead of silently creating a fresh persistent thread.
- **Bot scheduling tools:** Compiled-in tools (`create_schedule`, `list_schedules`, `pause_schedule`) with quotas/guardrails so bots can manage schedules themselves.
- **External notifications / webhooks:** Post run summaries or failure alerts to external channels or another Nexus thread.
- **REST/JSON HTTP API:** Expose schedule CRUD/triggers over HTTP if external automation needs it.
