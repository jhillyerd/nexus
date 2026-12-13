---
title: Nexus — DB-backed plugin configuration and Settings UI
status: completed
tags: [computing, self-hosting, local-llm, agents, gleam, beam, plugins, settings, ui]
updated: 2026-12-07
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
definitions in a `PluginDefinition` in `src/nexus/tools/tool_provider.gleam`
(pinned to the leaf module — `plugin.gleam` imports `plugin_example` and
`plugin_searxng`, so placing these types in `plugin.gleam` would create an
import cycle):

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

pub type BuildContext {
  BuildContext(http_fetch_timeout_ms: Int)
}

pub type PluginDefinition {
  PluginDefinition(
    name: String,
    title: String,
    description: String,
    config_schema: List(ConfigField),
    tools: List(ToolDef),
    build: fn(BuildContext, ResolvedConfig) -> Result(Plugin, String),
  )
}
```

- `BuildContext` passes operational boot config (such as `http_fetch_timeout_ms`
  for SearxNG's per-request HTTP timeout, which is distinct from the outer
  `plugin_timeout_ms` adapter deadline) without polluting `config_schema` or
  `ResolvedConfig`.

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
  2. Mints a stable `process.Name(tool_provider.Msg)` once per compiled-in
     plugin.
  3. For each row with `enabled = true`, decrypt-validates its
     `secrets_encrypted` envelope, validates its config against `config_schema`,
     and starts a supervised plugin actor. If decryption, config validation, or
     actor startup fails for a row, log loudly and record that plugin in an
     explicit `Errored(reason)` state (unloaded from the enabled `ProviderTable`)
     rather than bricking boot, so the operator can open Settings to fix or
     clear it. Disabled rows are not decrypted at boot (their secrets can be
     overwritten or cleared in Settings without blocking startup).
- **Live mutations** (`Configure` / `Enable` / `Disable`):
  1. Validate non-secret + merged secret values against `config_schema` and run
     `definition.build(build_ctx, resolved)` to verify the plugin constructs
     cleanly.
  2. Persist to Postgres first (persistence-first).
  3. Reconcile the supervised actor:
     - `enabled = true` (was stopped or errored): start actor under its
       pre-minted `Name`.
     - `enabled = true` (was running): stop old child, start new child under the
       same `Name` with the new config.
     - `enabled = false` (was running): stop child.
     - If actor startup fails after the DB commit, record the plugin in
       `Errored(reason)` (not in the enabled `ProviderTable`) and return an
       error to Settings so the operator sees the failure and can retry,
       reconfigure, or disable it.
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

Remove from `src/nexus/config.gleam`, tests, `docs/configuration.md`,
`docs/nixos.md`, `ARCHITECTURE.md`, `AGENTS.md`, `nix/module.nix`, and e2e
specs (`e2e/browser.spec.mjs`, `e2e/integration.spec.mjs`):
- `NEXUS_PLUGINS`
- `NEXUS_SEARXNG_BASE_URL`
- `NEXUS_SEARXNG_TOKEN`

Upgrade safety: if any of those removed env vars are still set at boot,
`config.load()` fails loudly with a clear error pointing the operator to
configure plugins in Settings → Plugins (one-time re-entry) and remove the
deprecated env vars, so existing installs cannot silently lose `searxng`.

Keep as operational guardrails:
- `NEXUS_PLUGIN_TIMEOUT_MS`
- `NEXUS_PLUGIN_MAX_OUTPUT_CHARS`

## Phases

### Phase 1 — Schema, persistence, and typed plugin definitions
1. Add `FieldKind`, `ConfigField`, `ResolvedConfig`, `BuildContext`, and
   `PluginDefinition` to `src/nexus/tools/tool_provider.gleam` (leaf module to
   avoid import cycles); update `plugin_example` and `plugin_searxng` to
   declare their schemas and builders.
2. Add migration `sql/migrations/0006_plugin_config.sql` (`plugin` table) and
   SQL queries under `src/nexus/store/sql/` (`list_plugins.sql`,
   `upsert_plugin.sql`, `delete_plugin.sql` if needed), regenerate `sql.gleam`
   via `squirrel`, and extend `src/nexus/store.gleam` + `test/store_mock.gleam`.

### Phase 2 — `plugin_registry`, dynamic supervision, and catalog wiring
1. Implement `src/nexus/tools/plugin_registry.gleam` (boot load + enabled-row
   decrypt validation with `Errored(reason)` fallback, schema validation,
   encrypted secret merge/clear, dynamic actor start/restart/stop under
   `plugin_sup`, masked metadata reads, enabled `ProviderTable` projection).
2. Rewire `src/nexus/boot.gleam` so `plugin_sup` + `plugin_registry` start
   after `store`, and update `bot_registry` and `thread_registry` to read
   enabled plugin tools dynamically.
3. Implement disabled-plugin filtering on thread hydration and live-thread
   bundle refresh on plugin toggle; update `AGENTS.md` frozen-toolset invariant.
4. Remove `NEXUS_PLUGINS`, `NEXUS_SEARXNG_BASE_URL`, and `NEXUS_SEARXNG_TOKEN`
   from `config.gleam` (failing boot loudly if still set), tests,
   `docs/configuration.md`, `docs/nixos.md`, `ARCHITECTURE.md`, `AGENTS.md`,
   `nix/module.nix`, and e2e specs (`e2e/browser.spec.mjs`,
   `e2e/integration.spec.mjs`).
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

### Phase 4 — Follow-up: MCP server DB config & Settings UI (shipped)
- Moved `NEXUS_MCP_SERVERS_JSON` onto the same Postgres + Settings UI pattern
  (`sql/migrations/0007_mcp_server.sql`, `mcp_server` table with AES-256-GCM
  encrypted `env_encrypted` using AAD `"mcp_server:" <> name`, `mcp_registry`
  with dynamic `mcp_sup` `factory_supervisor`, **Settings → MCP** tab) and
  removed `NEXUS_MCP_SERVERS_JSON` (failing boot loudly if still set).
- Preserved the stdio child-environment allowlist (#126): explicitly unset
  inherited host variables and pass only the approved base environment plus
  configured per-server entries, with tests in `test/mcp_registry_test.gleam`
  verifying `DATABASE_URL` and `NEXUS_ENCRYPTION_KEY` never leak to spawned
  MCP servers.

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
