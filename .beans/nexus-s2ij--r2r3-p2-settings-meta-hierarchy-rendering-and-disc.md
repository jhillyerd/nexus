---
# nexus-s2ij
title: 'R2+R3 (P2): Settings meta-hierarchy rendering and discard-strip chrome'
status: completed
type: task
priority: normal
created_at: 2026-12-05T23:59:58Z
updated_at: 2026-12-06T01:03:56Z
parent: nexus-fw8e
---

Findings R2+R3 (P2) from the post-Wave-7 re-critique (.impeccable/critique/src-nexus-ui-settings-gleam/2026-12-05-wave7-recritique.md), split out of parent nexus-fw8e. All maintainer questions resolved; nothing blocked.

## Checklist
- [x] R2 (P2, H8/H4): make F6's meta hierarchy actually RENDER — .provider-sub already sets the muted color and the same 0.8rem size, so .provider-sub.muted computes identically today (a stock defaults line, a custom prompt excerpt, and the description are visually the same). Fix: key the custom prompt excerpt (mono 'prompt:' label or '›' glyph) and truly dim the defaults line (color-mix toward card bg).
- [x] R3 (P2, H4): give discard_confirm_strip its chrome — Discard/Keep render as visually identical ghost buttons (no .discard-confirm-discard rule, despite the CSS comment promising the danger tint), and inline_focus_js scans only .confirm-delete so the strip gets no safe-action focus. Fix: .danger (or a first-child rule) on Discard, and add .discard-confirm to inline_focus_js's safe-action selector.

## As-built (2026-12-06)

**R2 — the meta hierarchy renders.** A `.provider-sub.muted` rule now mixes the muted ink toward the card background (`color-mix 60% muted + card bg`) — both classes previously computed the same `--pico-muted-color` at (0,1,0), so the F6 defaults lines read at full meta weight. The custom prompt excerpt carries a mono `prompt: ` key (F14's mono-meta face, like the card's other facts) so it no longer blurs into the description prose line. The workspace summary lines share the dim (secondary meta; the host badge keeps its Ochre colors).

**R3 — the strip gets its chrome.** Discard carries the shared `.danger` class (the CSS comment promised the tint; no separate rule needed — `#app button.danger` provides color, border, and hover), Keep editing carries `data-confirm-cancel` (the documented safe-action marker). `inline_focus_js`'s sync now scans `.discard-confirm`: on mount it focuses Keep editing and remembers the arming focus (✕, rail tab, or the field the user Esc'd from); on unmount it restores it when focus was lost. The strip is conditionally RENDERED (not hidden-toggled like `\.confirm-delete`), so the close path runs from a closure-held `lastStrip` node, validating `isConnected` — Discard keeps dialog_js's dialog-close return-focus (the disconnected ✕ never steals it). Escape semantics unchanged: inside a dialog dialog_js still owns Escape (Esc arms, second Esc proceeds — the designed double-press confirm).

**Tests:** pins extended in `settings_wave6_discard_strip_renders_test` (danger class + safe-action marker), `settings_wave7_bot_card_meta_hierarchy_test` (mono prompt key), `m3_settings_wave2_page_shell_test` (strip focus JS ships), `settings_wave5_typography_layout_and_meta_css_test` (the color-mix rule). `inline_focus_js` extracted and node --check'd (Gleam-string JS is invisible to the offline suite); gleam test 1316 passed; e2e browser.spec.mjs 31 passed.

## OCR review follow-ups (2026-12-06)

The OCR review of the branch (2 findings, 6 files) flagged the strip restore's observer-order coupling and the unsafe-action dependency; both addressed without the suggested gate, which would have regressed the rail-tab-switch path:

- The Gleam comment above the strip close branch claimed "dialog_js's return focus still wins" — wrong: inline_focus_js is emitted before dialog_js (observers fire in registration order), so the strip restore runs first. Comment rewritten to the actual contract: Keep editing restores the arming focus directly; Discard defers for in-dialog targets (disconnected ✕/field) and deliberately wins for outside targets (the rail tab a dirty switch armed from — dialog_js's own opener restore then no-ops on the hidden old-tab opener). Net outcome identical in either observer order for all current paths.
- The suggested `dialog[open]` gate was REJECTED: it would drop the tab-switch Discard's rail-tab focus to body (dialog_js's opener is hidden after the switch, focus() no-ops). Instead the emission order is now pinned in web_test wave2 (split at the strip marker, dialog_js's fragment must follow) so a reorder fails loudly.
- Low finding accepted: JS comment at the keepButtonOf(strip) call site noting Discard is skipped only because it carries .danger.
