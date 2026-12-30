//// Boot: load config (loudly), then bring up the supervision tree — one
//// OneForAll root, started in the order ARCHITECTURE.md §2 maps:
//// 1. **store** (persistence is mandatory — an unreachable database fails boot),
//// 2. **plugin factory supervisor** (`Transient` children for enabled plugins),
//// 3. **plugin registry** (loads plugin rows from Postgres, decrypts/starts
////    enabled plugins with `Errored` fallback),
//// 4. **provider registry** (loads and decrypt-validates every provider row),
//// 5. **bot registry** (loads the bot table),
//// 6. **thread factory supervisor**,
//// 7. **thread registry** (hydrates the dormant set from the store),
//// 8. **mist server** last, so HTTP traffic always finds live registries.
////
//// Thread actors are started dynamically as temporary children of the
//// factory; the registry replaces them by restarting through the factory
//// and rehydrating their transcript from the store.
////
//// Restart recovery (PRD acceptance): the supervisor is linked to this
//// process; if it gives up (crash loop) the VM halts and the *outer*
//// supervisor (Nomad job / run script) restarts us — persisted history
//// rehydrates from the store, so only turn commits still queued in the
//// write-behind lane are lost (the PRD accepts this window for the MVP).

import gleam/dict
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/factory_supervisor
import gleam/otp/static_supervisor as supervisor
import gleam/otp/supervision
import gleam/string
import mist
import nexus/bot_registry
import nexus/config
import nexus/llm/provider_registry
import nexus/project_registry
import nexus/schedule_registry
import nexus/skill_builtin
import nexus/skill_registry
import nexus/store/persist
import nexus/support/log
import nexus/support/rescue
import nexus/support/timing
import nexus/thread/thread_create
import nexus/thread/thread_registry
import nexus/tools
import nexus/tools/mcp_oauth
import nexus/tools/mcp_oauth_state
import nexus/tools/mcp_registry
import nexus/tools/plugin_registry
import nexus/tools/web_fetch_cache
import nexus/web
import nexus/workspace

@external(erlang, "nexus_boot_ffi", "halt")
fn halt(code: Int) -> a

/// The bot registry's tool-validation closure (bots plan P2, wired at
/// boot): the compiled ∪ plugin catalog check, plus the workspace-root gate
/// (environments plan Phase 1 — an env name passes only while a workspace
/// root exists to freeze). MCP servers are toggled as whole servers on
/// `bot.mcp_servers` (validated by `bot_validate_mcp_servers`), never as
/// individual `<server>__<tool>` names in `bot.tools`.
pub fn bot_validate_tools(
  cfg: config.Config,
  providers: tools.ProviderTable,
) -> fn(List(String)) -> Result(List(String), String) {
  fn(names) {
    // Environments plan Phase 1: a bot template may pin env tools only
    // while a workspace root exists to freeze.
    case list.any(names, workspace.is_env_name), cfg.workspace_root {
      True, option.None ->
        Error("workspace tools require NEXUS_WORKSPACE_ROOT to be set")
      _, _ ->
        case tools.by_names_with(cfg, providers, names) {
          Error(reason) -> Error(reason)
          Ok(_) -> Ok(names)
        }
    }
  }
}

/// The bot registry's MCP-server validation closure: every named MCP server
/// must be a configured server in `known_servers`. Allowing disabled
/// configured servers keeps editing other fields of a bot working while an
/// MCP server is temporarily disabled; thread creation still refuses
/// disabled/unmounted servers loudly.
pub fn bot_validate_mcp_servers(
  known_servers: List(String),
) -> fn(List(String)) -> Result(List(String), String) {
  fn(servers) {
    case
      list.find(servers, fn(server) { !list.contains(known_servers, server) })
    {
      Ok(unknown) -> Error("unknown MCP server: " <> unknown)
      Error(Nil) -> Ok(servers)
    }
  }
}

