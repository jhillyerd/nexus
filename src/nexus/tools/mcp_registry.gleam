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
import nexus/store.{
  type Store, type StoredMcpServer, type StoredMcpServerOAuth, StoredMcpServer,
  StoredMcpServerOAuth,
}
import nexus/support/crypto
import nexus/support/log
import nexus/support/rescue
import nexus/support/timing
import nexus/tools
import nexus/tools/mcp
import nexus/tools/mcp_adapter
import nexus/tools/mcp_http
import nexus/tools/mcp_oauth
import nexus/tools/net
import nexus/tools/plugin
import nexus/tools/tool_provider.{type ToolDef}

// Worst-case synchronous mutation: stop (2s) + adapter initialiser (5s) +
// boot probe (10s in production) + store/crypto work ≈ 17s; keep headroom
// above that so caller `actor.call` never times out on a slow live probe.
const call_timeout_ms = 30_000

const boot_ask_ms = 10_000

const stop_timeout_ms = 2000

/// Proactive OAuth token refresh leeway (seconds before `token_expires_at`).
pub const oauth_refresh_leeway_s = 60

/// Call budget for `oauth_manager` (above `mcp_oauth.default_timeout_ms`).
const oauth_call_timeout_ms = 20_000

/// Honest error surfaced to callers / threads when an enabled OAuth MCP server
/// has no tokens or its refresh token was rejected (`invalid_grant`).
pub fn needs_auth_message(name: String) -> String {
  "MCP server '"
  <> name
  <> "' requires OAuth re-authorization in Settings → MCP"
}

