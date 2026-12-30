//// Offline tests for `nexus/project_registry` (`docs/plans/projects.md`, Phase 1).

import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleeunit/should
import nexus/project.{ProjectParams, ProjectUpdate}
import nexus/project_registry.{
  DuplicateSlug, InvalidName, InvalidSlug, ReservedSlug, StoreFailed, Unknown,
}
import nexus/store
import nexus/support/timing
import simplifile
import store_mock

fn start_registry(
  seam: store.Store,
  on_deleted: project_registry.OnProjectDeleted,
) -> process.Subject(project_registry.Msg) {
  let name =
    process.new_name("project_registry_test_" <> int.to_string(timing.now_us()))
  let assert Ok(started) = project_registry.start(seam, name, on_deleted)
  started.data
}

pub fn crud_archive_restore_and_ordering_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let reg = start_registry(seam, fn(_, _) { Ok([]) })

  // Empty at start.
  project_registry.list_projects(reg) |> should.equal(Ok([]))

  // Create two projects; slug normalizes to lowercase.
  let assert Ok(zeta) =
    project_registry.create_project(
      reg,
      ProjectParams(slug: "Zeta_1", name: "Zeta", brief: "  z brief "),
    )
  should.equal(zeta.slug, "zeta_1")
  should.equal(zeta.name, "Zeta")
  should.equal(zeta.brief, "z brief")
  should.equal(zeta.archived_at, None)

  let assert Ok(alpha) =
    project_registry.create_project(
      reg,
      ProjectParams(slug: "alpha", name: "alpha", brief: ""),
    )
  should.equal(alpha.slug, "alpha")

  // List is sorted by lower(name), then slug.
  let assert Ok(listed) = project_registry.list_projects(reg)
  should.equal(list.map(listed, fn(p) { p.slug }), ["alpha", "zeta_1"])

  // Lookup normalizes slug case.
  let assert Ok(got) = project_registry.get_project(reg, "ZETA_1")
  should.equal(got.slug, "zeta_1")

  // Update mutable name & brief.
  let assert Ok(updated) =
    project_registry.update_project(
      reg,
      "alpha",
      ProjectUpdate(name: Some("Alpha Prime"), brief: Some("Updated brief")),
    )
  should.equal(updated.name, "Alpha Prime")
  should.equal(updated.brief, "Updated brief")

  // Archive and restore.
  let assert Ok(archived) = project_registry.archive_project(reg, "alpha")
  should.be_true(project.is_archived(archived))
  let assert Ok(restored) = project_registry.restore_project(reg, "alpha")
  should.be_false(project.is_archived(restored))
}

pub fn validation_and_duplicate_slug_errors_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let reg = start_registry(seam, fn(_, _) { Ok([]) })

  project_registry.create_project(
    reg,
    ProjectParams(slug: "../bad", name: "Bad", brief: ""),
  )
  |> should.equal(Error(InvalidSlug))

  project_registry.create_project(
    reg,
    ProjectParams(slug: "system", name: "Sys", brief: ""),
  )
  |> should.equal(Error(ReservedSlug))

  project_registry.create_project(
    reg,
    ProjectParams(slug: "ok-slug", name: "   ", brief: ""),
  )
  |> should.equal(Error(InvalidName))

  let assert Ok(_) =
    project_registry.create_project(
      reg,
      ProjectParams(slug: "dup", name: "First", brief: ""),
    )
  project_registry.create_project(
    reg,
    ProjectParams(slug: "DUP", name: "Second", brief: ""),
  )
  |> should.equal(Error(DuplicateSlug))

  project_registry.get_project(reg, "missing")
  |> should.equal(Error(Unknown))
  project_registry.update_project(
    reg,
    "missing",
    ProjectUpdate(name: Some("X"), brief: None),
  )
  |> should.equal(Error(Unknown))
  project_registry.archive_project(reg, "missing")
  |> should.equal(Error(Unknown))
  project_registry.restore_project(reg, "missing")
  |> should.equal(Error(Unknown))
  project_registry.delete_project(reg, "missing")
  |> should.equal(Error(Unknown))
}

