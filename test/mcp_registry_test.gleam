//// Offline `mcp_registry` tests — Phase 4 of docs/plans/completed/plugin-config.md.
////
//// Covers:
//// - Boot hydration: empty store, disabled rows (never decrypted at boot),
////   enabled rows with injected fake transport (Running + tools + ForeignServer),
////   corrupted ciphertext / failed probe degrading to Errored without bricking boot.
//// - Validation: invalid names, collision with compiled-in plugins ("example",
////   "searxng"), duplicate names, empty command, NUL bytes, '=' in env keys,
////   low timeout_ms.
//// - Encrypted env lifecycle: AES-256-GCM at rest (AAD = "mcp_server:" <> name),
////   masked metadata (`configured_env_keys` only, never values), partial update
////   (keep existing / overwrite / clear), clearing all env sets `env_encrypted = None`.
//// - Live actor lifecycle & `on_change` notifications (add, edit, disable,
////   re-enable, delete) + `thread_registry.refresh_mcp` live toolset refresh
////   and hydration filtering of disabled MCP servers.
//// - Stdio child-environment allowlist (#126): `DATABASE_URL` and
////   `NEXUS_ENCRYPTION_KEY` never leak to spawned stdio MCP children while
////   configured DB env pairs do reach the child.

import envoy
import gleam/bit_array
import gleam/dict
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/otp/factory_supervisor
import gleam/string
import gleeunit/should
import nexus/bot
import nexus/config.{type Config}
import nexus/llm/openai
import nexus/store
import nexus/support/crypto
import nexus/thread/thread_registry
import nexus/tools
import nexus/tools/mcp
import nexus/tools/mcp_adapter
import nexus/tools/mcp_registry
import store_mock

const test_key_b64 = "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY="

const test_key_raw = "0123456789abcdef0123456789abcdef"

fn key_bits() -> BitArray {
  bit_array.from_string(test_key_raw)
}

fn test_config() -> Config {
  let assert Ok(cfg) =
    config.from_env(fn(name) {
      case name {
        "NEXUS_ENCRYPTION_KEY" -> Ok(test_key_b64)
        _ -> Error(Nil)
      }
    })
  cfg
}