pub fn main() -> Nil {
  log.configure(log.Info)
  case config.load() {
    Error(error) -> {
      log.error("boot", "config error", [
        log.str("error", error.message),
        log.str("hint", config.hint(error)),
      ])
      halt(2)
    }
    Ok(cfg) -> {
      log.set_level(cfg.log_level)
      log.info("boot", "starting", [])
      // Web-fetch cache (web-fetch plan): its own unlinked OneForOne
      // supervisor outside the OneForAll root so a cache crash or crash-loop
      // never restarts threads or halts boot. Disabled when
      // `web_fetch_cache_ttl_ms == 0`.
      let fetch_cache = web_fetch_cache.boot(cfg.web_fetch_cache_ttl_ms)
      // Names are stable across restarts of the supervisor itself.
      let store_name = process.new_name("nexus_store")
      let plugin_factory_name = process.new_name("nexus_plugin_factory")
      let plugin_registry_name = process.new_name("nexus_plugin_registry")
      let mcp_factory_name = process.new_name("nexus_mcp_factory")
      let mcp_registry_name = process.new_name("nexus_mcp_registry")
      let mcp_oauth_state_name = process.new_name("nexus_mcp_oauth_state")
      let provider_registry_name = process.new_name("nexus_provider_registry")
      let skill_registry_name = process.new_name("nexus_skill_registry")
      let bot_registry_name = process.new_name("nexus_bot_registry")
      let static_skill_sources = [skill_builtin.builtin_source()]
      let project_registry_name = process.new_name("nexus_project_registry")
      let factory_name = process.new_name("nexus_factory")
      let registry_name = process.new_name("nexus_registry")
      let schedule_registry_name = process.new_name("nexus_schedule_registry")
      // The provider seam handed to the thread registry: every thread
      // freezes the endpoint this resolves at create/hydration time
      // (multi-provider plan §8). Mapping lives here so neither registry
      // depends on the other.
      let resolve_provider = fn(id) {
        let providers = process.named_subject(provider_registry_name)
        case provider_registry.resolve(providers, id) {
          Ok(resolved) -> Ok(resolved.endpoint)
          Error(provider_registry.Unknown) ->
            Error(thread_registry.ProviderUnknown)
          Error(provider_registry.Disabled) ->
            Error(thread_registry.ProviderDisabled)
          Error(_) -> Error(thread_registry.ProviderKeyUnavailable)
        }
      }
      let root =
        supervisor.new(supervisor.OneForAll)
        // Store first (Phase 2): the registry hydrates from it at start —
        // persistence is mandatory, so an unreachable database fails boot
        // here (no silent ephemeral mode).
        |> supervisor.add(
          supervision.supervisor(fn() { persist.supervised(cfg, store_name) }),
        )
        |> supervisor.add(
          // Plugin factory supervisor (plugin-config plan Phase 2): dynamic
          // Transient supervisor for enabled compiled-in plugin actors,
          // started after the store and before plugin_registry.
          supervision.supervisor(fn() {
            factory_supervisor.start(plugin_registry.factory_builder(
              plugin_factory_name,
            ))
          }),
        )
        |> supervisor.add(
          // Plugin registry (plugin-config plan Phase 2): loads plugin rows
          // from Postgres, decrypts/validates/starts enabled plugins (placing
          // broken rows in Errored rather than bricking boot), and notifies
          // thread_registry on live toggles.
          supervision.supervisor(fn() {
            plugin_registry.start(
              cfg,
              factory_supervisor.get_by_name(plugin_factory_name),
              persist.seam(process.named_subject(store_name)),
              plugin_registry_name,
              fn(table) {
                thread_registry.notify_plugins_changed(registry_name, table)
              },
            )
          }),
        )
        |> supervisor.add(
          // MCP factory supervisor (plugin-config plan Phase 4): dynamic
          // Transient supervisor for enabled stdio MCP server adapters.
          supervision.supervisor(fn() {
            factory_supervisor.start(mcp_registry.factory_builder(
              mcp_factory_name,
            ))
          }),
        )
        |> supervisor.add(
          // MCP registry (plugin-config plan Phase 4): loads mcp_server rows
          // from Postgres, decrypts/validates/starts enabled adapters (placing
          // broken rows in Errored rather than bricking boot), and notifies
          // thread_registry on live mutations.
          supervision.supervisor(fn() {
            mcp_registry.start(
              cfg,
              factory_supervisor.get_by_name(mcp_factory_name),
              persist.seam(process.named_subject(store_name)),
              mcp_registry_name,
              fn(foreign) {
                thread_registry.notify_mcp_changed(registry_name, foreign)
              },
            )
          }),
        )
        |> supervisor.add(
          // Provider registry second (multi-provider plan §7): after the
          // store (it loads and decrypt-validates every provider row at
          // start — a bad envelope or key fails boot here), before the
          // factory/thread registry (threads resolve endpoints through
          // it once P3 pins providers into the turn runner).
          supervision.supervisor(fn() {
            provider_registry.start(
              cfg,
              persist.seam(process.named_subject(store_name)),
              provider_registry_name,
            )
          }),
        )
        |> supervisor.add(
          // Skill registry (`docs/plans/skills.md`, Phase 1): right after
          // provider_registry and before bot_registry. Probes store at boot
          // and serves Postgres-backed skills merged with static read-only
          // sources (`priv/docs/` `nexus` skill).
          supervision.supervisor(fn() {
            skill_registry.start(
              persist.seam(process.named_subject(store_name)),
              skill_registry_name,
              static_skill_sources,
              cfg.skill_max_bytes,
            )
          }),
        )
        |> supervisor.add(
          // Bot registry third (bots plan P1, #74): after the provider
          // registry (the settings entities group; strictly it needs only
          // the store) and before the factory/thread registry. It loads
          // the whole bot table at start — an unreachable store fails
          // boot here, like the provider registry. No security machinery:
          // bots carry no key material, so there is nothing to validate
          // at load. Mutually ignorant of the provider registry — each
          // surface that needs the other's truth (a bot's provider_id
          // check, the provider delete guard's bot count) reaches it
          // through its own seam or its own caller.
          supervision.supervisor(fn() {
            let store_seam = persist.seam(process.named_subject(store_name))
            bot_registry.start_with_skills(
              store_seam,
              bot_registry_name,
              // The catalog check (bots plan P2): submitted toolsets are
              // validated against the compiled ∪ plugin catalog.
              fn(names) {
                case
                  rescue.rescue(fn() {
                    plugin_registry.provider_table(process.named_subject(
                      plugin_registry_name,
                    ))
                  })
                {
                  Ok(providers) -> bot_validate_tools(cfg, providers)(names)
                  Error(_) -> Error("plugin registry is unavailable")
                }
              },
              // The MCP-server check: submitted `mcp_servers` are validated
              // against the live list of configured MCP servers.
              fn(servers) {
                case
                  rescue.rescue(fn() {
                    mcp_registry.list_servers(process.named_subject(
                      mcp_registry_name,
                    ))
                  })
                {
                  Ok(infos) ->
                    bot_validate_mcp_servers(list.map(infos, fn(s) { s.name }))(
                      servers,
                    )
                  Error(_) -> Error("MCP registry is unavailable")
                }
              },
              // The skill-catalog check (`docs/plans/skills.md`, Phase 1):
              // reads directly through `store` + boot static sources (no
              // cross-registry actor call).
              bot_registry.store_validate_skills(
                store_seam,
                static_skill_sources,
              ),
              // The pinnable-catalog enumeration (issue #121): reads live
              // enabled plugin tools from `plugin_registry` alongside
              // compiled-in tools.
              fn() {
                let providers = case
                  rescue.rescue(fn() {
                    plugin_registry.provider_table(process.named_subject(
                      plugin_registry_name,
                    ))
                  })
                {
                  Ok(table) -> table
                  Error(_) -> dict.new()
                }
                let tools.Catalog(catalog_tools) = tools.catalog(providers)
                let defaults = tools.bot_default_names(cfg)
                bot_registry.ToolCatalog(
                  tools: list.map(catalog_tools, fn(t) {
                    bot_registry.CatalogTool(
                      name: t.name,
                      title: t.title,
                      description: t.description,
                      source: case t.source {
                        tools.Builtin -> bot_registry.Builtin
                        tools.Plugin(p) -> bot_registry.Plugin(p)
                      },
                      is_default: list.contains(defaults, t.name),
                    )
                  }),
                )
              },
            )
          }),
        )
        |> supervisor.add(
          // Project registry (`docs/plans/completed/projects.md`, Phase 1+2): right
          // alongside bot_registry (after store, before thread_registry).
          // Post-delete hook notifies `thread_registry` to archive/lock
          // affected threads and cancel/collect in-flight turn workers for
          // guarded workspace disk GC.
          supervision.supervisor(fn() {
            project_registry.start(
              persist.seam(process.named_subject(store_name)),
              project_registry_name,
              fn(slug, thread_ids) {
                thread_registry.notify_project_deleted(
                  registry_name,
                  slug,
                  thread_ids,
                )
              },
            )
          }),
        )
        |> supervisor.add(
          // Factory fourth: the thread registry resolves it by name at
          // startup.
          supervision.supervisor(fn() {
            factory_supervisor.start(thread_registry.factory_builder(
              factory_name,
            ))
          }),
        )
        |> supervisor.add(
          supervision.supervisor(fn() {
            thread_registry.start_with_skills(
              cfg,
              factory_supervisor.get_by_name(factory_name),
              registry_name,
              persist.seam(process.named_subject(store_name)),
              resolve_provider,
              // The bot registry's NAME (bots P3c): no registry-to-registry
              // edge — the delivery wrapper hands it to the `bot_message`
              // tool's sender-name closure, which resolves it at ask time
              // inside the unlinked turn worker (the TagCorpus pattern).
              bot_registry_name,
              Some(project_registry_name),
              plugin_registry.provider_table(process.named_subject(
                plugin_registry_name,
              )),
              // The mounted MCP servers (plugin-config plan Phase 4): initial
              // snapshot from `mcp_registry`, kept live via `McpChanged`.
              mcp_registry.foreign_servers(process.named_subject(
                mcp_registry_name,
              )),
              // Optional in-memory web_fetch cache seam (isolated OneForOne).
              fetch_cache,
              static_skill_sources,
            )
          }),
        )
        |> supervisor.add(
          // Scheduled tasks registry (`docs/plans/scheduled-tasks.md`, Phase 2):
          // placed after `thread_registry` and before `mist`. Cross-registry
          // hooks resolve named subjects inside `rescue.rescue`.
          supervision.supervisor(fn() {
            let store_seam = persist.seam(process.named_subject(store_name))
            schedule_registry.start(
              cfg,
              store_seam,
              schedule_registry_name,
              schedule_registry.Hooks(
                tz_resolver: schedule_registry.store_tz_resolver(store_seam),
                now_s: timing.wall_now_s,
                validate_bot: fn(bot_id) {
                  case
                    rescue.rescue(fn() {
                      bot_registry.get_bot(
                        process.named_subject(bot_registry_name),
                        bot_id,
                      )
                    })
                  {
                    Ok(Ok(_)) -> Ok(Nil)
                    Ok(Error(err)) -> Error(bot_registry.describe(err))
                    Error(_) -> Error("bot registry unavailable")
                  }
                },
                validate_project: fn(slug) {
                  case
                    rescue.rescue(fn() {
                      project_registry.get_project(
                        process.named_subject(project_registry_name),
                        slug,
                      )
                    })
                  {
                    Ok(Ok(_)) -> Ok(Nil)
                    Ok(Error(err)) -> Error(project_registry.describe(err))
                    Error(_) -> Error("project registry unavailable")
                  }
                },
                create_thread: fn(sch, title) {
                  case
                    rescue.rescue(fn() {
                      thread_create.create_scheduled_thread(
                        process.named_subject(bot_registry_name),
                        process.named_subject(provider_registry_name),
                        process.named_subject(project_registry_name),
                        process.named_subject(registry_name),
                        sch.bot_id,
                        sch.project_slug,
                        sch.id,
                        title,
                      )
                    })
                  {
                    Error(_) -> Error("thread creation crashed")
                    Ok(Error(problem)) -> Error(thread_create.describe(problem))
                    Ok(Ok(summary)) ->
                      case
                        rescue.rescue(fn() {
                          thread_registry.get(
                            process.named_subject(registry_name),
                            summary.id,
                          )
                        })
                      {
                        Ok(Ok(sub)) -> Ok(#(summary.id, sub))
                        _ ->
                          Error(
                            "created thread " <> summary.id <> " unavailable",
                          )
                      }
                  }
                },
                get_thread: fn(thread_id) {
                  case
                    rescue.rescue(fn() {
                      let reg = process.named_subject(registry_name)
                      case thread_registry.summary_of(reg, thread_id) {
                        Error(_) -> Ok(None)
                        Ok(summary) ->
                          case thread_registry.get(reg, thread_id) {
                            Ok(sub) -> Ok(Some(#(sub, summary.archived)))
                            Error(_) -> Ok(None)
                          }
                      }
                    })
                  {
                    Ok(res) -> res
                    Error(_) -> Error("thread registry unavailable")
                  }
                },
                archive_thread: fn(thread_id) {
                  case
                    rescue.rescue(fn() {
                      thread_registry.set_archived(
                        process.named_subject(registry_name),
                        thread_id,
                        True,
                      )
                    })
                  {
                    Ok(True) -> Ok(Nil)
                    Ok(False) -> Error("thread not found: " <> thread_id)
                    Error(_) -> Error("thread registry unavailable")
                  }
                },
              ),
            )
          }),
        )
        |> supervisor.add(
          // Bounded TTL pending-auth state store for MCP OAuth 2.1 browser
          // flows (docs/plans/mcp-oauth.md §3): supervised by name so Mist
          // restarts neither leak an old actor nor drop in-flight states.
          supervision.worker(fn() {
            mcp_oauth_state.start_default_named(mcp_oauth_state_name)
          }),
        )
        |> supervisor.add(
          // Mist last. There is no shared UI child anymore (the per-client
          // break): the /ws handler starts one linked component runtime
          // per connection, so a UI crash costs one socket — the browser
          // reconnects into a fresh runtime — instead of restarting this
          // OneForAll tree (and every thread actor with it).
          supervision.supervisor(fn() {
            mist.new(web.handler_with_options(
              cfg,
              registry_name,
              provider_registry_name,
              bot_registry_name,
              plugin_registry_name,
              mcp_registry_name,
              project_registry_name,
              skill_registry_name,
              schedules_name: Some(schedule_registry_name),
              store: persist.seam(process.named_subject(store_name)),
              oauth_http_client: mcp_oauth.default_http_client(),
              oauth_state: process.named_subject(mcp_oauth_state_name),
              now_s: timing.wall_now_s,
            ))
            |> mist.bind(cfg.http_bind)
            |> mist.port(cfg.http_port)
            |> mist.after_start(fn(port, _scheme, _interface) {
              log.info("boot", "listening", [
                log.str("bind", cfg.http_bind),
                log.int("port", port),
                log.str("log_level", log.level_to_string(cfg.log_level)),
              ])
            })
            |> mist.start
          }),
        )
      case supervisor.start(root) {
        Ok(_) -> {
          // No thread is minted at boot: creation is user-initiated (the
          // sidebar's create panel auto-opens whenever no active thread is
          // selectable), so a restart never adds an empty thread — and the
          // registry's boot sweep retired any never-used leftovers from
          // earlier runs while hydrating. The tool schema is still frozen
          // before any thread can exist: the registry built it from the
          // global config at its own start.
          // Boot hygiene (tui-pairing plan): expired pairing grants are
          // pure garbage (the plaintext died at mint); idle node
          // credentials are swept by policy after NEXUS_NODE_IDLE_DAYS
          // — logged-and-ignored through the seam (see
          // persist.boot_sweeps).
          persist.boot_sweeps(
            cfg,
            persist.seam(process.named_subject(store_name)),
          )
          case cfg.ui_token {
            Some(_) -> log.info("boot", "auth enabled", [])
            None ->
              log.warn("boot", "auth disabled", [
                log.str("reason", "NEXUS_UI_TOKEN unset"),
              ])
          }
          process.sleep_forever()
        }
        Error(reason) -> {
          log.error("boot", "failed to start supervision tree", [
            log.str("reason", string.inspect(reason)),
          ])
          halt(1)
        }
      }
    }
  }
}
