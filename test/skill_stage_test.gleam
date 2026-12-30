//// Unit tests for Phase 3 of `docs/plans/skills.md`:
//// - `skill_stage.stage_thread_skills` (lazy materialization, 0o555/0o444
////   permissions, atomic re-staging over read-only files, stale file pruning,
////   persistence-first fail-closed behavior)
//// - `workspace.build_spawn_plan_with_skills` (`bwrap` `--ro-bind /skills` +
////   `NEXUS_SKILLS_DIR=/skills`, `nono` `--read` + `NEXUS_SKILLS_DIR` prelude,
////   `none` `NEXUS_SKILLS_DIR`)
//// - `workspace.bash` executing a staged executable script
//// - `skill.build_loader_with_staging` mounted-path hints

import filepath
import gleam/bit_array
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import nexus/bot
import nexus/skill
import nexus/store
import nexus/thread
import nexus/workspace
import nexus/workspace/skill_stage
import simplifile
import store_mock

fn test_summary(id: String, now: Int) -> store.StoredSummary {
  store.StoredSummary(
    id: id,
    provider_id: store_mock.fixture_provider_id,
    model: "alpha",
    meta: thread.ThreadMeta(
      title: "",
      title_source: thread.AutoTitle,
      tags: [],
      tags_manual: [],
      tags_source: thread.AutoTags,
      pinned: False,
      archived: False,
      created_at: now,
      bot_id: None,
      parent_thread_id: None,
      project_slug: None,
      schedule_id: None,
      read_only: False,
    ),
    toolset: [],
    skills: [],
    workspace_root: None,
    workspaces: None,
    roster: None,
    last_active_at: now,
    message_count: 1,
    context_window: None,
    last_context_tokens: None,
    workspace_net: bot.NetNone,
    workspace_domains: [],
  )
}

fn fresh_root(tag: String) -> String {
  let root =
    "/tmp/nexus_skill_stage_test_"
    <> tag
    <> "_"
    <> int.to_string(int.random(1_000_000_000))
  let _ = simplifile.delete(root)
  let assert Ok(Nil) = simplifile.create_directory_all(root)
  root
}

fn mock_host(nix_store: Bool) -> workspace.HostProbe {
  workspace.HostProbe(
    resolve: fn(bin) {
      case bin {
        "bwrap" -> Ok("/usr/bin/bwrap")
        "nono" -> Ok("/usr/bin/nono")
        "bash" -> Ok("/usr/bin/bash")
        "setsid" -> Ok("/usr/bin/setsid")
        "prlimit" -> Error(Nil)
        _ -> Error(Nil)
      }
    },
    is_executable: fn(path) {
      string.ends_with(path, "/bash")
      || string.ends_with(path, "/bwrap")
      || string.ends_with(path, "/nono")
      || string.ends_with(path, "/setsid")
    },
    path_exists: fn(path) {
      path == "/usr" || path == "/bin" || { nix_store && path == "/nix/store" }
    },
    is_dir: fn(path) {
      path == "/usr" || path == "/bin" || { nix_store && path == "/nix/store" }
    },
    inherited_path: "/usr/bin:/bin",
    cgroup_dir: None,
  )
}

fn has_subsequence(haystack: List(String), needle: List(String)) -> Bool {
  case needle {
    [] -> True
    _ ->
      case haystack {
        [] -> False
        [_, ..tail] ->
          case list.take(haystack, list.length(needle)) == needle {
            True -> True
            False -> has_subsequence(tail, needle)
          }
      }
  }
}

pub fn stage_thread_skills_noop_when_no_db_files_test() {
  let root = fresh_root("noop")
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let deps =
    skill_stage.StageDeps(
      ensure_skill_workspace: seam.ensure_skill_workspace,
      list_skill_files: seam.list_skill_files,
      now: fn() { 1_700_000_000 },
    )

  // Empty bindings -> Ok(None), no workspace row, no directory on disk.
  skill_stage.stage_thread_skills(deps, root, "t1", [])
  |> should.equal(Ok(None))

  // Built-in or deleted DB binding -> Ok(None).
  skill_stage.stage_thread_skills(deps, root, "t1", [
    skill.ThreadSkill(name: "nexus", binding: skill.BuiltinBinding("nexus")),
    skill.ThreadSkill(name: "gone", binding: skill.DbBinding(None)),
  ])
  |> should.equal(Ok(None))

  // DB skill with 0 bundled files -> Ok(None), no workspace row created.
  let assert Ok(Nil) =
    seam.insert_skill(skill.StoredSkill(
      id: "sk1",
      name: "plain",
      description: "No files",
      body: "Body",
      bot_count: 0,
      created_at: 100,
      updated_at: 100,
    ))
  skill_stage.stage_thread_skills(deps, root, "t1", [
    skill.ThreadSkill(name: "plain", binding: skill.DbBinding(Some("sk1"))),
  ])
  |> should.equal(Ok(None))
  store_mock.workspaces(mock) |> should.equal([])
  simplifile.is_directory(root <> "/skills/t1") |> should.equal(Ok(False))
  let _ = simplifile.delete(root)
}

