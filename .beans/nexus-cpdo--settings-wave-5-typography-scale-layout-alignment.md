---
# nexus-cpdo
title: 'Settings Wave 5: Typography scale, layout alignment, and final polish'
status: completed
type: task
priority: normal
tags:
    - ui
    - settings
    - wave-5
created_at: 2026-12-04T06:47:05Z
updated_at: 2026-12-05T07:24:51Z
parent: nexus-2znt
blocked_by:
    - nexus-mjmr
---

Bring Settings visual hierarchy, typography, and layout alignment up to "The Operator's Bench" standard and re-critique (`F8`, `F10`, `F14`, `F15`, `F19`, `F22`, `F23`, `F26`, `F28`).

## Checklist
- [x] Lift Settings metadata/button text floor to `≥12px` (`0.8rem`) and restore proportional `h2`/`h3` heading scale (`F26`)
- [x] Align `#add-bot`/`#add-provider` scale with `#new-thread` (`F23` button-scale carry-over; nested borders already resolved in Wave 1), add `aria-expanded`/`.on` where applicable (`F10`), and scope `textarea { resize: none }` to `#composer textarea` (`F15`)
- [x] Anchor desktop `.settings-nav` + `.settings-body` in a unified centered `~58rem` layout (sticky rail, quiet tab counts, matching `.provider-list` gap) and frame mobile `.settings-nav` in a segmented track (`F19`, `F22`)
- [x] Show "Settings" context in `<header>` (`#model`) and hide mobile `.header-context` row 2 in `SettingsView` (`F8`)
- [x] Render provider URLs, `provider · model`, and token counts in `mono-meta`, custom tools as `.tool-chip`s, and `network: host` as an Ochre warning badge (`F14`)
- [x] Add `aria-required="true"` on required fields and fix Providers intro orphan word (`F28`)
- [x] Re-run `gleam test` and Impeccable critique on `src/nexus/ui/settings.gleam`

## Summary of Changes

- **F26 text floor + heading scale**: `.settings-page` scopes `--nexus-text-meta`/`--nexus-text-label` to `.8rem` (12px against the 15px root — chat keeps its tighter scale; custom properties inherit into the mounted dialogs); section `h2` 1.3rem, dialog `h3` 1.1rem (15/16.5/19.5 proportional scale); the meta-size `.provider-form-buttons button` override removed so `.settings-pop-foot button` owns the dialog feet.
- **F19/F22 layout**: `.settings-page` anchors rail + body in one centered 58rem lane (`max-width` + `margin-inline: auto`); the rail sticks against the settings scrollport (`position: sticky; top: 1.2rem`, mobile resets to static); provider cards moved into a `.provider-list` with `.bot-list`'s .5rem gap; mobile `.settings-nav` framed as a segmented track (inset well, rounded segments).
- **F19 quiet tab counts**: rail tabs render a mono tabular count pill (`.settings-tab-count`), mirroring the dialogs' `.dlg-tab-count`.
- **F8 header context**: `#model` names "Settings" in the Settings view (thread title was stale chat state); `header.settings-mode` lets the ≤900px stylesheet stand the wrapped `.header-context` row down (CSS can't reach backwards from `#layout`).
- **F23/F10 disclosure**: `#add-provider`/`#add-bot` at header-button scale (sm, `.28rem .7rem`) with `aria-expanded`/`aria-controls` and the `.on` open-state tint; row Edit buttons disclose their dialogs via `edit_disclosure` (`settings_control` gained a `disclosure` attrs param; switches pass `[]`).
- **F14 meta vocabulary**: `.mono-meta` (mono face, tabular figures) on provider URLs, bot identity lines (`provider · model`), and token counts; description split onto its own prose line; custom toolsets render as `.tool-chip`s in an `.info-tools` row (Thread Info pane's chip language); `network: host` is an Ochre `.badge.warn` with an explanatory title, always wrapped inside the meta span (as a direct flex child of `.provider-main` it floated mid-card via `.badge`'s align-self).
- **F15**: composer rule scoped to `#composer textarea` (was a bare `textarea` reset).
- **F28**: `aria-required="true"` on every required field (2 per dialog: bot name+model via `combobox_field_attrs`, provider name+base URL — 12 across the mounted add/edit dialogs in the wave-5 test fixture); Providers intro binds "shown back" with a no-break space against phone-width orphans.
- **Tests**: 3 new offline pins (`settings_wave5_nav_counts_disclosure_and_header_test`, `settings_wave5_mono_meta_chips_badge_and_required_test`, `settings_wave5_typography_layout_and_meta_css_test`) + updated Wave 3/4 fragments the wave rerendered (tools chips, identity/description split, folded picker selector). 1296 passed, no failures.
- **Re-critique (dual-agent)**: Assessment A (design review, 25 screenshots, keyboard walk, dark mode) scored **30/40 Good** — all ten heuristics at 3, verdict "grounded at the page level, not yet inside the cards"; 15 findings (1×P1 silent dialog discard, 6×P2, 8×P3). Assessment B: live overlay scan **zero anti-patterns** both widths; CLI advisory on dumps substantiated as artifact; kept factual note (live h3→h2 1.18× step). Snapshot: `.impeccable/critique/src-nexus-ui-settings-gleam/2026-12-05-wave5.md`. Findings left for follow-up beans (offered to user).
