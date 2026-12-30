//// The bot registry (docs/plans/completed/bots.md, Phase 1 — issue #74): the
//// small actor that owns bot rows between the store and everything
//// else. The provider-registry pattern MINUS its security machinery:
//// bots carry no key material, so there is no envelope to
//// decrypt-validate at boot, no resolve memo, and no network call ever
//// runs inside it (nothing `ListModels`-like to quarantine).
////
//// State is the whole table loaded once at start — an unreachable
//// store fails boot loudly, exactly like the provider registry — with
//// write-through CRUD on top and the in-state duplicate-name pre-check
//// answering before the `bot_name` unique index (the cross-instance
//// backstop, surfaced as `StoreFailed`). Unlike providers there is
//// nothing to validate at load: a bot row cannot be invalid at rest,
//// and a stale model alias is legitimate (aliases are not validated
//// at thread create either — a dead alias fails its first turn at
//// stream time; see `nexus/thread/thread_create`).
////
//// **No registry-to-registry edges** (ARCHITECTURE.md §8): this actor
//// never resolves providers — `bot.provider_id` existence is validated
//// by the CALLERS (web/UI) against the provider registry they already
//// hold, with `ON DELETE RESTRICT` as the backstop. Symmetrically, the
//// provider registry's delete guard counts bots through the STORE
//// (`count_bots_for_provider`), never through a call in here.
//// Create-from-bot orchestration lives with its callers too, in
//// `nexus/thread/thread_create` — the one creation path web and the UI
//// runtime share.

import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}

import gleam/order
import gleam/otp/actor
import gleam/result
import gleam/string
import nexus/bot
import nexus/skill
import nexus/store.{type Store, type StoredBot}
import nexus/support/timing
import nexus/workspace/gc as workspace_gc

/// The tool-catalog seam (bots plan P2): a submitted name list → the
/// normalized list, or a reason string when some name is not in the
/// catalog. Boot wires `tools.by_names_with(cfg, providers, _)` — the
/// compiled catalog ∪ the boot-built provider table — validation
/// against the SAME registry that builds the schemas — so this actor
/// stays decoupled from the config and the tool modules (the same
/// injected-fn pattern as the thread registry's `ResolveProvider`).
pub type ValidateTools =
  fn(List(String)) -> Result(List(String), String)

/// The MCP-server validation seam: a submitted list of whole MCP server names
/// → the validated list, or a reason string when any server is unknown.
pub type ValidateMcpServers =
  fn(List(String)) -> Result(List(String), String)

/// The skill-catalog validation seam (`docs/plans/skills.md`, Phase 1): a
/// submitted list of canonical skill refs (`sk<N>`, `builtin:<name>`,
/// `disk:<name>`) → the validated list, or a reason string when any ref is
/// unknown or two refs resolve to the same skill name.
pub type ValidateSkills =
  fn(List(String)) -> Result(List(String), String)

/// Where a catalog tool originates (issue #162): mirrors
/// `tools.ToolSource` so the bot registry stays decoupled from the tool
/// modules while the settings UI can group built-ins and plugins cleanly.
pub type ToolSource {
  Builtin
  Plugin(provider: String)
}

/// One tool in the pinnable catalog (issues #121, #162): wire name,
/// resolved human-facing `title` (explicit `title` or truncated
/// `description` fallback), full `description`, source, and whether it
/// belongs to this deployment's default bot toolset (`is_default`).
pub type CatalogTool {
  CatalogTool(
    name: String,
    title: String,
    description: String,
    source: ToolSource,
    is_default: Bool,
  )
}

/// The pinnable tool catalog (issues #121, #162): every compiled-in and plugin
/// tool a submitted toolset may contain, for the bot forms' checkbox list.
pub type ToolCatalog {
  ToolCatalog(tools: List(CatalogTool))
}

/// The catalog enumeration seam: boot wires
/// `tools.catalog(providers, foreign)` wrapped into a `ToolCatalog` —
/// the same ONE values the validate closure captured. Tests pass a
/// canned value (the ask may block on live per-server asks inside the
/// closure, so tests never wire a live one).
pub type CatalogFn =
  fn() -> ToolCatalog

