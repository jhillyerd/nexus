---
name: nexus
description: Calm, flat, self-hosted personal assistant and agent workspace built Pico-first on Lustre.
colors:
  signal-blue: "#3b82f6"
  signal-blue-deep: "#2563eb"
  signal-blue-soft: "#60a5fa"
  signal-blue-bright: "#93c5fd"
  pine-live: "#2e9e5b"
  ochre-running: "#b8860b"
  crimson-alert: "#c0392b"
  canvas-light: "#ffffff"
  surface-field-light: "#fbfbfc"
  ink-light: "#373c44"
  muted-light: "#646b79"
  border-light: "#cfd5e2"
  canvas-dark: "#13171f"
  surface-card-dark: "#181c25"
  surface-field-dark: "#1c212c"
  ink-dark: "#c2c7d0"
  muted-dark: "#7b8495"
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
  label:
    fontFamily: "system-ui, sans-serif"
    fontSize: "0.7rem"
    fontWeight: 600
    lineHeight: 1.3
    letterSpacing: "0.07em"
  mono-meta:
    fontFamily: "ui-monospace, SFMono-Regular, Menlo, monospace"
    fontSize: "0.72rem"
    fontWeight: 400
    lineHeight: 1.35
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
    backgroundColor: "{colors.signal-blue-deep}"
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
    padding: "0.3rem"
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

- **Primary:** **Signal Blue** (`signal-blue` light / `signal-blue-soft` dark) for Send, selected border + 12% tint, active toggles/tabs, breadcrumbs, user bubble 18% tint, live dots; **Deep Focus Blue** (`signal-blue-deep`, ~5.2:1 w/ white) for light hover / dark primary; **Bright Focus Blue** (`signal-blue-bright`) for dark hover text.
- **Neutral:** Pico light/dark slate tokens + `color-mix` (15% borders, 3–8% fills, 10% hover, 22–24% dashed).
- **Status:** **Pine Live** (`pine-live`, connected/done), **Ochre Running** (`ochre-running`, running/reasoning/disabled/≥80% usage), **Crimson Alert** (`crimson-alert`, offline/failed/guard/errors/danger).
- **Light-mode contrast debt:** Shipped `page.gleam` tokens have three gaps for a future polish pass: white on resting `signal-blue` (~3.7:1), small `pine-live`/`ochre-running` text on white, and the 35%-alpha focus ring.

**The Single-Accent Discipline Rule.** Signal Blue is the only accent; no gradients.
**The Text-Paired Status Rule.** Every status color pairs with text or a glyph.
**The Adaptive Hairline Rule.** Prefer `color-mix` over hardcoded grays.

## Typography

Sans (`15px`/`1.45`) and mono (`ui-monospace, Menlo, monospace`): **Title** `1.15rem`/700, **Brand** `1.05rem`/700 (`nexus`), **Body** `15px`/400 (`46rem` in `52rem` lane; bubble headings `1em`), **Label** `0.68–0.78rem`/600 caps (`0.05–0.07em`, 55% opacity), **Mono** `0.72–0.8rem` (chips, traces, usage, loop status, call dialog).

**The Chat-Bubble Scale Ceiling Rule.** Bubble headings never exceed `1em`.
**The Mono-For-Telemetry Rule.** Monospace is for IDs, code, payloads, and telemetry.

## Layout

`100dvh` `#app` column: header (`0.6rem 1rem`) over `#layout` (`minmax(0, 1fr)`; only `#log`/`aside` scroll). Desktop (`>900px`): `17rem` sidebar + chat (`52rem` `.conversation`, `46rem` turn); Settings uses `8.5rem` rail + `46rem` lane. Mobile (`≤900px`): stacked sidebar (`40dvh` cap); top Settings tabs.

## Elevation & Depth

Flat by default. Shadows/blur only on overlays: `.combo-list` (`0 0.35rem 1rem rgba(0,0,0,.25)`, `z-index: 40`) and `<dialog open>` (Pico shadow, `blur(0.375rem)` backdrop, sticky header).

**The Flat-By-Default Rule.** Resting cards, bubbles, chips, and chrome never cast shadows.

## Shapes

`8px` controls/inputs; `10px` bubbles/rows/cards/chips/combobox; `7px` nested items; `999px`/`50%` pills and `#jump-latest` (`2.2rem`). Solid `1px` hairlines for surfaces/tools; dashed `1px` for traces/`#loop-status`.

## Components

- **Buttons:** `button#send` primary (`#fff`, `0.42rem 0.8rem`); `#app button` ghost (`0.42rem 0.8rem`; header `0.28rem 0.7rem`; `.ctl` `0.18rem 0.5rem`); `.danger` Crimson Alert + 45% border; `.toggle.on`/`.settings-tab.on` Signal Blue.
- **Chips:** `.turn.tool` mono (`0.1rem 0.5rem`, `10px`) in `.chip-row` with status borders + `1px` hover ring. Traces expand to `100%` (`40–45vh`). `.tag-chip` borderless until hover; `.usage-pill` warns in Ochre Running at ≥80%.
- **Cards, Bubbles & Inputs:** Flat `10px` settings cards (`0.55rem 0.8rem`). Borderless `10px` bubbles (user right 18% Signal Blue; assistant left 8% `currentColor`) + `0.72rem` stamps. Compact fields (`0.3rem 0.6rem`), `.combo-wrap`, `.filter-box`.
- **Nav & Dialogs:** `.thread-row` (`0.3rem`) ellipsizes titles at rest; reveals title + `.row-controls` on `.selected`, `:focus-within`, or `@media (hover: hover)`. `.tool-pop` (`58rem` mono) and `.info-pop` (`30rem`) use `<dialog open>`.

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
