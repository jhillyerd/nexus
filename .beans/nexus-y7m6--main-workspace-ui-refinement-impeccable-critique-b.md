---
# nexus-y7m6
title: Main workspace UI refinement (Impeccable critique backlog)
status: completed
type: epic
priority: high
tags:
    - ui
    - impeccable
created_at: 2026-12-02T22:13:56Z
updated_at: 2026-12-03T20:38:06Z
---

Structured, zero-rework UI refinement plan for nexus's main workspace, derived from our baseline Impeccable critique of `src/nexus/ui.gleam` (**18/40**, 31 findings `F1`–`F31`; all findings are captured across the 6 child wave beans below, since Impeccable critique snapshots are gitignored).

## Sequencing Strategy

Waves are sequenced by **layer/component ownership** rather than raw severity so shared tokens, outer shell geometry, and each UI surface are edited once without rework:

1. **Wave 1** — Design tokens, WCAG AA contrast, type scale, and base controls (`DESIGN.md`, `page.gleam`)
2. **Wave 2** — App shell, responsive header, and mobile sidebar drawer (`ui.gleam`, `page.gleam`)
3. **Wave 3** — Sidebar cards, row controls, hover stability, and list ARIA (`ui.gleam`, `page.gleam`, `settings.gleam`)
4. **Wave 4** — Chat transcript, markdown tables/links/code, and composer (`ui.gleam`, `markdown.gleam`, `page.gleam`)
5. **Wave 5** — Dialog keyboard/ARIA, Thread Info telemetry, compaction, and Revoke safety (`ui.gleam`, `page.gleam`)
6. **Wave 6** — Disconnect/error recovery, in-flight loading states, shortcuts, and final re-critique (`ui.gleam`, `page.gleam`, `settings.gleam`)

## Non-Negotiable Invariants (Every Wave)

- **Hostile text:** All model output, tool payloads, reasoning, and user data stay Lustre `text` nodes — never `innerHTML`.
- **Open shadow root:** Keep `open_shadow_root(True)` intact.
- **Zero CDNs:** Self-hosted assets under `priv/` only (`m3_page_no_cdn_urls_test` stays green).
- **Pico cascade rules:** Override `--pico-*` at Pico theme specificity (`:root:not([data-theme=…])`) and `#app`-prefix bare-element overrides.
- **Verification:** Run `gleam test` (including `test/ui_test.gleam`) and check desktop + mobile (390×844) in both light and dark modes.

## Summary of Changes

All child waves and follow-up tasks under this epic are now complete:
- Wave 1 (`nexus-1ihi`), Wave 2 (`nexus-kgf1`), Wave 3 (`nexus-82s7`), Wave 4 (`nexus-o384`), Wave 5 (`nexus-yv21`), Wave 6 (`nexus-c7ln`), light-mode hover fix (`nexus-hrdm`), and frozen thread toolset display in Thread Info Details (`nexus-vrba`).
