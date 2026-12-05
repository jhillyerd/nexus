---
# nexus-cpdo
title: 'Settings Wave 5: Typography scale, layout alignment, and final polish'
status: in-progress
type: task
priority: normal
tags:
    - ui
    - settings
    - wave-5
created_at: 2026-12-04T06:47:05Z
updated_at: 2026-12-05T06:40:29Z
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
- [ ] Re-run `gleam test` and Impeccable critique on `src/nexus/ui/settings.gleam`
