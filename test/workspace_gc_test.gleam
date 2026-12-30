//// Offline unit tests for workspace tracking, guarded recursive deletion,
//// cascade tombstoning, prune tombstoning, and crash-safe boot GC
//// (`docs/plans/completed/workspace-sandbox.md`, Phase 1).

import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/factory_supervisor
import gleam/string
import gleeunit/should
import nexus/bot
import nexus/config
import nexus/llm/openai
import nexus/project
import nexus/store
import nexus/store/persist
import nexus/support/log
import nexus/support/timing
import nexus/thread
import nexus/thread/thread_registry
import nexus/workspace
import nexus/workspace/gc as workspace_gc
import simplifile
import store_mock

fn fresh_root(tag: String) -> String {
  "/tmp/nexus-wsgc-" <> tag <> "-" <> int.to_string(timing.now_us())
}

fn test_config(root: String) -> config.Config {
  config.Config(
    encryption_key: "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=",
    sse_first_response_timeout_ms: 1000,
    stream_idle_timeout_ms: 1000,
    http_bind: "127.0.0.1",
    http_port: 8080,
    ui_token: None,
    system_prompt: "test system prompt",
    max_tool_iterations: 8,
    http_fetch_max_bytes: 20_000,
    http_fetch_timeout_ms: 2000,
    http_fetch_allow_private: False,
    web_fetch_max_raw_bytes: 1_048_576,
    web_fetch_max_decompressed_bytes: 8_388_608,
    web_fetch_default_chars: 12_000,
    web_fetch_max_chars: 32_000,
    web_fetch_cache_ttl_ms: 600_000,
    pg_host: "127.0.0.1",
    pg_port: 5433,
    pg_database: "nexus",
    pg_user: "nexus",
    pg_password: None,
    utility_enabled: False,
    utility_delay_ms: 1500,
    codemode: False,
    codemode_timeout_ms: 30_000,
    codemode_max_output_chars: 32_768,
    plugin_timeout_ms: 30_000,
    plugin_max_output_chars: 32_768,
    workspace_root: Some(root),
    workspace_sandbox: config.SandboxNone,
    workspace_sandbox_bin: None,
    workspace_toolchain: None,
    workspace_state_dir: None,
    workspace_max_memory_mb: 1024,
    workspace_max_pids: 64,
    env_timeout_ms: 60_000,
    env_max_output_bytes: 262_144,
    node_idle_days: 0,
    log_level: log.Info,
    max_bot_hops: 4,
    default_context_window: None,
    compaction_keep_tail_pct: 20,
    compaction_max_tokens: 4096,
    compaction_enabled: False,
    compaction_threshold_pct: 80,
    compaction_delay_ms: 1500,
    session_ttl_days: 30,
    secure_cookies: False,
    public_url: None,
    skill_max_bytes: 65_536,
    schedule_max_concurrent: 2,
    schedule_failure_limit: 5,
    schedule_once_grace_seconds: 3600,
    schedule_default_timezone: "UTC",
  )
}

fn fresh_meta(
  parent: option.Option(String),
  created_at: Int,
) -> thread.ThreadMeta {
  thread.ThreadMeta(
    title: "",
    title_source: thread.AutoTitle,
    pinned: False,
    tags: [],
    tags_manual: [],
    tags_source: thread.AutoTags,
    archived: False,
    bot_id: Some(store_mock.fixture_bot_id),
    parent_thread_id: parent,
    project_slug: None,
    schedule_id: None,
    read_only: False,
    created_at: created_at,
  )
}

