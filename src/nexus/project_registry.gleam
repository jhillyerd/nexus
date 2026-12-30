//// The project registry (`docs/plans/projects.md`, Phase 1): the supervised
//// actor owning project rows between the store and the rest of Nexus.
////
//// Mirrors `nexus/bot_registry`:
//// - Loads all non-deleted project rows from Postgres at start (an
////   unreachable store fails boot loudly inside the OneForAll root).
//// - Write-through CRUD for create, update (name + brief), archive, restore,
////   and permanent soft-delete.
//// - `insert_project` uses `ON CONFLICT (slug) DO NOTHING RETURNING slug` so
////   both live and soft-deleted (tombstoned) slugs return `DuplicateSlug`
////   atomically across instances.
//// - `delete_project` is persistence-first: one Postgres transaction
////   soft-deletes the project, archives + locks its threads (`read_only = true`,
////   `workspace_id = null`), and tombstones the live `projects/<slug>`
////   workspace row. Only on store commit does the registry drop the project
////   from memory, invoke the injected `on_project_deleted` hook (to sync
////   `thread_registry` and cancel/collect in-flight turn workers), and hand
////   the tombstones + worker PIDs to `workspace_gc.cleanup_async_after`.

import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/otp/actor
import gleam/result
import gleam/string
import nexus/project.{type Project, type ProjectParams, type ProjectUpdate}
import nexus/store.{type DeletedProject, type Store, type StoredProject}
import nexus/support/log
import nexus/support/rescue
import nexus/support/timing
import nexus/workspace/gc as workspace_gc

/// Post-delete notification hook called after the persistence-first soft-delete
/// transaction commits: receives `(slug, archived_thread_ids)` and returns
/// `Ok(worker_pids)` of any cancelled in-flight turn workers so workspace disk
/// GC waits for them to exit before removing `projects/<slug>`. Returns
/// `Error(Nil)` if any live affected actor could not be contacted / timed out
/// on `CancelTurn`, deferring disk GC to the boot sweep instead of racing an
/// unknown worker.
pub type OnProjectDeleted =
  fn(String, List(String)) -> Result(List(Pid), Nil)

/// Closed error vocabulary for callers.
pub type RegistryError {
  /// No non-deleted project with that slug.
  Unknown
  InvalidSlug
  ReservedSlug
  InvalidName
  /// Slug already exists (either live, archived, or previously deleted).
  DuplicateSlug
  /// One or more schedules reference this project (enabled or disabled).
  ReferencedBySchedules(names: List(String))
  /// The store refused or failed; carries the seam's sanitized text.
  StoreFailed(String)
}

/// Fixed human-readable error text.
pub fn describe(error: RegistryError) -> String {
  case error {
    Unknown -> "unknown project"
    InvalidSlug -> project.describe(project.InvalidSlug)
    ReservedSlug -> project.describe(project.ReservedSlug)
    InvalidName -> project.describe(project.InvalidName)
    DuplicateSlug -> "project slug already exists or was previously used"
    ReferencedBySchedules(names) ->
      "cannot delete project: referenced by schedule(s): "
      <> string.join(names, ", ")
    StoreFailed(reason) -> reason
  }
}

pub type Msg {
  /// All non-deleted projects, sorted by case-insensitive display name then slug.
  List(reply: Subject(Result(List(StoredProject), RegistryError)))
  /// One non-deleted project by slug (normalized lowercase).
  Get(slug: String, reply: Subject(Result(StoredProject, RegistryError)))
  /// Create a project with immutable slug, display name, and optional brief.
  Create(
    params: ProjectParams,
    reply: Subject(Result(StoredProject, RegistryError)),
  )
  /// Update a project's mutable display name and/or brief.
  Update(
    slug: String,
    patch: ProjectUpdate,
    reply: Subject(Result(StoredProject, RegistryError)),
  )
  /// Soft-hide a project from compose-new pickers (reversible).
  Archive(slug: String, reply: Subject(Result(StoredProject, RegistryError)))
  /// Restore an archived project back to active status.
  Restore(slug: String, reply: Subject(Result(StoredProject, RegistryError)))
  /// Permanently soft-delete a project (archives threads as read-only,
  /// tombstones shared workspace, reserves slug).
  Delete(slug: String, reply: Subject(Result(DeletedProject, RegistryError)))
}

type State {
  State(
    rows: Dict(String, StoredProject),
    store: Store,
    on_project_deleted: OnProjectDeleted,
  )
}

/// Start the project registry actor (boot and tests). Loads all non-deleted
/// projects at start; an unreachable store fails start loudly.
pub fn start(
  persistence: Store,
  name: process.Name(Msg),
  on_project_deleted: OnProjectDeleted,
) -> actor.StartResult(Subject(Msg)) {
  let builder =
    actor.new_with_initialiser(5000, fn(self) {
      case persistence.list_projects() {
        Error(error) -> Error("project store unreachable: " <> error)
        Ok(rows) ->
          actor.initialised(State(
            rows: rows_by_slug(rows),
            store: persistence,
            on_project_deleted: on_project_deleted,
          ))
          |> actor.returning(self)
          |> Ok
      }
    })
    |> actor.on_message(handle)
    |> actor.named(name)
  actor.start(builder)
}

