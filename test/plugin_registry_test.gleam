//// Offline tests for `nexus/tools/plugin_registry` and dynamic plugin
//// catalog/hydration/live-refresh (`docs/plans/completed/plugin-config.md`, Phase 2).

import gleam/bit_array
import gleam/dict
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/factory_supervisor
import gleam/string
import gleeunit/should
import nexus/bot
import nexus/config
import nexus/llm/openai
import nexus/store
import nexus/support/crypto
import nexus/support/log
import nexus/thread
import nexus/thread/thread_registry
import nexus/tools
import nexus/tools/plugin_registry
import nexus/tools/tool_provider
import store_mock

const test_key_b64 = "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY="

const other_key = "fedcba9876543210fedcba9876543210"

fn test_config() -> config.Config {
  config.Config(
    encryption_key: test_key_b64,
    sse_first_response_timeout_ms: 1000,
    stream_idle_timeout_ms: 1000,
    http_bind: "127.0.0.1",
    http_port: 0,
    ui_token: None,
    system_prompt: "test system prompt",
    max_tool_iterations: 8,
    http_fetch_max_bytes: 20_000,
    http_fetch_timeout_ms: 2000,
    http_fetch_allow_private: False,
    web_fetch_max_raw_bytes: 1_048_576,
    web_fetch_default_chars: 12_000,
    web_fetch_max_chars: 32_000,
    web_fetch_max_decompressed_bytes: 8_388_608,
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
    max_bot_hops: 4,
    plugin_timeout_ms: 2000,
    plugin_max_output_chars: 32_768,
    workspace_root: None,
    workspace_sandbox: config.SandboxNone,
    workspace_sandbox_bin: None,
    workspace_toolchain: None,
    workspace_state_dir: None,
    workspace_max_memory_mb: 1024,
    workspace_max_pids: 64,
    env_timeout_ms: 60_000,
    env_max_output_bytes: 100_000,
    node_idle_days: 7,
    log_level: log.Info,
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

fn start_registry(
  seam: store.Store,
  on_change: fn(tools.ProviderTable) -> Nil,
) -> process.Subject(plugin_registry.Msg) {
  let factory_name = process.new_name("plug_reg_test_factory")
  let assert Ok(_) =
    factory_supervisor.start(plugin_registry.factory_builder(factory_name))
  let assert Ok(started) =
    plugin_registry.start(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      seam,
      process.new_name("plug_reg_test"),
      on_change,
    )
  started.data
}

fn custom_definition() -> tool_provider.PluginDefinition {
  let tool_def =
    tool_provider.ToolDef(
      name: "ping",
      title: Some("Ping custom plugin"),
      description: "Returns configured prefix and secret presence",
      parameters_json: "{\"type\":\"object\",\"properties\":{}}",
    )
  tool_provider.PluginDefinition(
    name: "custom",
    title: "Custom",
    description: "Test plugin exercising all FieldKinds",
    config_schema: [
      tool_provider.ConfigField(
        key: "prefix",
        label: "Prefix",
        description: "Reply prefix",
        kind: tool_provider.StringField,
        required: True,
        default: Some("hello"),
      ),
      tool_provider.ConfigField(
        key: "endpoint",
        label: "Endpoint",
        description: "Target URL",
        kind: tool_provider.UrlField,
        required: True,
        default: None,
      ),
      tool_provider.ConfigField(
        key: "retries",
        label: "Retries",
        description: "Retry count",
        kind: tool_provider.IntField,
        required: False,
        default: Some("3"),
      ),
      tool_provider.ConfigField(
        key: "strict",
        label: "Strict",
        description: "Strict mode",
        kind: tool_provider.BoolField,
        required: False,
        default: Some("false"),
      ),
      tool_provider.ConfigField(
        key: "api_key",
        label: "API Key",
        description: "Optional secret",
        kind: tool_provider.SecretField,
        required: False,
        default: None,
      ),
    ],
    tools: [tool_def],
    build: fn(_ctx, cfg) {
      let prefix = dict.get(cfg.settings, "prefix") |> result_or("?")
      let has_secret = dict.has_key(cfg.secrets, "api_key")
      let secret_val = dict.get(cfg.secrets, "api_key") |> result_or("none")
      Ok(tool_provider.Plugin(
        name: "custom",
        tools: [tool_def],
        call: fn(_ctx, _tool, _args) {
          Ok(
            prefix
            <> ":"
            <> case has_secret {
              True -> "secret=" <> secret_val
              False -> "no-secret"
            },
          )
        },
        timeout_ms: None,
      ))
    },
  )
}

fn result_or(res: Result(a, b), default: a) -> a {
  case res {
    Ok(v) -> v
    Error(_) -> default
  }
}

pub fn fresh_boot_lists_all_compiled_plugins_disabled_test() {
  let mock = store_mock.start()
  let reg = start_registry(store_mock.seam(mock), fn(_) { Nil })

  let infos = plugin_registry.list_plugins(reg)
  list.map(infos, fn(i) { #(i.name, i.enabled, i.status) })
  |> should.equal([
    #("searxng", False, plugin_registry.Disabled),
    #("exa", False, plugin_registry.Disabled),
    #("example", False, plugin_registry.Disabled),
  ])
  plugin_registry.provider_table(reg) |> dict.size |> should.equal(0)
}

pub fn secret_encryption_keep_clear_and_reconfigure_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let factory_name = process.new_name("custom_plug_factory")
  let assert Ok(_) =
    factory_supervisor.start(plugin_registry.factory_builder(factory_name))
  let assert Ok(started) =
    plugin_registry.start_with_definitions(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      seam,
      process.new_name("custom_plug_reg"),
      [custom_definition()],
      fn(_) { Nil },
    )
  let reg = started.data

  // 1. Configure + enable with a secret.
  let assert Ok(info1) =
    plugin_registry.configure(
      reg,
      "custom",
      plugin_registry.ConfigureParams(
        enabled: True,
        settings: dict.from_list([
          #("prefix", "v1"),
          #("endpoint", "http://127.0.0.1:9000"),
          #("retries", "5"),
          #("strict", "true"),
        ]),
        secret_updates: dict.from_list([#("api_key", "s3cr3t-v1")]),
        clear_secrets: [],
      ),
    )
  info1.status |> should.equal(plugin_registry.Running)
  info1.configured_secrets |> should.equal(["api_key"])

  // Stored row carries ciphertext, never plaintext.
  let assert [row1] = store_mock.plugins(mock)
  should.be_some(row1.secrets_encrypted)
  should.be_false(string.contains(row1.settings_json, "s3cr3t-v1"))

  // Running tool observes prefix + decrypted secret.
  let assert Ok(tools.ProviderTool(spec: spec1, ..)) =
    dict.get(plugin_registry.provider_table(reg), "custom__ping")
  let ctx =
    tools.ToolCtx(
      cancel: process.new_subject(),
      delivery: None,
      environment: None,
      call_context: tool_provider.empty_call_context(),
      skills: option.None,
    )
  spec1.run(ctx, "{}") |> should.equal(Ok("v1:secret=s3cr3t-v1"))

  // 2. Reconfigure with blank secret_updates -> preserves existing secret,
  //    restarts actor with updated prefix under the same Name.
  let assert Ok(info2) =
    plugin_registry.configure(
      reg,
      "custom",
      plugin_registry.ConfigureParams(
        enabled: True,
        settings: dict.from_list([
          #("prefix", "v2"),
          #("endpoint", "http://127.0.0.1:9000"),
        ]),
        secret_updates: dict.from_list([#("api_key", "   ")]),
        clear_secrets: [],
      ),
    )
  info2.configured_secrets |> should.equal(["api_key"])
  let assert Ok(tools.ProviderTool(spec: spec2, ..)) =
    dict.get(plugin_registry.provider_table(reg), "custom__ping")
  spec2.run(ctx, "{}") |> should.equal(Ok("v2:secret=s3cr3t-v1"))

  // 3. Explicit clear_secrets removes the secret and writes NULL ciphertext.
  let assert Ok(info3) =
    plugin_registry.configure(
      reg,
      "custom",
      plugin_registry.ConfigureParams(
        enabled: True,
        settings: dict.from_list([
          #("prefix", "v3"),
          #("endpoint", "http://127.0.0.1:9000"),
        ]),
        secret_updates: dict.new(),
        clear_secrets: ["api_key"],
      ),
    )
  info3.configured_secrets |> should.equal([])
  let assert [row3] = store_mock.plugins(mock)
  row3.secrets_encrypted |> should.equal(None)
  let assert Ok(tools.ProviderTool(spec: spec3, ..)) =
    dict.get(plugin_registry.provider_table(reg), "custom__ping")
  spec3.run(ctx, "{}") |> should.equal(Ok("v3:no-secret"))
}

pub fn schema_validation_rejects_invalid_types_test() {
  let def = custom_definition()

  // Invalid int
  let assert Error(int_err) =
    plugin_registry.validate_and_resolve(
      def.config_schema,
      dict.from_list([
        #("endpoint", "http://localhost:8080"),
        #("retries", "abc"),
      ]),
      dict.new(),
      True,
    )
  should.be_true(string.contains(int_err, "integer"))

  // Invalid bool
  let assert Error(bool_err) =
    plugin_registry.validate_and_resolve(
      def.config_schema,
      dict.from_list([
        #("endpoint", "http://localhost:8080"),
        #("strict", "maybe"),
      ]),
      dict.new(),
      True,
    )
  should.be_true(string.contains(bool_err, "true or false"))

  // Missing required field is allowed when disabled (enforce_required = False),
  // refused when enabled (enforce_required = True).
  let assert Ok(_) =
    plugin_registry.validate_and_resolve(
      def.config_schema,
      dict.new(),
      dict.new(),
      False,
    )
  let assert Error(req_err) =
    plugin_registry.validate_and_resolve(
      def.config_schema,
      dict.new(),
      dict.new(),
      True,
    )
  should.be_true(string.contains(req_err, "Endpoint"))
}

pub fn boot_errored_enabled_row_does_not_brick_boot_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)

  // Seed an enabled searxng row encrypted with the WRONG key, plus a healthy
  // enabled example row.
  let assert Ok(bad_env) =
    crypto.encrypt(
      bit_array.from_string(other_key),
      "plugin:searxng",
      "{\"token\":\"old\"}",
    )
  let assert Ok(Nil) =
    seam.upsert_plugin(store.StoredPlugin(
      name: "searxng",
      enabled: True,
      settings_json: "{\"base_url\":\"http://localhost:8080\"}",
      secrets_encrypted: Some(bad_env),
      key_version: 1,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    ))
  let assert Ok(Nil) =
    seam.upsert_plugin(store.StoredPlugin(
      name: "example",
      enabled: True,
      settings_json: "{}",
      secrets_encrypted: None,
      key_version: 1,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    ))

  // Also verify a DISABLED row with corrupt ciphertext boots cleanly as
  // Disabled (not decrypted at boot).
  let disabled_mock = store_mock.start()
  let disabled_seam = store_mock.seam(disabled_mock)
  let assert Ok(Nil) =
    disabled_seam.upsert_plugin(store.StoredPlugin(
      name: "searxng",
      enabled: False,
      settings_json: "{\"base_url\":\"http://localhost:8080\"}",
      secrets_encrypted: Some(bad_env),
      key_version: 1,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    ))
  let disabled_reg = start_registry(disabled_seam, fn(_) { Nil })
  let assert Ok(sx_off) = plugin_registry.get_plugin(disabled_reg, "searxng")
  sx_off.enabled |> should.equal(False)
  sx_off.status |> should.equal(plugin_registry.Disabled)

  // Boot succeeds: searxng is Errored (excluded from ProviderTable), example
  // is Running.
  let reg = start_registry(seam, fn(_) { Nil })
  let assert Ok(sx) = plugin_registry.get_plugin(reg, "searxng")
  let assert plugin_registry.Errored(_) = sx.status
  let assert Ok(ex) = plugin_registry.get_plugin(reg, "example")
  ex.status |> should.equal(plugin_registry.Running)

  let table = plugin_registry.provider_table(reg)
  dict.has_key(table, "example__echo") |> should.equal(True)
  dict.has_key(table, "searxng__search") |> should.equal(False)

  // Operator can disable the errored row without tripping on bad ciphertext.
  let assert Ok(sx_disabled) =
    plugin_registry.set_enabled(reg, "searxng", False)
  sx_disabled.enabled |> should.equal(False)
  sx_disabled.status |> should.equal(plugin_registry.Disabled)

  // Operator can also recover by clearing/replacing the secret and re-enabling.
  let assert Ok(sx_fixed) =
    plugin_registry.configure(
      reg,
      "searxng",
      plugin_registry.ConfigureParams(
        enabled: True,
        settings: dict.from_list([#("base_url", "http://127.0.0.1:8080")]),
        secret_updates: dict.new(),
        clear_secrets: ["token"],
      ),
    )
  sx_fixed.status |> should.equal(plugin_registry.Running)
  dict.has_key(plugin_registry.provider_table(reg), "searxng__search")
  |> should.equal(True)
}

pub fn persistence_first_refuses_actor_mutation_on_store_error_test() {
  let mock = store_mock.start()
  let base_seam = store_mock.seam(mock)
  let failing_seam =
    store.Store(..base_seam, upsert_plugin: fn(_) { Error("disk full") })
  let reg = start_registry(failing_seam, fn(_) { Nil })

  let assert Error(plugin_registry.StoreFailed("disk full")) =
    plugin_registry.set_enabled(reg, "example", True)
  let assert Ok(ex) = plugin_registry.get_plugin(reg, "example")
  ex.enabled |> should.equal(False)
  ex.status |> should.equal(plugin_registry.Disabled)
  dict.has_key(plugin_registry.provider_table(reg), "example__echo")
  |> should.equal(False)
}

fn fixture_resolver() -> thread_registry.ResolveProvider {
  let endpoint =
    openai.Endpoint(
      base_url: "http://127.0.0.1:1/v1",
      api_key: None,
      sse_first_response_timeout_ms: 1000,
      stream_idle_timeout_ms: 1000,
    )
  fn(_id) { Ok(endpoint) }
}

pub fn hydration_filters_disabled_compiled_plugin_and_live_refresh_toggles_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)

  let thread_factory_name = process.new_name("plug_dyn_thread_factory")
  let assert Ok(_) =
    factory_supervisor.start(thread_registry.factory_builder_with_child(
      thread_factory_name,
      thread_registry.thread_child,
    ))
  let thread_reg_name = process.new_name("plug_dyn_thread_reg")

  let plug_reg =
    start_registry(seam, fn(table) {
      thread_registry.notify_plugins_changed(thread_reg_name, table)
    })

  // Enable example plugin before starting thread_registry.
  let assert Ok(_) = plugin_registry.set_enabled(plug_reg, "example", True)
  let initial_providers = plugin_registry.provider_table(plug_reg)

  let assert Ok(tr_started) =
    thread_registry.start(
      test_config(),
      factory_supervisor.get_by_name(thread_factory_name),
      thread_reg_name,
      seam,
      fixture_resolver(),
      process.new_name("plug_dyn_bots"),
      None,
      initial_providers,
      dict.new(),
      None,
    )
  let tr = tr_started.data

  // Create a thread pinning example__echo alongside web_fetch.
  let assert Ok(created) =
    thread_registry.create(
      tr,
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        toolset: Some(["web_fetch", "example__echo"]),
        mcp_servers: [],
        bot_id: store_mock.fixture_bot_id,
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
  created.toolset |> should.equal(["web_fetch", "example__echo"])

  // Live toggle OFF: plugin_registry notifies thread_registry; the live
  // thread's active toolset drops example__echo without restarting the actor.
  let assert Ok(_) = plugin_registry.set_enabled(plug_reg, "example", False)
  let assert Ok(after_off) =
    poll_summary_toolset(tr, created.id, ["web_fetch"], 200)
  after_off.toolset |> should.equal(["web_fetch"])

  // Live toggle ON: restoring the plugin restores example__echo on the live thread.
  let assert Ok(_) = plugin_registry.set_enabled(plug_reg, "example", True)
  let assert Ok(after_on) =
    poll_summary_toolset(tr, created.id, ["web_fetch", "example__echo"], 200)
  after_on.toolset |> should.equal(["web_fetch", "example__echo"])

  // Hydration test: start a fresh thread_registry with NO enabled plugins and
  // verify the persisted thread (whose row still names example__echo) hydrates
  // cleanly with example__echo filtered out.
  let hydrate_factory = process.new_name("plug_hydrate_factory")
  let assert Ok(_) =
    factory_supervisor.start(thread_registry.factory_builder_with_child(
      hydrate_factory,
      thread_registry.thread_child,
    ))
  let assert Ok(tr2_started) =
    thread_registry.start(
      test_config(),
      factory_supervisor.get_by_name(hydrate_factory),
      process.new_name("plug_hydrate_reg"),
      seam,
      fixture_resolver(),
      process.new_name("plug_hydrate_bots"),
      None,
      dict.new(),
      dict.new(),
      None,
    )
  let tr2 = tr2_started.data
  let assert Ok(_subject) = thread_registry.get(tr2, created.id)
  let assert Ok(hydrated_summary) = thread_registry.summary_of(tr2, created.id)
  hydrated_summary.toolset |> should.equal(["web_fetch"])

  // Genuine unknown tool name still fails hydration loudly (only known
  // compiled-in plugin tools are filtered).
  let bogus_summary =
    store.StoredSummary(
      id: "t-bogus",
      provider_id: store_mock.fixture_provider_id,
      model: "alpha",
      meta: thread.ThreadMeta(
        title: "Bogus",
        title_source: thread.ManualTitle,
        pinned: False,
        tags: [],
        tags_manual: [],
        tags_source: thread.AutoTags,
        archived: False,
        bot_id: Some(store_mock.fixture_bot_id),
        parent_thread_id: None,
        project_slug: None,
        schedule_id: None,
        read_only: False,
        created_at: 1_700_000_000,
      ),
      toolset: [
        tools.ToolsetEntry(
          name: "example__nonexistent",
          description: "",
          schema_json: None,
        ),
      ],
      skills: [],
      workspace_root: None,
      workspaces: None,
      workspace_net: bot.NetNone,
      workspace_domains: [],
      roster: None,
      last_active_at: 1_700_000_000,
      message_count: 1,
      context_window: None,
      last_context_tokens: None,
    )
  let assert Ok(Nil) = seam.insert_thread(bogus_summary, "sys")
  let hydrate_factory2 = process.new_name("plug_hydrate_factory2")
  let assert Ok(_) =
    factory_supervisor.start(thread_registry.factory_builder_with_child(
      hydrate_factory2,
      thread_registry.thread_child,
    ))
  let assert Ok(tr3_started) =
    thread_registry.start(
      test_config(),
      factory_supervisor.get_by_name(hydrate_factory2),
      process.new_name("plug_hydrate_reg2"),
      seam,
      fixture_resolver(),
      process.new_name("plug_hydrate_bots2"),
      None,
      dict.new(),
      dict.new(),
      None,
    )
  thread_registry.get(tr3_started.data, "t-bogus") |> should.be_error
}

pub fn cross_plugin_duplicate_qualified_tool_refuses_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let shared_tool =
    tool_provider.ToolDef(
      name: "ping",
      title: None,
      description: "ping",
      parameters_json: "{\"type\":\"object\",\"properties\":{}}",
    )
  let make_def = fn(def_name) {
    tool_provider.PluginDefinition(
      name: def_name,
      title: def_name,
      description: "",
      config_schema: [],
      tools: [shared_tool],
      build: fn(_ctx, _cfg) {
        // Both emit Plugin(name: "same", ...) -> qualified "same__ping".
        Ok(tool_provider.Plugin(
          name: "same",
          tools: [shared_tool],
          call: fn(_, _, _) { Ok("ok") },
          timeout_ms: None,
        ))
      },
    )
  }
  let factory_name = process.new_name("dup_plug_factory")
  let assert Ok(_) =
    factory_supervisor.start(plugin_registry.factory_builder(factory_name))
  let assert Ok(started) =
    plugin_registry.start_with_definitions(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      seam,
      process.new_name("dup_plug_reg"),
      [make_def("first"), make_def("second")],
      fn(_) { Nil },
    )
  let reg = started.data

  let assert Ok(first_info) = plugin_registry.set_enabled(reg, "first", True)
  first_info.status |> should.equal(plugin_registry.Running)

  // Enabling the second plugin fails loudly with StartFailed and leaves it Errored.
  let assert Error(plugin_registry.StartFailed(reason)) =
    plugin_registry.set_enabled(reg, "second", True)
  should.be_true(string.contains(reason, "duplicate qualified tool"))
  let assert Ok(second_info) = plugin_registry.get_plugin(reg, "second")
  let assert plugin_registry.Errored(_) = second_info.status
}

fn poll_summary_toolset(
  tr: process.Subject(thread_registry.Msg),
  id: String,
  expected: List(String),
  attempts: Int,
) -> Result(thread.ThreadSummary, Nil) {
  case thread_registry.summary_of(tr, id) {
    Ok(s) if s.toolset == expected -> Ok(s)
    other ->
      case attempts <= 0 {
        True -> other
        False -> {
          process.sleep(10)
          poll_summary_toolset(tr, id, expected, attempts - 1)
        }
      }
  }
}
