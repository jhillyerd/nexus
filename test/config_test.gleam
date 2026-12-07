import envoy
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import nexus/config
import nexus/support/log

/// Valid base64 of exactly 32 bytes — the shared test fixture value
/// (same convention as the other suites' `encryption_key` field).
const key_b64 = "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY="

fn set_all(pairs: List(#(String, String))) -> Nil {
  // Clear every variable we might read — including the hard-cut
  // BIFROST_*/NEXUS_MODEL_DEFAULT trio, so the "ignored" tests below
  // prove the loader no longer reads them even when present.
  envoy.unset("BIFROST_BASE_URL")
  envoy.unset("BIFROST_API_KEY")
  envoy.unset("NEXUS_MODEL_DEFAULT")
  envoy.unset("NEXUS_ENCRYPTION_KEY")
  envoy.unset("NEXUS_SSE_FIRST_RESPONSE_TIMEOUT_MS")
  envoy.unset("NEXUS_STREAM_IDLE_TIMEOUT_MS")
  envoy.unset("NEXUS_HTTP_BIND")
  envoy.unset("NEXUS_HTTP_PORT")
  envoy.unset("NEXUS_UI_TOKEN")
  envoy.unset("NEXUS_SYSTEM_PROMPT")
  envoy.unset("NEXUS_UTILITY_ENABLED")
  envoy.unset("NEXUS_UTILITY_DELAY_MS")
  envoy.unset("NEXUS_CODEMODE")
  envoy.unset("NEXUS_CODEMODE_TIMEOUT_MS")
  envoy.unset("NEXUS_CODEMODE_MAX_OUTPUT_CHARS")
  envoy.unset("NEXUS_PLUGINS")
  envoy.unset("NEXUS_SEARXNG_BASE_URL")
  envoy.unset("NEXUS_SEARXNG_TOKEN")
  envoy.unset("NEXUS_PLUGIN_TIMEOUT_MS")
  envoy.unset("NEXUS_PLUGIN_MAX_OUTPUT_CHARS")
  envoy.unset("NEXUS_MCP_SERVERS_JSON")
  envoy.unset("NEXUS_WORKSPACE_ROOT")
  envoy.unset("NEXUS_WORKSPACE_SANDBOX")
  envoy.unset("NEXUS_WORKSPACE_SANDBOX_BIN")
  envoy.unset("NEXUS_WORKSPACE_TOOLCHAIN")
  envoy.unset("NEXUS_WORKSPACE_STATE_DIR")
  envoy.unset("NEXUS_WORKSPACE_MAX_MEMORY_MB")
  envoy.unset("NEXUS_WORKSPACE_MAX_PIDS")
  envoy.unset("NEXUS_ENV_TIMEOUT_MS")
  envoy.unset("NEXUS_ENV_MAX_OUTPUT_BYTES")
  // TUI pairing hygiene (tui-pairing plan): the default-7 assertion is
  // only meaningful when the caller's shell has not exported an
  // override (env leakage is real — see the seed-key foot-gun).
  envoy.unset("NEXUS_NODE_IDLE_DAYS")
  envoy.unset("NEXUS_LOG_LEVEL")
  envoy.unset("NEXUS_HTTP_FETCH_MAX_BYTES")
  envoy.unset("NEXUS_HTTP_FETCH_TIMEOUT_MS")
  envoy.unset("NEXUS_HTTP_FETCH_ALLOW_PRIVATE")
  envoy.unset("NEXUS_WEB_FETCH_MAX_RAW_BYTES")
  envoy.unset("NEXUS_WEB_FETCH_MAX_DECOMPRESSED_BYTES")
  envoy.unset("NEXUS_WEB_FETCH_DEFAULT_CHARS")
  envoy.unset("NEXUS_WEB_FETCH_MAX_CHARS")
  envoy.unset("NEXUS_WEB_FETCH_CACHE_TTL_MS")
  envoy.unset("NEXUS_DEFAULT_CONTEXT_WINDOW")
  envoy.unset("NEXUS_COMPACTION_KEEP_TAIL_PCT")
  envoy.unset("NEXUS_COMPACTION_MAX_TOKENS")
  envoy.unset("NEXUS_COMPACTION_ENABLED")
  envoy.unset("NEXUS_COMPACTION_THRESHOLD_PCT")
  envoy.unset("NEXUS_COMPACTION_DELAY_MS")
  list.each(pairs, fn(pair) { envoy.set(pair.0, pair.1) })
}

pub fn workspace_root_must_be_absolute_test() {
  // Environments plan Phase 1: a relative root would resolve against
  // the BEAM's cwd — refuse it loudly at load (smart-loop S6).
  set_all([
    #("NEXUS_ENCRYPTION_KEY", "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY="),
    #("NEXUS_WORKSPACE_ROOT", "ws"),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(
    error.message,
    "NEXUS_WORKSPACE_ROOT must be an",
  ))
  set_all([
    #("NEXUS_ENCRYPTION_KEY", "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY="),
    #("NEXUS_WORKSPACE_ROOT", "/srv/ws"),
  ])
  let assert Ok(cfg) = config.load()
  should.equal(cfg.workspace_root, Some("/srv/ws"))

  // Reject '/' and '..' segments so config agrees with workspace_gc.
  set_all([
    #("NEXUS_ENCRYPTION_KEY", "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY="),
    #("NEXUS_WORKSPACE_ROOT", "/"),
  ])
  should.be_error(config.load())
  set_all([
    #("NEXUS_ENCRYPTION_KEY", "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY="),
    #("NEXUS_WORKSPACE_ROOT", "/srv/ws/../etc"),
  ])
  should.be_error(config.load())
}

pub fn env_knob_bounds_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY="),
    #("NEXUS_ENV_TIMEOUT_MS", "10"),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(error.message, "NEXUS_ENV_TIMEOUT_MS"))
}

