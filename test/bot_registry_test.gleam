//// Offline bot-registry tests — Phase 1 of docs/plans/completed/bots.md (#74).
////
//// The registry actor against the in-memory store mock: the CRUD
//// round-trip, the in-state duplicate-name pre-check, unknown-id
//// update/delete refusals, blank-model validation, and — the
//// §8-shaped no-cross-edges rule's other half — the PROVIDER side:
//// `delete_provider`'s 409 counts bots through the STORE, never a call
//// into this registry.

import gleam/dict
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import nexus/boot
import nexus/bot
import nexus/bot_registry
import nexus/config
import nexus/llm/openai
import nexus/llm/provider
import nexus/llm/provider_registry
import nexus/store
import nexus/support/log
import store_mock

const test_key = "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY="

fn test_config() {
  config.Config(
    encryption_key: test_key,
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
    plugin_timeout_ms: 30_000,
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
    // Bots P3c: the delivery hop guard; 4 = the shipped default.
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

fn params(name: String) -> bot.BotParams {
  bot.BotParams(
    name: name,
    description: "a test bot",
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
    skill_ids: [],
  )
}

fn start_registry(seam: store.Store) -> process.Subject(bot_registry.Msg) {
  start_registry_with_validator(seam, fn(names) { Ok(names) })
}

/// `validate_tools` is the injected catalog seam; most tests pass the
/// identity (tool NAMES are not their subject), the toolset tests pass a
/// closed fake catalog.
fn start_registry_with_validator(
  seam: store.Store,
  validate_tools: bot_registry.ValidateTools,
) -> process.Subject(bot_registry.Msg) {
  start_registry_with_catalog(seam, validate_tools, fn() {
    bot_registry.ToolCatalog([])
  })
}

/// Same, with the picker-catalog seam injected (issue #121).
fn start_registry_with_catalog(
  seam: store.Store,
  validate_tools: bot_registry.ValidateTools,
  tool_catalog: bot_registry.CatalogFn,
) -> process.Subject(bot_registry.Msg) {
  let assert Ok(started) =
    bot_registry.start(
      seam,
      process.new_name("nexus_bot_registry_test"),
      validate_tools,
      fn(servers) { Ok(servers) },
      tool_catalog,
    )
  started.data
}

/// The catalog ask (issue #121) answers the injected closure's value
/// verbatim — the actor adds nothing, drops nothing.
pub fn tool_catalog_ask_answers_the_closure_test() {
  let mock = store_mock.start()
  let expected =
    bot_registry.ToolCatalog([
      bot_registry.CatalogTool(
        name: "http_fetch",
        title: "Make raw HTTP requests",
        description: "Fetch a public URL",
        source: bot_registry.Builtin,
        is_default: False,
      ),
    ])
  let registry =
    start_registry_with_catalog(
      store_mock.seam(mock),
      fn(names) { Ok(names) },
      fn() { expected },
    )
  bot_registry.tool_catalog(registry, 5000)
  |> should.equal(expected)
}

/// Boot load: rows seeded straight into the store appear in the
/// registry's state; ids mint past every stored id.
pub fn boot_loads_and_mints_past_stored_ids_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  let assert Ok(Nil) =
    seam.insert_bot(
      bot.Bot(
        id: "b7",
        name: "seeded",
        description: "",
        provider_id: store_mock.fixture_provider_id,
        model: "alias-1",
        system_prompt: None,
        tools: None,
        mcp_servers: [],
        allow_inbound: True,
        created_at: 1_700_000_000,
        updated_at: 1_700_000_000,
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )
  let registry = start_registry(seam)

  let assert Ok(all) = bot_registry.list_bots(registry)
  should.equal(all |> list.map(fn(b) { b.id }), ["b7"])

  // The next mint is past b7, not b1 (no collision with stored rows).
  let assert Ok(created) = bot_registry.create_bot(registry, params("fresh"))
  should.equal(created.id, "b8")
}

/// The counter DRIFT case: another nexus over the SAME store mints
/// ids with its own counter, and its rows land after this registry's
/// boot (empty here — counter 0). A mint re-seeds past the whole stored
/// table first, so `b1` is never re-minted under a row minted elsewhere
/// — the multi-instance 502 the browser rig hit: a secondary instance's
/// first bot collided with the main instance's `b1` (bot_pkey).
pub fn mint_reseeds_past_rows_minted_elsewhere_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  let registry = start_registry(seam)
  let assert Ok(all) = bot_registry.list_bots(registry)
  should.equal(all, [])
  // Another instance's mint lands after this registry's boot.
  let assert Ok(Nil) =
    seam.insert_bot(
      bot.Bot(
        id: "b3",
        name: "minted-elsewhere",
        description: "",
        provider_id: store_mock.fixture_provider_id,
        model: "alias-1",
        system_prompt: None,
        tools: None,
        mcp_servers: [],
        allow_inbound: True,
        created_at: 1_700_000_000,
        updated_at: 1_700_000_000,
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )
  // The mint re-seeds past it instead of colliding on b1.
  let assert Ok(created) = bot_registry.create_bot(registry, params("fresh"))
  should.equal(created.id, "b4")
  // The healed rows also serve the duplicate-name pre-check: a name
  // minted elsewhere answers the friendly 409, not the store's
  // unique-name backstop via StoreFailed.
  bot_registry.create_bot(registry, params("minted-elsewhere"))
  |> should.equal(Error(bot_registry.DuplicateName))
  // The store holds both rows — no lost update (List sorts by name,
  // so assert on the id set).
  let assert Ok(all) = bot_registry.list_bots(registry)
  should.equal(
    all |> list.map(fn(b) { b.id }) |> list.sort(by: string.compare),
    ["b3", "b4"],
  )
}

pub fn crud_round_trip_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  let registry = start_registry(seam)

  // Create: blank description stays "", blank prompt means the default.
  let assert Ok(created) =
    bot_registry.create_bot(
      registry,
      bot.BotParams(
        name: "  Researcher  ",
        description: "",
        provider_id: store_mock.fixture_provider_id,
        model: " alias-2 ",
        system_prompt: Some("  "),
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
  should.equal(created.name, "Researcher")
  should.equal(created.model, "alias-2")
  should.equal(created.system_prompt, None)

  // The write reached the store (write-through).
  let assert [stored] = store_mock.bots(mock)
  should.equal(stored.id, created.id)
  should.equal(stored.name, "Researcher")

  // Get by id.
  let assert Ok(got) = bot_registry.get_bot(registry, created.id)
  should.equal(got.id, created.id)

  // PATCH: present replaces, absent keeps; a blank prompt clears back
  // to the default.
  let assert Ok(updated) =
    bot_registry.update_bot(
      registry,
      created.id,
      bot.BotUpdate(
        name: None,
        description: Some("described"),
        provider_id: None,
        model: Some("alias-3"),
        system_prompt: Some("be terse"),
        tools: None,
        mcp_servers: None,
        allow_inbound: None,
        context_window: None,
        workspace_mode: None,
        workspace_net: None,
        workspace_domains: None,
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )
  should.equal(updated.name, "Researcher")
  should.equal(updated.description, "described")
  should.equal(updated.model, "alias-3")
  should.equal(updated.system_prompt, Some("be terse"))

  let assert Ok(cleared) =
    bot_registry.update_bot(
      registry,
      created.id,
      bot.BotUpdate(
        name: None,
        description: None,
        provider_id: None,
        model: None,
        system_prompt: Some(""),
        tools: None,
        mcp_servers: None,
        allow_inbound: None,
        context_window: None,
        workspace_mode: None,
        workspace_net: None,
        workspace_domains: None,
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )
  should.equal(cleared.system_prompt, None)
  // The blank model kept the stored pin.
  should.equal(cleared.model, "alias-3")

  // Delete: no guard (threads carry SET NULL provenance).
  let assert Ok(Nil) = bot_registry.delete_bot(registry, created.id)
  bot_registry.get_bot(registry, created.id)
  |> should.be_error
  should.equal(store_mock.bots(mock), [])
}

/// The inbound gate (bots plan P3a, issue #95): creates open it, a
/// one-field PATCH flips it — write-through into the store mock AND the
/// registry's in-state read path — an absent field keeps it, and the
/// gate rides the full-row update like every other field.
pub fn allow_inbound_patch_round_trip_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  let registry = start_registry(seam)

  // Create: the gate starts open (the column's DEFAULT true; no
  // create-time override exists).
  let assert Ok(created) = bot_registry.create_bot(registry, params("gated"))
  should.be_true(created.allow_inbound)

  // Patch closed: the reply, the registry's state, and the stored row
  // all read closed.
  let assert Ok(closed) =
    bot_registry.update_bot(
      registry,
      created.id,
      bot.BotUpdate(
        name: None,
        description: None,
        provider_id: None,
        model: None,
        system_prompt: None,
        tools: None,
        mcp_servers: None,
        allow_inbound: Some(False),
        context_window: None,
        workspace_mode: None,
        workspace_net: None,
        workspace_domains: None,
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )
  should.be_false(closed.allow_inbound)
  let assert Ok(from_state) = bot_registry.get_bot(registry, created.id)
  should.be_false(from_state.allow_inbound)
  let assert [stored] = store_mock.bots(mock)
  should.be_false(stored.allow_inbound)

  // A patch WITHOUT the field keeps the stored gate (and the write is
  // still a full-row replace — the closed value must survive it).
  let assert Ok(untouched) =
    bot_registry.update_bot(
      registry,
      created.id,
      bot.BotUpdate(
        name: None,
        description: Some("described"),
        provider_id: None,
        model: None,
        system_prompt: None,
        tools: None,
        mcp_servers: None,
        allow_inbound: None,
        context_window: None,
        workspace_mode: None,
        workspace_net: None,
        workspace_domains: None,
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )
  should.equal(untouched.description, "described")
  should.be_false(untouched.allow_inbound)
  let assert Ok(reread) = bot_registry.get_bot(registry, created.id)
  should.be_false(reread.allow_inbound)

  // Reopen.
  let assert Ok(opened) =
    bot_registry.update_bot(
      registry,
      created.id,
      bot.BotUpdate(
        name: None,
        description: None,
        provider_id: None,
        model: None,
        system_prompt: None,
        tools: None,
        mcp_servers: None,
        allow_inbound: Some(True),
        context_window: None,
        workspace_mode: None,
        workspace_net: None,
        workspace_domains: None,
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )
  should.be_true(opened.allow_inbound)
  let assert [final] = store_mock.bots(mock)
  should.be_true(final.allow_inbound)
}

pub fn duplicate_name_pre_check_test() {
  let seam = store_mock.seam(store_mock.start())
  store_mock.ensure_fixture_provider(seam)
  let registry = start_registry(seam)

  let assert Ok(_) = bot_registry.create_bot(registry, params("taken"))
  // A second create onto the same name refuses (the bot_name UNIQUE is
  // the cross-instance backstop; this is the friendly pre-check).
  bot_registry.create_bot(registry, params("taken"))
  |> should.equal(Error(bot_registry.DuplicateName))

  // Case is not a distinguishing feature (#127): delivery resolves
  // names case-insensitively, so "TAKEN" is the SAME name.
  bot_registry.create_bot(registry, params("TAKEN"))
  |> should.equal(Error(bot_registry.DuplicateName))

  // Renaming ANOTHER bot onto it refuses too — case-insensitively.
  let assert Ok(other) = bot_registry.create_bot(registry, params("other"))
  bot_registry.update_bot(
    registry,
    other.id,
    bot.BotUpdate(
      name: Some("taken"),
      description: None,
      provider_id: None,
      model: None,
      system_prompt: None,
      tools: None,
      mcp_servers: None,
      allow_inbound: None,
      context_window: None,
      workspace_mode: None,
      workspace_net: None,
      workspace_domains: None,
      skill_mode: option.None,
      skill_ids: option.None,
    ),
  )
  |> should.equal(Error(bot_registry.DuplicateName))
  bot_registry.update_bot(
    registry,
    other.id,
    bot.BotUpdate(
      name: Some("TAKEN"),
      description: None,
      provider_id: None,
      model: None,
      system_prompt: None,
      tools: None,
      mcp_servers: None,
      allow_inbound: None,
      context_window: None,
      workspace_mode: None,
      workspace_net: None,
      workspace_domains: None,
      skill_mode: option.None,
      skill_ids: option.None,
    ),
  )
  |> should.equal(Error(bot_registry.DuplicateName))

  // Renaming a bot to its OWN name in a different case is allowed —
  // a display-case change, not a collision (own id is excluded).
  let assert Ok(_) =
    bot_registry.update_bot(
      registry,
      other.id,
      bot.BotUpdate(
        name: Some("OTHER"),
        description: None,
        provider_id: None,
        model: None,
        system_prompt: None,
        tools: None,
        mcp_servers: None,
        allow_inbound: None,
        context_window: None,
        workspace_mode: None,
        workspace_net: None,
        workspace_domains: None,
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )
}

pub fn unknown_id_update_delete_refused_test() {
  let seam = store_mock.seam(store_mock.start())
  store_mock.ensure_fixture_provider(seam)
  let registry = start_registry(seam)

  bot_registry.update_bot(
    registry,
    "b404",
    bot.BotUpdate(
      name: Some("x"),
      description: None,
      provider_id: None,
      model: None,
      system_prompt: None,
      tools: None,
      mcp_servers: None,
      allow_inbound: None,
      context_window: None,
      workspace_mode: None,
      workspace_net: None,
      workspace_domains: None,
      skill_mode: option.None,
      skill_ids: option.None,
    ),
  )
  |> should.equal(Error(bot_registry.Unknown))
  bot_registry.delete_bot(registry, "b404")
  |> should.equal(Error(bot_registry.Unknown))
}

pub fn invalid_name_and_model_refused_test() {
  let seam = store_mock.seam(store_mock.start())
  store_mock.ensure_fixture_provider(seam)
  let registry = start_registry(seam)

  bot_registry.create_bot(registry, bot.BotParams(..params("  "), model: "x"))
  |> should.equal(Error(bot_registry.InvalidName))
  // Environments plan Phase 1: `system` is the reserved roster-message
  // author — a bot by that name would render its messages as status
  // lines on every path. Distinct from InvalidName so the message
  // names the actual restriction (cubic PR review).
  bot_registry.create_bot(
    registry,
    bot.BotParams(..params("system"), model: "x"),
  )
  |> should.equal(Error(bot_registry.ReservedName))
  should.equal(
    bot_registry.describe(bot_registry.ReservedName),
    "bot name 'system' or 'schedule' is reserved (system roster and"
      <> " scheduled-prompt messages use those authors)",
  )
  // The humanized blank-name refusal (Wave 7 `F10`): human phrasing
  // leads, the diagnostic stays.
  should.equal(
    bot.describe(bot.InvalidName),
    "Bot name can't be blank (must be non-empty after trimming)",
  )
  bot_registry.create_bot(registry, bot.BotParams(..params("x"), model: "  "))
  |> should.equal(Error(bot_registry.InvalidModel))

  // A PATCH whose only identity fields are blank keeps the stored
  // values: the EFFECTIVE name/model are the stored (valid) ones, so
  // the patch succeeds — identity refusals come from the create-time
  // checks above, never from a blank keep.
  let assert Ok(created) = bot_registry.create_bot(registry, params("ok"))
  let assert Ok(kept) =
    bot_registry.update_bot(
      registry,
      created.id,
      bot.BotUpdate(
        name: Some("   "),
        description: None,
        provider_id: None,
        model: None,
        system_prompt: None,
        tools: None,
        mcp_servers: None,
        allow_inbound: None,
        context_window: None,
        workspace_mode: None,
        workspace_net: None,
        workspace_domains: None,
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )
  should.equal(kept.name, "ok")
}

/// The provider-side half of the no-cross-edges rule: the provider
/// registry's delete guard refuses while a bot pins the provider,
/// through the STORE count — and deleting the bot unpins it again.
pub fn provider_delete_guard_counts_bots_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  let bots = start_registry(seam)

  let assert Ok(_) =
    bot_registry.create_bot(
      bots,
      bot.BotParams(..params("pinned"), provider_id: "p-test"),
    )

  let assert Ok(started_providers) =
    provider_registry.start_with_model_fetcher(
      test_config(),
      seam,
      process.new_name("nexus_bots_providers_test"),
      fn(_endpoint) { Error(openai.Transport("offline test")) },
    )
  let providers = started_providers.data

  // The 409 arrives from the PROVIDER registry; it never called the
  // bot registry (only the store's count).
  provider_registry.delete(providers, "p-test")
  |> should.equal(Error(provider_registry.StillReferenced))

  // Deleting the bot unpins the provider again.
  let assert [created] = store_mock.bots(mock)
  let assert Ok(Nil) = bot_registry.delete_bot(bots, created.id)
  provider_registry.delete(providers, "p-test")
  |> should.be_ok
}

/// The provider twin of `mint_reseeds_past_rows_minted_elsewhere_test`:
/// the same boot-only counter, the same multi-instance drift (p<N>
/// ids minted by another nexus on the same store), the same re-seed at
/// mint time. `p-test` (non-numeric) deliberately leaves the counter
/// alone — only `p<N>`-shaped ids count.
pub fn provider_mint_reseeds_past_rows_minted_elsewhere_test() {
  let seam = store_mock.seam(store_mock.start())
  let assert Ok(started_providers) =
    provider_registry.start_with_model_fetcher(
      test_config(),
      seam,
      process.new_name("nexus_bots_providers_drift_test"),
      fn(_endpoint) { Ok(["alias-1"]) },
    )
  let providers = started_providers.data
  let assert Ok([]) = provider_registry.list_providers(providers)
  // Another instance's mint lands after this registry's boot.
  let now = 1_700_000_000
  let assert Ok(Nil) =
    seam.insert_provider(store.StoredProvider(
      id: "p9",
      name: "minted-elsewhere",
      base_url: "http://elsewhere.test/v1",
      api_key_encrypted: None,
      key_version: 1,
      dialect: "openai",
      enabled: True,
      created_at: now,
      updated_at: now,
    ))
  // The mint re-seeds past it instead of colliding on p1.
  let assert Ok(created) =
    provider_registry.create(
      providers,
      provider.ProviderParams(
        name: "fresh",
        base_url: "http://fresh.test/v1",
        api_key: None,
      ),
    )
  should.equal(created.id, "p10")
  // The healed rows serve the duplicate-name pre-check too.
  provider_registry.create(
    providers,
    provider.ProviderParams(
      name: "minted-elsewhere",
      base_url: "http://elsewhere.test/v1",
      api_key: None,
    ),
  )
  |> should.equal(Error(provider_registry.DuplicateName))
}

// ---------------------------------------------------------------------------
// Per-bot toolsets (bots plan P2): save-time validation and normalization.
// ---------------------------------------------------------------------------

/// A fake catalog checker over a closed name list, reporting the first
/// unknown name exactly like `tools.by_names` does.
fn catalog_checker(known: List(String)) -> bot_registry.ValidateTools {
  fn(names) {
    case list.find(names, fn(name) { !list.contains(known, name) }) {
      Ok(unknown) -> Error("unknown tool name: " <> unknown)
      Error(_) -> Ok(names)
    }
  }
}

/// The catalog seam refuses unknown names; the registry surfaces the
/// checker's reason verbatim (`InvalidTools`), on create and patch alike,
/// and the store never sees the rejected rows.
pub fn unknown_tool_name_refused_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  let registry =
    start_registry_with_validator(
      seam,
      catalog_checker([
        "http_fetch",
        "web_search",
      ]),
    )

  bot_registry.create_bot(
    registry,
    bot.BotParams(
      ..params("tooled"),
      tools: Some([
        "http_fetch",
        "nope",
      ]),
    ),
  )
  |> should.equal(Error(bot_registry.InvalidTools("unknown tool name: nope")))

  let assert Ok(created) = bot_registry.create_bot(registry, params("plain"))
  bot_registry.update_bot(
    registry,
    created.id,
    bot.BotUpdate(
      name: None,
      description: None,
      provider_id: None,
      model: None,
      system_prompt: None,
      tools: Some(Some(["web_search", "ghost"])),
      mcp_servers: None,
      allow_inbound: None,
      context_window: None,
      workspace_mode: None,
      workspace_net: None,
      workspace_domains: None,
      skill_mode: option.None,
      skill_ids: option.None,
    ),
  )
  |> should.equal(Error(bot_registry.InvalidTools("unknown tool name: ghost")))

  // Only the one VALID create reached the store; both rejections were
  // refused before any write.
  let assert [plain_stored] = store_mock.bots(mock)
  should.equal(plain_stored.id, created.id)
}

/// Save-time normalization (the structural half): entries are trimmed,
/// blanks dropped, duplicates removed — first occurrence wins, because a
/// toolset is a set and the name tuple is the cache key. An explicit
/// empty list is the legitimate chat-only set; `[""]` is a refusal (the
/// caller meant a list and wrote none).
pub fn toolset_normalization_test() {
  let seam = store_mock.seam(store_mock.start())
  store_mock.ensure_fixture_provider(seam)
  let registry =
    start_registry_with_validator(
      seam,
      catalog_checker([
        "http_fetch",
        "web_search",
      ]),
    )

  let assert Ok(created) =
    bot_registry.create_bot(
      registry,
      bot.BotParams(
        ..params("messy"),
        tools: Some([
          "  http_fetch ",
          "",
          "web_search",
          "http_fetch",
        ]),
      ),
    )
  should.equal(created.tools, Some(["http_fetch", "web_search"]))

  // Chat-only survives normalization verbatim.
  let assert Ok(chat_only) =
    bot_registry.create_bot(
      registry,
      bot.BotParams(..params("quiet"), tools: Some([])),
    )
  should.equal(chat_only.tools, Some([]))

  // `[""]` refuses: an explicit list with no name in it.
  bot_registry.create_bot(
    registry,
    bot.BotParams(..params("blank"), tools: Some(["   "])),
  )
  |> should.equal(
    Error(bot_registry.InvalidTools(bot.describe(bot.InvalidTools))),
  )

  // PATCH three-state: a present list replaces (normalized), a present
  // null clears back to the default, absent keeps.
  let assert Ok(replaced) =
    bot_registry.update_bot(
      registry,
      created.id,
      bot.BotUpdate(
        name: None,
        description: None,
        provider_id: None,
        model: None,
        system_prompt: None,
        tools: Some(Some(["web_search"])),
        mcp_servers: None,
        allow_inbound: None,
        context_window: None,
        workspace_mode: None,
        workspace_net: None,
        workspace_domains: None,
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )
  should.equal(replaced.tools, Some(["web_search"]))

  let assert Ok(cleared) =
    bot_registry.update_bot(
      registry,
      created.id,
      bot.BotUpdate(
        name: None,
        description: None,
        provider_id: None,
        model: None,
        system_prompt: None,
        tools: Some(None),
        mcp_servers: None,
        allow_inbound: None,
        context_window: None,
        workspace_mode: None,
        workspace_net: None,
        workspace_domains: None,
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )
  should.equal(cleared.tools, None)

  let assert Ok(kept) =
    bot_registry.update_bot(
      registry,
      created.id,
      bot.BotUpdate(
        name: None,
        description: Some("a description"),
        provider_id: None,
        model: None,
        system_prompt: None,
        tools: None,
        mcp_servers: None,
        allow_inbound: None,
        context_window: None,
        workspace_mode: None,
        workspace_net: None,
        workspace_domains: None,
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )
  should.equal(kept.tools, None)
  should.equal(kept.description, "a description")
}

// ---------------------------------------------------------------------------
// Environments plan Phase 1: the boot validation closure's env gate
// ---------------------------------------------------------------------------

/// The REAL boot closure (`boot.bot_validate_tools`): a bot template
/// naming env tools is refused while no workspace root exists — the
/// same refusal a thread create gets — and accepted once one does.
/// Offline-provable because the closure was extracted from boot's
/// wiring; no tree is started.
pub fn boot_tool_validation_env_gate_test() {
  let assert Ok(no_root) =
    config.from_env(fn(name) {
      case name {
        "NEXUS_ENCRYPTION_KEY" ->
          Ok("MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=")
        _ -> Error(Nil)
      }
    })
  let with_root = config.Config(..no_root, workspace_root: Some("/srv/nx"))
  // Refused without a root, naming the honest reason.
  boot.bot_validate_tools(no_root, dict.new())(["bash"])
  |> should.equal(Error(
    "workspace tools require NEXUS_WORKSPACE_ROOT to be set",
  ))
  // Accepted with one (the catalog resolves env names config-
  // independently — the freeze overrides the gate past creation).
  boot.bot_validate_tools(with_root, dict.new())([
    "bash",
    "read_file",
  ])
  |> should.equal(Ok(["bash", "read_file"]))
  // Plain names keep the loud unknown refusal either way.
  boot.bot_validate_tools(with_root, dict.new())(["nope"])
  |> should.equal(Error("unknown tool name: nope"))
  // Per-tool MCP names are no longer accepted in bot.tools.
  boot.bot_validate_tools(with_root, dict.new())(["github__get_issue"])
  |> should.equal(Error("unknown tool name: github__get_issue"))
  // Whole MCP server names are validated via bot_validate_mcp_servers.
  boot.bot_validate_mcp_servers(["github", "linear"])(["github"])
  |> should.equal(Ok(["github"]))
  boot.bot_validate_mcp_servers(["github"])(["nope"])
  |> should.equal(Error("unknown MCP server: nope"))
}

// ---------------------------------------------------------------------------
// Context window validation & three-state PATCH (context-compaction Phase 1)
// ---------------------------------------------------------------------------

pub fn context_window_create_update_clear_and_reject_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  let registry = start_registry(seam)

  // Rejects values below bot.min_context_window (4096) or above int4 max.
  bot_registry.create_bot(
    registry,
    bot.BotParams(..params("too-small"), context_window: Some(4095)),
  )
  |> should.equal(Error(bot_registry.InvalidContextWindow))
  bot_registry.create_bot(
    registry,
    bot.BotParams(
      ..params("too-large"),
      context_window: Some(bot.max_context_window + 1),
    ),
  )
  |> should.equal(Error(bot_registry.InvalidContextWindow))

  // Accepts the exact floor (4096) as well as larger budgets.
  let assert Ok(at_floor) =
    bot_registry.create_bot(
      registry,
      bot.BotParams(
        ..params("at-floor"),
        context_window: Some(bot.min_context_window),
      ),
    )
  at_floor.context_window |> should.equal(Some(bot.min_context_window))

  let assert Ok(created) =
    bot_registry.create_bot(
      registry,
      bot.BotParams(..params("budgeted"), context_window: Some(32_768)),
    )
  created.context_window |> should.equal(Some(32_768))

  // PATCH absent keeps the stored value.
  let assert Ok(kept) =
    bot_registry.update_bot(
      registry,
      created.id,
      bot.BotUpdate(
        name: None,
        description: Some("updated"),
        provider_id: None,
        model: None,
        system_prompt: None,
        tools: None,
        mcp_servers: None,
        allow_inbound: None,
        context_window: None,
        workspace_mode: None,
        workspace_net: None,
        workspace_domains: None,
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )
  kept.context_window |> should.equal(Some(32_768))

  // PATCH below floor refuses without mutating.
  bot_registry.update_bot(
    registry,
    created.id,
    bot.BotUpdate(
      name: None,
      description: None,
      provider_id: None,
      model: None,
      system_prompt: None,
      tools: None,
      mcp_servers: None,
      allow_inbound: None,
      context_window: Some(Some(1024)),
      workspace_mode: None,
      workspace_net: None,
      workspace_domains: None,
      skill_mode: option.None,
      skill_ids: option.None,
    ),
  )
  |> should.equal(Error(bot_registry.InvalidContextWindow))
  let assert Ok(unchanged) = bot_registry.get_bot(registry, created.id)
  unchanged.context_window |> should.equal(Some(32_768))

  // PATCH Some(Some(n)) replaces, Some(None) clears back to None.
  let assert Ok(replaced) =
    bot_registry.update_bot(
      registry,
      created.id,
      bot.BotUpdate(
        name: None,
        description: None,
        provider_id: None,
        model: None,
        system_prompt: None,
        tools: None,
        mcp_servers: None,
        allow_inbound: None,
        context_window: Some(Some(131_072)),
        workspace_mode: None,
        workspace_net: None,
        workspace_domains: None,
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )
  replaced.context_window |> should.equal(Some(131_072))

  let assert Ok(cleared) =
    bot_registry.update_bot(
      registry,
      created.id,
      bot.BotUpdate(
        name: None,
        description: None,
        provider_id: None,
        model: None,
        system_prompt: None,
        tools: None,
        mcp_servers: None,
        allow_inbound: None,
        context_window: Some(None),
        workspace_mode: None,
        workspace_net: None,
        workspace_domains: None,
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )
  cleared.context_window |> should.equal(None)
}

pub fn workspace_policy_create_update_and_domain_validation_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  let registry = start_registry(seam)

  // Invalid domain entries refuse loudly at create.
  let assert Error(bot_registry.InvalidWorkspaceDomains(_)) =
    bot_registry.create_bot(
      registry,
      bot.BotParams(
        ..params("bad-url-domain"),
        workspace_net: bot.NetProxy,
        workspace_domains: ["https://api.github.com"],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )
  let assert Error(bot_registry.InvalidWorkspaceDomains(_)) =
    bot_registry.create_bot(
      registry,
      bot.BotParams(
        ..params("bad-ip-domain"),
        workspace_net: bot.NetProxy,
        workspace_domains: ["127.0.0.1"],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )

  // Valid create normalizes & deduplicates domains and persists mode + net.
  let assert Ok(created) =
    bot_registry.create_bot(
      registry,
      bot.BotParams(
        ..params("researcher"),
        workspace_mode: bot.WorkspaceBot,
        workspace_net: bot.NetProxy,
        workspace_domains: ["  API.GitHub.COM ", "*.PyPI.org", "api.github.com"],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )
  created.workspace_mode |> should.equal(bot.WorkspaceBot)
  created.workspace_net |> should.equal(bot.NetProxy)
  created.workspace_domains |> should.equal(["api.github.com", "*.pypi.org"])

  // PATCH absent keeps workspace policies; PATCH invalid domains refuses.
  let assert Ok(kept) =
    bot_registry.update_bot(
      registry,
      created.id,
      bot.BotUpdate(
        name: None,
        description: Some("unchanged ws"),
        provider_id: None,
        model: None,
        system_prompt: None,
        tools: None,
        mcp_servers: None,
        allow_inbound: None,
        context_window: None,
        workspace_mode: None,
        workspace_net: None,
        workspace_domains: None,
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )
  kept.workspace_mode |> should.equal(bot.WorkspaceBot)
  kept.workspace_net |> should.equal(bot.NetProxy)
  kept.workspace_domains |> should.equal(["api.github.com", "*.pypi.org"])

  let assert Error(bot_registry.InvalidWorkspaceDomains(_)) =
    bot_registry.update_bot(
      registry,
      created.id,
      bot.BotUpdate(
        name: None,
        description: None,
        provider_id: None,
        model: None,
        system_prompt: None,
        tools: None,
        mcp_servers: None,
        allow_inbound: None,
        context_window: None,
        workspace_mode: None,
        workspace_net: None,
        workspace_domains: Some(["bad host"]),
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )

  // PATCH updates mode, net, and clears domains.
  let assert Ok(updated) =
    bot_registry.update_bot(
      registry,
      created.id,
      bot.BotUpdate(
        name: None,
        description: None,
        provider_id: None,
        model: None,
        system_prompt: None,
        tools: None,
        mcp_servers: None,
        allow_inbound: None,
        context_window: None,
        workspace_mode: Some(bot.WorkspaceThread),
        workspace_net: Some(bot.NetHost),
        workspace_domains: Some([]),
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )
  updated.workspace_mode |> should.equal(bot.WorkspaceThread)
  updated.workspace_net |> should.equal(bot.NetHost)
  updated.workspace_domains |> should.equal([])

  // workspace_domains with NetNone is still syntactically validated and
  // preserved (inert outside proxy so toggling proxy off/on keeps the list).
  let assert Error(bot_registry.InvalidWorkspaceDomains(_)) =
    bot_registry.create_bot(
      registry,
      bot.BotParams(
        ..params("inert-bad-dom"),
        workspace_net: bot.NetNone,
        workspace_domains: ["not a host"],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )
  let assert Ok(inert_kept) =
    bot_registry.create_bot(
      registry,
      bot.BotParams(
        ..params("inert-good-dom"),
        workspace_net: bot.NetNone,
        workspace_domains: ["API.GitHub.com"],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )
  inert_kept.workspace_net |> should.equal(bot.NetNone)
  inert_kept.workspace_domains |> should.equal(["api.github.com"])
}

pub fn mcp_servers_create_update_normalize_and_validate_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  let assert Ok(started) =
    bot_registry.start(
      seam,
      process.new_name("nexus_bot_mcp_test"),
      fn(names) { Ok(names) },
      boot.bot_validate_mcp_servers(["github", "linear"]),
      fn() { bot_registry.ToolCatalog([]) },
    )
  let registry = started.data

  // Blank-only list rejected structurally.
  let assert Error(bot_registry.InvalidMcpServers(_)) =
    bot_registry.create_bot(
      registry,
      bot.BotParams(..params("blank-mcp"), mcp_servers: ["   "]),
    )

  // Unknown server rejected by validator.
  let assert Error(bot_registry.InvalidMcpServers(reason)) =
    bot_registry.create_bot(
      registry,
      bot.BotParams(..params("unknown-mcp"), mcp_servers: ["nope"]),
    )
  should.equal(reason, "unknown MCP server: nope")

  // Valid servers are trimmed, deduplicated, and sorted.
  let assert Ok(created) =
    bot_registry.create_bot(
      registry,
      bot.BotParams(..params("with-mcp"), mcp_servers: [
        " linear ",
        "github",
        "linear",
      ]),
    )
  created.mcp_servers |> should.equal(["github", "linear"])

  // PATCH with mcp_servers: None preserves existing list.
  let assert Ok(kept) =
    bot_registry.update_bot(
      registry,
      created.id,
      bot.BotUpdate(
        name: None,
        description: Some("keep mcp"),
        provider_id: None,
        model: None,
        system_prompt: None,
        tools: None,
        mcp_servers: None,
        allow_inbound: None,
        context_window: None,
        workspace_mode: None,
        workspace_net: None,
        workspace_domains: None,
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )
  kept.mcp_servers |> should.equal(["github", "linear"])

  // PATCH with mcp_servers: Some([]) clears all MCP servers.
  let assert Ok(cleared) =
    bot_registry.update_bot(
      registry,
      created.id,
      bot.BotUpdate(
        name: None,
        description: None,
        provider_id: None,
        model: None,
        system_prompt: None,
        tools: None,
        mcp_servers: Some([]),
        allow_inbound: None,
        context_window: None,
        workspace_mode: None,
        workspace_net: None,
        workspace_domains: None,
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )
  cleared.mcp_servers |> should.equal([])
}

// ---------------------------------------------------------------------------
// Clone (nexus-twxl): duplicate a bot's config into a new row.
// ---------------------------------------------------------------------------

/// A full-featured source bot to clone: every template field set, so a
/// dropped field on the copy path shows up as a diff.
fn clone_source(name: String) -> bot.Bot {
  bot.Bot(
    id: "b1",
    name: name,
    description: "research prose",
    provider_id: store_mock.fixture_provider_id,
    model: "alias-9",
    system_prompt: Some("be terse"),
    tools: Some(["http_fetch", "web_fetch"]),
    mcp_servers: ["github"],
    allow_inbound: False,
    context_window: Some(8192),
    workspace_mode: bot.WorkspaceBot,
    workspace_net: bot.NetProxy,
    workspace_domains: ["example.com"],
    skill_mode: bot.SkillsSelected,
    skill_ids: [],
    created_at: 1_700_000_000,
    updated_at: 1_700_000_001,
  )
}

/// Seed a source row straight into the store, then start the registry
/// over it (the boot-load path).
fn start_registry_with_source(
  source: bot.Bot,
) -> process.Subject(bot_registry.Msg) {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  let assert Ok(Nil) = seam.insert_bot(source)
  start_registry(seam)
}

/// The copy is field-for-field over the whole template, and the
/// registry-owned halves are fresh: new id, open inbound gate (like any
/// create), and the `"<name> copy"` display name.
pub fn clone_copies_every_template_field_test() {
  let registry = start_registry_with_source(clone_source("Writer"))
  let assert Ok(clone) = bot_registry.clone_bot(registry, "b1")

  should.equal(clone.id, "b2")
  should.equal(clone.name, "Writer copy")
  should.equal(clone.description, "research prose")
  should.equal(clone.provider_id, store_mock.fixture_provider_id)
  should.equal(clone.model, "alias-9")
  should.equal(clone.system_prompt, Some("be terse"))
  should.equal(clone.tools, Some(["http_fetch", "web_fetch"]))
  should.equal(clone.mcp_servers, ["github"])
  should.equal(clone.context_window, Some(8192))
  should.equal(clone.workspace_mode, bot.WorkspaceBot)
  should.equal(clone.workspace_net, bot.NetProxy)
  should.equal(clone.workspace_domains, ["example.com"])
  // The gate is the registry's, not the source's: a clone starts open
  // exactly like a hand-built create (to_row's rule).
  should.equal(clone.allow_inbound, True)

  // Both rows exist; the source is untouched.
  let assert Ok(all) = bot_registry.list_bots(registry)
  should.equal(
    all |> list.map(fn(b) { b.id }) |> list.sort(by: string.compare),
    ["b1", "b2"],
  )
  let assert Ok(source) = bot_registry.get_bot(registry, "b1")
  should.equal(source.allow_inbound, False)
  should.equal(source.name, "Writer")
}

/// The name mints past the source AND past an existing "copy": the
/// case-insensitive uniqueness rule is what the suffix search walks, so
/// "Writer copy" already taken lands on "Writer copy 2".
pub fn clone_name_mints_past_existing_copies_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  let assert Ok(Nil) = seam.insert_bot(clone_source("Writer"))
  let assert Ok(Nil) =
    seam.insert_bot(
      bot.Bot(..clone_source("Writer"), id: "b2", name: "Writer copy"),
    )
  let registry = start_registry(seam)

  let assert Ok(clone) = bot_registry.clone_bot(registry, "b1")
  should.equal(clone.name, "Writer copy 2")
  should.equal(clone.id, "b3")

  // A third clone bumps again.
  let assert Ok(another) = bot_registry.clone_bot(registry, "b1")
  should.equal(another.name, "Writer copy 3")
}

/// The uniqueness check is case-insensitive like every other name path:
/// a "writer COPY" row already owned blocks the plain "Writer copy".
pub fn clone_name_check_is_case_insensitive_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  let assert Ok(Nil) = seam.insert_bot(clone_source("Writer"))
  let assert Ok(Nil) =
    seam.insert_bot(
      bot.Bot(..clone_source("Writer"), id: "b2", name: "writer COPY"),
    )
  let registry = start_registry(seam)

  let assert Ok(clone) = bot_registry.clone_bot(registry, "b1")
  should.equal(clone.name, "Writer copy 2")
}

/// Unknown id answers the closed `Unknown` (404 upstream), like
/// Get/Update/Delete.
pub fn clone_unknown_bot_is_unknown_test() {
  let registry = start_registry_with_source(clone_source("Writer"))
  bot_registry.clone_bot(registry, "b404")
  |> should.equal(Error(bot_registry.Unknown))
}

/// A clone of a bot whose toolset names a tool the catalog seam rejects
/// fails LOUDLY through the create-path validation — the copy is a
/// template, not a bypass of the frozen-toolset rule.
pub fn clone_refuses_a_stale_toolset_loudly_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  let assert Ok(Nil) =
    seam.insert_bot(
      bot.Bot(
        ..clone_source("Writer"),
        tools: Some(["http_fetch", "gone_tool"]),
      ),
    )
  let registry =
    start_registry_with_validator(seam, fn(names) {
      case list.any(names, fn(n) { n == "gone_tool" }) {
        True -> Error("unknown tool name: gone_tool")
        False -> Ok(names)
      }
    })

  bot_registry.clone_bot(registry, "b1")
  |> should.equal(
    Error(bot_registry.InvalidTools("unknown tool name: gone_tool")),
  )

  // Nothing half-created behind the refusal.
  let assert Ok(all) = bot_registry.list_bots(registry)
  should.equal(all |> list.map(fn(b) { b.id }), ["b1"])
}
