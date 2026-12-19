---
# nexus-rh9e
title: 'Settings UI polish: mobile nav discoverability, loading badges, editor shortcuts, focus/touch targets, live plugin footer, and copy cleanup'
status: completed
type: task
priority: normal
created_at: 2026-12-19T18:04:25Z
updated_at: 2026-12-19T18:25:23Z
---

Implement the remaining 6 P2/P3 polish items (F7, F8, F11, F12, F13, F14) and 3 minor observations from the Settings UI re-critique.

- [x] F7: Mobile .settings-nav discoverability below 900px (prevent silent clipping of Users/Account)
- [x] F8: Omit 0 count badges in settings_nav while Loading or LoadFailed with empty list
- [x] F11: Editor keyboard save shortcut (Mod+Enter and Mod+S with preventDefault) in settings_editor_js
- [x] F12: Settings <details> 44px touch targets on coarse pointers and 2px :focus-visible outlines on summary/a
- [x] F13: Live Plugin editor footer summary synced with Enable switch draft state
- [x] F14 + minor observations: plain-language Provider delete refusal, MCP subtitle match, harmonized 10-char password copy, required mark on Account API key Name, remove misleading aria-expanded="false" on section-header Add buttons
- [x] Tests, gleam format, gleam test, and impeccable detect verification

## Summary of Changes

- **F7 (`src/nexus/ui/page.gleam`):** Changed mobile `@media (max-width: 900px)` `.settings-nav` from hidden-scrollbar horizontal scroll to `flex-wrap: wrap` with `#app .settings-tab { flex: 1 0 auto; }` so `Users` and `Account` are always visible on 390px viewports.
- **F8 (`src/nexus/ui/settings.gleam`):** Added `nav_count(seen, items)` and updated `settings_nav` to accept `Option(Int)` counts, omitting count pills while `Loading`/`Retrying`/`LoadFailed` with an empty list while still showing `0` once `Loaded` and preserving counts for stale non-empty lists.
- **F11 (`src/nexus/ui/page.gleam`):** Added `Mod+Enter` and `Mod+S` (always calling `preventDefault()` on `Mod+S`) handling in `settings_editor_js` to submit `form.settings-editor-form` via `requestSubmit` when its footer submit button is enabled.
- **F12 (`src/nexus/ui/page.gleam`):** Added `#app .settings-page summary` to `@media (pointer: coarse)` (`min-height: max(44px, 2.75rem); padding-block: .45rem;`) and `#app .settings-page summary:focus-visible, #app .settings-page a:focus-visible` with the 2px `--pico-primary` outline.
- **F13 (`src/nexus/ui/settings.gleam`):** Added `plugin_edit_enabled_draft: Option(Bool)` and `PluginEditEnabledToggled(Bool)` so toggling the Enable switch in `plugin_edit_editor` updates the sticky footer summary live, marks the editor dirty, and resets cleanly on cancel/save.
- **F14 & minor observations (`src/nexus/ui/settings.gleam`):** Replaced "Re-aim"/"re-aim" in Provider delete refusal copy with plain-language "Switch ... to another provider", updated `mcp_section` subtitle to "Enabled servers can be attached to bots in Settings → Bots → Tools.", harmonized inline Reset Password placeholder to "New password (at least 10 characters)", added `required_mark()` to Account API key Name label, and removed constant `aria-expanded="false"` from the 4 section-header Add buttons.
- **Verification (`test/ui_test.gleam`):** Updated 4 affected tests and added `settings_recritique_p2_p3_polish_test`; verified `gleam format --check src test`, `gleam test` (1360 passed, 0 failures), and `impeccable detect` (0 anti-patterns).
