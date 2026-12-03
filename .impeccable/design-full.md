---
name: nexus
description: Calm, flat, self-hosted personal assistant and agent workspace built Pico-first on Lustre.
colors:
  signal-blue: "#2563eb"
  signal-blue-hover: "#1d4ed8"
  signal-blue-soft: "#60a5fa"
  signal-blue-bright: "#93c5fd"
  pine-live: "#1b7a43"
  pine-live-dark: "#4cc37b"
  ochre-running: "#8a6200"
  ochre-running-dark: "#e0a82e"
  crimson-alert: "#b82d20"
  crimson-alert-dark: "#f06a5e"
  canvas-light: "#ffffff"
  surface-field-light: "#fbfbfc"
  ink-light: "#373c44"
  muted-light: "#555c6a"
  border-light: "#cfd5e2"
  canvas-dark: "#13171f"
  surface-card-dark: "#181c25"
  surface-field-dark: "#1c212c"
  ink-dark: "#c2c7d0"
  muted-dark: "#959fb1"
  border-dark: "#2a3140"
typography:
  title:
    fontFamily: "system-ui, sans-serif"
    fontSize: "1.15rem"
    fontWeight: 700
    lineHeight: 1.25
  header-brand:
    fontFamily: "system-ui, sans-serif"
    fontSize: "1.05rem"
    fontWeight: 700
    lineHeight: 1.25
  body:
    fontFamily: "system-ui, sans-serif"
    fontSize: "15px"
    fontWeight: 400
    lineHeight: 1.45
  ui-sm:
    fontFamily: "system-ui, sans-serif"
    fontSize: "0.8rem"
    fontWeight: 400
    lineHeight: 1.4
  mono-meta:
    fontFamily: "ui-monospace, SFMono-Regular, Menlo, monospace"
    fontSize: "0.72rem"
    fontWeight: 400
    lineHeight: 1.35
  label:
    fontFamily: "system-ui, sans-serif"
    fontSize: "0.7rem"
    fontWeight: 600
    lineHeight: 1.3
    letterSpacing: "0.07em"
rounded:
  nested: "7px"
  control: "8px"
  surface: "10px"
  pill: "999px"
spacing:
  2xs: "0.25rem"
  xs: "0.3rem"
  sm: "0.5rem"
  md: "0.75rem"
  lg: "1rem"
  xl: "1.2rem"
components:
  button-primary:
    backgroundColor: "{colors.signal-blue}"
    textColor: "{colors.canvas-light}"
    rounded: "{rounded.control}"
    padding: "0.42rem 0.8rem"
  button-primary-hover:
    backgroundColor: "{colors.signal-blue-hover}"
    textColor: "{colors.canvas-light}"
  button-chrome:
    backgroundColor: "transparent"
    textColor: "{colors.ink-light}"
    rounded: "{rounded.control}"
    padding: "0.42rem 0.8rem"
  button-danger:
    backgroundColor: "transparent"
    textColor: "{colors.crimson-alert}"
    rounded: "{rounded.control}"
    padding: "0.18rem 0.5rem"
  chip-tool:
    backgroundColor: "transparent"
    textColor: "{colors.ink-light}"
    typography: "{typography.mono-meta}"
    rounded: "{rounded.surface}"
    padding: "0.1rem 0.5rem"
  chip-tag:
    backgroundColor: "transparent"
    textColor: "{colors.ink-light}"
    rounded: "{rounded.pill}"
    padding: "0.1rem 0.45rem"
  input-field:
    backgroundColor: "{colors.surface-field-light}"
    textColor: "{colors.ink-light}"
    rounded: "{rounded.control}"
    padding: "0.3rem 0.6rem"
  nav-thread-row:
    backgroundColor: "transparent"
    textColor: "{colors.ink-light}"
    rounded: "{rounded.surface}"
    padding: "0.35rem"
  card-settings:
    backgroundColor: "{colors.canvas-light}"
    textColor: "{colors.ink-light}"
    rounded: "{rounded.surface}"
    padding: "0.55rem 0.8rem"
---

# Design System: nexus

## Overview

**Creative North Star: "The Operator's Bench"**

Calm, flat workspace on Pico CSS v2.1.1 (light/dark) that recedes behind reading and agent supervision: native sans for prose, monospace for instrumentation, quiet controls that sharpen on hover/focus/selection.

**Key Characteristics:**
- **Pico-first:** Pico CSS v2.1.1 sets semantic defaults/tokens; `src/nexus/ui/page.gleam` tunes tokens, shell layout, and app components (bubbles, chips, combobox, dialogs, settings cards).
- **Flat by default:** Zero shadows at rest; elevation/blur only on overlays (`<dialog>`, combobox).
- **Single accent:** Signal Blue for selection, Send, live channels; Pine/Ochre/Crimson for text-paired states.
- **Translucency:** Hairlines and quiet fills use `color-mix(in srgb, currentColor X%, transparent)`.

## Colors

- **Primary:** **Signal Blue** (`signal-blue` `#2563eb` light, 5.17:1 on/with white / `signal-blue-soft` `#60a5fa` dark, 7.09:1 on `#13171f`) for Send, selected border + 12% tint, active toggles/tabs, breadcrumbs, user bubble 16% tint, live dots; **Deep Focus Blue** (`signal-blue-hover` `#1d4ed8`, 6.70:1 with white) for primary hover; **Bright Focus Blue** (`signal-blue-bright` `#93c5fd`) for dark hover text.
- **Neutral:** Pico light/dark slate tokens with AA-calibrated muted ink (`muted-light` `#555c6a` / `muted-dark` `#959fb1`, ≥5.0:1 across canvas, card, and tinted bubble surfaces) + `color-mix` (15% borders, 3–8% fills, 10% hover, 22–24% dashed).
- **Status:** Theme-adaptive CSS variables (`--nexus-status-ok`, `--nexus-status-warn`, `--nexus-status-err`) — **Pine Live** (`#1b7a43` light / `#4cc37b` dark, connected/done), **Ochre Running** (`#8a6200` light / `#e0a82e` dark, running/reasoning/disabled/≥80% usage), **Crimson Alert** (`#b82d20` light / `#f06a5e` dark, offline/failed/guard/errors/danger). Every foreground/background pair passes WCAG AA (≥4.5:1) in both light and dark schemes.