pub fn load_requires_encryption_key_test() {
  set_all([])
  let assert Error(error) = config.load()
  should.be_true(string.contains(error.message, "NEXUS_ENCRYPTION_KEY"))
}

pub fn empty_string_counts_as_missing_test() {
  set_all([#("NEXUS_ENCRYPTION_KEY", "")])
  should.be_error(config.load())
}

pub fn load_rejects_wrong_length_encryption_key_test() {
  set_all([#("NEXUS_ENCRYPTION_KEY", "c2hvcnQ=")])
  let assert Error(error) = config.load()
  // Fixed crypto error text — never the submitted value.
  should.be_true(string.contains(error.message, "32 bytes"))
}

pub fn load_rejects_non_base64_encryption_key_test() {
  set_all([#("NEXUS_ENCRYPTION_KEY", "not!base64!!")])
  should.be_error(config.load())
}

/// The P3 hard cut: the single-provider env trio is GONE. Booting with
/// them set (but no encryption key) must fail on the encryption key —
/// not read them — and a fully valid load ignores them entirely.
pub fn load_ignores_bifrost_env_test() {
  set_all([
    #("BIFROST_BASE_URL", "https://bifrost.example"),
    #("BIFROST_API_KEY", "sk-test"),
    #("NEXUS_MODEL_DEFAULT", "m"),
    #("NEXUS_ENCRYPTION_KEY", key_b64),
  ])
  // The /v1-less BIFROST_BASE_URL would have failed the old loader;
  // today it is not read at all.
  let assert Ok(cfg) = config.load()
  cfg.encryption_key |> should.equal(key_b64)
}

pub fn load_defaults_test() {
  set_all([#("NEXUS_ENCRYPTION_KEY", key_b64)])
  let assert Ok(cfg) = config.load()
  cfg.sse_first_response_timeout_ms |> should.equal(30_000)
  cfg.stream_idle_timeout_ms |> should.equal(120_000)
  cfg.http_bind |> should.equal("127.0.0.1")
  cfg.http_port |> should.equal(8080)
  cfg.ui_token |> should.equal(None)
  // Bots P3c: the hop guard ships at 4 (four bot-to-bot hops max).
  cfg.max_bot_hops |> should.equal(4)
  should.be_true(cfg.system_prompt |> string.starts_with("You are nexus"))
}

pub fn load_overrides_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_MAX_BOT_HOPS", "2"),
    #("NEXUS_SSE_FIRST_RESPONSE_TIMEOUT_MS", "60000"),
    #("NEXUS_STREAM_IDLE_TIMEOUT_MS", "5000"),
    #("NEXUS_HTTP_BIND", "0.0.0.0"),
    #("NEXUS_HTTP_PORT", "9000"),
    #("NEXUS_UI_TOKEN", "sekrit"),
    #("NEXUS_SYSTEM_PROMPT", "custom prompt"),
  ])
  let assert Ok(cfg) = config.load()
  cfg.max_bot_hops |> should.equal(2)
  cfg.sse_first_response_timeout_ms |> should.equal(60_000)
  cfg.stream_idle_timeout_ms |> should.equal(5000)
  cfg.http_bind |> should.equal("0.0.0.0")
  cfg.http_port |> should.equal(9000)
  cfg.ui_token |> should.equal(Some("sekrit"))
  cfg.system_prompt |> should.equal("custom prompt")
}

/// The ASCII-only codemode warning rides the DEFAULT prompt only while
/// codemode is on: manual testing showed models writing em dashes into
/// Lua string literals in every new thread, and the tool description
/// alone was not being read first.
pub fn system_prompt_gains_codemode_ascii_note_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_CODEMODE", "true"),
  ])
  let assert Ok(cfg) = config.load()
  should.be_true(cfg.system_prompt |> string.starts_with("You are nexus"))
  should.be_true(cfg.system_prompt |> string.contains("ASCII-only"))
  should.be_true(cfg.system_prompt |> string.contains("string.char"))
}

pub fn system_prompt_without_codemode_has_no_ascii_note_test() {
  set_all([#("NEXUS_ENCRYPTION_KEY", key_b64)])
  let assert Ok(cfg) = config.load()
  should.be_false(cfg.system_prompt |> string.contains("ASCII"))
}

/// An explicitly set NEXUS_SYSTEM_PROMPT is the operator's text: never
/// amended, even with codemode enabled.
pub fn explicit_system_prompt_is_never_amended_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_CODEMODE", "true"),
    #("NEXUS_SYSTEM_PROMPT", "custom prompt"),
  ])
  let assert Ok(cfg) = config.load()
  cfg.system_prompt |> should.equal("custom prompt")
}

pub fn load_rejects_non_integer_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_SSE_FIRST_RESPONSE_TIMEOUT_MS", "soon"),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(
    error.message,
    "NEXUS_SSE_FIRST_RESPONSE_TIMEOUT_MS",
  ))
}

