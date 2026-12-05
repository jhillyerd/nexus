# Settings critique snapshot — post-Wave-7 re-critique (2026-12-05, epic closing)

Method: dual-agent, same shape as the wave5 snapshot.
Trigger: Settings epic (nexus-2znt) closing; the re-critique Wave 6+7 deferred
to after PR review (#232, #233 — both merged/green) runs as the closing ritual.

- **Assessment A (design review delegate):** GLM-5.4 (pi), high thinking,
  read-only pass over `settings.gleam`, the Settings CSS in `page.gleam`,
  and the wave7 test pins. Full report in "Findings" below.
- **Assessment B (detector + browser evidence):** in-session.
  - File scan (`impeccable detect` 0.1.34 on `settings.gleam`,
    `page.gleam`, `ui.gleam`): **0 anti-patterns**, 5 advisories — all
    pre-existing Wave 5/6 CSS (discard-confirm `#ffc94d`, h2 `1.3rem`,
    `models-details` 6px, pop-head h3 `1.1rem`, `dlg-tab` 6px radius).
  - Live dumps (`e2e/critique_dump.mjs`): booted nexus against the compose
    Postgres + dev_seed provider, drove the real UI to five states (Bots
    tab, Providers tab, Add-Provider dialog, Add-Bot dialog, Add-Bot
    Tools tab) and dumped the shadow-expanded DOM with stylesheets
    inlined. `detect` over HTTP at 1280x900 and 390x844: the ONLY
    anti-pattern was one `[low-contrast]` on the dialog header's close
    button (`#aaaeb5 on #ffffff`) — **verified dump artifact**: a live
    computed-style probe on the running server measures the same button
    at `rgb(85, 92, 106)` (nexus muted `#555c6a`, ≈6.3:1, AA pass); the
    static dump fails to reproduce the `:root:not([data-theme=dark])`
    token override (the same "dump resolves Pico defaults" caveat the
    wave5 snapshot recorded). Real anti-pattern count: **0**.
  - Offline gates at critique time: `gleam test` 1312 passed;
    e2e `browser.spec.mjs` 31 passed, 0 failed; CI green on #233.

## Scores (Assessment A)

Nielsen aggregate **34/40** (Good band, up from 30 at wave5, 30 at the
post-wave-5 snapshot). 1 Visibility **3** (R1, R9) · 2 Match **4** ·
3 Control **4** · 4 Consistency **3** (R3, R5, R7, R8) · 5 Prevention **4** ·
6 Recognition **4** · 7 Efficiency **3** (R4) · 8 Minimalist **3** (R2, R7) ·
9 Recovery **2** (R1, R6) · 10 Help **4**

## Findings (Assessment A) — filed as follow-ups, epic closed

- **R1 · P1 · H9/H1** — failed first load: `#settings-alert` is text +
  dismiss only (no Retry — the ChatView alert has `AlertRetryProviders`,
  the Settings banner does not), and the section below asserts "No
  providers yet. Add one to start chatting." — a claim the UI cannot
  make after a load failure. Fix: Retry on the banner for load failures
  + a failed-settled state for the sections (tri-state seen flags).
- **R2 · P2 · H8/H4** — F6's "one dim line vs full weight" does not
  RENDER: `.provider-sub` already sets the muted color and the same
  0.8rem size, so `.provider-sub.muted` computes identically — a stock
  defaults line, a custom prompt excerpt, and the description are
  visually the same. Verified against page.gleam:2329. Fix: key the
  excerpt (mono `prompt:` label or `›` glyph) and truly dim the
  defaults line (color-mix).
- **R3 · P2 · H4** — `discard_confirm_strip`'s Discard/Keep editing are
  visually identical ghost buttons (no `.discard-confirm-discard` rule,
  despite the CSS comment promising the danger tint), and
  `inline_focus_js` scans only `.confirm-delete` so the strip gets no
  safe-action focus. Verified.
- **R4 · P3 · H7** — plugin/MCP-heavy tool picker is a 15rem scroll well
  with no filter; the chat's `.filter-box` pattern would fit.
- **R5 · P3 · H4** — `.ctl.danger-quiet` reveals danger ink only on
  `:hover`/`:focus-visible` with no `(hover: none)` branch (DESIGN.md's
  hover-gating rule); on touch, Delete at rest is indistinguishable
  from Edit.
- **R6 · P3 · H9** — referenced-provider confirm copy ends "so deleting
  it now is refused." with no remedy (the RefsFailed branch names one);
  an already-disabled referenced provider offers only "Keep".
- **R7 · P3 · H4** — edit-provider key field lacks the "(optional)"
  marker its add sibling has, then states the same fact three more
  times (placeholder, key-hint small, footer "key set").
- **R8 · P3 · H4/H8** — register drift: status notices name the entity
  only on create; lowercase line states beside Title-case button
  states; chat-only phrased three ways.
- **R9 · P3 · H1** — while an unrelated row's op is in flight,
  Save/Add dims with no `title` (only the tool-defaults wait explains
  itself).

## Provocative questions (for the maintainer)

1. Edit dialogs mark Name/Model "(required)" but a blank silently keeps
   the stored value (PATCH semantics) while Add refuses — intentional,
   or should Edit refuse too?
2. The card collapses prompt+tools defaults to one line but hides the
   workspace default entirely, while the dialog footer always prints
   "isolated offline" — is "default = invisible" the rule, and which
   side moves?
3. With `pending_op` serializing every mutating control, is the
   concurrent-ops slot still planned, or should the UI say so (R9) and
   stop disabling unrelated rows' Save/Delete?

## Disposition

Findings R1–R9 filed as the follow-up bean (settings re-critique
follow-ups). The epic is CLOSED; these are post-epic work, none block
#233 (its flows are the ones the fixes would touch, but each finding is
polish-tier except R1, which is a failed-load recovery gap — still not
a regression introduced by waves 6–7: pre-wave-7 the same failure showed
false-empty copy with no banner Retry either).
