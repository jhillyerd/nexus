---
name: nexus
description: Calm, flat, self-hosted personal assistant and agent workspace built Pico-first on Lustre server components.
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
    fontFamily: "system-ui, \"Segoe UI\", Roboto, Oxygen, Ubuntu, Cantarell, Helvetica, Arial, \"Helvetica Neue\", sans-serif"
    fontSize: "1.15rem"
    fontWeight: 700
    lineHeight: 1.25
  header-brand:
    fontFamily: "system-ui, \"Segoe UI\", Roboto, Oxygen, Ubuntu, Cantarell, Helvetica, Arial, \"Helvetica Neue\", sans-serif"
    fontSize: "1.05rem"
    fontWeight: 700
    lineHeight: 1.25
  body:
    fontFamily: "system-ui, \"Segoe UI\", Roboto, Oxygen, Ubuntu, Cantarell, Helvetica, Arial, \"Helvetica Neue\", sans-serif"
    fontSize: "15px"
    fontWeight: 400
    lineHeight: 1.45
  label:
    fontFamily: "system-ui, \"Segoe UI\", Roboto, Oxygen, Ubuntu, Cantarell, Helvetica, Arial, \"Helvetica Neue\", sans-serif"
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
  card-settings:
    backgroundColor: "{colors.canvas-light}"
    textColor: "{colors.ink-light}"
    rounded: "{rounded.surface}"
    padding: "0.55rem 0.8rem"
---

# Design System: nexus

## Overview

**Creative North Star: "The Operator's Bench"**

nexus is a calm, flat utility workspace designed to stay out of the way while you read, think, and supervise local and hosted agents. Visual structure comes from crisp hairline dividers, restrained translucent tints derived from `currentColor`, and predictable spatial lanes rather than decorative chrome. Every surface adapts automatically to the operating system's light or dark preference through Pico CSS v2.1.1's semantic baseline.

The interface separates conversation from instrumentation. Prose, navigation, and settings use the native system sans-serif face so long reading sessions feel effortless and local to the host OS. Monospace appears strictly where technical truth is on display: tool-call chips, reasoning summaries, context-window telemetry, compaction dividers, and pairing URLs. Controls stay quiet at rest — ghost borders, borderless chips, and on-demand thread actions — and reveal sharper affordance only when hovered, focused, or selected.

**Key Characteristics:**
- **Pico-first semantic baseline:** Vendored Pico CSS v2.1.1 owns forms, dialogs, markdown semantics, and light/dark tokens; custom CSS in `src/nexus/ui/page.gleam` tunes tokens and app-shell layout only.
- **Flat by default, tactile on intent:** Zero shadows on resting surfaces; elevation and backdrop blur appear exclusively on floating overlays (`<dialog>` popups and combobox suggestion menus).
- **Single focal accent:** Signal Blue carries active selection, primary submission, and live-channel focus, while Pine, Ochre, and Crimson communicate factual system states alongside explicit text labels.
- **Theme-agnostic translucency:** Borders and quiet tints use `color-mix(in srgb, currentColor X%, transparent)` so light and dark modes maintain consistent visual weight without duplicating every rule.

## Colors

A neutral, OS-adaptive slate canvas anchored by a single focal blue and three restrained semantic state colors.

### Primary
- **Signal Blue** (`colors.signal-blue` in light mode, `colors.signal-blue-soft` in dark mode): The sole interactive accent. Marks the Send button, selected thread borders and 12% row tints, active toggle and settings-tab states, parent-thread breadcrumb links, user bubble 18% tint, and running-channel indicators.
- **Deep Focus Blue** (`colors.signal-blue-deep`): Light-mode hover fill and dark-mode primary button background, maintaining legible white-on-blue contrast across both themes.
- **Bright Focus Blue** (`colors.signal-blue-bright`): Dark-mode hover text for links and accent labels.

### Neutral
- **Light Canvas & Slate Ink** (`colors.canvas-light`, `colors.ink-light`, `colors.muted-light`): Pure white working ground with cool slate body text and muted secondary captions, paired with soft tinted form fields (`colors.surface-field-light`) and crisp field borders (`colors.border-light`).
- **Dark Canvas & Cool Ash Ink** (`colors.canvas-dark`, `colors.ink-dark`, `colors.muted-dark`): Deep blue-slate dark canvas with elevated charcoal cards (`colors.surface-card-dark`), slightly lifted form fields (`colors.surface-field-dark`), and muted slate borders (`colors.border-dark`).
- **Adaptive Hairlines & Tints** (`color-mix(in srgb, currentColor 3%–25%, transparent)`): All structural borders (15% opacity), secondary fills (3%–8% opacity), hover washes (10% opacity), and dashed trace outlines (22%–24% opacity) derive from `currentColor` so every divider stays balanced across themes.

