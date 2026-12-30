//// Pure skill domain (`docs/plans/skills.md`, Phase 1): validation,
//// Tier 1 `<available_skills>` formatting, per-thread frozen bindings,
//// canonical ref parsing (`sk<N>`, `builtin:<name>`, `disk:<name>`), and
//// the `SkillSource` / `SkillLoader` seams.
////
//// Like `nexus/bot` and `nexus/project`, this module is a pure domain leaf
//// (zero network, filesystem, or store imports). Everything skill-sourced
//// is hostile text under the UI contract.

import gleam/bit_array
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Default max byte size for a skill body or bundled resource read (64 KiB).
pub const default_max_bytes = 65_536

/// Max byte size for a Tier 1 skill description (1 KiB).
pub const max_description_bytes = 1024

/// Max character length for a skill slug name (`^[a-z0-9]+(-[a-z0-9]+)*$`).
pub const max_name_length = 64

/// Max character length for a bundled `skill_file.path`.
pub const max_file_path_length = 256

/// Max number of bundled `skill_file` rows per skill.
pub const max_files_per_skill = 64

/// Max combined UTF-8 byte size across all `skill_file` rows on one skill (512 KiB).
pub const max_skill_files_total_bytes = 524_288

/// Separate byte budget for the `Bundled files:` footer appended to
/// `read_skill(name)` output so a max-size body never drops the file list.
pub const bundled_files_footer_max_bytes = 4096

/// Origin of a skill row or static skill.
pub type SkillSourceKind {
  Db
  Builtin
  Disk
}

pub fn source_kind_to_string(kind: SkillSourceKind) -> String {
  case kind {
    Db -> "db"
    Builtin -> "builtin"
    Disk -> "disk"
  }
}

pub fn source_kind_from_string(raw: String) -> Result(SkillSourceKind, Nil) {
  case string.trim(raw) |> string.lowercase {
    "db" -> Ok(Db)
    "builtin" -> Ok(Builtin)
    "disk" -> Ok(Disk)
    _ -> Error(Nil)
  }
}

/// A Postgres-backed skill row (`skill` table + referencing `bot_count`).
pub type StoredSkill {
  StoredSkill(
    id: String,
    name: String,
    description: String,
    body: String,
    bot_count: Int,
    created_at: Int,
    updated_at: Int,
  )
}

/// A Postgres-backed bundled resource file row (`skill_file` table, Phase 2).
pub type StoredSkillFile {
  StoredSkillFile(
    skill_id: String,
    path: String,
    content: String,
    executable: Bool,
    updated_at: Int,
  )
}

/// Input for creating/replacing a bundled resource file (HTTP PUT, import, UI).
pub type SkillFileInput {
  SkillFileInput(path: String, content: String, executable: Bool)
}

/// Unified API/UI view of one bundled resource file (DB or static read-only).
pub type SkillFileView {
  SkillFileView(
    path: String,
    content: String,
    executable: Bool,
    updated_at: Option(Int),
    read_only: Bool,
  )
}

/// Read-only DB lookup bundle closed over by `build_loader` (no registry actor
/// call during tool execution).
pub type DbSkillReader {
  DbSkillReader(
    get_skill: fn(String) -> Result(StoredSkill, String),
    list_file_paths: fn(String) -> Result(List(String), String),
    get_file: fn(String, String) -> Result(StoredSkillFile, String),
  )
}

/// Unified API/UI skill view covering both Postgres-backed skills and
/// read-only static skills (`builtin:<name>`, `disk:<name>`).
pub type SkillView {
  SkillView(
    id: String,
    source: SkillSourceKind,
    read_only: Bool,
    name: String,
    description: String,
    body: String,
    bot_count: Int,
    created_at: Option(Int),
    updated_at: Option(Int),
  )
}

/// Create input for a Postgres-backed skill.
pub type SkillParams {
  SkillParams(name: String, description: String, body: String)
}

/// Partial update input for a Postgres-backed skill: present fields replace,
/// absent fields keep.
pub type SkillUpdate {
  SkillUpdate(
    name: Option(String),
    description: Option(String),
    body: Option(String),
  )
}

/// Frozen per-thread skill binding target (`thread_skill`).
pub type SkillBinding {
  /// Postgres-backed skill (`skill_id = None` means the skill was deleted
  /// after the thread was created — `ON DELETE SET NULL`).
  DbBinding(skill_id: Option(String))
  /// Built-in read-only skill (e.g. `nexus` from `priv/docs/`).
  BuiltinBinding(name: String)
  /// Future NixOS / disk read-only skill (`NEXUS_SKILLS_DIR`).
  DiskBinding(name: String)
}

/// One frozen skill entry on a thread (`thread_skill` row): maps the frozen
/// `name` placed into `thread.system_prompt` to its `binding`.
pub type ThreadSkill {
  ThreadSkill(name: String, binding: SkillBinding)
}

/// Convert a `ThreadSkill` to its SQL `(source, skill_id)` columns.
pub fn binding_to_columns(binding: SkillBinding) -> #(String, Option(String)) {
  case binding {
    DbBinding(skill_id) -> #("db", skill_id)
    BuiltinBinding(_) -> #("builtin", None)
    DiskBinding(_) -> #("disk", None)
  }
}

