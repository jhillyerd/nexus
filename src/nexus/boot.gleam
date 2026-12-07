//// Boot: load config (loudly), then bring up the supervision tree — one
//// OneForAll root, started in the order ARCHITECTURE.md §2 maps: the
//// **store** first (persistence is mandatory — an unreachable database
//// fails boot), the **provider registry** second (it loads and
//// decrypt-validates every provider row), the **bot registry** third
//// (it loads the bot table — the settings entities group), the thread
//// **factory supervisor** fourth, the **thread registry** fifth (it
//// hydrates the dormant set from the store before serving), and the
//// mist server last, so HTTP traffic always finds a live registry.
////
//// Beside the root sits ONE separate tree, started before it (plugin-api
//// plan Phase 1): `plugin_sup`, a OneForOne supervisor over the
//// configured tool-provider actors, linked to this process — a
//// crash-looping plugin exhausts its tolerance and takes boot down
//// with it (the root tree's own fail-loud mechanism, applied to
//// plugins), while a single crashing plugin restarts alone instead of
//// restarting every thread actor. It is separate because the boot-built
//// provider table (each provider's bounded `ListTools` snapshot) must
//// be ONE value shared by the bot registry's toolset validation and
//// the thread registry's resolution — root-tree children cannot hand
//// values to each other. `NEXUS_PLUGINS` unset (the default) starts no
//// tree and changes nothing.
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
import nexus/store/persist
import nexus/support/log
import nexus/thread/thread_registry
import nexus/tools
import nexus/tools/mcp_adapter
import nexus/tools/plugin_registry
import nexus/tools/tool_provider
import nexus/tools/web_fetch_cache
import nexus/web
import nexus/workspace

@external(erlang, "nexus_boot_ffi", "halt")
fn halt(code: Int) -> a

/// The bot registry's tool-validation closure (bots plan P2, wired at
/// boot): the compiled ∪ plugin catalog check, plus the two plan gates —
/// a foreign name passes only while its server is mounted (no live ask:
/// a bot save must not depend on a server's mood), and an env name only
/// while a workspace root exists to freeze (environments plan Phase 1 —
/// the same refusal a create gets, at the surface where the operator
/// still has the form open). Extracted so the gates are offline-
/// testable without booting the tree.
pub fn bot_validate_tools(
  cfg: config.Config,
  providers: tools.ProviderTable,
  foreign: dict.Dict(String, tools.ForeignServer),
) -> fn(List(String)) -> Result(List(String), String) {
  fn(names) {
    let #(foreign_names, plain_names) =
      list.fold(names, #([], []), fn(acc, name) {
        let #(foreign_names, plain_names) = acc
        let is_foreign = case tool_provider.split(name) {
          Ok(#(server, _)) -> dict.has_key(foreign, server)
          Error(Nil) -> False
        }
        case is_foreign {
          True -> #([name, ..foreign_names], plain_names)
          False -> #(foreign_names, [name, ..plain_names])
        }
      })
    // Environments plan Phase 1: a bot template may pin env tools only
    // while a workspace root exists to freeze.
    case list.any(names, workspace.is_env_name), cfg.workspace_root {
      True, option.None ->
        Error("workspace tools require NEXUS_WORKSPACE_ROOT to be set")
      _, _ ->
        // Plain names resolve through the compiled ∪ plugin catalog
        // (the loud refusal unchanged); a foreign name passed
        // classification above, which already proved its server is
        // mounted.
        case tools.by_names_with(cfg, providers, list.reverse(plain_names)) {
          Error(reason) -> Error(reason)
          Ok(_) -> {
            let _ = foreign_names
            Ok(names)
          }
        }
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
      // MCP servers (plugin-api plan Phase 2): their adapters
      // live in their own linked tree, but a server that will not
      // spawn or answer DEGRADES (external dependency — the loud log
      // and the honest 400 at create are the contract), never fails
      // boot. The foreign map is ONE value shared by the bot
      // registry's validation and the thread registry's freeze. With no
      // configured servers this is the empty map and no tree.
      let foreign = case mcp_adapter.boot(cfg) {
        Ok(mounts) -> dict.from_list(mounts)
        Error(reason) -> {
          log.error("boot", "mcp boot error", [log.str("error", reason)])
          halt(2)
        }
      }
      // Web-fetch cache (web-fetch plan): its own unlinked OneForOne
      // supervisor outside the OneForAll root so a cache crash or crash-loop
      // never restarts threads or halts boot. Disabled when
      // `web_fetch_cache_ttl_ms == 0`.
      let fetch_cache = web_fetch_cache.boot(cfg.web_fetch_cache_ttl_ms)
      // Names are stable across restarts of the supervisor itself.
      let store_name = process.new_name("nexus_store")
      let plugin_factory_name = process.new_name("nexus_plugin_factory")
      let plugin_registry_name = process.new_name("nexus_plugin_registry")
      let provider_registry_name = process.new_name("nexus_provider_registry")
      let bot_registry_name = process.new_name("nexus_bot_registry")
      let factory_name = process.new_name("nexus_factory")
      let registry_name = process.new_name("nexus_registry")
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
            bot_registry.start(
              persist.seam(process.named_subject(store_name)),
              bot_registry_name,
              // The catalog check (bots plan P2): submitted toolsets are
              // validated against the SAME registry that builds the wire
              // schemas — injected as a fn so this actor stays decoupled
              // from the config and the tool modules. The specs are
              // built and discarded; only the verdict crosses the seam.
              // Plugin-api Phase 1: the check resolves through the
              // provider table too, so a bot may pin plugin tools.
              // Plugin-api Phase 2: a name whose server half is a
              // mounted MCP server passes here (no LIVE ask at bot
              // validation — a bot save must not depend on a server's
              // mood); the freeze happens per THREAD at create.
              fn(names) {
                let providers =
                  plugin_registry.provider_table(process.named_subject(
                    plugin_registry_name,
                  ))
                bot_validate_tools(cfg, providers, foreign)(names)
              },
              // The pinnable-catalog enumeration (issue #121): reads live
              // enabled plugin tools from `plugin_registry` alongside
              // compiled-in tools and mounted MCP servers.
              fn() {
                let providers =
                  plugin_registry.provider_table(process.named_subject(
                    plugin_registry_name,
                  ))
                let tools.Catalog(catalog_tools, unavailable) =
                  tools.catalog(providers, foreign, tools.freeze_ask_ms + 2000)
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
                        tools.Mcp(s) -> bot_registry.Mcp(s)
                      },
                      is_default: list.contains(defaults, t.name),
                    )
                  }),
                  unavailable: unavailable,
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
            thread_registry.start(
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
              plugin_registry.provider_table(process.named_subject(
                plugin_registry_name,
              )),
              // The mounted MCP servers (plugin-api plan Phase 2): the
              // freeze seam for create-time schema snapshots.
              foreign,
              // Optional in-memory web_fetch cache seam (isolated OneForOne).
              fetch_cache,
            )
          }),
        )
        |> supervisor.add(
          // Mist last. There is no shared UI child anymore (the per-client
          // break): the /ws handler starts one linked component runtime
          // per connection, so a UI crash costs one socket — the browser
          // reconnects into a fresh runtime — instead of restarting this
          // OneForAll tree (and every thread actor with it).
          supervision.supervisor(fn() {
            mist.new(web.handler(
              cfg,
              registry_name,
              provider_registry_name,
              bot_registry_name,
              plugin_registry_name,
              persist.seam(process.named_subject(store_name)),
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
