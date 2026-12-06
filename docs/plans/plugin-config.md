---
title: Nexus — DB-backed plugin configuration and Settings UI
status: active
tags: [computing, self-hosting, local-llm, agents, gleam, beam, plugins, settings, ui]
updated: 2026-12-06
---

# Plugin Configuration: Postgres + Settings UI (replacing env vars)

**Thesis.** Compiled-in plugins are currently configured via environment
variables (`NEXUS_PLUGINS`, `NEXUS_SEARXNG_BASE_URL`, `NEXUS_SEARXNG_TOKEN`)
and frozen into a static `ProviderTable` at boot before the database is even
connected. Moving `web_search` into the `searxng` plugin (#237) exposed how
unfriendly that is: enabling a plugin requires editing env vars, adding
per-plugin fields to `config.gleam`, storing secrets in plaintext env, and
restarting Nexus.

Providers and Bots already established the right pattern in Nexus: Postgres
tables, AES-256-GCM secret encryption via `nexus/support/crypto`, a registry
actor, and live CRUD in the Settings UI (`src/nexus/ui/settings.gleam`). This
plan brings compiled-in plugins onto that same model — with **no HTTP API**
(Settings is a Lustre server component talking directly to registry actors over
Erlang `Subject`s) and a **clean cut** removing `NEXUS_PLUGINS` and
`NEXUS_SEARXNG_*`.

MCP servers (`NEXUS_MCP_SERVERS_JSON`) have the same env-var ergonomics problem
and are recorded here as a follow-up phase once compiled-in plugins land.

## Design summary

### 1. Typed config schema on compiled-in plugins

Every compiled-in plugin declares its configuration surface alongside its tool
definitions in a `PluginDefinition` (in `src/nexus/tools/tool_provider.gleam` /
`src/nexus/tools/plugin.gleam`):

```gleam
pub type FieldKind {
  StringField
  UrlField
  SecretField
  IntField
  BoolField
}

pub type ConfigField {
  ConfigField(
    key: String,
    label: String,
    description: String,
    kind: FieldKind,
    required: Bool,
    default: Option(String),
  )
}

pub type ResolvedConfig {
  ResolvedConfig(
    settings: Dict(String, String),
    secrets: Dict(String, String),
  )
}

pub type PluginDefinition {
  PluginDefinition(
    name: String,
    title: String,
    description: String,
    config_schema: List(ConfigField),
    tools: List(ToolDef),
    build: fn(ResolvedConfig) -> Result(Plugin, String),
  )
}
```

- `config.gleam` never grows per-plugin fields again.
- `searxng` declares:
  - `base_url` (`UrlField`, required — validated with `net.validate_url(_, True)`)
  - `token` (`SecretField`, optional — encrypted at rest, never logged or returned)
- `example` declares `config_schema: []`.
- Settings renders each plugin's config form generically from `config_schema`,
  and `plugin_registry` validates every save against the same schema before
  persisting or starting the actor.

### 2. Persistence (`sql/migrations/0006_plugin_config.sql`)

One new singular table following the `AGENTS.md` schema conventions:

```sql
CREATE TABLE plugin (
  name               text PRIMARY KEY,
  enabled            boolean NOT NULL DEFAULT false,
  settings_json      text NOT NULL DEFAULT '{}',
  secrets_encrypted  bytea,
  key_version        int NOT NULL DEFAULT 1,
  created_at         timestamptz NOT NULL DEFAULT now(),
  updated_at         timestamptz NOT NULL DEFAULT now()
);
```

- **Row absence = disabled with defaults.** Compiled-in plugins do not require
  seed rows; `plugin_registry` merges the compiled-in definition list with
  persisted `plugin` rows so every compiled-in plugin appears in Settings even
  on a fresh database.
- **Secret confidentiality** mirrors `provider.api_key_encrypted`:
  - All `SecretField` values for a plugin are packed as a JSON object
    `{"token": "..."}` and encrypted in one AES-256-GCM envelope via
    `crypto.encrypt(key, "plugin:" <> name, json)`.
  - `secrets_encrypted` is `NULL` when no secrets are set.
  - The store seam (`src/nexus/store.gleam`) moves only ciphertext bytes.
  - Reads return masked metadata (`configured_secrets: List(String)` or
    per-field `has_value: Bool`), never plaintext secret values.
- **Partial secret updates** match `provider_registry`:
  - Submitting a blank/absent secret field preserves the existing stored secret.
  - An explicit clear action removes that secret key (re-encrypting the
    remaining secrets, or setting `secrets_encrypted = NULL` if none remain).
  - Non-secret fields replace on save.

### 3. `plugin_registry` and dynamic supervision

Today `boot.gleam` runs `plugin.boot(cfg)` *before* the database `store` starts
and threads a static `tools.ProviderTable` into `bot_registry` and
`thread_registry`.

With DB-backed config:

- A dynamic `plugin_sup` (OneForOne / `factory_supervisor`) and `plugin_registry`
  actor start inside the supervision tree **after** `store` (alongside
  `provider_registry` and `bot_registry`).
- **Boot**:
  1. `plugin_registry` loads all `plugin` rows from Postgres.
  2. Decrypt-validates every `secrets_encrypted` envelope loudly at boot
     (matching `provider_registry` — a wrong `NEXUS_ENCRYPTION_KEY` or tampered
     row fails boot rather than surfacing on a later tool call).
  3. Mints a stable `process.Name(tool_provider.Msg)` once per compiled-in
     plugin.
  4. Starts a supervised plugin actor for each row with `enabled = true` whose
     config validates cleanly (if a stored enabled row has invalid config, log
     loudly and keep it stopped/errored rather than bricking boot so the user
     can fix it in Settings).
- **Live mutations** (`Configure` / `Enable` / `Disable`):
  1. Validate non-secret + merged secret values against `config_schema` and run
     `definition.build(resolved)` to verify the plugin constructs cleanly.
  2. Persist to Postgres first (persistence-first).
  3. Reconcile the supervised actor:
     - `enabled = true` (was stopped): start actor under its pre-minted `Name`.
     - `enabled = true` (was running): stop old child, start new child under the
       same `Name` with the new config.
     - `enabled = false` (was running): stop child.
  4. Notify `thread_registry` (or let consumers query `plugin_registry`) so
     active tool catalogs reflect the change immediately without restarting.

### 4. Dynamic catalog & relaxing frozen-toolset for disabled plugins

Previously, `AGENTS.md` required one strictly frozen toolset per thread for
prefix-cache stability, so removing a plugin broke hydration of old threads.
Editing which plugins are enabled or assigned to a bot is a rare admin action,
and paying a one-time context re-prefill is preferable to keeping dead tool
schemas in the model's prompt (where the model wastes turns hitting
`"tool provider is unavailable"`).