pub fn stage_thread_skills_materializes_permissions_restages_and_prunes_test() {
  let root = fresh_root("stage")
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_bot(seam)
  let now = 1_700_000_000

  let summary = test_summary("t1", now)
  let assert Ok(Nil) = seam.insert_thread(summary, "system")

  let assert Ok(Nil) =
    seam.insert_skill(skill.StoredSkill(
      id: "sk1",
      name: "deploy",
      description: "Deploy scripts",
      body: "Run check.sh",
      bot_count: 0,
      created_at: now,
      updated_at: now,
    ))
  let assert Ok(Nil) =
    seam.insert_skill(skill.StoredSkill(
      id: "sk2",
      name: "unbound-secret",
      description: "Not bound to t1",
      body: "Secret",
      bot_count: 0,
      created_at: now,
      updated_at: now,
    ))
  let assert Ok(Nil) =
    seam.upsert_skill_file(skill.StoredSkillFile(
      skill_id: "sk1",
      path: "scripts/check.sh",
      content: "#!/bin/sh\necho v1\n",
      executable: True,
      updated_at: now,
    ))
  let assert Ok(Nil) =
    seam.upsert_skill_file(skill.StoredSkillFile(
      skill_id: "sk1",
      path: "references/guide.md",
      content: "# Guide v1\n",
      executable: False,
      updated_at: now,
    ))
  let assert Ok(Nil) =
    seam.upsert_skill_file(skill.StoredSkillFile(
      skill_id: "sk2",
      path: "scripts/secret.sh",
      content: "#!/bin/sh\necho SECRET\n",
      executable: True,
      updated_at: now,
    ))

  let deps =
    skill_stage.StageDeps(
      ensure_skill_workspace: seam.ensure_skill_workspace,
      list_skill_files: seam.list_skill_files,
      now: fn() { now },
    )
  let bindings = [
    skill.ThreadSkill(name: "deploy", binding: skill.DbBinding(Some("sk1"))),
  ]

  let assert Ok(Some(staged_dir)) =
    skill_stage.stage_thread_skills(deps, root, "t1", bindings)
  staged_dir |> should.equal(root <> "/skills/t1")

  // Workspace row tracked as kind='skill'.
  let assert [ws] = store_mock.workspaces(mock)
  ws.id |> should.equal("ws-skill-t1")
  ws.kind |> should.equal(store.SkillWorkspace)
  ws.rel_path |> should.equal("skills/t1")

  // Files materialized with exact permissions (0o555 executable, 0o444 ro).
  let script_path = staged_dir <> "/deploy/scripts/check.sh"
  let ref_path = staged_dir <> "/deploy/references/guide.md"
  simplifile.read(script_path) |> should.equal(Ok("#!/bin/sh\necho v1\n"))
  simplifile.read(ref_path) |> should.equal(Ok("# Guide v1\n"))

  let assert Ok(script_info) = simplifile.file_info(script_path)
  int.bitwise_and(script_info.mode, 0o777) |> should.equal(0o555)
  let assert Ok(ref_info) = simplifile.file_info(ref_path)
  int.bitwise_and(ref_info.mode, 0o777) |> should.equal(0o444)

  // Unbound skill was NOT staged.
  simplifile.is_directory(staged_dir <> "/unbound-secret")
  |> should.equal(Ok(False))

  // Re-staging updates read-only files atomically and prunes deleted files.
  let assert Ok(Nil) =
    seam.upsert_skill_file(skill.StoredSkillFile(
      skill_id: "sk1",
      path: "scripts/check.sh",
      content: "#!/bin/sh\necho v2\n",
      executable: True,
      updated_at: now + 10,
    ))
  let assert Ok(True) = seam.delete_skill_file("sk1", "references/guide.md")

  let assert Ok(Some(staged_dir2)) =
    skill_stage.stage_thread_skills(deps, root, "t1", bindings)
  staged_dir2 |> should.equal(staged_dir)
  simplifile.read(script_path) |> should.equal(Ok("#!/bin/sh\necho v2\n"))
  simplifile.is_file(ref_path) |> should.equal(Ok(False))

  // Deleting the LAST bundled file cleans up the previously staged dir and
  // returns Ok(None) so stale files do not linger on disk.
  let assert Ok(True) = seam.delete_skill_file("sk1", "scripts/check.sh")
  skill_stage.stage_thread_skills(deps, root, "t1", bindings)
  |> should.equal(Ok(None))
  simplifile.is_directory(staged_dir) |> should.equal(Ok(False))

  let _ = simplifile.delete(root)
}

