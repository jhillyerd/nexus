---
# nexus-hxpr
title: Harden Settings Skills panel accessibility, keyboard handling, and delete confirmation
status: completed
type: task
priority: normal
created_at: 2026-12-30T04:11:32Z
updated_at: 2026-12-30T04:59:00Z
---

Harden the Settings Skills panel per impeccable audit findings:
- [x] Align skill_readonly_view with settings_editor_shell contract (data-settings-editor, data-editor-back, role=region, aria-labelledby, aria-hidden arrow)
- [x] Guard Enter/Escape inside nested #skill-file-editor so they do not hijack #edit-skill-form
- [x] Fix bundled file error styling (field_error/settings-error), aria-required/aria-invalid/aria-describedby, and replace orphaned <label> headings with <h3>
- [x] Remove redundant aria-label overrides on labeled skill inputs and add aria-controls on expanded .skill-file-toggle
- [x] Add inline delete confirmation for bundled skill files
- [x] Add regression tests and verify with gleam format --check and gleam test

## Summary of Changes

Hardened the Settings → Skills panel in `src/nexus/ui/settings.gleam` and `src/nexus/ui/page.gleam`:
- Aligned `skill_readonly_view` with the `settings_editor_shell` contract (`data-settings-editor="true"`, `data-editor-back="true"`, `role="region"`, `aria-labelledby="view-skill-editor-title"`, and `aria-hidden="true"` on the back arrow) so autofocus, scroll reset, Escape-to-close, focus return, and mobile nav hiding all work.
- Guarded `Enter` and `Escape` inside `#skill-file-editor` in `settings_editor_js()` so Enter in `#skill-file-path` never submits the outer `#edit-skill-form` and Escape closes `#cancel-skill-file` before falling through to the outer Back button.
- Replaced unstyled `p.field-error` with `field_error("skill-file-err", ...)`, wired `aria-required`/`aria-invalid`/`aria-describedby` on `#skill-file-path` and `#skill-file-content`, and replaced orphaned `<label>` section headings with `<h3 class="skill-sub-heading">`.
- Removed redundant `aria-label` overrides on labeled skill form inputs (WCAG 2.5.3) and added `aria-controls="skill-file-editor"` to expanded `.skill-file-toggle` buttons.
- Replaced immediate bundled file deletion with two-step inline `.confirm-delete` confirmation (`SkillFileDeleteRequested` / `SkillFileDeleteCancelled` / `SkillFileDeleteConfirmed`) wired into `inline_focus_js()` (reusing `keep_button` / `data-confirm-cancel`).
- Added regression tests in `test/ui_test.gleam` and verified `gleam format --check src test` and `ui_test`.
