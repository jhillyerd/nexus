---
# nexus-1ihi
title: 'UI Wave 1: Design tokens, WCAG AA contrast, type scale, and base controls'
status: todo
type: task
priority: high
tags:
    - ui
    - wave-1
created_at: 2026-12-02T22:14:38Z
updated_at: 2026-12-02T22:23:51Z
parent: nexus-y7m6
---

Lay down the shared visual token, contrast, typography, hover, and touch-target foundation first so every later wave inherits consistent styles without rework.

**Files:** `DESIGN.md`, `src/nexus/ui/page.gleam`
**Suggested Impeccable commands:** `/impeccable colorize`, `/impeccable typeset` (plus refresh `.impeccable/design.json` sidecar if `DESIGN.md` changes)
**Findings covered:** `F4`, `F29`, `F26`, `F28` (dark-mode hardcoded blues), `F8` (base coarse-pointer touch targets)

## Checklist

- [ ] **F4 — Fix WCAG AA contrast in light & dark modes (16 light / 4 dark fails measured):**
  - Promote light primary background/accent (`button#send`, active accents) to `#2563eb` (~5.17:1 with white/on white).
  - Define light and dark CSS custom properties for semantic status colors (AA-safe pine/ochre/crimson in each scheme; dark crimson `#c0392b` currently 3.30:1 on `#13171f`, light pine 3.41:1, light ochre 3.25:1).
  - Replace low `opacity: 0.43–0.62` fading on metadata/timestamps/labels (`.group-label`, `.hint`, `.note`, `.thread-sub`, `time.ts`, `.muted`, `.info-pop .kv .k`) with AA-calibrated `--pico-muted-color` so rendered foreground/background contrast reaches ≥4.5:1.
- [ ] **F28 (partial) — Eliminate hardcoded light `#3b82f6` in dark mode:** Replace hardcoded `#3b82f6` occurrences (`page.gleam:1189, 1197, 1218, 1263, 1284, 1407, 1632, 1638, 1651`) with `var(--pico-primary)`; use `var(--pico-primary-background)` on white-text surfaces such as `.infobtn .n` (`page.gleam:1647`) so dark-mode contrast stays ≥4.5:1.
- [ ] **F29 — Consolidate type-scale sprawl:** Collapse the 10 undocumented literal font sizes flagged by `impeccable detect` (`.66rem`–`1.4rem` across 30 rules in `page.gleam`) into documented `DESIGN.md` steps/tokens.
- [ ] **F26 — Add `:hover` feedback to `#app button` and `button#send`:** Restore visible hover states overridden by `#app button` (`(1,0,1)`) using `#app button:hover:not(:disabled)` and `#app button#send:hover:not(:disabled)`.
- [ ] **F8 (base) — Add `@media (pointer: coarse)` touch-target minimums:** Establish a shared 44px (`2.75rem`) minimum touch-target baseline for interactive buttons/chips on touch devices.
- [ ] **Verify:** Run `gleam test`, check light & dark shadow-DOM contrast ratios (0 WCAG AA failures), and run `impeccable detect --json src/nexus/ui/page.gleam`.