/// A negative delay would only surface as a timer crash at the first
/// committed exchange — misconfiguration must fail the load instead.
pub fn load_rejects_negative_utility_delay_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_UTILITY_DELAY_MS", "-1"),
  ])
  let assert Error(error) = config.load()
  error.message
  |> should.equal(
    "environment variable NEXUS_UTILITY_DELAY_MS must be >= 0: -1",
  )
}

pub fn load_rejects_negative_http_fetch_timeout_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_HTTP_FETCH_TIMEOUT_MS", "-1"),
  ])
  let assert Error(error) = config.load()
  error.message
  |> should.equal(
    "environment variable NEXUS_HTTP_FETCH_TIMEOUT_MS must be >= 0: -1",
  )
}

// ---------------------------------------------------------------------------
// Codemode (phase 1)
// ---------------------------------------------------------------------------

/// Off by default: the frozen tool envelope is byte-identical to the
/// pre-codemode registry until the flag is explicitly set.
pub fn load_codemode_defaults_test() {
  set_all([#("NEXUS_ENCRYPTION_KEY", key_b64)])
  let assert Ok(cfg) = config.load()
  cfg.codemode |> should.equal(False)
  cfg.codemode_timeout_ms |> should.equal(30_000)
  cfg.codemode_max_output_chars |> should.equal(32_768)
}

/// Plugin-config Phase 2: operational plugin guardrails keep their defaults.
pub fn load_plugin_defaults_test() {
  set_all([#("NEXUS_ENCRYPTION_KEY", key_b64)])
  let assert Ok(cfg) = config.load()
  cfg.plugin_timeout_ms |> should.equal(30_000)
  cfg.plugin_max_output_chars |> should.equal(32_768)
}

/// Removed plugin env vars fail boot loudly so upgrading operators cannot
/// silently lose searxng or other plugins; operational guardrails still parse.
pub fn load_rejects_removed_plugin_env_vars_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_PLUGIN_TIMEOUT_MS", "1234"),
    #("NEXUS_PLUGIN_MAX_OUTPUT_CHARS", "512"),
  ])
  let assert Ok(cfg) = config.load()
  cfg.plugin_timeout_ms |> should.equal(1234)
  cfg.plugin_max_output_chars |> should.equal(512)

  // Each removed env var fails loudly pointing to Settings → Plugins.
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_PLUGINS", "searxng"),
  ])
  let assert Error(err1) = config.load()
  should.be_true(string.contains(err1.message, "NEXUS_PLUGINS"))
  should.be_true(string.contains(err1.message, "Settings"))

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_SEARXNG_BASE_URL", "http://127.0.0.1:8080"),
  ])
  let assert Error(err2) = config.load()
  should.be_true(string.contains(err2.message, "NEXUS_SEARXNG_BASE_URL"))
  should.be_true(string.contains(err2.message, "Settings"))

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_SEARXNG_TOKEN", "secret-token"),
  ])
  let assert Error(err3) = config.load()
  should.be_true(string.contains(err3.message, "NEXUS_SEARXNG_TOKEN"))
  should.be_true(string.contains(err3.message, "Settings"))
}

/// A sub-100ms adapter deadline could never serve a call — fail the
/// load, like the codemode timeout floor.
pub fn load_rejects_low_plugin_timeout_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_PLUGIN_TIMEOUT_MS", "99"),
  ])
  let assert Error(error) = config.load()
  error.message
  |> should.equal(
    "environment variable NEXUS_PLUGIN_TIMEOUT_MS must be >= 100: 99",
  )
}

pub fn load_rejects_negative_plugin_output_cap_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_PLUGIN_MAX_OUTPUT_CHARS", "-1"),
  ])
  let assert Error(error) = config.load()
  error.message
  |> should.equal(
    "environment variable NEXUS_PLUGIN_MAX_OUTPUT_CHARS must be >= 0: -1",
  )
}

pub fn load_codemode_overrides_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_CODEMODE", "true"),
    #("NEXUS_CODEMODE_TIMEOUT_MS", "5000"),
    #("NEXUS_CODEMODE_MAX_OUTPUT_CHARS", "1024"),
  ])
  let assert Ok(cfg) = config.load()
  cfg.codemode |> should.equal(True)
  cfg.codemode_timeout_ms |> should.equal(5000)
  cfg.codemode_max_output_chars |> should.equal(1024)
}

/// A sub-second deadline could never run a script — fail the load.
pub fn load_rejects_low_codemode_timeout_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_CODEMODE_TIMEOUT_MS", "999"),
  ])
  let assert Error(error) = config.load()
  error.message
  |> should.equal(
    "environment variable NEXUS_CODEMODE_TIMEOUT_MS must be >= 1000: 999",
  )
}

pub fn load_rejects_negative_codemode_timeout_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_CODEMODE_TIMEOUT_MS", "-1"),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(error.message, "NEXUS_CODEMODE_TIMEOUT_MS"))
}

pub fn load_rejects_non_integer_codemode_timeout_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_CODEMODE_TIMEOUT_MS", "soon"),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(error.message, "NEXUS_CODEMODE_TIMEOUT_MS"))
}

