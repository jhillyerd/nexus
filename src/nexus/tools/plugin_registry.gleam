//// DB-backed plugin registry and dynamic supervision
//// (`docs/plans/completed/plugin-config.md`, Phase 2).
////
//// Owns the persisted `plugin` rows, AES-256-GCM secret encryption/decryption
//// (AAD = `"plugin:" <> name`), schema validation, dynamic `plugin_sup`
//// (`factory_supervisor`) actor lifecycle, masked metadata reads for Settings,
//// and the live `tools.ProviderTable` projection consumed by `bot_registry`
//// and `thread_registry`.
////
//// Boot posture:
//// - An invalid `NEXUS_ENCRYPTION_KEY` or unreachable store fails boot loudly
////   (matching `provider_registry`).
//// - Individual enabled plugin rows that fail decryption, config validation,
////   or actor startup are logged loudly and placed in `Errored(reason)` (absent
////   from the enabled `ProviderTable`) instead of bricking boot, so the
////   operator can open Settings → Plugins to fix or disable them.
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
import nexus/store.{type Store, type StoredPlugin, StoredPlugin}
import nexus/support/crypto
import nexus/support/log
import nexus/support/rescue
import nexus/support/timing
import nexus/tools
import nexus/tools/net
import nexus/tools/plugin
import nexus/tools/tool_provider.{
  type ConfigField, type Plugin, type PluginDefinition, type ResolvedConfig,
  type ToolDef, BoolField, BuildContext, IntField, ResolvedConfig, SecretField,
  StringField, UrlField,
}

const call_timeout_ms = 10_000

const boot_ask_ms = 5000

const stop_timeout_ms = 2000

/// Argument passed to the `plugin_sup` factory supervisor when starting one
/// compiled-in plugin actor under its pre-minted registered name.
pub type ChildArgument {
  ChildArgument(
    plugin: Plugin,
    name: Name(tool_provider.Msg),
    on_start: fn(Pid, Subject(plugin.SdkMsg)) -> Nil,
  )
}

pub type Factory =
  factory_supervisor.Supervisor(ChildArgument, Subject(plugin.SdkMsg))