**The Single-Accent Discipline Rule.** Signal Blue is the only accent; no gradients.
**The Text-Paired Status Rule.** Every status color pairs with text or a glyph.
**The Adaptive Hairline Rule.** Prefer `color-mix` over hardcoded grays.

## Typography

Sans (`15px`/`1.45`) and mono (`ui-monospace, Menlo, monospace`) on a 6-step ramp exposed as `--nexus-text-*` custom properties: **Title** `1.15rem`/700 (`--nexus-text-title`), **Brand** `1.05rem`/700 (`--nexus-text-brand`, `nexus` and dialog titles), **Body** `15px`/400 (`46rem` in `52rem` lane; bubble headings `1em`), **UI Small** `0.8rem`/400 (`--nexus-text-sm`, chrome buttons, secondary copy, dialog rows/code), **Mono Meta** `0.72rem`/400 (`--nexus-text-meta`, chips, traces, timestamps, usage pill, loop status), **Label** `0.7rem`/600 caps (`--nexus-text-label`, `0.07em`, badges, compact `.ctl`).

**The Chat-Bubble Scale Ceiling Rule.** Bubble headings never exceed `1em`.
**The Mono-For-Telemetry Rule.** Monospace is for IDs, code, payloads, and telemetry.

## Layout

`100dvh` `#app` column: header (`0.5rem 1rem`, `align-items: center`) over `#layout` (`minmax(0, 1fr)`; only `#log`/`aside` scroll). Desktop (`>900px`): `17rem` sidebar + chat (`52rem` `.conversation`, `46rem` turn); Settings uses `8.5rem` rail + `46rem` lane. Mobile (`≤900px`): two-row responsive header (`Threads` toggle, brand, status, `Settings` on row 1; ellipsized title + `Info`/`usage` on row 2), slide-over sidebar drawer (`min(19rem, 86vw)`) with backdrop so `#chat` keeps full viewport height; top Settings tabs.

## Elevation & Depth

Flat by default. Shadows/blur only on overlays: `.combo-list` (`0 0.35rem 1rem rgba(0,0,0,.25)`, `z-index: 40`) and `<dialog open>` (Pico shadow, `blur(0.375rem)` backdrop, sticky header).

**The Flat-By-Default Rule.** Resting cards, bubbles, chips, and chrome never cast shadows.

## Shapes

`8px` controls/inputs; `10px` bubbles/rows/cards/chips/combobox; `7px` nested items; `999px`/`50%` pills and `#jump-latest` (`2.2rem`). Solid `1px` hairlines for surfaces/tools; dashed `1px` for traces/`#loop-status`.

## Components

- **Buttons:** `button#send` primary (`#fff`, `0.42rem 0.8rem`); `#app button` ghost (`0.42rem 0.8rem`; header `0.28rem 0.7rem`; `.ctl` `0.18rem 0.5rem`); `.danger` Crimson Alert + 45% border; `.toggle.on`/`.settings-tab.on` Signal Blue.
- **Chips:** `.turn.tool` mono (`0.1rem 0.5rem`, `10px`) in `.chip-row` with status borders + `1px` hover ring. Traces expand to `100%` (`40–45vh`). `.tag-chip` borderless until hover; `.usage-pill` warns in Ochre Running at ≥80%.
- **Cards, Bubbles & Inputs:** Flat `10px` settings cards (`0.55rem 0.8rem`). Borderless `10px` bubbles (user right 16% Signal Blue; assistant left 8% `currentColor`) + `0.72rem` stamps. Compact fields (`0.3rem 0.6rem`), `.combo-wrap`, `.filter-box`.
- **Nav & Dialogs:** `.thread-row` (`0.35rem`, `<li>` inside per-bucket `<ul>`) is a single unified card wrapping a borderless `.thread-main`; titles ellipsize at rest and across `:hover` (tint-only, 0px reflow) and unwrap on `.selected` / `:focus-within`; `.row-controls` (≤4 primary buttons + `More` overflow menu for `Tags` and `.ctl.danger` `Delete`) reveals on `.selected`, `:focus-within`, or `.row-active`. `.tool-pop` (`58rem` mono) and `.info-pop` (`30rem`) use `<dialog open>`.

## Do's and Don'ts

### Do:
- **Do** override `--pico-*` at Pico theme specificity (`:root:not([data-theme=dark])` / dark `:root:not([data-theme=light])`).
- **Do** prefix bare-element overrides and compact buttons with `#app`.
- **Do** gate hover reveals in `@media (hover: hover)` with `.selected` and `:focus-within`.
- **Do** pair status colors with text and honor `prefers-reduced-motion: reduce`.
- **Do** render dynamic text as Lustre `text` nodes in the open shadow root.

### Don't:
- **Don't** add CDNs, webfonts, or remote assets (`priv/` only).
- **Don't** build a parallel CSS framework over Pico defaults/tokens.
- **Don't** add drop shadows to resting bubbles, rows, chips, or cards.
- **Don't** override `.turn.tool` border color on `:hover` — use the box-shadow ring.
- **Don't** use `innerHTML` or close the shadow root.
