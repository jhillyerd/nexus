---
# nexus-c7ln
title: 'UI Wave 6: Disconnect/error recovery, in-flight loading states, shortcuts, and re-critique'
status: todo
type: task
priority: normal
tags:
    - ui
    - wave-6
created_at: 2026-12-02T22:14:38Z
updated_at: 2026-12-03T00:07:13Z
parent: nexus-y7m6
blocked_by:
    - nexus-yv21
---

Complete cross-cutting resilience (offline/error banners, in-flight states, global operator shortcuts), run a final polish pass, and re-run `/impeccable critique` to verify score improvement and close the backlog.

**Files:** `src/nexus/ui.gleam`, `src/nexus/ui/page.gleam`, `src/nexus/ui/settings.gleam`
**Suggested Impeccable commands:** `/impeccable harden`, `/impeccable polish`, `/impeccable critique`
**Findings covered:** `F11`, `F12`, `F13`, `F20` (prefill/create/stop), `F19`

## Checklist

- [ ] **F11 — Surface prominent WebSocket disconnect/reconnect banner:** Have `indicator_js` toggle `data-offline="true"` on `#app` on `lustre:close` (cleared on `lustre:connect`) to display a high-contrast banner above `#composer` (`"Disconnected from nexus — reconnecting…"` + Reload link) and visually indicate sends are paused.
- [ ] **F12 — Upgrade `TurnFailed` & operational errors into actionable alerts:** Style `.note.err` as a clear bordered alert (`role="alert"`) that states when partial output was rolled back, adds an `"Open Settings"` button on provider/bot errors, and offers a clean retry affordance where applicable.
- [ ] **F13 — Surface Settings mutation errors inside `SettingsView`:** Render `ui_settings.OpFailed` inside a visible alert banner in `SettingsView` (or at `#app` shell level) instead of writing into the hidden chat `#log`.
- [ ] **F20 (turn lifecycle) — Fill missing in-flight loading states:** Show `"Waiting for model…"` during prefill (`streaming && loop == None && bubble == None && thinking == None`), switch `#send` to `"Starting…"` during `create_pending`, and show `"Stopping…"` while awaiting worker cancellation.
- [ ] **F19 — Add global operator keyboard shortcuts + compact legend:** Add a minimal static `shortcuts_js()` helper (`/` or `Mod+K` to focus `#tag-filter`, `Escape` to close dialogs, dismiss the mobile sidebar drawer (restoring focus to `#drawer-toggle`), or stop streaming when appropriate, non-input shortcuts for New/Info) with a discoverable shortcut legend.
- [ ] **Final Verification & Re-Critique:** Run `gleam test`, Playwright `e2e/` suite, visual checks (desktop + 390px mobile, light + dark), and re-run `/impeccable critique` on `src/nexus/ui.gleam` to record trend improvement and close the baseline snapshot.