/// Builder for the dynamic `plugin_sup` factory supervisor. Uses `Transient`
/// restarts so an unexpected crash restarts the plugin actor under the same
/// registered `Name`, while an intentional `plugin.stop` (disable or
/// reconfigure) exits normally and stays stopped. `on_start` fires on every
/// initial start AND supervisor restart so `plugin_registry` keeps a live
/// `(pid, subject)` handle for graceful stops.
pub fn factory_builder(
  name: Name(factory_supervisor.Message(ChildArgument, Subject(plugin.SdkMsg))),
) -> factory_supervisor.Builder(ChildArgument, Subject(plugin.SdkMsg)) {
  factory_supervisor.worker_child(fn(arg: ChildArgument) {
    case plugin.start_named(arg.plugin, arg.name) {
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

/// Runtime lifecycle status of a compiled-in plugin.
pub type PluginStatus {
  Disabled
  Running
  Errored(reason: String)
}

/// Masked metadata for one compiled-in plugin — safe for Settings UI and logs.
/// Never carries plaintext secret values; `configured_secrets` lists the keys
/// of `SecretField`s that currently have a stored value.
pub type PluginInfo {
  PluginInfo(
    name: String,
    title: String,
    description: String,
    enabled: Bool,
    status: PluginStatus,
    config_schema: List(ConfigField),
    settings: Dict(String, String),
    configured_secrets: List(String),
    tools: List(ToolDef),
  )
}

/// Mutation payload for `Configure`:
/// - `enabled`: desired enabled state.
/// - `settings`: non-secret field values (replaces stored settings).
/// - `secret_updates`: secret keys to set/overwrite (blank values are ignored
///   so submitting an empty password input keeps the existing secret).
/// - `clear_secrets`: secret keys to explicitly remove.
pub type ConfigureParams {
  ConfigureParams(
    enabled: Bool,
    settings: Dict(String, String),
    secret_updates: Dict(String, String),
    clear_secrets: List(String),
  )
}

/// Closed error vocabulary for callers (Settings UI). Fixed/sanitized strings
/// only — never secret values or raw ciphertext.
pub type RegistryError {
  Unknown
  ValidationError(String)
  DecryptFailed
  KeyOperationFailed
  StoreFailed(String)
  StartFailed(String)
}

/// Human-readable description of a registry error.
pub fn describe(error: RegistryError) -> String {
  case error {
    Unknown -> "unknown plugin"
    ValidationError(reason) -> reason
    DecryptFailed -> crypto.describe(crypto.AuthenticationFailed)
    KeyOperationFailed -> "plugin secret encryption failed"
    StoreFailed(reason) -> reason
    StartFailed(reason) -> reason
  }
}

pub type Msg {
  /// All compiled-in plugins as masked metadata, in definition order.
  List(reply: Subject(List(PluginInfo)))
  /// One compiled-in plugin as masked metadata.
  Get(name: String, reply: Subject(Result(PluginInfo, RegistryError)))
  /// Current enabled `ProviderTable` projection (only `Running` plugins).
  ProviderTable(reply: Subject(tools.ProviderTable))
  /// Validate, persist, reconcile actor, and notify subscribers.
  Configure(
    name: String,
    params: ConfigureParams,
    reply: Subject(Result(PluginInfo, RegistryError)),
  )
  /// Toggle enabled state while preserving existing settings & secrets.
  SetEnabled(
    name: String,
    enabled: Bool,
    reply: Subject(Result(PluginInfo, RegistryError)),
  )
  /// Internal: fired by `plugin_sup` on every actor start/restart so
  /// `rec.running` never holds a stale `(pid, subject)` after a `Transient`
  /// crash-restart.
  ActorStarted(name: String, pid: Pid, subject: Subject(plugin.SdkMsg))
}

type RunningActor {
  RunningActor(
    pid: Pid,
    subject: Subject(plugin.SdkMsg),
    entries: tools.ProviderTable,
  )
}

type PluginRecord {
  PluginRecord(
    def: PluginDefinition,
    proc_name: Name(tool_provider.Msg),
    row: Option(StoredPlugin),
    settings: Dict(String, String),
    configured_secrets: List(String),
    status: PluginStatus,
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
    order: List(String),
    records: Dict(String, PluginRecord),
    on_change: fn(tools.ProviderTable) -> Nil,
  )
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/// Start the plugin registry with the release's compiled-in definitions.
pub fn start(
  cfg: Config,
  factory: Factory,
  persistence: Store,
  name: Name(Msg),
  on_change: fn(tools.ProviderTable) -> Nil,
) -> actor.StartResult(Subject(Msg)) {
  start_with_definitions(
    cfg,
    factory,
    persistence,
    name,
    plugin.definitions(),
    on_change,
  )
}

/// Test seam: start the plugin registry with custom `PluginDefinition`s.
pub fn start_with_definitions(
  cfg: Config,
  factory: Factory,
  persistence: Store,
  name: Name(Msg),
  definitions: List(PluginDefinition),
  on_change: fn(tools.ProviderTable) -> Nil,
) -> actor.StartResult(Subject(Msg)) {
  // N plugins × boot budget + slack: a hung plugin costs up to boot_ask_ms
  // here, and exhausting the initialiser timeout would fail the OneForAll
  // boot instead of degrading the row to Errored.
  let init_budget_ms = 10_000 + boot_ask_ms * list.length(definitions)
  actor.new_with_initialiser(init_budget_ms, fn(self) {
    case crypto.decode_key(cfg.encryption_key) {
      Error(error) -> Error(crypto.describe(error))
      Ok(key) ->
        case persistence.list_plugins() {
          Error(error) -> Error("plugin store unreachable: " <> error)
          Ok(rows) -> {
            let row_map =
              list.fold(rows, dict.new(), fn(acc, row: StoredPlugin) {
                dict.insert(acc, row.name, row)
              })
            let order = list.map(definitions, fn(d) { d.name })
            let #(records, _claimed) =
              list.fold(definitions, #(dict.new(), []), fn(acc, def) {
                let #(recs, claimed) = acc
                let proc_name = tool_provider.name(def.name)
                let row = dict.get(row_map, def.name) |> option.from_result
                let record =
                  boot_record(
                    cfg,
                    key,
                    factory,
                    self,
                    def,
                    proc_name,
                    row,
                    claimed,
                  )
                let next_claimed = case record.running {
                  Some(r) -> list.append(dict.keys(r.entries), claimed)
                  None -> claimed
                }
                #(dict.insert(recs, def.name, record), next_claimed)
              })
            actor.initialised(State(
              cfg: cfg,
              key: key,
              factory: factory,
              store: persistence,
              self: self,
              order: order,
              records: records,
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

/// List all compiled-in plugins with masked metadata.
pub fn list_plugins(registry: Subject(Msg)) -> List(PluginInfo) {
  actor.call(registry, call_timeout_ms, List)
}

/// Fetch masked metadata for one compiled-in plugin.
pub fn get_plugin(
  registry: Subject(Msg),
  name: String,
) -> Result(PluginInfo, RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) { Get(name, reply) })
}

/// Current enabled `tools.ProviderTable` projection (only `Running` plugins).
pub fn provider_table(registry: Subject(Msg)) -> tools.ProviderTable {
  actor.call(registry, call_timeout_ms, ProviderTable)
}

/// Validate, persist, and reconcile a plugin's configuration.
pub fn configure(
  registry: Subject(Msg),
  name: String,
  params: ConfigureParams,
) -> Result(PluginInfo, RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) {
    Configure(name, params, reply)
  })
}

/// Toggle a plugin's enabled state while keeping existing settings and secrets.
pub fn set_enabled(
  registry: Subject(Msg),
  name: String,
  enabled: Bool,
) -> Result(PluginInfo, RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) {
    SetEnabled(name, enabled, reply)
  })
}

// ---------------------------------------------------------------------------
// Message loop
// ---------------------------------------------------------------------------

fn handle(state: State, msg: Msg) -> actor.Next(State, Msg) {
  case msg {
    List(reply) -> {
      let infos =
        list.filter_map(state.order, fn(name) {
          dict.get(state.records, name)
          |> result.map(fn(rec) { to_info(state.key, rec) })
        })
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

    ProviderTable(reply) -> {
      process.send(reply, build_provider_table(state))
      actor.continue(state)
    }

    Configure(name, params, reply) -> {
      let #(next_state, res) = handle_configure(state, name, params)
      process.send(reply, res)
      actor.continue(next_state)
    }

    SetEnabled(name, enabled, reply) -> {
      let #(next_state, res) = handle_set_enabled(state, name, enabled)
      process.send(reply, res)
      actor.continue(next_state)
    }

    ActorStarted(name, pid, subject) ->
      case dict.get(state.records, name) {
        Ok(PluginRecord(running: Some(running), ..) as rec) -> {
          let updated =
            PluginRecord(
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

fn boot_record(
  cfg: Config,
  key: BitArray,
  factory: Factory,
  self: Subject(Msg),
  def: PluginDefinition,
  proc_name: Name(tool_provider.Msg),
  row: Option(StoredPlugin),
  claimed_tools: List(String),
) -> PluginRecord {
  case row {
    None ->
      PluginRecord(
        def: def,
        proc_name: proc_name,
        row: None,
        settings: dict.new(),
        configured_secrets: [],
        status: Disabled,
        running: None,
      )

    Some(stored) -> {
      let parsed_settings = parse_string_dict(stored.settings_json)
      case stored.enabled {
        // Disabled rows are NOT decrypted at boot (docs/plans/completed/plugin-config.md).
        False ->
          PluginRecord(
            def: def,
            proc_name: proc_name,
            row: Some(stored),
            settings: result.unwrap(parsed_settings, dict.new()),
            configured_secrets: [],
            status: Disabled,
            running: None,
          )

        True ->
          case
            boot_start_enabled(
              cfg,
              key,
              factory,
              self,
              def,
              proc_name,
              stored,
              claimed_tools,
            )
          {
            Ok(#(settings, secret_keys, running)) ->
              PluginRecord(
                def: def,
                proc_name: proc_name,
                row: Some(stored),
                settings: settings,
                configured_secrets: secret_keys,
                status: Running,
                running: Some(running),
              )
            Error(reason) -> {
              log.error("plugin_registry", "enabled plugin failed at boot", [
                log.str("plugin", def.name),
                log.str("error", reason),
              ])
              PluginRecord(
                def: def,
                proc_name: proc_name,
                row: Some(stored),
                settings: result.unwrap(parsed_settings, dict.new()),
                configured_secrets: [],
                status: Errored(reason),
                running: None,
              )
            }
          }
      }
    }
  }
}

fn boot_start_enabled(
  cfg: Config,
  key: BitArray,
  factory: Factory,
  self: Subject(Msg),
  def: PluginDefinition,
  proc_name: Name(tool_provider.Msg),
  stored: StoredPlugin,
  claimed_tools: List(String),
) -> Result(#(Dict(String, String), List(String), RunningActor), String) {
  use settings <- result.try(
    parse_string_dict(stored.settings_json)
    |> result.map_error(fn(_) { "stored settings_json is not a valid object" }),
  )
  use secrets <- result.try(decrypt_secrets(
    key,
    def.name,
    stored.secrets_encrypted,
  ))
  use resolved <- result.try(validate_and_resolve(
    def.config_schema,
    settings,
    secrets,
    True,
  ))
  use built <- result.try(build_and_validate_plugin(cfg, def, resolved))
  use running <- result.try(start_actor(
    cfg,
    factory,
    self,
    def.name,
    built,
    proc_name,
    claimed_tools,
  ))
  Ok(#(resolved.settings, sorted_keys(secrets), running))
}

// ---------------------------------------------------------------------------
// Live mutations (Configure / SetEnabled)
// ---------------------------------------------------------------------------

fn handle_configure(
  state: State,
  name: String,
  params: ConfigureParams,
) -> #(State, Result(PluginInfo, RegistryError)) {
  case dict.get(state.records, name) {
    Error(Nil) -> #(state, Error(Unknown))
    Ok(rec) -> {
      let existing_env = case rec.row {
        Some(r) -> r.secrets_encrypted
        None -> None
      }
      let secret_keys_allowed = secret_field_keys(rec.def.config_schema)
      let has_secret_mutation =
        !list.is_empty(params.clear_secrets)
        || list.any(dict.to_list(params.secret_updates), fn(pair) {
          string.trim(pair.1) != ""
        })

      // Step 1: resolve secrets (preserve existing unless cleared/overwritten;
      // allow recovery from undecryptable envelopes when clearing/overwriting
      // or saving disabled).
      let secrets_step = case existing_env {
        None -> Ok(#(Some(dict.new()), None))
        Some(env) ->
          case decrypt_secrets(state.key, name, Some(env)) {
            Ok(existing_secrets) -> Ok(#(Some(existing_secrets), None))
            Error(_) ->
              case has_secret_mutation, params.enabled {
                True, _ -> Ok(#(Some(dict.new()), None))
                False, False -> Ok(#(None, Some(env)))
                False, True -> Error(DecryptFailed)
              }
          }
      }

      case secrets_step {
        Error(err) -> #(state, Error(err))
        Ok(#(maybe_base_secrets, preserve_raw_env)) -> {
          let merged_secrets_opt = case maybe_base_secrets {
            None -> None
            Some(base) -> {
              let cleared =
                list.fold(params.clear_secrets, base, fn(acc, k) {
                  dict.delete(acc, k)
                })
              let updated =
                list.fold(
                  dict.to_list(params.secret_updates),
                  cleared,
                  fn(acc, pair) {
                    let #(k, v) = pair
                    let trimmed = string.trim(v)
                    case
                      trimmed != "" && list.contains(secret_keys_allowed, k)
                    {
                      True -> dict.insert(acc, k, trimmed)
                      False -> acc
                    }
                  },
                )
              Some(updated)
            }
          }
          let merged_secrets = option.unwrap(merged_secrets_opt, dict.new())

          // Step 2: validate schema (and build if enabling).
          case
            validate_and_resolve(
              rec.def.config_schema,
              params.settings,
              merged_secrets,
              params.enabled,
            )
          {
            Error(reason) -> #(state, Error(ValidationError(reason)))
            Ok(resolved) -> {
              let build_check = case params.enabled {
                False -> Ok(None)
                True ->
                  build_and_validate_plugin(state.cfg, rec.def, resolved)
                  |> result.map(Some)
                  |> result.map_error(ValidationError)
              }
              case build_check {
                Error(err) -> #(state, Error(err))
                Ok(maybe_built) -> {
                  // Step 3: encrypt secrets (or preserve raw untouched bytes).
                  let encrypted_step = case merged_secrets_opt {
                    None -> Ok(preserve_raw_env)
                    Some(secrets_dict) ->
                      encrypt_secrets(state.key, name, secrets_dict)
                  }
                  case encrypted_step {
                    Error(err) -> #(state, Error(err))
                    Ok(secrets_encrypted) -> {
                      let now = timing.wall_now_s()
                      let created_at = case rec.row {
                        Some(r) -> r.created_at
                        None -> now
                      }
                      let new_row =
                        StoredPlugin(
                          name: name,
                          enabled: params.enabled,
                          settings_json: encode_string_dict(resolved.settings),
                          secrets_encrypted: secrets_encrypted,
                          key_version: 1,
                          created_at: created_at,
                          updated_at: now,
                        )
                      // Step 4: persist FIRST.
                      case state.store.upsert_plugin(new_row) {
                        Error(err) -> #(state, Error(StoreFailed(err)))
                        Ok(Nil) ->
                          reconcile_after_persist(
                            state,
                            rec,
                            new_row,
                            resolved.settings,
                            case merged_secrets_opt {
                              Some(s) -> sorted_keys(s)
                              None -> []
                            },
                            maybe_built,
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
}

fn handle_set_enabled(
  state: State,
  name: String,
  enabled: Bool,
) -> #(State, Result(PluginInfo, RegistryError)) {
  case dict.get(state.records, name) {
    Error(Nil) -> #(state, Error(Unknown))
    Ok(rec) ->
      case enabled {
        // Disabling must succeed even if stored secrets are undecryptable.
        False -> {
          let now = timing.wall_now_s()
          let new_row = case rec.row {
            Some(existing) ->
              StoredPlugin(..existing, enabled: False, updated_at: now)
            None ->
              StoredPlugin(
                name: name,
                enabled: False,
                settings_json: encode_string_dict(rec.settings),
                secrets_encrypted: None,
                key_version: 1,
                created_at: now,
                updated_at: now,
              )
          }
          case state.store.upsert_plugin(new_row) {
            Error(err) -> #(state, Error(StoreFailed(err)))
            Ok(Nil) ->
              reconcile_after_persist(
                state,
                rec,
                new_row,
                rec.settings,
                rec.configured_secrets,
                None,
              )
          }
        }

        // Enabling validates & builds using the stored settings + secrets.
        True ->
          handle_configure(
            state,
            name,
            ConfigureParams(
              enabled: True,
              settings: rec.settings,
              secret_updates: dict.new(),
              clear_secrets: [],
            ),
          )
      }
  }
}

fn reconcile_after_persist(
  state: State,
  rec: PluginRecord,
  new_row: StoredPlugin,
  settings: Dict(String, String),
  configured_secrets: List(String),
  maybe_built: Option(Plugin),
) -> #(State, Result(PluginInfo, RegistryError)) {
  // Always stop any existing actor first so the pre-minted Name is free.
  let stop_res = case rec.running {
    Some(running) -> stop_actor(running)
    None -> Ok(Nil)
  }

  case stop_res, maybe_built {
    Error(reason), _ -> {
      log.error("plugin_registry", "plugin actor failed to stop cleanly", [
        log.str("plugin", rec.def.name),
        log.str("error", reason),
      ])
      #(state, Error(StartFailed(reason)))
    }
    Ok(Nil), None -> {
      let updated_rec =
        PluginRecord(
          ..rec,
          row: Some(new_row),
          settings: settings,
          configured_secrets: configured_secrets,
          status: Disabled,
          running: None,
        )
      let next_state =
        State(
          ..state,
          records: dict.insert(state.records, rec.def.name, updated_rec),
        )
      notify_change(next_state)
      #(next_state, Ok(to_info(next_state.key, updated_rec)))
    }

    Ok(Nil), Some(built) -> {
      let claimed_by_others = claimed_tool_names_excluding(state, rec.def.name)
      case
        start_actor(
          state.cfg,
          state.factory,
          state.self,
          rec.def.name,
          built,
          rec.proc_name,
          claimed_by_others,
        )
      {
        Ok(running) -> {
          let updated_rec =
            PluginRecord(
              ..rec,
              row: Some(new_row),
              settings: settings,
              configured_secrets: configured_secrets,
              status: Running,
              running: Some(running),
            )
          let next_state =
            State(
              ..state,
              records: dict.insert(state.records, rec.def.name, updated_rec),
            )
          notify_change(next_state)
          #(next_state, Ok(to_info(next_state.key, updated_rec)))
        }

        Error(reason) -> {
          log.error("plugin_registry", "plugin actor failed to start", [
            log.str("plugin", rec.def.name),
            log.str("error", reason),
          ])
          let updated_rec =
            PluginRecord(
              ..rec,
              row: Some(new_row),
              settings: settings,
              configured_secrets: configured_secrets,
              status: Errored(reason),
              running: None,
            )
          let next_state =
            State(
              ..state,
              records: dict.insert(state.records, rec.def.name, updated_rec),
            )
          notify_change(next_state)
          #(next_state, Error(StartFailed(reason)))
        }
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Actor lifecycle helpers
// ---------------------------------------------------------------------------

fn start_actor(
  cfg: Config,
  factory: Factory,
  self: Subject(Msg),
  def_name: String,
  built: Plugin,
  proc_name: Name(tool_provider.Msg),
  claimed_tools: List(String),
) -> Result(RunningActor, String) {
  let arg =
    ChildArgument(plugin: built, name: proc_name, on_start: fn(pid, subject) {
      process.send(self, ActorStarted(def_name, pid, subject))
    })
  use started <- result.try(
    case rescue.rescue(fn() { factory_supervisor.start_child(factory, arg) }) {
      Error(crash) -> Error("plugin_sup start crashed: " <> crash)
      Ok(Error(_)) -> Error("plugin actor failed to start")
      Ok(Ok(started)) -> Ok(started)
    },
  )
  case tool_provider.list_tools(proc_name, boot_ask_ms) {
    Error(reason) -> {
      let _ = stop_pid_subject(started.pid, started.data)
      Error(
        "plugin '" <> built.name <> "' did not answer ListTools: " <> reason,
      )
    }
    Ok(defs) ->
      case
        plugin.catalog_entries(
          default_timeout_ms: cfg.plugin_timeout_ms,
          max_output_chars: cfg.plugin_max_output_chars,
          p: built,
          name: proc_name,
          table: dict.new(),
          defs: defs,
        )
      {
        Error(reason) -> {
          let _ = stop_pid_subject(started.pid, started.data)
          Error(reason)
        }
        Ok(entries) ->
          case
            list.find(dict.keys(entries), fn(q) {
              list.contains(claimed_tools, q)
            })
          {
            Ok(dup) -> {
              let _ = stop_pid_subject(started.pid, started.data)
              Error(
                "plugin '"
                <> built.name
                <> "' refused registration: duplicate qualified tool '"
                <> dup
                <> "' already claimed by another plugin",
              )
            }
            Error(Nil) ->
              Ok(RunningActor(
                pid: started.pid,
                subject: started.data,
                entries: entries,
              ))
          }
      }
  }
}

fn claimed_tool_names_excluding(
  state: State,
  exclude_plugin: String,
) -> List(String) {
  dict.fold(state.records, [], fn(acc, name, rec) {
    case name == exclude_plugin, rec.running {
      False, Some(running) -> list.append(dict.keys(running.entries), acc)
      _, _ -> acc
    }
  })
}

fn stop_actor(running: RunningActor) -> Result(Nil, String) {
  stop_pid_subject(running.pid, running.subject)
}

/// Gracefully stop a running plugin actor via `plugin.stop` (normal exit so
/// `supervision.Transient` does NOT restart it). Never calls `process.kill`,
/// which is an abnormal exit that would trigger a `Transient` restart under
/// the same registered name.
fn stop_pid_subject(
  pid: Pid,
  subject: Subject(plugin.SdkMsg),
) -> Result(Nil, String) {
  case process.is_alive(pid) {
    False -> Ok(Nil)
    True -> {
      let mon = process.monitor(pid)
      let _ = rescue.rescue(fn() { plugin.stop(subject) })
      let selector =
        process.new_selector()
        |> process.select_specific_monitor(mon, fn(_) { Nil })
      case process.selector_receive(selector, stop_timeout_ms) {
        Ok(Nil) -> Ok(Nil)
        Error(Nil) -> {
          process.demonitor_process(mon)
          Error("plugin actor did not stop within timeout")
        }
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Schema validation, encryption, and projections
// ---------------------------------------------------------------------------

fn build_and_validate_plugin(
  cfg: Config,
  def: PluginDefinition,
  resolved: ResolvedConfig,
) -> Result(Plugin, String) {
  let ctx = BuildContext(http_fetch_timeout_ms: cfg.http_fetch_timeout_ms)
  use built <- result.try(def.build(ctx, resolved))
  use Nil <- result.try(plugin.validate_plugin(built))
  Ok(built)
}

/// Validate `settings` + `secrets` against `schema`.
/// When `enforce_required` is `True` (enabling), required fields must be
/// present and non-blank (after applying any field default). Format checks
/// (`UrlField`, `IntField`, `BoolField`) run on every non-blank value even
/// when saving disabled.
pub fn validate_and_resolve(
  schema: List(ConfigField),
  settings: Dict(String, String),
  secrets: Dict(String, String),
  enforce_required: Bool,
) -> Result(ResolvedConfig, String) {
  use #(clean_settings, clean_secrets) <- result.try(
    list.try_fold(schema, #(dict.new(), dict.new()), fn(acc, field) {
      let #(s_acc, sec_acc) = acc
      case field.kind {
        SecretField -> {
          let raw =
            dict.get(secrets, field.key)
            |> result.unwrap("")
            |> string.trim
          case raw, field.required && enforce_required {
            "", True -> Error(field.label <> " is required")
            "", False -> Ok(#(s_acc, sec_acc))
            val, _ -> Ok(#(s_acc, dict.insert(sec_acc, field.key, val)))
          }
        }
        kind -> {
          let submitted =
            dict.get(settings, field.key)
            |> result.unwrap("")
            |> string.trim
          let effective = case submitted {
            "" -> option.unwrap(field.default, "") |> string.trim
            val -> val
          }
          case effective, field.required && enforce_required {
            "", True -> Error(field.label <> " is required")
            "", False -> Ok(#(s_acc, sec_acc))
            val, _ -> {
              use normalized <- result.try(validate_field_value(
                field.label,
                kind,
                val,
              ))
              Ok(#(dict.insert(s_acc, field.key, normalized), sec_acc))
            }
          }
        }
      }
    }),
  )
  Ok(ResolvedConfig(settings: clean_settings, secrets: clean_secrets))
}

fn validate_field_value(
  label: String,
  kind: tool_provider.FieldKind,
  value: String,
) -> Result(String, String) {
  case kind {
    StringField -> Ok(value)
    UrlField ->
      net.validate_url(value, True)
      |> result.map(fn(_) { value })
      |> result.map_error(fn(reason) { label <> ": " <> reason })
    IntField ->
      case int.parse(value) {
        Ok(n) -> Ok(int.to_string(n))
        Error(Nil) -> Error(label <> " must be an integer")
      }
    BoolField ->
      case string.lowercase(value) {
        "true" -> Ok("true")
        "false" -> Ok("false")
        _ -> Error(label <> " must be true or false")
      }
    SecretField -> Ok(value)
  }
}

fn secret_field_keys(schema: List(ConfigField)) -> List(String) {
  list.filter_map(schema, fn(f) {
    case f.kind {
      SecretField -> Ok(f.key)
      _ -> Error(Nil)
    }
  })
}

fn aad(plugin_name: String) -> String {
  "plugin:" <> plugin_name
}

fn decrypt_secrets(
  key: BitArray,
  plugin_name: String,
  envelope: Option(BitArray),
) -> Result(Dict(String, String), String) {
  case envelope {
    None -> Ok(dict.new())
    Some(bytes) -> {
      use plaintext <- result.try(
        crypto.decrypt(key, aad(plugin_name), bytes)
        |> result.map_error(crypto.describe),
      )
      parse_string_dict(plaintext)
      |> result.map_error(fn(_) { "decrypted secrets payload is invalid JSON" })
    }
  }
}

fn encrypt_secrets(
  key: BitArray,
  plugin_name: String,
  secrets: Dict(String, String),
) -> Result(Option(BitArray), RegistryError) {
  case dict.is_empty(secrets) {
    True -> Ok(None)
    False -> {
      let payload = encode_string_dict(secrets)
      crypto.encrypt(key, aad(plugin_name), payload)
      |> result.map(Some)
      |> result.replace_error(KeyOperationFailed)
    }
  }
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

fn to_info(key: BitArray, rec: PluginRecord) -> PluginInfo {
  let enabled = case rec.row {
    Some(r) -> r.enabled
    None -> False
  }
  // For disabled/errored rows whose secrets were not decrypted at boot,
  // lazily derive configured secret key names (never values) on read;
  // undecryptable envelopes degrade cleanly to [].
  let configured_secrets = case rec.configured_secrets, rec.row {
    [], Some(StoredPlugin(secrets_encrypted: Some(env), ..)) ->
      case decrypt_secrets(key, rec.def.name, Some(env)) {
        Ok(secrets) -> sorted_keys(secrets)
        Error(_) -> []
      }
    keys, _ -> keys
  }
  PluginInfo(
    name: rec.def.name,
    title: rec.def.title,
    description: rec.def.description,
    enabled: enabled,
    status: rec.status,
    config_schema: rec.def.config_schema,
    settings: rec.settings,
    configured_secrets: configured_secrets,
    tools: rec.def.tools,
  )
}

fn build_provider_table(state: State) -> tools.ProviderTable {
  list.fold(state.order, dict.new(), fn(acc, name) {
    case dict.get(state.records, name) {
      Ok(PluginRecord(running: Some(running), ..)) ->
        dict.merge(acc, running.entries)
      _ -> acc
    }
  })
}

fn notify_change(state: State) -> Nil {
  let table = build_provider_table(state)
  let _ = rescue.rescue(fn() { state.on_change(table) })
  Nil
}
