---
# nexus-2e3y
title: Remove unused POST /bots/<id>/duplicate HTTP route
status: completed
type: task
priority: normal
created_at: 2026-12-21T21:36:28Z
updated_at: 2026-12-21T21:41:39Z
---

The JSON route is the only consumer-less surface of the bot-duplicate feature: no e2e spec, script, or CLI calls it (its only caller is duplicate_bot_route_test). The Settings UI duplicates via the direct bot_registry.clone_bot ask, so the route and its test come out; the Clone ask, clone_bot helper, and the UI Duplicate button stay.

## Summary of Changes

- `web.gleam`: removed the `POST /bots/<id>/duplicate` route arm and
  `duplicate_bot_response` — the JSON route had no consumer (its only
  caller was its own test; no e2e spec, script, or CLI touches it).
- `test/web_routes_test.gleam`: dropped `duplicate_bot_route_test`.
- `docs/api.md`: removed the route's entry.
- Deliberately KEPT: the `Clone` ask, `clone_bot` helper, and the
  Settings "Duplicate" button (ui/settings.gleam) — the UI duplicates
  via the direct registry ask, never HTTP, so the user-facing feature
  is untouched.
