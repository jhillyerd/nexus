//// Lazy read-only workspace staging for bundled skill files and executable
//// scripts (`docs/plans/skills.md`, Phase 3).
////
//// When a thread with a local workspace runs `bash` and has at least one bound
//// Postgres skill with `skill_file` rows, this module:
////
//// 1. Persists a managed `kind = 'skill'` row in `workspace` via
////    `ensure_skill_workspace` BEFORE touching disk (crash-safe GC: thread
////    delete/prune tombstones it atomically and boot sweep cleans up).
//// 2. Materializes every bound DB skill's `skill_file` rows under
////    `<workspace_root>/skills/<thread_id>/<skill_name>/<rel_path>` using
////    atomic write-temp + `chmod` (`0o555` executable / `0o444` non-executable)
////    + `rename` so concurrent runs never observe half-written files and
////    re-staging over read-only files never hits `EACCES`.
//// 3. Prunes any previously staged files no longer present in the skill's
////    `skill_file` rows (ignoring in-flight `*.tmp` files).
////
//// Threads with zero bound DB skill files return `Ok(None)` without creating a
//// `workspace` row, directory, or sandbox mount.

import filepath
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import nexus/skill
import nexus/store
import nexus/workspace/gc as workspace_gc
import simplifile

@external(erlang, "nexus_env_ffi", "unique_id")
fn ffi_unique_id() -> String

/// Narrow store/clock dependencies for `stage_thread_skills` so per-thread
/// closures never capture registry actors or config structs.
pub type StageDeps {
  StageDeps(
    ensure_skill_workspace: fn(String, String, String, Int) ->
      Result(store.SkillWorkspaceRef, store.StoreError),
    list_skill_files: fn(String) ->
      Result(List(skill.StoredSkillFile), store.StoreError),
    now: fn() -> Int,
  )
}

