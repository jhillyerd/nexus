//// DB-backed MCP server registry and dynamic supervision
//// (`docs/plans/completed/plugin-config.md`, Phase 4).
////
//// Owns the persisted `mcp_server` rows, AES-256-GCM env encryption/decryption
//// (AAD = `"mcp_server:" <> name`), validation, dynamic `mcp_sup`
//// (`factory_supervisor`) actor lifecycle, masked metadata reads for Settings,
//// and the live `Dict(String, tools.ForeignServer)` projection consumed by
//// `bot_registry` and `thread_registry`.
////
//// Boot posture:
//// - An invalid `NEXUS_ENCRYPTION_KEY` or unreachable store fails boot loudly
////   (matching `provider_registry` and `plugin_registry`).
//// - Individual enabled MCP server rows that fail decryption, validation,
////   actor startup, or `ListTools` probe are logged loudly and placed in
////   `Errored(reason)` rather than bricking boot, so the operator can open
////   Settings → MCP to fix, restart, or disable them.
//// - Enabled servers whose adapter actor started remain mounted in the
////   `ForeignServer` map even when their boot probe failed, preserving
////   hydration of frozen threads without contacting the server.
//// - Disabled rows are not decrypted at boot.

import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process.{type Name, type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/factory_supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string
import nexus/config.{type Config}
import nexus/store.{type Store, type StoredMcpServer, StoredMcpServer}
import nexus/support/crypto
import nexus/support/log
import nexus/support/rescue
import nexus/support/timing
import nexus/tools
import nexus/tools/mcp
import nexus/tools/mcp_adapter
import nexus/tools/plugin
import nexus/tools/tool_provider.{type ToolDef}

// Worst-case synchronous mutation: stop (2s) + adapter initialiser (5s) +
// boot probe (10s in production) + store/crypto work ≈ 17s; keep headroom
// above that so caller `actor.call` never times out on a slow live probe.
const call_timeout_ms = 30_000

const boot_ask_ms = 10_000

const stop_timeout_ms = 2000

/// Argument passed to the `mcp_sup` factory supervisor when starting one
/// MCP adapter actor under its pre-minted registered name.
pub type ChildArgument {
  ChildArgument(
    server: mcp.McpServer,
    name: Name(tool_provider.Msg),
    deadline_ms: Int,
    on_start: fn(Pid, Subject(mcp_adapter.Msg)) -> Nil,
  )
}

pub type Factory =
  factory_supervisor.Supervisor(ChildArgument, Subject(mcp_adapter.Msg))

/// Builder for the dynamic `mcp_sup` factory supervisor. Uses `Transient`
/// restarts so an unexpected crash restarts the adapter actor under the same
/// registered `Name`, while an intentional `mcp_adapter.stop` (disable, edit,
/// or delete) exits normally and stays stopped.
pub fn factory_builder(
  name: Name(
    factory_supervisor.Message(ChildArgument, Subject(mcp_adapter.Msg)),
  ),
) -> factory_supervisor.Builder(ChildArgument, Subject(mcp_adapter.Msg)) {
  factory_builder_with_starter(name, fn(arg) {
    mcp_adapter.start(
      server: arg.server,
      name: arg.name,
      deadline_ms: arg.deadline_ms,
    )
  })
}

/// Test seam: build a factory supervisor with an injected adapter starter
/// (e.g. `mcp_adapter.start_probing` over a fake transport).
pub fn factory_builder_with_starter(
  name: Name(
    factory_supervisor.Message(ChildArgument, Subject(mcp_adapter.Msg)),
  ),
  starter: fn(ChildArgument) -> actor.StartResult(Subject(mcp_adapter.Msg)),
) -> factory_supervisor.Builder(ChildArgument, Subject(mcp_adapter.Msg)) {
  factory_supervisor.worker_child(fn(arg: ChildArgument) {
    case starter(arg) {
      Ok(started) -> {
        let _ = rescue.rescue(fn() { arg.on_start(started.pid, started.data) })
        Ok(started)
      }
      Error(err) -> Error(err)
    }
  })
  |> factory_supervisor.restart_strategy(supervision.Transient)
  |> factory_supervisor.restart_tolerance(intensity: 10, period: 60)
  |> factory_supervisor.named(name)
}

/// Runtime lifecycle status of a configured MCP server.
pub type ServerStatus {
  Disabled
  Running
  Errored(reason: String)
}

/// Masked metadata for one MCP server — safe for Settings UI and logs.
/// Never carries plaintext env values; `configured_env_keys` lists the keys
/// of stored environment variables only.
pub type McpServerInfo {
  McpServerInfo(
    name: String,
    enabled: Bool,
    status: ServerStatus,
    command: String,
    args: List(String),
    configured_env_keys: List(String),
    timeout_ms: Option(Int),
    tools: List(ToolDef),
  )
}

/// Mutation payload for `Add`.
pub type AddParams {
  AddParams(
    name: String,
    enabled: Bool,
    command: String,
    args: List(String),
    env: Dict(String, String),
    timeout_ms: Option(Int),
  )
}

/// Mutation payload for `Update`:
/// - `env_updates`: env keys to set/overwrite (merged into existing stored env).
/// - `clear_env`: env keys to explicitly remove.
pub type UpdateParams {
  UpdateParams(
    enabled: Bool,
    command: String,
    args: List(String),
    env_updates: Dict(String, String),
    clear_env: List(String),
    timeout_ms: Option(Int),
  )
}

/// Closed error vocabulary for callers (Settings UI). Fixed/sanitized strings
/// only — never env values or raw ciphertext.
pub type RegistryError {
  Unknown
  AlreadyExists
  ValidationError(String)
  DecryptFailed
  KeyOperationFailed
  StoreFailed(String)
  StartFailed(String)
}

/// Human-readable description of a registry error.
pub fn describe(error: RegistryError) -> String {
  case error {
    Unknown -> "unknown MCP server"
    AlreadyExists -> "an MCP server with that name already exists"
    ValidationError(reason) -> reason
    DecryptFailed -> crypto.describe(crypto.AuthenticationFailed)
    KeyOperationFailed -> "MCP server env encryption failed"
    StoreFailed(reason) -> reason
    StartFailed(reason) -> reason
  }
}

pub type Msg {
  /// All configured MCP servers as masked metadata, ordered by name.
  List(reply: Subject(List(McpServerInfo)))
  /// One configured MCP server as masked metadata.
  Get(name: String, reply: Subject(Result(McpServerInfo, RegistryError)))
  /// Current mounted `ForeignServer` projection (enabled servers with a live actor).
  ForeignServers(reply: Subject(Dict(String, tools.ForeignServer)))
  /// Validate, encrypt, persist, start (if enabled), and notify subscribers.
  Add(params: AddParams, reply: Subject(Result(McpServerInfo, RegistryError)))
  /// Validate, merge/encrypt env, persist, reconcile actor, and notify subscribers.
  Update(
    name: String,
    params: UpdateParams,
    reply: Subject(Result(McpServerInfo, RegistryError)),
  )
  /// Toggle enabled state while preserving existing command, args, and env.
  SetEnabled(
    name: String,
    enabled: Bool,
    reply: Subject(Result(McpServerInfo, RegistryError)),
  )
  /// Hard delete from Postgres, stop running actor, and notify subscribers.
  Delete(name: String, reply: Subject(Result(Nil, RegistryError)))
  /// Internal: fired by `mcp_sup` on every actor start/restart so
  /// `rec.running` never holds a stale `(pid, subject)` after a `Transient`
  /// crash-restart.
  ActorStarted(name: String, pid: Pid, subject: Subject(mcp_adapter.Msg))
}

type RunningActor {
  RunningActor(pid: Pid, subject: Subject(mcp_adapter.Msg), timeout_ms: Int)
}

type ServerRecord {
  ServerRecord(
    row: StoredMcpServer,
    proc_name: Name(tool_provider.Msg),
    args: List(String),
    configured_env_keys: List(String),
    status: ServerStatus,
    tools: List(ToolDef),
    running: Option(RunningActor),
  )
}

type State {
  State(
    cfg: Config,
    key: BitArray,
    factory: Factory,
    store: Store,
    self: Subject(Msg),
    records: Dict(String, ServerRecord),
    probe_timeout_ms: Int,
    on_change: fn(Dict(String, tools.ForeignServer)) -> Nil,
  )
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/// Start the MCP server registry with production boot probe timeout.
pub fn start(
  cfg: Config,
  factory: Factory,
  persistence: Store,
  name: Name(Msg),
  on_change: fn(Dict(String, tools.ForeignServer)) -> Nil,
) -> actor.StartResult(Subject(Msg)) {
  start_with_probe_timeout(
    cfg,
    factory,
    persistence,
    name,
    boot_ask_ms,
    on_change,
  )
}

/// Test seam: start the MCP registry with a configurable `ListTools` probe
/// timeout so offline tests do not wait 10 seconds on degraded servers.
pub fn start_with_probe_timeout(
  cfg: Config,
  factory: Factory,
  persistence: Store,
  name: Name(Msg),
  probe_timeout_ms: Int,
  on_change: fn(Dict(String, tools.ForeignServer)) -> Nil,
) -> actor.StartResult(Subject(Msg)) {
  let init_budget_ms = 10_000 + probe_timeout_ms + 2000
  actor.new_with_initialiser(init_budget_ms, fn(self) {
    case crypto.decode_key(cfg.encryption_key) {
      Error(error) -> Error(crypto.describe(error))
      Ok(key) ->
        case persistence.list_mcp_servers() {
          Error(error) -> Error("mcp_server store unreachable: " <> error)
          Ok(rows) -> {
            let #(records, to_probe) = boot_all(cfg, key, factory, self, rows)
            let probed_records =
              probe_boot_servers(records, to_probe, probe_timeout_ms)
            actor.initialised(State(
              cfg: cfg,
              key: key,
              factory: factory,
              store: persistence,
              self: self,
              records: probed_records,
              probe_timeout_ms: probe_timeout_ms,
              on_change: on_change,
            ))
            |> actor.returning(self)
            |> actor.selecting(process.new_selector() |> process.select(self))
            |> Ok
          }
        }
    }
  })
  |> actor.on_message(handle)
  |> actor.named(name)
  |> actor.start
}

/// List all configured MCP servers with masked metadata, ordered by name.
pub fn list_servers(registry: Subject(Msg)) -> List(McpServerInfo) {
  actor.call(registry, call_timeout_ms, List)
}

/// Fetch masked metadata for one MCP server.
pub fn get_server(
  registry: Subject(Msg),
  name: String,
) -> Result(McpServerInfo, RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) { Get(name, reply) })
}