pub fn delete_project_reserves_slug_notifies_callback_and_gcs_workspace_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let root = "/tmp/nexus-projreg-" <> int.to_string(timing.now_us())
  let notified = process.new_subject()
  let reg =
    start_registry(seam, fn(slug, thread_ids) {
      process.send(notified, #(slug, thread_ids))
      Ok([])
    })

  let assert Ok(_) =
    project_registry.create_project(
      reg,
      ProjectParams(slug: "phoenix", name: "Phoenix", brief: "Shared space"),
    )

  // Provision a project workspace row and create a file on disk.
  let assert Ok(_) =
    seam.ensure_project_workspace(
      "phoenix",
      root,
      "projects/phoenix",
      timing.wall_now_s(),
    )
  let dir = root <> "/projects/phoenix"
  let assert Ok(Nil) = simplifile.create_directory_all(dir)
  let assert Ok(Nil) = simplifile.write(dir <> "/hello.txt", "world")

  // Delete project: soft-deleted in store, removed from listing, callback fired,
  // workspace tombstoned and cleaned up asynchronously.
  let assert Ok(deleted) = project_registry.delete_project(reg, "phoenix")
  should.equal(list.map(deleted.tombstoned_workspaces, fn(w) { w.id }), [
    "ws-project-phoenix",
  ])
  process.receive(notified, 1000) |> should.equal(Ok(#("phoenix", [])))

  project_registry.get_project(reg, "phoenix") |> should.equal(Error(Unknown))
  project_registry.list_projects(reg) |> should.equal(Ok([]))

  // Recreating a soft-deleted slug is permanently refused as DuplicateSlug.
  project_registry.create_project(
    reg,
    ProjectParams(slug: "phoenix", name: "Phoenix Reborn", brief: ""),
  )
  |> should.equal(Error(DuplicateSlug))

  await_no_workspaces(mock, 200)
  simplifile.is_directory(dir) |> should.equal(Ok(False))
  let _ = simplifile.delete(root)
  Nil
}

pub fn delete_project_forwards_archived_thread_ids_to_hook_test() {
  let mock = store_mock.start()
  let base = store_mock.seam(mock)
  let seam =
    store.Store(..base, delete_project: fn(slug, now) {
      case base.delete_project(slug, now) {
        Ok(store.ProjectDeleted(deleted)) ->
          Ok(store.ProjectDeleted(
            store.DeletedProject(..deleted, archived_thread_ids: ["s1", "s2"]),
          ))
        other -> other
      }
    })
  let notified = process.new_subject()
  let reg =
    start_registry(seam, fn(slug, thread_ids) {
      process.send(notified, #(slug, thread_ids))
      Ok([])
    })

  let assert Ok(_) =
    project_registry.create_project(
      reg,
      ProjectParams(slug: "hydra", name: "Hydra", brief: ""),
    )

  let assert Ok(deleted) = project_registry.delete_project(reg, "hydra")
  should.equal(deleted.archived_thread_ids, ["s1", "s2"])
  process.receive(notified, 1000)
  |> should.equal(Ok(#("hydra", ["s1", "s2"])))
}

pub fn store_failure_on_delete_preserves_in_memory_project_test() {
  let mock = store_mock.start()
  let base = store_mock.seam(mock)
  let failing =
    store.Store(..base, delete_project: fn(_, _) { Error("db down") })
  let reg = start_registry(failing, fn(_, _) { Ok([]) })

  let assert Ok(_) =
    project_registry.create_project(
      reg,
      ProjectParams(slug: "keep-me", name: "Keep Me", brief: ""),
    )

  project_registry.delete_project(reg, "keep-me")
  |> should.equal(Error(StoreFailed("db down")))

  // Persistence-first: failed store delete leaves the project live in memory.
  let assert Ok(still_there) = project_registry.get_project(reg, "keep-me")
  should.equal(still_there.slug, "keep-me")
}

pub fn crashed_delete_hook_defers_workspace_cleanup_to_boot_sweep_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let root = "/tmp/nexus-projreg-crash-" <> int.to_string(timing.now_us())
  let reg =
    start_registry(seam, fn(_slug, _thread_ids) {
      panic as "simulated thread_registry crash"
    })

  let assert Ok(_) =
    project_registry.create_project(
      reg,
      ProjectParams(slug: "crash-hook", name: "Crash Hook", brief: ""),
    )
  let assert Ok(_) =
    seam.ensure_project_workspace(
      "crash-hook",
      root,
      "projects/crash-hook",
      timing.wall_now_s(),
    )
  let dir = root <> "/projects/crash-hook"
  let assert Ok(Nil) = simplifile.create_directory_all(dir)
  let assert Ok(Nil) = simplifile.write(dir <> "/keep.txt", "alive")

  // Delete still succeeds (store already committed), registry stays alive,
  // and workspace tombstone + directory are retained for boot sweep instead of
  // racing unknown worker PIDs.
  let assert Ok(deleted) = project_registry.delete_project(reg, "crash-hook")
  should.equal(list.map(deleted.tombstoned_workspaces, fn(w) { w.id }), [
    "ws-project-crash-hook",
  ])
  process.sleep(50)
  simplifile.is_directory(dir) |> should.equal(Ok(True))
  let assert Ok(pending) = seam.list_deleted_workspaces()
  should.equal(list.map(pending, fn(w) { w.id }), ["ws-project-crash-hook"])

  let _ = simplifile.delete(root)
  Nil
}

pub fn unconfirmed_delete_hook_defers_workspace_cleanup_to_boot_sweep_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let root = "/tmp/nexus-projreg-unconfirmed-" <> int.to_string(timing.now_us())
  let reg = start_registry(seam, fn(_slug, _thread_ids) { Error(Nil) })

  let assert Ok(_) =
    project_registry.create_project(
      reg,
      ProjectParams(slug: "defer-gc", name: "Defer GC", brief: ""),
    )
  let assert Ok(_) =
    seam.ensure_project_workspace(
      "defer-gc",
      root,
      "projects/defer-gc",
      timing.wall_now_s(),
    )
  let dir = root <> "/projects/defer-gc"
  let assert Ok(Nil) = simplifile.create_directory_all(dir)
  let assert Ok(Nil) = simplifile.write(dir <> "/keep.txt", "alive")

  // Hook returned Error(Nil) (CancelTurn unconfirmed): delete still succeeds,
  // and workspace tombstone + directory stay intact for the boot sweep.
  let assert Ok(deleted) = project_registry.delete_project(reg, "defer-gc")
  should.equal(list.map(deleted.tombstoned_workspaces, fn(w) { w.id }), [
    "ws-project-defer-gc",
  ])
  process.sleep(50)
  simplifile.is_directory(dir) |> should.equal(Ok(True))
  let assert Ok(pending) = seam.list_deleted_workspaces()
  should.equal(list.map(pending, fn(w) { w.id }), ["ws-project-defer-gc"])

  let _ = simplifile.delete(root)
  Nil
}

pub fn boot_fails_when_project_store_is_unreachable_test() {
  let mock = store_mock.start()
  let broken =
    store.Store(..store_mock.seam(mock), list_projects: fn() {
      Error("connection refused")
    })
  let name =
    process.new_name("project_registry_fail_" <> int.to_string(timing.now_us()))
  project_registry.start(broken, name, fn(_, _) { Ok([]) })
  |> should.be_error
}

fn await_no_workspaces(
  mock: process.Subject(store_mock.MockMsg),
  patience: Int,
) -> Nil {
  case store_mock.workspaces(mock), patience <= 0 {
    [], _ -> Nil
    _, True -> panic as "timed out waiting for async project workspace GC"
    _, False -> {
      process.sleep(10)
      await_no_workspaces(mock, patience - 1)
    }
  }
}
