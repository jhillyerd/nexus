//// Offline integration tests for Projects Phase 2 (`docs/plans/projects.md`):
//// - Thread creation in an active project via `create_thread_from_bot_in_project`
////   (frozen project brief appended to system_prompt; refusing unknown/archived).
//// - Shared `projects/<slug>` workspace replacing local `"workspace"` (overriding
////   both `WorkspaceThread` and `WorkspaceBot`) while keeping ephemeral `tmp/<id>`.
//// - `create_dm` inheriting `project_slug`, shared project workspace, and frozen
////   project brief.
//// - Persistence-first project soft-delete archiving threads + DM subtrees as
////   `read_only = True`, refusing Restore on live and dormant threads, cancelling
////   in-flight turn workers, and awaiting worker exit before workspace disk GC.

import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/factory_supervisor
import gleam/result
import gleeunit/should
import nexus/bot
import nexus/bot_registry
import nexus/config
import nexus/llm/openai
import nexus/llm/provider_registry
import nexus/project.{ProjectParams, ProjectUpdate}
import nexus/project_registry
import nexus/store
import nexus/support/log
import nexus/support/timing
import nexus/thread
import nexus/thread/delivery
import nexus/thread/thread_create
import nexus/thread/thread_registry
import nexus/thread/transcript
import nexus/tools
import nexus/tools/plugin
import nexus/tools/tool_provider
import simplifile
import store_mock

type Rig {
  Rig(
    mock: process.Subject(store_mock.MockMsg),
    seam: store.Store,
    bots: process.Subject(bot_registry.Msg),
    providers: process.Subject(provider_registry.Msg),
    projects: process.Subject(project_registry.Msg),
    registry: process.Subject(thread_registry.Msg),
    cfg: config.Config,
  )
}

fn test_config(workspace_root: Option(String)) -> config.Config {
  config.Config(
    encryption_key: "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=",
    sse_first_response_timeout_ms: 1000,
    stream_idle_timeout_ms: 1000,
    http_bind: "127.0.0.1",
    http_port: 8080,
    ui_token: None,
    system_prompt: "Default system prompt.",
    max_tool_iterations: 8,
    http_fetch_max_bytes: 20_000,
    http_fetch_timeout_ms: 2000,
    http_fetch_allow_private: False,
    web_fetch_max_raw_bytes: 1_048_576,
    web_fetch_max_decompressed_bytes: 8_388_608,
    web_fetch_default_chars: 12_000,
    web_fetch_max_chars: 32_000,
    web_fetch_cache_ttl_ms: 0,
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
    workspace_root: workspace_root,
    workspace_sandbox: config.SandboxNone,
    workspace_sandbox_bin: None,
    workspace_toolchain: None,
    workspace_state_dir: None,
    workspace_max_memory_mb: 1024,
    workspace_max_pids: 64,
    env_timeout_ms: 60_000,
    env_max_output_bytes: 262_144,
    node_idle_days: 0,
    log_level: log.Error,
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

fn fixture_resolver() -> thread_registry.ResolveProvider {
  fn(_id) {
    Ok(openai.Endpoint(
      base_url: "http://127.0.0.1:1/v1",
      api_key: None,
      sse_first_response_timeout_ms: 1000,
      stream_idle_timeout_ms: 1000,
    ))
  }
}

fn start_rig(workspace_root: Option(String)) -> Rig {
  let suffix = int.to_string(timing.now_us())
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let cfg = test_config(workspace_root)

  let bots_name = process.new_name("proj_test_bots_" <> suffix)
  let assert Ok(started_bots) =
    bot_registry.start(
      seam,
      bots_name,
      fn(names) { tools.by_names(cfg, names) |> result.replace(names) },
      fn(servers) { Ok(servers) },
      fn() { bot_registry.ToolCatalog([]) },
    )

  let providers_name = process.new_name("proj_test_providers_" <> suffix)
  let assert Ok(started_providers) =
    provider_registry.start_with_model_fetcher(
      cfg,
      seam,
      providers_name,
      fn(_endpoint) { Ok(["alpha"]) },
    )

  let registry_name = process.new_name("proj_test_registry_" <> suffix)
  let projects_name = process.new_name("proj_test_projects_" <> suffix)
  let assert Ok(started_projects) =
    project_registry.start(seam, projects_name, fn(slug, thread_ids) {
      thread_registry.notify_project_deleted(registry_name, slug, thread_ids)
    })

  let factory_name = process.new_name("proj_test_factory_" <> suffix)
  let assert Ok(_) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))

  let assert Ok(started_registry) =
    thread_registry.start(
      cfg,
      factory_supervisor.get_by_name(factory_name),
      registry_name,
      seam,
      fixture_resolver(),
      bots_name,
      Some(projects_name),
      dict.new(),
      dict.new(),
      None,
    )

  Rig(
    mock: mock,
    seam: seam,
    bots: started_bots.data,
    providers: started_providers.data,
    projects: started_projects.data,
    registry: started_registry.data,
    cfg: cfg,
  )
}