/// Current mounted `ForeignServer` projection.
pub fn foreign_servers(
  registry: Subject(Msg),
) -> Dict(String, tools.ForeignServer) {
  actor.call(registry, call_timeout_ms, ForeignServers)
}

/// Add a new MCP server.
pub fn add_server(
  registry: Subject(Msg),
  params: AddParams,
) -> Result(McpServerInfo, RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) { Add(params, reply) })
}

/// Update an existing MCP server's configuration.
pub fn update_server(
  registry: Subject(Msg),
  name: String,
  params: UpdateParams,
) -> Result(McpServerInfo, RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) {
    Update(name, params, reply)
  })
}

/// Toggle an MCP server's enabled state.
pub fn set_enabled(
  registry: Subject(Msg),
  name: String,
  enabled: Bool,
) -> Result(McpServerInfo, RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) {
    SetEnabled(name, enabled, reply)
  })
}

/// Delete an MCP server.
pub fn delete_server(
  registry: Subject(Msg),
  name: String,
) -> Result(Nil, RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) { Delete(name, reply) })
}

// ---------------------------------------------------------------------------
// Message loop
// ---------------------------------------------------------------------------

fn handle(state: State, msg: Msg) -> actor.Next(State, Msg) {
  case msg {
    List(reply) -> {
      let infos =
        state.records
        |> dict.values
        |> list.sort(fn(a, b) { string.compare(a.row.name, b.row.name) })
        |> list.map(fn(rec) { to_info(state.key, rec) })
      process.send(reply, infos)
      actor.continue(state)
    }

    Get(name, reply) -> {
      let res = case dict.get(state.records, name) {
        Error(Nil) -> Error(Unknown)
        Ok(rec) -> Ok(to_info(state.key, rec))
      }
      process.send(reply, res)
      actor.continue(state)
    }

    ForeignServers(reply) -> {
      process.send(reply, build_foreign_map(state))
      actor.continue(state)
    }

    Add(params, reply) -> {
      let #(next_state, res) = handle_add(state, params)
      process.send(reply, res)
      actor.continue(next_state)
    }

    Update(name, params, reply) -> {
      let #(next_state, res) = handle_update(state, name, params)
      process.send(reply, res)
      actor.continue(next_state)
    }

    SetEnabled(name, enabled, reply) -> {
      let #(next_state, res) = handle_set_enabled(state, name, enabled)
      process.send(reply, res)
      actor.continue(next_state)
    }

    Delete(name, reply) -> {
      let #(next_state, res) = handle_delete(state, name)
      process.send(reply, res)
      actor.continue(next_state)
    }

    ActorStarted(name, pid, subject) ->
      case dict.get(state.records, name) {
        Ok(ServerRecord(running: Some(running), ..) as rec) -> {
          let updated =
            ServerRecord(
              ..rec,
              running: Some(RunningActor(..running, pid: pid, subject: subject)),
            )
          actor.continue(
            State(..state, records: dict.insert(state.records, name, updated)),
          )
        }
        _ -> actor.continue(state)
      }
  }
}