### Status
- **Pine Live** (`colors.pine-live`): Connected WebSocket dot, successful provider test status, and completed tool-call borders/labels.
- **Ochre Running** (`colors.ochre-running`): Active/running tool-call chips, live reasoning summary label, disabled provider badge, and context-usage warning pill at ≥80% capacity.
- **Crimson Alert** (`colors.crimson-alert`): Offline connection dot, failed tool-call borders/labels, loop guard warnings, inline errors, and danger/delete controls.

### Named Rules
**The Single-Accent Discipline Rule.** Signal Blue is reserved for focus, selection, and primary action; never introduce competing decorative accents or gradients.

**The Text-Paired Status Rule.** Every semantic color cue (connection dot, tool border tint, usage pill warning, error state) must pair with a readable text label or glyph so status never depends on color alone.

**The Adaptive Hairline Rule.** Prefer `color-mix(in srgb, currentColor X%, transparent)` over hardcoded gray hex values for borders and quiet fills so light and dark modes stay balanced automatically.

## Typography

**Display / Heading Font:** Native system UI sans (`system-ui, "Segoe UI", Roboto, Oxygen, Ubuntu, Cantarell, Helvetica, Arial, "Helvetica Neue", sans-serif`)
**Body Font:** Native system UI sans (same stack, inheriting from Pico `--pico-font-family-sans-serif`)
**Label / Mono Font:** System monospace (`ui-monospace, SFMono-Regular, Menlo, monospace`)

**Character:** Zero-webfont native legibility. Body text sits at a comfortable, compact `15px` (`1.45` line-height) optimized for sustained chat reading and dense controls, paired with crisp tiny-caps section labels and compact monospace instrumentation.

### Hierarchy
- **Title / Settings Section Heading** (700, `1.15rem`, `1.25` line-height): Top-level headings inside Settings sections (`Providers`, `Bots`, etc.).
- **Header Brand** (700, `1.05rem`, `1.25` line-height): Lowercase `nexus` title in the top app bar.
- **Body** (400, `15px`, `1.45` line-height): Chat messages, markdown blocks, settings descriptions, and form fields; conversation turns clamp to a `46rem` readable measure inside a `52rem` centered lane. Markdown headings inside chat bubbles collapse to `1em` (`1.35` line-height) so assistant replies never hijack document hierarchy.
- **Label / Micro-Caps** (600, `0.68rem–0.78rem`, `0.05em–0.07em` letter-spacing, uppercase, 55% opacity): Sidebar headings, thread group headers, card form headings, tool picker group labels, and info-pane key-value labels.
- **Mono Instrumentation** (400, `0.72rem–0.8rem`, `1.3–1.35` line-height): Tool-call chips, reasoning/bot/compaction summaries, context-usage pills, loop status strip, tool wire names, and full-call inspection dialog content.

### Named Rules
**The Chat-Bubble Scale Ceiling Rule.** Headings rendered inside assistant or bot markdown bubbles never exceed `1em`; a chat bubble is a conversational turn, never a document page.

**The Mono-For-Telemetry Rule.** Reserve monospace for machine identifiers, code, tool payloads, and system instrumentation; keep human conversation and navigation in system sans.

## Layout

Full-viewport (`100dvh`) app shell structured as a vertical flex column (`#app`): a compact single-line top header (`0.6rem 1rem` padding) above a fixed-height grid (`#layout`) with explicit `minmax(0, 1fr)` row clamping so only `#log` and `aside` scroll internally.

- **Chat mode (desktop > 900px):** Two-column grid with a `17rem` scrollable thread sidebar (`0.8rem` padding, right hairline border) beside the flexible chat column (`minmax(0, 1fr)`). Inside `#log`, a centered `52rem` `.conversation` lane holds turns capped at `46rem` (`0.8rem` vertical gap), allowing right-aligned user bubbles and left-aligned assistant turns to read as conversational lanes instead of pinning to opposite edges on wide monitors.
- **Settings mode:** Single-column grid hosting a narrow `8.5rem` left tab rail alongside a centered `46rem` active section lane (`1.2rem` padding, `1.4rem` gap).
- **Responsive breakpoint (`max-width: 900px`):** Chat layout stacks `aside` above `#chat`, capping the sidebar at `40dvh` so the transcript and composer always remain usable. Settings converts its left tab rail into a horizontal row of equal-width buttons along the top.
- **Spacing rhythm:** Tight, deliberate flex gaps — `0.25rem–0.35rem` inside chip rows and inline editors, `0.5rem–0.6rem` between cards and composer controls, `0.75rem–1rem` for section padding and conversation gaps.