fn rows_by_slug(rows: List(StoredProject)) -> Dict(String, StoredProject) {
  list.fold(rows, dict.new(), fn(acc, row) { dict.insert(acc, row.slug, row) })
}

fn normalize_lookup_slug(slug: String) -> String {
  slug |> string.trim |> string.lowercase
}

fn handle(state: State, msg: Msg) -> actor.Next(State, Msg) {
  case msg {
    List(reply) -> {
      let projects =
        state.rows
        |> dict.values
        |> list.sort(fn(a, b) {
          case
            string.compare(string.lowercase(a.name), string.lowercase(b.name))
          {
            order.Eq -> string.compare(a.slug, b.slug)
            other -> other
          }
        })
      process.send(reply, Ok(projects))
      actor.continue(state)
    }

    Get(slug, reply) -> {
      let key = normalize_lookup_slug(slug)
      case dict.get(state.rows, key) {
        Ok(row) -> {
          process.send(reply, Ok(row))
          actor.continue(state)
        }
        Error(_) -> {
          process.send(reply, Error(Unknown))
          actor.continue(state)
        }
      }
    }

    Create(params, reply) ->
      case build_new_row(params) {
        Error(err) -> {
          process.send(reply, Error(err))
          actor.continue(state)
        }
        Ok(row) ->
          case dict.has_key(state.rows, row.slug) {
            True -> {
              process.send(reply, Error(DuplicateSlug))
              actor.continue(state)
            }
            False ->
              case state.store.insert_project(row) {
                Error(error) -> {
                  process.send(reply, Error(StoreFailed(error)))
                  actor.continue(state)
                }
                Ok(False) -> {
                  process.send(reply, Error(DuplicateSlug))
                  actor.continue(state)
                }
                Ok(True) -> {
                  process.send(reply, Ok(row))
                  actor.continue(
                    State(..state, rows: dict.insert(state.rows, row.slug, row)),
                  )
                }
              }
          }
      }

    Update(slug, patch, reply) -> {
      let key = normalize_lookup_slug(slug)
      case dict.get(state.rows, key) {
        Error(_) -> {
          process.send(reply, Error(Unknown))
          actor.continue(state)
        }
        Ok(row) -> {
          let now = timing.wall_now_s()
          let merged = project.apply_update(row, patch, now)
          case project.validate_name(merged.name) {
            Error(_) -> {
              process.send(reply, Error(InvalidName))
              actor.continue(state)
            }
            Ok(_) ->
              case
                state.store.update_project(
                  row.slug,
                  merged.name,
                  merged.brief,
                  now,
                )
              {
                Error(error) -> {
                  process.send(reply, Error(StoreFailed(error)))
                  actor.continue(state)
                }
                Ok(False) -> {
                  process.send(reply, Error(Unknown))
                  actor.continue(
                    State(..state, rows: dict.delete(state.rows, row.slug)),
                  )
                }
                Ok(True) -> {
                  process.send(reply, Ok(merged))
                  actor.continue(
                    State(
                      ..state,
                      rows: dict.insert(state.rows, row.slug, merged),
                    ),
                  )
                }
              }
          }
        }
      }
    }

    Archive(slug, reply) -> {
      let key = normalize_lookup_slug(slug)
      case dict.get(state.rows, key) {
        Error(_) -> {
          process.send(reply, Error(Unknown))
          actor.continue(state)
        }
        Ok(row) -> {
          let now = timing.wall_now_s()
          case state.store.archive_project(row.slug, now) {
            Error(error) -> {
              process.send(reply, Error(StoreFailed(error)))
              actor.continue(state)
            }
            Ok(False) -> {
              process.send(reply, Error(Unknown))
              actor.continue(
                State(..state, rows: dict.delete(state.rows, row.slug)),
              )
            }
            Ok(True) -> {
              let updated =
                project.Project(
                  ..row,
                  archived_at: case row.archived_at {
                    Some(ts) -> Some(ts)
                    None -> Some(now)
                  },
                  updated_at: now,
                )
              process.send(reply, Ok(updated))
              actor.continue(
                State(..state, rows: dict.insert(state.rows, row.slug, updated)),
              )
            }
          }
        }
      }
    }

    Restore(slug, reply) -> {
      let key = normalize_lookup_slug(slug)
      case dict.get(state.rows, key) {
        Error(_) -> {
          process.send(reply, Error(Unknown))
          actor.continue(state)
        }
        Ok(row) -> {
          let now = timing.wall_now_s()
          case state.store.unarchive_project(row.slug, now) {
            Error(error) -> {
              process.send(reply, Error(StoreFailed(error)))
              actor.continue(state)
            }
            Ok(False) -> {
              process.send(reply, Error(Unknown))
              actor.continue(
                State(..state, rows: dict.delete(state.rows, row.slug)),
              )
            }
            Ok(True) -> {
              let updated =
                project.Project(..row, archived_at: None, updated_at: now)
              process.send(reply, Ok(updated))
              actor.continue(
                State(..state, rows: dict.insert(state.rows, row.slug, updated)),
              )
            }
          }
        }
      }
    }

    Delete(slug, reply) -> {
      let key = normalize_lookup_slug(slug)
      case dict.get(state.rows, key) {
        Error(_) -> {
          process.send(reply, Error(Unknown))
          actor.continue(state)
        }
        Ok(row) -> {
          let now = timing.wall_now_s()
          case state.store.delete_project(row.slug, now) {
            Error(error) -> {
              process.send(reply, Error(StoreFailed(error)))
              actor.continue(state)
            }
            Ok(store.ProjectNotFound) -> {
              process.send(reply, Error(Unknown))
              actor.continue(
                State(..state, rows: dict.delete(state.rows, row.slug)),
              )
            }
            Ok(store.ProjectReferencedBySchedules(names)) -> {
              process.send(reply, Error(ReferencedBySchedules(names)))
              actor.continue(state)
            }
            Ok(store.ProjectDeleted(deleted)) -> {
              case
                rescue.rescue(fn() {
                  state.on_project_deleted(
                    row.slug,
                    deleted.archived_thread_ids,
                  )
                })
              {
                Ok(Ok(worker_pids)) ->
                  workspace_gc.cleanup_async_after(
                    state.store,
                    deleted.tombstoned_workspaces,
                    worker_pids,
                  )
                Ok(Error(Nil)) ->
                  log.warn(
                    "project_registry",
                    "thread_registry could not confirm CancelTurn for all affected threads; deferring workspace cleanup to boot sweep",
                    [log.str("slug", row.slug)],
                  )
                Error(_) ->
                  // Unknown worker state: keep tombstones for the boot sweep
                  // instead of racing still-live turn workers.
                  log.warn(
                    "project_registry",
                    "on_project_deleted hook crashed; deferring workspace cleanup to boot sweep",
                    [log.str("slug", row.slug)],
                  )
              }
              process.send(reply, Ok(deleted))
              actor.continue(
                State(..state, rows: dict.delete(state.rows, row.slug)),
              )
            }
          }
        }
      }
    }
  }
}

