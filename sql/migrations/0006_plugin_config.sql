-- DB-backed configuration for compiled-in plugins
-- (docs/plans/plugin-config.md, Phase 1).
--
-- Row absence = disabled with schema defaults. Secrets are packed as a JSON
-- object and encrypted in one AES-256-GCM envelope (AAD = "plugin:" || name)
-- by plugin_registry; `secrets_encrypted` is NULL when no secrets are set.

CREATE TABLE plugin (
  name               text PRIMARY KEY,
  enabled            boolean NOT NULL DEFAULT false,
  settings_json      text NOT NULL DEFAULT '{}',
  secrets_encrypted  bytea,
  key_version        int NOT NULL DEFAULT 1,
  created_at         timestamptz NOT NULL DEFAULT now(),
  updated_at         timestamptz NOT NULL DEFAULT now()
);
