---
# nexus-5gxk
title: 'Settings shell remediation: outer scroll, mobile nav, section headers, and discard-confirm tokens'
status: completed
type: task
priority: normal
tags:
    - ui
    - settings
created_at: 2026-12-18T17:34:42Z
updated_at: 2026-12-18T17:42:56Z
---

Remediate 4 Settings shell items from the Settings UI critique (pre-work before full-screen editor refactor):

- [x] Outer viewport scroll (F8 part 1): move overflow-y: auto out of .settings-page onto full-width outer scroll container so scrollbar sits at browser edge and outer margins scroll on wide desktop screens
- [x] Mobile 6-tab #settings-nav overflow (F2 · P0): fix .settings-nav + #app .settings-tab in @media (max-width: 900px) so all 6 admin tabs + count pills never overflow or crush on 390px phones
- [x] Standardize all 6 tab section headers & compact Add buttons (F7 · P1, F5): Plugins & MCP h3 -> h2; unify all 6 tabs on <header class="settings-sec-head"> with h2 + p.settings-sec-sub and shared compact .settings-add-btn (replacing ID-only #add-provider/#add-bot selector, preserving aria-controls/aria-expanded/.on where applicable, eliminating sidebar .section-head bleed)
- [x] Fix .discard-confirm undefined tokens (F9 · P2): var(--radius) -> var(--pico-border-radius) and var(--pico-warning, #ffc94d) -> var(--nexus-status-warn)
- [x] Update/add offline tests in test/ui_test.gleam and run gleam format, gleam test, and impeccable detect

## Summary of Changes

- **Outer viewport scroll (`F8` part 1):** Moved `overflow-y: auto` from `.settings-page` onto `#layout.settings-mode` (`display: block; overflow-y: auto;`) in `src/nexus/ui/page.gleam` and removed the mobile `#layout.settings-mode` `grid-template-rows` override so the scrollbar sits at the browser edge, outer margins scroll on wide desktop viewports, and `.settings-nav` stays sticky across the full page height.
- **Mobile 6-tab `#settings-nav` overflow (`F2` · P0):** Updated `@media (max-width: 900px)` in `src/nexus/ui/page.gleam` to make `.settings-nav` horizontally scrollable (`overflow-x: auto; scrollbar-width: none; -webkit-overflow-scrolling: touch;` + `::-webkit-scrollbar { display: none; }`) and `#app .settings-tab` non-shrinking (`flex: 0 0 auto; white-space: nowrap;`).
- **Standardized section headers & compact Add buttons (`F7` · P1, `F5`):**
  - Promoted Plugins and MCP section headings from `<h3>` to `<h2>` in `src/nexus/ui/settings.gleam`.
  - Unified all 6 tabs (Bots, Providers, Plugins, MCP, Users, Account) on `<header class="settings-sec-head">` with `<div>` (`flex: 1 1 14rem; min-width: 0;`) holding `<h2>` + `<p class="settings-sec-sub">`, eliminating sidebar `.section-head` bleed.
  - Replaced `#app #add-provider, #app #add-bot` with `#app .settings-add-btn` / `#app .settings-add-btn.on` and applied it with `aria-expanded` / conditional `aria-controls` / `.on` disclosure state across `#add-bot`, `#add-provider`, `#add-mcp-btn`, and `#user-add-toggle`.
- **`.discard-confirm` token fix (`F9` · P2):** Replaced `var(--radius)` with `var(--pico-border-radius)` and `var(--pico-warning, #ffc94d)` with `var(--nexus-status-warn)` in `src/nexus/ui/page.gleam`.
- **Tests & verification:** Updated pinned Wave 5 assertions in `test/ui_test.gleam` and `test/web_test.gleam`, added `settings_shell_remediation_headers_scroll_mobile_nav_and_tokens_test` in `test/ui_test.gleam`, and verified `gleam format --check src test`, `gleam test` (1377 passed, 0 failures), and `impeccable detect` (0 anti-patterns).
