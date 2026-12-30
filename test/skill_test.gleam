import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/factory_supervisor
import gleam/string
import gleeunit/should
import glopenai/chat
import glopenai/config as oai_config
import lustre/element
import nexus/auth
import nexus/bot
import nexus/bot_registry
import nexus/config
import nexus/llm/openai
import nexus/llm/provider
import nexus/skill
import nexus/skill_builtin
import nexus/skill_cli
import nexus/skill_registry
import nexus/support/log
import nexus/thread
import nexus/thread/delivery
import nexus/thread/loop
import nexus/thread/thread_registry
import nexus/thread/transcript
import nexus/tools
import nexus/tools/tool_provider
import nexus/ui
import nexus/ui/settings as ui_settings
import nexus/web
import simplifile
import store_mock

fn test_cfg() -> config.Config {
  config.Config(
    encryption_key: "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=",
    sse_first_response_timeout_ms: 1000,
    stream_idle_timeout_ms: 1000,
    http_bind: "127.0.0.1",
    http_port: 0,
    ui_token: None,
    system_prompt: "You are a test assistant.",
    max_tool_iterations: 4,
    max_bot_hops: 4,
    http_fetch_max_bytes: 1024,
    http_fetch_timeout_ms: 1000,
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
    utility_delay_ms: 0,
    codemode: False,
    codemode_timeout_ms: 5000,
    codemode_max_output_chars: 8192,
    plugin_timeout_ms: 5000,
    plugin_max_output_chars: 8192,
    workspace_root: None,
    workspace_sandbox: config.SandboxNone,
    workspace_sandbox_bin: None,
    workspace_toolchain: None,
    workspace_state_dir: None,
    workspace_max_memory_mb: 1024,
    workspace_max_pids: 64,
    env_timeout_ms: 5000,
    env_max_output_bytes: 8192,
    node_idle_days: 7,
    log_level: log.Error,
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

// ---------------------------------------------------------------------------
// 1. Pure domain validation & Tier 1 `<available_skills>` formatting
// ---------------------------------------------------------------------------

pub fn skill_name_validation_test() {
  skill.validate_name("code-review") |> should.equal(Ok("code-review"))
  skill.validate_name("  a1-b2-c3  ") |> should.equal(Ok("a1-b2-c3"))
  skill.validate_name("x") |> should.equal(Ok("x"))

  // Uppercase is rejected loudly, never silently rewritten.
  skill.validate_name("Code-Review") |> should.equal(Error(skill.InvalidName))
  skill.validate_name("") |> should.equal(Error(skill.InvalidName))
  skill.validate_name("-leading") |> should.equal(Error(skill.InvalidName))
  skill.validate_name("trailing-") |> should.equal(Error(skill.InvalidName))
  skill.validate_name("double--hyphen")
  |> should.equal(Error(skill.InvalidName))
  skill.validate_name("under_score") |> should.equal(Error(skill.InvalidName))
  skill.validate_name(string.repeat("a", 65))
  |> should.equal(Error(skill.InvalidName))
}

pub fn skill_description_and_body_validation_test() {
  skill.validate_description("  line 1\n\tline 2\r\n  ")
  |> should.equal(Ok("line 1 line 2"))
  skill.validate_description("   \n\t ")
  |> should.equal(Error(skill.InvalidDescription))
  skill.validate_description(string.repeat("a", 1025))
  |> should.equal(Error(skill.DescriptionTooLong))

  skill.validate_body("  # Hello  ", 64) |> should.equal(Ok("# Hello"))
  skill.validate_body("   ", 64) |> should.equal(Error(skill.InvalidBody))
  skill.validate_body(string.repeat("x", 65), 64)
  |> should.equal(Error(skill.BodyTooLarge(64)))
}

pub fn skill_rel_path_validation_test() {
  skill.validate_rel_path("overview.md") |> should.equal(Ok("overview.md"))
  skill.validate_rel_path("references/api.md")
  |> should.equal(Ok("references/api.md"))

  skill.validate_rel_path("") |> should.equal(Error(skill.InvalidPath))
  skill.validate_rel_path("/etc/passwd")
  |> should.equal(Error(skill.InvalidPath))
  skill.validate_rel_path("../secret.md")
  |> should.equal(Error(skill.InvalidPath))
  skill.validate_rel_path("a/../b.md") |> should.equal(Error(skill.InvalidPath))
  skill.validate_rel_path("./a.md") |> should.equal(Error(skill.InvalidPath))
  skill.validate_rel_path("a//b.md") |> should.equal(Error(skill.InvalidPath))
  skill.validate_rel_path("a\\b.md") |> should.equal(Error(skill.InvalidPath))
  skill.validate_rel_path("a\u{0}b.md")
  |> should.equal(Error(skill.InvalidPath))
}

pub fn available_skills_formatting_determinism_and_escaping_test() {
  // 0 skills changes ZERO bytes.
  skill.append_available_skills("Base prompt.", [])
  |> should.equal("Base prompt.")

  // Sorted ascending by name, XML-escaped descriptions.
  let prompt =
    skill.append_available_skills("Base prompt.", [
      #("z-skill", "Use <tags> & </available_skills> safely"),
      #("a-skill", "First\nline"),
    ])
  let expected =
    "Base prompt.\n\n<available_skills>\n"
    <> "The following skills are available via the `read_skill` tool. When a"
    <> " user request matches a skill's description, call `read_skill` with"
    <> " its exact name to load the full instructions before proceeding.\n"
    <> "- `a-skill`: First line\n"
    <> "- `z-skill`: Use &lt;tags&gt; &amp; &lt;/available_skills&gt; safely\n"
    <> "</available_skills>"
  prompt |> should.equal(expected)
}

pub fn bundled_files_footer_separate_4kib_budget_test() {
  // Even a full-size body keeps the Bundled files footer under its own 4 KiB cap.
  let many_files =
    make_range(1, 200, [])
    |> list.map(fn(i) {
      "references/guide-" <> int.to_string(i) <> "-long-filename.md"
    })
  let rendered = skill.format_body_with_files("Body text", many_files, 16)
  should.be_true(string.starts_with(rendered, "Body text\n\nBundled files:\n"))
  should.be_true(string.contains(rendered, "... and "))
  let assert Ok(#(_head, footer)) =
    string.split_once(rendered, on: "\n\nBundled files:\n")
  let footer_full = "Bundled files:\n" <> footer
  should.be_true(string.byte_size(footer_full) <= 4096)
}

// ---------------------------------------------------------------------------
// 2. Built-in `priv/docs/` SkillSource & confinement
// ---------------------------------------------------------------------------

pub fn builtin_nexus_skill_reads_index_and_topics_test() {
  let src = skill_builtin.builtin_source()
  let listed = src.list()
  should.equal(list.length(listed), 1)
  let assert [summary] = listed
  summary.name |> should.equal("nexus")
  summary.source |> should.equal(skill.Builtin)

  let assert Ok(skill.SkillBody(body, files)) = src.read("nexus", None, 65_536)
  should.be_true(string.contains(body, "Nexus Self-Knowledge Index"))
  should.be_true(list.contains(files, "bots.md"))
  should.be_true(list.contains(files, "workspaces.md"))

  let assert Ok(skill.SkillFileContent(topic)) =
    src.read("nexus", Some("bots.md"), 65_536)
  should.be_true(string.contains(topic, "Frozen Thread Snapshots"))

  // Unknown file returns honest error listing available files.
  let assert Error(err) = src.read("nexus", Some("missing.md"), 65_536)
  should.be_true(string.contains(err, "has no file at"))

  // Traversal refused.
  let assert Error(_) = src.read("nexus", Some("../pico.min.css"), 65_536)
}

pub fn builtin_skill_source_rejects_escaping_symlink_test() {
  let root =
    "/tmp/nexus-skill-symlink-test-"
    <> int.to_string(process.self() |> hash_pid)
  let docs_dir = root <> "/docs"
  let outside = root <> "/secret.md"
  let _ = simplifile.delete_all([root])
  let assert Ok(Nil) = simplifile.create_directory_all(docs_dir)
  let assert Ok(Nil) = simplifile.write(docs_dir <> "/INDEX.md", "# Index")
  let assert Ok(Nil) = simplifile.write(outside, "TOP SECRET")
  let assert Ok(Nil) =
    simplifile.create_symlink(outside, docs_dir <> "/escape.md")

  let src = skill_builtin.from_docs_dir(docs_dir)
  let assert Ok(skill.SkillBody(_body, files)) = src.read("nexus", None, 65_536)
  // Even if symlink appeared or didn't, reading it MUST fail confinement.
  let res = src.read("nexus", Some("escape.md"), 65_536)
  case res {
    Error(_) -> Nil
    Ok(_) -> should.fail()
  }
  let _ = files
  let _ = simplifile.delete_all([root])
  Nil
}

@external(erlang, "erlang", "phash2")
fn hash_pid(term: a) -> Int

// ---------------------------------------------------------------------------
// 3. Skill registry & Bot registry validation
// ---------------------------------------------------------------------------

pub fn skill_registry_crud_and_reserved_builtin_guard_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let name = process.new_name("test_skill_reg")
  let assert Ok(started) =
    skill_registry.start(seam, name, [skill_builtin.builtin_source()], 65_536)
  let reg = started.data

  // Creating a DB skill colliding with reserved built-in "nexus" -> ReservedName (409).
  skill_registry.create(
    reg,
    skill.SkillParams(name: "nexus", description: "shadow", body: "nope"),
  )
  |> should.equal(Error(skill_registry.ReservedName))

  // Create valid DB skill -> sk1.
  let assert Ok(created) =
    skill_registry.create(
      reg,
      skill.SkillParams(
        name: "deploy-app",
        description: "Deploy guide",
        body: "# Deploy\nSteps here.",
      ),
    )
  created.id |> should.equal("sk1")
  created.read_only |> should.equal(False)

  // Duplicate name refused.
  skill_registry.create(
    reg,
    skill.SkillParams(name: "deploy-app", description: "dup", body: "dup"),
  )
  |> should.equal(Error(skill_registry.DuplicateName))

  // Static skill cannot be updated or deleted -> ReadOnly (405).
  skill_registry.update(
    reg,
    "builtin:nexus",
    skill.SkillUpdate(name: None, description: Some("hack"), body: None),
  )
  |> should.equal(Error(skill_registry.ReadOnly))
  skill_registry.delete(reg, "builtin:nexus")
  |> should.equal(Error(skill_registry.ReadOnly))

  // List merges DB + built-in.
  let assert Ok(all) = skill_registry.list_skills(reg)
  list.map(all, fn(s) { s.id })
  |> should.equal(["sk1", "builtin:nexus"])
}

pub fn bot_registry_skill_validation_and_chat_only_refusal_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)

  let assert Ok(Nil) =
    seam.insert_skill(skill.StoredSkill(
      id: "sk1",
      name: "deploy-app",
      description: "Deploy",
      body: "# Deploy",
      bot_count: 0,
      created_at: 100,
      updated_at: 100,
    ))
  let static_sources = [skill_builtin.builtin_source()]
  let bots_name = process.new_name("test_bot_reg_skills")
  let assert Ok(started) =
    bot_registry.start_with_skills(
      seam,
      bots_name,
      fn(names) { Ok(names) },
      fn(servers) { Ok(servers) },
      bot_registry.store_validate_skills(seam, static_sources),
      fn() { bot_registry.ToolCatalog([]) },
    )
  let bots = started.data

  // Valid DB + builtin refs succeed.
  let base_params =
    bot.BotParams(
      name: "Helper",
      description: "",
      provider_id: store_mock.fixture_provider_id,
      model: "alias-1",
      system_prompt: None,
      tools: None,
      mcp_servers: [],
      context_window: None,
      workspace_mode: bot.WorkspaceThread,
      workspace_net: bot.NetNone,
      workspace_domains: [],
      skill_mode: bot.SkillsSelected,
      skill_ids: ["sk1", "builtin:nexus"],
    )
  let assert Ok(saved) = bot_registry.create_bot(bots, base_params)
  saved.skill_ids |> should.equal(["builtin:nexus", "sk1"])

  // Unknown skill ref refused.
  let assert Error(bot_registry.InvalidSkills(_)) =
    bot_registry.create_bot(
      bots,
      bot.BotParams(..base_params, name: "BadRef", skill_ids: ["sk999"]),
    )

  // Chat-only bot with skills (selected or all) refused loudly.
  let assert Error(bot_registry.InvalidSkills(msg1)) =
    bot_registry.create_bot(
      bots,
      bot.BotParams(
        ..base_params,
        name: "ChatOnlySelected",
        tools: Some([]),
        skill_mode: bot.SkillsSelected,
        skill_ids: ["sk1"],
      ),
    )
  msg1 |> should.equal("chat-only bots cannot enable skills")

  let assert Error(bot_registry.InvalidSkills(msg2)) =
    bot_registry.create_bot(
      bots,
      bot.BotParams(
        ..base_params,
        name: "ChatOnlyAll",
        tools: Some([]),
        skill_mode: bot.SkillsAll,
        skill_ids: [],
      ),
    )
  msg2 |> should.equal("chat-only bots cannot enable skills")

  // Conflicting duplicate resolved skill name (e.g. disk:deploy-app + sk1 named deploy-app) refused.
  let fake_disk =
    skill.SkillSource(
      kind: skill.Disk,
      list: fn() {
        [
          skill.SkillSummary(
            source: skill.Disk,
            name: "deploy-app",
            description: "disk dup",
          ),
        ]
      },
      read: fn(_, _, _) { Error("unused") },
    )
  let dup_validator =
    bot_registry.store_validate_skills(seam, [fake_disk, ..static_sources])
  let assert Error(dup_err) = dup_validator(["sk1", "disk:deploy-app"])
  should.be_true(string.contains(dup_err, "conflicting duplicate skill name"))
}

