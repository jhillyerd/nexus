---
# nexus-e2vf
title: 'Settings UI Phase 2: full-screen inline editors, 2-col grids, and form consistency'
status: completed
type: feature
priority: normal
created_at: 2026-12-18T20:01:40Z
updated_at: 2026-12-18T20:24:10Z
---

Replace cramped 46rem-capped Settings <dialog> modals with a shared full-screen inline editor shell (F1, F5, F16, F11).

- [x] Build shared full-screen settings_editor_shell primitive and CSS (header bar with Back + title + entity pill + discard-confirm strip, optional 7px sub-tabs, sticky bottom action bar with monospace summary + Cancel/Save, autofocus + first-error aria-invalid focus)
- [x] Add 2-column desktop form grids and taller Bot system_prompt textarea (rows=6 / min-height 7rem), normalize 7px radii (#app .models-details-list + sub-tabs)
- [x] Migrate Bots (Add & Edit) onto settings_editor_shell (stop mounting hidden <dialog> per row)
- [x] Migrate Providers (Add & Edit) onto settings_editor_shell (stop mounting hidden <dialog> per row)
- [x] Migrate Plugins (Configure/Edit) onto settings_editor_shell with per-field aria-invalid and footer summary
- [x] Migrate MCP (Add & Edit) onto settings_editor_shell with per-field aria-invalid, 2-col paired fields, and footer summary
- [x] Migrate Users (Add User) onto settings_editor_shell with dirty-discard protection (F11)
- [x] Add Escape keyboard handling for settings editor, preserve dirty-guard on tab switches, audit and remove dead Settings-only dialog_js and modal CSS
- [x] Update tests (test/ui_test.gleam, check e2e/browser.spec.mjs), add offline coverage for new primitives/grids/editors/radii, run gleam format, gleam test, and impeccable detect

## Summary of Changes

- Added shared full-screen inline `settings_editor_shell` primitive in `src/nexus/ui/settings.gleam` and corresponding CSS + `settings_editor_js` in `src/nexus/ui/page.gleam` (Back button, `<h2>` title, optional entity pill, optional `7px`-radius sub-tabs, `.discard-confirm` strip, sticky bottom action bar with monospace summary + Cancel/Save, autofocus on open, first-error `aria-invalid` focus, and `Escape` dirty-guarded close that defers to open comboboxes/`<select>`).
- Added responsive 2-column desktop form grids (`.form-grid-2` and 2-column `.tool-picker-list` at `@media (min-width: 640px)`), raised Bot `system_prompt` to `rows(6)` / `min-height: 7rem`, and normalized `#app .models-details-list` and `#app .editor-tab` radii to `7px` (`F16`).
- Migrated all 5 Settings editors (Bots Add/Edit, Providers Add/Edit, Plugins Configure, MCP Add/Edit, Users Add) onto `settings_editor_shell`, stopped mounting hidden `<dialog>` elements per Bot/Provider row, added per-field `aria-invalid` + `field_error` classification and footer summaries for Plugins, MCP, and Users Add (`F5`, `F11`).
- Audited `dialog_js` and CSS in `src/nexus/ui/page.gleam`, removing Settings-only `<dialog>` branches and dead `.settings-pop`/`.bot-pop`/`.provider-pop` modal styles while preserving non-Settings `<dialog>` overlays (`tool_pop`, `info_pane`).
- Updated existing tests in `test/ui_test.gleam`, `test/web_test.gleam`, and `e2e/browser.spec.mjs`, and added offline tests `settings_phase2_fullscreen_editors_shell_grids_and_validation_test` and `settings_phase2_fullscreen_editor_css_and_js_test`. Verified with `gleam format --check src test`, `gleam test` (1357 passed, 0 failures), and `impeccable detect` (0 anti-patterns).
