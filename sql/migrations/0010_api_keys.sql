-- Scoped API keys (docs/plans/auth.md, Phase 2).
--
-- Singular, unquoted-safe table name (`api_key`), timestamptz timestamps,
-- and FK naming per AGENTS.md. Plaintext keys (`nxk_<8-char-prefix>_<random>`)
-- are shown once at mint; only the SHA-256 hex digest is stored in `token_hash`.

CREATE TABLE api_key (
  id           text PRIMARY KEY,
  account_id   text NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  name         text NOT NULL,
  key_prefix   text NOT NULL,
  token_hash   text NOT NULL UNIQUE,
  role         text NOT NULL CHECK (role IN ('admin', 'member', 'readonly')),
  created_at   timestamptz NOT NULL DEFAULT now(),
  expires_at   timestamptz,
  last_used_at timestamptz
);

CREATE INDEX api_key_account ON api_key (account_id);