/// Closed error vocabulary for callers (the HTTP layer maps it onto
/// 400/404/409/502, exactly like `provider_registry.RegistryError`).
/// Fixed strings only.
pub type RegistryError {
  /// No bot with that id.
  Unknown
  InvalidName
  /// The reserved roster-message author name (environments plan
  /// Phase 1) — surfaced separately from InvalidName so the message
  /// names the actual restriction (cubic PR review).
  ReservedName
  InvalidModel
  /// Create/rename onto an existing bot's name (unique).
  DuplicateName
  /// A submitted toolset was structurally malformed (all-blank) or
  /// named a tool outside the compiled-in catalog (bots plan P2). The
  /// reason is the structural text or the catalog checker's ("unknown
  /// tool name: …").
  InvalidTools(reason: String)
  /// A submitted MCP server list was structurally malformed (all-blank) or
  /// named an unknown MCP server.
  InvalidMcpServers(reason: String)
  /// A submitted context window was below `bot.min_context_window` (4096).
  InvalidContextWindow
  /// One or more submitted proxy domain allowlist entries were malformed.
  InvalidWorkspaceDomains(reason: String)
  /// A submitted skill_ids list was malformed, named an unknown skill, had
  /// conflicting duplicate resolved names, or enabled skills on a chat-only
  /// bot.
  InvalidSkills(reason: String)
  /// One or more schedules reference this bot (enabled or disabled).
  ReferencedBySchedules(names: List(String))
  /// The store refused or failed; carries the seam's sanitized text.
  StoreFailed(String)
}

/// Fixed human-readable error text.
pub fn describe(error: RegistryError) -> String {
  case error {
    Unknown -> "unknown bot"
    InvalidName -> bot.describe(bot.InvalidName)
    ReservedName -> bot.describe(bot.ReservedName)
    InvalidModel -> bot.describe(bot.InvalidModel)
    DuplicateName -> "bot name already exists (names are case-insensitive)"
    InvalidTools(reason) -> reason
    InvalidMcpServers(reason) -> reason
    InvalidContextWindow -> bot.describe(bot.InvalidContextWindow)
    InvalidWorkspaceDomains(reason) -> reason
    InvalidSkills(reason) -> reason
    ReferencedBySchedules(names) ->
      "cannot delete bot: referenced by schedule(s): "
      <> string.join(names, ", ")
    StoreFailed(reason) -> reason
  }
}

pub type Msg {
  /// All bots, name-then-id sorted (the settings list's order).
  List(reply: Subject(Result(List(StoredBot), RegistryError)))
  /// One bot.
  Get(id: String, reply: Subject(Result(StoredBot, RegistryError)))
  /// Create a bot. `provider_id` is NOT validated here — the caller
  /// checks it against the provider registry (no cross-registry edge);
  /// the FK is the backstop.
  Create(
    params: bot.BotParams,
    reply: Subject(Result(StoredBot, RegistryError)),
  )
  /// PATCH: present fields replace, absent keep (see `bot.BotUpdate`'s
  /// two field classes). Existence is pre-checked in state because the
  /// SQL's empty-match update is a deliberate no-op.
  Update(
    id: String,
    patch: bot.BotUpdate,
    reply: Subject(Result(StoredBot, RegistryError)),
  )
  /// Hard delete. No guard: `thread.bot_id` is ON DELETE SET NULL
  /// (provenance only), so deleting a bot orphans nothing.
  Delete(id: String, reply: Subject(Result(Nil, RegistryError)))
  /// Duplicate a bot's config into a NEW bot row: every template field
  /// (provider, model, prompt, toolset, MCP servers, workspace policy)
  /// copies verbatim; the clone gets a fresh minted id, an open inbound
  /// gate (like any create), and a collision-free display name —
  /// `"<name> copy"`, then `"<name> copy 2"`, `"<name> copy 3"`, …
  /// against the healed table (the same case-insensitive rule as every
  /// other name check). The copy runs through the create validation
  /// path, so a toolset naming a since-removed tool fails loudly here,
  /// never silently dropped.
  Clone(id: String, reply: Subject(Result(StoredBot, RegistryError)))
  /// The pinnable tool catalog (issue #121) — the same boot-injected
  /// truth the validate seam checks against, enumerated for the bot
  /// forms' checkbox list. The closure's live per-server asks must not
  /// stall unrelated bot CRUD, so the actor does NOT run it inline: it
  /// spawns an unlinked worker and the result comes back through
  /// `CatalogDone`, replying to this ask's caller. The caller's
  /// timeout (generous, fixed) is the bound if the worker dies.
  /// (`Catalog`, not `ToolCatalog` — the type constructor below owns
  /// that name.)
  Catalog(reply: Subject(ToolCatalog))
  /// Internal: the catalog worker's result, routed back through the
  /// actor to reply to the ask it belongs to. Harmless if forged — it
  /// just answers a catalog.
  CatalogDone(reply: Subject(ToolCatalog), catalog: ToolCatalog)
}

