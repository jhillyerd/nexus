-- User accounts and browser cookie sessions (docs/plans/auth.md, Phase 1).
--
-- Singular, unquoted-safe table names (`account`, `account_session`),
-- timestamptz timestamps, and FK naming per AGENTS.md.
-- Threads and bots remain shared; accounts govern who can do what by role.

CREATE TABLE account (
  id             text PRIMARY KEY,
  username       text NOT NULL,
  password_hash  text NOT NULL,
  role           text NOT NULL CHECK (role IN ('admin', 'member', 'readonly')),
  disabled_at    timestamptz,
  created_at     timestamptz NOT NULL DEFAULT now(),
  updated_at     timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX account_username_lower ON account (lower(username));

CREATE TABLE account_session (
  id             text PRIMARY KEY,
  account_id     text NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  token_hash     text NOT NULL UNIQUE,
  created_at     timestamptz NOT NULL DEFAULT now(),
  expires_at     timestamptz NOT NULL,
  last_seen_at   timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX account_session_account ON account_session (account_id);
CREATE INDEX account_session_expires ON account_session (expires_at);