// ---------------------------------------------------------------------------
// 4. `read_skill` tool execution (happy, unknown, renamed, deleted, built-in)
// ---------------------------------------------------------------------------

pub fn read_skill_tool_happy_unknown_renamed_and_deleted_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let assert Ok(Nil) =
    seam.insert_skill(skill.StoredSkill(
      id: "sk1",
      name: "deploy-v1",
      description: "Deploy",
      body: "# Deploy v1 instructions",
      bot_count: 0,
      created_at: 100,
      updated_at: 100,
    ))
  let bindings = [
    skill.ThreadSkill(name: "deploy-v1", binding: skill.DbBinding(Some("sk1"))),
    skill.ThreadSkill(name: "nexus", binding: skill.BuiltinBinding("nexus")),
  ]
  let loader =
    skill.build_loader(
      bindings,
      skill.DbSkillReader(
        get_skill: seam.get_skill,
        list_file_paths: seam.list_skill_file_paths,
        get_file: seam.get_skill_file,
      ),
      [skill_builtin.builtin_source()],
      65_536,
    )
  let assert Ok(specs) = tools.by_names(test_cfg(), ["read_skill"])
  let ctx =
    tools.ToolCtx(
      cancel: process.new_subject(),
      delivery: None,
      environment: None,
      call_context: tool_provider.empty_call_context(),
      skills: Some(loader),
    )

  // Happy DB read
  tools.execute(specs, ctx, "read_skill", "{\"name\":\"deploy-v1\"}")
  |> should.equal(Ok("# Deploy v1 instructions"))

  // Rename DB skill: frozen name "deploy-v1" still resolves through sk1!
  let assert Ok(True) =
    seam.update_skill(skill.StoredSkill(
      id: "sk1",
      name: "deploy-v2",
      description: "Deploy v2",
      body: "# Deploy v2 instructions",
      bot_count: 0,
      created_at: 100,
      updated_at: 101,
    ))
  tools.execute(specs, ctx, "read_skill", "{\"name\":\"deploy-v1\"}")
  |> should.equal(Ok("# Deploy v2 instructions"))

  // Built-in nexus index + topic file
  let assert Ok(nexus_index) =
    tools.execute(specs, ctx, "read_skill", "{\"name\":\"nexus\"}")
  should.be_true(string.contains(nexus_index, "Bundled files:"))
  let assert Ok(bots_doc) =
    tools.execute(
      specs,
      ctx,
      "read_skill",
      "{\"name\":\"nexus\",\"path\":\"bots.md\"}",
    )
  should.be_true(string.contains(bots_doc, "Frozen Thread Snapshots"))

  // Unknown skill lists available skills
  let assert Error(unk_err) =
    tools.execute(specs, ctx, "read_skill", "{\"name\":\"nope\"}")
  should.be_true(string.contains(unk_err, "available skills: deploy-v1, nexus"))

  // Unknown argument field rejected
  let assert Error(field_err) =
    tools.execute(
      specs,
      ctx,
      "read_skill",
      "{\"name\":\"nexus\",\"extra\":\"bad\"}",
    )
  should.be_true(string.contains(field_err, "unknown argument field"))

  // Deleted DB skill degrades cleanly to a tool error
  let assert Ok(True) = seam.delete_skill("sk1")
  tools.execute(specs, ctx, "read_skill", "{\"name\":\"deploy-v1\"}")
  |> should.equal(Error("skill \"deploy-v1\" is no longer available"))
}