type State {
  State(
    /// The loaded table, by id — the actor's source of truth for
    /// existence and the duplicate-name pre-check.
    rows: Dict(String, StoredBot),
    /// ID minting only (`b<N>`), seeded past every stored id at boot.
    counter: Int,
    store: Store,
    /// The catalog check every submitted toolset passes through (see
    /// `ValidateTools`).
    validate_tools: ValidateTools,
    /// The MCP server check every submitted `mcp_servers` list passes through.
    validate_mcp_servers: ValidateMcpServers,
    /// The skill check every submitted `skill_ids` list passes through.
    validate_skills: ValidateSkills,
    /// The pinnable-catalog enumeration (see `CatalogFn`, issue #121).
    tool_catalog: CatalogFn,
    /// The actor's own subject — the catalog worker routes its result
    /// back through here (see the `Catalog` arm).
    self: Subject(Msg),
  )
}

/// Build the default store-backed skill validation closure (no cross-registry
/// actor call): checks every canonical ref (`sk<N>`, `builtin:<name>`,
/// `disk:<name>`) against `store.list_skills()` + `static_sources` and
/// refuses conflicting duplicate resolved names.
pub fn store_validate_skills(
  persistence: Store,
  static_sources: List(skill.SkillSource),
) -> ValidateSkills {
  fn(refs) {
    case refs {
      [] -> Ok([])
      _ ->
        case persistence.list_skills() {
          Error(err) -> Error("skill store unavailable: " <> err)
          Ok(db_skills) -> {
            let db_by_id =
              list.fold(db_skills, dict.new(), fn(acc, s) {
                dict.insert(acc, s.id, s.name)
              })
            let static_by_key =
              static_sources
              |> list.flat_map(fn(src) { src.list() })
              |> list.fold(dict.new(), fn(acc, sum) {
                dict.insert(acc, #(sum.source, sum.name), sum.name)
              })
            use resolved_names <- result.try(
              list.try_map(refs, fn(ref_str) {
                case skill.parse_ref(ref_str) {
                  Error(reason) -> Error(reason)
                  Ok(skill.DbRef(id)) ->
                    case dict.get(db_by_id, id) {
                      Ok(name) -> Ok(name)
                      Error(Nil) -> Error("unknown skill: " <> id)
                    }
                  Ok(skill.StaticRef(src, name)) ->
                    case dict.get(static_by_key, #(src, name)) {
                      Ok(resolved) -> Ok(resolved)
                      Error(Nil) -> Error("unknown skill: " <> ref_str)
                    }
                }
              }),
            )
            case first_duplicate(resolved_names, dict.new()) {
              Some(dup) -> Error("conflicting duplicate skill name: " <> dup)
              None -> Ok(refs)
            }
          }
        }
    }
  }
}

fn first_duplicate(
  names: List(String),
  seen: Dict(String, Nil),
) -> Option(String) {
  case names {
    [] -> None
    [head, ..tail] ->
      case dict.has_key(seen, head) {
        True -> Some(head)
        False -> first_duplicate(tail, dict.insert(seen, head, Nil))
      }
  }
}

/// Start the registry actor (boot and tests) using the default store-backed
/// DB skill validator (no static sources). See `start_with_skills` for
/// wiring built-in/static skill sources at boot.
pub fn start(
  persistence: Store,
  name: process.Name(Msg),
  validate_tools: ValidateTools,
  validate_mcp_servers: ValidateMcpServers,
  tool_catalog: CatalogFn,
) -> actor.StartResult(Subject(Msg)) {
  start_with_skills(
    persistence,
    name,
    validate_tools,
    validate_mcp_servers,
    store_validate_skills(persistence, []),
    tool_catalog,
  )
}

/// Start the registry actor with an explicit `ValidateSkills` closure
/// (wired in `boot.gleam` against `store` + boot-loaded static `SkillSource`s).
pub fn start_with_skills(
  persistence: Store,
  name: process.Name(Msg),
  validate_tools: ValidateTools,
  validate_mcp_servers: ValidateMcpServers,
  validate_skills: ValidateSkills,
  tool_catalog: CatalogFn,
) -> actor.StartResult(Subject(Msg)) {
  let builder =
    actor.new_with_initialiser(5000, fn(self) {
      case persistence.list_bots() {
        Error(error) -> Error("bot store unreachable: " <> error)
        Ok(rows) ->
          actor.initialised(State(
            rows: rows_by_id(rows),
            counter: max_bot_counter(rows),
            store: persistence,
            validate_tools: validate_tools,
            validate_mcp_servers: validate_mcp_servers,
            validate_skills: validate_skills,
            tool_catalog: tool_catalog,
            self: self,
          ))
          |> actor.returning(self)
          |> actor.selecting(process.new_selector() |> process.select(self))
          |> Ok
      }
    })
    |> actor.on_message(handle)
    |> actor.named(name)
  actor.start(builder)
}

fn rows_by_id(rows: List(StoredBot)) -> Dict(String, StoredBot) {
  list.fold(rows, dict.new(), fn(rows, row) { dict.insert(rows, row.id, row) })
}

/// The highest numeric suffix among `b<N>`-shaped ids, so freshly
/// minted ids never collide with stored bots (same scheme as the
/// provider registry's `p<N>`).
fn max_bot_counter(rows: List(StoredBot)) -> Int {
  rows
  |> list.fold(0, fn(max, row) {
    case string.split(row.id, on: "b") {
      ["", suffix] ->
        case int.parse(suffix) {
          Ok(n) -> int.max(max, n)
          Error(_) -> max
        }
      _ -> max
    }
  })
}

fn handle(state: State, msg: Msg) -> actor.Next(State, Msg) {
  case msg {
    List(reply) -> {
      let bots =
        state.rows
        |> dict.values
        |> list.sort(fn(a, b) {
          case string.compare(a.name, b.name) {
            order.Eq -> string.compare(a.id, b.id)
            other -> other
          }
        })
      process.send(reply, Ok(bots))
      actor.continue(state)
    }

    Get(id, reply) ->
      case dict.get(state.rows, id) {
        Ok(row) -> {
          process.send(reply, Ok(row))
          actor.continue(state)
        }
        Error(_) -> {
          process.send(reply, Error(Unknown))
          actor.continue(state)
        }
      }

    Create(params, reply) -> {
      // The counter is seeded past the stored table at BOOT only, but
      // another nexus over the SAME store (the e2e rig runs three
      // instances on one database) mints with its own counter, and its
      // rows never reach this actor's memory — minting from the boot
      // seed alone collides on bot_pkey and answers StoreFailed. Every
      // create therefore re-reads the table and heals BOTH halves from
      // it: the counter re-seeds past every stored id (no id minted
      // elsewhere is minted again here) and the rows dict absorbs the
      // externally-minted rows (List and the duplicate-name pre-check
      // stop serving a stale view). One rare-path read; the store's
      // pkey/name constraints stay the last-resort backstop.
      let #(rows, counter) = case state.store.list_bots() {
        Ok(fresh) -> #(
          list.fold(fresh, state.rows, fn(rows, row) {
            dict.insert(rows, row.id, row)
          }),
          int.max(state.counter, max_bot_counter(fresh)),
        )
        Error(_) -> #(state.rows, state.counter)
      }
      let counter = counter + 1
      let id = "b" <> int.to_string(counter)
      // The pre-check reads the HEALED rows: a name minted by another
      // instance answers DuplicateName (409), not the store's
      // unique-name backstop via StoreFailed (502).
      case create_row(State(..state, rows: rows), id, params) {
        Error(error) -> {
          process.send(reply, Error(error))
          actor.continue(state)
        }
        Ok(row) ->
          case state.store.insert_bot(row) {
            Error(error) -> {
              // bot_pkey / bot_name are the multi-instance backstop;
              // the registry's own pre-check covers the normal path.
              process.send(reply, Error(StoreFailed(error)))
              actor.continue(state)
            }
            Ok(Nil) -> {
              process.send(reply, Ok(row))
              actor.continue(
                State(
                  ..state,
                  rows: dict.insert(rows, id, row),
                  counter: counter,
                ),
              )
            }
          }
      }
    }

    Update(id, patch, reply) ->
      case dict.get(state.rows, id) {
        Error(_) -> {
          // Existence is pre-checked HERE because the SQL's empty-match
          // update is a deliberate no-op — without this a PATCH of a
          // deleted id would silently "succeed" (same guard as the
          // provider registry).
          process.send(reply, Error(Unknown))
          actor.continue(state)
        }
        Ok(row) ->
          case update_row(state, row, patch) {
            Error(error) -> {
              process.send(reply, Error(error))
              actor.continue(state)
            }
            Ok(updated) ->
              case state.store.update_bot(updated) {
                Error(error) -> {
                  process.send(reply, Error(StoreFailed(error)))
                  actor.continue(state)
                }
                Ok(Nil) -> {
                  process.send(reply, Ok(updated))
                  actor.continue(
                    State(..state, rows: dict.insert(state.rows, id, updated)),
                  )
                }
              }
          }
      }

    Delete(id, reply) ->
      case dict.get(state.rows, id) {
        Error(_) -> {
          process.send(reply, Error(Unknown))
          actor.continue(state)
        }
        Ok(_) ->
          case state.store.list_schedule_names_for_bot(id) {
            Error(error) -> {
              process.send(reply, Error(StoreFailed(error)))
              actor.continue(state)
            }
            Ok([_, ..] as names) -> {
              process.send(reply, Error(ReferencedBySchedules(names)))
              actor.continue(state)
            }
            Ok([]) ->
              case state.store.delete_bot(id) {
                Error(error) -> {
                  // Close the check-then-delete race window: if a schedule was
                  // created between the pre-check and delete_bot, Postgres's
                  // ON DELETE RESTRICT rejects the delete; re-checking here
                  // surfaces the friendly ReferencedBySchedules (409) instead
                  // of a raw StoreFailed (502).
                  case state.store.list_schedule_names_for_bot(id) {
                    Ok([_, ..] as names) ->
                      process.send(reply, Error(ReferencedBySchedules(names)))
                    _ -> process.send(reply, Error(StoreFailed(error)))
                  }
                  actor.continue(state)
                }
                Ok(tombstoned) -> {
                  workspace_gc.cleanup_async(state.store, tombstoned)
                  process.send(reply, Ok(Nil))
                  actor.continue(
                    State(..state, rows: dict.delete(state.rows, id)),
                  )
                }
              }
          }
      }

    Clone(id, reply) -> {
      // Heal from the store first (the Create arm's multi-instance
      // rule), then copy the row through the create path: minting, the
      // duplicate-name pre-check, and the catalog/MCP validation all
      // run exactly as they do for a hand-built create.
      let #(rows, counter) = case state.store.list_bots() {
        Ok(fresh) -> #(
          rows_by_id(fresh),
          int.max(state.counter, max_bot_counter(fresh)),
        )
        Error(_) -> #(state.rows, state.counter)
      }
      case dict.get(rows, id) {
        Error(_) -> {
          process.send(reply, Error(Unknown))
          actor.continue(State(..state, rows: rows, counter: counter))
        }
        Ok(source) -> {
          let next_counter = counter + 1
          // The clone's template fields ride verbatim; only the NAME
          // is rewritten (the collision-free `"<name> copy"`), so the
          // create path's own name validation is what surfaces a
          // reserved/blank-name surprise — impossible here, since the
          // source row already passed it.
          let params =
            bot.BotParams(
              ..bot.params_from_row(source),
              name: clone_name(rows, source.name),
            )
          case
            create_row(
              State(..state, rows: rows),
              "b" <> int.to_string(next_counter),
              params,
            )
          {
            Error(error) -> {
              process.send(reply, Error(error))
              actor.continue(State(..state, rows: rows, counter: counter))
            }
            Ok(row) ->
              case state.store.insert_bot(row) {
                Error(error) -> {
                  process.send(reply, Error(StoreFailed(error)))
                  actor.continue(State(..state, rows: rows, counter: counter))
                }
                Ok(Nil) -> {
                  process.send(reply, Ok(row))
                  actor.continue(
                    State(
                      ..state,
                      rows: dict.insert(rows, row.id, row),
                      counter: next_counter,
                    ),
                  )
                }
              }
          }
        }
      }
    }

    Catalog(reply) -> {
      // OFF the actor loop: the closure's live per-server asks (one
      // freeze budget + slack, concurrent) must not stall unrelated
      // bot CRUD behind them — the registry actor replies within
      // microseconds and keeps serving. The unlinked worker runs the
      // closure and routes the result back through `CatalogDone`; if
      // the worker dies, no reply lands and the CALLER's timeout
      // fires (the UI turns that into its degraded field).
      let tool_catalog = state.tool_catalog
      let self = state.self
      process.spawn_unlinked(fn() {
        let catalog = tool_catalog()
        process.send(self, CatalogDone(reply, catalog))
      })
      actor.continue(state)
    }

    CatalogDone(reply, catalog) -> {
      process.send(reply, catalog)
      actor.continue(state)
    }
  }
}