## Elevation & Depth

nexus is **flat by default**. Resting containers — sidebar, thread rows, chat bubbles, settings cards, tool chips, and collapsible traces — carry zero drop shadows. Hierarchy comes from spatial grouping, subtle translucent fills (3%–18% `color-mix`), and 1px hairline or dashed borders.

Shadows and backdrop effects are reserved exclusively for true floating overlays that break out of document flow:
- **Combobox dropdown (`.combo-list`):** `0 0.35rem 1rem rgba(0, 0, 0, 0.25)` over an opaque `var(--pico-background-color)` surface with a 20% hairline border (`z-index: 40`).
- **Modal dialogs (`<dialog open>` for full-call inspection and thread info pane):** Pico's layered ambient box shadow (`--pico-box-shadow`) paired with a `blur(0.375rem)` dimmed backdrop overlay and sticky opaque card headers (`var(--pico-card-background-color)`).

### Named Rules
**The Flat-By-Default Rule.** Resting cards, bubbles, chips, and chrome never cast drop shadows; elevation belongs exclusively to floating popovers and `<dialog>` overlays.

## Shapes

Softly rounded utilitarian geometry with consistent corner nesting and two distinct border languages:

- **Corner scale:** `8px` (`--pico-border-radius`) for primary controls, buttons, and form inputs; `10px` for larger containers (chat bubbles, thread rows, settings cards, forms, tool/reasoning/compaction chips, and combobox popups); `7px` for nested clickable list rows inside popups/dropdowns; `999px` (or `50%`) full pills for tag chips, status badges, context-usage pills, and the circular `#jump-latest` button (`2.2rem`).
- **Solid vs. dashed borders:** Solid `1px` hairlines frame primary interactive surfaces (buttons, settings cards, inputs, clickable tool chips). Dashed `1px` borders distinguish collapsible secondary traces and system boundaries (reasoning traces, inbound bot-message chips, compaction dividers, and the `#loop-status` strip).

## Components

Every control follows the "flat at rest, tactile on intent" discipline — inline-sized chrome buttons, borderless quiet chips that wake on hover/focus, and full Pico semantics for forms and dialogs.

### Buttons
- **Shape:** Gently rounded control edges (`8px` radius), inline-sized (`width: auto`, `margin: 0`).
- **Primary (`button#send`):** Solid Signal Blue fill (`colors.signal-blue` light / `colors.signal-blue-deep` dark) with crisp white text (`#fff`), shifting to Deep Focus Blue (light) or Signal Blue (dark) on hover.
- **Ghost Chrome (`#app button`, header buttons, `.ctl`):** Transparent background, `1px` 25% `currentColor` hairline border, inherited ink, `0.42rem 0.8rem` padding (compact `.ctl` at `0.7rem` font, `0.18rem 0.5rem` padding, 75% opacity brightening to 100% on `:hover:not(:disabled)`).
- **Danger (`.ctl.danger`, `button.danger`):** Transparent fill with Crimson Alert text (`colors.crimson-alert`) and 45% Crimson border.
- **Toggle / Settings Tab (`.toggle`, `.settings-tab`):** Quiet ghost/borderless state at rest; `.on` highlights with Signal Blue text and border (plus 12% Signal Blue tint on `.settings-tab.on`).
- **Disabled:** 45% opacity with default cursor, immune to hover brightening.

### Chips
- **Tool-Call Chip (`.turn.tool`):** Inline monospace button (`0.72rem`, `0.1rem 0.5rem` padding, `10px` radius, transparent fill, `1px` hairline border) flowing horizontally inside wrapping `.chip-row` groups. State tints color the border and uppercase status label (Ochre Running, Pine Done, Crimson Failed). Hover/focus uses a `1px` `currentColor` box-shadow ring so state borders never disappear on pointer hover. Clicking opens the full-call `<dialog>`.
- **Collapsible Trace Chips (`details.turn.reasoning`, `details.turn.bot`, `details.turn.compaction`):** `10px` radius, `1px dashed` 22%–24% border, 3%–4% `currentColor` tint, compact monospace `<summary>`. Collapsed reasoning chips flow inline beside tool chips; opening `[open]` expands across `100%` of the `46rem` lane with roomy `0.35rem 0.7rem` padding and a `40vh–45vh` scrollable body.
- **Tag Chip (`.tag-chip`) & Badges (`.badge`, `.usage-pill`):** Full pill (`999px`), `0.68rem–0.74rem`. Tag chips stay borderless over a 6% `currentColor` tint at rest and reveal a 35% border on hover; `.usage-pill` shifts to Ochre Alert at ≥80% context usage.