/// Build an injected `factory_supervisor` starter that spawns a fake MCP
/// adapter actor with an auto-responding transport. Every `initialize` frame
/// receives a valid result, and every `tools/list` frame receives `tools_json`.
/// Also sends `#(arg.server.name, arg.server.env)` to `seen_envs` so tests can
/// assert the exact decrypted env passed to the spawned adapter.
fn fake_starter(
  tools_json: String,
  seen_envs: process.Subject(#(String, List(#(String, String)))),
) -> fn(mcp_registry.ChildArgument) ->
  actor.StartResult(process.Subject(mcp_adapter.Msg)) {
  fn(arg: mcp_registry.ChildArgument) {
    let env = case arg.server.transport {
      mcp.Stdio(env:, ..) -> env
      mcp.Http(headers:, ..) -> headers
    }
    process.send(seen_envs, #(arg.server.name, env))
    // Spawn the responder FIRST so IT owns `to_server` (Gleam's subject-owner
    // rule: only the process that creates a Subject may receive on it).
    let ready = process.new_subject()
    let _ =
      process.spawn_unlinked(fn() {
        let to_server = process.new_subject()
        let events_box = process.new_subject()
        process.send(ready, #(to_server, events_box))
        case process.receive(events_box, 2000) {
          Ok(events) -> fake_server_loop(to_server, events, tools_json)
          Error(Nil) -> Nil
        }
      })
    let assert Ok(#(to_server, events_box)) = process.receive(ready, 2000)
    let probe = process.new_subject()
    let transport =
      mcp.Transport(
        send_line: fn(line) {
          process.send(to_server, line)
          Ok(Nil)
        },
        arm: fn(events, selector, wrap) {
          process.select_map(selector, events, wrap)
        },
        close: fn() { Nil },
      )
    let started =
      mcp_adapter.start_probing(
        server: arg.server,
        name: arg.name,
        deadline_ms: arg.deadline_ms,
        transport: transport,
        probe: probe,
      )
    case started {
      Error(err) -> Error(err)
      Ok(ok_started) -> {
        let assert Ok(events) = process.receive(probe, 2000)
        process.send(events_box, events)
        Ok(ok_started)
      }
    }
  }
}

fn fake_server_loop(
  to_server: process.Subject(String),
  events: process.Subject(mcp.TransportEvent),
  tools_json: String,
) -> Nil {
  case process.receive(to_server, 5000) {
    Error(Nil) -> Nil
    Ok(line) -> {
      case string.contains(line, "\"method\":\"initialize\"") {
        True -> {
          let reply =
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"serverInfo\":{\"name\":\"fake\",\"version\":\"1.0\"}}}\n"
          process.send(events, mcp.Chunk(bit_array.from_string(reply)))
          fake_server_loop(to_server, events, tools_json)
        }
        False ->
          case string.contains(line, "\"method\":\"tools/list\"") {
            True -> {
              let id = extract_id(line)
              let reply =
                "{\"jsonrpc\":\"2.0\",\"id\":"
                <> id
                <> ",\"result\":{\"tools\":"
                <> tools_json
                <> "}}\n"
              process.send(events, mcp.Chunk(bit_array.from_string(reply)))
              fake_server_loop(to_server, events, tools_json)
            }
            False -> fake_server_loop(to_server, events, tools_json)
          }
      }
    }
  }
}

fn extract_id(line: String) -> String {
  case string.split_once(line, "\"id\":") {
    Error(Nil) -> "2"
    Ok(#(_, rest)) ->
      case string.split_once(rest, ",") {
        Ok(#(id, _)) -> id
        Error(Nil) -> "2"
      }
  }
}

/// Starter that immediately degrades (child exits on start) for probe-failure tests.
fn failing_starter() -> fn(mcp_registry.ChildArgument) ->
  actor.StartResult(process.Subject(mcp_adapter.Msg)) {
  fn(arg: mcp_registry.ChildArgument) {
    let probe = process.new_subject()
    let transport =
      mcp.Transport(
        send_line: fn(_) { Error("spawn failed: nonexistent") },
        arm: fn(events, selector, wrap) {
          process.select_map(selector, events, wrap)
        },
        close: fn() { Nil },
      )
    let started =
      mcp_adapter.start_probing(
        server: arg.server,
        name: arg.name,
        deadline_ms: arg.deadline_ms,
        transport: transport,
        probe: probe,
      )
    let _ = process.receive(probe, 2000)
    started
  }
}

fn start_registry(
  seam: store.Store,
  starter: fn(mcp_registry.ChildArgument) ->
    actor.StartResult(process.Subject(mcp_adapter.Msg)),
  changes: process.Subject(dict.Dict(String, tools.ForeignServer)),
) -> process.Subject(mcp_registry.Msg) {
  let factory_name = process.new_name("mcp_reg_test_factory")
  let assert Ok(_) =
    factory_supervisor.start(mcp_registry.factory_builder_with_starter(
      factory_name,
      starter,
    ))
  let reg_name = process.new_name("mcp_reg_test")
  let assert Ok(started) =
    mcp_registry.start_with_probe_timeout(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      seam,
      reg_name,
      1000,
      fn(foreign) { process.send(changes, foreign) },
    )
  started.data
}

pub fn boot_empty_and_disabled_row_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let seen = process.new_subject()
  let changes = process.new_subject()

  // Seed a disabled row with corrupted ciphertext: disabled rows are NOT
  // decrypted at boot, so boot succeeds cleanly and status is Disabled.
  let assert Ok(Nil) =
    seam.upsert_mcp_server(store.StoredMcpServer(
      name: "disabled_srv",
      enabled: False,
      transport: "stdio",
      command: Some("./disabled"),
      args_json: "[\"--flag\"]",
      env_encrypted: Some(<<1, 2, 3>>),
      url: None,
      headers_encrypted: None,
      timeout_ms: None,
      key_version: 1,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    ))

  let reg = start_registry(seam, fake_starter("[]", seen), changes)
  let assert [info] = mcp_registry.list_servers(reg)
  info.name |> should.equal("disabled_srv")
  info.enabled |> should.equal(False)
  info.status |> should.equal(mcp_registry.Disabled)
  info.args |> should.equal(["--flag"])
  // Undecryptable envelope degrades cleanly to [] on masked read.
  info.configured_env_keys |> should.equal([])
  // No actor was spawned and foreign_servers is empty.
  process.receive(seen, 100) |> should.equal(Error(Nil))
  mcp_registry.foreign_servers(reg) |> should.equal(dict.new())
}

pub fn boot_enabled_row_starts_and_probes_tools_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let seen = process.new_subject()
  let changes = process.new_subject()

  let assert Ok(env_ct) =
    crypto.encrypt(
      key_bits(),
      "mcp_server:github",
      "{\"TOKEN\":\"ghp_secret\"}",
    )
  let assert Ok(Nil) =
    seam.upsert_mcp_server(store.StoredMcpServer(
      name: "github",
      enabled: True,
      transport: "stdio",
      command: Some("npx"),
      args_json: "[\"-y\",\"server-github\"]",
      env_encrypted: Some(env_ct),
      url: None,
      headers_encrypted: None,
      timeout_ms: Some(15_000),
      key_version: 1,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    ))

  let tools_json =
    "[{\"name\":\"get_issue\",\"description\":\"Fetch an issue\",\"inputSchema\":{\"type\":\"object\"}}]"
  let reg = start_registry(seam, fake_starter(tools_json, seen), changes)

  let assert Ok(#("github", [#("TOKEN", "ghp_secret")])) =
    process.receive(seen, 2000)

  let assert [info] = mcp_registry.list_servers(reg)
  info.name |> should.equal("github")
  info.enabled |> should.equal(True)
  info.status |> should.equal(mcp_registry.Running)
  info.configured_env_keys |> should.equal(["TOKEN"])
  list.map(info.tools, fn(t) { t.name }) |> should.equal(["get_issue"])

  let foreign = mcp_registry.foreign_servers(reg)
  dict.has_key(foreign, "github") |> should.be_true
  let assert Ok(mount) = dict.get(foreign, "github")
  mount.timeout_ms |> should.equal(15_000)
}

pub fn boot_corrupted_enabled_row_degrades_to_errored_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let seen = process.new_subject()
  let changes = process.new_subject()

  let assert Ok(Nil) =
    seam.upsert_mcp_server(store.StoredMcpServer(
      name: "broken",
      enabled: True,
      transport: "stdio",
      command: Some("./broken"),
      args_json: "[]",
      env_encrypted: Some(<<9, 9, 9>>),
      url: None,
      headers_encrypted: None,
      timeout_ms: None,
      key_version: 1,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    ))

  let reg = start_registry(seam, fake_starter("[]", seen), changes)
  let assert [info] = mcp_registry.list_servers(reg)
  info.name |> should.equal("broken")
  case info.status {
    mcp_registry.Errored(_) -> Nil
    other -> panic as { "expected Errored, got: " <> string.inspect(other) }
  }
  mcp_registry.foreign_servers(reg) |> should.equal(dict.new())
}

pub fn boot_probe_failure_degrades_to_errored_but_stays_mounted_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let changes = process.new_subject()

  let assert Ok(Nil) =
    seam.upsert_mcp_server(store.StoredMcpServer(
      name: "flaky",
      enabled: True,
      transport: "stdio",
      command: Some("./missing"),
      args_json: "[]",
      env_encrypted: None,
      url: None,
      headers_encrypted: None,
      timeout_ms: None,
      key_version: 1,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    ))

  let reg = start_registry(seam, failing_starter(), changes)
  let assert [info] = mcp_registry.list_servers(reg)
  case info.status {
    mcp_registry.Errored(reason) ->
      should.be_true(string.contains(reason, "spawn failed"))
    other -> panic as { "expected Errored, got: " <> string.inspect(other) }
  }
  // Mounted in foreign_servers so frozen threads still hydrate without contacting server.
  dict.has_key(mcp_registry.foreign_servers(reg), "flaky") |> should.be_true
}

pub fn validation_and_plugin_name_collision_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let seen = process.new_subject()
  let changes = process.new_subject()
  let reg = start_registry(seam, fake_starter("[]", seen), changes)

  // Collision with compiled-in plugins ("example", "searxng") refused loudly.
  let assert Error(mcp_registry.ValidationError(r1)) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "example",
        enabled: True,
        command: "./x",
        args: [],
        env: dict.new(),
        timeout_ms: None,
      ),
    )
  should.be_true(string.contains(r1, "compiled-in plugin"))

  let assert Error(mcp_registry.ValidationError(r2)) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "searxng",
        enabled: False,
        command: "./x",
        args: [],
        env: dict.new(),
        timeout_ms: None,
      ),
    )
  should.be_true(string.contains(r2, "compiled-in plugin"))

  // Bad name with "__" refused.
  let assert Error(mcp_registry.ValidationError(_)) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "bad__name",
        enabled: True,
        command: "./x",
        args: [],
        env: dict.new(),
        timeout_ms: None,
      ),
    )

  // Empty command refused.
  let assert Error(mcp_registry.ValidationError(_)) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "ok_srv",
        enabled: True,
        command: "   ",
        args: [],
        env: dict.new(),
        timeout_ms: None,
      ),
    )

  // Env key with '=' refused.
  let assert Error(mcp_registry.ValidationError(r_eq)) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "ok_srv",
        enabled: True,
        command: "./x",
        args: [],
        env: dict.from_list([#("A=B", "1")]),
        timeout_ms: None,
      ),
    )
  should.be_true(string.contains(r_eq, "'='"))

  // Low timeout_ms refused.
  let assert Error(mcp_registry.ValidationError(r_to)) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "ok_srv",
        enabled: True,
        command: "./x",
        args: [],
        env: dict.new(),
        timeout_ms: Some(10),
      ),
    )
  should.be_true(string.contains(r_to, "timeout_ms"))

  // NUL bytes in command/args/env refused.
  let assert Error(mcp_registry.ValidationError(_)) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "ok_srv",
        enabled: True,
        command: "x\u{0000}y",
        args: [],
        env: dict.new(),
        timeout_ms: None,
      ),
    )
}