pub fn load_rejects_negative_codemode_output_cap_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_CODEMODE_MAX_OUTPUT_CHARS", "-1"),
  ])
  let assert Error(error) = config.load()
  error.message
  |> should.equal(
    "environment variable NEXUS_CODEMODE_MAX_OUTPUT_CHARS must be >= 0: -1",
  )
}

pub fn load_rejects_non_boolean_codemode_flag_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_CODEMODE", "maybe"),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(error.message, "NEXUS_CODEMODE"))
}

// ---- MCP servers (plugin-api plan Phase 2) --------------------------------

pub fn mcp_servers_absent_by_default_test() {
  set_all([#("NEXUS_ENCRYPTION_KEY", key_b64)])
  let assert Ok(cfg) = config.load()
  cfg.mcp_servers |> should.equal([])
}

pub fn mcp_servers_parse_full_entry_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #(
      "NEXUS_MCP_SERVERS_JSON",
      "[{\"name\":\"github\",\"command\":\"npx\","
        <> "\"args\":[\"-y\",\"@modelcontextprotocol/server-github\"],"
        <> "\"env\":{\"GITHUB_TOKEN\":\"tok\"},\"timeout_ms\":60000}]",
    ),
  ])
  let assert Ok(cfg) = config.load()
  let assert [server] = cfg.mcp_servers
  server.name |> should.equal("github")
  server.command |> should.equal("npx")
  server.args |> should.equal(["-y", "@modelcontextprotocol/server-github"])
  server.timeout_ms |> should.equal(Some(60_000))
  let assert [#(k, v)] = server.env
  k |> should.equal("GITHUB_TOKEN")
  v |> should.equal("tok")
}

pub fn mcp_servers_defaults_are_empty_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_MCP_SERVERS_JSON", "[{\"name\":\"fs\",\"command\":\"./fs\"}]"),
  ])
  let assert Ok(cfg) = config.load()
  let assert [server] = cfg.mcp_servers
  server.args |> should.equal([])
  server.env |> should.equal([])
  server.timeout_ms |> should.equal(None)
}

pub fn mcp_servers_blank_string_is_empty_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_MCP_SERVERS_JSON", "   "),
  ])
  let assert Ok(cfg) = config.load()
  cfg.mcp_servers |> should.equal([])
}

pub fn mcp_servers_rejects_invalid_json_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_MCP_SERVERS_JSON", "[{name: github}]"),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(error.message, "NEXUS_MCP_SERVERS_JSON"))
}

pub fn mcp_servers_rejects_bad_name_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_MCP_SERVERS_JSON", "[{\"name\":\"bad__name\",\"command\":\"x\"}]"),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(error.message, "bad__name"))
}

pub fn mcp_servers_rejects_duplicate_names_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #(
      "NEXUS_MCP_SERVERS_JSON",
      "[{\"name\":\"a\",\"command\":\"x\"},{\"name\":\"a\",\"command\":\"y\"}]",
    ),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(error.message, "duplicate"))
}

pub fn mcp_servers_rejects_empty_command_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_MCP_SERVERS_JSON", "[{\"name\":\"a\",\"command\":\"  \"}]"),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(error.message, "command"))
}

pub fn mcp_servers_rejects_env_key_with_equals_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #(
      "NEXUS_MCP_SERVERS_JSON",
      "[{\"name\":\"a\",\"command\":\"x\",\"env\":{\"A=B\":\"v\"}}]",
    ),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(error.message, "'='"))
}

pub fn mcp_servers_rejects_low_timeout_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #(
      "NEXUS_MCP_SERVERS_JSON",
      "[{\"name\":\"a\",\"command\":\"x\",\"timeout_ms\":10}]",
    ),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(error.message, "timeout_ms"))
}

pub fn mcp_servers_rejects_nul_in_env_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #(
      "NEXUS_MCP_SERVERS_JSON",
      "[{\"name\":\"a\",\"command\":\"x\",\"env\":{\"K\":\"v\\u0000\"}}]",
    ),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(error.message, "NUL"))
}

pub fn mcp_servers_rejects_nul_in_command_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_MCP_SERVERS_JSON", "[{\"name\":\"a\",\"command\":\"x\\u0000y\"}]"),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(error.message, "NUL"))
}

// ---------------------------------------------------------------------------
// TUI pairing hygiene (tui-pairing plan)
// ---------------------------------------------------------------------------

/// The idle-node sweep ships enabled at 7 days.
pub fn node_idle_days_defaults_and_overrides_test() {
  set_all([#("NEXUS_ENCRYPTION_KEY", key_b64)])
  let assert Ok(cfg) = config.load()
  cfg.node_idle_days |> should.equal(7)
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_NODE_IDLE_DAYS", "0"),
  ])
  let assert Ok(cfg) = config.load()
  // 0 legitimately DISABLES the sweep (a credential lives until
  // revoked) — the floor is non-negative, not positive.
  cfg.node_idle_days |> should.equal(0)
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_NODE_IDLE_DAYS", "30"),
  ])
  let assert Ok(cfg) = config.load()
  cfg.node_idle_days |> should.equal(30)
}

pub fn node_idle_days_rejects_negative_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_NODE_IDLE_DAYS", "-1"),
  ])
  let assert Error(error) = config.load()
  error.message
  |> should.equal("environment variable NEXUS_NODE_IDLE_DAYS must be >= 0: -1")
}