- **Live catalog lookup**: `bot_registry` (validation + Settings tool picker)
  and `thread_registry` (thread creation + hydration) read the current enabled
  `ProviderTable` from `plugin_registry` rather than capturing a boot-time
  snapshot.
- **Disabling a plugin**:
  - **New threads / bot saves**: tools from a disabled plugin are not in the
    enabled catalog and are refused at create/save time.
  - **Existing threads (hydration)**: when hydrating a thread whose
    `thread_toolset` mentions a compiled-in plugin tool that is currently
    disabled, **filter out** the disabled plugin tool instead of failing
    hydration or sending a dead tool schema to the LLM.
  - **Live threads**: when `plugin_registry` disables/re-enables a plugin,
    notify `thread_registry` to refresh affected live thread actors' tool
    bundles between turns (never mutating an in-flight turn's runner).
  - **Unknown (non-existent) tool names** still fail loudly — only known
    compiled-in plugins that are currently disabled are filtered.
- Update the "One frozen toolset per thread" invariant in `AGENTS.md` to record
  this rule: toolsets stay byte-stable across normal turns (preserving KV-cache
  prefix hits on the hot path), while explicit admin plugin/bot toggles may
  update the active tool list and pay a one-time re-prefill.

### 5. Settings UI (`PluginsTab`), no HTTP API

Settings is a Lustre server component (`src/nexus/ui/settings.gleam`) wired
directly to registry actors via Erlang `Subject`s. No HTTP routes in
`src/nexus/web.gleam` are needed for plugins.

- Add `PluginsTab` to `SettingsTab` (alongside `BotsTab` and `ProvidersTab`).
- List all compiled-in plugins with:
  - Title, description, enabled/disabled status badge, and exposed tool names.
  - Quick toggle or Configure button opening a `<dialog open>` editor.
- The `<dialog open>` editor renders fields directly from `config_schema`:
  - `StringField` / `UrlField`: text/url input with label, description, required
    marker, and current value.
  - `SecretField`: password input showing a "Configured (leave blank to keep)"
    hint when set, plus a "Clear secret" checkbox/action.
  - `IntField`: number input.
  - `BoolField`: checkbox.
  - Enable/disable toggle and inline validation error feedback.
- Saving a plugin mutation emits a signal to the parent UI to refresh the
  plugin list and the Bot dialog's tool picker (so newly enabled plugin tools
  appear immediately when configuring a bot, and disabled ones disappear).

