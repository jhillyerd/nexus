---
# nexus-twxl
title: Duplicate a bot config from Settings
status: completed
type: feature
created_at: 2026-12-21T20:48:21Z
updated_at: 2026-12-21T21:40:00Z
---

Add a registry-side Clone ask, a POST /bots/<id>/duplicate route, and a Duplicate button on each bot row in Settings, so an existing bot config can be copied without retyping it.

## Summary of Changes

- `bot.gleam`: `params_from_row` — rebuild create-time params from a
  stored row (the clone's copy; template fields ride verbatim).
- `bot_registry.gleam`: `Clone(id, reply)` ask + `clone_bot` client
  helper. Heals the table from the store like `Create`, mints a fresh
  `b<N>` id, rewrites the display name to a collision-free
  `"<name> copy"` / `"copy 2"` / `"copy 3"` (case-insensitive, bounded
  search; the unique index is the backstop), and runs everything
  through the create validation path — a stale toolset fails loudly,
  the inbound gate starts open like any create.
- `web.gleam`: `POST /bots/<id>/duplicate` (admin, no body) → 201 with
  the clone's row; unknown id → 404 via the closed error vocabulary.
- `ui/settings.gleam`: "Duplicate" button on each bot row (between
  Edit and Delete, `settings_control` chrome — Pico-first, no new
  CSS), `BotDuplicateRequested` / `BotDuplicated` msgs,
  `DuplicatingBot(id)` pending op with the standard busy/watchdog/
  Settled machinery, status notice naming the minted clone name, and
  `BotsChanged` on success (also in `stale_reply_signals`).
- Tests: 5 registry clone tests (field-for-field copy, name minting
  past existing copies, case-insensitivity, unknown → Unknown, stale
  toolset → InvalidTools), `duplicate_bot_route_test` for the HTTP
  route, and ui_test pins (button aria-label count, busy render,
  pending-op lifecycle, duplicated notice).
- `docs/api.md`: the new route documented beside the other bot routes.