/// Argument passed to the `mcp_sup` factory supervisor when starting one
/// MCP adapter actor under its pre-minted registered name.
pub type ChildArgument {
  ChildArgument(
    server: mcp.McpServer,
    name: Name(tool_provider.Msg),
    deadline_ms: Int,
    on_start: fn(Pid, Subject(mcp_adapter.Msg)) -> Nil,
    degraded_reason: Option(String),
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
    let start_res = case arg.degraded_reason {
      Some(reason) ->
        mcp_adapter.start_degraded(
          server: arg.server,
          name: arg.name,
          deadline_ms: arg.deadline_ms,
          reason: reason,
        )
      None -> starter(arg)
    }
    case start_res {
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
  NeedsAuth
  Errored(reason: String)
}

/// Authentication mode for a Streamable HTTP MCP server.
pub type HttpAuthMode {
  StaticHeaders
  OAuth
}

/// Masked OAuth metadata for an HTTP MCP server in `OAuth` mode — safe for
/// Settings UI and logs. Never exposes `access_token`, `refresh_token`, or
/// `client_secret`.
pub type OAuthInfo {
  OAuthInfo(
    connected: Bool,
    token_expires_at: Option(Int),
    client_id: Option(String),
    has_client_secret: Bool,
    scopes: String,
    authorization_endpoint: Option(String),
    token_endpoint: Option(String),
  )
}

/// Masked transport metadata for one MCP server — safe for Settings UI and
/// logs. Never carries plaintext env, header, token, or client_secret values;
/// only configured key/header names and masked OAuth metadata are exposed.
pub type TransportInfo {
  StdioInfo(
    command: String,
    args: List(String),
    configured_env_keys: List(String),
  )
  HttpInfo(
    url: String,
    configured_header_names: List(String),
    auth_mode: HttpAuthMode,
    oauth: Option(OAuthInfo),
  )
}

/// Masked metadata for one MCP server — safe for Settings UI and logs.
/// Never carries plaintext env, header, or OAuth secret values.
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

/// Optional manual OAuth client overrides submitted when adding an HTTP MCP
/// server in `OAuth` mode.
pub type OAuthConfigAdd {
  OAuthConfigAdd(
    client_id: Option(String),
    client_secret: Option(String),
    scopes: String,
  )
}

/// Optional manual OAuth client overrides submitted when updating an HTTP MCP
/// server in `OAuth` mode.
pub type OAuthConfigUpdate {
  OAuthConfigUpdate(
    client_id: Option(String),
    client_secret: Option(String),
    clear_client_secret: Bool,
    scopes: String,
  )
}

/// Payload passed by the OAuth callback handler (P4) to persist discovered
/// endpoints, client credentials, and freshly exchanged tokens.
pub type CompleteOAuthParams {
  CompleteOAuthParams(
    expected_url: Option(String),
    client_id: String,
    client_secret: Option(String),
    authorization_endpoint: String,
    token_endpoint: String,
    scopes: String,
    access_token: String,
    refresh_token: Option(String),
    token_expires_at: Option(Int),
  )
}

/// Decrypted OAuth start configuration returned to the Mist `/oauth/start`
/// route (P4). Never expose this to the Lustre UI or logs.
pub type OAuthStartConfig {
  OAuthStartConfig(
    url: String,
    client_id: Option(String),
    client_secret: Option(String),
    scopes: String,
    authorization_endpoint: Option(String),
    token_endpoint: Option(String),
  )
}

/// Encrypted JSON envelope payload stored in `mcp_server_oauth.secrets_encrypted`.
pub type OAuthSecrets {
  OAuthSecrets(
    access_token: Option(String),
    refresh_token: Option(String),
    client_secret: Option(String),
  )
}

/// Transport-specific creation payload for `Add`.
pub type TransportAdd {
  AddStdio(command: String, args: List(String), env: Dict(String, String))
  AddHttp(
    url: String,
    headers: Dict(String, String),
    auth_mode: HttpAuthMode,
    oauth: Option(OAuthConfigAdd),
  )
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
/// Switching transport clears the previous transport's secret column; switching
/// away from OAuth deletes the child `mcp_server_oauth` row.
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
    auth_mode: HttpAuthMode,
    oauth: Option(OAuthConfigUpdate),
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
  /// Persist newly authorized OAuth endpoints & tokens (P4 callback) and
  /// reconcile the adapter actor into `Running` (if enabled).
  CompleteOAuth(
    name: String,
    params: CompleteOAuthParams,
    reply: Subject(Result(McpServerInfo, RegistryError)),
  )
  /// Clear stored OAuth tokens (preserving manual client overrides),
  /// transition an enabled server to `NeedsAuth`, and keep its `ForeignServer`
  /// registration mounted.
  DisconnectOAuth(
    name: String,
    reply: Subject(Result(McpServerInfo, RegistryError)),
  )
  /// Fetch decrypted OAuth start configuration for the Mist `/oauth/start`
  /// route (P4). Never exposed to Settings UI.
  GetOAuthStartConfig(
    name: String,
    reply: Subject(Result(OAuthStartConfig, RegistryError)),
  )
  /// Internal: fired by `mcp_sup` on every actor start/restart so
  /// `rec.running` never holds a stale `(pid, subject)` after a `Transient`
  /// crash-restart.
  ActorStarted(name: String, pid: Pid, subject: Subject(mcp_adapter.Msg))
  /// Internal: fired asynchronously by `oauth_manager` when a refresh token is
  /// rejected (`invalid_grant`), missing, or a replacement bearer returns 401.
  /// Tagged with `entry_id` so notifications from superseded configs are ignored.
  OAuthNeedsAuth(name: String, entry_id: Int, oauth_row: StoredMcpServerOAuth)
  /// Internal: fired asynchronously by `oauth_manager` after a successful
  /// single-flight refresh so `McpServerInfo` reflects the new expiry.
  OAuthRowUpdated(
    name: String,
    entry_id: Int,
    oauth_row: StoredMcpServerOAuth,
    has_client_secret: Bool,
    connected: Bool,
  )
}

type RunningActor {
  RunningActor(pid: Pid, subject: Subject(mcp_adapter.Msg), timeout_ms: Int)
}

type ServerRecord {
  ServerRecord(
    row: StoredMcpServer,
    oauth_row: Option(StoredMcpServerOAuth),
    oauth_info: Option(OAuthInfo),
    oauth_entry_id: Int,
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
    oauth: Subject(OAuthManagerMsg),
    now_s: fn() -> Int,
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
  start_with_options(
    cfg,
    factory,
    persistence,
    name,
    probe_timeout_ms,
    mcp_oauth.default_http_client(),
    timing.wall_now_s,
    on_change,
  )
}

/// Full test seam: inject `probe_timeout_ms`, an offline OAuth `HttpClient`,
/// and a deterministic `now_s` clock for testing proactive/reactive token
/// refreshes without wall-clock sleeps or live network calls.
pub fn start_with_options(
  cfg: Config,
  factory: Factory,
  persistence: Store,
  name: Name(Msg),
  probe_timeout_ms: Int,
  oauth_http: mcp_oauth.HttpClient,
  now_s: fn() -> Int,
  on_change: fn(Dict(String, tools.ForeignServer)) -> Nil,
) -> actor.StartResult(Subject(Msg)) {
  let init_budget_ms = 10_000 + probe_timeout_ms + 2000
  actor.new_with_initialiser(init_budget_ms, fn(self) {
    case crypto.decode_key(cfg.encryption_key) {
      Error(error) -> Error(crypto.describe(error))
      Ok(key) ->
        case persistence.list_mcp_servers() {
          Error(error) -> Error("mcp_server store unreachable: " <> error)
          Ok(rows) ->
            case
              start_oauth_manager(
                process.self(),
                self,
                key,
                persistence,
                oauth_http,
                now_s,
              )
            {
              Error(err) ->
                Error(
                  "failed to start MCP OAuth manager: " <> string.inspect(err),
                )
              Ok(oauth_started) -> {
                let oauth_mgr = oauth_started.data
                let #(records, to_probe) =
                  boot_all(
                    cfg,
                    key,
                    factory,
                    persistence,
                    self,
                    oauth_mgr,
                    rows,
                  )
                let probed_records =
                  probe_boot_servers(
                    records,
                    to_probe,
                    probe_timeout_ms,
                    oauth_mgr,
                  )
                actor.initialised(State(
                  cfg: cfg,
                  key: key,
                  factory: factory,
                  store: persistence,
                  self: self,
                  oauth: oauth_mgr,
                  now_s: now_s,
                  records: probed_records,
                  probe_timeout_ms: probe_timeout_ms,
                  on_change: on_change,
                ))
                |> actor.returning(self)
                |> actor.selecting(
                  process.new_selector() |> process.select(self),
                )
                |> Ok
              }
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

/// Complete an OAuth 2.1 browser authorization flow by persisting encrypted
/// tokens and discovered endpoints, then reconciling the server's adapter.
pub fn complete_oauth(
  registry: Subject(Msg),
  name: String,
  params: CompleteOAuthParams,
) -> Result(McpServerInfo, RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) {
    CompleteOAuth(name, params, reply)
  })
}

/// Disconnect an OAuth MCP server by clearing its stored access and refresh
/// tokens (preserving manual client overrides) and transitioning it to
/// `NeedsAuth` while keeping its `ForeignServer` registration mounted.
pub fn disconnect_oauth(
  registry: Subject(Msg),
  name: String,
) -> Result(McpServerInfo, RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) {
    DisconnectOAuth(name, reply)
  })
}

/// Fetch decrypted OAuth start configuration for the Mist `/oauth/start` route.
pub fn get_oauth_start_config(
  registry: Subject(Msg),
  name: String,
) -> Result(OAuthStartConfig, RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) {
    GetOAuthStartConfig(name, reply)
  })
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

    CompleteOAuth(name, params, reply) -> {
      let #(next_state, res) = handle_complete_oauth(state, name, params)
      process.send(reply, res)
      actor.continue(next_state)
    }

    DisconnectOAuth(name, reply) -> {
      let #(next_state, res) = handle_disconnect_oauth(state, name)
      process.send(reply, res)
      actor.continue(next_state)
    }

    GetOAuthStartConfig(name, reply) -> {
      let res = handle_get_oauth_start_config(state, name)
      process.send(reply, res)
      actor.continue(state)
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

    OAuthNeedsAuth(name, entry_id, oauth_row) ->
      case dict.get(state.records, name) {
        Ok(rec)
          if rec.row.auth_mode == "oauth" && rec.oauth_entry_id == entry_id
        -> {
          let has_client_secret = case rec.oauth_info {
            Some(info) -> info.has_client_secret
            None -> False
          }
          let next_status = case rec.row.enabled {
            True -> NeedsAuth
            False -> Disabled
          }
          let updated =
            ServerRecord(
              ..rec,
              oauth_row: Some(oauth_row),
              oauth_info: Some(oauth_info_from_row(
                oauth_row,
                False,
                has_client_secret,
              )),
              status: next_status,
              tools: [],
            )
          actor.continue(
            State(..state, records: dict.insert(state.records, name, updated)),
          )
        }
        _ -> actor.continue(state)
      }

    OAuthRowUpdated(name, entry_id, oauth_row, has_client_secret, connected) ->
      case dict.get(state.records, name) {
        Ok(rec)
          if rec.row.auth_mode == "oauth" && rec.oauth_entry_id == entry_id
        -> {
          let updated =
            ServerRecord(
              ..rec,
              oauth_row: Some(oauth_row),
              oauth_info: Some(oauth_info_from_row(
                oauth_row,
                connected,
                has_client_secret,
              )),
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
  persistence: Store,
  self: Subject(Msg),
  oauth_mgr: Subject(OAuthManagerMsg),
  rows: List(StoredMcpServer),
) -> #(Dict(String, ServerRecord), List(#(String, Name(tool_provider.Msg)))) {
  list.fold(rows, #(dict.new(), []), fn(acc, row) {
    let #(recs, to_probe) = acc
    let proc_name = tool_provider.name(row.name)
    let parsed_args = parse_string_list(row.args_json)
    case row.enabled {
      False -> {
        let args = result.unwrap(parsed_args, [])
        let oauth_row = case row.transport, row.auth_mode {
          "http", "oauth" ->
            case persistence.get_mcp_server_oauth(row.name) {
              Ok(opt) -> opt
              Error(_) -> None
            }
          _, _ -> None
        }
        let rec =
          ServerRecord(
            row: row,
            oauth_row: oauth_row,
            oauth_info: None,
            oauth_entry_id: 0,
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
          boot_enabled_row(
            cfg,
            key,
            factory,
            persistence,
            self,
            oauth_mgr,
            row,
            proc_name,
            parsed_args,
          )
        {
          Ok(#(rec, should_probe)) -> {
            let next_probe = case should_probe {
              True -> [#(row.name, proc_name), ..to_probe]
              False -> to_probe
            }
            #(dict.insert(recs, row.name, rec), next_probe)
          }
          Error(#(reason, args, secret_keys, oauth_row, oauth_info)) -> {
            log.error("mcp_registry", "enabled MCP server failed at boot", [
              log.str("server", row.name),
              log.str("error", reason),
            ])
            let rec =
              ServerRecord(
                row: row,
                oauth_row: oauth_row,
                oauth_info: oauth_info,
                oauth_entry_id: 0,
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
  persistence: Store,
  self: Subject(Msg),
  oauth_mgr: Subject(OAuthManagerMsg),
  row: StoredMcpServer,
  proc_name: Name(tool_provider.Msg),
  parsed_args: Result(List(String), Nil),
) -> Result(
  #(ServerRecord, Bool),
  #(
    String,
    List(String),
    List(String),
    Option(StoredMcpServerOAuth),
    Option(OAuthInfo),
  ),
) {
  let fallback_args = result.unwrap(parsed_args, [])
  use Nil <- result.try(
    validate_name(row.name)
    |> result.map_error(fn(r) { #(r, fallback_args, [], None, None) }),
  )
  use #(server, args, secret_keys, oauth_row, oauth_info, entry_id, needs_auth) <- result.try(
    case row.transport {
      "stdio" -> {
        use args <- result.try(
          parsed_args
          |> result.replace_error(#(
            "stored args_json is invalid JSON",
            [],
            [],
            None,
            None,
          )),
        )
        use env_dict <- result.try(
          decrypt_env(key, row.name, row.env_encrypted)
          |> result.map_error(fn(r) { #(r, args, [], None, None) }),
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
          |> result.map_error(fn(r) { #(r, args, env_keys, None, None) }),
        )
        Ok(#(server, args, env_keys, None, None, 0, False))
      }
      "http" -> {
        use headers_dict <- result.try(
          decrypt_headers(key, row.name, row.headers_encrypted)
          |> result.map_error(fn(r) { #(r, [], [], None, None) }),
        )
        let header_names = sorted_keys(headers_dict)
        case row.auth_mode {
          "oauth" -> {
            use oauth_row <- result.try(
              persistence.get_mcp_server_oauth(row.name)
              |> result.map_error(fn(r) {
                #(
                  "mcp_server_oauth store read failed: " <> r,
                  [],
                  header_names,
                  None,
                  None,
                )
              }),
            )
            let enc = option.then(oauth_row, fn(o) { o.secrets_encrypted })
            use secrets <- result.try(
              decrypt_oauth_secrets(key, row.name, enc)
              |> result.map_error(fn(r) {
                #(r, [], header_names, oauth_row, None)
              }),
            )
            let has_tokens = has_oauth_tokens(secrets)
            let oauth_info = Some(build_oauth_info(oauth_row, secrets))
            use base_server <- result.try(
              validate_http_config_for_mode(
                row.name,
                option.unwrap(row.url, ""),
                headers_dict,
                row.timeout_ms,
                OAuth,
              )
              |> result.map_error(fn(r) {
                #(r, [], header_names, oauth_row, oauth_info)
              }),
            )
            let assert mcp.Http(url: clean_url, headers: header_pairs, ..) =
              base_server.transport
            let effective_row = case oauth_row {
              Some(existing) -> existing
              None -> empty_oauth_row(row.name, row.updated_at)
            }
            let entry_id =
              oauth_put_entry(
                oauth_mgr,
                row.name,
                clean_url,
                effective_row,
                secrets,
                !has_tokens,
              )
            let server =
              mcp.McpServer(
                ..base_server,
                transport: mcp.Http(
                  url: clean_url,
                  headers: header_pairs,
                  auth_provider: Some(make_auth_provider(
                    oauth_mgr,
                    row.name,
                    entry_id,
                    clean_url,
                  )),
                ),
              )
            Ok(#(
              server,
              [],
              header_names,
              oauth_row,
              oauth_info,
              entry_id,
              !has_tokens,
            ))
          }
          _ -> {
            use server <- result.try(
              validate_http_config(
                row.name,
                option.unwrap(row.url, ""),
                headers_dict,
                row.timeout_ms,
              )
              |> result.map_error(fn(r) { #(r, [], header_names, None, None) }),
            )
            Ok(#(server, [], header_names, None, None, 0, False))
          }
        }
      }
      other ->
        Error(#(
          "unsupported MCP transport: " <> other,
          fallback_args,
          [],
          None,
          None,
        ))
    },
  )
  let deadline_ms = option.unwrap(server.timeout_ms, cfg.plugin_timeout_ms)
  let degraded_reason = case needs_auth {
    True -> Some(needs_auth_message(row.name))
    False -> None
  }
  use running <- result.try(
    start_adapter_only(
      factory,
      self,
      server,
      proc_name,
      deadline_ms,
      degraded_reason,
    )
    |> result.map_error(fn(r) { #(r, args, secret_keys, oauth_row, oauth_info) }),
  )
  let status = case needs_auth {
    True -> NeedsAuth
    False -> Running
  }
  Ok(#(
    ServerRecord(
      row: row,
      oauth_row: oauth_row,
      oauth_info: oauth_info,
      oauth_entry_id: entry_id,
      proc_name: proc_name,
      args: args,
      configured_secret_keys: secret_keys,
      status: status,
      tools: [],
      running: Some(running),
    ),
    !needs_auth,
  ))
}

fn probe_boot_servers(
  records: Dict(String, ServerRecord),
  to_probe: List(#(String, Name(tool_provider.Msg))),
  probe_timeout_ms: Int,
  oauth_mgr: Subject(OAuthManagerMsg),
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
                case
                  rec.row.auth_mode == "oauth"
                  && oauth_is_needs_auth(oauth_mgr, name)
                {
                  True ->
                    dict.insert(
                      acc,
                      name,
                      ServerRecord(..rec, status: NeedsAuth, tools: []),
                    )
                  False -> {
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
          let now = state.now_s()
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
              Ok(#(server, row, sorted_keys(env), None, None, False))
            }
            AddHttp(url:, headers:, auth_mode:, oauth:) -> {
              use base_server <- result.try(
                validate_http_config_for_mode(
                  name,
                  url,
                  headers,
                  params.timeout_ms,
                  auth_mode,
                )
                |> result.map_error(ValidationError),
              )
              use headers_encrypted <- result.try(encrypt_headers(
                state.key,
                name,
                headers,
              ))
              let assert mcp.Http(url: clean_url, ..) = base_server.transport
              case auth_mode {
                StaticHeaders -> {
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
                      timeout_ms: base_server.timeout_ms,
                      key_version: 1,
                      created_at: now,
                      updated_at: now,
                    )
                  Ok(#(
                    base_server,
                    row,
                    sorted_keys(headers),
                    None,
                    None,
                    False,
                  ))
                }
                OAuth -> {
                  use #(client_id, client_secret, scopes) <- result.try(
                    validate_oauth_add(oauth)
                    |> result.map_error(ValidationError),
                  )
                  let secrets =
                    OAuthSecrets(
                      access_token: None,
                      refresh_token: None,
                      client_secret: client_secret,
                    )
                  use secrets_encrypted <- result.try(encrypt_oauth_secrets(
                    state.key,
                    name,
                    secrets,
                  ))
                  let oauth_row =
                    StoredMcpServerOAuth(
                      mcp_server_name: name,
                      client_id: client_id,
                      authorization_endpoint: None,
                      token_endpoint: None,
                      scopes: scopes,
                      secrets_encrypted: secrets_encrypted,
                      token_expires_at: None,
                      key_version: 1,
                      updated_at: now,
                    )
                  let oauth_info =
                    Some(build_oauth_info(Some(oauth_row), secrets))
                  let row =
                    StoredMcpServer(
                      name: name,
                      enabled: params.enabled,
                      transport: "http",
                      auth_mode: "oauth",
                      command: None,
                      args_json: "[]",
                      env_encrypted: None,
                      url: Some(clean_url),
                      headers_encrypted: headers_encrypted,
                      timeout_ms: base_server.timeout_ms,
                      key_version: 1,
                      created_at: now,
                      updated_at: now,
                    )
                  Ok(#(
                    base_server,
                    row,
                    sorted_keys(headers),
                    Some(#(oauth_row, secrets, clean_url)),
                    oauth_info,
                    True,
                  ))
                }
              }
            }
          }
          case prepared {
            Error(err) -> #(state, Error(err))
            Ok(#(server, row, secret_keys, oauth_data, oauth_info, needs_auth)) ->
              case state.store.upsert_mcp_server(row) {
                Error(err) -> #(state, Error(StoreFailed(err)))
                Ok(Nil) -> {
                  let oauth_persist = case oauth_data {
                    None -> Ok(#(None, 0, server))
                    Some(#(oauth_row, secrets, clean_url)) ->
                      case state.store.upsert_mcp_server_oauth(oauth_row) {
                        Error(err) -> {
                          // Compensate: remove the just-inserted parent row so
                          // DB never holds an untracked OAuth server.
                          let _ = state.store.delete_mcp_server(name)
                          Error(StoreFailed(err))
                        }
                        Ok(Nil) -> {
                          let entry_id =
                            oauth_put_entry(
                              state.oauth,
                              name,
                              clean_url,
                              oauth_row,
                              secrets,
                              needs_auth,
                            )
                          Ok(#(
                            Some(oauth_row),
                            entry_id,
                            attach_oauth_provider(server, state.oauth, entry_id),
                          ))
                        }
                      }
                  }
                  case oauth_persist {
                    Error(err) -> #(state, Error(err))
                    Ok(#(oauth_row_opt, entry_id, bound_server)) -> {
                      let proc_name = tool_provider.name(name)
                      let rec =
                        reconcile_after_persist(
                          state,
                          row,
                          oauth_row_opt,
                          oauth_info,
                          entry_id,
                          proc_name,
                          bound_server,
                          secret_keys,
                          None,
                          needs_auth,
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
            UpdateHttp(
              url:,
              header_updates:,
              clear_headers:,
              auth_mode:,
              oauth:,
            ) ->
              handle_http_update(
                state,
                name,
                rec,
                params.enabled,
                url,
                header_updates,
                clear_headers,
                auth_mode,
                oauth,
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
                  updated_at: state.now_s(),
                )
              let delete_oauth = rec.row.auth_mode == "oauth"
              persist_and_reconcile_update(
                state,
                name,
                rec,
                new_row,
                server,
                sorted_keys(merged_env),
                delete_oauth,
                None,
                None,
                False,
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
  auth_mode: HttpAuthMode,
  oauth_update: Option(OAuthConfigUpdate),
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
          case
            validate_http_config_for_mode(
              name,
              url,
              merged_headers,
              timeout_ms,
              auth_mode,
            )
          {
            Error(reason) -> #(state, Error(ValidationError(reason)))
            Ok(base_server) ->
              case encrypt_headers(state.key, name, merged_headers) {
                Error(err) -> #(state, Error(err))
                Ok(headers_encrypted) -> {
                  let assert mcp.Http(url: clean_url, ..) =
                    base_server.transport
                  let now = state.now_s()
                  case auth_mode {
                    StaticHeaders -> {
                      let new_row =
                        StoredMcpServer(
                          ..rec.row,
                          enabled: enabled,
                          transport: "http",
                          auth_mode: "headers",
                          command: None,
                          args_json: "[]",
                          env_encrypted: None,
                          url: Some(clean_url),
                          headers_encrypted: headers_encrypted,
                          timeout_ms: base_server.timeout_ms,
                          key_version: 1,
                          updated_at: now,
                        )
                      let delete_oauth = rec.row.auth_mode == "oauth"
                      persist_and_reconcile_update(
                        state,
                        name,
                        rec,
                        new_row,
                        base_server,
                        sorted_keys(merged_headers),
                        delete_oauth,
                        None,
                        None,
                        False,
                      )
                    }
                    OAuth -> {
                      let oauth_prep =
                        prepare_oauth_update(
                          state,
                          name,
                          rec,
                          enabled,
                          clean_url,
                          oauth_update,
                          now,
                        )
                      case oauth_prep {
                        Error(err) -> #(state, Error(err))
                        Ok(#(oauth_row, secrets, oauth_info, needs_auth)) -> {
                          let new_row =
                            StoredMcpServer(
                              ..rec.row,
                              enabled: enabled,
                              transport: "http",
                              auth_mode: "oauth",
                              command: None,
                              args_json: "[]",
                              env_encrypted: None,
                              url: Some(clean_url),
                              headers_encrypted: headers_encrypted,
                              timeout_ms: base_server.timeout_ms,
                              key_version: 1,
                              updated_at: now,
                            )
                          persist_and_reconcile_update(
                            state,
                            name,
                            rec,
                            new_row,
                            base_server,
                            sorted_keys(merged_headers),
                            False,
                            Some(#(oauth_row, secrets, clean_url)),
                            Some(oauth_info),
                            needs_auth,
                          )
                        }
                      }
                    }
                  }
                }
              }
          }
      }
    }
  }
}

fn prepare_oauth_update(
  state: State,
  name: String,
  rec: ServerRecord,
  enabled: Bool,
  clean_url: String,
  oauth_update: Option(OAuthConfigUpdate),
  now: Int,
) -> Result(
  #(StoredMcpServerOAuth, OAuthSecrets, OAuthInfo, Bool),
  RegistryError,
) {
  use existing_row <- result.try(
    case rec.row.transport == "http" && rec.row.auth_mode == "oauth" {
      False -> Ok(None)
      True ->
        case rec.oauth_row {
          Some(o) -> Ok(Some(o))
          None ->
            state.store.get_mcp_server_oauth(name)
            |> result.map_error(StoreFailed)
        }
    },
  )
  use existing_secrets <- result.try(case existing_row {
    None -> Ok(OAuthSecrets(None, None, None))
    Some(o) ->
      case decrypt_oauth_secrets(state.key, name, o.secrets_encrypted) {
        Ok(s) -> Ok(s)
        Error(_) ->
          case enabled {
            False -> Ok(OAuthSecrets(None, None, None))
            True -> Error(DecryptFailed)
          }
      }
  })
  // If the MCP URL changed, invalidate tokens and discovered endpoints because
  // OAuth tokens are bound to the previous RFC 8707 resource URL.
  let url_changed =
    rec.row.transport != "http"
    || rec.row.auth_mode != "oauth"
    || option.unwrap(rec.row.url, "") != clean_url
  let #(base_access, base_refresh, base_expires, base_auth_ep, base_token_ep) = case
    url_changed,
    existing_row
  {
    False, Some(o) -> #(
      existing_secrets.access_token,
      existing_secrets.refresh_token,
      o.token_expires_at,
      o.authorization_endpoint,
      o.token_endpoint,
    )
    _, _ -> #(None, None, None, None, None)
  }
  let base_client_id = case url_changed {
    True -> None
    False -> option.then(existing_row, fn(o) { o.client_id })
  }
  let has_discovered_endpoints = case existing_row {
    Some(o) -> option.is_some(o.authorization_endpoint)
    None -> False
  }
  let base_scopes = case existing_row {
    Some(o) -> o.scopes
    None -> ""
  }
  use #(client_id, client_secret, scopes) <- result.try(case oauth_update {
    None -> Ok(#(base_client_id, existing_secrets.client_secret, base_scopes))
    Some(upd) -> {
      use #(clean_cid, clean_csec, clean_scopes) <- result.try(
        validate_oauth_fields(upd.client_id, upd.client_secret, upd.scopes)
        |> result.map_error(ValidationError),
      )
      // On an already-authorized server (same URL), leaving the Advanced
      // Client ID input blank preserves the active client_id so refresh tokens
      // keep working; changing the URL clears base_client_id above so the next
      // Connect re-discovers via CIMD/DCR unless a new manual ID is supplied.
      let merged_cid = case clean_cid, url_changed, has_discovered_endpoints {
        Some(cid), _, _ -> Some(cid)
        None, False, True -> base_client_id
        None, _, _ -> None
      }
      let merged_secret = case upd.clear_client_secret, clean_csec {
        True, _ -> None
        False, Some(s) -> Some(s)
        False, None -> existing_secrets.client_secret
      }
      Ok(#(merged_cid, merged_secret, clean_scopes))
    }
  })
  // Refresh tokens are bound to their issuing client_id (RFC 6749 §6); if the
  // effective client_id changes, invalidate the existing grant so the server
  // requires re-authorization immediately instead of failing on next refresh.
  let client_changed = !url_changed && client_id != base_client_id
  let #(final_access, final_refresh, final_expires) = case client_changed {
    True -> #(None, None, None)
    False -> #(base_access, base_refresh, base_expires)
  }
  let secrets =
    OAuthSecrets(
      access_token: final_access,
      refresh_token: final_refresh,
      client_secret: client_secret,
    )
  use secrets_encrypted <- result.try(encrypt_oauth_secrets(
    state.key,
    name,
    secrets,
  ))
  let oauth_row =
    StoredMcpServerOAuth(
      mcp_server_name: name,
      client_id: client_id,
      authorization_endpoint: base_auth_ep,
      token_endpoint: base_token_ep,
      scopes: scopes,
      secrets_encrypted: secrets_encrypted,
      token_expires_at: final_expires,
      key_version: 1,
      updated_at: now,
    )
  let oauth_info = build_oauth_info(Some(oauth_row), secrets)
  let needs_auth = !has_oauth_tokens(secrets)
  Ok(#(oauth_row, secrets, oauth_info, needs_auth))
}

fn persist_and_reconcile_update(
  state: State,
  name: String,
  rec: ServerRecord,
  new_row: StoredMcpServer,
  server: mcp.McpServer,
  secret_keys: List(String),
  delete_oauth: Bool,
  oauth_data: Option(#(StoredMcpServerOAuth, OAuthSecrets, String)),
  oauth_info: Option(OAuthInfo),
  needs_auth: Bool,
) -> #(State, Result(McpServerInfo, RegistryError)) {
  case state.store.upsert_mcp_server(new_row) {
    Error(err) -> #(state, Error(StoreFailed(err)))
    Ok(Nil) -> {
      let oauth_res = case delete_oauth, oauth_data {
        True, _ -> {
          // Invalidate coordinator entry first so an in-flight refresh cannot
          // recreate the child row after delete_mcp_server_oauth commits.
          oauth_remove_entry(state.oauth, name)
          case state.store.delete_mcp_server_oauth(name) {
            Error(err) -> {
              // Compensate: restore previous parent row so DB and in-memory
              // state stay consistent if child cleanup fails.
              let _ = state.store.upsert_mcp_server(rec.row)
              Error(StoreFailed(err))
            }
            Ok(Nil) -> Ok(#(None, 0, server))
          }
        }
        False, Some(#(oauth_row, secrets, clean_url)) -> {
          let entry_id =
            oauth_put_entry(
              state.oauth,
              name,
              clean_url,
              oauth_row,
              secrets,
              needs_auth,
            )
          case state.store.upsert_mcp_server_oauth(oauth_row) {
            Error(err) -> {
              let _ = state.store.upsert_mcp_server(rec.row)
              Error(StoreFailed(err))
            }
            Ok(Nil) ->
              Ok(#(
                Some(oauth_row),
                entry_id,
                attach_oauth_provider(server, state.oauth, entry_id),
              ))
          }
        }
        False, None -> Ok(#(None, 0, server))
      }
      case oauth_res {
        Error(err) -> #(state, Error(err))
        Ok(#(oauth_row_opt, entry_id, bound_server)) -> {
          let updated_rec =
            reconcile_after_persist(
              state,
              new_row,
              oauth_row_opt,
              oauth_info,
              entry_id,
              rec.proc_name,
              bound_server,
              secret_keys,
              rec.running,
              needs_auth,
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
              updated_at: state.now_s(),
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
              Ok(#(server, sorted_keys(env_dict), None, None, False))
            }
            "http" -> {
              use headers_dict <- result.try(
                decrypt_headers(state.key, name, rec.row.headers_encrypted)
                |> result.replace_error(DecryptFailed),
              )
              case rec.row.auth_mode {
                "oauth" -> {
                  use oauth_row <- result.try(case rec.oauth_row {
                    Some(o) -> Ok(Some(o))
                    None ->
                      state.store.get_mcp_server_oauth(name)
                      |> result.map_error(StoreFailed)
                  })
                  let enc =
                    option.then(oauth_row, fn(o) { o.secrets_encrypted })
                  use secrets <- result.try(
                    decrypt_oauth_secrets(state.key, name, enc)
                    |> result.replace_error(DecryptFailed),
                  )
                  use base_server <- result.try(
                    validate_http_config_for_mode(
                      name,
                      option.unwrap(rec.row.url, ""),
                      headers_dict,
                      rec.row.timeout_ms,
                      OAuth,
                    )
                    |> result.map_error(ValidationError),
                  )
                  let assert mcp.Http(url: clean_url, ..) =
                    base_server.transport
                  let effective_row = case oauth_row {
                    Some(o) -> o
                    None -> empty_oauth_row(name, state.now_s())
                  }
                  let needs_auth = !has_oauth_tokens(secrets)
                  let oauth_info = Some(build_oauth_info(oauth_row, secrets))
                  Ok(#(
                    base_server,
                    sorted_keys(headers_dict),
                    Some(#(effective_row, secrets, clean_url)),
                    oauth_info,
                    needs_auth,
                  ))
                }
                _ -> {
                  use server <- result.try(
                    validate_http_config(
                      name,
                      option.unwrap(rec.row.url, ""),
                      headers_dict,
                      rec.row.timeout_ms,
                    )
                    |> result.map_error(ValidationError),
                  )
                  Ok(#(server, sorted_keys(headers_dict), None, None, False))
                }
              }
            }
            other ->
              Error(ValidationError("unsupported MCP transport: " <> other))
          }
          case enabled_res {
            Error(err) -> #(state, Error(err))
            Ok(#(server, secret_keys, oauth_entry, oauth_info, needs_auth)) -> {
              let new_row =
                StoredMcpServer(
                  ..rec.row,
                  enabled: True,
                  updated_at: state.now_s(),
                )
              case state.store.upsert_mcp_server(new_row) {
                Error(err) -> #(state, Error(StoreFailed(err)))
                Ok(Nil) -> {
                  let #(entry_id, bound_server) = case oauth_entry {
                    Some(#(o_row, secrets, clean_url)) -> {
                      let id =
                        oauth_put_entry(
                          state.oauth,
                          name,
                          clean_url,
                          o_row,
                          secrets,
                          needs_auth,
                        )
                      #(id, attach_oauth_provider(server, state.oauth, id))
                    }
                    None -> #(0, server)
                  }
                  let updated_rec =
                    reconcile_after_persist(
                      state,
                      new_row,
                      rec.oauth_row,
                      oauth_info,
                      entry_id,
                      rec.proc_name,
                      bound_server,
                      secret_keys,
                      rec.running,
                      needs_auth,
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
}

fn handle_delete(
  state: State,
  name: String,
) -> #(State, Result(Nil, RegistryError)) {
  case dict.get(state.records, name) {
    Error(Nil) -> #(state, Error(Unknown))
    Ok(rec) -> {
      // Invalidate coordinator entry before deleting from store so an in-flight
      // refresh cannot recreate the child row mid-delete.
      oauth_remove_entry(state.oauth, name)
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
}

fn handle_complete_oauth(
  state: State,
  name: String,
  params: CompleteOAuthParams,
) -> #(State, Result(McpServerInfo, RegistryError)) {
  case dict.get(state.records, name) {
    Error(Nil) -> #(state, Error(Unknown))
    Ok(rec) ->
      case rec.row.transport, rec.row.auth_mode {
        "http", "oauth" -> {
          let validated = {
            use Nil <- result.try(case params.expected_url {
              None -> Ok(Nil)
              Some(expected) ->
                case
                  string.trim(option.unwrap(rec.row.url, ""))
                  == string.trim(expected)
                {
                  True -> Ok(Nil)
                  False ->
                    Error(ValidationError(
                      "MCP server '"
                      <> name
                      <> "' URL changed during OAuth authorization; please reconnect",
                    ))
                }
            })
            let cid = string.trim(params.client_id)
            use Nil <- result.try(case cid == "" || contains_control(cid) {
              True ->
                Error(ValidationError("OAuth client_id must be non-empty"))
              False -> Ok(Nil)
            })
            use Nil <- result.try(case is_valid_token(params.access_token) {
              True -> Ok(Nil)
              False ->
                Error(ValidationError("OAuth access_token must be non-empty"))
            })
            use _ <- result.try(
              mcp_oauth.validate_oauth_url(params.authorization_endpoint)
              |> result.map_error(fn(e) {
                ValidationError(mcp_oauth.error_to_string(e))
              }),
            )
            use _ <- result.try(
              mcp_oauth.validate_oauth_url(params.token_endpoint)
              |> result.map_error(fn(e) {
                ValidationError(mcp_oauth.error_to_string(e))
              }),
            )
            let refresh_token = non_empty_option(params.refresh_token)
            let existing_secret = case rec.oauth_row {
              Some(o) if o.client_id == Some(cid) ->
                case
                  decrypt_oauth_secrets(state.key, name, o.secrets_encrypted)
                {
                  Ok(s) -> s.client_secret
                  Error(_) -> None
                }
              _ -> None
            }
            let client_secret = case non_empty_option(params.client_secret) {
              Some(s) -> Some(s)
              None -> existing_secret
            }
            let scopes = string.trim(params.scopes)
            let secrets =
              OAuthSecrets(
                access_token: Some(params.access_token),
                refresh_token: refresh_token,
                client_secret: client_secret,
              )
            use secrets_encrypted <- result.try(encrypt_oauth_secrets(
              state.key,
              name,
              secrets,
            ))
            use headers_dict <- result.try(
              decrypt_headers(state.key, name, rec.row.headers_encrypted)
              |> result.replace_error(DecryptFailed),
            )
            use base_server <- result.try(
              validate_http_config_for_mode(
                name,
                option.unwrap(rec.row.url, ""),
                headers_dict,
                rec.row.timeout_ms,
                OAuth,
              )
              |> result.map_error(ValidationError),
            )
            let now = state.now_s()
            let oauth_row =
              StoredMcpServerOAuth(
                mcp_server_name: name,
                client_id: Some(cid),
                authorization_endpoint: Some(string.trim(
                  params.authorization_endpoint,
                )),
                token_endpoint: Some(string.trim(params.token_endpoint)),
                scopes: scopes,
                secrets_encrypted: secrets_encrypted,
                token_expires_at: params.token_expires_at,
                key_version: 1,
                updated_at: now,
              )
            Ok(#(oauth_row, secrets, base_server, sorted_keys(headers_dict)))
          }
          case validated {
            Error(err) -> #(state, Error(err))
            Ok(#(oauth_row, secrets, base_server, header_names)) -> {
              let assert mcp.Http(url: clean_url, ..) = base_server.transport
              // Bump coordinator generation before persisting so no stale
              // in-flight refresh can overwrite the newly authorized grant.
              let entry_id =
                oauth_put_entry(
                  state.oauth,
                  name,
                  clean_url,
                  oauth_row,
                  secrets,
                  False,
                )
              case entry_id == 0 {
                True -> #(
                  state,
                  Error(StartFailed("OAuth token coordinator unavailable")),
                )
                False ->
                  case state.store.upsert_mcp_server_oauth(oauth_row) {
                    Error(err) -> #(state, Error(StoreFailed(err)))
                    Ok(Nil) -> {
                      let server =
                        attach_oauth_provider(
                          base_server,
                          state.oauth,
                          entry_id,
                        )
                      let oauth_info =
                        Some(build_oauth_info(Some(oauth_row), secrets))
                      let updated_rec =
                        reconcile_after_persist(
                          state,
                          rec.row,
                          Some(oauth_row),
                          oauth_info,
                          entry_id,
                          rec.proc_name,
                          server,
                          header_names,
                          rec.running,
                          False,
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
        _, _ -> #(
          state,
          Error(ValidationError(
            "MCP server '" <> name <> "' is not configured for OAuth",
          )),
        )
      }
  }
}

fn handle_disconnect_oauth(
  state: State,
  name: String,
) -> #(State, Result(McpServerInfo, RegistryError)) {
  case dict.get(state.records, name) {
    Error(Nil) -> #(state, Error(Unknown))
    Ok(rec) ->
      case rec.row.transport, rec.row.auth_mode {
        "http", "oauth" -> {
          let prepared = {
            use existing_oauth <- result.try(case rec.oauth_row {
              Some(o) -> Ok(Some(o))
              None ->
                state.store.get_mcp_server_oauth(name)
                |> result.map_error(StoreFailed)
            })
            let existing_enc =
              option.then(existing_oauth, fn(o) { o.secrets_encrypted })
            let existing_client_secret = case
              decrypt_oauth_secrets(state.key, name, existing_enc)
            {
              Ok(s) -> s.client_secret
              Error(_) -> None
            }
            let secrets =
              OAuthSecrets(
                access_token: None,
                refresh_token: None,
                client_secret: existing_client_secret,
              )
            use secrets_encrypted <- result.try(encrypt_oauth_secrets(
              state.key,
              name,
              secrets,
            ))
            let oauth_row =
              StoredMcpServerOAuth(
                mcp_server_name: name,
                client_id: option.then(existing_oauth, fn(o) { o.client_id }),
                authorization_endpoint: None,
                token_endpoint: None,
                scopes: case existing_oauth {
                  Some(o) -> o.scopes
                  None -> ""
                },
                secrets_encrypted: secrets_encrypted,
                token_expires_at: None,
                key_version: 1,
                updated_at: state.now_s(),
              )
            use headers_dict <- result.try(
              decrypt_headers(state.key, name, rec.row.headers_encrypted)
              |> result.replace_error(DecryptFailed),
            )
            use base_server <- result.try(
              validate_http_config_for_mode(
                name,
                option.unwrap(rec.row.url, ""),
                headers_dict,
                rec.row.timeout_ms,
                OAuth,
              )
              |> result.map_error(ValidationError),
            )
            let assert mcp.Http(url: clean_url, ..) = base_server.transport
            Ok(#(oauth_row, secrets, clean_url, base_server))
          }
          case prepared {
            Error(err) -> #(state, Error(err))
            Ok(#(oauth_row, secrets, url, base_server)) -> {
              // Invalidate coordinator entry BEFORE writing cleared row so an
              // in-flight refresh cannot overwrite the disconnected grant.
              let entry_id =
                oauth_put_entry(
                  state.oauth,
                  name,
                  url,
                  oauth_row,
                  secrets,
                  True,
                )
              case state.store.upsert_mcp_server_oauth(oauth_row) {
                Error(err) -> #(state, Error(StoreFailed(err)))
                Ok(Nil) -> {
                  let server =
                    attach_oauth_provider(base_server, state.oauth, entry_id)
                  let oauth_info =
                    Some(build_oauth_info(Some(oauth_row), secrets))
                  let updated_rec =
                    reconcile_after_persist(
                      state,
                      rec.row,
                      Some(oauth_row),
                      oauth_info,
                      entry_id,
                      rec.proc_name,
                      server,
                      rec.configured_secret_keys,
                      rec.running,
                      True,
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
        _, _ -> #(
          state,
          Error(ValidationError(
            "MCP server '" <> name <> "' is not configured for OAuth",
          )),
        )
      }
  }
}

fn handle_get_oauth_start_config(
  state: State,
  name: String,
) -> Result(OAuthStartConfig, RegistryError) {
  case dict.get(state.records, name) {
    Error(Nil) -> Error(Unknown)
    Ok(rec) ->
      case rec.row.transport, rec.row.auth_mode {
        "http", "oauth" -> {
          use oauth_row <- result.try(case rec.oauth_row {
            Some(o) -> Ok(Some(o))
            None ->
              state.store.get_mcp_server_oauth(name)
              |> result.map_error(StoreFailed)
          })
          let enc = option.then(oauth_row, fn(o) { o.secrets_encrypted })
          use secrets <- result.try(
            decrypt_oauth_secrets(state.key, name, enc)
            |> result.replace_error(DecryptFailed),
          )
          Ok(OAuthStartConfig(
            url: option.unwrap(rec.row.url, ""),
            client_id: option.then(oauth_row, fn(o) { o.client_id }),
            client_secret: secrets.client_secret,
            scopes: case oauth_row {
              Some(o) -> o.scopes
              None -> ""
            },
            authorization_endpoint: option.then(oauth_row, fn(o) {
              o.authorization_endpoint
            }),
            token_endpoint: option.then(oauth_row, fn(o) { o.token_endpoint }),
          ))
        }
        _, _ ->
          Error(ValidationError(
            "MCP server '" <> name <> "' is not configured for OAuth",
          ))
      }
  }
}

/// Reconcile the supervised adapter actor after the DB row has been committed.
fn reconcile_after_persist(
  state: State,
  row: StoredMcpServer,
  oauth_row: Option(StoredMcpServerOAuth),
  oauth_info: Option(OAuthInfo),
  oauth_entry_id: Int,
  proc_name: Name(tool_provider.Msg),
  server: mcp.McpServer,
  secret_keys: List(String),
  existing_running: Option(RunningActor),
  needs_auth: Bool,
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
        oauth_row: oauth_row,
        oauth_info: oauth_info,
        oauth_entry_id: oauth_entry_id,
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
        oauth_row: oauth_row,
        oauth_info: oauth_info,
        oauth_entry_id: oauth_entry_id,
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
      let degraded_reason = case needs_auth {
        True -> Some(needs_auth_message(row.name))
        False -> None
      }
      case
        start_adapter_only(
          state.factory,
          state.self,
          server,
          proc_name,
          deadline_ms,
          degraded_reason,
        )
      {
        Error(reason) -> {
          log.error("mcp_registry", "MCP actor failed to start", [
            log.str("server", row.name),
            log.str("error", reason),
          ])
          ServerRecord(
            row: row,
            oauth_row: oauth_row,
            oauth_info: oauth_info,
            oauth_entry_id: oauth_entry_id,
            proc_name: proc_name,
            args: args,
            configured_secret_keys: secret_keys,
            status: Errored(reason),
            tools: [],
            running: None,
          )
        }
        Ok(running) ->
          case needs_auth {
            True ->
              ServerRecord(
                row: row,
                oauth_row: oauth_row,
                oauth_info: oauth_info,
                oauth_entry_id: oauth_entry_id,
                proc_name: proc_name,
                args: args,
                configured_secret_keys: secret_keys,
                status: NeedsAuth,
                tools: [],
                running: Some(running),
              )
            False ->
              case tool_provider.list_tools(proc_name, state.probe_timeout_ms) {
                Ok(defs) ->
                  ServerRecord(
                    row: row,
                    oauth_row: oauth_row,
                    oauth_info: oauth_info,
                    oauth_entry_id: oauth_entry_id,
                    proc_name: proc_name,
                    args: args,
                    configured_secret_keys: secret_keys,
                    status: Running,
                    tools: defs,
                    running: Some(running),
                  )
                Error(reason) ->
                  case
                    row.auth_mode == "oauth"
                    && oauth_is_needs_auth(state.oauth, row.name)
                  {
                    True ->
                      ServerRecord(
                        row: row,
                        oauth_row: oauth_row,
                        oauth_info: oauth_info,
                        oauth_entry_id: oauth_entry_id,
                        proc_name: proc_name,
                        args: args,
                        configured_secret_keys: secret_keys,
                        status: NeedsAuth,
                        tools: [],
                        running: Some(running),
                      )
                    False -> {
                      log.warn("mcp", "catalog probe failed", [
                        log.str("server", row.name),
                        log.str("reason", reason),
                      ])
                      ServerRecord(
                        row: row,
                        oauth_row: oauth_row,
                        oauth_info: oauth_info,
                        oauth_entry_id: oauth_entry_id,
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
  degraded_reason: Option(String),
) -> Result(RunningActor, String) {
  let arg =
    ChildArgument(
      server: server,
      name: proc_name,
      deadline_ms: deadline_ms,
      on_start: fn(pid, subject) {
        process.send(self, ActorStarted(server.name, pid, subject))
      },
      degraded_reason: degraded_reason,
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
  validate_http_config_for_mode(name, url, headers, timeout_ms, StaticHeaders)
}

/// Validate an HTTP MCP server configuration for a specific `HttpAuthMode`.
/// In `OAuth` mode, a static `Authorization` header is refused so dynamic
/// OAuth bearer tokens cannot collide with a static header.
pub fn validate_http_config_for_mode(
  name: String,
  url: String,
  headers: Dict(String, String),
  timeout_ms: Option(Int),
  auth_mode: HttpAuthMode,
) -> Result(mcp.McpServer, String) {
  use clean_url <- result.try(validate_http_url(url))
  use Nil <- result.try(case auth_mode {
    StaticHeaders -> Ok(Nil)
    OAuth ->
      // OAuth bearer tokens must only travel over HTTPS (or loopback HTTP
      // 127.0.0.0/8 / ::1 for local dev/testing), never cleartext remote HTTP.
      mcp_oauth.validate_oauth_url(clean_url)
      |> result.replace(Nil)
      |> result.map_error(fn(e) { mcp_oauth.error_to_string(e) })
  })
  use header_pairs <- result.try(validate_http_headers(headers))
  use Nil <- result.try(case auth_mode {
    StaticHeaders -> Ok(Nil)
    OAuth ->
      case
        list.any(header_pairs, fn(pair) {
          string.lowercase(string.trim(pair.0)) == "authorization"
        })
      {
        True ->
          Error(
            "static Authorization header cannot be configured when auth_mode is OAuth",
          )
        False -> Ok(Nil)
      }
  })
  use Nil <- result.try(validate_timeout(timeout_ms))
  Ok(mcp.McpServer(
    name: name,
    transport: mcp.Http(
      url: clean_url,
      headers: header_pairs,
      auth_provider: None,
    ),
    timeout_ms: timeout_ms,
  ))
}

fn validate_oauth_add(
  oauth: Option(OAuthConfigAdd),
) -> Result(#(Option(String), Option(String), String), String) {
  case oauth {
    None -> Ok(#(None, None, ""))
    Some(OAuthConfigAdd(client_id:, client_secret:, scopes:)) ->
      validate_oauth_fields(client_id, client_secret, scopes)
  }
}

fn validate_oauth_fields(
  client_id: Option(String),
  client_secret: Option(String),
  scopes: String,
) -> Result(#(Option(String), Option(String), String), String) {
  let clean_cid = non_empty_option(client_id)
  let clean_csec = non_empty_option(client_secret)
  let clean_scopes = string.trim(scopes)
  use Nil <- result.try(case clean_cid {
    Some(id) ->
      case contains_control(id) {
        True -> Error("OAuth client_id must not contain control characters")
        False -> Ok(Nil)
      }
    None -> Ok(Nil)
  })
  use Nil <- result.try(case clean_csec {
    Some(sec) ->
      case contains_control(sec) {
        True -> Error("OAuth client_secret must not contain control characters")
        False -> Ok(Nil)
      }
    None -> Ok(Nil)
  })
  use Nil <- result.try(case contains_control(clean_scopes) {
    True -> Error("OAuth scopes must not contain control characters")
    False -> Ok(Nil)
  })
  Ok(#(clean_cid, clean_csec, clean_scopes))
}

fn contains_control(s: String) -> Bool {
  s
  |> string.to_utf_codepoints
  |> list.any(fn(cp) {
    let n = string.utf_codepoint_to_int(cp)
    n < 0x20 || n == 0x7F
  })
}

fn is_valid_token(s: String) -> Bool {
  case s {
    "" -> False
    _ -> !contains_control_or_space(s)
  }
}

fn non_empty_option(opt: Option(String)) -> Option(String) {
  case opt {
    None -> None
    Some(raw) ->
      case string.trim(raw) {
        "" -> None
        trimmed -> Some(trimmed)
      }
  }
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

fn oauth_aad(server_name: String) -> String {
  "mcp_server_oauth:" <> server_name
}

/// Encrypt `OAuthSecrets` with AES-256-GCM using
/// `AAD = "mcp_server_oauth:" <> server_name`. Returns `Ok(None)` when all
/// three fields are absent/empty.
pub fn encrypt_oauth_secrets(
  key: BitArray,
  server_name: String,
  secrets: OAuthSecrets,
) -> Result(Option(BitArray), RegistryError) {
  let pairs =
    []
    |> prepend_opt_field("client_secret", secrets.client_secret)
    |> prepend_opt_field("refresh_token", secrets.refresh_token)
    |> prepend_opt_field("access_token", secrets.access_token)
  case pairs {
    [] -> Ok(None)
    _ -> {
      let payload = json.object(pairs) |> json.to_string
      crypto.encrypt(key, oauth_aad(server_name), payload)
      |> result.map(Some)
      |> result.replace_error(KeyOperationFailed)
    }
  }
}

/// Decrypt an `mcp_server_oauth.secrets_encrypted` AES-256-GCM envelope.
pub fn decrypt_oauth_secrets(
  key: BitArray,
  server_name: String,
  envelope: Option(BitArray),
) -> Result(OAuthSecrets, String) {
  case envelope {
    None -> Ok(OAuthSecrets(None, None, None))
    Some(bytes) -> {
      use plaintext <- result.try(
        crypto.decrypt(key, oauth_aad(server_name), bytes)
        |> result.map_error(crypto.describe),
      )
      let decoder = {
        use access_token <- decode.optional_field(
          "access_token",
          None,
          decode.optional(decode.string),
        )
        use refresh_token <- decode.optional_field(
          "refresh_token",
          None,
          decode.optional(decode.string),
        )
        use client_secret <- decode.optional_field(
          "client_secret",
          None,
          decode.optional(decode.string),
        )
        decode.success(OAuthSecrets(
          access_token: non_empty_option(access_token),
          refresh_token: non_empty_option(refresh_token),
          client_secret: non_empty_option(client_secret),
        ))
      }
      json.parse(plaintext, decoder)
      |> result.replace_error("decrypted oauth secrets payload is invalid JSON")
    }
  }
}

fn prepend_opt_field(
  acc: List(#(String, json.Json)),
  key: String,
  value: Option(String),
) -> List(#(String, json.Json)) {
  case non_empty_option(value) {
    Some(v) -> [#(key, json.string(v)), ..acc]
    None -> acc
  }
}

fn has_oauth_tokens(secrets: OAuthSecrets) -> Bool {
  option.is_some(secrets.access_token) || option.is_some(secrets.refresh_token)
}

fn empty_oauth_row(name: String, now: Int) -> StoredMcpServerOAuth {
  StoredMcpServerOAuth(
    mcp_server_name: name,
    client_id: None,
    authorization_endpoint: None,
    token_endpoint: None,
    scopes: "",
    secrets_encrypted: None,
    token_expires_at: None,
    key_version: 1,
    updated_at: now,
  )
}

fn build_oauth_info(
  row: Option(StoredMcpServerOAuth),
  secrets: OAuthSecrets,
) -> OAuthInfo {
  let connected = option.is_some(secrets.access_token)
  let has_client_secret = option.is_some(secrets.client_secret)
  case row {
    Some(o) -> oauth_info_from_row(o, connected, has_client_secret)
    None ->
      OAuthInfo(
        connected: connected,
        token_expires_at: None,
        client_id: None,
        has_client_secret: has_client_secret,
        scopes: "",
        authorization_endpoint: None,
        token_endpoint: None,
      )
  }
}

fn oauth_info_from_row(
  row: StoredMcpServerOAuth,
  connected: Bool,
  has_client_secret: Bool,
) -> OAuthInfo {
  OAuthInfo(
    connected: connected,
    token_expires_at: row.token_expires_at,
    client_id: row.client_id,
    has_client_secret: has_client_secret,
    scopes: row.scopes,
    authorization_endpoint: row.authorization_endpoint,
    token_endpoint: row.token_endpoint,
  )
}

fn parse_auth_mode(raw: String) -> HttpAuthMode {
  case raw {
    "oauth" -> OAuth
    _ -> StaticHeaders
  }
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
      let auth_mode = parse_auth_mode(rec.row.auth_mode)
      let oauth = case auth_mode {
        StaticHeaders -> None
        OAuth ->
          case rec.oauth_info {
            Some(info) -> Some(info)
            None -> {
              let enc =
                option.then(rec.oauth_row, fn(o) { o.secrets_encrypted })
              let secrets =
                decrypt_oauth_secrets(key, rec.row.name, enc)
                |> result.unwrap(OAuthSecrets(None, None, None))
              Some(build_oauth_info(rec.oauth_row, secrets))
            }
          }
      }
      HttpInfo(
        url: option.unwrap(rec.row.url, ""),
        configured_header_names: configured_header_names,
        auth_mode: auth_mode,
        oauth: oauth,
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

// ---------------------------------------------------------------------------
// Single-flight OAuth token coordinator actor
// ---------------------------------------------------------------------------

type OAuthManagerMsg {
  PutOAuthEntry(
    name: String,
    resource_url: String,
    row: StoredMcpServerOAuth,
    secrets: OAuthSecrets,
    needs_auth: Bool,
    reply: Subject(Int),
  )
  RemoveOAuthEntry(name: String, reply: Subject(Nil))
  GetBearer(
    name: String,
    entry_id: Int,
    resource_url: String,
    rejected_token: Option(String),
    reply: Subject(Result(String, String)),
  )
  ReportUnauthorized(
    name: String,
    entry_id: Int,
    resource_url: String,
    rejected_token: String,
  )
  IsNeedsAuth(name: String, reply: Subject(Bool))
  RefreshDone(
    name: String,
    entry_id: Int,
    outcome: Result(mcp_oauth.TokenResponse, mcp_oauth.OAuthError),
  )
  RegistryDown
}

type OAuthEntry {
  OAuthEntry(
    entry_id: Int,
    resource_url: String,
    row: StoredMcpServerOAuth,
    secrets: OAuthSecrets,
    needs_auth: Bool,
  )
}

type OAuthManagerState {
  OAuthManagerState(
    self: Subject(OAuthManagerMsg),
    registry: Subject(Msg),
    key: BitArray,
    store: Store,
    oauth_http: mcp_oauth.HttpClient,
    now_s: fn() -> Int,
    next_id: Int,
    entries: Dict(String, OAuthEntry),
    in_flight: Dict(String, #(Int, List(Subject(Result(String, String))))),
  )
}

fn start_oauth_manager(
  owner_pid: Pid,
  registry: Subject(Msg),
  key: BitArray,
  persistence: Store,
  oauth_http: mcp_oauth.HttpClient,
  now_s: fn() -> Int,
) -> actor.StartResult(Subject(OAuthManagerMsg)) {
  actor.new_with_initialiser(5000, fn(self) {
    let monitor = process.monitor(owner_pid)
    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_specific_monitor(monitor, fn(_) { RegistryDown })
    let state =
      OAuthManagerState(
        self: self,
        registry: registry,
        key: key,
        store: persistence,
        oauth_http: oauth_http,
        now_s: now_s,
        next_id: 1,
        entries: dict.new(),
        in_flight: dict.new(),
      )
    Ok(
      actor.initialised(state)
      |> actor.returning(self)
      |> actor.selecting(selector),
    )
  })
  |> actor.on_message(handle_oauth_manager)
  |> actor.start
}

fn attach_oauth_provider(
  server: mcp.McpServer,
  oauth_mgr: Subject(OAuthManagerMsg),
  entry_id: Int,
) -> mcp.McpServer {
  case server.transport {
    mcp.Http(url:, headers:, ..) ->
      mcp.McpServer(
        ..server,
        transport: mcp.Http(
          url: url,
          headers: headers,
          auth_provider: Some(make_auth_provider(
            oauth_mgr,
            server.name,
            entry_id,
            url,
          )),
        ),
      )
    mcp.Stdio(..) -> server
  }
}

fn make_auth_provider(
  oauth_mgr: Subject(OAuthManagerMsg),
  name: String,
  entry_id: Int,
  resource_url: String,
) -> mcp.AuthProvider {
  mcp.AuthProvider(
    get_token: fn(rejected_token: Option(String)) {
      case
        rescue.rescue(fn() {
          actor.call(oauth_mgr, oauth_call_timeout_ms, fn(reply) {
            GetBearer(name, entry_id, resource_url, rejected_token, reply)
          })
        })
      {
        Ok(res) -> res
        Error(reason) ->
          Error("OAuth token coordinator unavailable: " <> reason)
      }
    },
    on_unauthorized: fn(rejected_token: String) {
      process.send(
        oauth_mgr,
        ReportUnauthorized(name, entry_id, resource_url, rejected_token),
      )
    },
  )
}

fn oauth_put_entry(
  oauth_mgr: Subject(OAuthManagerMsg),
  name: String,
  resource_url: String,
  row: StoredMcpServerOAuth,
  secrets: OAuthSecrets,
  needs_auth: Bool,
) -> Int {
  case
    rescue.rescue(fn() {
      actor.call(oauth_mgr, oauth_call_timeout_ms, fn(reply) {
        PutOAuthEntry(name, resource_url, row, secrets, needs_auth, reply)
      })
    })
  {
    Ok(entry_id) -> entry_id
    Error(reason) -> {
      log.error("mcp_registry", "OAuth coordinator update failed", [
        log.str("server", name),
        log.str("error", reason),
      ])
      0
    }
  }
}

fn oauth_remove_entry(
  oauth_mgr: Subject(OAuthManagerMsg),
  name: String,
) -> Nil {
  case
    rescue.rescue(fn() {
      actor.call(oauth_mgr, oauth_call_timeout_ms, fn(reply) {
        RemoveOAuthEntry(name, reply)
      })
    })
  {
    Ok(Nil) -> Nil
    Error(reason) -> {
      log.error("mcp_registry", "OAuth coordinator remove failed", [
        log.str("server", name),
        log.str("error", reason),
      ])
      Nil
    }
  }
}

fn oauth_is_needs_auth(
  oauth_mgr: Subject(OAuthManagerMsg),
  name: String,
) -> Bool {
  case
    rescue.rescue(fn() {
      actor.call(oauth_mgr, oauth_call_timeout_ms, fn(reply) {
        IsNeedsAuth(name, reply)
      })
    })
  {
    Ok(flag) -> flag
    Error(_) -> False
  }
}

fn handle_oauth_manager(
  state: OAuthManagerState,
  msg: OAuthManagerMsg,
) -> actor.Next(OAuthManagerState, OAuthManagerMsg) {
  case msg {
    RegistryDown -> actor.stop()

    PutOAuthEntry(name, resource_url, row, secrets, needs_auth, reply) -> {
      // Monotonic across deletes/re-adds so stale workers or notifications can
      // never collide with a replacement configuration.
      let entry_id = state.next_id
      let same_resource = case dict.get(state.entries, name) {
        Ok(existing) -> existing.resource_url == resource_url
        Error(Nil) -> False
      }
      // Settle any in-flight waiters cleanly: never hand a new resource URL's
      // token to waiters from an obsolete configuration.
      let next_in_flight = case dict.get(state.in_flight, name) {
        Error(Nil) -> state.in_flight
        Ok(#(_old_id, waiters)) -> {
          let reply_val = case same_resource, needs_auth, secrets.access_token {
            True, False, Some(tok) -> Ok(tok)
            _, True, _ -> Error(needs_auth_message(name))
            _, _, _ -> Error("OAuth configuration was replaced; retry")
          }
          list.each(waiters, fn(w) { process.send(w, reply_val) })
          dict.delete(state.in_flight, name)
        }
      }
      let entry =
        OAuthEntry(
          entry_id: entry_id,
          resource_url: resource_url,
          row: row,
          secrets: secrets,
          needs_auth: needs_auth,
        )
      process.send(reply, entry_id)
      actor.continue(
        OAuthManagerState(
          ..state,
          next_id: entry_id + 1,
          entries: dict.insert(state.entries, name, entry),
          in_flight: next_in_flight,
        ),
      )
    }

    RemoveOAuthEntry(name, reply) -> {
      let next_in_flight = case dict.get(state.in_flight, name) {
        Error(Nil) -> state.in_flight
        Ok(#(_old_id, waiters)) -> {
          list.each(waiters, fn(w) {
            process.send(w, Error("MCP server '" <> name <> "' was removed"))
          })
          dict.delete(state.in_flight, name)
        }
      }
      process.send(reply, Nil)
      actor.continue(
        OAuthManagerState(
          ..state,
          entries: dict.delete(state.entries, name),
          in_flight: next_in_flight,
        ),
      )
    }

    IsNeedsAuth(name, reply) -> {
      let flag = case dict.get(state.entries, name) {
        Ok(entry) -> entry.needs_auth
        Error(Nil) -> False
      }
      process.send(reply, flag)
      actor.continue(state)
    }

    GetBearer(name, entry_id, resource_url, rejected_token, reply) ->
      actor.continue(handle_get_bearer(
        state,
        name,
        entry_id,
        resource_url,
        rejected_token,
        reply,
      ))

    ReportUnauthorized(name, entry_id, resource_url, rejected_token) ->
      case dict.get(state.entries, name) {
        Ok(entry)
          if entry.entry_id == entry_id
          && entry.resource_url == resource_url
          && entry.secrets.access_token == Some(rejected_token)
          && !entry.needs_auth
        -> {
          log.warn(
            "mcp_registry",
            "OAuth bearer rejected after refresh; marking NeedsAuth",
            [log.str("server", name)],
          )
          actor.continue(mark_entry_needs_auth(state, name, entry))
        }
        _ -> actor.continue(state)
      }

    RefreshDone(name, entry_id, outcome) ->
      actor.continue(handle_refresh_done(state, name, entry_id, outcome))
  }
}

fn handle_get_bearer(
  state: OAuthManagerState,
  name: String,
  entry_id: Int,
  resource_url: String,
  rejected_token: Option(String),
  reply: Subject(Result(String, String)),
) -> OAuthManagerState {
  case dict.get(state.entries, name) {
    Error(Nil) -> {
      process.send(reply, Error(needs_auth_message(name)))
      state
    }
    Ok(entry) ->
      case entry.entry_id == entry_id && entry.resource_url == resource_url {
        False -> {
          process.send(
            reply,
            Error("OAuth configuration for '" <> name <> "' was replaced"),
          )
          state
        }
        True ->
          case entry.needs_auth {
            True -> {
              process.send(reply, Error(needs_auth_message(name)))
              state
            }
            False -> {
              let now = state.now_s()
              let has_refresh = option.is_some(entry.secrets.refresh_token)
              let is_expiring = case entry.row.token_expires_at, has_refresh {
                // With a refresh token: refresh proactively 60s before expiry.
                Some(exp), True -> now >= exp - oauth_refresh_leeway_s
                // Access-only grant: keep using until actual expiry.
                Some(exp), False -> now >= exp
                None, _ -> False
              }
              case rejected_token, entry.secrets.access_token {
                // Staggered 401: another worker already rotated past the
                // rejected token; reuse the newer bearer without refreshing.
                Some(bad_tok), Some(current_tok)
                  if bad_tok != current_tok && !is_expiring
                -> {
                  process.send(reply, Ok(current_tok))
                  state
                }
                None, Some(current_tok) if !is_expiring -> {
                  process.send(reply, Ok(current_tok))
                  state
                }
                _, _ -> start_or_join_refresh(state, name, entry, reply)
              }
            }
          }
      }
  }
}

fn start_or_join_refresh(
  state: OAuthManagerState,
  name: String,
  entry: OAuthEntry,
  reply: Subject(Result(String, String)),
) -> OAuthManagerState {
  case dict.get(state.in_flight, name) {
    Ok(#(inflight_id, waiters)) if inflight_id == entry.entry_id ->
      // Coalesce onto the single in-flight refresh for this server.
      OAuthManagerState(
        ..state,
        in_flight: dict.insert(
          state.in_flight,
          name,
          #(inflight_id, [reply, ..waiters]),
        ),
      )
    _ ->
      case
        entry.secrets.refresh_token,
        entry.row.token_endpoint,
        entry.row.client_id
      {
        Some(rt), Some(te), Some(cid) -> {
          let self = state.self
          let client = state.oauth_http
          let client_secret = entry.secrets.client_secret
          let resource = entry.resource_url
          let scopes = entry.row.scopes
          let entry_id = entry.entry_id
          let _ =
            process.spawn_unlinked(fn() {
              let outcome = case
                rescue.rescue(fn() {
                  mcp_oauth.refresh_token(
                    client: client,
                    token_endpoint: te,
                    refresh_token: rt,
                    client_id: cid,
                    client_secret: client_secret,
                    resource: resource,
                    scopes: scopes,
                  )
                })
              {
                Ok(res) -> res
                Error(_) ->
                  Error(mcp_oauth.TransportError("OAuth refresh worker crashed"))
              }
              process.send(self, RefreshDone(name, entry_id, outcome))
            })
          OAuthManagerState(
            ..state,
            in_flight: dict.insert(state.in_flight, name, #(entry_id, [reply])),
          )
        }
        _, _, _ -> {
          // No refresh token / token_endpoint / client_id to refresh with:
          // transition cleanly to NeedsAuth.
          let next_state = mark_entry_needs_auth(state, name, entry)
          process.send(reply, Error(needs_auth_message(name)))
          next_state
        }
      }
  }
}

fn handle_refresh_done(
  state: OAuthManagerState,
  name: String,
  entry_id: Int,
  outcome: Result(mcp_oauth.TokenResponse, mcp_oauth.OAuthError),
) -> OAuthManagerState {
  case dict.get(state.entries, name), dict.get(state.in_flight, name) {
    Ok(entry), Ok(#(inflight_id, waiters))
      if entry.entry_id == entry_id && inflight_id == entry_id
    -> {
      let base_state =
        OAuthManagerState(
          ..state,
          in_flight: dict.delete(state.in_flight, name),
        )
      case outcome {
        Ok(tok) ->
          case is_valid_token(tok.access_token) {
            False -> {
              let err = "OAuth token endpoint returned an invalid bearer token"
              log.warn("mcp_registry", err, [log.str("server", name)])
              list.each(waiters, fn(w) { process.send(w, Error(err)) })
              base_state
            }
            True -> {
              let now = base_state.now_s()
              let next_refresh = case non_empty_option(tok.refresh_token) {
                Some(new_rt) -> Some(new_rt)
                None -> entry.secrets.refresh_token
              }
              let next_secrets =
                OAuthSecrets(
                  access_token: Some(tok.access_token),
                  refresh_token: next_refresh,
                  client_secret: entry.secrets.client_secret,
                )
              let next_expires_at = case tok.expires_in {
                Some(secs) -> Some(now + secs)
                None -> None
              }
              let next_scopes = case non_empty_option(tok.scope) {
                Some(s) -> s
                None -> entry.row.scopes
              }
              case encrypt_oauth_secrets(base_state.key, name, next_secrets) {
                Error(_) -> {
                  let err = "failed to encrypt refreshed OAuth tokens"
                  log.error("mcp_registry", err, [log.str("server", name)])
                  list.each(waiters, fn(w) { process.send(w, Error(err)) })
                  base_state
                }
                Ok(enc) -> {
                  let updated_row =
                    StoredMcpServerOAuth(
                      ..entry.row,
                      scopes: next_scopes,
                      secrets_encrypted: enc,
                      token_expires_at: next_expires_at,
                      updated_at: now,
                    )
                  case base_state.store.upsert_mcp_server_oauth(updated_row) {
                    Error(store_err) -> {
                      let err =
                        "failed to persist refreshed OAuth tokens: "
                        <> store_err
                      log.error("mcp_registry", err, [log.str("server", name)])
                      list.each(waiters, fn(w) { process.send(w, Error(err)) })
                      base_state
                    }
                    Ok(Nil) -> {
                      let updated_entry =
                        OAuthEntry(
                          ..entry,
                          row: updated_row,
                          secrets: next_secrets,
                          needs_auth: False,
                        )
                      process.send(
                        base_state.registry,
                        OAuthRowUpdated(
                          name,
                          entry_id,
                          updated_row,
                          option.is_some(next_secrets.client_secret),
                          True,
                        ),
                      )
                      list.each(waiters, fn(w) {
                        process.send(w, Ok(tok.access_token))
                      })
                      OAuthManagerState(
                        ..base_state,
                        entries: dict.insert(
                          base_state.entries,
                          name,
                          updated_entry,
                        ),
                      )
                    }
                  }
                }
              }
            }
          }
        Error(mcp_oauth.InvalidGrant(_)) -> {
          log.warn(
            "mcp_registry",
            "OAuth refresh token rejected (invalid_grant)",
            [
              log.str("server", name),
            ],
          )
          let next_state = mark_entry_needs_auth(base_state, name, entry)
          let msg = needs_auth_message(name)
          list.each(waiters, fn(w) { process.send(w, Error(msg)) })
          next_state
        }
        Error(other) -> {
          let err = safe_oauth_refresh_error(other)
          log.warn("mcp_registry", "OAuth token refresh failed", [
            log.str("server", name),
            log.str("error", err),
          ])
          list.each(waiters, fn(w) { process.send(w, Error(err)) })
          base_state
        }
      }
    }
    _, _ ->
      // Stale completion after an explicit update/complete/disconnect/delete.
      state
  }
}

/// Fixed local diagnostics for OAuth refresh failures — never forwards
/// provider-supplied `error_description` or raw HTTP response bodies to logs
/// or tool callers (prevents echoing credentials back into logs, CWE-532).
fn safe_oauth_refresh_error(err: mcp_oauth.OAuthError) -> String {
  case err {
    mcp_oauth.InvalidUrl(..) ->
      "OAuth refresh failed: invalid token endpoint URL"
    mcp_oauth.TransportError(_) -> "OAuth refresh failed: transport error"
    mcp_oauth.ResponseTooLarge(_) -> "OAuth refresh failed: response too large"
    mcp_oauth.HttpError(status, _) ->
      "OAuth refresh failed: HTTP " <> int.to_string(status)
    mcp_oauth.InvalidGrant(_) -> "OAuth refresh rejected (invalid_grant)"
    mcp_oauth.OAuthServerError(_, _, status) ->
      "OAuth refresh failed: server error (HTTP "
      <> int.to_string(status)
      <> ")"
    mcp_oauth.InvalidMetadata(_) -> "OAuth refresh failed: invalid metadata"
    mcp_oauth.InvalidResponse(_) ->
      "OAuth refresh failed: invalid token response"
    mcp_oauth.UnsupportedServer(_) -> "OAuth refresh failed: unsupported server"
  }
}

fn mark_entry_needs_auth(
  state: OAuthManagerState,
  name: String,
  entry: OAuthEntry,
) -> OAuthManagerState {
  let cleared_secrets =
    OAuthSecrets(
      access_token: None,
      refresh_token: None,
      client_secret: entry.secrets.client_secret,
    )
  let persisted_row = case
    encrypt_oauth_secrets(state.key, name, cleared_secrets)
  {
    Error(_) -> {
      log.error(
        "mcp_registry",
        "failed to encrypt cleared OAuth secrets; preserving existing stored row",
        [log.str("server", name)],
      )
      entry.row
    }
    Ok(enc) -> {
      let candidate =
        StoredMcpServerOAuth(
          ..entry.row,
          secrets_encrypted: enc,
          token_expires_at: None,
          updated_at: state.now_s(),
        )
      case state.store.upsert_mcp_server_oauth(candidate) {
        Ok(Nil) -> candidate
        Error(store_err) -> {
          log.error("mcp_registry", "failed to persist cleared OAuth tokens", [
            log.str("server", name),
            log.str("error", store_err),
          ])
          entry.row
        }
      }
    }
  }
  process.send(
    state.registry,
    OAuthNeedsAuth(name, entry.entry_id, persisted_row),
  )
  let updated_entry =
    OAuthEntry(
      ..entry,
      row: persisted_row,
      secrets: cleared_secrets,
      needs_auth: True,
    )
  OAuthManagerState(
    ..state,
    entries: dict.insert(state.entries, name, updated_entry),
  )
}