### Cards / Containers
- **Corner Style:** `10px` radius (`colors.canvas-light` light / `colors.surface-card-dark` dark).
- **Settings Rows & Forms (`.provider-row`, `.bot-row`, `.provider-form`):** Flex column (`0.4rem–0.45rem` gap), `1px` solid 15% `currentColor` hairline border, `0.55rem 0.8rem` padding, flat (no shadow), micro-caps section headings inside forms.
- **Chat Bubbles (`.turn.user`, `.turn.assistant`):** `10px` radius, `0.55rem 0.8rem` padding, max-width `46rem`, borderless tonal pills — 18% Signal Blue tint aligned right for the user; 8% `currentColor` tint aligned left for the assistant, with muted `0.72rem` relative timestamps underneath.

### Inputs / Fields
- **Style:** Native Pico form fields tuned to compact padding (`0.3rem 0.6rem`), `8px` radius, `15px` inherited font, zero stacked margins inside flex layouts. Focus shows Pico's Signal Blue border and soft translucent focus ring (`35%–40%` Signal Blue).
- **Model Combobox (`.combo-wrap` + `input.combo`):** Text input with a persistent right-aligned Pico chevron (`--pico-icon-chevron`) and floating `.combo-list` overlay (`10px` radius, `7px` inner option buttons with 10% hover tint, keyboard `ArrowUp`/`ArrowDown`/`Escape` navigation).
- **Filter Box (`.filter-box`):** Reserves `1.9rem` right padding permanently for an inset borderless `×` clear button so typing never shifts input width.

### Navigation
- **Top Header (`header`):** Single baseline-aligned flex row with `nexus` heading, view switcher (`Settings` / `Back`), context-usage pill, thread info button (`.infobtn` with running-channel dot + blue count pill), and right-aligned connection status group (`.conn` dot + text label).
- **Thread Sidebar (`aside`):** Grouped thread list (`Pinned`, time/archive groups) where each `.thread-row` (`10px` radius) truncates its title to one ellipsized line at rest and reveals full wrapped title + `.row-controls` on selection, `:focus-within`, or desktop `@media (hover: hover)`. Selected rows get a Signal Blue border and 12% fill; hover gets the 12% fill without the border.

### Signature Components
- **Full-Call Inspection & Thread Info Dialogs (`.tool-pop`, `.info-pop`):** Native `<dialog open>` overlays styled by Pico with a sticky opaque header, floating corner `✕` button, invisible `.tool-pop-hit` / `.info-pop-hit` click-outside catcher, and either decoded monospace payloads (`.tool-pop`, up to `58rem`) or structured proportional summary sections for channels, paired TUI environments, and key-value metadata (`.info-pop`, `30rem`).

## Do's and Don'ts

### Do:
- **Do** style Pico-first: tune `--pico-*` custom properties at Pico's theme-rule specificity (`:root:not([data-theme=dark])` and `@media (prefers-color-scheme: dark) { :root:not([data-theme=light]) }`) before writing custom rules.
- **Do** prefix bare-element overrides and compact button classes with `#app` so they win cleanly against Pico's `[type=...]` attribute selectors and `#app button` resets.
- **Do** guard hover-only reveals (such as `.thread-row` hover tints, title unwraps, and `.row-controls`) inside `@media (hover: hover)` and pair them with `.selected` and `:focus-within` for touch and keyboard parity.
- **Do** pair every status color dot or border tint with visible text (`connected`/`offline`, `running`/`done`/`failed`) and honor `@media (prefers-reduced-motion: reduce)` on animations.
- **Do** render all dynamic model, tool, and user text strictly via Lustre `text` nodes inside the open shadow root.

### Don't:
- **Don't** add external CDN links, webfont imports, or remote scripts/stylesheets; every asset must be self-hosted under `priv/` and work offline.
- **Don't** build a parallel CSS framework or duplicate Pico's form/dialog styles when semantic HTML elements (`<dialog>`, `<details>`, `<fieldset>`) and `--pico-*` tokens already handle them.
- **Don't** put drop shadows on resting chat bubbles, sidebar rows, chips, or settings cards.
- **Don't** override `.turn.tool` border color on `:hover` — use the box-shadow ring so running/done/failed status borders stay visible while hovered.
- **Don't** use `innerHTML` or close the shadow root (`open_shadow_root(False)`).
