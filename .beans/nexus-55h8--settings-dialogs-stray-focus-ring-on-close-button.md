---
# nexus-55h8
title: 'Settings dialogs: stray focus ring on close button and no Cancel/Save gap in plugin/MCP footers'
status: completed
type: bug
priority: normal
created_at: 2026-12-07T21:55:02Z
updated_at: 2026-12-07T21:57:58Z
---

Plugin/MCP config dialogs: (1) dialog_js autofocuses the ✕ close button (first focusable) on open, and Pico's button:focus paints its blue --pico-box-shadow ring on it — a blue halo around the close button for every mouse user; (2) the plugin-edit/MCP-add/MCP-edit footers wrap Cancel/Save in an unstyled .form-actions div (no CSS exists for it), so the buttons sit flush with no gap and left-aligned, unlike the bot/provider dialogs which use .settings-pop-actions (flex, .45rem gap, right-aligned).

## Summary of Changes

- `src/nexus/ui/page.gleam`: `#app .settings-pop .close` now silences Pico's focus halo on plain `button:focus` (both the `:focus` variable `--pico-box-shadow` and the property), keeping the ring only under `:focus-visible` so keyboard users retain an indicator. Covers every settings dialog's ✕ (bot, provider, plugin, MCP add/edit) since they share the header; banner dismiss buttons unaffected.
- `src/nexus/ui/settings.gleam`: the plugin-edit, MCP-add, and MCP-edit footers now use the existing `.settings-pop-actions` class (flex, .45rem gap, right-aligned) instead of the unstyled `form-actions` div, matching the bot/provider dialogs.
- `gleam build` + `gleam test`: 1332 passed, no failures.