/// Decode SQL `(name, source, skill_id)` columns into a `ThreadSkill`.
pub fn thread_skill_from_columns(
  name: String,
  source: String,
  skill_id: Option(String),
) -> Result(ThreadSkill, String) {
  case source {
    "db" -> Ok(ThreadSkill(name: name, binding: DbBinding(skill_id)))
    "builtin" -> Ok(ThreadSkill(name: name, binding: BuiltinBinding(name)))
    "disk" -> Ok(ThreadSkill(name: name, binding: DiskBinding(name)))
    other -> Error("unknown thread_skill source: " <> other)
  }
}

/// Parsed canonical skill reference ID used by `bot.skill_ids` and `/skills/:id`:
/// - `"sk<N>"` -> `DbRef("sk<N>")`
/// - `"builtin:<name>"` -> `StaticRef(Builtin, "<name>")`
/// - `"disk:<name>"` -> `StaticRef(Disk, "<name>")`
pub type SkillRef {
  DbRef(id: String)
  StaticRef(source: SkillSourceKind, name: String)
}

/// Parse a canonical skill reference ID.
pub fn parse_ref(raw: String) -> Result(SkillRef, String) {
  let trimmed = string.trim(raw)
  case string.split_once(trimmed, on: ":") {
    Ok(#("builtin", name)) ->
      case validate_name(name) {
        Ok(valid) -> Ok(StaticRef(Builtin, valid))
        Error(_) -> Error("invalid built-in skill reference: " <> trimmed)
      }
    Ok(#("disk", name)) ->
      case validate_name(name) {
        Ok(valid) -> Ok(StaticRef(Disk, valid))
        Error(_) -> Error("invalid disk skill reference: " <> trimmed)
      }
    Ok(_) -> Error("unknown skill reference: " <> trimmed)
    Error(Nil) ->
      case is_db_skill_id(trimmed) {
        True -> Ok(DbRef(trimmed))
        False -> Error("invalid skill reference: " <> trimmed)
      }
  }
}

/// Format a `SkillRef` back to its canonical string ID.
pub fn format_ref(ref: SkillRef) -> String {
  case ref {
    DbRef(id) -> id
    StaticRef(Builtin, name) -> "builtin:" <> name
    StaticRef(Disk, name) -> "disk:" <> name
    StaticRef(Db, name) -> name
  }
}

/// True when `id` is a static skill reference (`builtin:<name>` or `disk:<name>`).
pub fn is_static_id(id: String) -> Bool {
  case parse_ref(id) {
    Ok(StaticRef(_, _)) -> True
    _ -> False
  }
}

fn is_db_skill_id(id: String) -> Bool {
  case string.split(id, on: "sk") {
    ["", suffix] if suffix != "" ->
      case int.parse(suffix) {
        Ok(n) -> n > 0 && int.to_string(n) == suffix
        Error(_) -> False
      }
    _ -> False
  }
}

/// Discovery summary returned by a static `SkillSource`.
pub type SkillSummary {
  SkillSummary(source: SkillSourceKind, name: String, description: String)
}

/// Result of reading from a static `SkillSource`.
pub type SkillReadResult {
  SkillBody(body: String, bundled_files: List(String))
  SkillFileContent(content: String)
}

/// Two-method seam for read-only static skill layers (`builtin` `priv/docs/`
/// and future `disk` `NEXUS_SKILLS_DIR`).
pub type SkillSource {
  SkillSource(
    kind: SkillSourceKind,
    list: fn() -> List(SkillSummary),
    read: fn(String, Option(String), Int) -> Result(SkillReadResult, String),
  )
}

/// Per-thread execution seam injected into `tools.ToolCtx.skills`.
/// Closes over the thread's frozen `thread_skill` bindings, a read-only DB
/// lookup function, and the boot-loaded static `SkillSource`s — no
/// `skill_registry` ask during tool execution.
pub type SkillLoader {
  SkillLoader(
    read: fn(String, Option(String)) -> Result(String, String),
    names: List(String),
  )
}

/// Pure domain validation errors.
pub type SkillError {
  InvalidName
  InvalidDescription
  DescriptionTooLong
  InvalidBody
  BodyTooLarge(max_bytes: Int)
  InvalidPath
  FileTooLarge(max_bytes: Int)
  TooManyFiles(max_files: Int)
  FilesTotalTooLarge(max_bytes: Int)
}

pub fn describe(error: SkillError) -> String {
  case error {
    InvalidName ->
      "skill name must be 1-64 lowercase ASCII letters, digits, or single"
      <> " hyphens (^[a-z0-9]+(-[a-z0-9]+)*$)"
    InvalidDescription ->
      "skill description can't be blank (must be non-empty after trimming)"
    DescriptionTooLong ->
      "skill description exceeds "
      <> int.to_string(max_description_bytes)
      <> " bytes"
    InvalidBody ->
      "skill body can't be blank (must be non-empty after trimming)"
    BodyTooLarge(max_bytes) ->
      "skill body exceeds maximum size of "
      <> int.to_string(max_bytes)
      <> " bytes"
    InvalidPath ->
      "skill file path must be a normalized relative POSIX path (1-"
      <> int.to_string(max_file_path_length)
      <> " chars, [A-Za-z0-9._-/], no leading '/', '..', or '.')"
    FileTooLarge(max_bytes) ->
      "skill file exceeds maximum size of "
      <> int.to_string(max_bytes)
      <> " bytes"
    TooManyFiles(max_files) ->
      "skill exceeds maximum of "
      <> int.to_string(max_files)
      <> " bundled files"
    FilesTotalTooLarge(max_bytes) ->
      "skill bundled files exceed combined maximum size of "
      <> int.to_string(max_bytes)
      <> " bytes"
  }
}

/// Validate a skill slug: trimmed, rejected loudly if uppercase or outside
/// `^[a-z0-9]+(-[a-z0-9]+)*$` (1..64 chars). Never silently lowercased.
pub fn validate_name(raw: String) -> Result(String, SkillError) {
  let trimmed = string.trim(raw)
  let len = string.length(trimmed)
  case len < 1 || len > max_name_length {
    True -> Error(InvalidName)
    False ->
      case
        check_slug_codepoints(string.to_utf_codepoints(trimmed), True, False)
      {
        True -> Ok(trimmed)
        False -> Error(InvalidName)
      }
  }
}

fn check_slug_codepoints(
  cps: List(UtfCodepoint),
  at_start: Bool,
  prev_hyphen: Bool,
) -> Bool {
  case cps {
    [] -> !at_start && !prev_hyphen
    [cp, ..rest] -> {
      let n = string.utf_codepoint_to_int(cp)
      let is_lower = n >= 97 && n <= 122
      let is_digit = n >= 48 && n <= 57
      let is_hyphen = n == 45
      case is_lower || is_digit, is_hyphen {
        True, _ -> check_slug_codepoints(rest, False, False)
        _, True ->
          case at_start || prev_hyphen {
            True -> False
            False -> check_slug_codepoints(rest, False, True)
          }
        _, _ -> False
      }
    }
  }
}

/// Validate and normalize a Tier 1 description: trimmed, non-empty, control
/// characters and newlines collapsed to single spaces, max 1024 bytes.
pub fn validate_description(raw: String) -> Result(String, SkillError) {
  let collapsed = collapse_controls_and_ws(raw)
  case collapsed {
    "" -> Error(InvalidDescription)
    clean ->
      case bit_array.byte_size(<<clean:utf8>>) > max_description_bytes {
        True -> Error(DescriptionTooLong)
        False -> Ok(clean)
      }
  }
}

fn collapse_controls_and_ws(raw: String) -> String {
  raw
  |> string.to_utf_codepoints
  |> list.map(fn(cp) {
    let n = string.utf_codepoint_to_int(cp)
    case is_control_or_unicode_ws(n) {
      True -> " "
      False -> string.from_utf_codepoints([cp])
    }
  })
  |> string.concat
  |> collapse_spaces
  |> string.trim
}

fn is_control_or_unicode_ws(n: Int) -> Bool {
  n < 32
  || n == 127
  || n == 0x85
  || n == 0xA0
  || n == 0x1680
  || { n >= 0x2000 && n <= 0x200A }
  || n == 0x2028
  || n == 0x2029
  || n == 0x202F
  || n == 0x205F
  || n == 0x3000
}

fn collapse_spaces(s: String) -> String {
  s
  |> string.split(" ")
  |> list.filter(fn(part) { part != "" })
  |> string.join(" ")
}

/// Validate a skill body: trimmed, non-empty, and `<= max_bytes` UTF-8 bytes.
pub fn validate_body(
  raw: String,
  max_bytes: Int,
) -> Result(String, SkillError) {
  let trimmed = string.trim(raw)
  case trimmed {
    "" -> Error(InvalidBody)
    body ->
      case bit_array.byte_size(<<body:utf8>>) > max_bytes {
        True -> Error(BodyTooLarge(max_bytes))
        False -> Ok(body)
      }
  }
}

/// Validate a normalized relative POSIX file path for `read_skill(name, path)`.
/// Rejects empty paths, paths > 256 chars, leading/trailing slashes,
/// backslashes, control/whitespace/disallowed chars, empty segments (`//`),
/// `.` and `..` segments.
pub fn validate_rel_path(raw: String) -> Result(String, SkillError) {
  let len = string.length(raw)
  case
    len == 0
    || len > max_file_path_length
    || string.starts_with(raw, "/")
    || string.ends_with(raw, "/")
    || !all_safe_path_chars(raw)
  {
    True -> Error(InvalidPath)
    False -> {
      let segments = string.split(raw, on: "/")
      let bad_segment =
        list.any(segments, fn(seg) { seg == "" || seg == "." || seg == ".." })
      case bad_segment {
        True -> Error(InvalidPath)
        False -> Ok(raw)
      }
    }
  }
}

/// Validate a bundled `skill_file.path` for Postgres storage: `validate_rel_path`
/// plus rejecting `SKILL.md` (case-insensitive), which is reserved for the main
/// skill body.
pub fn validate_skill_file_path(raw: String) -> Result(String, SkillError) {
  use valid <- result.try(validate_rel_path(raw))
  case string.lowercase(valid) == "skill.md" {
    True -> Error(InvalidPath)
    False -> Ok(valid)
  }
}

/// Validate a bundled `skill_file.content` UTF-8 byte cap (preserves whitespace
/// and trailing newlines for scripts/templates).
pub fn validate_file_content(
  raw: String,
  max_bytes: Int,
) -> Result(String, SkillError) {
  case bit_array.byte_size(<<raw:utf8>>) > max_bytes {
    True -> Error(FileTooLarge(max_bytes))
    False -> Ok(raw)
  }
}

fn all_safe_path_chars(s: String) -> Bool {
  s
  |> string.to_utf_codepoints
  |> list.all(fn(cp) {
    let n = string.utf_codepoint_to_int(cp)
    // A-Z, a-z, 0-9, '.', '_', '-', '/'
    { n >= 65 && n <= 90 }
    || { n >= 97 && n <= 122 }
    || { n >= 48 && n <= 57 }
    || n == 46
    || n == 95
    || n == 45
    || n == 47
  })
}

/// Convert a DB `StoredSkillFile` row into a unified `SkillFileView`.
pub fn stored_file_to_view(row: StoredSkillFile) -> SkillFileView {
  SkillFileView(
    path: row.path,
    content: row.content,
    executable: row.executable,
    updated_at: Some(row.updated_at),
    read_only: False,
  )
}

// ---------------------------------------------------------------------------
// `agentskills.io` SKILL.md frontmatter parser & formatter (Phase 2)
// ---------------------------------------------------------------------------

/// Parse an `agentskills.io` `SKILL.md` document (YAML frontmatter delimited
/// by `---` lines + markdown body) into `SkillParams`.
///
/// Extracts `name` and `description` (supporting unquoted, single-quoted,
/// double-quoted, and YAML folded/literal block scalars `>` / `|`). Unknown
/// frontmatter fields (`license`, `compatibility`, `metadata`, `allowed-tools`)
/// are ignored cleanly.
pub fn parse_skill_md(raw: String) -> Result(SkillParams, String) {
  let normalized = string.replace(raw, "\r\n", "\n")
  let lines = string.split(normalized, on: "\n")
  case lines {
    [first, ..rest] ->
      case string.trim_end(first) == "---" {
        False ->
          Error("SKILL.md must start with YAML frontmatter delimited by '---'")
        True ->
          case split_frontmatter_lines(rest, []) {
            Error(Nil) ->
              Error("SKILL.md frontmatter is missing closing '---' delimiter")
            Ok(#(fm_lines, body_lines)) -> {
              use fields <- result.try(parse_frontmatter_fields(fm_lines))
              use name <- result.try(
                dict.get(fields, "name")
                |> result.replace_error(
                  "SKILL.md frontmatter is missing required 'name' field",
                ),
              )
              use description <- result.try(
                dict.get(fields, "description")
                |> result.replace_error(
                  "SKILL.md frontmatter is missing required 'description' field",
                ),
              )
              let body = string.join(body_lines, "\n") |> string.trim
              Ok(SkillParams(name: name, description: description, body: body))
            }
          }
      }
    [] -> Error("SKILL.md is empty")
  }
}

fn split_frontmatter_lines(
  lines: List(String),
  acc: List(String),
) -> Result(#(List(String), List(String)), Nil) {
  case lines {
    [] -> Error(Nil)
    [line, ..rest] ->
      case string.trim_end(line) == "---" {
        True -> Ok(#(list.reverse(acc), rest))
        False -> split_frontmatter_lines(rest, [line, ..acc])
      }
  }
}

fn parse_frontmatter_fields(
  lines: List(String),
) -> Result(dict.Dict(String, String), String) {
  parse_fm_loop(lines, dict.new())
}

fn parse_fm_loop(
  lines: List(String),
  acc: dict.Dict(String, String),
) -> Result(dict.Dict(String, String), String) {
  case lines {
    [] -> Ok(acc)
    [line, ..rest] -> {
      let trimmed = string.trim(line)
      // Skip blank lines, comments, and indented lines (nested YAML maps/lists).
      case
        trimmed == ""
        || string.starts_with(trimmed, "#")
        || string.starts_with(line, " ")
        || string.starts_with(line, "\t")
      {
        True -> parse_fm_loop(rest, acc)
        False ->
          case string.split_once(line, on: ":") {
            Error(Nil) -> parse_fm_loop(rest, acc)
            Ok(#(raw_key, raw_val)) -> {
              let key = string.trim(raw_key)
              let val_trimmed = string.trim(raw_val)
              case
                val_trimmed == ">"
                || val_trimmed == ">-"
                || val_trimmed == "|"
                || val_trimmed == "|-"
              {
                True -> {
                  let #(block_lines, remaining) = take_indented(rest, [])
                  let joined = case string.starts_with(val_trimmed, "|") {
                    True -> string.join(block_lines, "\n")
                    False -> string.join(block_lines, " ")
                  }
                  parse_fm_loop(
                    remaining,
                    dict.insert(acc, key, string.trim(joined)),
                  )
                }
                False ->
                  case
                    val_trimmed != ""
                    && !string.starts_with(val_trimmed, "\"")
                    && !string.starts_with(val_trimmed, "'")
                  {
                    True -> {
                      // Fold any indented continuation lines into a plain scalar.
                      let #(cont_lines, remaining) = take_indented(rest, [])
                      let non_empty_cont =
                        list.filter(cont_lines, fn(l) { l != "" })
                      let combined = case non_empty_cont {
                        [] -> val_trimmed
                        more -> val_trimmed <> " " <> string.join(more, " ")
                      }
                      parse_fm_loop(remaining, dict.insert(acc, key, combined))
                    }
                    False ->
                      case unquote_yaml_scalar(val_trimmed) {
                        Ok(val) ->
                          parse_fm_loop(rest, dict.insert(acc, key, val))
                        Error(reason) ->
                          Error(
                            "SKILL.md frontmatter field '"
                            <> key
                            <> "': "
                            <> reason,
                          )
                      }
                  }
              }
            }
          }
      }
    }
  }
}

fn take_indented(
  lines: List(String),
  acc: List(String),
) -> #(List(String), List(String)) {
  case lines {
    [] -> #(list.reverse(acc), [])
    [line, ..rest] ->
      case
        string.starts_with(line, " ")
        || string.starts_with(line, "\t")
        || string.trim(line) == ""
      {
        True -> take_indented(rest, [string.trim(line), ..acc])
        False -> #(list.reverse(acc), lines)
      }
  }
}

fn unquote_yaml_scalar(raw: String) -> Result(String, String) {
  let len = string.length(raw)
  case string.starts_with(raw, "\"") {
    True ->
      case len >= 2 && string.ends_with(raw, "\"") {
        True ->
          raw
          |> string.slice(at_index: 1, length: len - 2)
          |> unescape_double_quoted
          |> Ok
        False -> Error("unterminated double-quoted string")
      }
    False ->
      case string.starts_with(raw, "'") {
        True ->
          case len >= 2 && string.ends_with(raw, "'") {
            True ->
              raw
              |> string.slice(at_index: 1, length: len - 2)
              |> string.replace("''", "'")
              |> Ok
            False -> Error("unterminated single-quoted string")
          }
        False -> Ok(raw)
      }
  }
}

fn unescape_double_quoted(s: String) -> String {
  unescape_loop(string.to_graphemes(s), [])
}

fn unescape_loop(chars: List(String), acc: List(String)) -> String {
  case chars {
    [] -> acc |> list.reverse |> string.concat
    ["\\", "n", ..rest] -> unescape_loop(rest, ["\n", ..acc])
    ["\\", "t", ..rest] -> unescape_loop(rest, ["\t", ..acc])
    ["\\", "\"", ..rest] -> unescape_loop(rest, ["\"", ..acc])
    ["\\", "\\", ..rest] -> unescape_loop(rest, ["\\", ..acc])
    [ch, ..rest] -> unescape_loop(rest, [ch, ..acc])
  }
}

/// Format a skill as a standard `agentskills.io` `SKILL.md` document.
pub fn format_skill_md(
  name: String,
  description: String,
  body: String,
) -> String {
  "---\n"
  <> "name: "
  <> name
  <> "\n"
  <> "description: "
  <> quote_yaml_scalar(description)
  <> "\n"
  <> "---\n\n"
  <> string.trim_end(body)
  <> "\n"
}

fn quote_yaml_scalar(s: String) -> String {
  let escaped =
    s
    |> string.replace("\\", "\\\\")
    |> string.replace("\"", "\\\"")
    |> string.replace("\n", "\\n")
  "\"" <> escaped <> "\""
}

/// Validate and build a new `StoredSkill` row from create parameters.
pub fn to_row(
  id: String,
  params: SkillParams,
  max_bytes: Int,
  now: Int,
) -> Result(StoredSkill, SkillError) {
  use name <- result.try(validate_name(params.name))
  use description <- result.try(validate_description(params.description))
  use body <- result.try(validate_body(params.body, max_bytes))
  Ok(StoredSkill(
    id: id,
    name: name,
    description: description,
    body: body,
    bot_count: 0,
    created_at: now,
    updated_at: now,
  ))
}

/// Validate and apply a partial `SkillUpdate` onto an existing `StoredSkill`.
pub fn apply_update(
  existing: StoredSkill,
  patch: SkillUpdate,
  max_bytes: Int,
  now: Int,
) -> Result(StoredSkill, SkillError) {
  use name <- result.try(case patch.name {
    None -> Ok(existing.name)
    Some(raw) -> validate_name(raw)
  })
  use description <- result.try(case patch.description {
    None -> Ok(existing.description)
    Some(raw) -> validate_description(raw)
  })
  use body <- result.try(case patch.body {
    None -> Ok(existing.body)
    Some(raw) -> validate_body(raw, max_bytes)
  })
  Ok(
    StoredSkill(
      ..existing,
      name: name,
      description: description,
      body: body,
      updated_at: now,
    ),
  )
}

/// Convert a DB `StoredSkill` into a unified `SkillView`.
pub fn stored_to_view(row: StoredSkill) -> SkillView {
  SkillView(
    id: row.id,
    source: Db,
    read_only: False,
    name: row.name,
    description: row.description,
    body: row.body,
    bot_count: row.bot_count,
    created_at: Some(row.created_at),
    updated_at: Some(row.updated_at),
  )
}

// ---------------------------------------------------------------------------
// Tier 1 `<available_skills>` formatting
// ---------------------------------------------------------------------------

/// XML-escape `&`, `<`, and `>` so a skill description can never close
/// `</available_skills>` prematurely.
pub fn xml_escape(text: String) -> String {
  text
  |> string.replace("&", "&amp;")
  |> string.replace("<", "&lt;")
  |> string.replace(">", "&gt;")
}

/// Format the deterministic Tier 1 `<available_skills>` catalog block for a
/// non-empty list of `#(name, description)` pairs, sorted ascending by `name`.
/// Returns `""` for an empty list.
pub fn format_available_skills(skills: List(#(String, String))) -> String {
  case skills {
    [] -> ""
    _ -> {
      let lines =
        skills
        |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
        |> list.map(fn(entry) {
          let #(name, desc) = entry
          let clean_desc = collapse_controls_and_ws(desc)
          "- `" <> name <> "`: " <> xml_escape(clean_desc)
        })
      "<available_skills>\n"
      <> "The following skills are available via the `read_skill` tool. When a"
      <> " user request matches a skill's description, call `read_skill` with"
      <> " its exact name to load the full instructions before proceeding.\n"
      <> string.join(lines, "\n")
      <> "\n</available_skills>"
    }
  }
}

/// Append the deterministic Tier 1 `<available_skills>` block onto a resolved
/// `base_prompt`. When `skills` is empty, returns `base_prompt` verbatim
/// (zero byte change — KV-cache contract).
pub fn append_available_skills(
  base_prompt: String,
  skills: List(#(String, String)),
) -> String {
  case format_available_skills(skills) {
    "" -> base_prompt
    block ->
      case base_prompt {
        "" -> block
        _ -> base_prompt <> "\n\n" <> block
      }
  }
}

// ---------------------------------------------------------------------------
// Tier 2/3 output formatting & caps
// ---------------------------------------------------------------------------

/// Cap `text` to at most `max_bytes` UTF-8 bytes without splitting a
/// multi-byte codepoint.
pub fn truncate_utf8_bytes(text: String, max_bytes: Int) -> String {
  case max_bytes <= 0 {
    True -> ""
    False ->
      case bit_array.byte_size(<<text:utf8>>) <= max_bytes {
        True -> text
        False -> {
          let #(kept, _) =
            text
            |> string.to_utf_codepoints
            |> list.fold(#([], 0), fn(acc, cp) {
              let #(cps, used) = acc
              let s = string.from_utf_codepoints([cp])
              let sz = bit_array.byte_size(<<s:utf8>>)
              case used + sz <= max_bytes {
                True -> #([cp, ..cps], used + sz)
                False -> #(cps, max_bytes + 1)
              }
            })
          kept |> list.reverse |> string.from_utf_codepoints
        }
      }
  }
}

/// Format a skill body (capped at `max_body_bytes`) plus an optional
/// `Bundled files:` footer under its own separate 4 KiB budget.
pub fn format_body_with_files(
  body: String,
  bundled_files: List(String),
  max_body_bytes: Int,
) -> String {
  format_body_with_files_and_hint(body, bundled_files, max_body_bytes, None)
}

/// Like `format_body_with_files`, appending a read-only workspace mount hint
/// (`docs/plans/skills.md`, Phase 3) when `bundled_files` is non-empty and
/// `mounted_hint` is `Some(line)`.
pub fn format_body_with_files_and_hint(
  body: String,
  bundled_files: List(String),
  max_body_bytes: Int,
  mounted_hint: Option(String),
) -> String {
  let capped_body = truncate_utf8_bytes(body, max_body_bytes)
  case bundled_files {
    [] -> capped_body
    files -> {
      let sorted = list.sort(files, string.compare)
      let footer =
        format_bundled_files_footer(sorted, bundled_files_footer_max_bytes)
      let with_footer = case footer {
        "" -> capped_body
        f -> capped_body <> "\n\n" <> f
      }
      case mounted_hint {
        None -> with_footer
        Some(hint) -> with_footer <> "\n" <> hint
      }
    }
  }
}

fn format_bundled_files_footer(
  files: List(String),
  budget_bytes: Int,
) -> String {
  let header = "Bundled files:"
  let header_bytes = bit_array.byte_size(<<header:utf8>>)
  let total = list.length(files)
  let #(lines, included) =
    fit_file_lines(files, total, header_bytes, budget_bytes, [], 0)
  case lines {
    [] ->
      case total > 0 {
        True -> header <> "\n... and " <> int.to_string(total) <> " more"
        False -> ""
      }
    _ -> {
      let remaining = total - included
      let body = string.join(list.reverse(lines), "\n")
      case remaining > 0 {
        True ->
          header
          <> "\n"
          <> body
          <> "\n... and "
          <> int.to_string(remaining)
          <> " more"
        False -> header <> "\n" <> body
      }
    }
  }
}

fn fit_file_lines(
  rest: List(String),
  total: Int,
  used_bytes: Int,
  budget_bytes: Int,
  acc: List(String),
  included: Int,
) -> #(List(String), Int) {
  case rest {
    [] -> #(acc, included)
    [path, ..tail] -> {
      let line = "- " <> path
      let line_bytes = 1 + bit_array.byte_size(<<line:utf8>>)
      let remaining_after = total - included - 1
      let reserve = case remaining_after > 0 {
        True -> {
          let suffix = "\n... and " <> int.to_string(remaining_after) <> " more"
          bit_array.byte_size(<<suffix:utf8>>)
        }
        False -> 0
      }
      case used_bytes + line_bytes + reserve <= budget_bytes {
        True ->
          fit_file_lines(
            tail,
            total,
            used_bytes + line_bytes,
            budget_bytes,
            [line, ..acc],
            included + 1,
          )
        False -> #(acc, included)
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Thread creation resolution & SkillLoader builder
// ---------------------------------------------------------------------------

/// Resolve the frozen `ThreadSkill` bindings, `#(name, description)` Tier 1
/// pairs, and any valid-syntax refs that were absent from the live catalog
/// (for diagnostics). Malformed refs in `selected_refs` fail loudly.
///
/// Precedence rules (`docs/plans/skills.md` §5a):
/// - Built-in names are reserved and never shadowed.
/// - `db` shadows `disk` if the same slug exists in both (for both `all` and
///   `selected`, keeping `<available_skills>` and `thread_skill (thread_id,
///   name)` deterministic even if a DB skill was later renamed to match a
///   selected disk skill).
/// - Output is sorted ascending by `name`.
pub fn resolve_for_thread(
  mode_all: Bool,
  selected_refs: List(String),
  db_skills: List(StoredSkill),
  static_sources: List(SkillSource),
) -> Result(#(List(ThreadSkill), List(#(String, String)), List(String)), String) {
  let static_summaries =
    static_sources
    |> list.flat_map(fn(src) { src.list() })

  let resolved_candidates = case mode_all {
    True -> {
      let db_entries =
        list.map(db_skills, fn(s) {
          #(s.name, s.description, DbBinding(Some(s.id)), 1)
        })
      let static_entries =
        list.map(static_summaries, fn(s) {
          let #(binding, prio) = case s.source {
            Builtin -> #(BuiltinBinding(s.name), 0)
            Disk -> #(DiskBinding(s.name), 2)
            Db -> #(DbBinding(None), 1)
          }
          #(s.name, s.description, binding, prio)
        })
      Ok(#(list.append(db_entries, static_entries), []))
    }
    False -> {
      let db_by_id =
        list.fold(db_skills, dict.new(), fn(acc, s) {
          dict.insert(acc, s.id, s)
        })
      let static_by_key =
        list.fold(static_summaries, dict.new(), fn(acc, s) {
          dict.insert(acc, #(s.source, s.name), s)
        })
      list.try_fold(selected_refs, #([], []), fn(acc, ref_str) {
        let #(found, missing) = acc
        case parse_ref(ref_str) {
          Error(reason) -> Error(reason)
          Ok(DbRef(id)) ->
            case dict.get(db_by_id, id) {
              Ok(s) ->
                Ok(#(
                  [#(s.name, s.description, DbBinding(Some(s.id)), 1), ..found],
                  missing,
                ))
              Error(Nil) -> Ok(#(found, [ref_str, ..missing]))
            }
          Ok(StaticRef(src, name)) ->
            case dict.get(static_by_key, #(src, name)) {
              Ok(s) -> {
                let #(binding, prio) = case src {
                  Builtin -> #(BuiltinBinding(s.name), 0)
                  Disk -> #(DiskBinding(s.name), 2)
                  Db -> #(DbBinding(None), 1)
                }
                Ok(#(
                  [#(s.name, s.description, binding, prio), ..found],
                  missing,
                ))
              }
              Error(Nil) -> Ok(#(found, [ref_str, ..missing]))
            }
        }
      })
      |> result.map(fn(pair) { #(list.reverse(pair.0), list.reverse(pair.1)) })
    }
  }

  use #(candidates, missing_refs) <- result.try(resolved_candidates)

  // Deduplicate by name keeping lowest priority number (0=builtin < 1=db < 2=disk).
  let deduped =
    list.fold(candidates, dict.new(), fn(acc, entry) {
      let #(name, _desc, _binding, prio) = entry
      case dict.get(acc, name) {
        Error(Nil) -> dict.insert(acc, name, entry)
        Ok(#(_, _, _, existing_prio)) ->
          case prio < existing_prio {
            True -> dict.insert(acc, name, entry)
            False -> acc
          }
      }
    })
    |> dict.values
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })

  let bindings =
    list.map(deduped, fn(entry) {
      let #(name, _desc, binding, _prio) = entry
      ThreadSkill(name: name, binding: binding)
    })
  let tier1 =
    list.map(deduped, fn(entry) {
      let #(name, desc, _binding, _prio) = entry
      #(name, desc)
    })
  Ok(#(bindings, tier1, missing_refs))
}

/// Build the per-thread `SkillLoader` injected into `tools.ToolCtx.skills`.
/// Authorizes `read_skill` strictly to the frozen `bindings` on this thread.
pub fn build_loader(
  bindings: List(ThreadSkill),
  db_reader: DbSkillReader,
  static_sources: List(SkillSource),
  max_bytes: Int,
) -> SkillLoader {
  build_loader_with_staging(
    bindings,
    db_reader,
    static_sources,
    max_bytes,
    None,
  )
}

/// Where staged DB `skill_file` rows are exposed read-only inside local `bash`
/// (`docs/plans/skills.md`, Phase 3).
pub type ScriptsMount {
  /// Bubblewrap bind-mounts the staged directory at `/skills` and exports
  /// `NEXUS_SKILLS_DIR=/skills`.
  BwrapMounted
  /// `nono` and unsandboxed backends expose the staged directory via an env
  /// var / path prefix (e.g. `"$NEXUS_SKILLS_DIR"`).
  PathPrefix(String)
}

/// Like `build_loader`, with an optional `scripts_mount` describing where
/// staged DB `skill_file` rows are mounted read-only in local `bash`
/// (`Some(BwrapMounted)` for `bwrap`, `Some(PathPrefix("$NEXUS_SKILLS_DIR"))`
/// for `nono` / `none`, `None` for workspace-less threads). Only DB skills
/// with bundled files include the hint.
pub fn build_loader_with_staging(
  bindings: List(ThreadSkill),
  db_reader: DbSkillReader,
  static_sources: List(SkillSource),
  max_bytes: Int,
  scripts_mount: Option(ScriptsMount),
) -> SkillLoader {
  let sorted = list.sort(bindings, fn(a, b) { string.compare(a.name, b.name) })
  let names = list.map(sorted, fn(b) { b.name })
  let by_name =
    list.fold(sorted, dict.new(), fn(acc, b) {
      dict.insert(acc, b.name, b.binding)
    })
  let read_fn = fn(name: String, path: Option(String)) -> Result(String, String) {
    let trimmed_name = string.trim(name)
    case dict.get(by_name, trimmed_name) {
      Error(Nil) ->
        case names {
          [] -> Error("no skills are attached to this thread")
          _ ->
            Error(
              "unknown skill \""
              <> trimmed_name
              <> "\". available skills: "
              <> string.join(names, ", "),
            )
        }
      Ok(DbBinding(None)) ->
        Error("skill \"" <> trimmed_name <> "\" is no longer available")
      Ok(DbBinding(Some(skill_id))) ->
        case path {
          Some(raw_path) ->
            case validate_rel_path(raw_path) {
              Error(err) -> Error(describe(err))
              Ok(valid_path) ->
                case db_reader.get_file(skill_id, valid_path) {
                  Ok(file) -> Ok(truncate_utf8_bytes(file.content, max_bytes))
                  Error(file_err) ->
                    case string.starts_with(file_err, "no stored skill file ") {
                      False ->
                        Error(
                          "skill \""
                          <> trimmed_name
                          <> "\" could not read file \""
                          <> valid_path
                          <> "\": "
                          <> file_err,
                        )
                      True ->
                        case db_reader.get_skill(skill_id) {
                          Error(_) ->
                            Error(
                              "skill \""
                              <> trimmed_name
                              <> "\" is no longer available",
                            )
                          Ok(_) ->
                            case db_reader.list_file_paths(skill_id) {
                              Ok([_, ..] as paths) ->
                                Error(
                                  "skill \""
                                  <> trimmed_name
                                  <> "\" has no file at \""
                                  <> valid_path
                                  <> "\". available files: "
                                  <> string.join(
                                    list.sort(paths, string.compare),
                                    ", ",
                                  ),
                                )
                              Ok([]) ->
                                Error(
                                  "skill \""
                                  <> trimmed_name
                                  <> "\" has no file at \""
                                  <> valid_path
                                  <> "\"",
                                )
                              Error(list_err) ->
                                Error(
                                  "skill \""
                                  <> trimmed_name
                                  <> "\" could not list bundled files: "
                                  <> list_err,
                                )
                            }
                        }
                    }
                }
            }
          None ->
            case db_reader.get_skill(skill_id) {
              Ok(row) ->
                case db_reader.list_file_paths(skill_id) {
                  Ok(paths) -> {
                    let hint = case scripts_mount {
                      None -> None
                      Some(BwrapMounted) ->
                        Some(
                          "Scripts and bundled files are available read-only under /skills/"
                          <> trimmed_name
                          <> "/ (also $NEXUS_SKILLS_DIR/"
                          <> trimmed_name
                          <> "/).",
                        )
                      Some(PathPrefix(prefix)) ->
                        Some(
                          "Scripts and bundled files are available read-only under "
                          <> prefix
                          <> "/"
                          <> trimmed_name
                          <> "/.",
                        )
                    }
                    Ok(format_body_with_files_and_hint(
                      row.body,
                      paths,
                      max_bytes,
                      hint,
                    ))
                  }
                  Error(list_err) ->
                    Error(
                      "skill \""
                      <> trimmed_name
                      <> "\" could not list bundled files: "
                      <> list_err,
                    )
                }
              Error(_) ->
                Error("skill \"" <> trimmed_name <> "\" is no longer available")
            }
        }
      Ok(BuiltinBinding(static_name)) ->
        read_from_static_sources(
          static_sources,
          Builtin,
          trimmed_name,
          static_name,
          path,
          max_bytes,
        )
      Ok(DiskBinding(static_name)) ->
        read_from_static_sources(
          static_sources,
          Disk,
          trimmed_name,
          static_name,
          path,
          max_bytes,
        )
    }
  }
  SkillLoader(read: read_fn, names: names)
}

fn read_from_static_sources(
  sources: List(SkillSource),
  kind: SkillSourceKind,
  frozen_name: String,
  static_name: String,
  path: Option(String),
  max_bytes: Int,
) -> Result(String, String) {
  case list.find(sources, fn(s) { s.kind == kind }) {
    Error(Nil) ->
      Error("skill \"" <> frozen_name <> "\" is no longer available")
    Ok(source) ->
      case path {
        Some(raw_path) ->
          case validate_rel_path(raw_path) {
            Error(err) -> Error(describe(err))
            Ok(valid_path) ->
              case source.read(static_name, Some(valid_path), max_bytes) {
                Ok(SkillFileContent(content)) ->
                  Ok(truncate_utf8_bytes(content, max_bytes))
                Ok(SkillBody(body, files)) ->
                  Ok(format_body_with_files(body, files, max_bytes))
                Error(reason) -> Error(reason)
              }
          }
        None ->
          case source.read(static_name, None, max_bytes) {
            Ok(SkillBody(body, files)) ->
              Ok(format_body_with_files(body, files, max_bytes))
            Ok(SkillFileContent(content)) ->
              Ok(truncate_utf8_bytes(content, max_bytes))
            Error(reason) -> Error(reason)
          }
      }
  }
}