// ---------------------------------------------------------------------------
// Boot hydration
// ---------------------------------------------------------------------------

fn boot_all(
  cfg: Config,
  key: BitArray,
  factory: Factory,
  self: Subject(Msg),
  rows: List(StoredMcpServer),
) -> #(Dict(String, ServerRecord), List(#(String, Name(tool_provider.Msg)))) {
  list.fold(rows, #(dict.new(), []), fn(acc, row) {
    let #(recs, to_probe) = acc
    let proc_name = tool_provider.name(row.name)
    let parsed_args = parse_string_list(row.args_json)
    case row.enabled {
      False -> {
        let args = result.unwrap(parsed_args, [])
        let rec =
          ServerRecord(
            row: row,
            proc_name: proc_name,
            args: args,
            configured_env_keys: [],
            status: Disabled,
            tools: [],
            running: None,
          )
        #(dict.insert(recs, row.name, rec), to_probe)
      }
      True ->
        case
          boot_enabled_row(cfg, key, factory, self, row, proc_name, parsed_args)
        {
          Ok(rec) -> #(dict.insert(recs, row.name, rec), [
            #(row.name, proc_name),
            ..to_probe
          ])
          Error(#(reason, args, env_keys)) -> {
            log.error("mcp_registry", "enabled MCP server failed at boot", [
              log.str("server", row.name),
              log.str("error", reason),
            ])
            let rec =
              ServerRecord(
                row: row,
                proc_name: proc_name,
                args: args,
                configured_env_keys: env_keys,
                status: Errored(reason),
                tools: [],
                running: None,
              )
            #(dict.insert(recs, row.name, rec), to_probe)
          }
        }
    }
  })
}

