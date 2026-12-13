---
# nexus-9uih
title: 'Auth P2: scoped API keys (schema, bearer auth, and Settings UI)'
status: completed
type: task
priority: normal
created_at: 2026-12-12T21:16:24Z
updated_at: 2026-12-13T00:42:07Z
parent: nexus-ezjn
blocked_by:
    - nexus-v4an
---

Implement Phase 2 scoped API keys from docs/plans/auth.md (§2):

- [x] Add migration sql/migrations/0010_api_keys.sql (api_key table with account_id FK, name, key_prefix, unique token_hash, role, expires_at, last_used_at)
- [x] Add SQL queries + squirrel regeneration + store/store_mock callbacks for api_key CRUD and token lookup
- [x] Mint nxk_<prefix>_<random> tokens (plaintext returned once, SHA-256 stored) and enforce role ceiling (effective role = min(key.role, account.role); reject disabled accounts and expired keys)
- [x] Resolve Authorization: Bearer nxk_... in src/nexus/web.gleam into Principal(..., ApiKey(id)) flowing through the Phase 1 role matrix
- [x] Add API Keys management section in Settings → Account (and admin view/revoke in Settings → Users)
- [x] Evaluate retiring or documenting NEXUS_UI_TOKEN once e2e and NixOS VM tests have migrated
- [x] Add unit and route tests for scoped API keys (admin, member, readonly, demotion clamping, expiry, revocation)

## Summary of Changes

- Added migration `sql/migrations/0010_api_keys.sql` (`api_key` table + `api_key_account` index) and 7 SQL queries (`insert_api_key`, `list_api_keys_for_account`, `list_all_api_keys`, `get_api_key_by_token_hash`, `touch_api_key`, `delete_api_key`, `delete_api_key_for_account`) with `squirrel` codegen.
- Added `ApiKey(key_id)` to `auth.AuthMethod`, `ApiKeyRecord` / `ResolvedApiKey`, `mint_api_key` (`nxk_<8-char-prefix>_<random>`, SHA-256 stored), `clamp_role`, `role_allowed_for`, `mintable_roles`, `valid_api_key_name`, `api_key_live`, and `resolve_api_key_principal` in `src/nexus/auth.gleam`.
- Wired `api_key` callbacks across `src/nexus/store.gleam`, `src/nexus/store/persist.gleam`, `test/store_mock.gleam`, and the differential `api_keys` case in `src/nexus/store/contract.gleam`.
- Updated `authenticate_request` in `src/nexus/web.gleam` to resolve `Authorization: Bearer nxk_...` through the Phase 1 role matrix with role clamping, disabled-account/expiry rejection, throttled `last_used_at` touch, and no cookie fallback on invalid Bearer tokens.
- Added Settings → Account API Keys UI (mint with role ceiling + optional expiry, copy-once banner, list, two-step revoke) and Settings → Users per-account API keys view + admin revoke in `src/nexus/ui/settings.gleam`, `src/nexus/ui.gleam`, and `src/nexus/ui/page.gleam`.
- Documented `NEXUS_UI_TOKEN` as an optional admin automation escape hatch alongside cookie sessions and scoped `nxk_...` API keys in `README.md`, `docs/configuration.md`, `docs/api.md`, and `docs/plans/auth.md`.
- Verified with `gleam test` (1361 passed), live Postgres `nexus/store/verify` (12 passed), `squirrel check`, and `gleam format --check src test`.