pub fn log_level_defaults_and_overrides_test() {
  set_all([#("NEXUS_ENCRYPTION_KEY", key_b64)])
  let assert Ok(cfg) = config.load()
  cfg.log_level |> should.equal(log.Info)

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_LOG_LEVEL", "debug"),
  ])
  let assert Ok(cfg) = config.load()
  cfg.log_level |> should.equal(log.Debug)

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_LOG_LEVEL", "WARNING"),
  ])
  let assert Ok(cfg) = config.load()
  cfg.log_level |> should.equal(log.Warn)

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_LOG_LEVEL", "error"),
  ])
  let assert Ok(cfg) = config.load()
  cfg.log_level |> should.equal(log.Error)
}

pub fn log_level_rejects_invalid_value_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_LOG_LEVEL", "verbose"),
  ])
  let assert Error(error) = config.load()
  error.message
  |> should.equal(
    "environment variable NEXUS_LOG_LEVEL must be one of: debug, info, warn, error: verbose",
  )
}

// ---------------------------------------------------------------------------
// web_fetch knobs
// ---------------------------------------------------------------------------

pub fn web_fetch_defaults_and_overrides_test() {
  set_all([#("NEXUS_ENCRYPTION_KEY", key_b64)])
  let assert Ok(cfg) = config.load()
  cfg.web_fetch_max_raw_bytes |> should.equal(1_048_576)
  cfg.web_fetch_max_decompressed_bytes |> should.equal(8_388_608)
  cfg.web_fetch_default_chars |> should.equal(12_000)
  cfg.web_fetch_max_chars |> should.equal(32_000)
  cfg.web_fetch_cache_ttl_ms |> should.equal(600_000)

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_WEB_FETCH_MAX_RAW_BYTES", "524288"),
    #("NEXUS_WEB_FETCH_MAX_DECOMPRESSED_BYTES", "4194304"),
    #("NEXUS_WEB_FETCH_DEFAULT_CHARS", "8000"),
    #("NEXUS_WEB_FETCH_MAX_CHARS", "16000"),
    #("NEXUS_WEB_FETCH_CACHE_TTL_MS", "0"),
  ])
  let assert Ok(custom) = config.load()
  custom.web_fetch_max_raw_bytes |> should.equal(524_288)
  custom.web_fetch_max_decompressed_bytes |> should.equal(4_194_304)
  custom.web_fetch_default_chars |> should.equal(8000)
  custom.web_fetch_max_chars |> should.equal(16_000)
  custom.web_fetch_cache_ttl_ms |> should.equal(0)
}

pub fn web_fetch_rejects_invalid_bounds_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_WEB_FETCH_MAX_RAW_BYTES", "0"),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(error.message, "NEXUS_WEB_FETCH_MAX_RAW_BYTES"))

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_WEB_FETCH_DEFAULT_CHARS", "0"),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(error.message, "NEXUS_WEB_FETCH_DEFAULT_CHARS"))

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_WEB_FETCH_MAX_DECOMPRESSED_BYTES", "0"),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(
    error.message,
    "NEXUS_WEB_FETCH_MAX_DECOMPRESSED_BYTES",
  ))

  // max_chars must be >= default_chars (including when only DEFAULT_CHARS is
  // raised above the 32_000 default MAX_CHARS).
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_WEB_FETCH_DEFAULT_CHARS", "20000"),
    #("NEXUS_WEB_FETCH_MAX_CHARS", "10000"),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(error.message, "NEXUS_WEB_FETCH_MAX_CHARS"))
  should.be_true(string.contains(error.message, "NEXUS_WEB_FETCH_DEFAULT_CHARS"))

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_WEB_FETCH_DEFAULT_CHARS", "40000"),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(
    error.message,
    "NEXUS_WEB_FETCH_MAX_CHARS (32000)",
  ))
  should.be_true(string.contains(
    error.message,
    "NEXUS_WEB_FETCH_DEFAULT_CHARS (40000)",
  ))

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_WEB_FETCH_CACHE_TTL_MS", "-1"),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(error.message, "NEXUS_WEB_FETCH_CACHE_TTL_MS"))
}

// ---------------------------------------------------------------------------
// Workspace sandbox & cap knobs (workspace-sandbox plan Phase 2)
// ---------------------------------------------------------------------------