/// Validate + build a new row (id pre-minted by the caller's counter).
fn create_row(
  state: State,
  id: String,
  params: bot.BotParams,
) -> Result(StoredBot, RegistryError) {
  use name <- result.try(case bot.validate_name(params.name) {
    Ok(name) -> Ok(name)
    Error(bot.InvalidName) -> Error(InvalidName)
    Error(bot.ReservedName) -> Error(ReservedName)
    // bot.BotError's remaining arms cannot escape validate_name (a
    // name-only check); the arm keeps the match total.
    Error(_) -> Error(InvalidName)
  })
  use model <- result.try(
    bot.validate_model(params.model) |> result.replace_error(InvalidModel),
  )
  use tools <- result.try(validate_tools(state, params.tools))
  use mcp_servers <- result.try(validate_mcp_servers(state, params.mcp_servers))
  use context_window <- result.try(
    bot.validate_context_window(params.context_window)
    |> result.replace_error(InvalidContextWindow),
  )
  use workspace_domains <- result.try(
    bot.validate_workspace_domains(params.workspace_domains)
    |> result.map_error(fn(err) { InvalidWorkspaceDomains(bot.describe(err)) }),
  )
  use skill_ids <- result.try(validate_skills(state, params.skill_ids))
  use Nil <- result.try(
    bot.validate_skills_for_tools(
      tools,
      mcp_servers,
      params.skill_mode,
      skill_ids,
    )
    |> result.map_error(fn(err) { InvalidSkills(bot.describe(err)) }),
  )
  let params =
    bot.BotParams(
      ..params,
      tools: tools,
      mcp_servers: mcp_servers,
      context_window: context_window,
      workspace_domains: workspace_domains,
      skill_ids: skill_ids,
    )
  // Uniqueness pre-check against loaded state (the schema's UNIQUE is
  // the cross-instance backstop, surfaced as StoreFailed).
  case name_taken(state.rows, id, name) {
    True -> Error(DuplicateName)
    False -> Ok(bot.to_row(params, id, name, model, timing.wall_now_s()))
  }
}