fn env_summary(
  id: String,
  root: String,
  parent: option.Option(String),
  last_active_at: Int,
  message_count: Int,
) -> store.StoredSummary {
  store.StoredSummary(
    id: id,
    provider_id: store_mock.fixture_provider_id,
    model: "alpha",
    meta: fresh_meta(parent, last_active_at),
    toolset: thread_registry.plain_entries(["bash"]),
    skills: [],
    workspace_root: Some(root),
    workspaces: Some(store.ThreadWorkspaces(
      workspace_id: "ws-thread-" <> id,
      rel_path: "threads/" <> id,
      tmp_id: Some("ws-tmp-" <> id),
      tmp_rel_path: Some("tmp/" <> id),
    )),
    roster: Some(#(
      workspace.roster_attach_text("workspace", workspace.attached_targets()),
      last_active_at,
    )),
    last_active_at: last_active_at,
    message_count: message_count,
    context_window: None,
    last_context_tokens: None,
    workspace_net: bot.NetNone,
    workspace_domains: [],
  )
}

// ---------------------------------------------------------------------------
// Path-safety guard (workspace_gc.safe_target_path & remove_dir)
// ---------------------------------------------------------------------------

pub fn safe_target_path_accepts_descendants_and_refuses_escapes_test() {
  // Valid structured & legacy relative paths.
  workspace_gc.safe_target_path("/srv/ws", "threads/s1")
  |> should.equal(Ok("/srv/ws/threads/s1"))
  workspace_gc.safe_target_path("/srv/ws/", "tmp/s1")
  |> should.equal(Ok("/srv/ws/tmp/s1"))
  workspace_gc.safe_target_path("/srv/ws", "s1")
  |> should.equal(Ok("/srv/ws/s1"))

  // Blank / whitespace.
  workspace_gc.safe_target_path("", "threads/s1") |> should.be_error
  workspace_gc.safe_target_path("   ", "threads/s1") |> should.be_error
  workspace_gc.safe_target_path("/srv/ws", "") |> should.be_error
  workspace_gc.safe_target_path("/srv/ws", "   ") |> should.be_error

  // Non-absolute or '/' root, or root with '..'.
  workspace_gc.safe_target_path("srv/ws", "threads/s1") |> should.be_error
  workspace_gc.safe_target_path("/", "tmp") |> should.be_error
  workspace_gc.safe_target_path("/srv/ws/../etc", "threads/s1")
  |> should.be_error

  // Absolute rel_path, '..' traversal, or root-identical '.'.
  workspace_gc.safe_target_path("/srv/ws", "/etc/passwd") |> should.be_error
  workspace_gc.safe_target_path("/srv/ws", "../escape") |> should.be_error
  workspace_gc.safe_target_path("/srv/ws", "threads/../../escape")
  |> should.be_error
  workspace_gc.safe_target_path("/srv/ws", ".") |> should.be_error
  workspace_gc.safe_target_path("/srv/ws", "./.") |> should.be_error

  // NUL bytes.
  workspace_gc.safe_target_path("/srv/ws", "threads/s1\u{0}")
  |> should.be_error
}

pub fn remove_dir_deletes_tree_and_treats_enoent_as_ok_test() {
  let root = fresh_root("rm")
  let nested = root <> "/threads/s1/sub"
  let assert Ok(Nil) = simplifile.create_directory_all(nested)
  let assert Ok(Nil) = simplifile.write(nested <> "/file.txt", "hello")

  workspace_gc.remove_dir(root, "threads/s1") |> should.equal(Ok(Nil))
  simplifile.is_directory(root <> "/threads/s1") |> should.equal(Ok(False))

  // Idempotent on absent directory (lazy creation / crash retry).
  workspace_gc.remove_dir(root, "threads/s1") |> should.equal(Ok(Nil))
  workspace_gc.remove_dir(root, "threads/never-created")
  |> should.equal(Ok(Nil))

  // Path-traversal refusal touches nothing on disk.
  let sibling = root <> "/keep.txt"
  let assert Ok(Nil) = simplifile.write(sibling, "precious")
  workspace_gc.remove_dir(root, "../" <> string.drop_start(root, 5))
  |> should.be_error
  workspace_gc.remove_dir(root, ".") |> should.be_error
  simplifile.read(sibling) |> should.equal(Ok("precious"))

  let _ = simplifile.delete(root)
  Nil
}

