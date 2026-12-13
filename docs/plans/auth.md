---
title: Nexus — User Accounts, Session Auth, Roles, and Scoped API Keys
status: completed
tags: [computing, self-hosting, auth, gleam, beam, security, ui]
updated: 2026-12-13
---

# Authentication: User Accounts, Roles, and Scoped API Keys (#184)

**Thesis.** Nexus currently gates its UI and HTTP API behind a single static
`NEXUS_UI_TOKEN` passed as `Authorization: Bearer` or `?token=` in the URL
(`src/nexus/web.gleam`). Because `<link>`, `<script>`, and WebSocket upgrades
cannot set custom headers, `src/nexus/ui/page.gleam` echoes the token into
every asset and `/ws` URL. That is unfriendly for humans (no login form, no
password-manager ergonomics, secrets in browser history/bookmarks) and offers
no separation between administrative settings and day-to-day chat use.

This plan replaces browser token auth with **Postgres-backed user accounts,
cookie sessions, and first-run `/setup`** (no CLI password hashing required),
with **shared threads and bots** and **role-based access control** (`admin`,
`member`, `readonly`). Work is split into two phases:

- **Phase 1 — Accounts, Sessions, Roles, and Settings UI:** browser `/setup`,
  `/login`, `/logout`, `HttpOnly` session cookies, removal of `?token=` from
  browser routes and `page.gleam`, role enforcement across HTTP and Lustre UI,
  and Account/Users panels in Settings.
- **Phase 2 — Scoped API Keys:** Postgres-backed `api_key` table with per-key
  roles (`admin`, `member`, `readonly`), Settings UI to mint/revoke keys, and
  optional retirement of `NEXUS_UI_TOKEN`.

---

## Decisions

1. **Always require setup (no dual auth-off/auth-on mode).** On a fresh
   database with zero `account` rows, browser routes redirect to `/setup` to
   create the first `admin` account. Once an account exists, `/setup` is
   permanently closed. (Offline unit tests construct `auth.Principal` directly
   or stub the `store.Store` seam — no runtime "auth disabled" branch in
   production.)
2. **Threads and bots remain shared.** Accounts govern *who can do what* (by
   role), not per-user thread or bot isolation.
3. **Three roles: `admin`, `member`, `readonly`.**
   - `admin`: full access, including global Settings (Providers, Bots, Plugins,
     MCP, Users) and all thread/node operations.
   - `member`: create, view, send, stop, archive, unarchive, delete, and
     compact threads; view bots/models needed for thread creation; pair and
     manage TUI nodes; manage their own password (and in Phase 2, their own
     API keys capped at `member`/`readonly`). No write access to Providers,
     Bots, Plugins, MCP, or other Users.
   - `readonly`: view threads, messages, and `GET` read endpoints (including
     `/threads/<id>/state`); no mutations, sends, node pairing, or Settings
     writes. Primarily intended for Phase 2 API keys, and supported uniformly
     on accounts via the same role gate.
4. **Member node pairing allowed.** `member` (and `admin`) can pair, list, and
   revoke TUI nodes on threads (`POST /nodes`, `GET /nodes`, `DELETE /nodes/<id>`,
   and the info-pane Environments pairing flow). `readonly` cannot.
5. **`NEXUS_UI_TOKEN` transition.** During Phase 1 (before `api_key` exists),
   `NEXUS_UI_TOKEN` remains supported **only** as an optional `admin`
   `Authorization: Bearer` credential on HTTP API routes so existing scripting
   clients, `e2e/integration.spec.mjs`, `e2e/node.spec.mjs`, and
   `nix/test.nix` keep working without a flag day. `?token=` query-string auth
   is removed from browser routes and `page.gleam`. Phase 2 introduces
   Postgres-backed `api_key` bearer tokens and decides whether to remove or
   keep `NEXUS_UI_TOKEN` for automation bootstrap.

---

## Phase 1: Accounts, Sessions, Roles, and Settings UI

### 1.1 Schema (`sql/migrations/0009_auth_accounts.sql`)

Singular, unquoted-safe table names (`user` is a reserved Postgres keyword, so
use `account` and `account_session`), `timestamptz` timestamps, and FK naming
per `AGENTS.md`:

```sql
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
```

Notes:
- **Username normalization:** trimmed, length-bounded (e.g. `1..64` chars,
  printable non-whitespace ASCII or `[a-zA-Z0-9._-]`), unique case-insensitively
  via `account_username_lower`.
- **Single-admin bootstrap race guard:** `insert_initial_admin.sql` inserts
  only when `NOT EXISTS (SELECT 1 FROM account)` (or inside a serializable /
  advisory-locked transaction) and returns the created row only if inserted —
  so two simultaneous `POST /setup` requests cannot both succeed.
- **Session expiry & sweep:** default session TTL 30 days (configurable via
  `NEXUS_SESSION_TTL_DAYS`, sliding `last_seen_at` touch throttled to avoid
  per-request writes). Expired sessions are rejected on lookup and periodically
  swept (or pruned on boot / login).