pub fn workspace_sandbox_defaults_and_overrides_test() {
  set_all([#("NEXUS_ENCRYPTION_KEY", key_b64)])
  let assert Ok(cfg) = config.load()
  cfg.workspace_sandbox |> should.equal(config.SandboxNone)
  cfg.workspace_sandbox_bin |> should.equal(None)
  cfg.workspace_toolchain |> should.equal(None)
  cfg.workspace_state_dir |> should.equal(None)
  cfg.workspace_max_memory_mb |> should.equal(1024)
  cfg.workspace_max_pids |> should.equal(64)

  // bwrap with explicit bin, toolchain, state dir, and custom caps.
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_WORKSPACE_ROOT", "/var/lib/nexus/workspaces/"),
    #("NEXUS_WORKSPACE_SANDBOX", "BWRAP"),
    #("NEXUS_WORKSPACE_SANDBOX_BIN", "/nix/store/abc-bwrap/bin/bwrap"),
    #("NEXUS_WORKSPACE_TOOLCHAIN", "/nix/store/def-ws-tools/"),
    #("NEXUS_WORKSPACE_STATE_DIR", "/var/lib/nexus/state/"),
    #("NEXUS_WORKSPACE_MAX_MEMORY_MB", "512"),
    #("NEXUS_WORKSPACE_MAX_PIDS", "32"),
  ])
  let assert Ok(bwrap) = config.load()
  bwrap.workspace_root |> should.equal(Some("/var/lib/nexus/workspaces"))
  bwrap.workspace_sandbox |> should.equal(config.SandboxBwrap)
  bwrap.workspace_sandbox_bin
  |> should.equal(Some("/nix/store/abc-bwrap/bin/bwrap"))
  bwrap.workspace_toolchain |> should.equal(Some("/nix/store/def-ws-tools"))
  bwrap.workspace_state_dir |> should.equal(Some("/var/lib/nexus/state"))
  bwrap.workspace_max_memory_mb |> should.equal(512)
  bwrap.workspace_max_pids |> should.equal(32)

  // nono with a non-overlapping state dir (including sibling-prefix paths).
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_WORKSPACE_ROOT", "/var/lib/nexus/ws"),
    #("NEXUS_WORKSPACE_SANDBOX", "nono"),
    #("NEXUS_WORKSPACE_STATE_DIR", "/var/lib/nexus/ws-state"),
  ])
  let assert Ok(nono) = config.load()
  nono.workspace_sandbox |> should.equal(config.SandboxNono)
  nono.workspace_state_dir |> should.equal(Some("/var/lib/nexus/ws-state"))
}

pub fn workspace_sandbox_rejects_invalid_values_test() {
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_WORKSPACE_SANDBOX", "docker"),
  ])
  let assert Error(error) = config.load()
  error.message
  |> should.equal(
    "environment variable NEXUS_WORKSPACE_SANDBOX must be one of: none, bwrap, nono: docker",
  )

  // Phase 0 embedding contract: nono requires a state dir outside grants.
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_WORKSPACE_SANDBOX", "nono"),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(error.message, "NEXUS_WORKSPACE_STATE_DIR"))
  should.be_true(string.contains(error.message, "nono"))

  // Inert sandbox-only knobs fail loudly when NEXUS_WORKSPACE_SANDBOX is
  // unset or explicitly `none` (prevents silent unsandboxed execution).
  list.each(
    [
      #("NEXUS_WORKSPACE_SANDBOX_BIN", "/usr/bin/bwrap"),
      #("NEXUS_WORKSPACE_TOOLCHAIN", "/nix/store/def-ws-tools"),
      #("NEXUS_WORKSPACE_STATE_DIR", "/var/lib/nexus/state"),
    ],
    fn(pair) {
      set_all([
        #("NEXUS_ENCRYPTION_KEY", key_b64),
        pair,
      ])
      let assert Error(error) = config.load()
      should.be_true(string.contains(error.message, pair.0))
      should.be_true(string.contains(error.message, "NEXUS_WORKSPACE_SANDBOX"))

      set_all([
        #("NEXUS_ENCRYPTION_KEY", key_b64),
        #("NEXUS_WORKSPACE_SANDBOX", "none"),
        pair,
      ])
      let assert Error(error) = config.load()
      should.be_true(string.contains(error.message, pair.0))
      should.be_true(string.contains(error.message, "NEXUS_WORKSPACE_SANDBOX"))
    },
  )

  // State dir must not overlap workspace root (equal, child, or parent).
  list.each(
    [
      #("/var/lib/nexus/ws", "/var/lib/nexus/ws"),
      #("/var/lib/nexus/ws", "/var/lib/nexus/ws/state"),
      #("/var/lib/nexus/ws/sub", "/var/lib/nexus/ws"),
    ],
    fn(pair) {
      set_all([
        #("NEXUS_ENCRYPTION_KEY", key_b64),
        #("NEXUS_WORKSPACE_SANDBOX", "nono"),
        #("NEXUS_WORKSPACE_ROOT", pair.0),
        #("NEXUS_WORKSPACE_STATE_DIR", pair.1),
      ])
      let assert Error(error) = config.load()
      should.be_true(string.contains(error.message, "must not overlap"))
    },
  )

  // Path hygiene applies to sandbox bin, toolchain, and state dir (run with
  // NEXUS_WORKSPACE_SANDBOX=bwrap so the inert-knob check cannot mask it).
  list.each(
    [
      #("NEXUS_WORKSPACE_SANDBOX_BIN", "bwrap", "must be an absolute path"),
      #("NEXUS_WORKSPACE_SANDBOX_BIN", "/", "cannot be '/'"),
      #("NEXUS_WORKSPACE_TOOLCHAIN", "tools", "must be an absolute path"),
      #(
        "NEXUS_WORKSPACE_TOOLCHAIN",
        "/nix/store/../etc",
        "must not contain '..'",
      ),
      #("NEXUS_WORKSPACE_STATE_DIR", "state", "must be an absolute path"),
      #("NEXUS_WORKSPACE_STATE_DIR", "/var/../etc", "must not contain '..'"),
    ],
    fn(case_) {
      set_all([
        #("NEXUS_ENCRYPTION_KEY", key_b64),
        #("NEXUS_WORKSPACE_SANDBOX", "bwrap"),
        #(case_.0, case_.1),
      ])
      let assert Error(error) = config.load()
      should.be_true(string.contains(error.message, case_.0))
      should.be_true(string.contains(error.message, case_.2))
    },
  )

  // Cap floors reject unusable memory / PID limits.
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_WORKSPACE_MAX_MEMORY_MB", "15"),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(error.message, "NEXUS_WORKSPACE_MAX_MEMORY_MB"))

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_WORKSPACE_MAX_PIDS", "3"),
  ])
  let assert Error(error) = config.load()
  should.be_true(string.contains(error.message, "NEXUS_WORKSPACE_MAX_PIDS"))
}

