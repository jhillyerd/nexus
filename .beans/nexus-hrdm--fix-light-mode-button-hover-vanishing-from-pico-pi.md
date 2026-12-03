---
# nexus-hrdm
title: Fix light-mode button hover vanishing from Pico --pico-color shadowing
status: completed
type: bug
priority: high
tags:
    - ui
created_at: 2026-12-03T18:33:51Z
updated_at: 2026-12-03T18:36:29Z
parent: nexus-y7m6
---

Pico CSS shadows `--pico-color: var(--pico-primary-inverse)` (`#fff`) on every `button` / `[type=button]` element (including `:hover`, `:active`, `:focus`). Because `#app button` reset `color: inherit` without resetting `--pico-color: inherit`, any button hover/focus rule using `color: var(--pico-color)` resolved to white in light mode. In particular, Wave 5's `#context-usage.usage-pill:hover:not(:disabled)` turned text, `currentColor` border, and `currentColor` background all white on hover (vanishing completely), alongside `#filter-clear`, `.ctl`, `.close`, `#archive-undo-dismiss`, `.code-copy`, and `#settings-alert-dismiss`.

## Checklist
- [x] Reset `--pico-color: inherit` on `#app button` in `src/nexus/ui/page.gleam` and document the Pico button custom-property shadowing trap
- [x] Add a CSS regression guard in `test/web_test.gleam`
- [x] Verify `gleam test` across the stack and Chromium computed hover colors in light and dark mode

## Summary of Changes
- Added `--pico-color: inherit;` to `#app button` in `src/nexus/ui/page.gleam` so Pico's button-scoped `--pico-color: var(--pico-primary-inverse)` (`#fff`) no longer clobbers button `:hover`/`:focus` rules referencing `var(--pico-color)` in light mode (fixing `#context-usage.usage-pill`, `#filter-clear`, `.ctl`, `.close`, `#archive-undo-dismiss`, `.code-copy`, and `#settings-alert-dismiss`).
- Pinned `--pico-color: inherit;` inside `#app button` in `test/web_test.gleam` (`m3_wave1_tokens_contrast_and_touch_css_test`).