pub fn remove_dir_unlinks_symlink_without_deleting_external_target_test() {
  let root = fresh_root("symlink")
  let outside = fresh_root("outside")
  let assert Ok(Nil) = simplifile.create_directory_all(root <> "/threads")
  let assert Ok(Nil) = simplifile.create_directory_all(outside)
  let assert Ok(Nil) = simplifile.write(outside <> "/secret.txt", "keep")
  let assert Ok(Nil) =
    simplifile.create_symlink(outside, root <> "/threads/s-link")

  workspace_gc.remove_dir(root, "threads/s-link") |> should.equal(Ok(Nil))
  // External target directory and its contents survive untouched.
  simplifile.read(outside <> "/secret.txt") |> should.equal(Ok("keep"))

  let _ = simplifile.delete(root)
  let _ = simplifile.delete(outside)
  Nil
}

// ---------------------------------------------------------------------------
// Interrupted delete recovery on boot sweep + prune_never_used tombstoning
// ---------------------------------------------------------------------------

pub fn boot_sweep_recovers_interrupted_tombstones_and_pruned_workspaces_test() {
  let root = fresh_root("boot")
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_bot(seam)

  // 1) Simulate a workspace tombstoned before a crash (directory still on disk).
  let crashed_dir = root <> "/threads/s-crashed"
  let assert Ok(Nil) = simplifile.create_directory_all(crashed_dir)
  let assert Ok(Nil) = simplifile.write(crashed_dir <> "/data.txt", "stale")
  let assert Ok(Nil) =
    seam.insert_workspace(store.StoredWorkspace(
      id: "ws-thread-s-crashed",
      kind: store.ThreadWorkspace,
      root: root,
      rel_path: "threads/s-crashed",
      thread_id: None,
      bot_id: None,
      project_slug: None,
      created_at: 1_700_000_000,
      last_used_at: None,
      deleted_at: Some(1_700_000_100),
    ))

  // 2) Seed an old never-used env thread whose directory exists on disk.
  let old_dir = root <> "/threads/s-old"
  let old_tmp = root <> "/tmp/s-old"
  let assert Ok(Nil) = simplifile.create_directory_all(old_dir)
  let assert Ok(Nil) = simplifile.create_directory_all(old_tmp)
  let assert Ok(Nil) = simplifile.write(old_dir <> "/a.txt", "old")
  let assert Ok(Nil) = simplifile.write(old_tmp <> "/b.txt", "tmp")
  let assert Ok(Nil) =
    seam.insert_thread(
      env_summary("s-old", root, None, 1_700_000_000, 2),
      "sys",
    )

  // 3) Seed a tombstoned workspace with a malicious rel_path: boot sweep must
  // refuse removal and leave the tombstone row untouched (never hard-delete).
  let assert Ok(Nil) =
    seam.insert_workspace(store.StoredWorkspace(
      id: "ws-bad",
      kind: store.ThreadWorkspace,
      root: root,
      rel_path: "../escape",
      thread_id: None,
      bot_id: None,
      project_slug: None,
      created_at: 1_700_000_000,
      last_used_at: None,
      deleted_at: Some(1_700_000_200),
    ))

  // Run prune_never_used (tombstones s-old's workspaces) then boot_sweeps.
  let assert Ok(["s-old"]) = seam.prune_never_used()
  persist.boot_sweeps(test_config(root), seam)

  // All valid tombstoned directories are gone on disk...
  simplifile.is_directory(crashed_dir) |> should.equal(Ok(False))
  simplifile.is_directory(old_dir) |> should.equal(Ok(False))
  simplifile.is_directory(old_tmp) |> should.equal(Ok(False))

  // ...their rows are hard-deleted, while the refused bad tombstone stays.
  let remaining =
    store_mock.workspaces(mock)
    |> list.map(fn(w) { w.id })
  should.equal(remaining, ["ws-bad"])

  let _ = simplifile.delete(root)
  Nil
}

