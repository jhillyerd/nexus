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

<!-- impeccable:design-map -->
Name: nexus
Colors: primary: signal-blue #3b82f6; neutral: canvas-light #ffffff; status: pine-live #2e9e5b; primary: signal-blue-deep #2563eb; primary: signal-blue-soft #60a5fa (+13 more in the sidecar)
Fonts: system-ui (title, header-brand, body, label); ui-monospace (mono-meta)
Spacing: 2xs 0.25rem, xs 0.3rem, sm 0.5rem, md 0.75rem, lg 1rem, xl 1.2rem
Radius: nested 7px, control 8px, surface 10px, pill 999px
North Star: "The Operator's Bench"
Rules:
- The Single-Accent Discipline Rule. Signal Blue is the only accent; no gradients.
- The Text-Paired Status Rule. Every status color pairs with text or a glyph.
- The Adaptive Hairline Rule. Prefer `color-mix` over hardcoded grays.
- The Chat-Bubble Scale Ceiling Rule. Bubble headings never exceed `1em`.
- The Mono-For-Telemetry Rule. Monospace is for IDs, code, payloads, and telemetry.
- The Flat-By-Default Rule. Resting cards, bubbles, chips, and chrome never cast shadows.
Don't:
- Don't add CDNs, webfonts, or remote assets (`priv/` only).
- Don't build a parallel CSS framework over Pico defaults/tokens.
- Don't add drop shadows to resting bubbles, rows, chips, or cards.
- Don't override `.turn.tool` border color on `:hover` — use the box-shadow ring.
- Don't use `innerHTML` or close the shadow root.
Do:
- Do override `--pico-*` at Pico theme specificity (`:root:not([data-theme=dark])` / dark `:root:not([data-theme=light])`).
- Do prefix bare-element overrides and compact buttons with `#app`.
- Do gate hover reveals in `@media (hover: hover)` with `.selected` and `:focus-within`.
- Do pair status colors with text and honor `prefers-reduced-motion: reduce`.
- Do render dynamic text as Lustre `text` nodes in the open shadow root.
Map: src/nexus/ui/page.gleam
Map: priv/
Full: .impeccable/design-full.md (read a section when you need its detail)