fn build_new_row(params: ProjectParams) -> Result(Project, RegistryError) {
  use slug <- result.try(case project.validate_slug(params.slug) {
    Ok(s) -> Ok(s)
    Error(project.InvalidSlug) -> Error(InvalidSlug)
    Error(project.ReservedSlug) -> Error(ReservedSlug)
    Error(project.InvalidName) -> Error(InvalidName)
  })
  use name <- result.try(case project.validate_name(params.name) {
    Ok(n) -> Ok(n)
    Error(_) -> Error(InvalidName)
  })
  Ok(project.to_row(params, slug, name, timing.wall_now_s()))
}

// ---------------------------------------------------------------------------
// Client helpers
// ---------------------------------------------------------------------------

const crud_call_timeout_ms = 20_000

/// All non-deleted projects, sorted by case-insensitive display name then slug.
pub fn list_projects(
  registry: Subject(Msg),
) -> Result(List(StoredProject), RegistryError) {
  actor.call(registry, 5000, List)
}

/// One non-deleted project by slug.
pub fn get_project(
  registry: Subject(Msg),
  slug: String,
) -> Result(StoredProject, RegistryError) {
  actor.call(registry, 5000, fn(reply) { Get(slug, reply) })
}

/// Create a new project.
pub fn create_project(
  registry: Subject(Msg),
  params: ProjectParams,
) -> Result(StoredProject, RegistryError) {
  actor.call(registry, crud_call_timeout_ms, fn(reply) { Create(params, reply) })
}

/// Update a project's display name and/or brief.
pub fn update_project(
  registry: Subject(Msg),
  slug: String,
  patch: ProjectUpdate,
) -> Result(StoredProject, RegistryError) {
  actor.call(registry, crud_call_timeout_ms, fn(reply) {
    Update(slug, patch, reply)
  })
}

/// Soft-hide a project from compose-new pickers (reversible).
pub fn archive_project(
  registry: Subject(Msg),
  slug: String,
) -> Result(StoredProject, RegistryError) {
  actor.call(registry, crud_call_timeout_ms, fn(reply) { Archive(slug, reply) })
}

/// Restore an archived project back to active status.
pub fn restore_project(
  registry: Subject(Msg),
  slug: String,
) -> Result(StoredProject, RegistryError) {
  actor.call(registry, crud_call_timeout_ms, fn(reply) { Restore(slug, reply) })
}

/// Permanently soft-delete a project.
pub fn delete_project(
  registry: Subject(Msg),
  slug: String,
) -> Result(DeletedProject, RegistryError) {
  actor.call(registry, crud_call_timeout_ms, fn(reply) { Delete(slug, reply) })
}