/// Validate + merge a PATCH onto a row: the merged row is a FULL row
/// (the store's update is a plain replace — no gated fields).
fn update_row(
  state: State,
  row: StoredBot,
  patch: bot.BotUpdate,
) -> Result(StoredBot, RegistryError) {
  // A present toolset is normalized + catalog-checked BEFORE the merge
  // (apply_update's `Some` replaces verbatim, so the patch must already
  // carry the effective list).
  use patch <- result.try(case patch.tools {
    Some(tools) -> {
      use tools <- result.try(validate_tools(state, tools))
      Ok(bot.BotUpdate(..patch, tools: Some(tools)))
    }
    None -> Ok(patch)
  })
  use patch <- result.try(case patch.mcp_servers {
    Some(servers) -> {
      use servers <- result.try(validate_mcp_servers(state, servers))
      Ok(bot.BotUpdate(..patch, mcp_servers: Some(servers)))
    }
    None -> Ok(patch)
  })
  use patch <- result.try(case patch.context_window {
    Some(window) -> {
      use window <- result.try(
        bot.validate_context_window(window)
        |> result.replace_error(InvalidContextWindow),
      )
      Ok(bot.BotUpdate(..patch, context_window: Some(window)))
    }
    None -> Ok(patch)
  })
  use patch <- result.try(case patch.workspace_domains {
    Some(domains) -> {
      use domains <- result.try(
        bot.validate_workspace_domains(domains)
        |> result.map_error(fn(err) {
          InvalidWorkspaceDomains(bot.describe(err))
        }),
      )
      Ok(bot.BotUpdate(..patch, workspace_domains: Some(domains)))
    }
    None -> Ok(patch)
  })
  use patch <- result.try(case patch.skill_ids {
    Some(ids) -> {
      use ids <- result.try(validate_skills(state, ids))
      Ok(bot.BotUpdate(..patch, skill_ids: Some(ids)))
    }
    None -> {
      // Re-validate the existing row's skill_ids so a mode-only PATCH after
      // a DB skill deletion fails cleanly with InvalidSkills (400) instead
      // of hitting a Postgres FK error (502).
      use ids <- result.try(validate_skills(state, row.skill_ids))
      Ok(bot.BotUpdate(..patch, skill_ids: Some(ids)))
    }
  })
  // `apply_update` implements the identity fields' blank-keep rule, so
  // the merged row already carries the EFFECTIVE name/model — validation
  // sees exactly what would be stored.
  let merged = bot.apply_update(row, patch, timing.wall_now_s())
  use Nil <- result.try(
    bot.validate_skills_for_tools(
      merged.tools,
      merged.mcp_servers,
      merged.skill_mode,
      merged.skill_ids,
    )
    |> result.map_error(fn(err) { InvalidSkills(bot.describe(err)) }),
  )
  use _name <- result.try(case bot.validate_name(merged.name) {
    Ok(name) -> Ok(name)
    Error(bot.InvalidName) -> Error(InvalidName)
    Error(bot.ReservedName) -> Error(ReservedName)
    // bot.BotError's remaining arms cannot escape validate_name (a
    // name-only check); the arm keeps the match total.
    Error(_) -> Error(InvalidName)
  })
  use _model <- result.try(
    bot.validate_model(merged.model)
    |> result.replace_error(InvalidModel),
  )
  case name_taken(state.rows, row.id, merged.name) {
    True -> Error(DuplicateName)
    False -> Ok(merged)
  }
}