// Boot's config-error hint must match the error it accompanies. It is
// derived from the message (config.hint) because the old hardcoded hint
// named NEXUS_ENCRYPTION_KEY on every failure — confusing next to a
// workspace-sandbox error that had nothing to do with the master key.
pub fn hint_matches_the_error_test() {
  // The hint is a pure mapping from the error's tag — never re-derived
  // from the message text, which is free-form and echoes operator
  // values (a path containing "NEXUS_ENCRYPTION_KEY" once misclassified
  // under the substring matcher this replaced).
  should.equal(
    config.hint(config.ConfigError("anything", config.KeyHint)),
    "required: NEXUS_ENCRYPTION_KEY (base64 of 32 bytes); see docs/configuration.md",
  )
  should.be_true(string.contains(
    config.hint(config.ConfigError("anything", config.WorkspaceSandboxHint)),
    "NEXUS_WORKSPACE_SANDBOX",
  ))
  should.be_false(string.contains(
    config.hint(config.ConfigError("anything", config.WorkspaceSandboxHint)),
    "NEXUS_ENCRYPTION_KEY",
  ))
  should.equal(
    config.hint(config.ConfigError("anything", config.GenericHint)),
    "see docs/configuration.md",
  )

  // The tags are attached at construction, end to end: the nono rule
  // and the overlap rule (whose message echoes operator paths) both
  // carry the sandbox tag, and any other parse failure stays generic.
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_WORKSPACE_SANDBOX", "nono"),
  ])
  let assert Error(error) = config.load()
  should.equal(error.hint, config.WorkspaceSandboxHint)

  // The overlap error echoes the operator's root path — which contains
  // a var name — and must still classify as a sandbox error, not a key
  // error.
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_WORKSPACE_ROOT", "/srv/ws"),
    #("NEXUS_WORKSPACE_SANDBOX", "nono"),
    #("NEXUS_WORKSPACE_STATE_DIR", "/srv/ws/NEXUS_ENCRYPTION_KEY-state"),
  ])
  let assert Error(overlap) = config.load()
  should.equal(overlap.hint, config.WorkspaceSandboxHint)
  should.be_true(string.contains(overlap.message, "NEXUS_ENCRYPTION_KEY"))

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_LOG_LEVEL", "loud"),
  ])
  let assert Error(generic) = config.load()
  should.equal(generic.hint, config.GenericHint)
}

// ---------------------------------------------------------------------------
// Context monitoring (Phase 1): NEXUS_DEFAULT_CONTEXT_WINDOW
// ---------------------------------------------------------------------------

pub fn default_context_window_unset_blank_valid_and_rejected_test() {
  set_all([#("NEXUS_ENCRYPTION_KEY", key_b64)])
  let assert Ok(unset) = config.load()
  unset.default_context_window |> should.equal(None)

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_DEFAULT_CONTEXT_WINDOW", "   "),
  ])
  let assert Ok(blank) = config.load()
  blank.default_context_window |> should.equal(None)

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_DEFAULT_CONTEXT_WINDOW", "65536"),
  ])
  let assert Ok(valid) = config.load()
  valid.default_context_window |> should.equal(Some(65_536))

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_DEFAULT_CONTEXT_WINDOW", "4095"),
  ])
  let assert Error(low) = config.load()
  should.be_true(string.contains(low.message, "NEXUS_DEFAULT_CONTEXT_WINDOW"))
  should.be_true(string.contains(low.message, ">= 4096"))

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_DEFAULT_CONTEXT_WINDOW", "2147483648"),
  ])
  let assert Error(high) = config.load()
  should.be_true(string.contains(high.message, "NEXUS_DEFAULT_CONTEXT_WINDOW"))
  should.be_true(string.contains(high.message, "<= 2147483647"))

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_DEFAULT_CONTEXT_WINDOW", "128k"),
  ])
  let assert Error(bad) = config.load()
  should.be_true(string.contains(bad.message, "NEXUS_DEFAULT_CONTEXT_WINDOW"))

  // Existing optional_min_int knobs still fail boot on blank strings.
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_ENV_TIMEOUT_MS", ""),
  ])
  let assert Error(blank_existing) = config.load()
  should.be_true(string.contains(blank_existing.message, "NEXUS_ENV_TIMEOUT_MS"))
}

// ---------------------------------------------------------------------------
// Context compaction (Phase 2): KEEP_TAIL_PCT & MAX_TOKENS
// ---------------------------------------------------------------------------