// ---------------------------------------------------------------------------
// Registry create (lazy disk + workspace rows) & delete (async cleanup)
// ---------------------------------------------------------------------------

pub fn registry_create_tracks_workspaces_lazily_and_delete_cleans_disk_test() {
  let root = fresh_root("reg")
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_bot(seam)

  let factory_name =
    process.new_name("ws_gc_factory_" <> int.to_string(timing.now_us()))
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder_with_child(
      factory_name,
      thread_registry.thread_child,
    ))
  let resolver = fn(_id) {
    Ok(openai.Endpoint(
      base_url: "http://fixture.test/v1",
      api_key: None,
      sse_first_response_timeout_ms: 1000,
      stream_idle_timeout_ms: 1000,
    ))
  }
  let assert Ok(started) =
    thread_registry.start(
      test_config(root),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("ws_gc_reg_" <> int.to_string(timing.now_us())),
      seam,
      resolver,
      process.new_name("ws_gc_bots_" <> int.to_string(timing.now_us())),
      None,
      dict.new(),
      dict.new(),
      None,
    )
  let registry = started.data

  let assert Ok(summary) =
    thread_registry.create(
      registry,
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        bot_id: store_mock.fixture_bot_id,
        toolset: Some(["bash"]),
        mcp_servers: [],
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )

  // Both `thread` and `tmp` workspace rows are persisted atomically...
  let ws_rows = store_mock.workspaces(mock)
  should.equal(list.length(ws_rows), 2)
  let ws_paths = list.map(ws_rows, fn(w) { #(w.kind, w.rel_path) })
  should.equal(ws_paths, [
    #(store.ThreadWorkspace, "threads/" <> summary.id),
    #(store.TmpWorkspace, "tmp/" <> summary.id),
  ])

  // ...while disk creation stays lazy (neither directory exists yet).
  let thread_dir = root <> "/threads/" <> summary.id
  let tmp_dir = root <> "/tmp/" <> summary.id
  simplifile.is_directory(thread_dir) |> should.equal(Ok(False))
  simplifile.is_directory(tmp_dir) |> should.equal(Ok(False))

  // Simulate env tool usage creating files in both directories.
  let assert Ok(Nil) = simplifile.create_directory_all(thread_dir)
  let assert Ok(Nil) = simplifile.create_directory_all(tmp_dir)
  let assert Ok(Nil) = simplifile.write(thread_dir <> "/work.py", "print(1)")
  let assert Ok(Nil) = simplifile.write(tmp_dir <> "/scratch.txt", "tmp")

  // Deleting the thread tombstones both rows and removes both dirs async.
  thread_registry.delete_thread(registry, summary.id) |> should.be_true
  await_no_workspaces(mock, 200)
  simplifile.is_directory(thread_dir) |> should.equal(Ok(False))
  simplifile.is_directory(tmp_dir) |> should.equal(Ok(False))

  let _ = simplifile.delete(root)
  Nil
}

fn await_no_workspaces(
  mock: process.Subject(store_mock.MockMsg),
  patience: Int,
) -> Nil {
  case store_mock.workspaces(mock), patience <= 0 {
    [], _ -> Nil
    _, True -> panic as "timed out waiting for async workspace GC"
    _, False -> {
      process.sleep(10)
      await_no_workspaces(mock, patience - 1)
    }
  }
}

pub fn env_workspace_dir_uses_rel_path_when_present_test() {
  let new_env =
    workspace.Environment(
      workspace_root: "/srv/ws",
      thread_id: "s5",
      workspace_rel_path: Some("threads/s5"),
      tmp_rel_path: Some("tmp/s5"),
      workspace_net: workspace.NetNone,
      workspace_domains: [],
      roster: workspace.attached_targets(),
      remote: None,
      stage_skills: None,
    )
  workspace.workspace_dir(new_env) |> should.equal("/srv/ws/threads/s5")
  workspace.tmp_dir(new_env) |> should.equal(Some("/srv/ws/tmp/s5"))

  let legacy_env =
    workspace.Environment(
      workspace_root: "/srv/ws",
      thread_id: "s5",
      workspace_rel_path: Some("s5"),
      tmp_rel_path: None,
      workspace_net: workspace.NetNone,
      workspace_domains: [],
      roster: workspace.attached_targets(),
      remote: None,
      stage_skills: None,
    )
  workspace.workspace_dir(legacy_env) |> should.equal("/srv/ws/s5")
  workspace.tmp_dir(legacy_env) |> should.equal(None)

  // Malformed rel_paths (traversal, absolute, blank, '.') fall back safely
  // to `<root>/<thread_id>` instead of escaping workspace_root (and None for
  // tmp_dir).
  list.each(
    ["../etc", "threads/../../etc", "/etc/passwd", "", ".", "./."],
    fn(bad) {
      let bad_env =
        workspace.Environment(
          workspace_root: "/srv/ws",
          thread_id: "s5",
          workspace_rel_path: Some(bad),
          tmp_rel_path: Some(bad),
          workspace_net: workspace.NetNone,
          workspace_domains: [],
          roster: workspace.attached_targets(),
          remote: None,
          stage_skills: None,
        )
      workspace.workspace_dir(bad_env) |> should.equal("/srv/ws/s5")
      workspace.tmp_dir(bad_env) |> should.equal(None)
    },
  )
}

pub fn await_workers_exit_waits_for_exiting_and_times_out_on_live_worker_test() {
  // Fast-exiting worker drains cleanly.
  let fast = process.spawn_unlinked(fn() { process.sleep(20) })
  workspace_gc.await_workers_exit([fast], 1000) |> should.be_true
  // Already-dead worker drains immediately.
  workspace_gc.await_workers_exit([fast], 100) |> should.be_true

  // Hung worker hits the deadline so caller retains tombstones.
  let stuck = process.spawn_unlinked(fn() { process.sleep(5000) })
  workspace_gc.await_workers_exit([stuck], 40) |> should.be_false
  process.kill(stuck)
}

pub fn workspace_kind_round_trips_project_variant_test() {
  store.workspace_kind_to_string(store.ThreadWorkspace)
  |> should.equal("thread")
  store.workspace_kind_to_string(store.BotWorkspace) |> should.equal("bot")
  store.workspace_kind_to_string(store.ProjectWorkspace)
  |> should.equal("project")
  store.workspace_kind_to_string(store.TmpWorkspace) |> should.equal("tmp")
  store.workspace_kind_to_string(store.SkillWorkspace) |> should.equal("skill")

  store.workspace_kind_from_string("thread")
  |> should.equal(Ok(store.ThreadWorkspace))
  store.workspace_kind_from_string("bot")
  |> should.equal(Ok(store.BotWorkspace))
  store.workspace_kind_from_string("project")
  |> should.equal(Ok(store.ProjectWorkspace))
  store.workspace_kind_from_string("tmp")
  |> should.equal(Ok(store.TmpWorkspace))
  store.workspace_kind_from_string("skill")
  |> should.equal(Ok(store.SkillWorkspace))
  store.workspace_kind_from_string("unknown") |> should.equal(Error(Nil))
}

pub fn project_workspace_ref_tombstone_and_gc_lifecycle_test() {
  let root = fresh_root("projws")
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let now = 1_700_000_000

  let assert Ok(True) =
    seam.insert_project(project.Project(
      slug: "alpha",
      name: "Alpha",
      brief: "",
      archived_at: None,
      created_at: now,
      updated_at: now,
    ))

  // Idempotent ensure_project_workspace returns the single live row.
  let assert Ok(ref1) =
    seam.ensure_project_workspace("alpha", root, "projects/alpha", now)
  should.equal(ref1.id, "ws-project-alpha")
  should.equal(ref1.root, root)
  should.equal(ref1.rel_path, "projects/alpha")

  let assert Ok(ref2) =
    seam.ensure_project_workspace(
      "alpha",
      "/other/root",
      "projects/alpha",
      now + 10,
    )
  should.equal(ref2, ref1)

  // Duplicate live ProjectWorkspace for the same slug is refused.
  seam.insert_workspace(store.StoredWorkspace(
    id: "ws-project-alpha-dup",
    kind: store.ProjectWorkspace,
    root: root,
    rel_path: "projects/alpha-dup",
    thread_id: None,
    bot_id: None,
    project_slug: Some("alpha"),
    created_at: now,
    last_used_at: None,
    deleted_at: None,
  ))
  |> should.be_error

  // Create files on disk under projects/alpha, then soft-delete the project.
  let proj_dir = root <> "/projects/alpha"
  let assert Ok(Nil) = simplifile.create_directory_all(proj_dir)
  let assert Ok(Nil) = simplifile.write(proj_dir <> "/notes.md", "shared")

  let assert Ok(store.ProjectDeleted(deleted)) =
    seam.delete_project("alpha", now + 20)
  should.equal(list.map(deleted.tombstoned_workspaces, fn(w) { w.id }), [
    "ws-project-alpha",
  ])

  // Tombstone stays listed until guarded disk GC removes the dir and row.
  let assert Ok(pending) = seam.list_deleted_workspaces()
  should.equal(list.map(pending, fn(w) { w.id }), ["ws-project-alpha"])

  should.equal(workspace_gc.cleanup(seam, deleted.tombstoned_workspaces), 1)
  simplifile.is_directory(proj_dir) |> should.equal(Ok(False))
  should.equal(store_mock.workspaces(mock), [])

  let _ = simplifile.delete(root)
  Nil
}

pub fn skill_workspace_readonly_files_tombstone_and_gc_cleanup_test() {
  let root = fresh_root("skillws")
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_bot(seam)
  let now = 1_700_000_000

  let summary = env_summary("t-sk", root, None, now, 2)
  let assert Ok(Nil) = seam.insert_thread(summary, "system")

  let assert Ok(ref1) =
    seam.ensure_skill_workspace("t-sk", root, "skills/t-sk", now)
  should.equal(ref1.id, "ws-skill-t-sk")
  let assert Ok(ref2) =
    seam.ensure_skill_workspace("t-sk", "/other", "skills/t-sk", now + 5)
  should.equal(ref2, ref1)

  // Materialize 0o555 executable + 0o444 read-only files under skills/t-sk.
  let scripts_dir = root <> "/skills/t-sk/deploy/scripts"
  let refs_dir = root <> "/skills/t-sk/deploy/references"
  let assert Ok(Nil) = simplifile.create_directory_all(scripts_dir)
  let assert Ok(Nil) = simplifile.create_directory_all(refs_dir)
  let script_path = scripts_dir <> "/check.sh"
  let ref_path = refs_dir <> "/guide.md"
  let assert Ok(Nil) = simplifile.write(script_path, "#!/bin/sh\necho ok\n")
  let assert Ok(Nil) = simplifile.write(ref_path, "# Guide\n")
  let assert Ok(Nil) = simplifile.set_permissions_octal(script_path, 0o555)
  let assert Ok(Nil) = simplifile.set_permissions_octal(ref_path, 0o444)

  // Deleting the thread tombstones thread, tmp, and skill workspaces together.
  let assert Ok(tombstoned) = seam.delete_thread("t-sk")
  let ids = list.map(tombstoned, fn(w) { w.id })
  should.be_true(list.contains(ids, "ws-skill-t-sk"))
  should.be_true(list.contains(ids, "ws-thread-t-sk"))
  should.be_true(list.contains(ids, "ws-tmp-t-sk"))

  // Guarded disk GC removes the read-only staged files cleanly and drops rows.
  should.equal(workspace_gc.cleanup(seam, tombstoned), 3)
  simplifile.is_directory(root <> "/skills/t-sk") |> should.equal(Ok(False))
  should.equal(store_mock.workspaces(mock), [])

  let _ = simplifile.delete(root)
  Nil
}