/// The clone's display name: the source name plus a collision-free
/// `" copy"` suffix — `"copy"`, `"copy 2"`, `"copy 3"`, … — checked
/// case-insensitively against the healed table like every other name
/// check. A source name that is itself a clone ("Writer copy") clones
/// to "Writer copy copy" rather than bumping the digit: simple, and
/// the digit bump would lie about which row it was copied from.
fn clone_name(rows: Dict(String, StoredBot), source: String) -> String {
  let base = source <> " copy"
  case name_taken(rows, "", base) {
    False -> base
    True -> clone_name_search(rows, base, 2)
  }
}

fn clone_name_search(
  rows: Dict(String, StoredBot),
  base: String,
  n: Int,
) -> String {
  let candidate = base <> " " <> int.to_string(n)
  // The search is bounded so a pathological table cannot spin the
  // actor: past the cap the candidate goes to the create path
  // unchanged, and the store's unique index is the backstop
  // (`DuplicateName` / `StoreFailed`, never a silent duplicate).
  case n >= 1000 {
    True -> candidate
    False ->
      case name_taken(rows, "", candidate) {
        False -> candidate
        True -> clone_name_search(rows, base, n + 1)
      }
  }
}

/// True when some OTHER loaded bot already owns `name` — compared
/// case-insensitively (#127): delivery resolves names case-insensitively, so
/// "alice" and "Alice" must be ONE bot, or the lookup below could not tell
/// them apart. Display case is preserved verbatim.
fn name_taken(
  rows: Dict(String, StoredBot),
  own_id: String,
  name: String,
) -> Bool {
  let name = string.lowercase(name)
  list.any(dict.values(rows), fn(row) {
    row.id != own_id && string.lowercase(row.name) == name
  })
}