### 6. Clean removal of plugin env vars

Remove from `src/nexus/config.gleam`, docs, and tests:
- `NEXUS_PLUGINS`
- `NEXUS_SEARXNG_BASE_URL`
- `NEXUS_SEARXNG_TOKEN`

Keep as operational guardrails:
- `NEXUS_PLUGIN_TIMEOUT_MS`
- `NEXUS_PLUGIN_MAX_OUTPUT_CHARS`

## Phases

### Phase 1 — Schema, persistence, and typed plugin definitions
1. Add `FieldKind`, `ConfigField`, `ResolvedConfig`, and `PluginDefinition` to
   `tool_provider.gleam` / `plugin.gleam`; update `plugin_example` and
   `plugin_searxng` to declare their schemas and builders.
2. Add migration `sql/migrations/0006_plugin_config.sql` (`plugin` table) and
   SQL queries under `src/nexus/store/sql/` (`list_plugins.sql`,
   `upsert_plugin.sql`, `delete_plugin.sql` if needed), regenerate `sql.gleam`
   via `squirrel`, and extend `src/nexus/store.gleam` + `test/store_mock.gleam`.

### Phase 2 — `plugin_registry`, dynamic supervision, and catalog wiring
1. Implement `src/nexus/tools/plugin_registry.gleam` (boot load + decrypt
   validation, schema validation, encrypted secret merge/clear, dynamic actor
   start/restart/stop under `plugin_sup`, masked metadata reads, enabled
   `ProviderTable` projection).
2. Rewire `src/nexus/boot.gleam` so `plugin_sup` + `plugin_registry` start
   after `store`, and update `bot_registry` and `thread_registry` to read
   enabled plugin tools dynamically.
3. Implement disabled-plugin filtering on thread hydration and live-thread
   bundle refresh on plugin toggle; update `AGENTS.md` frozen-toolset invariant.
4. Remove `NEXUS_PLUGINS`, `NEXUS_SEARXNG_BASE_URL`, and `NEXUS_SEARXNG_TOKEN`
   from `config.gleam` and tests.
5. Full offline test coverage (`test/plugin_registry_test.gleam`, updated
   `test/plugin_test.gleam`, `test/config_test.gleam`, registry hydration tests).

### Phase 3 — Settings UI (`PluginsTab`)
1. Thread `plugin_registry` subject into `src/nexus/ui.gleam` and
   `src/nexus/ui/settings.gleam`.
2. Add `PluginsTab` with plugin cards, status badges, tool list, and
   schema-driven `<dialog open>` editor (including secret masking/clear and
   inline validation errors).
3. Refresh Bot dialog tool picker when plugin state changes.
4. Offline UI tests in `test/ui_test.gleam` covering list load, schema form
   rendering, secret keep/clear, enable/disable, error handling, and hostile
   text rendering.

### Phase 4 — Follow-up: MCP server DB config & Settings UI (deferred)
- Move `NEXUS_MCP_SERVERS_JSON` onto the same Postgres + Settings UI pattern
  (`mcp_server` table with encrypted env/auth secrets, `mcp_registry`, **MCP**
  Settings tab) and remove `NEXUS_MCP_SERVERS_JSON`.
- Tracked separately once compiled-in plugin configuration lands.

## Invariant checklist

- **Secret confidentiality**: secret field values are encrypted with AES-256-GCM
  (AAD `"plugin:" <> name`) in `plugin_registry`, stored only as ciphertext in
  Postgres, and never returned in UI metadata, logs, or error strings.
- **Hostile text**: all plugin titles, descriptions, validation errors, and
  tool outputs render as Lustre text nodes — no `innerHTML`.
- **Schema conventions**: singular `plugin` table, unquoted-safe column names,
  `timestamptz` timestamps, sequential migration `0006_plugin_config.sql`,
  regenerated `sql.gleam`.
- **KV-cache hot path**: normal turns remain byte-identical; only explicit
  admin plugin toggles or bot edits alter a thread's active tool list.
- **Offline tests**: `gleam test` remains completely network- and DB-free via
  `store_mock`.
