---
# nexus-3cw0
title: 'Settings Wave 2: Form hardening, pending/status feedback, and offline safety'
status: todo
type: task
priority: high
tags:
    - ui
    - settings
    - wave-2
created_at: 2026-12-04T06:47:05Z
updated_at: 2026-12-04T17:46:21Z
parent: nexus-2znt
blocked_by:
    - nexus-nb9x
---

Harden Settings forms and mutations against stale cancel state, double-submits, silent saves, and offline drops (`F2`, `F5`, `F7`, `F11`).

## Checklist
- [ ] Add generation keys (`edit_provider_gen` / `edit_bot_gen`) bumped on dialog cancel/close/save/tab-switch so Cancel guarantees clean DOM reset (`F2`)
- [ ] Add `pending_op` in-flight state (`disabled`, `aria-busy="true"`, "Saving…" / "Deleting…") and polite `role="status"` confirmation notices on CRUD success (`F5`)
- [ ] Move `#offline-banner-settings` in-flow at top of `.settings-body` with Settings-specific copy, dim controls while offline, and block form submits in `indicator_js` (`F7`)
- [ ] Wire Escape dismiss and focus management for inline `.confirm-delete` and guard `thread_js` `popstate` while in SettingsView (`F11` inline confirm & navigation; distinct from Wave 1 dialog `F11`)
- [ ] Add/update offline UI regression tests (`gleam test`)
