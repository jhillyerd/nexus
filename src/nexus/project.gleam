//// Pure project domain (`docs/plans/projects.md`, Phase 1): the project shape
//// other modules see, immutable slug validation and suggestion, display name
//// and brief normalization, and PATCH merge semantics.
////
//// A project is a Nexus-native collaboration and data-partitioning boundary:
//// - `slug` is the immutable lowercase primary key (`^[a-z0-9][a-z0-9_-]*$`),
////   used for shared workspace paths (`projects/<slug>`) and compiled-in
////   plugin data partitions.
//// - `name` is the mutable human-facing display name (hostile text under the
////   UI contract).
//// - `brief` is optional short context frozen into new threads' system prompts
////   at creation.
//// - `archived_at` is a reversible soft-hide from compose-new pickers;
////   permanent soft-deletion (`deleted_at`) lives in the store to reserve the
////   slug without exposing deleted rows to live listings.

import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// Maximum length of a project slug in ASCII characters.
pub const max_slug_length = 64

/// Reserved slugs that cannot be created (avoids ambiguity with UI filter
/// keys, workspace directories, and system provenance identifiers).
const reserved_slugs = [
  "all", "none", "new", "default", "system", "tmp", "threads", "bots",
  "projects",
]

/// A live or archived (non-deleted) project — the stored row AND public shape.
pub type Project {
  Project(
    /// Immutable normalized lowercase slug (`^[a-z0-9][a-z0-9_-]*$`).
    slug: String,
    /// Mutable human display name (hostile text).
    name: String,
    /// Optional project context frozen into new threads' system prompts.
    brief: String,
    /// `None` = active; `Some(epoch_s)` = archived (soft-hidden from pickers).
    archived_at: Option(Int),
    /// Epoch seconds.
    created_at: Int,
    /// Epoch seconds; bumped on update/archive/restore.
    updated_at: Int,
  )
}

/// Create input for a new project.
pub type ProjectParams {
  ProjectParams(slug: String, name: String, brief: String)
}

/// PATCH input: `name` treats blank as "keep" (identity-like display field
/// cannot be empty); `brief` treats present as a true replace (blank clears).
pub type ProjectUpdate {
  ProjectUpdate(name: Option(String), brief: Option(String))
}

/// Validation failures — closed, fixed strings.
pub type ProjectError {
  InvalidSlug
  ReservedSlug
  InvalidName
}

/// Fixed human-readable error text.
pub fn describe(error: ProjectError) -> String {
  case error {
    InvalidSlug ->
      "Project slug must be 1–64 lowercase letters, digits, hyphens, or underscores, starting with a letter or digit"
    ReservedSlug -> "That project slug is reserved"
    InvalidName ->
      "Project name can't be blank (must be non-empty after trimming)"
  }
}

/// True when the project is currently archived.
pub fn is_archived(project: Project) -> Bool {
  option.is_some(project.archived_at)
}

/// Normalize and validate an immutable project slug.
/// Accepts uppercase input and normalizes to lowercase before checking
/// `^[a-z0-9][a-z0-9_-]*$`, length `1..64`, and the reserved list.
pub fn validate_slug(raw: String) -> Result(String, ProjectError) {
  let slug = raw |> string.trim |> string.lowercase
  let chars = string.to_graphemes(slug)
  let len = list.length(chars)
  case len >= 1 && len <= max_slug_length, chars {
    False, _ -> Error(InvalidSlug)
    True, [first, ..rest] ->
      case is_alnum(first) && list.all(rest, is_slug_char) {
        False -> Error(InvalidSlug)
        True ->
          case list.contains(reserved_slugs, slug) {
            True -> Error(ReservedSlug)
            False -> Ok(slug)
          }
      }
    True, [] -> Error(InvalidSlug)
  }
}

