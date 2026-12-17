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
import gleam/erlang/reference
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
import nexus/tools/mcp_http
import nexus/tools/mcp_oauth
import nexus/tools/mcp_registry
import nexus/tools/tool_provider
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
      auth_mode: "headers",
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
  // Undecryptable envelope degrades cleanly to [] on masked read.
  info.transport
  |> should.equal(
    mcp_registry.StdioInfo(
      command: "./disabled",
      args: ["--flag"],
      configured_env_keys: [],
    ),
  )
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
      auth_mode: "headers",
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
  info.transport
  |> should.equal(
    mcp_registry.StdioInfo(
      command: "npx",
      args: ["-y", "server-github"],
      configured_env_keys: ["TOKEN"],
    ),
  )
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
      auth_mode: "headers",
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
      auth_mode: "headers",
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
        transport: mcp_registry.AddStdio(
          command: "./x",
          args: [],
          env: dict.new(),
        ),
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
        transport: mcp_registry.AddStdio(
          command: "./x",
          args: [],
          env: dict.new(),
        ),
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
        transport: mcp_registry.AddStdio(
          command: "./x",
          args: [],
          env: dict.new(),
        ),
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
        transport: mcp_registry.AddStdio(
          command: "   ",
          args: [],
          env: dict.new(),
        ),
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
        transport: mcp_registry.AddStdio(
          command: "./x",
          args: [],
          env: dict.from_list([#("A=B", "1")]),
        ),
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
        transport: mcp_registry.AddStdio(
          command: "./x",
          args: [],
          env: dict.new(),
        ),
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
        transport: mcp_registry.AddStdio(
          command: "x\u{0000}y",
          args: [],
          env: dict.new(),
        ),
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
        transport: mcp_registry.AddStdio(
          command: "npx",
          args: ["-y", "linear-mcp"],
          env: dict.from_list([#("API_KEY", "secret-1"), #("ORG", "acme")]),
        ),
        timeout_ms: None,
      ),
    )
  added.status |> should.equal(mcp_registry.Running)
  added.transport
  |> should.equal(
    mcp_registry.StdioInfo(
      command: "npx",
      args: ["-y", "linear-mcp"],
      configured_env_keys: ["API_KEY", "ORG"],
    ),
  )
  list.map(added.tools, fn(t) { t.name }) |> should.equal(["ping"])

  // Duplicate add refused.
  let assert Error(mcp_registry.AlreadyExists) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "linear",
        enabled: False,
        transport: mcp_registry.AddStdio(
          command: "npx",
          args: [],
          env: dict.new(),
        ),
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
        transport: mcp_registry.UpdateStdio(
          command: "npx",
          args: ["-y", "linear-mcp", "--v2"],
          env_updates: dict.from_list([#("EXTRA", "v2")]),
          clear_env: ["ORG"],
        ),
        timeout_ms: Some(20_000),
        expected_transport: Some(mcp_registry.StdioTransport),
      ),
    )
  updated.transport
  |> should.equal(
    mcp_registry.StdioInfo(
      command: "npx",
      args: ["-y", "linear-mcp", "--v2"],
      configured_env_keys: ["API_KEY", "EXTRA"],
    ),
  )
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
        transport: mcp_registry.UpdateStdio(
          command: "npx",
          args: [],
          env_updates: dict.new(),
          clear_env: ["API_KEY", "EXTRA"],
        ),
        timeout_ms: None,
        expected_transport: Some(mcp_registry.StdioTransport),
      ),
    )
  cleared.transport
  |> should.equal(
    mcp_registry.StdioInfo(command: "npx", args: [], configured_env_keys: []),
  )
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
        transport: mcp_registry.AddStdio(
          command: "./gh",
          args: [],
          env: dict.new(),
        ),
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

// ---------------------------------------------------------------------------
// Streamable HTTP MCP server tests (#258, Phase 3)
// ---------------------------------------------------------------------------

pub fn http_boot_disabled_enabled_and_corrupted_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let seen = process.new_subject()
  let changes = process.new_subject()

  // 1. Disabled HTTP row with corrupted ciphertext: NOT decrypted at boot.
  let assert Ok(Nil) =
    seam.upsert_mcp_server(store.StoredMcpServer(
      name: "http_disabled",
      enabled: False,
      transport: "http",
      auth_mode: "headers",
      command: None,
      args_json: "[]",
      env_encrypted: None,
      url: Some("https://disabled.example.com/mcp"),
      headers_encrypted: Some(<<1, 2, 3>>),
      timeout_ms: None,
      key_version: 1,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    ))

  // 2. Enabled HTTP row with valid encrypted headers: starts, decrypts, probes.
  let assert Ok(hdr_ct) =
    crypto.encrypt(
      key_bits(),
      "mcp_server:http_ok",
      "{\"Authorization\":\"Bearer top-secret-token\",\"X-Org\":\"acme\"}",
    )
  let assert Ok(Nil) =
    seam.upsert_mcp_server(store.StoredMcpServer(
      name: "http_ok",
      enabled: True,
      transport: "http",
      auth_mode: "headers",
      command: None,
      args_json: "[]",
      env_encrypted: None,
      url: Some("https://mcp.example.com/v1"),
      headers_encrypted: Some(hdr_ct),
      timeout_ms: Some(12_000),
      key_version: 1,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    ))

  // 3. Enabled HTTP row with corrupted ciphertext: degrades to Errored, boot succeeds.
  let assert Ok(Nil) =
    seam.upsert_mcp_server(store.StoredMcpServer(
      name: "http_corrupt",
      enabled: True,
      transport: "http",
      auth_mode: "headers",
      command: None,
      args_json: "[]",
      env_encrypted: None,
      url: Some("https://corrupt.example.com/mcp"),
      headers_encrypted: Some(<<9, 9, 9>>),
      timeout_ms: None,
      key_version: 1,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    ))

  // 4. Enabled HTTP row with invalid URL: degrades to Errored, boot succeeds.
  let assert Ok(Nil) =
    seam.upsert_mcp_server(store.StoredMcpServer(
      name: "http_bad_url",
      enabled: True,
      transport: "http",
      auth_mode: "headers",
      command: None,
      args_json: "[]",
      env_encrypted: None,
      url: Some("ftp://not-http.example.com/mcp"),
      headers_encrypted: None,
      timeout_ms: None,
      key_version: 1,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    ))

  let tools_json =
    "[{\"name\":\"search\",\"description\":\"Search docs\",\"inputSchema\":{\"type\":\"object\"}}]"
  let reg = start_registry(seam, fake_starter(tools_json, seen), changes)

  // Only http_ok started an adapter actor, receiving decrypted headers.
  let assert Ok(#("http_ok", hdrs)) = process.receive(seen, 2000)
  hdrs
  |> should.equal([
    #("Authorization", "Bearer top-secret-token"),
    #("X-Org", "acme"),
  ])
  process.receive(seen, 100) |> should.equal(Error(Nil))

  // Verify masked metadata for all 4 rows and secret non-leakage.
  let assert Ok(disabled_info) = mcp_registry.get_server(reg, "http_disabled")
  disabled_info.status |> should.equal(mcp_registry.Disabled)
  disabled_info.transport
  |> should.equal(mcp_registry.HttpInfo(
    url: "https://disabled.example.com/mcp",
    configured_header_names: [],
    auth_mode: mcp_registry.StaticHeaders,
    oauth: None,
  ))

  let assert Ok(ok_info) = mcp_registry.get_server(reg, "http_ok")
  ok_info.status |> should.equal(mcp_registry.Running)
  ok_info.transport
  |> should.equal(mcp_registry.HttpInfo(
    url: "https://mcp.example.com/v1",
    configured_header_names: ["Authorization", "X-Org"],
    auth_mode: mcp_registry.StaticHeaders,
    oauth: None,
  ))
  list.map(ok_info.tools, fn(t) { t.name }) |> should.equal(["search"])
  // Plaintext header values must NEVER appear in McpServerInfo.
  should.be_false(string.contains(string.inspect(ok_info), "top-secret-token"))

  let assert Ok(corrupt_info) = mcp_registry.get_server(reg, "http_corrupt")
  case corrupt_info.status {
    mcp_registry.Errored(_) -> Nil
    other -> panic as { "expected Errored, got: " <> string.inspect(other) }
  }

  let assert Ok(bad_url_info) = mcp_registry.get_server(reg, "http_bad_url")
  case bad_url_info.status {
    mcp_registry.Errored(reason) ->
      should.be_true(string.contains(reason, "scheme"))
    other -> panic as { "expected Errored, got: " <> string.inspect(other) }
  }

  // Only http_ok is mounted in ForeignServers.
  let foreign = mcp_registry.foreign_servers(reg)
  dict.keys(foreign) |> should.equal(["http_ok"])
  let assert Ok(mount) = dict.get(foreign, "http_ok")
  mount.timeout_ms |> should.equal(12_000)
}