fn temp_workspace_root(tag: String) -> String {
  let dir =
    "/tmp/nexus_project_threads_test_"
    <> tag
    <> "_"
    <> int.to_string(timing.now_us())
  let assert Ok(Nil) = simplifile.create_directory_all(dir)
  dir
}

fn wait_until(attempts: Int, pred: fn() -> Bool) -> Bool {
  case attempts <= 0 {
    True -> False
    False ->
      case pred() {
        True -> True
        False -> {
          process.sleep(20)
          wait_until(attempts - 1, pred)
        }
      }
  }
}

pub fn create_in_project_freezes_brief_and_refuses_unknown_or_archived_test() {
  let rig = start_rig(None)

  // Unknown project refuses cleanly.
  thread_create.create_thread_from_bot_in_project(
    rig.bots,
    rig.providers,
    rig.projects,
    rig.registry,
    store_mock.fixture_bot_id,
    Some("missing"),
  )
  |> should.equal(Error(thread_create.ProjectUnknown("missing")))

  // Create active project with a brief.
  let assert Ok(proj) =
    project_registry.create_project(
      rig.projects,
      ProjectParams(
        slug: "launch",
        name: "Q4 Launch",
        brief: "Ship the release checklist.",
      ),
    )

  // Bot with default system_prompt (None): config default + project brief frozen.
  let assert Ok(summary1) =
    thread_create.create_thread_from_bot_in_project(
      rig.bots,
      rig.providers,
      rig.projects,
      rig.registry,
      store_mock.fixture_bot_id,
      Some(proj.slug),
    )
  should.equal(summary1.project_slug, Some("launch"))
  should.equal(summary1.read_only, False)
  let assert Ok(stored1) = rig.seam.get_thread(summary1.id)
  should.equal(
    stored1.system_prompt,
    "Default system prompt.\n\n## Project: Q4 Launch (launch)\n\nShip the release checklist.",
  )
  should.equal(stored1.summary.meta.project_slug, Some("launch"))

  // Updating project brief later affects NEW threads only (KV-cache contract).
  let assert Ok(_) =
    project_registry.update_project(
      rig.projects,
      "launch",
      ProjectUpdate(name: None, brief: Some("Updated brief v2.")),
    )
  let assert Ok(stored1_after) = rig.seam.get_thread(summary1.id)
  should.equal(stored1_after.system_prompt, stored1.system_prompt)

  let assert Ok(summary2) =
    thread_create.create_thread_from_bot_in_project(
      rig.bots,
      rig.providers,
      rig.projects,
      rig.registry,
      store_mock.fixture_bot_id,
      Some("launch"),
    )
  let assert Ok(stored2) = rig.seam.get_thread(summary2.id)
  should.equal(
    stored2.system_prompt,
    "Default system prompt.\n\n## Project: Q4 Launch (launch)\n\nUpdated brief v2.",
  )

  // Empty brief leaves system_prompt byte-identical to non-project threads.
  let assert Ok(_) =
    project_registry.create_project(
      rig.projects,
      ProjectParams(slug: "plain", name: "Plain", brief: "   "),
    )
  let assert Ok(summary_plain) =
    thread_create.create_thread_from_bot_in_project(
      rig.bots,
      rig.providers,
      rig.projects,
      rig.registry,
      store_mock.fixture_bot_id,
      Some("plain"),
    )
  let assert Ok(stored_plain) = rig.seam.get_thread(summary_plain.id)
  should.equal(stored_plain.system_prompt, "Default system prompt.")

  // Archived project refuses new threads.
  let assert Ok(_) = project_registry.archive_project(rig.projects, "launch")
  thread_create.create_thread_from_bot_in_project(
    rig.bots,
    rig.providers,
    rig.projects,
    rig.registry,
    store_mock.fixture_bot_id,
    Some("launch"),
  )
  |> should.equal(Error(thread_create.ProjectArchived("Q4 Launch")))
}

