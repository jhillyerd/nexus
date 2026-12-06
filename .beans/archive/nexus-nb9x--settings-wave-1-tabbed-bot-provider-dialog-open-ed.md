---
# nexus-nb9x
title: 'Settings Wave 1: Tabbed Bot & Provider <dialog open> editors'
status: completed
type: task
priority: high
tags:
    - ui
    - settings
    - wave-1
created_at: 2026-12-04T06:47:05Z
updated_at: 2026-12-04T07:04:51Z
parent: nexus-2znt
---

Move Add/Edit Bot and Add/Edit Provider out of inline nested cards into the shell's `<dialog open>` pattern, fixing `F1`, `F6`, `F23` (nested cards), and dialog `F11` (Escape/focus via `dialog_js`).

## Checklist
- [x] Move Add Bot and Edit Bot forms into a tabbed `<dialog open>` (`General` · `Tools` · `Workspace`) with sticky header, ARIA `tablist`/`tab`/`tabpanel`, scrollable body (all panels mounted inside one `<form>` via `attr.hidden`), and sticky Save/Cancel footer with live config summary
- [x] Auto-switch the Bot dialog to the tab containing the offending field when validation fails
- [x] Move Add Provider and Edit Provider forms into the same `<dialog open>` pattern (sticky header + sticky Save/Cancel footer), eliminating nested box-in-a-box edit cards (`F23`)
- [x] Disable `#add-bot` when 0 providers exist (`title="Add a provider first"`) and add a "Go to Providers" CTA button in the Bots empty state (`F1`)
- [x] Fix Workspace `<fieldset>` spacing (`<legend>Workspace</legend>`, hairline border, `.45rem` flex gap), conditionally show `Allowed domains` only when `Workspace network` is `Proxy`, and show an Ochre warning notice when `Host` is selected (`F6`)
- [x] Style dialog tabs, sticky header/footer, and Signal Blue primary Save button in `page.gleam` (Pico-first, light + dark, mobile 390px)
- [x] Update unit/UI tests (`gleam test`) and verify rendered desktop & mobile light/dark screenshots

## Summary of Changes

- Moved Add Bot and Edit Bot forms in `src/nexus/ui/settings.gleam` into a tabbed `<dialog open>` (`General` · `Tools` · `Workspace`) with sticky header, horizontal ARIA `tablist`/`tab`/`tabpanel`, independently scrollable body (keeping inactive panels mounted inside `<form>` under `hidden` so Lustre form submission reads all tabs at once), and sticky Cancel/Save footer with a live monospace summary (`provider · tools · workspace`).
- Auto-switched `bot_dialog_tab` to the tab holding `bot_invalid_field` on validation errors (marking the tab with `has-error` / `!`).
- Moved Add Provider and Edit Provider forms into the same `<dialog open>` pattern (`settings-pop provider-pop`), eliminating nested card-in-card borders (`F23`) and off-screen Add Bot placement (`F1`).
- Disabled `#add-bot` when 0 providers exist (`title="Add a provider first"`) and added a `#go-to-providers` CTA button in the Bots empty state (`F1`).
- Fixed the Workspace `<fieldset>` with `<legend>Workspace</legend>`, hairline border, and `.6rem` flex spacing, hid `Allowed domains` under `Offline`/`Host` while keeping the textarea mounted for `FormData`, and added an Ochre warning note for `Host` networking (`F6`).
- Extended `dialog_js()` in `src/nexus/ui/page.gleam` to support `[data-dialog-autofocus]`, guard `Escape` when a `.combo-list.open` dropdown is open, and handle `ArrowLeft`/`ArrowRight`/`Home`/`End` on dialog `[role="tablist"]` tabs; styled `.settings-pop`, tabs, and Signal Blue primary submit buttons across light/dark desktop and 390px mobile.
- Added Wave 1 regression tests in `test/ui_test.gleam` (`1279 passed, no failures`) and verified rendered desktop & mobile light/dark screenshots plus live Playwright keyboard/focus checks.