- **Last-admin protection:** `account` updates/disables/deletes refuse to
  demote, disable, or delete the last active `admin` account.

### 1.2 Password hashing & session tokens (`src/nexus/auth.gleam`)

- **Passwords:** Erlang OTP `:crypto.pbkdf2_hmac(:sha256, password, salt, 600_000, 32)`
  via a tiny FFI helper in `nexus_crypto_ffi.erl`. Stored as:
  `pbkdf2-sha256$600000$<base64-salt>$<base64-dk>`.
  - Self-describing format allows future iteration bumps or Argon2 migration
    without breaking existing hashes.
  - Verification parses the stored parameters, derives the digest, and compares
    in constant time with `gleam/crypto.secure_compare`.
  - Minimum password length enforced (e.g. `>= 10` characters; max `1024` bytes
    to bound hashing CPU).
- **Session tokens:** 32 random bytes (`strong_rand_bytes(32)`), URL-safe
  base64 on the cookie wire; only `SHA-256(token)` hex is stored in
  `account_session.token_hash` (matching `nexus/node.gleam`).
- **Principal type:**
  ```gleam
  pub type Role {
    Admin
    Member
    ReadOnly
  }

  pub type AuthMethod {
    SessionCookie(session_id: String)
    StaticToken
    // Phase 2: ApiKey(key_id: String)
  }

  pub type Principal {
    Principal(
      account_id: Option(String),
      username: String,
      role: Role,
      method: AuthMethod,
    )
  }
  ```

### 1.3 Auth HTTP routes & cookie security (`src/nexus/web.gleam`)

New public routes (unauthenticated, Pico-styled server-rendered HTML using the
vendored `/css/pico.min.css` — note `/css/pico.min.css` becomes public so
`/setup` and `/login` render with the same offline styling):

- `GET /setup` — if any account exists, `303` redirect to `/login`; otherwise
  renders the initial admin creation form (`username`, `password`,
  `confirm_password`).
- `POST /setup` — validates input, hashes password, atomically inserts the
  first `admin` account, creates an `account_session`, sets the session
  cookie, and `303` redirects to `/`. If an account already exists, `303`
  redirects to `/login` (mirroring `GET /setup`), so both methods behave
  identically once setup is closed.
- `GET /login` — if zero accounts exist, `303` redirect to `/setup`; if already
  authenticated, `303` redirect to `/`; otherwise renders login form with
  optional `next` path (strictly validated as a same-origin relative path
  starting with `/` and not `//`).
- `POST /login` — rate-limited per client IP + username (simple in-memory
  sliding-window/token-bucket actor or ETS counter; e.g. 10 attempts / 15 min
  with 429 response). Verifies username + password (constant-time dummy hash on
  unknown user to avoid timing enumeration), rejects disabled accounts with the
  same generic error, creates `account_session`, sets cookie, `303` redirects
  to `next` (or `/`).
- `POST /logout` — deletes the current `account_session` row (if cookie
  present), expires the cookie, and `303` redirects to `/login`.

Cookie attributes:
- Name: `nexus_session` (or `__Host-nexus_session` when `Secure` is enabled)
- `HttpOnly`, `SameSite=Lax`, `Path=/`, `Max-Age=<ttl>`
- `Secure`: enabled when `NEXUS_SECURE_COOKIES=true` or when `X-Forwarded-Proto: https`
  is present (configurable so `http://127.0.0.1:8080` local dev works cleanly
  while HTTPS deployments are always `Secure`).

### 1.4 Route & WebSocket authorization matrix

Unauthenticated behavior:
- **Browser HTML routes** (`GET /`, `GET /threads/<id>`): `303` redirect to
  `/setup` (when zero accounts exist) or `/login?next=<encoded_path>`.
- **JSON API & WebSocket routes** (`/threads`, `/providers`, `/bots`, `/nodes`,
  `/ws`, `/lustre/runtime.mjs`): `401 Unauthorized` JSON.
- **Public routes:** `GET /healthz`, `GET /css/pico.min.css`, `GET|POST /setup`,
  `GET|POST /login`, `POST /logout`, `POST /nodes/pair` (pairing-code auth),
  `GET /node/ws` (node-token auth).

Role matrix across authenticated routes:

| Surface | `readonly` | `member` | `admin` |
| --- | :---: | :---: | :---: |
| `GET /`, `GET /threads/<id>`, `GET /ws`, `GET /lustre/runtime.mjs` | Yes | Yes | Yes |
| `GET /threads`, `GET /threads/<id>/state`, `GET /bots`, `GET /providers`, `GET /providers/<id>/models` | Yes | Yes | Yes |
| `POST /threads`, `PATCH /threads/<id>`, `DELETE /threads/<id>`, `POST /threads/<id>/send`, `POST /threads/<id>/stop` | No (403) | Yes | Yes |
| `GET /nodes`, `POST /nodes`, `DELETE /nodes/<id>` | No (403) | Yes | Yes |
| `POST|PATCH|DELETE /providers`, `POST|PATCH|DELETE /bots` | No (403) | No (403) | Yes |
| Settings → Account (own password, sign out) | Yes | Yes | Yes |
| Settings → Providers, Bots, Plugins, MCP, Users | No | No | Yes |