/// One toolset rule for create and patch alike: structural
/// normalization first (trim/blank-drop/dedupe — `Some([])` is the
/// legitimate chat-only set), then the injected catalog check. `None`
/// (the default-set sentinel) bypasses both: it carries no names.
fn validate_tools(
  state: State,
  tools: Option(List(String)),
) -> Result(Option(List(String)), RegistryError) {
  case bot.normalize_tools(tools) {
    Error(bot_error) -> Error(InvalidTools(bot.describe(bot_error)))
    Ok(None) -> Ok(None)
    Ok(Some(names)) ->
      case state.validate_tools(names) {
        Ok(names) -> Ok(Some(names))
        Error(reason) -> Error(InvalidTools(reason))
      }
  }
}

fn validate_mcp_servers(
  state: State,
  servers: List(String),
) -> Result(List(String), RegistryError) {
  case bot.normalize_mcp_servers(servers) {
    Error(bot_error) -> Error(InvalidMcpServers(bot.describe(bot_error)))
    Ok([]) -> Ok([])
    Ok(names) ->
      case state.validate_mcp_servers(names) {
        Ok(names) -> Ok(names)
        Error(reason) -> Error(InvalidMcpServers(reason))
      }
  }
}

fn validate_skills(
  state: State,
  ids: List(String),
) -> Result(List(String), RegistryError) {
  case bot.normalize_skill_ids(ids) {
    Error(bot_error) -> Error(InvalidSkills(bot.describe(bot_error)))
    Ok([]) -> Ok([])
    Ok(cleaned) ->
      case state.validate_skills(cleaned) {
        Ok(valid) -> Ok(valid)
        Error(reason) -> Error(InvalidSkills(reason))
      }
  }
}