pub fn stage_thread_skills_rejects_symlinked_staging_components_test() {
  let root = fresh_root("symlink")
  let outside = fresh_root("outside")
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_bot(seam)
  let now = 1_700_000_000

  let summary = test_summary("t1", now)
  let assert Ok(Nil) = seam.insert_thread(summary, "system")
  let assert Ok(Nil) =
    seam.insert_skill(skill.StoredSkill(
      id: "sk1",
      name: "deploy",
      description: "Deploy",
      body: "Body",
      bot_count: 0,
      created_at: now,
      updated_at: now,
    ))
  let assert Ok(Nil) =
    seam.upsert_skill_file(skill.StoredSkillFile(
      skill_id: "sk1",
      path: "scripts/check.sh",
      content: "#!/bin/sh\necho hi\n",
      executable: True,
      updated_at: now,
    ))

  // Plant a symlink at <root>/skills/t1 pointing outside workspace_root.
  let assert Ok(Nil) = simplifile.create_directory_all(root <> "/skills")
  let assert Ok(Nil) =
    simplifile.create_symlink(to: outside, from: root <> "/skills/t1")

  let deps =
    skill_stage.StageDeps(
      ensure_skill_workspace: seam.ensure_skill_workspace,
      list_skill_files: seam.list_skill_files,
      now: fn() { now },
    )
  skill_stage.stage_thread_skills(deps, root, "t1", [
    skill.ThreadSkill(name: "deploy", binding: skill.DbBinding(Some("sk1"))),
  ])
  |> should.be_error
  simplifile.is_directory(outside <> "/deploy") |> should.equal(Ok(False))

  let _ = simplifile.delete(root)
  let _ = simplifile.delete(outside)
}

pub fn stage_thread_skills_fails_closed_when_workspace_register_fails_test() {
  let root = fresh_root("failclosed")
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let now = 1_700_000_000

  let assert Ok(Nil) =
    seam.insert_skill(skill.StoredSkill(
      id: "sk1",
      name: "deploy",
      description: "Deploy",
      body: "Body",
      bot_count: 0,
      created_at: now,
      updated_at: now,
    ))
  let assert Ok(Nil) =
    seam.upsert_skill_file(skill.StoredSkillFile(
      skill_id: "sk1",
      path: "scripts/check.sh",
      content: "#!/bin/sh\necho hi\n",
      executable: True,
      updated_at: now,
    ))

  // Thread "missing-thread" does not exist in store -> ensure_skill_workspace
  // fails, and NO directory is created on disk.
  let deps =
    skill_stage.StageDeps(
      ensure_skill_workspace: seam.ensure_skill_workspace,
      list_skill_files: seam.list_skill_files,
      now: fn() { now },
    )
  skill_stage.stage_thread_skills(deps, root, "missing-thread", [
    skill.ThreadSkill(name: "deploy", binding: skill.DbBinding(Some("sk1"))),
  ])
  |> should.be_error
  simplifile.is_directory(root <> "/skills/missing-thread")
  |> should.equal(Ok(False))
  let _ = simplifile.delete(root)
}