pub fn shared_project_workspace_overrides_bot_workspace_mode_test() {
  let root = temp_workspace_root("shared_ws")
  let rig = start_rig(Some(root))

  let assert Ok(_) =
    project_registry.create_project(
      rig.projects,
      ProjectParams(slug: "collab", name: "Collab", brief: "Shared files."),
    )

  // Two bots with different workspace_modes (WorkspaceThread vs WorkspaceBot).
  let assert Ok(bot_thread_mode) =
    bot_registry.create_bot(
      rig.bots,
      bot.BotParams(
        name: "worker-a",
        description: "",
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: Some("Bot A prompt."),
        tools: Some(["bash", "read_file"]),
        mcp_servers: [],
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )
  let assert Ok(bot_shared_mode) =
    bot_registry.create_bot(
      rig.bots,
      bot.BotParams(
        name: "worker-b",
        description: "",
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: Some("Bot B prompt."),
        tools: Some(["bash", "write_file"]),
        mcp_servers: [],
        context_window: None,
        workspace_mode: bot.WorkspaceBot,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )

  let assert Ok(t1) =
    thread_create.create_thread_from_bot_in_project(
      rig.bots,
      rig.providers,
      rig.projects,
      rig.registry,
      bot_thread_mode.id,
      Some("collab"),
    )
  let assert Ok(t2) =
    thread_create.create_thread_from_bot_in_project(
      rig.bots,
      rig.providers,
      rig.projects,
      rig.registry,
      bot_shared_mode.id,
      Some("collab"),
    )

  let assert Ok(st1) = rig.seam.get_thread(t1.id)
  let assert Ok(st2) = rig.seam.get_thread(t2.id)
  let assert Some(ws1) = st1.summary.workspaces
  let assert Some(ws2) = st2.summary.workspaces

  // Both threads share the exact same project workspace (`projects/collab`).
  should.equal(ws1.workspace_id, ws2.workspace_id)
  should.equal(ws1.rel_path, "projects/collab")
  should.equal(ws2.rel_path, "projects/collab")

  // Each thread still gets its own isolated ephemeral `tmp/<id>`.
  should.not_equal(ws1.tmp_id, ws2.tmp_id)
  should.equal(ws1.tmp_rel_path, Some("tmp/" <> t1.id))
  should.equal(ws2.tmp_rel_path, Some("tmp/" <> t2.id))

  // Only ONE ProjectWorkspace row was created in the store.
  let project_ws =
    store_mock.workspaces(rig.mock)
    |> list.filter(fn(w) { w.kind == store.ProjectWorkspace })
  should.equal(list.length(project_ws), 1)
  let assert [pws] = project_ws
  should.equal(pws.project_slug, Some("collab"))
  should.equal(pws.rel_path, "projects/collab")

  let _ = simplifile.delete(root)
}

pub fn create_dm_inherits_project_slug_workspace_and_brief_test() {
  let root = temp_workspace_root("dm_inherit")
  let rig = start_rig(Some(root))

  let assert Ok(_) =
    project_registry.create_project(
      rig.projects,
      ProjectParams(
        slug: "apollo",
        name: "Apollo",
        brief: "Moon landing workspace.",
      ),
    )

  let assert Ok(sender_bot) =
    bot_registry.create_bot(
      rig.bots,
      bot.BotParams(
        name: "lead",
        description: "",
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: Some("You are lead."),
        tools: None,
        mcp_servers: [],
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )
  let assert Ok(target_bot) =
    bot_registry.create_bot(
      rig.bots,
      bot.BotParams(
        name: "specialist",
        description: "",
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: Some("You are specialist."),
        tools: None,
        mcp_servers: [],
        context_window: None,
        workspace_mode: bot.WorkspaceBot,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )

  let assert Ok(parent) =
    thread_create.create_thread_from_bot_in_project(
      rig.bots,
      rig.providers,
      rig.projects,
      rig.registry,
      sender_bot.id,
      Some("apollo"),
    )

  // Deliver a bot_message from `parent` to `specialist` to spawn a DM channel.
  let assert delivery.Delivered(dm_id) =
    thread_registry.deliver(
      rig.registry,
      delivery.Request(
        from_thread_id: parent.id,
        from_bot_id: sender_bot.id,
        from_bot_name: sender_bot.name,
        to: target_bot.name,
        text: "Please inspect the shared files.",
        depth: 1,
      ),
    )

  let assert Ok(parent_stored) = rig.seam.get_thread(parent.id)
  let assert Ok(dm_stored) = rig.seam.get_thread(dm_id)

  // DM channel inherited project_slug, shared workspace, and frozen brief.
  should.equal(dm_stored.summary.meta.parent_thread_id, Some(parent.id))
  should.equal(dm_stored.summary.meta.project_slug, Some("apollo"))
  should.equal(
    dm_stored.system_prompt,
    "You are specialist.\n\n## Project: Apollo (apollo)\n\nMoon landing workspace.",
  )
  let assert Some(pws) = parent_stored.summary.workspaces
  let assert Some(dws) = dm_stored.summary.workspaces
  should.equal(dws.workspace_id, pws.workspace_id)
  should.equal(dws.rel_path, "projects/apollo")
  should.not_equal(dws.tmp_id, pws.tmp_id)

  let _ = simplifile.delete(root)
}

pub fn project_delete_archives_locks_subtree_and_refuses_restore_test() {
  let root = temp_workspace_root("delete_cascade")
  let rig = start_rig(Some(root))

  let assert Ok(_) =
    project_registry.create_project(
      rig.projects,
      ProjectParams(slug: "sunset", name: "Sunset", brief: "Closing down."),
    )
  let assert Ok(target_bot) =
    bot_registry.create_bot(
      rig.bots,
      bot.BotParams(
        name: "helper",
        description: "",
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        tools: None,
        mcp_servers: [],
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )

  let assert Ok(parent) =
    thread_create.create_thread_from_bot_in_project(
      rig.bots,
      rig.providers,
      rig.projects,
      rig.registry,
      store_mock.fixture_bot_id,
      Some("sunset"),
    )
  should.be_true(thread_registry.set_pinned(rig.registry, parent.id, True))

  // Spawn a DM channel under `parent`.
  let assert delivery.Delivered(dm_id) =
    thread_registry.deliver(
      rig.registry,
      delivery.Request(
        from_thread_id: parent.id,
        from_bot_id: store_mock.fixture_bot_id,
        from_bot_name: "fixture",
        to: target_bot.name,
        text: "hi",
        depth: 1,
      ),
    )

  // Materialize the project workspace directory on disk to verify disk GC.
  let ws_dir = root <> "/projects/sunset"
  let assert Ok(Nil) = simplifile.create_directory_all(ws_dir)
  let assert Ok(Nil) = simplifile.write(ws_dir <> "/notes.txt", "bye")

  // Delete the project.
  let assert Ok(deleted) =
    project_registry.delete_project(rig.projects, "sunset")
  should.be_true(list.contains(deleted.archived_thread_ids, parent.id))
  should.be_true(list.contains(deleted.archived_thread_ids, dm_id))
  should.equal(list.length(deleted.tombstoned_workspaces), 1)

  // Sidebar summary shows parent archived, unpinned, read_only, with slug provenance.
  let assert Ok(parent_summary) =
    thread_registry.list_threads(rig.registry)
    |> list.find(fn(s) { s.id == parent.id })
  should.equal(parent_summary.archived, True)
  should.equal(parent_summary.pinned, False)
  should.equal(parent_summary.read_only, True)
  should.equal(parent_summary.project_slug, Some("sunset"))

  // Both store rows are archived, read_only, and have workspaces detached.
  let assert Ok(st_parent) = rig.seam.get_thread(parent.id)
  let assert Ok(st_dm) = rig.seam.get_thread(dm_id)
  should.equal(st_parent.summary.meta.archived, True)
  should.equal(st_parent.summary.meta.read_only, True)
  should.equal(st_parent.summary.workspaces, None)
  should.equal(st_dm.summary.meta.archived, True)
  should.equal(st_dm.summary.meta.read_only, True)
  should.equal(st_dm.summary.workspaces, None)

  // Restore is refused on read_only threads (both registry and store).
  should.equal(
    thread_registry.set_archived(rig.registry, parent.id, False),
    False,
  )
  should.equal(thread_registry.set_archived(rig.registry, dm_id, False), False)
  let assert Ok(Nil) = rig.seam.unarchive(parent.id)
  let assert Ok(st_after_unarchive) = rig.seam.get_thread(parent.id)
  should.equal(st_after_unarchive.summary.meta.archived, True)

  // Live thread actor refuses human Sends and manual compaction immediately.
  let assert Ok(parent_actor) = thread_registry.get(rig.registry, parent.id)
  case thread.send_message(parent_actor, "still alive?") {
    thread.Refused(_) -> Nil
    _ -> should.fail()
  }
  case thread.compact(parent_actor, None) {
    thread.CompactRefused(_) -> Nil
    _ -> should.fail()
  }

  // Workspace disk GC removes `projects/sunset` and drops the tombstone row.
  wait_until(50, fn() {
    let dir_gone = case simplifile.is_directory(ws_dir) {
      Ok(False) -> True
      _ -> False
    }
    let tombstone_gone =
      !list.any(store_mock.workspaces(rig.mock), fn(w) {
        w.id == "ws-project-sunset"
      })
    dir_gone && tombstone_gone
  })
  |> should.be_true

  let _ = simplifile.delete(root)
}

pub fn project_delete_waits_for_inflight_worker_before_disk_gc_test() {
  let root = temp_workspace_root("inflight_gc")
  let suffix = int.to_string(timing.now_us())
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let cfg = test_config(Some(root))

  let started_sig = process.new_subject()
  let cancelled_sig = process.new_subject()

  let blocking_runner = fn(
    _endpoint,
    tr,
    cancel,
    _delivery,
    _env,
    _call_context,
    _skills,
    _emit,
  ) {
    let release_sig = process.new_subject()
    process.send(started_sig, release_sig)
    // Wait for cancel from `CancelTurn`.
    let _ = process.receive(cancel, 5000)
    process.send(cancelled_sig, Nil)
    // Hold worker alive until the test releases it so we can prove disk GC waits.
    let _ = process.receive(release_sig, 5000)
    thread.StreamStopped(transcript: tr, usage: None)
  }

  let custom_toolset =
    thread.Toolset(
      names: ["bash"],
      specs: [],
      runner: blocking_runner,
      utility_runner: fn(_endpoint, _tr, _cancel, _tags) { Error("unused") },
      compaction_runner: fn(
        _endpoint,
        _tr,
        _cutoff,
        _focus,
        _budget,
        _bpt,
        _cancel,
      ) {
        Error("unused")
      },
    )

  let bots_name = process.new_name("proj_gc_bots_" <> suffix)
  let registry_name = process.new_name("proj_gc_reg_" <> suffix)
  let projects_name = process.new_name("proj_gc_projs_" <> suffix)
  let factory_name = process.new_name("proj_gc_fac_" <> suffix)

  let assert Ok(started_projects) =
    project_registry.start(seam, projects_name, fn(slug, thread_ids) {
      thread_registry.notify_project_deleted(registry_name, slug, thread_ids)
    })
  let projects = started_projects.data

  let assert Ok(_) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(started_registry) =
    thread_registry.start_with_toolset_and_projects(
      cfg,
      factory_supervisor.get_by_name(factory_name),
      registry_name,
      seam,
      custom_toolset,
      fn() { [] },
      fixture_resolver(),
      bots_name,
      projects_name,
      dict.new(),
      dict.new(),
    )
  let registry = started_registry.data

  let assert Ok(_) =
    project_registry.create_project(
      projects,
      ProjectParams(slug: "busy", name: "Busy", brief: ""),
    )
  let assert Ok(summary) =
    thread_registry.create_with_toolset(
      registry,
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        bot_id: store_mock.fixture_bot_id,
        toolset: Some(["bash"]),
        mcp_servers: [],
        parent_thread_id: None,
        project_slug: Some("busy"),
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
      custom_toolset,
    )

  let ws_dir = root <> "/projects/busy"
  let assert Ok(Nil) = simplifile.create_directory_all(ws_dir)
  let assert Ok(Nil) = simplifile.write(ws_dir <> "/active.txt", "working")

  // Kick off an in-flight turn on the project thread.
  let assert Ok(actor_sub) = thread_registry.get(registry, summary.id)
  should.equal(thread.send_message(actor_sub, "run work"), thread.Sent)
  let assert Ok(release_sig) = process.receive(started_sig, 2000)

  // Delete the project while the turn worker is running.
  let assert Ok(_) = project_registry.delete_project(projects, "busy")

  // Worker received its cancel signal from `CancelTurn`.
  let assert Ok(Nil) = process.receive(cancelled_sig, 2000)

  // While the worker is still alive, disk GC must NOT have deleted `projects/busy`.
  process.sleep(80)
  simplifile.is_directory(ws_dir) |> should.equal(Ok(True))

  // Release the worker; once it exits, disk GC removes `projects/busy`.
  process.send(release_sig, Nil)
  wait_until(50, fn() {
    case simplifile.is_directory(ws_dir) {
      Ok(False) -> True
      _ -> False
    }
  })
  |> should.be_true

  let _ = simplifile.delete(root)
}

/// Phase 3: compiled-in plugins receive the active project's `CallContext`
/// on root project threads (including updated display names after rename),
/// on inherited bot DM channels, after hydration, and `project: None` on
/// unassigned threads.
pub fn plugin_call_context_delivered_for_project_dm_unassigned_and_hydration_test() {
  let suffix = int.to_string(timing.now_us())
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)

  let seen_ctx = process.new_subject()
  let inspect_def =
    tool_provider.ToolDef(
      name: "inspect",
      title: None,
      description: "Inspect CallContext",
      parameters_json: "{\"type\":\"object\",\"properties\":{}}",
    )
  let test_plugin =
    tool_provider.Plugin(
      name: "ctxprobe",
      tools: [inspect_def],
      call: fn(ctx, _tool, _args) {
        process.send(seen_ctx, ctx)
        Ok("ok")
      },
      timeout_ms: None,
    )
  let plugin_name = process.new_name("nexus_plugin_ctxprobe_" <> suffix)
  let assert Ok(_) = plugin.start_named(test_plugin, plugin_name)
  let assert Ok(provider_table) =
    plugin.catalog_entries(
      default_timeout_ms: 2000,
      max_output_chars: 1000,
      p: test_plugin,
      name: plugin_name,
      table: dict.new(),
      defs: [inspect_def],
    )

  let cfg = test_config(None)
  let assert Ok(plugin_specs) =
    tools.by_names_with(cfg, provider_table, ["ctxprobe__inspect"])

  let run_plugin_tool = fn(
    _endpoint,
    tr,
    cancel,
    delivery_ctx,
    environment,
    call_context,
    _skills,
    _emit,
  ) {
    let ctx =
      tools.ToolCtx(
        cancel: cancel,
        delivery: delivery_ctx,
        environment: environment,
        call_context: call_context,
        skills: option.None,
      )
    let assert Ok("ok") =
      tools.execute(plugin_specs, ctx, "ctxprobe__inspect", "{}")
    thread.StreamDone(
      openai.StreamStats(
        ttft_ms: Some(1),
        duration_ms: 1,
        token_deltas: 1,
        reasoning_deltas: 0,
        tool_call_deltas: 0,
        events_parsed: 1,
        decode_errors: 0,
        saw_done: True,
        usage: None,
      ),
      transcript.append_assistant(tr, "checked"),
    )
  }

  let plugin_bundle =
    thread.Toolset(
      names: ["ctxprobe__inspect"],
      specs: plugin_specs,
      runner: run_plugin_tool,
      utility_runner: fn(_, _, _, _) { Error("unused") },
      compaction_runner: fn(_, _, _, _, _, _, _) { Error("unused") },
    )

  let bots_name = process.new_name("proj_ctx_bots_" <> suffix)
  let registry_name = process.new_name("proj_ctx_reg_" <> suffix)
  let factory_name = process.new_name("proj_ctx_fac_" <> suffix)
  let projects_name = process.new_name("proj_ctx_proj_" <> suffix)

  let assert Ok(started_bots) =
    bot_registry.start(
      seam,
      bots_name,
      fn(names) { Ok(names) },
      fn(servers) { Ok(servers) },
      fn() { bot_registry.ToolCatalog([]) },
    )
  let assert Ok(started_projects) =
    project_registry.start(seam, projects_name, fn(slug, thread_ids) {
      thread_registry.notify_project_deleted(registry_name, slug, thread_ids)
    })
  let assert Ok(_) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(started_registry) =
    thread_registry.start_with_toolset_and_projects(
      cfg,
      factory_supervisor.get_by_name(factory_name),
      registry_name,
      seam,
      plugin_bundle,
      fn() { [] },
      fixture_resolver(),
      bots_name,
      projects_name,
      provider_table,
      dict.new(),
    )
  let bots = started_bots.data
  let projects = started_projects.data
  let registry = started_registry.data

  let assert Ok(sender_bot) =
    bot_registry.create_bot(
      bots,
      bot.BotParams(
        name: "AlphaBot",
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: Some("Alpha"),
        tools: Some(["ctxprobe__inspect"]),
        mcp_servers: [],
        description: "",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )
  let assert Ok(target_bot) =
    bot_registry.create_bot(
      bots,
      bot.BotParams(
        name: "BetaBot",
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: Some("Beta"),
        tools: Some(["ctxprobe__inspect"]),
        mcp_servers: [],
        description: "",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )

  let assert Ok(_) =
    project_registry.create_project(
      projects,
      ProjectParams(slug: "acme", name: "Acme Corp", brief: "Shared work"),
    )

  // 1. Root project thread delivers ProjectContext(slug: "acme", name: "Acme Corp").
  let assert Ok(root_summary) =
    thread_registry.create_with_toolset(
      registry,
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        bot_id: sender_bot.id,
        toolset: Some(["ctxprobe__inspect"]),
        mcp_servers: [],
        parent_thread_id: None,
        project_slug: Some("acme"),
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
      plugin_bundle,
    )
  let assert Ok(root_actor) = thread_registry.get(registry, root_summary.id)
  should.equal(thread.send_message(root_actor, "ping"), thread.Sent)
  should.equal(
    process.receive(seen_ctx, 5000),
    Ok(tool_provider.CallContext(
      project: Some(tool_provider.ProjectContext(
        slug: "acme",
        name: "Acme Corp",
      )),
      thread_id: Some(root_summary.id),
      bot_id: Some(sender_bot.id),
    )),
  )

  // 2. Renaming the project updates `ProjectContext.name` on the next turn
  //    while keeping `slug` immutable.
  let assert Ok(_) =
    project_registry.update_project(
      projects,
      "acme",
      ProjectUpdate(name: Some("Acme Labs"), brief: Some("Shared work")),
    )
  // Wait for turn 1 to settle before sending turn 2.
  wait_until(50, fn() {
    case thread.send_message(root_actor, "ping 2") {
      thread.Sent -> True
      _ -> False
    }
  })
  |> should.be_true
  should.equal(
    process.receive(seen_ctx, 5000),
    Ok(tool_provider.CallContext(
      project: Some(tool_provider.ProjectContext(
        slug: "acme",
        name: "Acme Labs",
      )),
      thread_id: Some(root_summary.id),
      bot_id: Some(sender_bot.id),
    )),
  )

  // 3. Unassigned thread delivers `project: None`.
  let assert Ok(plain_summary) =
    thread_registry.create_with_toolset(
      registry,
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        bot_id: sender_bot.id,
        toolset: Some(["ctxprobe__inspect"]),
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
      plugin_bundle,
    )
  let assert Ok(plain_actor) = thread_registry.get(registry, plain_summary.id)
  should.equal(thread.send_message(plain_actor, "ping plain"), thread.Sent)
  should.equal(
    process.receive(seen_ctx, 5000),
    Ok(tool_provider.CallContext(
      project: None,
      thread_id: Some(plain_summary.id),
      bot_id: Some(sender_bot.id),
    )),
  )

  // 4. Inherited DM channel receives the parent's project context + its own
  //    thread_id and target bot_id immediately on delivery.
  let assert delivery.Delivered(dm_id) =
    thread_registry.deliver(
      registry,
      delivery.Request(
        from_thread_id: root_summary.id,
        from_bot_id: sender_bot.id,
        from_bot_name: sender_bot.name,
        to: target_bot.name,
        text: "hello dm",
        depth: 1,
      ),
    )
  should.equal(
    process.receive(seen_ctx, 5000),
    Ok(tool_provider.CallContext(
      project: Some(tool_provider.ProjectContext(
        slug: "acme",
        name: "Acme Labs",
      )),
      thread_id: Some(dm_id),
      bot_id: Some(target_bot.id),
    )),
  )

  // 5. Restart a fresh registry over the same store and verify hydration
  //    preserves `CallContext` on both the DM channel and root project thread.
  let registry_name2 = process.new_name("proj_ctx_reg2_" <> suffix)
  let factory_name2 = process.new_name("proj_ctx_fac2_" <> suffix)
  let assert Ok(_) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name2))
  let assert Ok(started_registry2) =
    thread_registry.start_with_toolset_and_projects(
      cfg,
      factory_supervisor.get_by_name(factory_name2),
      registry_name2,
      seam,
      plugin_bundle,
      fn() { [] },
      fixture_resolver(),
      bots_name,
      projects_name,
      provider_table,
      dict.new(),
    )
  let registry2 = started_registry2.data

  let assert Ok(dm_actor) = thread_registry.get(registry2, dm_id)
  should.equal(thread.send_message(dm_actor, "dm turn"), thread.Sent)
  should.equal(
    process.receive(seen_ctx, 5000),
    Ok(tool_provider.CallContext(
      project: Some(tool_provider.ProjectContext(
        slug: "acme",
        name: "Acme Labs",
      )),
      thread_id: Some(dm_id),
      bot_id: Some(target_bot.id),
    )),
  )

  let assert Ok(hydrated_root) = thread_registry.get(registry2, root_summary.id)
  should.equal(thread.send_message(hydrated_root, "hydrated turn"), thread.Sent)
  should.equal(
    process.receive(seen_ctx, 5000),
    Ok(tool_provider.CallContext(
      project: Some(tool_provider.ProjectContext(
        slug: "acme",
        name: "Acme Labs",
      )),
      thread_id: Some(root_summary.id),
      bot_id: Some(sender_bot.id),
    )),
  )

  // 6. Deleting the thread's bot scrubs `CallContext.bot_id` to `None` on
  //    subsequent turns of the live actor while keeping project context intact.
  thread_registry.bot_deleted(registry2, sender_bot.id)
  wait_until(50, fn() {
    case thread.send_message(hydrated_root, "after bot delete") {
      thread.Sent -> True
      _ -> False
    }
  })
  |> should.be_true
  should.equal(
    process.receive(seen_ctx, 5000),
    Ok(tool_provider.CallContext(
      project: Some(tool_provider.ProjectContext(
        slug: "acme",
        name: "Acme Labs",
      )),
      thread_id: Some(root_summary.id),
      bot_id: None,
    )),
  )
}