WebSocket & CSRF hardening:
- **`Origin` check on `GET /ws`:** when authenticated via session cookie,
  require the `Origin` header to match the request's `Host` (or configured
  public origin from `NEXUS_PUBLIC_URL`), rejecting cross-origin WebSocket
  upgrades with `403`.
- **CSRF on form/API mutations:** `SameSite=Lax` protects standard cross-site
  `POST`s; for cookie-authenticated `POST`/`PATCH`/`DELETE` routes, also check
  `Origin` (when present) matches `Host` / `NEXUS_PUBLIC_URL`.
- **No `?token=` in `page.gleam`:** `page.html()` no longer takes a token;
  `/ws`, `/lustre/runtime.mjs`, and `/css/pico.min.css` use clean URLs.

### 1.5 Per-connection Lustre UI & Settings (`src/nexus/ui/`)

- `ui_runtime.websocket` receives the authenticated `auth.Principal` from
  `web.gleam` and passes it in `ui.Flags.principal`.
- **Role-aware UI (`src/nexus/ui.gleam`):**
  - `readonly`: composer is hidden/disabled, thread mutations (rename, pin,
    archive, delete, compact, stop, node pairing) are hidden and rejected in
    `update` if somehow dispatched.
  - `member`: full chat + thread management + Environments/node pairing;
    Settings only shows the **Account** tab (not Providers, Bots, Plugins, MCP,
    or Users), and admin-only `SettingsMsg` handlers check `role == Admin` as
    defense in depth.
  - `admin`: full UI + all Settings tabs, including **Users**.
- **Settings → Account** (all roles):
  - Shows current username and role.
  - Change password form (requires current password + new password + confirm;
    invalidates other sessions for the account while keeping the current one).
  - "Sign out" button (triggers form `POST /logout`) and "Sign out other
    sessions".
- **Settings → Users** (`admin` only):
  - List accounts (username, role, status, created/last-seen).
  - Create account (username, role, initial password).
  - Edit role, disable/enable account (disabling immediately deletes all active
    `account_session` rows for that account), reset password (also revokes
    existing sessions), delete account.
  - Enforces last-active-admin invariant with clear inline error feedback.
- **Session revocation while connected:** on password reset or account disable,
  either close active `/ws` sessions for that account (optional session
  registry / pubsub broadcast) or revalidate on reconnect; closing live sockets
  on disable/revoke is small and clean on BEAM.

### 1.6 Store seam & testing

- Add `Account`, `AccountSession`, and store callbacks to
  `src/nexus/store.gleam` and `test/store_mock.gleam` so `gleam test` stays
  100% offline.
- Add unit tests:
  - `test/auth_test.gleam` (PBKDF2 hash/verify, password policy, username
    validation, session token hashing, role permission checks, `next` URL
    sanitization, `Origin` check, rate limiter).
  - `test/web_routes_test.gleam` (redirect to `/setup` when empty, atomic
    `/setup` race, `/login` + cookie flow, `401` vs `303`, `403` role matrix
    for `admin` / `member` / `readonly`, `Origin` rejection on `/ws`).
  - `test/ui_test.gleam` (role gating in `ui.update` and `ui.view`, Account
    and Users Settings flows).
- Update `e2e/browser.spec.mjs` to exercise `/setup` → session cookie → chat →
  `/logout` → `/login` (removing `?token=` from browser URLs).

---

## Phase 2: Scoped API Keys

Once Phase 1 is shipped and stable:

### 2.1 Schema (`sql/migrations/0010_api_keys.sql`)

```sql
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
```

### 2.2 Behavior
- **Mint-once secret:** format `nxk_<8-char-prefix>_<random>` (32 bytes of
  entropy), plaintext shown once at creation, only `SHA-256` stored in
  `token_hash`.
- **Role ceiling:** an account can only mint keys with `role <= account.role`
  (e.g., an `admin` can mint `admin`, `member`, or `readonly` keys; a `member`
  can mint `member` or `readonly` keys; a `readonly` account can mint
  `readonly` keys). If an account is demoted or disabled, effective key
  authority is clamped (`min(key.role, account.role)`) and disabled accounts'
  keys are rejected.
- **Auth lookup:** `Authorization: Bearer nxk_...` resolves through `api_key`
  (checking expiry and owning account's `disabled_at`), producing a
  `Principal(..., method: ApiKey(id))` that flows through the exact same Phase 1
  role matrix.
- **Settings UI:** Settings → Account gains an "API Keys" section (list by
  name/prefix/role/last-used, create with role + optional expiry, copy-once
  modal/banner, revoke). Admins can also view/revoke any account's keys from
  Settings → Users.
- **`NEXUS_UI_TOKEN` disposition:** kept strictly as an optional `admin`
  `Authorization: Bearer` automation escape hatch (used by `e2e/` and
  `nix/test.nix`), while browser auth uses cookie sessions and programmatic
  access uses scoped `nxk_...` API keys. Documented in `README.md`,
  `docs/configuration.md`, and `docs/api.md`.
