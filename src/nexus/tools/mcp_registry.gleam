//// DB-backed MCP server registry and dynamic supervision
//// (`docs/plans/completed/plugin-config.md`, Phase 4).
////
//// Owns the persisted `mcp_server` rows (both `stdio` and Streamable `http`
//// transports), AES-256-GCM env/header encryption/decryption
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
import gleam/uri
import nexus/config.{type Config}
import nexus/store.{type Store, type StoredMcpServer, StoredMcpServer}
import nexus/support/crypto
import nexus/support/log
import nexus/support/rescue
import nexus/support/timing
import nexus/tools
import nexus/tools/mcp
import nexus/tools/mcp_adapter
import nexus/tools/mcp_http
import nexus/tools/net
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

/// Masked transport metadata for one MCP server — safe for Settings UI and
/// logs. Never carries plaintext env or header values; only the configured
/// key/header names are exposed.
pub type TransportInfo {
  StdioInfo(
    command: String,
    args: List(String),
    configured_env_keys: List(String),
  )
  HttpInfo(url: String, configured_header_names: List(String))
}

/// Masked metadata for one MCP server — safe for Settings UI and logs.
/// Never carries plaintext env or header values.
pub type McpServerInfo {
  McpServerInfo(
    name: String,
    enabled: Bool,
    status: ServerStatus,
    transport: TransportInfo,
    timeout_ms: Option(Int),
    tools: List(ToolDef),
  )
}

/// Transport-specific creation payload for `Add`.
pub type TransportAdd {
  AddStdio(command: String, args: List(String), env: Dict(String, String))
  AddHttp(url: String, headers: Dict(String, String))
}

/// Mutation payload for `Add`.
pub type AddParams {
  AddParams(
    name: String,
    enabled: Bool,
    transport: TransportAdd,
    timeout_ms: Option(Int),
  )
}

/// Transport-specific update payload for `Update`:
/// - `Stdio`: `env_updates` merges into existing env; `clear_env` removes keys.
/// - `Http`: `header_updates` merges into existing headers (case-insensitive);
///   `clear_headers` removes header names (case-insensitive).
/// Switching transport clears the previous transport's secret column.
pub type TransportUpdate {
  UpdateStdio(
    command: String,
    args: List(String),
    env_updates: Dict(String, String),
    clear_env: List(String),
  )
  UpdateHttp(
    url: String,
    header_updates: Dict(String, String),
    clear_headers: List(String),
  )
}

/// Transport kind discriminator used for optimistic concurrency checks on
/// `Update` so a stale form cannot silently overwrite a server whose transport
/// changed concurrently.
pub type TransportKind {
  StdioTransport
  HttpTransport
}

