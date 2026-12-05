---
# nexus-mjmr
title: 'Settings Wave 4: Focus contrast, labeled row ARIA, and touch/target floor'
status: completed
type: task
priority: high
tags:
    - ui
    - settings
    - wave-4
created_at: 2026-12-04T06:47:05Z
updated_at: 2026-12-05T06:17:27Z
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
- [x] Add/update offline UI regression tests (`gleam test`)

## Summary of Changes

- **F25 focus contrast**: Pico's translucent focus shadows (1.67:1 light / 2.17:1 dark) replaced with solid 2px --pico-primary :focus-visible outlines (`page.gleam` button/checkbox/switch rule + the pre-existing .thread-main one); dark --pico-primary-border fixed to #60a5fa in BOTH dark token blocks. Combo options keep their own inset -2px focus ring — the F13 rule is the sole owner of their :focus-visible selector (an OCR review caught the F25 block re-declaring it and clobbering the offset via source order).
- **F4 labeled row controls**: settings_control/settings_danger_control gained an entity-qualified aria_label param; every Bot/Provider row button (Block/Allow bot DMs, Edit, Delete, Disable/Enable, Test) and confirm action (Delete forever, Keep) names its entity ("Delete bot Helper forever", "Test provider bifrost", ...).
- **F13 combobox + live regions + error links**: model fields carry role=combobox + aria-autocomplete/aria-expanded/aria-controls with a constant aria-expanded=false so client flips survive re-render diffs; popups are role=listbox with role=option (aria-selected=false, JS marks the focus-walked option); combobox_js routes ALL closes through setOpen (closeAll included — an OCR catch: outside clicks left stale aria-expanded=true/aria-hidden=false) and setOpen syncs the field's aria-expanded; .models-status and both .confirm-delete blocks are polite role=status live regions; field_error slots gained ids and invalid inputs link them via aria-describedby only while invalid (never dangling).
- **F21 tablist rail**: #settings-nav is role=tablist, tabs role=tab with aria-selected + roving tabindex + aria-controls, panels role=tabpanel + aria-labelledby; new settings_tabs_js moves focus and activation with Arrow/Home/End (both axes; rail is vertical on desktop, horizontal on mobile), scoped to #settings-nav so dialog tabs stay on dialog_js.
- **F27/F18 target sizes**: new @media (pointer: fine) block floors compact controls at 24px (WCAG 2.2 AA 2.5.8); coarse-pointer block gains a separate rule (the Wave 3 selector list there is a pinned fragment) flooring inputs/selects/textareas/checkbox rows at 44px (AAA 2.5.5).
- **Tests**: three new offline regression tests (settings_wave4_tablist_aria_and_entity_labels_test, settings_wave4_combobox_aria_and_live_regions_test, settings_wave4_valid_forms_have_no_error_links_test in ui_test; settings_wave4_focus_contrast_targets_and_tabs_js_test in web_test pinning CSS/JS fragments + containment), plus updated pinned fragments for the new attributes (Lustre renders attributes alphabetically). 1293 passed, no failures.
- **OCR review**: 3 medium findings fixed (combo focus-selector clobber, stale aria-expanded on closeAll, AGENTS.md attribute-order example), 1 low (dangling aria-controls on closed dialog) assessed and skipped with rationale.