// ---------------------------------------------------------------------------
// 5. Thread creation, hydration, `create_dm`, and KV-cache prefix stability
// ---------------------------------------------------------------------------

pub fn thread_create_and_dm_freeze_skills_and_zero_skill_unchanged_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(Nil) =
    seam.insert_skill(skill.StoredSkill(
      id: "sk1",
      name: "deploy-app",
      description: "Deploy guide",
      body: "# Deploy steps",
      bot_count: 0,
      created_at: 100,
      updated_at: 100,
    ))

  // Target bot with skill attached (for create_dm inheritance test)
  let target_bot =
    bot.Bot(
      id: "b-skilled",
      name: "SkilledBot",
      description: "",
      provider_id: store_mock.fixture_provider_id,
      model: "alias-1",
      system_prompt: Some("You are SkilledBot."),
      tools: None,
      mcp_servers: [],
      allow_inbound: True,
      context_window: None,
      workspace_mode: bot.WorkspaceThread,
      workspace_net: bot.NetNone,
      workspace_domains: [],
      skill_mode: bot.SkillsSelected,
      skill_ids: ["sk1", "builtin:nexus"],
      created_at: 100,
      updated_at: 100,
    )
  let assert Ok(Nil) = seam.insert_bot(target_bot)

  let cfg = test_cfg()
  let factory_name = process.new_name("skill_tr_factory")
  let assert Ok(_) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let bots_name = process.new_name("skill_tr_bots")
  let assert Ok(_) =
    bot_registry.start_with_skills(
      seam,
      bots_name,
      fn(n) { Ok(n) },
      fn(s) { Ok(s) },
      bot_registry.store_validate_skills(seam, [skill_builtin.builtin_source()]),
      fn() { bot_registry.ToolCatalog([]) },
    )
  let reg_name = process.new_name("skill_tr_reg")
  let endpoint =
    openai.Endpoint(
      base_url: "http://127.0.0.1:1/v1",
      api_key: None,
      sse_first_response_timeout_ms: 1000,
      stream_idle_timeout_ms: 1000,
    )
  let assert Ok(reg_started) =
    thread_registry.start_with_skills(
      cfg,
      factory_supervisor.get_by_name(factory_name),
      reg_name,
      seam,
      fn(_) { Ok(endpoint) },
      bots_name,
      None,
      dict.new(),
      dict.new(),
      None,
      [skill_builtin.builtin_source()],
    )
  let reg = reg_started.data

  // 1) Zero-skill thread: system_prompt untouched, read_skill excluded.
  let assert Ok(plain_summary) =
    thread_registry.create(
      reg,
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alias-1",
        system_prompt: Some("Exact base prompt."),
        bot_id: store_mock.fixture_bot_id,
        toolset: None,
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
  should.equal(plain_summary.skills, [])
  should.be_false(list.contains(plain_summary.toolset, "read_skill"))
  let assert Ok(plain_stored) = seam.get_thread(plain_summary.id)
  plain_stored.system_prompt |> should.equal("Exact base prompt.")

  // 2) Skilled thread: <available_skills> frozen into system_prompt,
  //    read_skill auto-included, thread_skill rows persisted.
  let assert Ok(skilled_summary) =
    thread_registry.create(
      reg,
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alias-1",
        system_prompt: Some("You are SkilledBot."),
        bot_id: "b-skilled",
        toolset: Some(["web_fetch"]),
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
        skill_ids: ["sk1", "builtin:nexus"],
      ),
    )
  skilled_summary.skills |> should.equal(["deploy-app", "nexus"])
  should.be_true(list.contains(skilled_summary.toolset, "read_skill"))
  let assert Ok(skilled_stored) = seam.get_thread(skilled_summary.id)
  should.be_true(string.contains(
    skilled_stored.system_prompt,
    "<available_skills>",
  ))
  should.be_true(string.contains(skilled_stored.system_prompt, "`deploy-app`"))
  should.be_true(string.contains(skilled_stored.system_prompt, "`nexus`"))

  // 3) Bot-to-bot DM channel (`create_dm`) freezes target bot's skills too!
  let assert delivery.Delivered(channel_id) =
    thread_registry.deliver(
      reg,
      delivery.Request(
        from_thread_id: plain_summary.id,
        from_bot_id: store_mock.fixture_bot_id,
        from_bot_name: "Fixture",
        to: "SkilledBot",
        text: "Please check deployment",
        depth: 1,
      ),
    )
  let assert Ok(channel_stored) = seam.get_thread(channel_id)
  should.be_true(string.contains(
    channel_stored.system_prompt,
    "<available_skills>",
  ))
  should.be_true(
    list.any(channel_stored.summary.toolset, fn(e) { e.name == "read_skill" }),
  )
  list.map(channel_stored.summary.skills, fn(s) { s.name })
  |> should.equal(["deploy-app", "nexus"])
}