/// Derive a URL/path-safe lowercase slug suggestion from a display name.
/// Returns `""` when the name contains no ASCII alphanumerics.
pub fn suggest_slug(name: String) -> String {
  let raw =
    name
    |> string.trim
    |> string.lowercase
    |> string.to_graphemes
    |> list.fold(#([], False), fn(acc, ch) {
      let #(out, last_sep) = acc
      case is_alnum(ch) {
        True -> #([ch, ..out], False)
        False ->
          case ch == "-" || ch == "_" {
            True ->
              case out, last_sep {
                [], _ -> #(out, last_sep)
                _, True -> #(out, True)
                _, False -> #([ch, ..out], True)
              }
            False ->
              case out, last_sep {
                [], _ -> #(out, last_sep)
                _, True -> #(out, True)
                _, False -> #(["-", ..out], True)
              }
          }
      }
    })
  let slug =
    raw.0
    |> list.drop_while(fn(ch) { ch == "-" || ch == "_" })
    |> list.reverse
    |> list.take(max_slug_length)
    |> list.reverse
    |> list.drop_while(fn(ch) { ch == "-" || ch == "_" })
    |> list.reverse
    |> string.concat
  case list.contains(reserved_slugs, slug) {
    True -> slug <> "-project"
    False -> slug
  }
}

/// Validate a human display name: trimmed and non-empty.
pub fn validate_name(raw: String) -> Result(String, ProjectError) {
  case string.trim(raw) {
    "" -> Error(InvalidName)
    trimmed -> Ok(trimmed)
  }
}

/// Normalize a project brief: trimmed (empty string when unset).
pub fn normalize_brief(raw: String) -> String {
  string.trim(raw)
}

/// Format the project brief section appended to a new thread's frozen system
/// prompt (`docs/plans/projects.md` §2). Returns `None` when `project.brief`
/// is blank after trimming.
pub fn format_brief(project: Project) -> Option(String) {
  case string.trim(project.brief) {
    "" -> None
    brief ->
      Some(
        "## Project: "
        <> project.name
        <> " ("
        <> project.slug
        <> ")\n\n"
        <> brief,
      )
  }
}

/// Append an optional formatted project brief section to a resolved system
/// prompt. When `brief_section` is `None`, returns `base_prompt` verbatim
/// (preserving KV-cache byte-stability for non-project or brief-less threads).
pub fn append_brief(
  base_prompt: String,
  brief_section: Option(String),
) -> String {
  case brief_section {
    None -> base_prompt
    Some(section) ->
      case string.trim(base_prompt) {
        "" -> section
        _ -> base_prompt <> "\n\n" <> section
      }
  }
}

/// Build a fresh `Project` row from validated `slug` and `name`.
pub fn to_row(
  params: ProjectParams,
  slug: String,
  name: String,
  now: Int,
) -> Project {
  Project(
    slug: slug,
    name: name,
    brief: normalize_brief(params.brief),
    archived_at: None,
    created_at: now,
    updated_at: now,
  )
}

/// Merge a PATCH onto a stored `Project`: blank or absent `name` keeps the
/// stored name; present `brief` replaces (blank clears).
pub fn apply_update(row: Project, patch: ProjectUpdate, now: Int) -> Project {
  Project(
    ..row,
    name: case patch.name {
      None -> row.name
      Some(text) ->
        case string.trim(text) {
          "" -> row.name
          trimmed -> trimmed
        }
    },
    brief: case patch.brief {
      None -> row.brief
      Some(text) -> normalize_brief(text)
    },
    updated_at: now,
  )
}

/// True when a PATCH carries no changes.
pub fn empty_update(patch: ProjectUpdate) -> Bool {
  option.is_none(patch.name) && option.is_none(patch.brief)
}

fn is_alnum(ch: String) -> Bool {
  case string.to_utf_codepoints(ch) {
    [cp] -> {
      let code = string.utf_codepoint_to_int(cp)
      { code >= 97 && code <= 122 } || { code >= 48 && code <= 57 }
    }
    _ -> False
  }
}

fn is_slug_char(ch: String) -> Bool {
  is_alnum(ch) || ch == "-" || ch == "_"
}