pub fn build_spawn_plan_with_skills_mounts_readonly_across_backends_test() {
  let host = mock_host(False)
  let ws_dir = "/srv/ws/threads/t1"
  let tmp_dir = Some("/srv/ws/tmp/t1")
  let skills_dir = Some("/srv/ws/skills/t1")

  // 1. bwrap: --ro-bind <dir> /skills + NEXUS_SKILLS_DIR=/skills
  let bwrap_cfg =
    workspace.SandboxConfig(
      ..workspace.default_sandbox(),
      backend: workspace.SandboxBwrap,
    )
  let assert Ok(bwrap_plan) =
    workspace.build_spawn_plan_with_skills(
      sandbox: bwrap_cfg,
      host: host,
      workspace_dir: ws_dir,
      tmp_dir: tmp_dir,
      skills_dir: skills_dir,
      network: workspace.NetworkOffline,
      command: "echo hi",
    )
  has_subsequence(bwrap_plan.argv, ["--ro-bind", "/srv/ws/skills/t1", "/skills"])
  |> should.be_true
  list.contains(bwrap_plan.allow_env, #("NEXUS_SKILLS_DIR", "/skills"))
  |> should.be_true

  let assert Ok(bwrap_no_skills) =
    workspace.build_spawn_plan_with_skills(
      sandbox: bwrap_cfg,
      host: host,
      workspace_dir: ws_dir,
      tmp_dir: tmp_dir,
      skills_dir: None,
      network: workspace.NetworkOffline,
      command: "echo hi",
    )
  list.contains(bwrap_no_skills.argv, "/skills") |> should.be_false
  list.any(bwrap_no_skills.allow_env, fn(kv) { kv.0 == "NEXUS_SKILLS_DIR" })
  |> should.be_false

  // 2. nono: --read <dir> + NEXUS_SKILLS_DIR export in prelude
  let nono_cfg =
    workspace.SandboxConfig(
      ..workspace.default_sandbox(),
      backend: workspace.SandboxNono,
      state_dir: Some("/var/lib/nexus/nono"),
    )
  let assert Ok(nono_plan) =
    workspace.build_spawn_plan_with_skills(
      sandbox: nono_cfg,
      host: host,
      workspace_dir: ws_dir,
      tmp_dir: tmp_dir,
      skills_dir: skills_dir,
      network: workspace.NetworkOffline,
      command: "echo hi",
    )
  has_subsequence(nono_plan.argv, ["--read", "/srv/ws/skills/t1"])
  |> should.be_true
  list.any(nono_plan.argv, fn(arg) {
    string.contains(arg, "export NEXUS_SKILLS_DIR='/srv/ws/skills/t1';")
  })
  |> should.be_true

  let assert Ok(nono_no_skills) =
    workspace.build_spawn_plan_with_skills(
      sandbox: nono_cfg,
      host: host,
      workspace_dir: ws_dir,
      tmp_dir: tmp_dir,
      skills_dir: None,
      network: workspace.NetworkOffline,
      command: "echo hi",
    )
  list.contains(nono_no_skills.argv, "/srv/ws/skills/t1") |> should.be_false
  list.any(nono_no_skills.argv, fn(arg) {
    string.contains(arg, "NEXUS_SKILLS_DIR")
  })
  |> should.be_false

  // 3. none: NEXUS_SKILLS_DIR in allow_env
  let none_cfg = workspace.default_sandbox()
  let assert Ok(none_plan) =
    workspace.build_spawn_plan_with_skills(
      sandbox: none_cfg,
      host: host,
      workspace_dir: ws_dir,
      tmp_dir: tmp_dir,
      skills_dir: skills_dir,
      network: workspace.NetworkOffline,
      command: "echo hi",
    )
  list.contains(none_plan.allow_env, #("NEXUS_SKILLS_DIR", "/srv/ws/skills/t1"))
  |> should.be_true
}

pub fn bash_executes_staged_skill_script_lazily_test() {
  let root = fresh_root("bash_exec")
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_bot(seam)
  let now = 1_700_000_000

  let summary = test_summary("t1", now)
  let assert Ok(Nil) = seam.insert_thread(summary, "system")
  let assert Ok(Nil) =
    seam.insert_skill(skill.StoredSkill(
      id: "sk1",
      name: "deploy",
      description: "Deploy helper",
      body: "Use scripts/hello.sh",
      bot_count: 0,
      created_at: now,
      updated_at: now,
    ))
  let assert Ok(Nil) =
    seam.upsert_skill_file(skill.StoredSkillFile(
      skill_id: "sk1",
      path: "scripts/hello.sh",
      content: "#!/bin/sh\necho staged-script-ok\n",
      executable: True,
      updated_at: now,
    ))

  let deps =
    skill_stage.StageDeps(
      ensure_skill_workspace: seam.ensure_skill_workspace,
      list_skill_files: seam.list_skill_files,
      now: fn() { now },
    )
  let bindings = [
    skill.ThreadSkill(name: "deploy", binding: skill.DbBinding(Some("sk1"))),
  ]
  let env =
    Some(workspace.Environment(
      workspace_root: root,
      thread_id: "t1",
      workspace_rel_path: Some("threads/t1"),
      tmp_rel_path: Some("tmp/t1"),
      workspace_net: workspace.NetNone,
      workspace_domains: [],
      roster: workspace.attached_targets(),
      remote: None,
      stage_skills: Some(fn() {
        skill_stage.stage_thread_skills(deps, root, "t1", bindings)
      }),
    ))
  let cancel = process.new_subject()
  let args =
    json.object([
      #("target", json.string("workspace")),
      #("command", json.string("\"$NEXUS_SKILLS_DIR/deploy/scripts/hello.sh\"")),
    ])
    |> json.to_string
  let assert Ok(out) =
    workspace.bash(
      timeout_ms: 5000,
      max_output_bytes: 8192,
      environment: env,
      cancel: cancel,
      arguments: args,
    )
  string.trim(out) |> should.equal("staged-script-ok")

  // Ensure nothing was copied into the writable workspace dir.
  simplifile.is_directory(filepath.join(root, "threads/t1/deploy"))
  |> should.equal(Ok(False))
  let _ = simplifile.delete(root)
}

pub fn build_loader_with_staging_includes_mounted_hint_only_when_applicable_test() {
  let db_reader =
    skill.DbSkillReader(
      get_skill: fn(id) {
        case id {
          "sk1" ->
            Ok(skill.StoredSkill(
              id: "sk1",
              name: "deploy",
              description: "Deploy",
              body: "Instructions.",
              bot_count: 0,
              created_at: 1,
              updated_at: 1,
            ))
          "sk2" ->
            Ok(skill.StoredSkill(
              id: "sk2",
              name: "no-files",
              description: "Plain",
              body: "Plain instructions.",
              bot_count: 0,
              created_at: 1,
              updated_at: 1,
            ))
          _ -> Error("not found")
        }
      },
      list_file_paths: fn(id) {
        case id {
          "sk1" -> Ok(["scripts/check.sh"])
          _ -> Ok([])
        }
      },
      get_file: fn(_, _) { Error("no stored skill file") },
    )
  let builtin =
    skill.SkillSource(
      kind: skill.Builtin,
      list: fn() { [skill.SkillSummary(skill.Builtin, "nexus", "Docs")] },
      read: fn(_, _, _) { Ok(skill.SkillBody("Docs body", ["bots.md"])) },
    )
  let bindings = [
    skill.ThreadSkill("deploy", skill.DbBinding(Some("sk1"))),
    skill.ThreadSkill("no-files", skill.DbBinding(Some("sk2"))),
    skill.ThreadSkill("nexus", skill.BuiltinBinding("nexus")),
  ]

  // bwrap hint: /skills/<name>/ (also $NEXUS_SKILLS_DIR/<name>/)
  let bwrap_loader =
    skill.build_loader_with_staging(
      bindings,
      db_reader,
      [builtin],
      skill.default_max_bytes,
      Some(skill.BwrapMounted),
    )
  let assert Ok(bwrap_out) = bwrap_loader.read("deploy", None)
  string.contains(
    bwrap_out,
    "Scripts and bundled files are available read-only under /skills/deploy/ (also $NEXUS_SKILLS_DIR/deploy/).",
  )
  |> should.be_true

  // DB skill with 0 bundled files omits hint even with bwrap prefix.
  let assert Ok(plain_out) = bwrap_loader.read("no-files", None)
  string.contains(plain_out, "/skills/") |> should.be_false

  // Built-in skill omits mounted hint (only DB skill_file rows are staged).
  let assert Ok(builtin_out) = bwrap_loader.read("nexus", None)
  string.contains(builtin_out, "/skills/") |> should.be_false

  // nono/none hint: $NEXUS_SKILLS_DIR/<name>/
  let nono_loader =
    skill.build_loader_with_staging(
      bindings,
      db_reader,
      [builtin],
      skill.default_max_bytes,
      Some(skill.PathPrefix("$NEXUS_SKILLS_DIR")),
    )
  let assert Ok(nono_out) = nono_loader.read("deploy", None)
  string.contains(
    nono_out,
    "Scripts and bundled files are available read-only under $NEXUS_SKILLS_DIR/deploy/.",
  )
  |> should.be_true

  // Workspace-less thread (None): omits hint.
  let no_ws_loader =
    skill.build_loader_with_staging(
      bindings,
      db_reader,
      [builtin],
      skill.default_max_bytes,
      None,
    )
  let assert Ok(no_ws_out) = no_ws_loader.read("deploy", None)
  string.contains(no_ws_out, "available read-only under") |> should.be_false
  // Confirm byte size is finite and clean
  should.be_true(bit_array.byte_size(<<no_ws_out:utf8>>) > 0)
}
