---
# nexus-s2ij
title: 'R2+R3 (P2): Settings meta-hierarchy rendering and discard-strip chrome'
status: todo
type: task
priority: normal
created_at: 2026-12-05T23:59:58Z
updated_at: 2026-12-06T00:00:12Z
parent: nexus-fw8e
---

Findings R2+R3 (P2) from the post-Wave-7 re-critique (.impeccable/critique/src-nexus-ui-settings-gleam/2026-12-05-wave7-recritique.md), split out of parent nexus-fw8e. All maintainer questions resolved; nothing blocked.

## Checklist
- [ ] R2 (P2, H8/H4): make F6's meta hierarchy actually RENDER — .provider-sub already sets the muted color and the same 0.8rem size, so .provider-sub.muted computes identically today (a stock defaults line, a custom prompt excerpt, and the description are visually the same). Fix: key the custom prompt excerpt (mono 'prompt:' label or '›' glyph) and truly dim the defaults line (color-mix toward card bg).
- [ ] R3 (P2, H4): give discard_confirm_strip its chrome — Discard/Keep render as visually identical ghost buttons (no .discard-confirm-discard rule, despite the CSS comment promising the danger tint), and inline_focus_js scans only .confirm-delete so the strip gets no safe-action focus. Fix: .danger (or a first-child rule) on Discard, and add .discard-confirm to inline_focus_js's safe-action selector.
