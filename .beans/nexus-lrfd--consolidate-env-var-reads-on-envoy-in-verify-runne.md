---
# nexus-lrfd
title: Consolidate env-var reads on envoy in verify runners and dev_seed
status: completed
type: task
priority: normal
created_at: 2026-12-10T18:25:31Z
updated_at: 2026-12-10T18:26:38Z
---

store/verify, dev_seed, and workspace/verify read env vars through bespoke FFI externals (nexus_store_ffi:database_url, nexus_env_verify_ffi get_env/put_env/unset_env) while the rest of the codebase uses envoy. Switch the Gleam callers to envoy (semantics byte-identical: same os:getenv/putenv/unsetenv calls) and drop the now-dead FFI functions.

## Summary of Changes
- `src/nexus/store/verify.gleam`: `DATABASE_URL` now read via `envoy.get`; `database_url` external removed
- `src/nexus/dev_seed.gleam`: same swap (already imported envoy for its other vars)
- `src/nexus/workspace/verify.gleam`: `get_env`/`put_env`/`unset_env` externals replaced with `envoy.get`/`set`/`unset`; keeps FFI only for `listen_loopback`/`close_socket`/`with_cleanup` and `nexus_env_ffi.resolve`
- `src/nexus_store_ffi.erl`: `database_url/0` removed (no callers left)
- `src/nexus_env_verify_ffi.erl`: header comment updated; env trio remains, used only by `test/env_test.gleam` and `test/mcp_test.gleam`
- `gleam check` passes; offline suite untouched (verify runners are explicit live runners, not `gleam test` targets)
- OCR review (1 low finding, applied): nexus_env_verify_ffi header now also credits `test/mcp_test.gleam` for the env accessors and lists `close_socket` among the helpers shared with the probe runner