pub fn multi_turn_read_skill_kv_cache_prefix_stability_test() {
  // Turn 1: user asks -> model calls read_skill("deploy-app") -> tool result -> assistant reply.
  // Turn 2: user asks follow-up -> request bytes MUST share the exact frozen
  // system prompt, tools, tool_choice, and Turn 1 prefix!
  let sys_prompt =
    skill.append_available_skills("You are a helper.", [
      #("deploy-app", "Deploy guide"),
    ])
  let assert Ok(specs) = tools.by_names(test_cfg(), ["web_fetch", "read_skill"])
  let opts = loop.frozen_options(specs)

  let client =
    oai_config.new("")
    |> oai_config.with_api_base("http://test/v1")
  let encode_req = fn(tr) {
    let params = transcript.to_request(tr, opts)
    chat.create_request(client, params).body
  }

  let tr0 = transcript.new("test-model", sys_prompt)
  let tr1 = transcript.append_user(tr0, "How do I deploy?")
  let req1 = encode_req(tr1)

  let tr2 =
    tr1
    |> transcript.append_assistant_tool_calls(
      text: None,
      calls: [#("c1", "read_skill", "{\"name\":\"deploy-app\"}")],
      reasoning: None,
    )
    |> transcript.append_tool_result(
      tool_call_id: "c1",
      content: "# Deploy\nRun checks first.",
      ok: True,
    )
    |> transcript.append_assistant("Run checks first, then deploy.")
    |> transcript.append_user("What about rollback?")
  let req2 = encode_req(tr2)

  // Both requests encode the exact same tools schema and system prompt;
  // Turn 2's messages array strictly extends Turn 1's messages array.
  should.be_true(string.contains(req1, "\"read_skill\""))
  should.be_true(string.contains(req2, "\"read_skill\""))
  let assert Ok(#(before_msgs1, _)) =
    string.split_once(req1, on: "\"messages\":[")
  let assert Ok(#(before_msgs2, _)) =
    string.split_once(req2, on: "\"messages\":[")
  before_msgs1 |> should.equal(before_msgs2)

  // Re-encoding tr1 is byte-identical.
  let req1_again = encode_req(tr1)
  req1_again |> should.equal(req1)
}

// ---------------------------------------------------------------------------
// 6. UI hostile-text (`<script>`) & Settings → Skills / Info Pane checks
// ---------------------------------------------------------------------------

pub fn ui_skills_tab_and_info_pane_escape_hostile_text_test() {
  let state =
    ui_settings.init() |> ui_settings.select_tab(ui_settings.SkillsTab)
  let principal =
    auth.Principal(
      account_id: Some("a1"),
      username: "admin",
      role: auth.Admin,
      method: auth.SessionCookie("s1"),
    )
  let hostile_skill =
    skill.SkillView(
      id: "sk1",
      source: skill.Db,
      read_only: False,
      name: "xss-test",
      description: "<script>alert('desc')</script>",
      body: "<script>alert('body')</script>",
      bot_count: 2,
      created_at: Some(100),
      updated_at: Some(100),
    )
  let builtin_skill =
    skill.SkillView(
      id: "builtin:nexus",
      source: skill.Builtin,
      read_only: True,
      name: "nexus",
      description: "Built-in docs",
      body: "# Nexus",
      bot_count: 0,
      created_at: None,
      updated_at: None,
    )

  let html =
    ui_settings.view(
      state,
      principal,
      [],
      [],
      [],
      [builtin_skill, hostile_skill],
      [],
      [],
      [],
      [],
      ui_settings.Loaded,
      ui_settings.Loaded,
      ui_settings.Loaded,
      ui_settings.Loaded,
      ui_settings.Loaded,
      ui_settings.Loaded,
      ui_settings.Loaded,
      ui_settings.Loaded,
      None,
    )
    |> element.to_string

  should.be_true(string.contains(html, "xss-test"))
  should.be_true(string.contains(html, "read-only · built-in"))
  should.be_true(string.contains(html, "2 bots"))
  should.be_true(string.contains(
    html,
    "&lt;script&gt;alert(&#39;desc&#39;)&lt;/script&gt;",
  ))
  should.be_false(string.contains(html, "<script>alert('desc')</script>"))

  // Thread info pane renders frozen skills safely as text nodes.
  let #(model, _) =
    ui.init(ui.Flags(
      principal: principal,
      registry: process.new_subject(),
      providers: process.new_subject(),
      bots: process.new_subject(),
      plugins: process.new_subject(),
      mcp: process.new_subject(),
      projects: process.new_subject(),
      skills: process.new_subject(),
      schedules: None,
      default_timezone: "UTC",
      models_timeout_ms: 1000,
      thread: Some("s1"),
      settings_tab: None,
      store: store_mock.seam(store_mock.start()),
      pair_base: "http://127.0.0.1:8080",
    ))
  let summary =
    thread.ThreadSummary(
      id: "s1",
      provider_id: "p1",
      model: "m1",
      title: "Test",
      title_source: thread.AutoTitle,
      pinned: False,
      tags: [],
      archived: False,
      bot_id: None,
      project_slug: None,
      schedule_id: None,
      read_only: False,
      toolset: ["read_skill"],
      skills: ["<script>xss</script>", "nexus"],
      message_count: 1,
      streaming: False,
      created_at: 100,
      last_active_at: 100,
      metrics: [],
    )
  let #(model, _) = ui.update(model, ui.ThreadsLoaded([summary]))
  let #(model, _) = ui.update(model, ui.PaneToggled)
  let pane_html = ui.view(model) |> element.to_string
  should.be_true(string.contains(pane_html, "Skills"))
  should.be_true(string.contains(pane_html, "nexus"))
  should.be_false(string.contains(pane_html, "<script>xss</script>"))
  let _ = provider.Provider
  Nil
}

fn make_range(from: Int, to: Int, acc: List(Int)) -> List(Int) {
  case from > to {
    True -> list.reverse(acc)
    False -> make_range(from + 1, to, [from, ..acc])
  }
}

// ---------------------------------------------------------------------------
// 7. Phase 2: bundled resource files (`skill_file`), SKILL.md import/export
// ---------------------------------------------------------------------------

pub fn skill_file_path_and_content_validation_test() {
  skill.validate_skill_file_path("references/api.md")
  |> should.equal(Ok("references/api.md"))
  skill.validate_skill_file_path("scripts/check_v2.sh")
  |> should.equal(Ok("scripts/check_v2.sh"))
  skill.validate_skill_file_path("SKILL.md")
  |> should.equal(Error(skill.InvalidPath))
  skill.validate_skill_file_path("skill.md")
  |> should.equal(Error(skill.InvalidPath))
  skill.validate_skill_file_path("../secret.txt")
  |> should.equal(Error(skill.InvalidPath))
  skill.validate_skill_file_path("/etc/passwd")
  |> should.equal(Error(skill.InvalidPath))
  skill.validate_skill_file_path("refs/has space.md")
  |> should.equal(Error(skill.InvalidPath))
  skill.validate_skill_file_path(string.repeat("a", 257))
  |> should.equal(Error(skill.InvalidPath))

  skill.validate_file_content("hello\n", 10)
  |> should.equal(Ok("hello\n"))
  skill.validate_file_content("01234567890", 10)
  |> should.equal(Error(skill.FileTooLarge(10)))
}

pub fn parse_and_format_skill_md_round_trip_test() {
  let raw =
    "---\n"
    <> "name: code-review\n"
    <> "description: >\n"
    <> "  Review pull requests for\n"
    <> "  correctness and safety.\n"
    <> "license: MIT\n"
    <> "metadata:\n"
    <> "  author: nexus\n"
    <> "---\n\n"
    <> "# Code Review\nCheck invariants first.\n"
  let assert Ok(parsed) = skill.parse_skill_md(raw)
  parsed.name |> should.equal("code-review")
  parsed.description
  |> should.equal("Review pull requests for correctness and safety.")
  parsed.body |> should.equal("# Code Review\nCheck invariants first.")

  let formatted =
    skill.format_skill_md(parsed.name, parsed.description, parsed.body)
  let assert Ok(round_tripped) = skill.parse_skill_md(formatted)
  round_tripped |> should.equal(parsed)

  // Quoted description with special chars
  let quoted =
    "---\nname: q-skill\ndescription: \"Handle: \\\"quotes\\\" & colons\"\n---\nBody\n"
  let assert Ok(q) = skill.parse_skill_md(quoted)
  q.description |> should.equal("Handle: \"quotes\" & colons")

  // Indented `---` inside a block scalar must NOT close frontmatter prematurely
  let with_indented_dashes =
    "---\nname: block-skill\ndescription: |\n  First line\n  ---\n  Second line\n---\nActual body\n"
  let assert Ok(blk) = skill.parse_skill_md(with_indented_dashes)
  blk.description |> should.equal("First line\n---\nSecond line")
  blk.body |> should.equal("Actual body")

  // Multi-line plain scalar continuation folds into the description
  let plain_cont =
    "---\nname: cont-skill\ndescription: Use this skill when\n  you need to deploy\n---\nBody\n"
  let assert Ok(cont) = skill.parse_skill_md(plain_cont)
  cont.description |> should.equal("Use this skill when you need to deploy")

  // Missing frontmatter, required fields, or unterminated quotes rejected loudly
  should.be_error(skill.parse_skill_md("# No frontmatter"))
  should.be_error(skill.parse_skill_md("---\nname: only-name\n---\nBody"))
  should.be_error(skill.parse_skill_md("---\ndescription: no-name\n---\nBody"))
  should.be_error(skill.parse_skill_md(
    "---\nname: bad-quote\ndescription: \"unterminated\n---\nBody",
  ))
  should.be_error(skill.parse_skill_md(
    "---\nname: bad-quote\ndescription: 'unterminated\n---\nBody",
  ))
}

pub fn read_skill_db_bundled_files_and_footer_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let assert Ok(Nil) =
    seam.insert_skill(skill.StoredSkill(
      id: "sk1",
      name: "deploy-app",
      description: "Deploy guide",
      body: "# Deploy\nRead references first.",
      bot_count: 0,
      created_at: 100,
      updated_at: 100,
    ))
  let assert Ok(Nil) =
    seam.upsert_skill_file(skill.StoredSkillFile(
      skill_id: "sk1",
      path: "references/checklist.md",
      content: "- Run tests\n- Tag release\n",
      executable: False,
      updated_at: 101,
    ))
  let assert Ok(Nil) =
    seam.upsert_skill_file(skill.StoredSkillFile(
      skill_id: "sk1",
      path: "scripts/verify.sh",
      content: "#!/bin/sh\necho ok\n",
      executable: True,
      updated_at: 102,
    ))

  let loader =
    skill.build_loader(
      [
        skill.ThreadSkill(
          name: "deploy-app",
          binding: skill.DbBinding(Some("sk1")),
        ),
      ],
      skill.DbSkillReader(
        get_skill: seam.get_skill,
        list_file_paths: seam.list_skill_file_paths,
        get_file: seam.get_skill_file,
      ),
      [],
      65_536,
    )
  let assert Ok(specs) = tools.by_names(test_cfg(), ["read_skill"])
  let ctx =
    tools.ToolCtx(
      cancel: process.new_subject(),
      delivery: None,
      environment: None,
      call_context: tool_provider.empty_call_context(),
      skills: Some(loader),
    )

  // Tier 2 activation includes Bundled files footer sorted ascending
  let assert Ok(body_out) =
    tools.execute(specs, ctx, "read_skill", "{\"name\":\"deploy-app\"}")
  should.be_true(string.contains(body_out, "# Deploy"))
  should.be_true(string.contains(
    body_out,
    "Bundled files:\n- references/checklist.md\n- scripts/verify.sh",
  ))

  // Tier 3 resource file read
  tools.execute(
    specs,
    ctx,
    "read_skill",
    "{\"name\":\"deploy-app\",\"path\":\"references/checklist.md\"}",
  )
  |> should.equal(Ok("- Run tests\n- Tag release\n"))

  // Missing path lists available files
  let assert Error(miss_err) =
    tools.execute(
      specs,
      ctx,
      "read_skill",
      "{\"name\":\"deploy-app\",\"path\":\"references/nope.md\"}",
    )
  should.be_true(string.contains(
    miss_err,
    "available files: references/checklist.md, scripts/verify.sh",
  ))

  // Traversal path rejected
  let assert Error(trav_err) =
    tools.execute(
      specs,
      ctx,
      "read_skill",
      "{\"name\":\"deploy-app\",\"path\":\"../etc/passwd\"}",
    )
  should.be_true(string.contains(trav_err, "relative POSIX path"))

  // Deleted DB skill degrades cleanly on path read too
  let assert Ok(True) = seam.delete_skill("sk1")
  tools.execute(
    specs,
    ctx,
    "read_skill",
    "{\"name\":\"deploy-app\",\"path\":\"references/checklist.md\"}",
  )
  |> should.equal(Error("skill \"deploy-app\" is no longer available"))
}

pub fn skill_registry_file_crud_import_export_and_limits_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let reg_name = process.new_name("skill_reg_phase2")
  let assert Ok(started) =
    skill_registry.start(seam, reg_name, [skill_builtin.builtin_source()], 256)
  let reg = started.data

  // Import a multi-file skill via SKILL.md + files
  let skill_md =
    "---\nname: db-ops\ndescription: Database operations playbook\n---\n\n# DB Ops\nUse migrations.\n"
  let assert Ok(imported) =
    skill_registry.import_skill(reg, skill_md, [
      skill.SkillFileInput(
        path: "references/pg.md",
        content: "Postgres notes\n",
        executable: False,
      ),
      skill.SkillFileInput(
        path: "scripts/check.sh",
        content: "#!/bin/sh\necho hi\n",
        executable: True,
      ),
    ])
  imported.id |> should.equal("sk1")
  imported.name |> should.equal("db-ops")

  // List & Get files
  let assert Ok(files) = skill_registry.list_files(reg, "sk1")
  list.map(files, fn(f) { #(f.path, f.executable) })
  |> should.equal([#("references/pg.md", False), #("scripts/check.sh", True)])

  let assert Ok(pg_file) =
    skill_registry.get_file(reg, "sk1", "references/pg.md")
  pg_file.content |> should.equal("Postgres notes\n")

  // Upsert file enforces per-file max_bytes (256 in this test)
  skill_registry.upsert_file(
    reg,
    "sk1",
    skill.SkillFileInput(
      path: "references/big.md",
      content: string.repeat("x", 300),
      executable: False,
    ),
  )
  |> should.equal(Error(skill_registry.FileTooLarge(256)))

  // Static built-in skill files are listable/readable, but PUT/DELETE -> ReadOnly (405)
  let assert Ok(builtin_files) = skill_registry.list_files(reg, "builtin:nexus")
  should.be_true(list.any(builtin_files, fn(f) { f.path == "bots.md" }))
  skill_registry.upsert_file(
    reg,
    "builtin:nexus",
    skill.SkillFileInput(path: "x.md", content: "no", executable: False),
  )
  |> should.equal(Error(skill_registry.ReadOnly))
  skill_registry.delete_file(reg, "builtin:nexus", "bots.md")
  |> should.equal(Error(skill_registry.ReadOnly))

  // Export DB skill round-trips cleanly
  let assert Ok(#(exported_md, exported_files)) =
    skill_registry.export_skill(reg, "sk1")
  let assert Ok(reparsed) = skill.parse_skill_md(exported_md)
  reparsed.name |> should.equal("db-ops")
  list.length(exported_files) |> should.equal(2)

  // Delete file & verify FileNotFound on second delete
  skill_registry.delete_file(reg, "sk1", "references/pg.md")
  |> should.equal(Ok(Nil))
  skill_registry.delete_file(reg, "sk1", "references/pg.md")
  |> should.equal(Error(skill_registry.FileNotFound))

  // HTTP error status mapping
  web.skill_error_fields(skill_registry.FileNotFound).0 |> should.equal(404)
  web.skill_error_fields(skill_registry.InvalidPath).0 |> should.equal(400)
  web.skill_error_fields(skill_registry.FileTooLarge(64)).0 |> should.equal(400)
  web.skill_error_fields(skill_registry.InvalidImport("bad")).0
  |> should.equal(400)
}

pub fn skill_cli_load_and_write_dir_round_trip_test() {
  let tmp = "/tmp/nexus_skill_cli_test_" <> int.to_string(int.random(1_000_000))
  let _ = simplifile.delete(tmp)
  let skill_md =
    skill.format_skill_md(
      "cli-skill",
      "Exported via CLI",
      "# CLI Skill\nSteps here.",
    )
  let files = [
    skill.SkillFileView(
      path: "references/guide.md",
      content: "# Guide\n",
      executable: False,
      updated_at: Some(100),
      read_only: False,
    ),
    skill.SkillFileView(
      path: "scripts/run.sh",
      content: "#!/bin/sh\necho ok\n",
      executable: True,
      updated_at: Some(100),
      read_only: False,
    ),
  ]

  let assert Ok(Nil) = skill_cli.write_skill_dir(tmp, skill_md, files)
  // Drop a hidden file to ensure load_skill_dir ignores dotfiles
  let assert Ok(Nil) = simplifile.write(tmp <> "/.DS_Store", "ignore")

  let assert Ok(#(loaded_md, loaded_files)) =
    skill_cli.load_skill_dir(tmp, skill.default_max_bytes)
  loaded_md |> should.equal(skill_md)
  loaded_files
  |> should.equal([
    skill.SkillFileInput(
      path: "references/guide.md",
      content: "# Guide\n",
      executable: False,
    ),
    skill.SkillFileInput(
      path: "scripts/run.sh",
      content: "#!/bin/sh\necho ok\n",
      executable: True,
    ),
  ])

  let _ = simplifile.delete(tmp)

  // HTTP JSON payload encode/decode round-trip (matches web.gleam wire format)
  let encoded = skill_cli.encode_import_body(skill_md, loaded_files)
  should.be_true(string.contains(encoded, "\"skill_md\""))
  should.be_true(string.contains(encoded, "scripts/run.sh"))

  let export_json =
    "{\"skill_md\":"
    <> "\""
    <> string.replace(skill_md, "\n", "\\n") |> string.replace("\"", "\\\"")
    <> "\",\"files\":[{\"path\":\"scripts/run.sh\",\"content\":\"#!/bin/sh\\necho ok\\n\",\"executable\":true,\"read_only\":false,\"updated_at\":100}]}"
  let assert Ok(#(dec_md, dec_files)) =
    skill_cli.decode_export_body(export_json)
  dec_md |> should.equal(skill_md)
  dec_files
  |> should.equal([
    skill.SkillFileView(
      path: "scripts/run.sh",
      content: "#!/bin/sh\necho ok\n",
      executable: True,
      updated_at: Some(100),
      read_only: False,
    ),
  ])

  let list_json =
    "{\"skills\":[{\"id\":\"sk4\",\"name\":\"cli-skill\"},{\"id\":\"builtin:nexus\",\"name\":\"nexus\"}]}"
  skill_cli.decode_skill_id_from_list(list_json, "cli-skill")
  |> should.equal(Ok("sk4"))
  skill_cli.decode_skill_id_from_list(list_json, "missing")
  |> should.equal(Error("unknown skill: missing"))
  Nil
}
