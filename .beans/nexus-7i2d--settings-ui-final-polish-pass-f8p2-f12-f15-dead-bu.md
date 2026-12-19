---
# nexus-7i2d
title: Settings UI final polish pass (F8p2, F12-F15, dead button class cleanup)
status: completed
type: task
priority: normal
created_at: 2026-12-19T02:47:09Z
updated_at: 2026-12-19T04:07:24Z
---

Implement the final follow-up polish pass from the Settings UI critique on origin/main (post-#280, #281, #282).

- [x] F8 part 2: Collapse Account Change password in <details> (auto-open on error/active state) and compact multi-column API Keys create row on desktop
- [x] F12: Collapse per-user API keys in user_row <details>; move MCP OAuth Disconnect (with two-step confirm) into MCP full-screen editor OAuth section
- [x] F13: Add Escape (Settings -> Chat when no editor/dialog/typing) and Mod+, (toggle Settings) shortcuts in shortcuts_js + document in #shortcuts-legend
- [x] F14: Rewrite MCP and Workspace raw RFC/crypto jargon copy into plain operator-intent language
- [x] F15 + cleanup: Group desktop #settings-nav into Assistant & Access sections, widen to 10rem, right-align count pills, keep mobile single-row; remove dead .secondary/.outline classes in settings.gleam
- [x] Update/add offline tests in test/ui_test.gleam, check e2e/browser.spec.mjs, run gleam format/test and impeccable detect

## Summary of Changes

- **Account density (`F8` part 2):** Wrapped `Change password` in `<details id="account-password-details" class="account-password-box">` (auto-opened on password error or active password-change op) and laid out `.api-key-create-fields` (`Name`, `Role`, `Expiry`, `Create API key`) as a compact multi-column grid at `@media (min-width: 640px)` that stacks cleanly on mobile.
- **Users & MCP card density (`F12`):** Collapsed per-user API keys inside `<details class="user-api-keys">` (`API keys (N)`) in `user_row` (uncontrolled so user open/close state is preserved across revoke confirms), and moved MCP OAuth `Disconnect` + its two-step confirmation into `mcp_edit_editor` OAuth section (keeping at most 4 actions on `mcp_row` and preserving the open editor when arming disconnect).
- **Settings keyboard shortcuts (`F13`):** Updated `shortcuts_js` in `src/nexus/ui/page.gleam` so `Escape` returns to Chat (`#settings`) when in Settings with no active full-screen editor / `<dialog open>` and `!isTyping(t)`, and `Mod+,` (`Cmd+,` / `Ctrl+,`) toggles Settings; documented both in `#shortcuts-legend` (`src/nexus/ui.gleam`).
- **Plain-language MCP & Workspace copy (`F14`):** Replaced raw RFC/crypto jargon (`CIMD / DCR`, `RFC 9728 / RFC 8414`, `AES-256-GCM`, `scrubbed allowlist environment`, `SSRF-guarded`, `Streamable HTTP`) in `src/nexus/ui/settings.gleam` with plain operator-intent language.
- **Grouped desktop `#settings-nav` & dead class cleanup (`F15`):** Grouped admin `#settings-nav` into quiet `Assistant` and `Access` `.group-label.settings-nav-group` sections (hidden on mobile `@media (max-width: 900px)`), widened `.settings-nav` to `10rem`, right-aligned tab count pills with `justify-content: space-between`, and removed dead `.secondary`/`.outline` button classes in `src/nexus/ui/settings.gleam`.
- **Verification:** Updated existing assertions and added `settings_final_polish_pass_f8p2_f12_to_f15_test` in `test/ui_test.gleam`; verified `e2e/browser.spec.mjs` needs no selector updates; `gleam format --check src test`, `gleam test` (1,358 passed, 0 failures), and `impeccable detect` (0 anti-patterns) all passed.