/// Mutation payload for `Update`.
/// When `expected_transport` is `Some(kind)`, `Update` fails atomically if the
/// stored row's transport no longer matches `kind` (preventing stale forms from
/// accidentally switching transport and clearing the other secret column).
pub type UpdateParams {
  UpdateParams(
    enabled: Bool,
    transport: TransportUpdate,
    timeout_ms: Option(Int),
    expected_transport: Option(TransportKind),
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
    KeyOperationFailed -> "MCP server secret encryption failed"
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
    configured_secret_keys: List(String),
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
            configured_secret_keys: [],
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
          Error(#(reason, args, secret_keys)) -> {
            log.error("mcp_registry", "enabled MCP server failed at boot", [
              log.str("server", row.name),
              log.str("error", reason),
            ])
            let rec =
              ServerRecord(
                row: row,
                proc_name: proc_name,
                args: args,
                configured_secret_keys: secret_keys,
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
  let fallback_args = result.unwrap(parsed_args, [])
  use Nil <- result.try(
    validate_name(row.name)
    |> result.map_error(fn(r) { #(r, fallback_args, []) }),
  )
  use #(server, args, secret_keys) <- result.try(case row.transport {
    "stdio" -> {
      use args <- result.try(
        parsed_args
        |> result.replace_error(#("stored args_json is invalid JSON", [], [])),
      )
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
      Ok(#(server, args, env_keys))
    }
    "http" -> {
      use headers_dict <- result.try(
        decrypt_headers(key, row.name, row.headers_encrypted)
        |> result.map_error(fn(r) { #(r, [], []) }),
      )
      let header_names = sorted_keys(headers_dict)
      use server <- result.try(
        validate_http_config(
          row.name,
          option.unwrap(row.url, ""),
          headers_dict,
          row.timeout_ms,
        )
        |> result.map_error(fn(r) { #(r, [], header_names) }),
      )
      Ok(#(server, [], header_names))
    }
    other -> Error(#("unsupported MCP transport: " <> other, fallback_args, []))
  })
  let deadline_ms = option.unwrap(server.timeout_ms, cfg.plugin_timeout_ms)
  use running <- result.try(
    start_adapter_only(factory, self, server, proc_name, deadline_ms)
    |> result.map_error(fn(r) { #(r, args, secret_keys) }),
  )
  Ok(ServerRecord(
    row: row,
    proc_name: proc_name,
    args: args,
    configured_secret_keys: secret_keys,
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
        False -> {
          let now = timing.wall_now_s()
          let prepared = case params.transport {
            AddStdio(command:, args:, env:) -> {
              use server <- result.try(
                validate_server_config(
                  name,
                  command,
                  args,
                  env,
                  params.timeout_ms,
                )
                |> result.map_error(ValidationError),
              )
              use env_encrypted <- result.try(encrypt_env(state.key, name, env))
              let assert mcp.Stdio(command: cmd, args: clean_args, ..) =
                server.transport
              let row =
                StoredMcpServer(
                  name: name,
                  enabled: params.enabled,
                  transport: "stdio",
                  auth_mode: "headers",
                  command: Some(cmd),
                  args_json: encode_string_list(clean_args),
                  env_encrypted: env_encrypted,
                  url: None,
                  headers_encrypted: None,
                  timeout_ms: server.timeout_ms,
                  key_version: 1,
                  created_at: now,
                  updated_at: now,
                )
              Ok(#(server, row, sorted_keys(env)))
            }
            AddHttp(url:, headers:) -> {
              use server <- result.try(
                validate_http_config(name, url, headers, params.timeout_ms)
                |> result.map_error(ValidationError),
              )
              use headers_encrypted <- result.try(encrypt_headers(
                state.key,
                name,
                headers,
              ))
              let assert mcp.Http(url: clean_url, ..) = server.transport
              let row =
                StoredMcpServer(
                  name: name,
                  enabled: params.enabled,
                  transport: "http",
                  auth_mode: "headers",
                  command: None,
                  args_json: "[]",
                  env_encrypted: None,
                  url: Some(clean_url),
                  headers_encrypted: headers_encrypted,
                  timeout_ms: server.timeout_ms,
                  key_version: 1,
                  created_at: now,
                  updated_at: now,
                )
              Ok(#(server, row, sorted_keys(headers)))
            }
          }
          case prepared {
            Error(err) -> #(state, Error(err))
            Ok(#(server, row, secret_keys)) ->
              case state.store.upsert_mcp_server(row) {
                Error(err) -> #(state, Error(StoreFailed(err)))
                Ok(Nil) -> {
                  let proc_name = tool_provider.name(name)
                  let rec =
                    reconcile_after_persist(
                      state,
                      row,
                      proc_name,
                      server,
                      secret_keys,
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

fn handle_update(
  state: State,
  name: String,
  params: UpdateParams,
) -> #(State, Result(McpServerInfo, RegistryError)) {
  case dict.get(state.records, name) {
    Error(Nil) -> #(state, Error(Unknown))
    Ok(rec) ->
      case
        check_expected_transport(rec.row.transport, params.expected_transport)
      {
        Error(reason) -> #(state, Error(ValidationError(reason)))
        Ok(Nil) ->
          case params.transport {
            UpdateStdio(command:, args:, env_updates:, clear_env:) ->
              handle_stdio_update(
                state,
                name,
                rec,
                params.enabled,
                command,
                args,
                env_updates,
                clear_env,
                params.timeout_ms,
              )
            UpdateHttp(url:, header_updates:, clear_headers:) ->
              handle_http_update(
                state,
                name,
                rec,
                params.enabled,
                url,
                header_updates,
                clear_headers,
                params.timeout_ms,
              )
          }
      }
  }
}

fn check_expected_transport(
  stored: String,
  expected: Option(TransportKind),
) -> Result(Nil, String) {
  case expected {
    None -> Ok(Nil)
    Some(StdioTransport) if stored == "stdio" -> Ok(Nil)
    Some(HttpTransport) if stored == "http" -> Ok(Nil)
    Some(_) ->
      Error(
        "MCP server transport changed since this form was opened; reload and try again",
      )
  }
}

fn handle_stdio_update(
  state: State,
  name: String,
  rec: ServerRecord,
  enabled: Bool,
  command: String,
  args: List(String),
  env_updates: Dict(String, String),
  clear_env: List(String),
  timeout_ms: Option(Int),
) -> #(State, Result(McpServerInfo, RegistryError)) {
  let merged_env_res = case rec.row.transport == "stdio" {
    False ->
      // Switching transport to stdio: discard old transport's secret column
      // and start fresh with the submitted env entries.
      Ok(env_updates)
    True ->
      case decrypt_env(state.key, name, rec.row.env_encrypted) {
        Ok(existing) -> {
          let after_clear =
            list.fold(clear_env, existing, fn(acc, k) { dict.delete(acc, k) })
          let merged =
            dict.fold(env_updates, after_clear, fn(acc, k, v) {
              dict.insert(acc, k, v)
            })
          Ok(merged)
        }
        Error(_) ->
          // Undecryptable existing envelope: allow recovery when disabling or
          // replacing without relying on old keys.
          case enabled {
            False -> Ok(env_updates)
            True -> Error(DecryptFailed)
          }
      }
  }
  case merged_env_res {
    Error(err) -> #(state, Error(err))
    Ok(merged_env) ->
      case validate_server_config(name, command, args, merged_env, timeout_ms) {
        Error(reason) -> #(state, Error(ValidationError(reason)))
        Ok(server) ->
          case encrypt_env(state.key, name, merged_env) {
            Error(err) -> #(state, Error(err))
            Ok(env_encrypted) -> {
              let assert mcp.Stdio(command: cmd, args: clean_args, ..) =
                server.transport
              let new_row =
                StoredMcpServer(
                  ..rec.row,
                  enabled: enabled,
                  transport: "stdio",
                  auth_mode: "headers",
                  command: Some(cmd),
                  args_json: encode_string_list(clean_args),
                  env_encrypted: env_encrypted,
                  url: None,
                  headers_encrypted: None,
                  timeout_ms: server.timeout_ms,
                  key_version: 1,
                  updated_at: timing.wall_now_s(),
                )
              persist_and_reconcile_update(
                state,
                name,
                rec,
                new_row,
                server,
                sorted_keys(merged_env),
              )
            }
          }
      }
  }
}

fn handle_http_update(
  state: State,
  name: String,
  rec: ServerRecord,
  enabled: Bool,
  url: String,
  header_updates: Dict(String, String),
  clear_headers: List(String),
  timeout_ms: Option(Int),
) -> #(State, Result(McpServerInfo, RegistryError)) {
  case has_case_insensitive_duplicate_keys(header_updates) {
    True -> #(
      state,
      Error(ValidationError(
        "duplicate HTTP header names (header names are case-insensitive)",
      )),
    )
    False -> {
      let merged_headers_res = case rec.row.transport == "http" {
        False ->
          // Switching transport to http: discard old transport's secret column
          // and start fresh with the submitted headers.
          Ok(header_updates)
        True ->
          case decrypt_headers(state.key, name, rec.row.headers_encrypted) {
            Ok(existing) ->
              Ok(merge_headers(existing, header_updates, clear_headers))
            Error(_) ->
              // Undecryptable existing envelope: allow recovery when disabling
              // without relying on old headers.
              case enabled {
                False -> Ok(header_updates)
                True -> Error(DecryptFailed)
              }
          }
      }
      case merged_headers_res {
        Error(err) -> #(state, Error(err))
        Ok(merged_headers) ->
          case validate_http_config(name, url, merged_headers, timeout_ms) {
            Error(reason) -> #(state, Error(ValidationError(reason)))
            Ok(server) ->
              case encrypt_headers(state.key, name, merged_headers) {
                Error(err) -> #(state, Error(err))
                Ok(headers_encrypted) -> {
                  let assert mcp.Http(url: clean_url, ..) = server.transport
                  let new_row =
                    StoredMcpServer(
                      ..rec.row,
                      enabled: enabled,
                      transport: "http",
                      command: None,
                      args_json: "[]",
                      env_encrypted: None,
                      url: Some(clean_url),
                      headers_encrypted: headers_encrypted,
                      timeout_ms: server.timeout_ms,
                      key_version: 1,
                      updated_at: timing.wall_now_s(),
                    )
                  persist_and_reconcile_update(
                    state,
                    name,
                    rec,
                    new_row,
                    server,
                    sorted_keys(merged_headers),
                  )
                }
              }
          }
      }
    }
  }
}

fn persist_and_reconcile_update(
  state: State,
  name: String,
  rec: ServerRecord,
  new_row: StoredMcpServer,
  server: mcp.McpServer,
  secret_keys: List(String),
) -> #(State, Result(McpServerInfo, RegistryError)) {
  case state.store.upsert_mcp_server(new_row) {
    Error(err) -> #(state, Error(StoreFailed(err)))
    Ok(Nil) -> {
      let updated_rec =
        reconcile_after_persist(
          state,
          new_row,
          rec.proc_name,
          server,
          secret_keys,
          rec.running,
        )
      let next_state =
        State(..state, records: dict.insert(state.records, name, updated_rec))
      notify_change(next_state)
      #(next_state, Ok(to_info(next_state.key, updated_rec)))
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
        True -> {
          let enabled_res = case rec.row.transport {
            "stdio" -> {
              use env_dict <- result.try(
                decrypt_env(state.key, name, rec.row.env_encrypted)
                |> result.replace_error(DecryptFailed),
              )
              use server <- result.try(
                validate_server_config(
                  name,
                  option.unwrap(rec.row.command, ""),
                  rec.args,
                  env_dict,
                  rec.row.timeout_ms,
                )
                |> result.map_error(ValidationError),
              )
              Ok(#(server, sorted_keys(env_dict)))
            }
            "http" -> {
              use headers_dict <- result.try(
                decrypt_headers(state.key, name, rec.row.headers_encrypted)
                |> result.replace_error(DecryptFailed),
              )
              use server <- result.try(
                validate_http_config(
                  name,
                  option.unwrap(rec.row.url, ""),
                  headers_dict,
                  rec.row.timeout_ms,
                )
                |> result.map_error(ValidationError),
              )
              Ok(#(server, sorted_keys(headers_dict)))
            }
            other ->
              Error(ValidationError("unsupported MCP transport: " <> other))
          }
          case enabled_res {
            Error(err) -> #(state, Error(err))
            Ok(#(server, secret_keys)) -> {
              let new_row =
                StoredMcpServer(
                  ..rec.row,
                  enabled: True,
                  updated_at: timing.wall_now_s(),
                )
              persist_and_reconcile_update(
                state,
                name,
                rec,
                new_row,
                server,
                secret_keys,
              )
            }
          }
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
  secret_keys: List(String),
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
        configured_secret_keys: secret_keys,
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
        configured_secret_keys: secret_keys,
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
            configured_secret_keys: secret_keys,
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
                configured_secret_keys: secret_keys,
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
                configured_secret_keys: secret_keys,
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
  use Nil <- result.try(validate_timeout(timeout_ms))
  Ok(mcp.McpServer(
    name: name,
    transport: mcp.Stdio(command: cmd, args: args, env: env_pairs),
    timeout_ms: timeout_ms,
  ))
}

/// Validate an HTTP MCP server configuration (URL, custom headers, timeout).
pub fn validate_http_config(
  name: String,
  url: String,
  headers: Dict(String, String),
  timeout_ms: Option(Int),
) -> Result(mcp.McpServer, String) {
  use clean_url <- result.try(validate_http_url(url))
  use header_pairs <- result.try(validate_http_headers(headers))
  use Nil <- result.try(validate_timeout(timeout_ms))
  Ok(mcp.McpServer(
    name: name,
    transport: mcp.Http(url: clean_url, headers: header_pairs),
    timeout_ms: timeout_ms,
  ))
}

fn validate_http_url(url: String) -> Result(String, String) {
  let clean_url = string.trim(url)
  use Nil <- result.try(case clean_url == "" {
    True -> Error("URL must be a non-empty http or https URL")
    False -> Ok(Nil)
  })
  use Nil <- result.try(case contains_control_or_space(clean_url) {
    True -> Error("URL must not contain control characters or whitespace")
    False -> Ok(Nil)
  })
  use parsed <- result.try(
    uri.parse(clean_url) |> result.replace_error("invalid URL"),
  )
  use Nil <- result.try(case parsed.port {
    Some(port) if port < 1 || port > 65_535 ->
      Error("URL port must be between 1 and 65535")
    _ -> Ok(Nil)
  })
  use validated <- result.try(net.validate_url(clean_url, True))
  // Normalize only the scheme prefix to lowercase (Hackney requires lowercase
  // `http://` / `https://`) while preserving authority, path, and query verbatim.
  case string.split_once(validated.url, "://") {
    Ok(#(_raw_scheme, rest)) -> Ok(validated.scheme <> "://" <> rest)
    Error(Nil) -> Error("invalid URL")
  }
}

fn validate_http_headers(
  headers: Dict(String, String),
) -> Result(List(#(String, String)), String) {
  use Nil <- result.try(case has_case_insensitive_duplicate_keys(headers) {
    True ->
      Error("duplicate HTTP header names (header names are case-insensitive)")
    False -> Ok(Nil)
  })
  let pairs =
    headers
    |> dict.to_list
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  use Nil <- result.try(
    list.try_each(pairs, fn(pair) {
      let #(header_name, header_value) = pair
      use Nil <- result.try(case is_http_header_token(header_name) {
        True -> Ok(Nil)
        False ->
          Error(
            "HTTP header names must be non-empty RFC 9110 tokens (no spaces, ':', or control characters)",
          )
      })
      use Nil <- result.try(case mcp_http.is_reserved_header(header_name) {
        True ->
          Error(
            "HTTP header '"
            <> header_name
            <> "' is reserved and managed by the MCP HTTP transport",
          )
        False -> Ok(Nil)
      })
      case is_valid_header_value(header_value) {
        True -> Ok(Nil)
        False ->
          Error(
            "HTTP header value for '"
            <> header_name
            <> "' must not contain CR, LF, NUL, or control characters",
          )
      }
    }),
  )
  Ok(pairs)
}

fn validate_timeout(timeout_ms: Option(Int)) -> Result(Nil, String) {
  case timeout_ms {
    Some(ms) if ms >= config.plugin_timeout_floor_ms -> Ok(Nil)
    Some(_) ->
      Error(
        "timeout_ms must be >= "
        <> int.to_string(config.plugin_timeout_floor_ms)
        <> " ms",
      )
    None -> Ok(Nil)
  }
}

/// True when `s` contains anything outside printable ASCII (`0x21..0x7E`):
/// ASCII control characters, space, DEL, and non-ASCII whitespace/control
/// codepoints (e.g. U+00A0, U+2028) that `net.validate_url` does not screen.
fn contains_control_or_space(s: String) -> Bool {
  s
  |> string.to_utf_codepoints
  |> list.any(fn(cp) {
    let n = string.utf_codepoint_to_int(cp)
    n < 0x21 || n > 0x7E
  })
}

/// RFC 9110 §5.6.2 token: `1*tchar`.
fn is_http_header_token(name: String) -> Bool {
  case string.to_utf_codepoints(name) {
    [] -> False
    cps -> list.all(cps, is_tchar)
  }
}

fn is_tchar(cp: UtfCodepoint) -> Bool {
  let n = string.utf_codepoint_to_int(cp)
  // ALPHA / DIGIT
  { n >= 0x30 && n <= 0x39 }
  || { n >= 0x41 && n <= 0x5A }
  || { n >= 0x61 && n <= 0x7A }
  // ! # $ % & ' * + - . ^ _ ` | ~
  || n == 0x21
  || n == 0x23
  || n == 0x24
  || n == 0x25
  || n == 0x26
  || n == 0x27
  || n == 0x2A
  || n == 0x2B
  || n == 0x2D
  || n == 0x2E
  || n == 0x5E
  || n == 0x5F
  || n == 0x60
  || n == 0x7C
  || n == 0x7E
}

/// RFC 9110 §5.5 field-value hygiene: reject CR, LF, NUL, DEL, and all other
/// ASCII control characters except HTAB (0x09).
fn is_valid_header_value(value: String) -> Bool {
  value
  |> string.to_utf_codepoints
  |> list.all(fn(cp) {
    let n = string.utf_codepoint_to_int(cp)
    n == 0x09 || { n >= 0x20 && n != 0x7F }
  })
}

fn has_case_insensitive_duplicate_keys(values: Dict(String, String)) -> Bool {
  let lowered =
    values
    |> dict.keys
    |> list.map(string.lowercase)
  list.length(lowered) != list.length(list.unique(lowered))
}

fn merge_headers(
  existing: Dict(String, String),
  updates: Dict(String, String),
  clear: List(String),
) -> Dict(String, String) {
  let clear_lower = list.map(clear, string.lowercase)
  let after_clear =
    dict.filter(existing, fn(k, _v) {
      !list.contains(clear_lower, string.lowercase(k))
    })
  dict.fold(updates, after_clear, fn(acc, k, v) {
    let target = string.lowercase(k)
    let without_same =
      dict.filter(acc, fn(ek, _ev) { string.lowercase(ek) != target })
    dict.insert(without_same, k, v)
  })
}

fn aad(server_name: String) -> String {
  "mcp_server:" <> server_name
}

fn decrypt_env(
  key: BitArray,
  server_name: String,
  envelope: Option(BitArray),
) -> Result(Dict(String, String), String) {
  decrypt_secret_dict(key, server_name, "env", envelope)
}

fn decrypt_headers(
  key: BitArray,
  server_name: String,
  envelope: Option(BitArray),
) -> Result(Dict(String, String), String) {
  decrypt_secret_dict(key, server_name, "headers", envelope)
}

fn decrypt_secret_dict(
  key: BitArray,
  server_name: String,
  label: String,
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
      |> result.map_error(fn(_) {
        "decrypted " <> label <> " payload is invalid JSON"
      })
    }
  }
}

fn encrypt_env(
  key: BitArray,
  server_name: String,
  env: Dict(String, String),
) -> Result(Option(BitArray), RegistryError) {
  encrypt_secret_dict(key, server_name, env)
}

fn encrypt_headers(
  key: BitArray,
  server_name: String,
  headers: Dict(String, String),
) -> Result(Option(BitArray), RegistryError) {
  encrypt_secret_dict(key, server_name, headers)
}

fn encrypt_secret_dict(
  key: BitArray,
  server_name: String,
  values: Dict(String, String),
) -> Result(Option(BitArray), RegistryError) {
  case dict.is_empty(values) {
    True -> Ok(None)
    False -> {
      let payload = encode_string_dict(values)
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
  // For disabled/errored rows whose secrets were not decrypted at boot, lazily
  // derive configured key/header names (never values) on read; undecryptable
  // envelopes degrade cleanly to [].
  let transport = case rec.row.transport {
    "http" -> {
      let configured_header_names = case
        rec.configured_secret_keys,
        rec.row.headers_encrypted
      {
        [], Some(headers) ->
          case decrypt_headers(key, rec.row.name, Some(headers)) {
            Ok(headers_dict) -> sorted_keys(headers_dict)
            Error(_) -> []
          }
        keys, _ -> keys
      }
      HttpInfo(
        url: option.unwrap(rec.row.url, ""),
        configured_header_names: configured_header_names,
      )
    }
    _ -> {
      let configured_env_keys = case
        rec.configured_secret_keys,
        rec.row.env_encrypted
      {
        [], Some(env) ->
          case decrypt_env(key, rec.row.name, Some(env)) {
            Ok(env_dict) -> sorted_keys(env_dict)
            Error(_) -> []
          }
        keys, _ -> keys
      }
      StdioInfo(
        command: option.unwrap(rec.row.command, ""),
        args: rec.args,
        configured_env_keys: configured_env_keys,
      )
    }
  }
  McpServerInfo(
    name: rec.row.name,
    enabled: rec.row.enabled,
    status: rec.status,
    transport: transport,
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