pub fn crud_encrypted_env_merge_clear_and_lifecycle_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let seen = process.new_subject()
  let changes = process.new_subject()
  let tools_json =
    "[{\"name\":\"ping\",\"description\":\"Ping\",\"inputSchema\":{\"type\":\"object\"}}]"
  let reg = start_registry(seam, fake_starter(tools_json, seen), changes)

  // 1. Add enabled server with two encrypted env vars.
  let assert Ok(added) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "linear",
        enabled: True,
        command: "npx",
        args: ["-y", "linear-mcp"],
        env: dict.from_list([#("API_KEY", "secret-1"), #("ORG", "acme")]),
        timeout_ms: None,
      ),
    )
  added.status |> should.equal(mcp_registry.Running)
  added.configured_env_keys |> should.equal(["API_KEY", "ORG"])
  list.map(added.tools, fn(t) { t.name }) |> should.equal(["ping"])

  // Duplicate add refused.
  let assert Error(mcp_registry.AlreadyExists) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "linear",
        enabled: False,
        command: "npx",
        args: [],
        env: dict.new(),
        timeout_ms: None,
      ),
    )

  // Verify ciphertext at rest in store_mock.
  let assert [row1] = store_mock.mcp_servers(mock)
  let assert Some(ct1) = row1.env_encrypted
  let assert Ok(pt1) = crypto.decrypt(key_bits(), "mcp_server:linear", ct1)
  should.be_true(string.contains(pt1, "\"API_KEY\":\"secret-1\""))
  should.be_true(string.contains(pt1, "\"ORG\":\"acme\""))

  // Verify adapter got decrypted env and on_change fired.
  let assert Ok(#("linear", env1)) = process.receive(seen, 2000)
  env1 |> should.equal([#("API_KEY", "secret-1"), #("ORG", "acme")])
  let assert Ok(foreign1) = process.receive(changes, 2000)
  dict.has_key(foreign1, "linear") |> should.be_true

  // 2. Partial update: keep API_KEY, clear ORG, add EXTRA.
  let assert Ok(updated) =
    mcp_registry.update_server(
      reg,
      "linear",
      mcp_registry.UpdateParams(
        enabled: True,
        command: "npx",
        args: ["-y", "linear-mcp", "--v2"],
        env_updates: dict.from_list([#("EXTRA", "v2")]),
        clear_env: ["ORG"],
        timeout_ms: Some(20_000),
      ),
    )
  updated.configured_env_keys |> should.equal(["API_KEY", "EXTRA"])
  updated.timeout_ms |> should.equal(Some(20_000))
  let assert Ok(#("linear", env2)) = process.receive(seen, 2000)
  env2 |> should.equal([#("API_KEY", "secret-1"), #("EXTRA", "v2")])
  let assert Ok(foreign2) = process.receive(changes, 2000)
  let assert Ok(m2) = dict.get(foreign2, "linear")
  m2.timeout_ms |> should.equal(20_000)

  // 3. Clear all remaining env vars -> env_encrypted becomes None.
  let assert Ok(cleared) =
    mcp_registry.update_server(
      reg,
      "linear",
      mcp_registry.UpdateParams(
        enabled: True,
        command: "npx",
        args: [],
        env_updates: dict.new(),
        clear_env: ["API_KEY", "EXTRA"],
        timeout_ms: None,
      ),
    )
  cleared.configured_env_keys |> should.equal([])
  let assert [row3] = store_mock.mcp_servers(mock)
  row3.env_encrypted |> should.equal(None)
  let assert Ok(#("linear", [])) = process.receive(seen, 2000)
  let assert Ok(_) = process.receive(changes, 2000)

  // 4. Disable stops actor and removes from foreign_servers.
  let assert Ok(disabled) = mcp_registry.set_enabled(reg, "linear", False)
  disabled.enabled |> should.equal(False)
  disabled.status |> should.equal(mcp_registry.Disabled)
  disabled.tools |> should.equal([])
  let assert Ok(foreign_off) = process.receive(changes, 2000)
  dict.has_key(foreign_off, "linear") |> should.be_false

  // 5. Re-enable restarts actor and re-mounts.
  let assert Ok(reenabled) = mcp_registry.set_enabled(reg, "linear", True)
  reenabled.status |> should.equal(mcp_registry.Running)
  let assert Ok(#("linear", [])) = process.receive(seen, 2000)
  let assert Ok(foreign_on) = process.receive(changes, 2000)
  dict.has_key(foreign_on, "linear") |> should.be_true

  // 6. Delete removes row, stops actor, and removes from foreign_servers.
  let assert Ok(Nil) = mcp_registry.delete_server(reg, "linear")
  mcp_registry.list_servers(reg) |> should.equal([])
  store_mock.mcp_servers(mock) |> should.equal([])
  let assert Ok(foreign_del) = process.receive(changes, 2000)
  dict.has_key(foreign_del, "linear") |> should.be_false
}

pub fn thread_hydration_filters_disabled_mcp_server_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)

  let seen = process.new_subject()
  let changes = process.new_subject()
  let tools_json =
    "[{\"name\":\"get_issue\",\"description\":\"Fetch\",\"inputSchema\":{\"type\":\"object\"}}]"
  let reg = start_registry(seam, fake_starter(tools_json, seen), changes)

  let assert Ok(_) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "gh",
        enabled: True,
        command: "./gh",
        args: [],
        env: dict.new(),
        timeout_ms: None,
      ),
    )
  let foreign = mcp_registry.foreign_servers(reg)

  let factory_name = process.new_name("mcp_hydr_factory")
  let assert Ok(_) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(started) =
    thread_registry.start(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("mcp_hydr_reg"),
      seam,
      fn(id) {
        case id == store_mock.fixture_provider_id {
          True ->
            Ok(openai.Endpoint(
              base_url: "http://fixture.invalid/v1",
              api_key: Some("sk-fixture"),
              sse_first_response_timeout_ms: 1000,
              stream_idle_timeout_ms: 1000,
            ))
          False -> Error(thread_registry.ProviderUnknown)
        }
      },
      process.new_name("mcp_hydr_bots"),
      dict.new(),
      foreign,
      None,
    )

  // Create thread pinning the MCP tool + a builtin tool.
  let assert Ok(summary) =
    thread_registry.create(
      started.data,
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        toolset: Some(["http_fetch"]),
        mcp_servers: ["gh"],
        bot_id: "b-fixture",
        parent_thread_id: None,
        title: "",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
      ),
    )

  // Disable MCP server and notify thread_registry.
  let assert Ok(_) = mcp_registry.set_enabled(reg, "gh", False)
  thread_registry.refresh_mcp(started.data, mcp_registry.foreign_servers(reg))

  // A fresh thread_registry over the same store with empty foreign map still
  // hydrates the thread cleanly (filtering out the disabled MCP tool).
  let factory_name2 = process.new_name("mcp_hydr_factory2")
  let assert Ok(_) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name2))
  let assert Ok(started2) =
    thread_registry.start(
      test_config(),
      factory_supervisor.get_by_name(factory_name2),
      process.new_name("mcp_hydr_reg2"),
      seam,
      fn(id) {
        case id == store_mock.fixture_provider_id {
          True ->
            Ok(openai.Endpoint(
              base_url: "http://fixture.invalid/v1",
              api_key: Some("sk-fixture"),
              sse_first_response_timeout_ms: 1000,
              stream_idle_timeout_ms: 1000,
            ))
          False -> Error(thread_registry.ProviderUnknown)
        }
      },
      process.new_name("mcp_hydr_bots2"),
      dict.new(),
      dict.new(),
      None,
    )
  let assert Ok(_subject) = thread_registry.get(started2.data, summary.id)
}

fn with_env_var(name: String, value: String, body: fn() -> a) -> a {
  let prev = envoy.get(name)
  envoy.set(name, value)
  let out = body()
  case prev {
    Ok(v) -> envoy.set(name, v)
    Error(Nil) -> envoy.unset(name)
  }
  out
}

/// Preserves the stdio child-environment allowlist (#126): DATABASE_URL and
/// NEXUS_ENCRYPTION_KEY in the BEAM environment must NEVER leak to a spawned
/// stdio MCP server, while per-server env configured in DB DOES reach it.
pub fn stdio_child_env_never_leaks_database_url_or_encryption_key_test() {
  with_env_var("DATABASE_URL", "postgres://secret:pw@db/prod", fn() {
    with_env_var("NEXUS_ENCRYPTION_KEY", "super-secret-master-key-canary", fn() {
      let assert Ok(transport) =
        mcp.stdio(command: "env", args: [], env: [
          #("MCP_CUSTOM_TOKEN", "from-db-encrypted"),
        ])
      let events = process.new_subject()
      let selector =
        transport.arm(events, process.new_selector(), fn(ev) { ev })
      let out = collect_env_stdout(selector, [])
      should.be_false(string.contains(out, "DATABASE_URL="))
      should.be_false(string.contains(out, "postgres://secret:pw@db/prod"))
      should.be_false(string.contains(out, "NEXUS_ENCRYPTION_KEY="))
      should.be_false(string.contains(out, "super-secret-master-key-canary"))
      should.be_true(string.contains(out, "MCP_CUSTOM_TOKEN=from-db-encrypted"))
    })
  })
}

fn collect_env_stdout(
  selector: process.Selector(mcp.TransportEvent),
  acc: List(BitArray),
) -> String {
  case process.selector_receive(selector, 5000) {
    Ok(mcp.Chunk(bytes)) -> collect_env_stdout(selector, [bytes, ..acc])
    Ok(mcp.Exited(_)) | Ok(mcp.Closed(_)) ->
      acc
      |> list.reverse
      |> bit_array.concat
      |> bit_array.to_string
      |> fn(r) {
        case r {
          Ok(s) -> s
          Error(_) -> ""
        }
      }
    Error(Nil) -> ""
  }
}