pub fn http_validation_url_headers_and_timeout_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let seen = process.new_subject()
  let changes = process.new_subject()
  let reg = start_registry(seam, fake_starter("[]", seen), changes)

  // Invalid URLs: empty, missing scheme, non-http scheme, userinfo, missing host,
  // NUL, CR/LF, spaces.
  let bad_urls = [
    "",
    "   ",
    "mcp.example.com/v1",
    "ftp://mcp.example.com/v1",
    "file:///etc/passwd",
    "http://user:pass@mcp.example.com/v1",
    "http:///no-host",
    "https://mcp.example.com/a\u{0000}b",
    "https://mcp.example.com/a\r\nb",
    "https://mcp.example.com/with space",
    "https://mcp.example.com/a\u{00A0}b",
    "https://mcp.example.com/a\u{2028}b",
    "http://127.0.0.1:0/mcp",
    "http://127.0.0.1:65536/mcp",
  ]
  list.each(bad_urls, fn(bad_url) {
    let assert Error(mcp_registry.ValidationError(_)) =
      mcp_registry.add_server(
        reg,
        mcp_registry.AddParams(
          name: "bad_url_srv",
          enabled: False,
          transport: mcp_registry.AddHttp(
            url: bad_url,
            headers: dict.new(),
            auth_mode: mcp_registry.StaticHeaders,
            oauth: None,
          ),
          timeout_ms: None,
        ),
      )
  })

  // Private/localhost URLs are allowed for self-hosted MCP servers.
  let assert Ok(local) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "local_mcp",
        enabled: False,
        transport: mcp_registry.AddHttp(
          url: "  http://127.0.0.1:8080/mcp  ",
          headers: dict.new(),
          auth_mode: mcp_registry.StaticHeaders,
          oauth: None,
        ),
        timeout_ms: None,
      ),
    )
  local.transport
  |> should.equal(mcp_registry.HttpInfo(
    url: "http://127.0.0.1:8080/mcp",
    configured_header_names: [],
    auth_mode: mcp_registry.StaticHeaders,
    oauth: None,
  ))

  // Uppercase scheme is normalized to lowercase while preserving path/query case.
  let assert Ok(mixed_scheme) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "mixed_scheme_mcp",
        enabled: False,
        transport: mcp_registry.AddHttp(
          url: "HTTPS://mcp.example.com/CasePath?Key=Val",
          headers: dict.new(),
          auth_mode: mcp_registry.StaticHeaders,
          oauth: None,
        ),
        timeout_ms: None,
      ),
    )
  mixed_scheme.transport
  |> should.equal(mcp_registry.HttpInfo(
    url: "https://mcp.example.com/CasePath?Key=Val",
    configured_header_names: [],
    auth_mode: mcp_registry.StaticHeaders,
    oauth: None,
  ))

  // Invalid RFC 9110 header names refused.
  let bad_header_names = [
    "",
    "Bad Header",
    "Bad:Header",
    "Bad=Header",
    "Bad\r\nHeader",
    "Bad\u{0000}Header",
  ]
  list.each(bad_header_names, fn(bad_name) {
    let assert Error(mcp_registry.ValidationError(_)) =
      mcp_registry.add_server(
        reg,
        mcp_registry.AddParams(
          name: "hdr_srv",
          enabled: False,
          transport: mcp_registry.AddHttp(
            url: "https://mcp.example.com/v1",
            headers: dict.from_list([#(bad_name, "ok")]),
            auth_mode: mcp_registry.StaticHeaders,
            oauth: None,
          ),
          timeout_ms: None,
        ),
      )
  })

  // Reserved / transport-managed headers refused (case-insensitive).
  let reserved = [
    "content-type",
    "Content-Type",
    "Accept",
    "Content-Length",
    "Host",
    "Mcp-Session-Id",
    "MCP-Protocol-Version",
    "Transfer-Encoding",
    "Connection",
  ]
  list.each(reserved, fn(res_hdr) {
    let assert Error(mcp_registry.ValidationError(reason)) =
      mcp_registry.add_server(
        reg,
        mcp_registry.AddParams(
          name: "hdr_srv",
          enabled: False,
          transport: mcp_registry.AddHttp(
            url: "https://mcp.example.com/v1",
            headers: dict.from_list([#(res_hdr, "val")]),
            auth_mode: mcp_registry.StaticHeaders,
            oauth: None,
          ),
          timeout_ms: None,
        ),
      )
    should.be_true(string.contains(reason, "reserved"))
  })

  // Case-insensitive duplicate header names refused.
  let assert Error(mcp_registry.ValidationError(dup_reason)) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "hdr_srv",
        enabled: False,
        transport: mcp_registry.AddHttp(
          url: "https://mcp.example.com/v1",
          headers: dict.from_list([
            #("Authorization", "Bearer a"),
            #("authorization", "Bearer b"),
          ]),
          auth_mode: mcp_registry.StaticHeaders,
          oauth: None,
        ),
        timeout_ms: None,
      ),
    )
  should.be_true(string.contains(dup_reason, "duplicate"))

  // CR, LF, NUL, and DEL in header values refused — and secret value MUST NOT
  // leak in the validation error message.
  let bad_values = [
    "Bearer secret-canary\r\nX-Injected: 1",
    "Bearer secret-canary\nX-Injected: 1",
    "Bearer secret-canary\u{0000}tail",
    "Bearer secret-canary\u{007F}tail",
  ]
  list.each(bad_values, fn(bad_val) {
    let assert Error(mcp_registry.ValidationError(reason)) =
      mcp_registry.add_server(
        reg,
        mcp_registry.AddParams(
          name: "hdr_srv",
          enabled: False,
          transport: mcp_registry.AddHttp(
            url: "https://mcp.example.com/v1",
            headers: dict.from_list([#("Authorization", bad_val)]),
            auth_mode: mcp_registry.StaticHeaders,
            oauth: None,
          ),
          timeout_ms: None,
        ),
      )
    should.be_false(string.contains(reason, "secret-canary"))
  })

  // Low timeout_ms refused on HTTP servers.
  let assert Error(mcp_registry.ValidationError(to_reason)) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "hdr_srv",
        enabled: False,
        transport: mcp_registry.AddHttp(
          url: "https://mcp.example.com/v1",
          headers: dict.new(),
          auth_mode: mcp_registry.StaticHeaders,
          oauth: None,
        ),
        timeout_ms: Some(10),
      ),
    )
  should.be_true(string.contains(to_reason, "timeout_ms"))
}

pub fn http_crud_encrypted_headers_merge_clear_and_lifecycle_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let seen = process.new_subject()
  let changes = process.new_subject()
  let tools_json =
    "[{\"name\":\"query\",\"description\":\"Query\",\"inputSchema\":{\"type\":\"object\"}}]"
  let reg = start_registry(seam, fake_starter(tools_json, seen), changes)

  // 1. Add enabled HTTP server with two encrypted headers.
  let assert Ok(added) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "remote_api",
        enabled: True,
        transport: mcp_registry.AddHttp(
          url: "https://api.example.com/mcp",
          headers: dict.from_list([
            #("Authorization", "Bearer super-secret-1"),
            #("X-Tenant", "acme-secret"),
          ]),
          auth_mode: mcp_registry.StaticHeaders,
          oauth: None,
        ),
        timeout_ms: None,
      ),
    )
  added.status |> should.equal(mcp_registry.Running)
  added.transport
  |> should.equal(mcp_registry.HttpInfo(
    url: "https://api.example.com/mcp",
    configured_header_names: ["Authorization", "X-Tenant"],
    auth_mode: mcp_registry.StaticHeaders,
    oauth: None,
  ))
  list.map(added.tools, fn(t) { t.name }) |> should.equal(["query"])
  // Secret header values must never appear in McpServerInfo.
  should.be_false(string.contains(string.inspect(added), "super-secret-1"))
  should.be_false(string.contains(string.inspect(added), "acme-secret"))

  // Verify DB row columns and AES-256-GCM ciphertext at rest.
  let assert [row1] = store_mock.mcp_servers(mock)
  row1.transport |> should.equal("http")
  row1.command |> should.equal(None)
  row1.args_json |> should.equal("[]")
  row1.env_encrypted |> should.equal(None)
  row1.url |> should.equal(Some("https://api.example.com/mcp"))
  let assert Some(ct1) = row1.headers_encrypted
  let assert Ok(pt1) = crypto.decrypt(key_bits(), "mcp_server:remote_api", ct1)
  should.be_true(string.contains(
    pt1,
    "\"Authorization\":\"Bearer super-secret-1\"",
  ))
  should.be_true(string.contains(pt1, "\"X-Tenant\":\"acme-secret\""))

  // Verify adapter received decrypted headers and on_change fired.
  let assert Ok(#("remote_api", hdrs1)) = process.receive(seen, 2000)
  hdrs1
  |> should.equal([
    #("Authorization", "Bearer super-secret-1"),
    #("X-Tenant", "acme-secret"),
  ])
  let assert Ok(foreign1) = process.receive(changes, 2000)
  dict.has_key(foreign1, "remote_api") |> should.be_true

  // 2. Partial update: clear X-Tenant (case-insensitive), keep Authorization,
  //    add X-Workspace, update URL and timeout.
  let assert Ok(updated) =
    mcp_registry.update_server(
      reg,
      "remote_api",
      mcp_registry.UpdateParams(
        enabled: True,
        transport: mcp_registry.UpdateHttp(
          url: "https://api.example.com/mcp/v2",
          header_updates: dict.from_list([#("X-Workspace", "ws-42")]),
          clear_headers: ["x-tenant"],
          auth_mode: mcp_registry.StaticHeaders,
          oauth: None,
        ),
        timeout_ms: Some(18_000),
        expected_transport: Some(mcp_registry.HttpTransport),
      ),
    )
  updated.transport
  |> should.equal(mcp_registry.HttpInfo(
    url: "https://api.example.com/mcp/v2",
    configured_header_names: ["Authorization", "X-Workspace"],
    auth_mode: mcp_registry.StaticHeaders,
    oauth: None,
  ))
  updated.timeout_ms |> should.equal(Some(18_000))
  let assert Ok(#("remote_api", hdrs2)) = process.receive(seen, 2000)
  hdrs2
  |> should.equal([
    #("Authorization", "Bearer super-secret-1"),
    #("X-Workspace", "ws-42"),
  ])
  let assert Ok(foreign2) = process.receive(changes, 2000)
  let assert Ok(m2) = dict.get(foreign2, "remote_api")
  m2.timeout_ms |> should.equal(18_000)

  // 3. Case-insensitive header overwrite replaces existing key without creating duplicate.
  let assert Ok(overwritten) =
    mcp_registry.update_server(
      reg,
      "remote_api",
      mcp_registry.UpdateParams(
        enabled: True,
        transport: mcp_registry.UpdateHttp(
          url: "https://api.example.com/mcp/v2",
          header_updates: dict.from_list([
            #("authorization", "Bearer rotated-2"),
          ]),
          clear_headers: [],
          auth_mode: mcp_registry.StaticHeaders,
          oauth: None,
        ),
        timeout_ms: Some(18_000),
        expected_transport: Some(mcp_registry.HttpTransport),
      ),
    )
  overwritten.transport
  |> should.equal(mcp_registry.HttpInfo(
    url: "https://api.example.com/mcp/v2",
    configured_header_names: ["X-Workspace", "authorization"],
    auth_mode: mcp_registry.StaticHeaders,
    oauth: None,
  ))
  let assert Ok(#("remote_api", hdrs3)) = process.receive(seen, 2000)
  hdrs3
  |> should.equal([
    #("X-Workspace", "ws-42"),
    #("authorization", "Bearer rotated-2"),
  ])
  let assert Ok(_) = process.receive(changes, 2000)

  // 4. Clear all remaining headers -> headers_encrypted becomes None.
  let assert Ok(cleared) =
    mcp_registry.update_server(
      reg,
      "remote_api",
      mcp_registry.UpdateParams(
        enabled: True,
        transport: mcp_registry.UpdateHttp(
          url: "https://api.example.com/mcp/v2",
          header_updates: dict.new(),
          clear_headers: ["Authorization", "X-Workspace"],
          auth_mode: mcp_registry.StaticHeaders,
          oauth: None,
        ),
        timeout_ms: None,
        expected_transport: Some(mcp_registry.HttpTransport),
      ),
    )
  cleared.transport
  |> should.equal(mcp_registry.HttpInfo(
    url: "https://api.example.com/mcp/v2",
    configured_header_names: [],
    auth_mode: mcp_registry.StaticHeaders,
    oauth: None,
  ))
  let assert [row4] = store_mock.mcp_servers(mock)
  row4.headers_encrypted |> should.equal(None)
  let assert Ok(#("remote_api", [])) = process.receive(seen, 2000)
  let assert Ok(_) = process.receive(changes, 2000)

  // 5. Disable stops actor and removes from ForeignServers.
  let assert Ok(disabled) = mcp_registry.set_enabled(reg, "remote_api", False)
  disabled.enabled |> should.equal(False)
  disabled.status |> should.equal(mcp_registry.Disabled)
  disabled.tools |> should.equal([])
  let assert Ok(foreign_off) = process.receive(changes, 2000)
  dict.has_key(foreign_off, "remote_api") |> should.be_false

  // 6. Re-enable restarts actor and re-mounts in ForeignServers.
  let assert Ok(reenabled) = mcp_registry.set_enabled(reg, "remote_api", True)
  reenabled.status |> should.equal(mcp_registry.Running)
  let assert Ok(#("remote_api", [])) = process.receive(seen, 2000)
  let assert Ok(foreign_on) = process.receive(changes, 2000)
  dict.has_key(foreign_on, "remote_api") |> should.be_true

  // 7. Delete removes row, stops actor, and unmounts from ForeignServers.
  let assert Ok(Nil) = mcp_registry.delete_server(reg, "remote_api")
  mcp_registry.list_servers(reg) |> should.equal([])
  store_mock.mcp_servers(mock) |> should.equal([])
  let assert Ok(foreign_del) = process.receive(changes, 2000)
  dict.has_key(foreign_del, "remote_api") |> should.be_false
}

pub fn http_update_undecryptable_recovery_and_transport_switch_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let seen = process.new_subject()
  let changes = process.new_subject()

  // Seed an enabled HTTP row with corrupted headers_encrypted.
  let assert Ok(Nil) =
    seam.upsert_mcp_server(store.StoredMcpServer(
      name: "mig",
      enabled: True,
      transport: "http",
      auth_mode: "headers",
      command: None,
      args_json: "[]",
      env_encrypted: None,
      url: Some("https://mig.example.com/mcp"),
      headers_encrypted: Some(<<7, 7, 7>>),
      timeout_ms: None,
      key_version: 1,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    ))

  let reg = start_registry(seam, fake_starter("[]", seen), changes)

  // Keeping enabled while ciphertext is undecryptable returns DecryptFailed.
  let assert Error(mcp_registry.DecryptFailed) =
    mcp_registry.update_server(
      reg,
      "mig",
      mcp_registry.UpdateParams(
        enabled: True,
        transport: mcp_registry.UpdateHttp(
          url: "https://mig.example.com/mcp",
          header_updates: dict.new(),
          clear_headers: [],
          auth_mode: mcp_registry.StaticHeaders,
          oauth: None,
        ),
        timeout_ms: None,
        expected_transport: Some(mcp_registry.HttpTransport),
      ),
    )

  // Disabling recovers and replaces the undecryptable envelope.
  let assert Ok(recovered) =
    mcp_registry.update_server(
      reg,
      "mig",
      mcp_registry.UpdateParams(
        enabled: False,
        transport: mcp_registry.UpdateHttp(
          url: "https://mig.example.com/mcp",
          header_updates: dict.from_list([#("X-Key", "fresh-val")]),
          clear_headers: [],
          auth_mode: mcp_registry.StaticHeaders,
          oauth: None,
        ),
        timeout_ms: None,
        expected_transport: Some(mcp_registry.HttpTransport),
      ),
    )
  recovered.status |> should.equal(mcp_registry.Disabled)
  recovered.transport
  |> should.equal(mcp_registry.HttpInfo(
    url: "https://mig.example.com/mcp",
    configured_header_names: ["X-Key"],
    auth_mode: mcp_registry.StaticHeaders,
    oauth: None,
  ))

  // Stale stdio save against an HTTP server is rejected atomically without
  // wiping url or headers_encrypted.
  let assert Error(mcp_registry.ValidationError(stale_reason)) =
    mcp_registry.update_server(
      reg,
      "mig",
      mcp_registry.UpdateParams(
        enabled: True,
        transport: mcp_registry.UpdateStdio(
          command: "./stale-cli",
          args: [],
          env_updates: dict.new(),
          clear_env: [],
        ),
        timeout_ms: None,
        expected_transport: Some(mcp_registry.StdioTransport),
      ),
    )
  should.be_true(string.contains(stale_reason, "transport changed"))
  let assert [unchanged_http] = store_mock.mcp_servers(mock)
  unchanged_http.transport |> should.equal("http")
  unchanged_http.url |> should.equal(Some("https://mig.example.com/mcp"))
  should.be_true(option.is_some(unchanged_http.headers_encrypted))

  // Switch transport HTTP -> stdio: clears url and headers_encrypted.
  let assert Ok(as_stdio) =
    mcp_registry.update_server(
      reg,
      "mig",
      mcp_registry.UpdateParams(
        enabled: True,
        transport: mcp_registry.UpdateStdio(
          command: "./mig-cli",
          args: ["--serve"],
          env_updates: dict.from_list([#("CLI_TOKEN", "cli-secret")]),
          clear_env: [],
        ),
        timeout_ms: None,
        expected_transport: Some(mcp_registry.HttpTransport),
      ),
    )
  as_stdio.status |> should.equal(mcp_registry.Running)
  as_stdio.transport
  |> should.equal(
    mcp_registry.StdioInfo(
      command: "./mig-cli",
      args: ["--serve"],
      configured_env_keys: ["CLI_TOKEN"],
    ),
  )
  let assert [stdio_row] = store_mock.mcp_servers(mock)
  stdio_row.transport |> should.equal("stdio")
  stdio_row.command |> should.equal(Some("./mig-cli"))
  stdio_row.url |> should.equal(None)
  stdio_row.headers_encrypted |> should.equal(None)
  should.be_true(option.is_some(stdio_row.env_encrypted))
  let assert Ok(#("mig", [#("CLI_TOKEN", "cli-secret")])) =
    process.receive(seen, 2000)

  // Switch transport stdio -> HTTP: clears command, args_json, and env_encrypted.
  let assert Ok(as_http) =
    mcp_registry.update_server(
      reg,
      "mig",
      mcp_registry.UpdateParams(
        enabled: True,
        transport: mcp_registry.UpdateHttp(
          url: "https://mig-v2.example.com/mcp",
          header_updates: dict.from_list([#("Authorization", "Bearer v2")]),
          clear_headers: [],
          auth_mode: mcp_registry.StaticHeaders,
          oauth: None,
        ),
        timeout_ms: None,
        expected_transport: Some(mcp_registry.StdioTransport),
      ),
    )
  as_http.status |> should.equal(mcp_registry.Running)
  as_http.transport
  |> should.equal(mcp_registry.HttpInfo(
    url: "https://mig-v2.example.com/mcp",
    configured_header_names: ["Authorization"],
    auth_mode: mcp_registry.StaticHeaders,
    oauth: None,
  ))
  let assert [http_row] = store_mock.mcp_servers(mock)
  http_row.transport |> should.equal("http")
  http_row.command |> should.equal(None)
  http_row.args_json |> should.equal("[]")
  http_row.env_encrypted |> should.equal(None)
  http_row.url |> should.equal(Some("https://mig-v2.example.com/mcp"))
  should.be_true(option.is_some(http_row.headers_encrypted))
  let assert Ok(#("mig", [#("Authorization", "Bearer v2")])) =
    process.receive(seen, 2000)
}

// ---------------------------------------------------------------------------
// MCP OAuth 2.1 Phase 3 tests (docs/plans/mcp-oauth.md)
// ---------------------------------------------------------------------------

fn start_registry_with_oauth(
  seam: store.Store,
  starter: fn(mcp_registry.ChildArgument) ->
    actor.StartResult(process.Subject(mcp_adapter.Msg)),
  oauth_http: mcp_oauth.HttpClient,
  now_s: fn() -> Int,
  changes: process.Subject(dict.Dict(String, tools.ForeignServer)),
) -> process.Subject(mcp_registry.Msg) {
  let sup_name = process.new_name("mcp_oauth_sup")
  let reg_name = process.new_name("mcp_oauth_reg")
  let assert Ok(sup_started) =
    mcp_registry.factory_builder_with_starter(sup_name, starter)
    |> factory_supervisor.start
  let assert Ok(reg_started) =
    mcp_registry.start_with_options(
      test_config(),
      sup_started.data,
      seam,
      reg_name,
      2000,
      oauth_http,
      now_s,
      fn(foreign) { process.send(changes, foreign) },
    )
  reg_started.data
}

fn unused_oauth_http(
  _req: mcp_oauth.HttpRequest,
) -> Result(mcp_oauth.HttpResponse, String) {
  Error("unexpected OAuth HTTP call")
}

fn scripted_mcp_stream(
  chunks: List(mcp_http.StreamChunk),
) -> mcp_http.HttpStream {
  let assert Ok(started) =
    actor.new(chunks)
    |> actor.on_message(
      fn(remaining, reply: process.Subject(mcp_http.StreamChunk)) {
        case remaining {
          [] -> {
            process.send(reply, mcp_http.Done)
            actor.continue([])
          }
          [first, ..rest] -> {
            process.send(reply, first)
            actor.continue(rest)
          }
        }
      },
    )
    |> actor.start
  mcp_http.HttpStream(
    next: fn() { actor.call(started.data, 2000, fn(r) { r }) },
    close: fn() { Nil },
  )
}

fn find_header_value(
  headers: List(#(String, String)),
  target_lower: String,
) -> option.Option(String) {
  list.find_map(headers, fn(pair) {
    case string.lowercase(pair.0) == target_lower {
      True -> Ok(pair.1)
      False -> Error(Nil)
    }
  })
  |> option.from_result
}

fn http_starter(
  client: mcp_http.HttpClient,
) -> fn(mcp_registry.ChildArgument) ->
  actor.StartResult(process.Subject(mcp_adapter.Msg)) {
  fn(arg: mcp_registry.ChildArgument) {
    let assert mcp.Http(url:, headers:, auth_provider:) = arg.server.transport
    mcp_adapter.start_with_opener(
      server: arg.server,
      name: arg.name,
      deadline_ms: arg.deadline_ms,
      open: fn(events) {
        mcp_http.open_with_client(
          url: url,
          headers: headers,
          auth_provider: auth_provider,
          deadline_ms: arg.deadline_ms,
          events: events,
          max_frame_bytes: mcp.max_frame_bytes,
          client: client,
        )
      },
    )
  }
}

fn call_tool_sync(
  name: process.Name(tool_provider.Msg),
  tool: String,
  arguments: String,
) -> tool_provider.ToolReply {
  let reply = process.new_subject()
  process.send(
    process.named_subject(name),
    tool_provider.Call(
      ref: reference.new(),
      tool: tool,
      arguments: arguments,
      reply: reply,
    ),
  )
  let assert Ok(res) = process.receive(reply, 5000)
  res
}

fn extract_rpc_id(body: String) -> String {
  case string.contains(body, "\"notifications/initialized\"") {
    True -> ""
    False -> {
      let assert Ok(#(_, rest)) = string.split_once(body, "\"id\":")
      let assert [raw, ..] = string.split(rest, ",")
      string.trim(string.replace(raw, "}", ""))
    }
  }
}

pub fn http_oauth_add_complete_disconnect_and_masked_metadata_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let seen = process.new_subject()
  let changes = process.new_subject()
  let tools_json =
    "[{\"name\":\"toggle_light\",\"description\":\"Toggle light\",\"inputSchema\":{\"type\":\"object\"}}]"
  let reg =
    start_registry_with_oauth(
      seam,
      fake_starter(tools_json, seen),
      unused_oauth_http,
      fn() { 1000 },
      changes,
    )

  // Remote cleartext http:// URL is refused in OAuth mode (HTTPS or loopback only).
  let assert Error(mcp_registry.ValidationError(http_err)) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "ha_cleartext",
        enabled: True,
        transport: mcp_registry.AddHttp(
          url: "http://ha.example.com/api/mcp/assist",
          headers: dict.new(),
          auth_mode: mcp_registry.OAuth,
          oauth: None,
        ),
        timeout_ms: None,
      ),
    )
  should.be_true(string.contains(http_err, "loopback"))

  // Static Authorization header is refused case-insensitively when auth_mode == OAuth.
  ["Authorization", "authorization", "AUTHORIZATION"]
  |> list.each(fn(header_name) {
    let assert Error(mcp_registry.ValidationError(auth_err)) =
      mcp_registry.add_server(
        reg,
        mcp_registry.AddParams(
          name: "ha_bad",
          enabled: True,
          transport: mcp_registry.AddHttp(
            url: "https://ha.example.com/api/mcp/assist",
            headers: dict.from_list([#(header_name, "Bearer static")]),
            auth_mode: mcp_registry.OAuth,
            oauth: None,
          ),
          timeout_ms: None,
        ),
      )
    should.be_true(string.contains(auth_err, "Authorization"))
  })

  // 1. Add enabled HTTP OAuth server with manual client_id/client_secret/scopes.
  let assert Ok(added) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "ha",
        enabled: True,
        transport: mcp_registry.AddHttp(
          url: "https://ha.example.com/api/mcp/assist",
          headers: dict.new(),
          auth_mode: mcp_registry.OAuth,
          oauth: Some(mcp_registry.OAuthConfigAdd(
            client_id: Some("manual-cid"),
            client_secret: Some("super-client-secret"),
            scopes: "read write",
          )),
        ),
        timeout_ms: None,
      ),
    )
  added.status |> should.equal(mcp_registry.NeedsAuth)
  added.tools |> should.equal([])
  added.transport
  |> should.equal(mcp_registry.HttpInfo(
    url: "https://ha.example.com/api/mcp/assist",
    configured_header_names: [],
    auth_mode: mcp_registry.OAuth,
    oauth: Some(mcp_registry.OAuthInfo(
      connected: False,
      token_expires_at: None,
      client_id: Some("manual-cid"),
      has_client_secret: True,
      scopes: "read write",
      authorization_endpoint: None,
      token_endpoint: None,
    )),
  ))
  // Client secret must NEVER leak into McpServerInfo.
  should.be_false(string.contains(string.inspect(added), "super-client-secret"))

  // Enabled NeedsAuth server stays mounted in ForeignServers and surfaces an
  // honest tool error for frozen threads.
  let assert Ok(foreign1) = process.receive(changes, 2000)
  let assert Ok(mount1) = dict.get(foreign1, "ha")
  let assert tool_provider.ToolErr(needs_auth_err) =
    call_tool_sync(mount1.name, "toggle_light", "{}")
  should.be_true(string.contains(
    needs_auth_err,
    "requires OAuth re-authorization in Settings → MCP",
  ))

  // Verify encrypted mcp_server_oauth row at rest with AAD = "mcp_server_oauth:ha".
  let assert Ok(Some(oauth_row1)) = seam.get_mcp_server_oauth("ha")
  let assert Some(ct1) = oauth_row1.secrets_encrypted
  let assert Ok(pt1) = crypto.decrypt(key_bits(), "mcp_server_oauth:ha", ct1)
  should.be_true(string.contains(
    pt1,
    "\"client_secret\":\"super-client-secret\"",
  ))

  // get_oauth_start_config returns decrypted client_secret for P4 /oauth/start.
  let assert Ok(start_cfg) = mcp_registry.get_oauth_start_config(reg, "ha")
  start_cfg.url |> should.equal("https://ha.example.com/api/mcp/assist")
  start_cfg.client_id |> should.equal(Some("manual-cid"))
  start_cfg.client_secret |> should.equal(Some("super-client-secret"))
  start_cfg.scopes |> should.equal("read write")

  // 2. complete_oauth stores encrypted tokens, starts adapter, probes tools -> Running.
  let assert Ok(connected) =
    mcp_registry.complete_oauth(
      reg,
      "ha",
      mcp_registry.CompleteOAuthParams(
        expected_url: None,
        client_id: "manual-cid",
        client_secret: Some("super-client-secret"),
        authorization_endpoint: "https://ha.example.com/auth/authorize",
        token_endpoint: "https://ha.example.com/auth/token",
        scopes: "read write",
        access_token: "access-tok-secret",
        refresh_token: Some("refresh-tok-secret"),
        token_expires_at: Some(2800),
      ),
    )
  connected.status |> should.equal(mcp_registry.Running)
  list.map(connected.tools, fn(t) { t.name }) |> should.equal(["toggle_light"])
  connected.transport
  |> should.equal(mcp_registry.HttpInfo(
    url: "https://ha.example.com/api/mcp/assist",
    configured_header_names: [],
    auth_mode: mcp_registry.OAuth,
    oauth: Some(mcp_registry.OAuthInfo(
      connected: True,
      token_expires_at: Some(2800),
      client_id: Some("manual-cid"),
      has_client_secret: True,
      scopes: "read write",
      authorization_endpoint: Some("https://ha.example.com/auth/authorize"),
      token_endpoint: Some("https://ha.example.com/auth/token"),
    )),
  ))
  // Neither tokens nor client_secret may ever appear in McpServerInfo.
  let inspected = string.inspect(connected)
  should.be_false(string.contains(inspected, "access-tok-secret"))
  should.be_false(string.contains(inspected, "refresh-tok-secret"))
  should.be_false(string.contains(inspected, "super-client-secret"))
  let assert Ok(_) = process.receive(changes, 2000)

  // Verify encrypted tokens in store.
  let assert Ok(Some(oauth_row2)) = seam.get_mcp_server_oauth("ha")
  let assert Some(ct2) = oauth_row2.secrets_encrypted
  let assert Ok(pt2) = crypto.decrypt(key_bits(), "mcp_server_oauth:ha", ct2)
  should.be_true(string.contains(pt2, "\"access_token\":\"access-tok-secret\""))
  should.be_true(string.contains(
    pt2,
    "\"refresh_token\":\"refresh-tok-secret\"",
  ))

  // 3. disconnect_oauth clears tokens, preserves manual client_id/client_secret/scopes,
  //    transitions to NeedsAuth, and keeps ForeignServers mounted.
  let assert Ok(disconnected) = mcp_registry.disconnect_oauth(reg, "ha")
  disconnected.status |> should.equal(mcp_registry.NeedsAuth)
  disconnected.tools |> should.equal([])
  disconnected.transport
  |> should.equal(mcp_registry.HttpInfo(
    url: "https://ha.example.com/api/mcp/assist",
    configured_header_names: [],
    auth_mode: mcp_registry.OAuth,
    oauth: Some(mcp_registry.OAuthInfo(
      connected: False,
      token_expires_at: None,
      client_id: Some("manual-cid"),
      has_client_secret: True,
      scopes: "read write",
      authorization_endpoint: None,
      token_endpoint: None,
    )),
  ))
  let assert Ok(foreign3) = process.receive(changes, 2000)
  let assert Ok(mount3) = dict.get(foreign3, "ha")
  let assert tool_provider.ToolErr(after_disc_err) =
    call_tool_sync(mount3.name, "toggle_light", "{}")
  should.be_true(string.contains(
    after_disc_err,
    "requires OAuth re-authorization in Settings → MCP",
  ))
}

pub fn http_oauth_single_flight_proactive_and_reactive_refresh_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let changes = process.new_subject()

  // Controllable wall-clock actor so proactive expiry (now >= exp - 60) is
  // 100% deterministic with zero sleeps.
  let assert Ok(clock_actor) =
    actor.new(980)
    |> actor.on_message(fn(now, msg) {
      case msg {
        #(Some(next_now), reply) -> {
          process.send(reply, next_now)
          actor.continue(next_now)
        }
        #(None, reply) -> {
          process.send(reply, now)
          actor.continue(now)
        }
      }
    })
    |> actor.start
  let now_s = fn() { actor.call(clock_actor.data, 2000, fn(r) { #(None, r) }) }
  let set_now = fn(t: Int) {
    let _ = actor.call(clock_actor.data, 2000, fn(r) { #(Some(t), r) })
    Nil
  }

  // Gated OAuth token endpoint actor: blocks the first refresh until released
  // so 4 concurrent callers coalesce onto ONE grant_type=refresh_token call.
  let refresh_started = process.new_subject()
  let refresh_count = process.new_subject()

  let assert Ok(oauth_seq) =
    actor.new(0)
    |> actor.on_message(fn(n, reply: process.Subject(Int)) {
      let next = n + 1
      process.send(reply, next)
      actor.continue(next)
    })
    |> actor.start

  let oauth_http = fn(req: mcp_oauth.HttpRequest) {
    let seq = actor.call(oauth_seq.data, 2000, fn(r) { r })
    process.send(refresh_count, #(seq, req.body))
    case seq {
      1 -> {
        let gate = process.new_subject()
        process.send(refresh_started, gate)
        let assert Ok(Nil) = process.receive(gate, 5000)
        Ok(mcp_oauth.HttpResponse(
          status: 200,
          headers: [#("content-type", "application/json")],
          body: "{\"access_token\":\"tok-2\",\"token_type\":\"Bearer\",\"expires_in\":1800,\"refresh_token\":\"rt-2\"}",
        ))
      }
      _ ->
        Ok(mcp_oauth.HttpResponse(
          status: 200,
          headers: [#("content-type", "application/json")],
          body: "{\"access_token\":\"tok-3\",\"token_type\":\"Bearer\",\"expires_in\":1800,\"refresh_token\":\"rt-3\"}",
        ))
    }
  }

  // Mock MCP HTTP server: rejects tok-2 on "needs_401" tool with 401 so
  // Part B exercises reactive 401 refresh -> tok-3 -> 200.
  let mcp_client = fn(req: mcp_http.HttpRequest) {
    let auth = find_header_value(req.headers, "authorization")
    let id = extract_rpc_id(req.body)
    case string.contains(req.body, "\"initialize\"") {
      True ->
        Ok(
          scripted_mcp_stream([
            mcp_http.Status(200),
            mcp_http.Headers([#("content-type", "application/json")]),
            mcp_http.BodyChunk(bit_array.from_string(
              "{\"jsonrpc\":\"2.0\",\"id\":"
              <> id
              <> ",\"result\":{\"protocolVersion\":\""
              <> mcp.protocol_version
              <> "\",\"capabilities\":{}}}",
            )),
            mcp_http.Done,
          ]),
        )
      False ->
        case string.contains(req.body, "\"notifications/initialized\"") {
          True ->
            Ok(
              scripted_mcp_stream([
                mcp_http.Status(202),
                mcp_http.Headers([]),
                mcp_http.Done,
              ]),
            )
          False ->
            case string.contains(req.body, "\"tools/list\"") {
              True ->
                Ok(
                  scripted_mcp_stream([
                    mcp_http.Status(200),
                    mcp_http.Headers([#("content-type", "application/json")]),
                    mcp_http.BodyChunk(bit_array.from_string(
                      "{\"jsonrpc\":\"2.0\",\"id\":"
                      <> id
                      <> ",\"result\":{\"tools\":[{\"name\":\"whoami\",\"description\":\"Who\",\"inputSchema\":{\"type\":\"object\"}}]}}",
                    )),
                    mcp_http.Done,
                  ]),
                )
              False ->
                case
                  string.contains(req.body, "\"needs_401\"")
                  && auth == Some("Bearer tok-2")
                {
                  True ->
                    Ok(
                      scripted_mcp_stream([
                        mcp_http.Status(401),
                        mcp_http.Headers([#("content-type", "text/plain")]),
                        mcp_http.BodyChunk(bit_array.from_string("expired")),
                        mcp_http.Done,
                      ]),
                    )
                  False -> {
                    let seen_auth = option.unwrap(auth, "none")
                    Ok(
                      scripted_mcp_stream([
                        mcp_http.Status(200),
                        mcp_http.Headers([#("content-type", "application/json")]),
                        mcp_http.BodyChunk(bit_array.from_string(
                          "{\"jsonrpc\":\"2.0\",\"id\":"
                          <> id
                          <> ",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\""
                          <> seen_auth
                          <> "\"}]}}",
                        )),
                        mcp_http.Done,
                      ]),
                    )
                  }
                }
            }
        }
    }
  }

  let reg =
    start_registry_with_oauth(
      seam,
      http_starter(mcp_client),
      oauth_http,
      now_s,
      changes,
    )

  let assert Ok(_) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "ha_sf",
        enabled: True,
        transport: mcp_registry.AddHttp(
          url: "https://ha.example.com/api/mcp/assist",
          headers: dict.new(),
          auth_mode: mcp_registry.OAuth,
          oauth: None,
        ),
        timeout_ms: None,
      ),
    )
  let assert Ok(_) = process.receive(changes, 2000)

  let assert Ok(connected) =
    mcp_registry.complete_oauth(
      reg,
      "ha_sf",
      mcp_registry.CompleteOAuthParams(
        expected_url: None,
        client_id: "https://nexus.example.com/oauth/client.json",
        client_secret: None,
        authorization_endpoint: "https://ha.example.com/auth/authorize",
        token_endpoint: "https://ha.example.com/auth/token",
        scopes: "",
        access_token: "tok-1",
        refresh_token: Some("rt-1"),
        token_expires_at: Some(1050),
      ),
    )
  connected.status |> should.equal(mcp_registry.Running)
  let assert Ok(foreign) = process.receive(changes, 2000)
  let assert Ok(mount) = dict.get(foreign, "ha_sf")

  // At now = 980 (< 1050 - 60): uses tok-1 directly with zero refresh calls.
  call_tool_sync(mount.name, "whoami", "{}")
  |> should.equal(tool_provider.ToolOk("Bearer tok-1"))
  process.receive(refresh_count, 100) |> should.equal(Error(Nil))

  // Part A: Advance clock to 995 (>= 1050 - 60) -> proactive single-flight refresh.
  // Launch 4 concurrent tool calls; all 4 coalesce onto ONE refresh request.
  set_now(995)
  let results = process.new_subject()
  list.each([1, 2, 3, 4], fn(_) {
    process.spawn(fn() {
      let res = call_tool_sync(mount.name, "whoami", "{}")
      process.send(results, res)
    })
  })
  // Wait for the single refresh to reach the gate, give sibling callers a
  // brief beat to enqueue onto in_flight, then release.
  let assert Ok(gate) = process.receive(refresh_started, 2000)
  process.sleep(50)
  process.send(gate, Nil)

  // All 4 concurrent callers must succeed with the rotated Bearer tok-2.
  let assert Ok(tool_provider.ToolOk("Bearer tok-2")) =
    process.receive(results, 5000)
  let assert Ok(tool_provider.ToolOk("Bearer tok-2")) =
    process.receive(results, 5000)
  let assert Ok(tool_provider.ToolOk("Bearer tok-2")) =
    process.receive(results, 5000)
  let assert Ok(tool_provider.ToolOk("Bearer tok-2")) =
    process.receive(results, 5000)

  // Strictly ONE refresh_token HTTP POST happened.
  let assert Ok(#(1, refresh_body)) = process.receive(refresh_count, 2000)
  should.be_true(string.contains(refresh_body, "grant_type=refresh_token"))
  should.be_true(string.contains(refresh_body, "refresh_token=rt-1"))
  process.receive(refresh_count, 100) |> should.equal(Error(Nil))

  // Rotated tokens and new expiry (995 + 1800 = 2795) are encrypted & persisted.
  let assert Ok(Some(persisted)) = seam.get_mcp_server_oauth("ha_sf")
  persisted.token_expires_at |> should.equal(Some(2795))
  let assert Some(ct) = persisted.secrets_encrypted
  let assert Ok(pt) = crypto.decrypt(key_bits(), "mcp_server_oauth:ha_sf", ct)
  should.be_true(string.contains(pt, "\"access_token\":\"tok-2\""))
  should.be_true(string.contains(pt, "\"refresh_token\":\"rt-2\""))

  // McpServerInfo reflects the refreshed token_expires_at.
  let assert Ok(info_after) = mcp_registry.get_server(reg, "ha_sf")
  let assert mcp_registry.HttpInfo(oauth: Some(oauth_info), ..) =
    info_after.transport
  oauth_info.token_expires_at |> should.equal(Some(2795))

  // Part B: Reactive 401 refresh (clock still 995, far from 2795 - 60).
  // Server returns 401 for tok-2 -> mcp_http calls auth_provider(True) ->
  // refreshes with rt-2 -> retries POST with tok-3 -> succeeds!
  call_tool_sync(mount.name, "needs_401", "{}")
  |> should.equal(tool_provider.ToolOk("Bearer tok-3"))
  let assert Ok(#(2, refresh_body_2)) = process.receive(refresh_count, 2000)
  should.be_true(string.contains(refresh_body_2, "refresh_token=rt-2"))
}

pub fn http_oauth_invalid_grant_vs_transient_refresh_error_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let changes = process.new_subject()
  let refresh_calls = process.new_subject()

  // First refresh returns transient HTTP 500; second returns invalid_grant.
  let assert Ok(mode_actor) =
    actor.new(1)
    |> actor.on_message(fn(n, reply: process.Subject(Int)) {
      process.send(reply, n)
      actor.continue(n + 1)
    })
    |> actor.start

  let oauth_http = fn(_req: mcp_oauth.HttpRequest) {
    let step = actor.call(mode_actor.data, 2000, fn(r) { r })
    process.send(refresh_calls, step)
    case step {
      1 ->
        Ok(mcp_oauth.HttpResponse(
          status: 500,
          headers: [#("content-type", "text/plain")],
          body: "temporary outage",
        ))
      _ ->
        Ok(mcp_oauth.HttpResponse(
          status: 400,
          headers: [#("content-type", "application/json")],
          body: "{\"error\":\"invalid_grant\",\"error_description\":\"refresh token revoked\"}",
        ))
    }
  }

  let mcp_client = fn(req: mcp_http.HttpRequest) {
    let id = extract_rpc_id(req.body)
    case string.contains(req.body, "\"initialize\"") {
      True ->
        Ok(
          scripted_mcp_stream([
            mcp_http.Status(200),
            mcp_http.Headers([#("content-type", "application/json")]),
            mcp_http.BodyChunk(bit_array.from_string(
              "{\"jsonrpc\":\"2.0\",\"id\":"
              <> id
              <> ",\"result\":{\"protocolVersion\":\""
              <> mcp.protocol_version
              <> "\",\"capabilities\":{}}}",
            )),
            mcp_http.Done,
          ]),
        )
      False ->
        case string.contains(req.body, "\"notifications/initialized\"") {
          True ->
            Ok(
              scripted_mcp_stream([
                mcp_http.Status(202),
                mcp_http.Headers([]),
                mcp_http.Done,
              ]),
            )
          False ->
            case string.contains(req.body, "\"tools/list\"") {
              True ->
                Ok(
                  scripted_mcp_stream([
                    mcp_http.Status(200),
                    mcp_http.Headers([#("content-type", "application/json")]),
                    mcp_http.BodyChunk(bit_array.from_string(
                      "{\"jsonrpc\":\"2.0\",\"id\":"
                      <> id
                      <> ",\"result\":{\"tools\":[{\"name\":\"ping\",\"description\":\"Ping\",\"inputSchema\":{\"type\":\"object\"}}]}}",
                    )),
                    mcp_http.Done,
                  ]),
                )
              False ->
                // Return 401 to trigger reactive refresh.
                Ok(
                  scripted_mcp_stream([
                    mcp_http.Status(401),
                    mcp_http.Headers([#("content-type", "text/plain")]),
                    mcp_http.BodyChunk(bit_array.from_string("unauthorized")),
                    mcp_http.Done,
                  ]),
                )
            }
        }
    }
  }

  let reg =
    start_registry_with_oauth(
      seam,
      http_starter(mcp_client),
      oauth_http,
      fn() { 1000 },
      changes,
    )

  let assert Ok(_) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "ha_ig",
        enabled: True,
        transport: mcp_registry.AddHttp(
          url: "https://ha.example.com/api/mcp/assist",
          headers: dict.new(),
          auth_mode: mcp_registry.OAuth,
          oauth: None,
        ),
        timeout_ms: None,
      ),
    )
  let assert Ok(_) = process.receive(changes, 2000)

  let assert Ok(_) =
    mcp_registry.complete_oauth(
      reg,
      "ha_ig",
      mcp_registry.CompleteOAuthParams(
        expected_url: None,
        client_id: "https://nexus.example.com/oauth/client.json",
        client_secret: None,
        authorization_endpoint: "https://ha.example.com/auth/authorize",
        token_endpoint: "https://ha.example.com/auth/token",
        scopes: "",
        access_token: "tok-1",
        refresh_token: Some("rt-1"),
        token_expires_at: Some(5000),
      ),
    )
  let assert Ok(foreign) = process.receive(changes, 2000)
  let assert Ok(mount) = dict.get(foreign, "ha_ig")

  // 1. Transient HTTP 500 during refresh: tool fails, server stays Running,
  //    tokens remain persisted in store.
  let assert tool_provider.ToolErr(transient_err) =
    call_tool_sync(mount.name, "ping", "{}")
  should.be_true(string.contains(transient_err, "500"))
  let assert Ok(1) = process.receive(refresh_calls, 2000)
  let assert Ok(still_running) = mcp_registry.get_server(reg, "ha_ig")
  still_running.status |> should.equal(mcp_registry.Running)
  // Transient refresh errors must never touch the persisted oauth row.
  let assert Ok(Some(intact_row)) = seam.get_mcp_server_oauth("ha_ig")
  intact_row.token_expires_at |> should.equal(Some(5000))
  let assert Some(intact_ct) = intact_row.secrets_encrypted
  let assert Ok(intact_pt) =
    crypto.decrypt(key_bits(), "mcp_server_oauth:ha_ig", intact_ct)
  should.be_true(string.contains(intact_pt, "\"access_token\":\"tok-1\""))
  should.be_true(string.contains(intact_pt, "\"refresh_token\":\"rt-1\""))

  // 2. invalid_grant during refresh: tool returns NeedsAuth error, server
  //    transitions to NeedsAuth, stays mounted in ForeignServers, and clears tokens.
  let assert tool_provider.ToolErr(ig_err) =
    call_tool_sync(mount.name, "ping", "{}")
  should.be_true(string.contains(
    ig_err,
    "requires OAuth re-authorization in Settings → MCP",
  ))
  let assert Ok(2) = process.receive(refresh_calls, 2000)

  let assert Ok(needs_auth_info) = mcp_registry.get_server(reg, "ha_ig")
  needs_auth_info.status |> should.equal(mcp_registry.NeedsAuth)
  dict.has_key(mcp_registry.foreign_servers(reg), "ha_ig") |> should.be_true

  // Stored tokens were cleared so restart also boots into NeedsAuth.
  let assert Ok(Some(cleared_row)) = seam.get_mcp_server_oauth("ha_ig")
  cleared_row.token_expires_at |> should.equal(None)
  cleared_row.secrets_encrypted |> should.equal(None)

  // Subsequent tool call fails fast with NeedsAuth WITHOUT hitting token endpoint.
  let assert tool_provider.ToolErr(again_err) =
    call_tool_sync(mount.name, "ping", "{}")
  should.be_true(string.contains(
    again_err,
    "requires OAuth re-authorization in Settings → MCP",
  ))
  process.receive(refresh_calls, 100) |> should.equal(Error(Nil))
}

pub fn http_oauth_switch_mode_or_transport_deletes_oauth_row_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let seen = process.new_subject()
  let changes = process.new_subject()
  let reg =
    start_registry_with_oauth(
      seam,
      fake_starter("[]", seen),
      unused_oauth_http,
      fn() { 1000 },
      changes,
    )

  // Part A: Switch HTTP OAuth -> HTTP StaticHeaders deletes mcp_server_oauth.
  let assert Ok(_) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "switch_mode",
        enabled: False,
        transport: mcp_registry.AddHttp(
          url: "https://ha.example.com/api/mcp/assist",
          headers: dict.new(),
          auth_mode: mcp_registry.OAuth,
          oauth: Some(mcp_registry.OAuthConfigAdd(
            client_id: Some("cid-1"),
            client_secret: Some("sec-1"),
            scopes: "read",
          )),
        ),
        timeout_ms: None,
      ),
    )
  let assert Ok(Some(_)) = seam.get_mcp_server_oauth("switch_mode")

  let assert Ok(as_headers) =
    mcp_registry.update_server(
      reg,
      "switch_mode",
      mcp_registry.UpdateParams(
        enabled: False,
        transport: mcp_registry.UpdateHttp(
          url: "https://ha.example.com/api/mcp/assist",
          header_updates: dict.from_list([#("Authorization", "Bearer static")]),
          clear_headers: [],
          auth_mode: mcp_registry.StaticHeaders,
          oauth: None,
        ),
        timeout_ms: None,
        expected_transport: Some(mcp_registry.HttpTransport),
      ),
    )
  as_headers.transport
  |> should.equal(mcp_registry.HttpInfo(
    url: "https://ha.example.com/api/mcp/assist",
    configured_header_names: ["Authorization"],
    auth_mode: mcp_registry.StaticHeaders,
    oauth: None,
  ))
  let assert Ok(None) = seam.get_mcp_server_oauth("switch_mode")

  // Part B: Switch HTTP OAuth -> Stdio deletes mcp_server_oauth.
  let assert Ok(_) =
    mcp_registry.add_server(
      reg,
      mcp_registry.AddParams(
        name: "switch_transport",
        enabled: False,
        transport: mcp_registry.AddHttp(
          url: "https://ha.example.com/api/mcp/assist",
          headers: dict.new(),
          auth_mode: mcp_registry.OAuth,
          oauth: Some(mcp_registry.OAuthConfigAdd(
            client_id: Some("cid-2"),
            client_secret: Some("sec-2"),
            scopes: "",
          )),
        ),
        timeout_ms: None,
      ),
    )
  let assert Ok(Some(_)) = seam.get_mcp_server_oauth("switch_transport")

  let assert Ok(as_stdio) =
    mcp_registry.update_server(
      reg,
      "switch_transport",
      mcp_registry.UpdateParams(
        enabled: False,
        transport: mcp_registry.UpdateStdio(
          command: "./local-mcp",
          args: [],
          env_updates: dict.new(),
          clear_env: [],
        ),
        timeout_ms: None,
        expected_transport: Some(mcp_registry.HttpTransport),
      ),
    )
  as_stdio.transport
  |> should.equal(
    mcp_registry.StdioInfo(
      command: "./local-mcp",
      args: [],
      configured_env_keys: [],
    ),
  )
  let assert Ok(None) = seam.get_mcp_server_oauth("switch_transport")
}

pub fn http_oauth_boot_hydration_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let changes = process.new_subject()

  let seed_server = fn(name: String) {
    let assert Ok(Nil) =
      seam.upsert_mcp_server(store.StoredMcpServer(
        name: name,
        enabled: True,
        transport: "http",
        auth_mode: "oauth",
        command: None,
        args_json: "[]",
        env_encrypted: None,
        url: Some("https://" <> name <> ".example.com/mcp"),
        headers_encrypted: None,
        timeout_ms: None,
        key_version: 1,
        created_at: 1000,
        updated_at: 1000,
      ))
    Nil
  }

  // 1. Valid tokens -> boots Running
  seed_server("oauth_ok")
  let assert Ok(Some(ok_ct)) =
    mcp_registry.encrypt_oauth_secrets(
      key_bits(),
      "oauth_ok",
      mcp_registry.OAuthSecrets(
        access_token: Some("boot-tok"),
        refresh_token: Some("boot-rt"),
        client_secret: None,
      ),
    )
  let assert Ok(Nil) =
    seam.upsert_mcp_server_oauth(store.StoredMcpServerOAuth(
      mcp_server_name: "oauth_ok",
      client_id: Some("https://nexus.example.com/oauth/client.json"),
      authorization_endpoint: Some("https://oauth_ok.example.com/authorize"),
      token_endpoint: Some("https://oauth_ok.example.com/token"),
      scopes: "",
      secrets_encrypted: Some(ok_ct),
      token_expires_at: Some(5000),
      key_version: 1,
      updated_at: 1000,
    ))

  // 2. Missing mcp_server_oauth row -> boots NeedsAuth, stays mounted
  seed_server("oauth_missing")

  // 3. Expired token + revoked refresh token -> invalid_grant during boot probe -> NeedsAuth
  seed_server("oauth_revoked")
  let assert Ok(Some(rev_ct)) =
    mcp_registry.encrypt_oauth_secrets(
      key_bits(),
      "oauth_revoked",
      mcp_registry.OAuthSecrets(
        access_token: Some("expired-tok"),
        refresh_token: Some("revoked-rt"),
        client_secret: None,
      ),
    )
  let assert Ok(Nil) =
    seam.upsert_mcp_server_oauth(store.StoredMcpServerOAuth(
      mcp_server_name: "oauth_revoked",
      client_id: Some("https://nexus.example.com/oauth/client.json"),
      authorization_endpoint: Some(
        "https://oauth_revoked.example.com/authorize",
      ),
      token_endpoint: Some("https://oauth_revoked.example.com/token"),
      scopes: "",
      secrets_encrypted: Some(rev_ct),
      token_expires_at: Some(900),
      key_version: 1,
      updated_at: 1000,
    ))

  // 4. Corrupted ciphertext -> boots Errored, not mounted
  seed_server("oauth_corrupt")
  let assert Ok(Nil) =
    seam.upsert_mcp_server_oauth(store.StoredMcpServerOAuth(
      mcp_server_name: "oauth_corrupt",
      client_id: Some("cid"),
      authorization_endpoint: None,
      token_endpoint: None,
      scopes: "",
      secrets_encrypted: Some(<<1, 2, 3, 4>>),
      token_expires_at: None,
      key_version: 1,
      updated_at: 1000,
    ))

  let oauth_http = fn(_req: mcp_oauth.HttpRequest) {
    Ok(mcp_oauth.HttpResponse(
      status: 400,
      headers: [#("content-type", "application/json")],
      body: "{\"error\":\"invalid_grant\",\"error_description\":\"revoked\"}",
    ))
  }

  let mcp_client = fn(req: mcp_http.HttpRequest) {
    let id = extract_rpc_id(req.body)
    case string.contains(req.body, "\"initialize\"") {
      True ->
        Ok(
          scripted_mcp_stream([
            mcp_http.Status(200),
            mcp_http.Headers([#("content-type", "application/json")]),
            mcp_http.BodyChunk(bit_array.from_string(
              "{\"jsonrpc\":\"2.0\",\"id\":"
              <> id
              <> ",\"result\":{\"protocolVersion\":\""
              <> mcp.protocol_version
              <> "\",\"capabilities\":{}}}",
            )),
            mcp_http.Done,
          ]),
        )
      False ->
        case string.contains(req.body, "\"notifications/initialized\"") {
          True ->
            Ok(
              scripted_mcp_stream([
                mcp_http.Status(202),
                mcp_http.Headers([]),
                mcp_http.Done,
              ]),
            )
          False ->
            Ok(
              scripted_mcp_stream([
                mcp_http.Status(200),
                mcp_http.Headers([#("content-type", "application/json")]),
                mcp_http.BodyChunk(bit_array.from_string(
                  "{\"jsonrpc\":\"2.0\",\"id\":"
                  <> id
                  <> ",\"result\":{\"tools\":[{\"name\":\"ok_tool\",\"description\":\"OK\",\"inputSchema\":{\"type\":\"object\"}}]}}",
                )),
                mcp_http.Done,
              ]),
            )
        }
    }
  }

  let reg =
    start_registry_with_oauth(
      seam,
      http_starter(mcp_client),
      oauth_http,
      fn() { 1000 },
      changes,
    )

  let assert Ok(ok_info) = mcp_registry.get_server(reg, "oauth_ok")
  ok_info.status |> should.equal(mcp_registry.Running)
  list.map(ok_info.tools, fn(t) { t.name }) |> should.equal(["ok_tool"])

  let assert Ok(missing_info) = mcp_registry.get_server(reg, "oauth_missing")
  missing_info.status |> should.equal(mcp_registry.NeedsAuth)

  let assert Ok(revoked_info) = mcp_registry.get_server(reg, "oauth_revoked")
  revoked_info.status |> should.equal(mcp_registry.NeedsAuth)

  let assert Ok(corrupt_info) = mcp_registry.get_server(reg, "oauth_corrupt")
  case corrupt_info.status {
    mcp_registry.Errored(_) -> Nil
    _ -> should.fail()
  }

  // ForeignServers mounts Running + NeedsAuth servers, but not Errored/failed-decrypt.
  let foreign = mcp_registry.foreign_servers(reg)
  dict.has_key(foreign, "oauth_ok") |> should.be_true
  dict.has_key(foreign, "oauth_missing") |> should.be_true
  dict.has_key(foreign, "oauth_revoked") |> should.be_true
  dict.has_key(foreign, "oauth_corrupt") |> should.be_false
}