pub fn compaction_knobs_defaults_overrides_and_bounds_test() {
  set_all([#("NEXUS_ENCRYPTION_KEY", key_b64)])
  let assert Ok(defaults) = config.load()
  defaults.compaction_keep_tail_pct |> should.equal(20)
  defaults.compaction_max_tokens |> should.equal(4096)

  // Blank falls back to default cleanly.
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_COMPACTION_KEEP_TAIL_PCT", "  "),
    #("NEXUS_COMPACTION_MAX_TOKENS", ""),
  ])
  let assert Ok(blank) = config.load()
  blank.compaction_keep_tail_pct |> should.equal(20)
  blank.compaction_max_tokens |> should.equal(4096)

  // Valid boundary overrides.
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_COMPACTION_KEEP_TAIL_PCT", "0"),
    #("NEXUS_COMPACTION_MAX_TOKENS", "512"),
  ])
  let assert Ok(lo) = config.load()
  lo.compaction_keep_tail_pct |> should.equal(0)
  lo.compaction_max_tokens |> should.equal(512)

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_COMPACTION_KEEP_TAIL_PCT", "40"),
    #("NEXUS_COMPACTION_MAX_TOKENS", "8192"),
  ])
  let assert Ok(hi) = config.load()
  hi.compaction_keep_tail_pct |> should.equal(40)
  hi.compaction_max_tokens |> should.equal(8192)

  // Out-of-range values fail boot loudly.
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_COMPACTION_KEEP_TAIL_PCT", "41"),
  ])
  let assert Error(pct_high) = config.load()
  should.be_true(string.contains(
    pct_high.message,
    "NEXUS_COMPACTION_KEEP_TAIL_PCT",
  ))

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_COMPACTION_KEEP_TAIL_PCT", "-1"),
  ])
  should.be_error(config.load())

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_COMPACTION_KEEP_TAIL_PCT", "abc"),
  ])
  let assert Error(pct_bad) = config.load()
  should.be_true(string.contains(
    pct_bad.message,
    "NEXUS_COMPACTION_KEEP_TAIL_PCT",
  ))
  should.be_true(string.contains(pct_bad.message, "is not an integer"))

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_COMPACTION_MAX_TOKENS", "511"),
  ])
  let assert Error(max_low) = config.load()
  should.be_true(string.contains(max_low.message, "NEXUS_COMPACTION_MAX_TOKENS"))

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_COMPACTION_MAX_TOKENS", "2147483648"),
  ])
  let assert Error(max_high) = config.load()
  should.be_true(string.contains(
    max_high.message,
    "NEXUS_COMPACTION_MAX_TOKENS",
  ))
  should.be_true(string.contains(max_high.message, "<= 2147483647"))

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_COMPACTION_MAX_TOKENS", "4k"),
  ])
  let assert Error(max_bad) = config.load()
  should.be_true(string.contains(max_bad.message, "is not an integer"))
}

// ---------------------------------------------------------------------------
// Context compaction Phase 3: auto-compaction knobs
// ---------------------------------------------------------------------------

pub fn compaction_auto_knobs_defaults_overrides_and_bounds_test() {
  set_all([#("NEXUS_ENCRYPTION_KEY", key_b64)])
  let assert Ok(defaults) = config.load()
  defaults.compaction_enabled |> should.be_true
  defaults.compaction_threshold_pct |> should.equal(80)
  defaults.compaction_delay_ms |> should.equal(1500)

  // Valid overrides (threshold floor 50, ceiling 95; delay 0 is legal —
  // compaction fires immediately post-turn).
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_COMPACTION_ENABLED", "false"),
    #("NEXUS_COMPACTION_THRESHOLD_PCT", "95"),
    #("NEXUS_COMPACTION_DELAY_MS", "0"),
  ])
  let assert Ok(off) = config.load()
  off.compaction_enabled |> should.be_false
  off.compaction_threshold_pct |> should.equal(95)
  off.compaction_delay_ms |> should.equal(0)

  // Out-of-range threshold fails boot loudly (auto-compaction would
  // otherwise never fire or fire on every turn).
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_COMPACTION_THRESHOLD_PCT", "49"),
  ])
  let assert Error(pct_low) = config.load()
  should.be_true(string.contains(
    pct_low.message,
    "NEXUS_COMPACTION_THRESHOLD_PCT",
  ))

  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_COMPACTION_THRESHOLD_PCT", "96"),
  ])
  should.be_error(config.load())

  // Floor 50 is inclusive; a blank ENABLED disables (does not default to
  // true) — both documented behaviors, pinned.
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_COMPACTION_THRESHOLD_PCT", "50"),
    #("NEXUS_COMPACTION_ENABLED", ""),
  ])
  let assert Ok(floor_blank) = config.load()
  floor_blank.compaction_threshold_pct |> should.equal(50)
  floor_blank.compaction_enabled |> should.be_false

  // Negative delay refuses.
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_COMPACTION_DELAY_MS", "-1"),
  ])
  should.be_error(config.load())
}

pub fn compaction_auto_knobs_reject_garbage_literals_test() {
  // A non-boolean literal must fail boot loudly — never silently fall back
  // to the default (enabled/disabled contrary to operator intent).
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_COMPACTION_ENABLED", "flase"),
  ])
  let assert Error(bool_bad) = config.load()
  should.be_true(string.contains(bool_bad.message, "NEXUS_COMPACTION_ENABLED"))

  // A non-integer delay refuses, matching the other knob tests.
  set_all([
    #("NEXUS_ENCRYPTION_KEY", key_b64),
    #("NEXUS_COMPACTION_DELAY_MS", "1s"),
  ])
  should.be_error(config.load())
}
