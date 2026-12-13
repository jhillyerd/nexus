---
# nexus-cum2
title: 'Auth P1a: account & session persistence and auth crypto module'
status: completed
type: task
priority: high
created_at: 2026-12-12T21:16:09Z
updated_at: 2026-12-12T21:54:42Z
parent: nexus-ezjn
---

Implement Phase 1 persistence and core auth primitives from docs/plans/auth.md (§1.1–1.2, §1.6):

- [x] Add migration sql/migrations/0009_auth_accounts.sql (account + account_session tables, case-insensitive unique username index, timestamptz columns)
- [x] Add SQL queries under src/nexus/store/sql/ (atomic insert_initial_admin, account CRUD, last-active-admin guard, session insert/lookup/touch/delete/prune) and regenerate with squirrel
- [x] Extend src/nexus/store.gleam and test/store_mock.gleam with Account and AccountSession callbacks
- [x] Add src/nexus/auth.gleam and PBKDF2-SHA256 FFI helper in nexus_crypto_ffi.erl (password hashing/verification, 32-byte session tokens + SHA-256 hashing, Role/AuthMethod/Principal types, username/password validation, permission helpers)
- [x] Add offline unit tests in test/auth_test.gleam

## Summary of Changes

- Added `sql/migrations/0009_auth_accounts.sql` defining singular `account` and `account_session` tables with `timestamptz` columns and case-insensitive unique username index.
- Added 19 SQL queries under `src/nexus/store/sql/` (including advisory-locked atomic `insert_initial_admin`, last-active-admin guards on role/disable/delete, and session CRUD/pruning) and regenerated `src/nexus/store/sql.gleam` with squirrel.
- Extended `src/nexus/store.gleam`, `src/nexus/store/persist.gleam`, and `test/store_mock.gleam` with `Account` and `AccountSession` persistence callbacks.
- Added `src/nexus/auth.gleam` and `pbkdf2_hmac_sha256/4` in `src/nexus_crypto_ffi.erl` (PBKDF2-HMAC-SHA256 password hashing/verification, session token minting/hashing, `Role`/`AuthMethod`/`Principal` types, validation, permission helpers, `next` path sanitization, and `Origin` validation).
- Added offline unit tests in `test/auth_test.gleam` (1349 total tests passing, `squirrel check` clean).