fn boot_enabled_row(
  cfg: Config,
  key: BitArray,
  factory: Factory,
  self: Subject(Msg),
  row: StoredMcpServer,
  proc_name: Name(tool_provider.Msg),
  parsed_args: Result(List(String), Nil),
) -> Result(ServerRecord, #(String, List(String), List(String))) {
  let args = result.unwrap(parsed_args, [])
  use Nil <- result.try(
    validate_name(row.name)
    |> result.map_error(fn(r) { #(r, args, []) }),
  )
  use args <- result.try(
    parsed_args
    |> result.replace_error(#("stored args_json is invalid JSON", [], [])),
  )
  use Nil <- result.try(case row.transport {
    "stdio" -> Ok(Nil)
    "http" -> Error(#("HTTP MCP transport is not supported yet", args, []))
    other -> Error(#("unsupported MCP transport: " <> other, args, []))
  })
  use env_dict <- result.try(
    decrypt_env(key, row.name, row.env_encrypted)
    |> result.map_error(fn(r) { #(r, args, []) }),
  )
  let env_keys = sorted_keys(env_dict)
  use server <- result.try(
    validate_server_config(
      row.name,
      option.unwrap(row.command, ""),
      args,
      env_dict,
      row.timeout_ms,
    )
    |> result.map_error(fn(r) { #(r, args, env_keys) }),
  )
  let deadline_ms = option.unwrap(server.timeout_ms, cfg.plugin_timeout_ms)
  use running <- result.try(
    start_adapter_only(factory, self, server, proc_name, deadline_ms)
    |> result.map_error(fn(r) { #(r, args, env_keys) }),
  )
  Ok(ServerRecord(
    row: row,
    proc_name: proc_name,
    args: args,
    configured_env_keys: env_keys,
    status: Running,
    tools: [],
    running: Some(running),
  ))
}

fn probe_boot_servers(
  records: Dict(String, ServerRecord),
  to_probe: List(#(String, Name(tool_provider.Msg))),
  probe_timeout_ms: Int,
) -> Dict(String, ServerRecord) {
  case to_probe {
    [] -> records
    entries -> {
      let reply = process.new_subject()
      list.each(entries, fn(e) {
        let #(name, proc_name) = e
        process.spawn_unlinked(fn() {
          let outcome = tool_provider.list_tools(proc_name, probe_timeout_ms)
          process.send(reply, #(name, outcome))
        })
      })
      let outcomes =
        collect_outcomes(
          reply,
          list.length(entries),
          probe_timeout_ms + 2000,
          dict.new(),
        )
      list.fold(entries, records, fn(acc, e) {
        let #(name, _proc_name) = e
        case dict.get(acc, name) {
          Error(Nil) -> acc
          Ok(rec) ->
            case dict.get(outcomes, name) {
              Ok(Ok(defs)) ->
                dict.insert(
                  acc,
                  name,
                  ServerRecord(..rec, status: Running, tools: defs),
                )
              other -> {
                let reason = case other {
                  Ok(Error(r)) -> r
                  _ -> "no probe reply within the boot budget"
                }
                log.warn("mcp", "catalog probe failed", [
                  log.str("server", name),
                  log.str("reason", reason),
                ])
                dict.insert(
                  acc,
                  name,
                  ServerRecord(..rec, status: Errored(reason), tools: []),
                )
              }
            }
        }
      })
    }
  }
}

fn collect_outcomes(
  reply: Subject(#(String, Result(List(ToolDef), String))),
  remaining: Int,
  deadline_ms: Int,
  acc: Dict(String, Result(List(ToolDef), String)),
) -> Dict(String, Result(List(ToolDef), String)) {
  case remaining {
    0 -> acc
    _ ->
      case process.receive(reply, deadline_ms) {
        Ok(#(server, outcome)) ->
          collect_outcomes(
            reply,
            remaining - 1,
            deadline_ms,
            dict.insert(acc, server, outcome),
          )
        Error(Nil) -> acc
      }
  }
}

// ---------------------------------------------------------------------------
// Live mutations
// ---------------------------------------------------------------------------

fn handle_add(
  state: State,
  params: AddParams,
) -> #(State, Result(McpServerInfo, RegistryError)) {
  let name = string.trim(params.name)
  case validate_name(name) {
    Error(reason) -> #(state, Error(ValidationError(reason)))
    Ok(Nil) ->
      case dict.has_key(state.records, name) {
        True -> #(state, Error(AlreadyExists))
        False ->
          case
            validate_server_config(
              name,
              params.command,
              params.args,
              params.env,
              params.timeout_ms,
            )
          {
            Error(reason) -> #(state, Error(ValidationError(reason)))
            Ok(server) ->
              case encrypt_env(state.key, name, params.env) {
                Error(err) -> #(state, Error(err))
                Ok(env_encrypted) -> {
                  let #(cmd, args) = case server.transport {
                    mcp.Stdio(command:, args:, ..) -> #(command, args)
                    mcp.Http(..) ->
                      panic as "HTTP transport cannot be persisted yet"
                  }
                  let now = timing.wall_now_s()
                  let row =
                    StoredMcpServer(
                      name: name,
                      enabled: params.enabled,
                      transport: "stdio",
                      command: Some(cmd),
                      args_json: encode_string_list(args),
                      env_encrypted: env_encrypted,
                      url: None,
                      headers_encrypted: None,
                      timeout_ms: server.timeout_ms,
                      key_version: 1,
                      created_at: now,
                      updated_at: now,
                    )
                  case state.store.upsert_mcp_server(row) {
                    Error(err) -> #(state, Error(StoreFailed(err)))
                    Ok(Nil) -> {
                      let proc_name = tool_provider.name(name)
                      let env_keys = sorted_keys(params.env)
                      let rec =
                        reconcile_after_persist(
                          state,
                          row,
                          proc_name,
                          server,
                          env_keys,
                          None,
                        )
                      let next_state =
                        State(
                          ..state,
                          records: dict.insert(state.records, name, rec),
                        )
                      notify_change(next_state)
                      #(next_state, Ok(to_info(next_state.key, rec)))
                    }
                  }
                }
              }
          }
      }
  }
}

fn handle_update(
  state: State,
  name: String,
  params: UpdateParams,
) -> #(State, Result(McpServerInfo, RegistryError)) {
  case dict.get(state.records, name) {
    Error(Nil) -> #(state, Error(Unknown))
    Ok(rec) ->
      case rec.row.transport {
        "stdio" -> handle_stdio_update(state, name, rec, params)
        "http" -> #(
          state,
          Error(ValidationError("HTTP MCP transport is not supported yet")),
        )
        other -> #(
          state,
          Error(ValidationError("unsupported MCP transport: " <> other)),
        )
      }
  }
}

fn handle_stdio_update(
  state: State,
  name: String,
  rec: ServerRecord,
  params: UpdateParams,
) -> #(State, Result(McpServerInfo, RegistryError)) {
  let existing_env_res = decrypt_env(state.key, name, rec.row.env_encrypted)
  let merged_env_res = case existing_env_res {
    Ok(existing) -> {
      let after_clear =
        list.fold(params.clear_env, existing, fn(acc, k) { dict.delete(acc, k) })
      let merged =
        dict.fold(params.env_updates, after_clear, fn(acc, k, v) {
          dict.insert(acc, k, v)
        })
      Ok(merged)
    }
    Error(_) ->
      // Undecryptable existing envelope: allow recovery when disabling or
      // replacing without relying on old keys.
      case params.enabled {
        False -> Ok(params.env_updates)
        True -> Error(DecryptFailed)
      }
  }
  case merged_env_res {
    Error(err) -> #(state, Error(err))
    Ok(merged_env) ->
      case
        validate_server_config(
          name,
          params.command,
          params.args,
          merged_env,
          params.timeout_ms,
        )
      {
        Error(reason) -> #(state, Error(ValidationError(reason)))
        Ok(server) ->
          case encrypt_env(state.key, name, merged_env) {
            Error(err) -> #(state, Error(err))
            Ok(env_encrypted) -> {
              let #(cmd, args) = case server.transport {
                mcp.Stdio(command:, args:, ..) -> #(command, args)
                mcp.Http(..) -> panic as "HTTP transport cannot be persisted yet"
              }
              let new_row =
                StoredMcpServer(
                  ..rec.row,
                  enabled: params.enabled,
                  transport: "stdio",
                  command: Some(cmd),
                  args_json: encode_string_list(args),
                  env_encrypted: env_encrypted,
                  url: None,
                  headers_encrypted: None,
                  timeout_ms: server.timeout_ms,
                  key_version: 1,
                  updated_at: timing.wall_now_s(),
                )
              case state.store.upsert_mcp_server(new_row) {
                Error(err) -> #(state, Error(StoreFailed(err)))
                Ok(Nil) -> {
                  let env_keys = sorted_keys(merged_env)
                  let updated_rec =
                    reconcile_after_persist(
                      state,
                      new_row,
                      rec.proc_name,
                      server,
                      env_keys,
                      rec.running,
                    )
                  let next_state =
                    State(
                      ..state,
                      records: dict.insert(state.records, name, updated_rec),
                    )
                  notify_change(next_state)
                  #(next_state, Ok(to_info(next_state.key, updated_rec)))
                }
              }
            }
          }
      }
  }
}

fn handle_set_enabled(
  state: State,
  name: String,
  enabled: Bool,
) -> #(State, Result(McpServerInfo, RegistryError)) {
  case dict.get(state.records, name) {
    Error(Nil) -> #(state, Error(Unknown))
    Ok(rec) ->
      case enabled {
        False -> {
          let new_row =
            StoredMcpServer(
              ..rec.row,
              enabled: False,
              updated_at: timing.wall_now_s(),
            )
          case state.store.upsert_mcp_server(new_row) {
            Error(err) -> #(state, Error(StoreFailed(err)))
            Ok(Nil) -> {
              let stopped = case rec.running {
                Some(running) -> stop_actor(running)
                None -> Ok(Nil)
              }
              case stopped {
                Error(reason) -> {
                  log.error(
                    "mcp_registry",
                    "failed to stop MCP actor on disable",
                    [
                      log.str("server", name),
                      log.str("error", reason),
                    ],
                  )
                  let updated_rec =
                    ServerRecord(
                      ..rec,
                      row: new_row,
                      status: Errored(reason),
                      tools: [],
                    )
                  let next_state =
                    State(
                      ..state,
                      records: dict.insert(state.records, name, updated_rec),
                    )
                  #(next_state, Error(StartFailed(reason)))
                }
                Ok(Nil) -> {
                  let updated_rec =
                    ServerRecord(
                      ..rec,
                      row: new_row,
                      status: Disabled,
                      tools: [],
                      running: None,
                    )
                  let next_state =
                    State(
                      ..state,
                      records: dict.insert(state.records, name, updated_rec),
                    )
                  notify_change(next_state)
                  #(next_state, Ok(to_info(next_state.key, updated_rec)))
                }
              }
            }
          }
        }
        True ->
          case rec.row.transport {
            "stdio" ->
              case decrypt_env(state.key, name, rec.row.env_encrypted) {
                Error(_) -> #(state, Error(DecryptFailed))
                Ok(env_dict) ->
                  case
                    validate_server_config(
                      name,
                      option.unwrap(rec.row.command, ""),
                      rec.args,
                      env_dict,
                      rec.row.timeout_ms,
                    )
                  {
                    Error(reason) -> #(state, Error(ValidationError(reason)))
                    Ok(server) -> {
                      let new_row =
                        StoredMcpServer(
                          ..rec.row,
                          enabled: True,
                          updated_at: timing.wall_now_s(),
                        )
                      case state.store.upsert_mcp_server(new_row) {
                        Error(err) -> #(state, Error(StoreFailed(err)))
                        Ok(Nil) -> {
                          let env_keys = sorted_keys(env_dict)
                          let updated_rec =
                            reconcile_after_persist(
                              state,
                              new_row,
                              rec.proc_name,
                              server,
                              env_keys,
                              rec.running,
                            )
                          let next_state =
                            State(
                              ..state,
                              records: dict.insert(
                                state.records,
                                name,
                                updated_rec,
                              ),
                            )
                          notify_change(next_state)
                          #(
                            next_state,
                            Ok(to_info(next_state.key, updated_rec)),
                          )
                        }
                      }
                    }
                  }
              }
            "http" -> #(
              state,
              Error(ValidationError("HTTP MCP transport is not supported yet")),
            )
            other -> #(
              state,
              Error(ValidationError("unsupported MCP transport: " <> other)),
            )
          }
      }
  }
}

fn handle_delete(
  state: State,
  name: String,
) -> #(State, Result(Nil, RegistryError)) {
  case dict.get(state.records, name) {
    Error(Nil) -> #(state, Error(Unknown))
    Ok(rec) ->
      case state.store.delete_mcp_server(name) {
        Error(err) -> #(state, Error(StoreFailed(err)))
        Ok(Nil) -> {
          let stopped = case rec.running {
            Some(running) -> stop_actor(running)
            None -> Ok(Nil)
          }
          case stopped {
            Error(reason) -> {
              log.error("mcp_registry", "failed to stop MCP actor on delete", [
                log.str("server", name),
                log.str("error", reason),
              ])
              let updated_rec =
                ServerRecord(..rec, status: Errored(reason), tools: [])
              let next_state =
                State(
                  ..state,
                  records: dict.insert(state.records, name, updated_rec),
                )
              #(next_state, Error(StartFailed(reason)))
            }
            Ok(Nil) -> {
              let next_state =
                State(..state, records: dict.delete(state.records, name))
              notify_change(next_state)
              #(next_state, Ok(Nil))
            }
          }
        }
      }
  }
}

/// Reconcile the supervised adapter actor after the DB row has been committed.
fn reconcile_after_persist(
  state: State,
  row: StoredMcpServer,
  proc_name: Name(tool_provider.Msg),
  server: mcp.McpServer,
  env_keys: List(String),
  existing_running: Option(RunningActor),
) -> ServerRecord {
  let args = case server.transport {
    mcp.Stdio(args:, ..) -> args
    mcp.Http(..) -> []
  }
  let stop_res = case existing_running {
    Some(running) -> stop_actor(running)
    None -> Ok(Nil)
  }
  case stop_res, row.enabled {
    Error(reason), _ -> {
      log.error("mcp_registry", "failed to stop previous MCP actor", [
        log.str("server", row.name),
        log.str("error", reason),
      ])
      ServerRecord(
        row: row,
        proc_name: proc_name,
        args: args,
        configured_env_keys: env_keys,
        status: Errored(reason),
        tools: [],
        running: existing_running,
      )
    }

    Ok(Nil), False ->
      ServerRecord(
        row: row,
        proc_name: proc_name,
        args: args,
        configured_env_keys: env_keys,
        status: Disabled,
        tools: [],
        running: None,
      )

    Ok(Nil), True -> {
      let deadline_ms =
        option.unwrap(server.timeout_ms, state.cfg.plugin_timeout_ms)
      case
        start_adapter_only(
          state.factory,
          state.self,
          server,
          proc_name,
          deadline_ms,
        )
      {
        Error(reason) -> {
          log.error("mcp_registry", "MCP actor failed to start", [
            log.str("server", row.name),
            log.str("error", reason),
          ])
          ServerRecord(
            row: row,
            proc_name: proc_name,
            args: args,
            configured_env_keys: env_keys,
            status: Errored(reason),
            tools: [],
            running: None,
          )
        }
        Ok(running) ->
          case tool_provider.list_tools(proc_name, state.probe_timeout_ms) {
            Ok(defs) ->
              ServerRecord(
                row: row,
                proc_name: proc_name,
                args: args,
                configured_env_keys: env_keys,
                status: Running,
                tools: defs,
                running: Some(running),
              )
            Error(reason) -> {
              log.warn("mcp", "catalog probe failed", [
                log.str("server", row.name),
                log.str("reason", reason),
              ])
              ServerRecord(
                row: row,
                proc_name: proc_name,
                args: args,
                configured_env_keys: env_keys,
                status: Errored(reason),
                tools: [],
                running: Some(running),
              )
            }
          }
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Actor lifecycle helpers
// ---------------------------------------------------------------------------

fn start_adapter_only(
  factory: Factory,
  self: Subject(Msg),
  server: mcp.McpServer,
  proc_name: Name(tool_provider.Msg),
  deadline_ms: Int,
) -> Result(RunningActor, String) {
  let arg =
    ChildArgument(
      server: server,
      name: proc_name,
      deadline_ms: deadline_ms,
      on_start: fn(pid, subject) {
        process.send(self, ActorStarted(server.name, pid, subject))
      },
    )
  case rescue.rescue(fn() { factory_supervisor.start_child(factory, arg) }) {
    Error(crash) -> Error("mcp_sup start crashed: " <> crash)
    Ok(Error(_)) -> Error("MCP adapter actor failed to start")
    Ok(Ok(started)) ->
      Ok(RunningActor(
        pid: started.pid,
        subject: started.data,
        timeout_ms: deadline_ms,
      ))
  }
}

fn stop_actor(running: RunningActor) -> Result(Nil, String) {
  case process.is_alive(running.pid) {
    False -> Ok(Nil)
    True -> {
      let mon = process.monitor(running.pid)
      let _ = rescue.rescue(fn() { mcp_adapter.stop(running.subject) })
      let selector =
        process.new_selector()
        |> process.select_specific_monitor(mon, fn(_) { Nil })
      case process.selector_receive(selector, stop_timeout_ms) {
        Ok(Nil) -> Ok(Nil)
        Error(Nil) -> {
          process.demonitor_process(mon)
          Error("MCP actor did not stop within timeout")
        }
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Validation, encryption, and projections
// ---------------------------------------------------------------------------

pub fn validate_name(name: String) -> Result(Nil, String) {
  case tool_provider.valid_name(name) {
    False ->
      Error(
        "server name '"
        <> name
        <> "' refused: name must match ^[a-zA-Z0-9_-]+$"
        <> " with no '__' and no leading or trailing '_'",
      )
    True ->
      case plugin.is_compiled_plugin_name(name) {
        True ->
          Error(
            "server name '"
            <> name
            <> "' refused: name collides with compiled-in plugin",
          )
        False -> Ok(Nil)
      }
  }
}

pub fn validate_server_config(
  name: String,
  command: String,
  args: List(String),
  env: Dict(String, String),
  timeout_ms: Option(Int),
) -> Result(mcp.McpServer, String) {
  let cmd = string.trim(command)
  use Nil <- result.try(case cmd == "", string.contains(cmd, "\u{0000}") {
    True, _ -> Error("command must be a non-empty executable path")
    _, True -> Error("command must not contain NUL bytes")
    _, False -> Ok(Nil)
  })
  use Nil <- result.try(
    case list.any(args, fn(arg) { string.contains(arg, "\u{0000}") }) {
      True -> Error("args must not contain NUL bytes")
      False -> Ok(Nil)
    },
  )
  let env_pairs =
    env
    |> dict.to_list
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  use Nil <- result.try(
    case
      list.any(env_pairs, fn(pair) {
        pair.0 == ""
        || string.contains(pair.0, "=")
        || string.contains(pair.0, "\u{0000}")
        || string.contains(pair.1, "\u{0000}")
      })
    {
      True ->
        Error(
          "env keys must be non-empty, contain no '=' and no NUL bytes; "
          <> "values must contain no NUL bytes",
        )
      False -> Ok(Nil)
    },
  )
  use Nil <- result.try(case timeout_ms {
    Some(ms) if ms >= config.plugin_timeout_floor_ms -> Ok(Nil)
    Some(_) ->
      Error(
        "timeout_ms must be >= "
        <> int.to_string(config.plugin_timeout_floor_ms)
        <> " ms",
      )
    None -> Ok(Nil)
  })
  Ok(mcp.McpServer(
    name: name,
    transport: mcp.Stdio(command: cmd, args: args, env: env_pairs),
    timeout_ms: timeout_ms,
  ))
}

fn aad(server_name: String) -> String {
  "mcp_server:" <> server_name
}

fn decrypt_env(
  key: BitArray,
  server_name: String,
  envelope: Option(BitArray),
) -> Result(Dict(String, String), String) {
  case envelope {
    None -> Ok(dict.new())
    Some(bytes) -> {
      use plaintext <- result.try(
        crypto.decrypt(key, aad(server_name), bytes)
        |> result.map_error(crypto.describe),
      )
      parse_string_dict(plaintext)
      |> result.map_error(fn(_) { "decrypted env payload is invalid JSON" })
    }
  }
}

fn encrypt_env(
  key: BitArray,
  server_name: String,
  env: Dict(String, String),
) -> Result(Option(BitArray), RegistryError) {
  case dict.is_empty(env) {
    True -> Ok(None)
    False -> {
      let payload = encode_string_dict(env)
      crypto.encrypt(key, aad(server_name), payload)
      |> result.map(Some)
      |> result.replace_error(KeyOperationFailed)
    }
  }
}

fn parse_string_list(raw: String) -> Result(List(String), Nil) {
  json.parse(raw, decode.list(decode.string))
  |> result.replace_error(Nil)
}

fn encode_string_list(values: List(String)) -> String {
  json.array(values, json.string)
  |> json.to_string
}

fn parse_string_dict(raw: String) -> Result(Dict(String, String), Nil) {
  json.parse(raw, decode.dict(decode.string, decode.string))
  |> result.replace_error(Nil)
}

fn encode_string_dict(values: Dict(String, String)) -> String {
  values
  |> dict.to_list
  |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  |> list.map(fn(pair) { #(pair.0, json.string(pair.1)) })
  |> json.object
  |> json.to_string
}

fn sorted_keys(values: Dict(String, a)) -> List(String) {
  values
  |> dict.keys
  |> list.sort(string.compare)
}

fn to_info(key: BitArray, rec: ServerRecord) -> McpServerInfo {
  // For disabled/errored rows whose env was not decrypted at boot, lazily
  // derive configured env key names (never values) on read; undecryptable
  // envelopes degrade cleanly to [].
  let configured_env_keys = case
    rec.configured_env_keys,
    rec.row.env_encrypted
  {
    [], Some(env) ->
      case decrypt_env(key, rec.row.name, Some(env)) {
        Ok(env_dict) -> sorted_keys(env_dict)
        Error(_) -> []
      }
    keys, _ -> keys
  }
  McpServerInfo(
    name: rec.row.name,
    enabled: rec.row.enabled,
    status: rec.status,
    command: option.unwrap(rec.row.command, ""),
    args: rec.args,
    configured_env_keys: configured_env_keys,
    timeout_ms: rec.row.timeout_ms,
    tools: rec.tools,
  )
}

fn build_foreign_map(state: State) -> Dict(String, tools.ForeignServer) {
  dict.fold(state.records, dict.new(), fn(acc, name, rec) {
    case rec.running {
      Some(running) ->
        dict.insert(
          acc,
          name,
          tools.ForeignServer(
            name: rec.proc_name,
            timeout_ms: running.timeout_ms,
          ),
        )
      None -> acc
    }
  })
}

fn notify_change(state: State) -> Nil {
  let foreign = build_foreign_map(state)
  let _ = rescue.rescue(fn() { state.on_change(foreign) })
  Nil
}