// ---------------------------------------------------------------------------
// Client helpers (boot wiring, the HTTP layer, the UI bridge)
// ---------------------------------------------------------------------------

/// CRUD calls wait on a store round-trip inside the actor: like the
/// provider registry, the budget sits ABOVE the seam's own 15s call
/// budget so a successful-but-slow store write still gets its reply
/// through. Reads answer from actor state, so they stay tight.
const crud_call_timeout_ms = 20_000

/// All bots, name-then-id sorted.
pub fn list_bots(
  registry: Subject(Msg),
) -> Result(List(StoredBot), RegistryError) {
  actor.call(registry, 5000, List)
}

/// One bot by id.
pub fn get_bot(
  registry: Subject(Msg),
  id: String,
) -> Result(StoredBot, RegistryError) {
  actor.call(registry, 5000, fn(reply) { Get(id, reply) })
}

/// Create a bot. The caller validates `provider_id` against the
/// provider registry; the FK is the backstop.
pub fn create_bot(
  registry: Subject(Msg),
  params: bot.BotParams,
) -> Result(StoredBot, RegistryError) {
  actor.call(registry, crud_call_timeout_ms, fn(reply) { Create(params, reply) })
}

/// PATCH a bot: present fields replace, absent keep.
pub fn update_bot(
  registry: Subject(Msg),
  id: String,
  patch: bot.BotUpdate,
) -> Result(StoredBot, RegistryError) {
  actor.call(registry, crud_call_timeout_ms, fn(reply) {
    Update(id, patch, reply)
  })
}

/// Hard delete (unguarded: threads carry SET-NULL provenance).
pub fn delete_bot(
  registry: Subject(Msg),
  id: String,
) -> Result(Nil, RegistryError) {
  actor.call(registry, crud_call_timeout_ms, fn(reply) { Delete(id, reply) })
}

/// Duplicate a bot's config into a new row (the registry mints the id
/// and the collision-free `"<name> copy"` display name).
pub fn clone_bot(
  registry: Subject(Msg),
  id: String,
) -> Result(StoredBot, RegistryError) {
  actor.call(registry, crud_call_timeout_ms, fn(reply) { Clone(id, reply) })
}

/// The pinnable tool catalog (issue #121) — the bot forms' checkbox
/// list's source. The budget must cover the closure's worst case (one
/// freeze-budget ask per mounted MCP server) — generous and fixed,
/// unlike the CRUD calls: a wedged server shows up as a slow picker,
/// never as a false failure.
pub fn tool_catalog(registry: Subject(Msg), timeout_ms: Int) -> ToolCatalog {
  actor.call(registry, timeout_ms, fn(reply) { Catalog(reply) })
}