/// Lazily materialize all bundled `skill_file` rows for `bindings` into
/// `<workspace_root>/skills/<thread_id>/<skill_name>/...`.
///
/// Returns `Ok(None)` when no bound DB skill has bundled files, `Ok(Some(dir))`
/// with the absolute staged directory path to mount read-only, or `Error(msg)`
/// on store/validation/filesystem failure.
pub fn stage_thread_skills(
  deps: StageDeps,
  workspace_root: String,
  thread_id: String,
  bindings: List(skill.ThreadSkill),
) -> Result(Option(String), String) {
  let db_bindings =
    list.filter_map(bindings, fn(b) {
      case b.binding {
        skill.DbBinding(Some(skill_id)) -> Ok(#(b.name, skill_id))
        _ -> Error(Nil)
      }
    })
  case db_bindings {
    [] -> Ok(None)
    _ -> {
      use skill_files <- result.try(
        collect_skill_files(deps.list_skill_files, db_bindings, []),
      )
      case skill_files {
        [] -> Ok(None)
        _ -> {
          let rel_path = "skills/" <> thread_id
          // Validate target path lexically before persisting the workspace row.
          use _ <- result.try(workspace_gc.safe_target_path(
            workspace_root,
            rel_path,
          ))
          use ws_ref <- result.try(
            deps.ensure_skill_workspace(
              thread_id,
              workspace_root,
              rel_path,
              deps.now(),
            )
            |> result.map_error(fn(err) {
              "skill staging: failed to register workspace: " <> err
            }),
          )
          use staged_dir <- result.try(workspace_gc.safe_target_path(
            ws_ref.root,
            ws_ref.rel_path,
          ))
          use Nil <- result.try(
            simplifile.create_directory_all(staged_dir)
            |> result.map_error(fn(err) {
              "skill staging: failed to create "
              <> staged_dir
              <> ": "
              <> simplifile.describe_error(err)
            }),
          )
          use written <- result.try(materialize_all(
            staged_dir,
            skill_files,
            set.new(),
          ))
          let _ = prune_stale_files(staged_dir, written)
          Ok(Some(staged_dir))
        }
      }
    }
  }
}

fn collect_skill_files(
  list_files: fn(String) -> Result(List(skill.StoredSkillFile), String),
  rest: List(#(String, String)),
  acc: List(#(String, List(skill.StoredSkillFile))),
) -> Result(List(#(String, List(skill.StoredSkillFile))), String) {
  case rest {
    [] -> Ok(list.reverse(acc))
    [#(skill_name, skill_id), ..tail] ->
      case list_files(skill_id) {
        Error(err) ->
          Error("skill staging failed for \"" <> skill_name <> "\": " <> err)
        Ok([]) -> collect_skill_files(list_files, tail, acc)
        Ok(files) ->
          collect_skill_files(list_files, tail, [#(skill_name, files), ..acc])
      }
  }
}

fn materialize_all(
  staged_dir: String,
  skills: List(#(String, List(skill.StoredSkillFile))),
  written: set.Set(String),
) -> Result(set.Set(String), String) {
  case skills {
    [] -> Ok(written)
    [#(skill_name, files), ..rest] -> {
      use valid_name <- result.try(
        skill.validate_name(skill_name)
        |> result.map_error(fn(err) {
          "skill staging: invalid skill name \""
          <> skill_name
          <> "\": "
          <> skill.describe(err)
        }),
      )
      use next_written <- result.try(materialize_skill_files(
        staged_dir,
        valid_name,
        files,
        written,
      ))
      materialize_all(staged_dir, rest, next_written)
    }
  }
}

fn materialize_skill_files(
  staged_dir: String,
  skill_name: String,
  files: List(skill.StoredSkillFile),
  written: set.Set(String),
) -> Result(set.Set(String), String) {
  case files {
    [] -> Ok(written)
    [file, ..rest] -> {
      use valid_rel <- result.try(
        skill.validate_rel_path(file.path)
        |> result.map_error(fn(err) {
          "skill staging: invalid file path \""
          <> file.path
          <> "\": "
          <> skill.describe(err)
        }),
      )
      let rel = filepath.join(skill_name, valid_rel)
      use target <- result.try(workspace_gc.safe_target_path(staged_dir, rel))
      let parent = filepath.directory_name(target)
      use Nil <- result.try(
        simplifile.create_directory_all(parent)
        |> result.map_error(fn(err) {
          "skill staging: failed to create dir "
          <> parent
          <> ": "
          <> simplifile.describe_error(err)
        }),
      )
      use Nil <- result.try(write_atomic_readonly(
        target,
        file.content,
        file.executable,
      ))
      materialize_skill_files(
        staged_dir,
        skill_name,
        rest,
        set.insert(written, target),
      )
    }
  }
}

fn write_atomic_readonly(
  target: String,
  content: String,
  executable: Bool,
) -> Result(Nil, String) {
  let tmp_path = target <> "." <> ffi_unique_id() <> ".tmp"
  let mode = case executable {
    True -> 0o555
    False -> 0o444
  }
  case simplifile.write(tmp_path, content) {
    Error(err) ->
      Error(
        "skill staging: failed to write "
        <> target
        <> ": "
        <> simplifile.describe_error(err),
      )
    Ok(Nil) ->
      case simplifile.set_permissions_octal(tmp_path, mode) {
        Error(err) -> {
          let _ = simplifile.delete(tmp_path)
          Error(
            "skill staging: failed to chmod "
            <> target
            <> ": "
            <> simplifile.describe_error(err),
          )
        }
        Ok(Nil) ->
          case simplifile.rename(at: tmp_path, to: target) {
            Ok(Nil) -> Ok(Nil)
            Error(err) -> {
              let _ = simplifile.delete(tmp_path)
              Error(
                "skill staging: failed to install "
                <> target
                <> ": "
                <> simplifile.describe_error(err),
              )
            }
          }
      }
  }
}

fn prune_stale_files(staged_dir: String, expected: set.Set(String)) -> Nil {
  case simplifile.get_files(staged_dir) {
    Error(_) -> Nil
    Ok(existing) ->
      list.each(existing, fn(path) {
        case !set.contains(expected, path) && !string.ends_with(path, ".tmp") {
          True -> {
            let _ = simplifile.delete(path)
            Nil
          }
          False -> Nil
        }
      })
  }
}
