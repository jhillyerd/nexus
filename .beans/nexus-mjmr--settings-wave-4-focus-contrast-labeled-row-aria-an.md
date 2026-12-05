---
# nexus-mjmr
title: 'Settings Wave 4: Focus contrast, labeled row ARIA, and touch/target floor'
status: in-progress
type: task
priority: high
tags:
    - ui
    - settings
    - wave-4
created_at: 2026-12-04T06:47:05Z
updated_at: 2026-12-05T04:13:48Z
parent: nexus-2znt
blocked_by:
    - nexus-67q9
---

Close WCAG AA/2.2 accessibility gaps uncovered by the Settings critique and Shadow-DOM audit (`F4`, `F13`, `F18`, `F21`, `F25`, `F27`).

## Checklist
- [ ] Replace low-contrast button focus shadows (`1.67:1` light / `2.17:1` dark) with `2px solid var(--pico-primary)` `:focus-visible` outlines (≥3:1 per WCAG 1.4.11; target ≥4.5:1) and fix dark `--pico-primary-border` to `#60a5fa` (`F25`)
- [ ] Switch all Bot and Provider card buttons to `control_labeled` / `danger_control_labeled` and add entity-qualified `aria-label`s to `Test`, `Delete forever`, and `Keep` (`F4`)
- [ ] Add combobox/listbox/option ARIA + `:focus-visible` row highlight, `role="status"`/`aria-live="polite"` on `.models-status`/`.confirm-delete`, and `aria-describedby` linking invalid inputs to `field_error` IDs (`F13`)
- [ ] Upgrade `#settings-nav` to ARIA `tablist`/`tab`/`tabpanel` with arrow-key navigation (`F21`)
- [ ] Meet WCAG 2.2 AA `≥24px` target size (2.5.8) on fine-pointer controls (`F27`), and target `≥44px` (AAA 2.5.5 enhancement) on coarse-pointer mobile inputs, selects, switch, checkboxes, and compact buttons (`F18`)
- [ ] Add/update offline UI regression tests (`gleam test`)
