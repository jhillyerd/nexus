---
# nexus-c1k1
title: Fix project form field hints overlapping inputs
status: completed
type: bug
priority: normal
created_at: 2026-12-26T19:54:59Z
updated_at: 2026-12-26T20:14:52Z
---

In the project create and edit panels, field hints used class 'field-hint' which missed the '#app .provider-form small.*' margin reset, allowing Pico CSS's 'input/textarea + small' negative top margin to pull the text into the bottom of the input fields.

- [x] Update project create and edit form hints to use 'muted' class
- [x] Generalize '#app .provider-form small' margin reset in page.gleam CSS
- [x] Add/update unit tests and verify with gleam format and gleam test



## Summary of Changes

- Replaced `field-hint` with `muted` on the slug hint in `add_project_form` and brief hint in `project_edit_form` (`src/nexus/ui/settings.gleam`) to match all other settings form field hints.
- Generalized the `.provider-form` `<small>` margin reset in `src/nexus/ui/page.gleam` to `#app .provider-form small { display: block; margin: 0; }` so Pico CSS's `:where(input,select,textarea,fieldset,.grid)+small` negative top margin cannot pull any hint text into the bottom of form inputs.
- Pinned the CSS rule in `test/web_test.gleam` and the `muted` hint markup in `test/ui_test.gleam`; verified with `gleam format --check src test` and `gleam test` (1399 passed).


- Removed the redundant disabled slug input (`#edit-project-slug`) from `project_edit_form` since the immutable slug is already shown in the editor footer summary and no other settings editor uses disabled inputs for immutable IDs.


- Fixed unwanted horizontal indentation on `.settings-editor-head` (zeroed horizontal/top padding inherited from the global `header` rule) and `.settings-editor-back` (offset its `.55rem` left pill padding with `margin: 0 0 0 -.55rem`) in `src/nexus/ui/page.gleam`, pinned in `test/web_test.gleam`.
