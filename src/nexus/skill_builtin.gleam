//// Built-in read-only `SkillSource` (`docs/plans/skills.md` §5a): exposes
//// curated Nexus self-knowledge docs packaged under `priv/docs/` as the
//// built-in `"nexus"` skill.
////
//// Security & confinement invariants:
//// - Every relative path is validated through `skill.validate_rel_path`
////   (normalized relative POSIX path, no `..`, no leading `/`, no controls).
//// - Requested files are allowlisted against the indexed markdown files
////   discovered under `priv/docs/`.
//// - All reads go through `nexus_env_ffi:read_confined/3`, enforcing both
////   lexical and symlink-safe root confinement and capping bytes WHILE
////   READING at `max_bytes`.
//// - `list_dir_confined/3` is used for directory discovery so symlinks
////   escaping `priv/docs/` are never followed.

import gleam/erlang/application
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import nexus/skill.{
  type SkillReadResult, type SkillSource, type SkillSummary, Builtin, SkillBody,
  SkillFileContent, SkillSource, SkillSummary,
}

/// The reserved built-in self-knowledge skill name.
pub const nexus_skill_name = "nexus"

/// Tier 1 description for the built-in `"nexus"` skill.
pub const nexus_skill_description =
  "Self-knowledge guide for Nexus: bots, skills, channels, projects, workspaces, remote nodes, plugins/MCP, compaction, and configuration."

/// Default `SkillSource` backed by this package's `priv/docs/` directory.
pub fn builtin_source() -> SkillSource {
  let root = resolve_priv_docs_dir()
  from_docs_dir(root)
}

/// Construct a built-in `SkillSource` over a caller-specified docs directory
/// (used by `builtin_source()` and by unit tests to test confinement,
/// symlink rejection, and byte caps against temp directories).
pub fn from_docs_dir(docs_dir: String) -> SkillSource {
  let indexed_files = discover_docs_files(docs_dir)
  let has_index = list.contains(indexed_files, "INDEX.md")
  let bundled_files =
    indexed_files
    |> list.filter(fn(path) { path != "INDEX.md" })
    |> list.sort(string.compare)

  SkillSource(
    kind: Builtin,
    list: fn() -> List(SkillSummary) {
      case has_index {
        True -> [
          SkillSummary(
            source: Builtin,
            name: nexus_skill_name,
            description: nexus_skill_description,
          ),
        ]
        False -> []
      }
    },
    read: fn(name: String, path: Option(String), max_bytes: Int) -> Result(
      SkillReadResult,
      String,
    ) {
      case name == nexus_skill_name && has_index {
        False -> Error("skill \"" <> name <> "\" is no longer available")
        True ->
          case path {
            None ->
              case read_confined_file(docs_dir, "INDEX.md", max_bytes) {
                Ok(body) ->
                  Ok(SkillBody(body: body, bundled_files: bundled_files))
                Error(_) ->
                  Error("skill \"" <> name <> "\" is no longer available")
              }
            Some(raw_path) ->
              case skill.validate_rel_path(raw_path) {
                Error(err) -> Error(skill.describe(err))
                Ok(rel_path) ->
                  case list.contains(bundled_files, rel_path) {
                    False ->
                      Error(
                        "skill \""
                        <> name
                        <> "\" has no file at \""
                        <> rel_path
                        <> "\". available files: "
                        <> string.join(bundled_files, ", "),
                      )
                    True ->
                      case read_confined_file(docs_dir, rel_path, max_bytes) {
                        Ok(content) -> Ok(SkillFileContent(content: content))
                        Error(_) ->
                          Error(
                            "skill \""
                            <> name
                            <> "\" could not read file at \""
                            <> rel_path
                            <> "\"",
                          )
                      }
                  }
              }
          }
      }
    },
  )
}

fn resolve_priv_docs_dir() -> String {
  case application.priv_directory("nexus") {
    Ok(priv) -> priv <> "/docs"
    Error(_) -> "priv/docs"
  }
}

/// Walk `docs_dir` safely using `list_dir_confined`, collecting regular
/// `.md` files as normalized relative POSIX paths. Symlinks escaping
/// `docs_dir` are never followed.
fn discover_docs_files(docs_dir: String) -> List(String) {
  walk_dir(docs_dir, "", 4)
  |> list.sort(string.compare)
}

fn walk_dir(root: String, rel: String, depth: Int) -> List(String) {
  case depth <= 0 {
    True -> []
    False -> {
      let target = case rel {
        "" -> root
        _ -> root <> "/" <> rel
      }
      case ffi_list_dir_confined(root, target, 256) {
        Error(_) -> []
        Ok(#(entries, _truncated)) ->
          list.flat_map(entries, fn(entry) {
            let #(name, is_dir) = entry
            let child_rel = case rel {
              "" -> name
              _ -> rel <> "/" <> name
            }
            case skill.validate_rel_path(child_rel) {
              Error(_) -> []
              Ok(valid_rel) ->
                case is_dir {
                  True -> walk_dir(root, valid_rel, depth - 1)
                  False ->
                    case string.ends_with(valid_rel, ".md") {
                      True -> [valid_rel]
                      False -> []
                    }
                }
            }
          })
      }
    }
  }
}

fn read_confined_file(
  docs_dir: String,
  rel_path: String,
  max_bytes: Int,
) -> Result(String, Nil) {
  let target = docs_dir <> "/" <> rel_path
  case ffi_read_confined(docs_dir, target, max_bytes) {
    Error(_) -> Error(Nil)
    Ok(#(bytes, _truncated)) -> Ok(ffi_to_text_lossy(bytes))
  }
}

/// Opaque error type returned by `nexus_env_ffi` confined FS helpers.
type FsError

@external(erlang, "nexus_env_ffi", "read_confined")
fn ffi_read_confined(
  root_dir: String,
  lex_path: String,
  max_bytes: Int,
) -> Result(#(BitArray, Bool), FsError)

@external(erlang, "nexus_env_ffi", "list_dir_confined")
fn ffi_list_dir_confined(
  root_dir: String,
  lex_path: String,
  cap: Int,
) -> Result(#(List(#(String, Bool)), Int), FsError)

@external(erlang, "nexus_env_ffi", "to_text_lossy")
fn ffi_to_text_lossy(bytes: BitArray) -> String
