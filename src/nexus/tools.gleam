//// The M3 tool registry: model-visible schemas paired with local
//// executors.
////
//// The default list is built **once per process start** from the global
//// config (loaded from the environment before any thread exists — the
//// M3 plan's pre-creation requirement) and handed to the thread runner
//// at boot, so the tool schema sent with every request of the default
//// toolset is frozen for the lifetime of the VM. That keeps request
//// prefixes byte-identical across a thread's turns (KV-cache contract
//// rule 4). The bots plan P2 (#76) splits selection from execution:
//// `default_names` picks the config-gated default set, `by_names`
//// resolves ANY set of compiled-in names — per-toolset, with no config
//// gating — so a thread can carry a toolset snapshot other than the
//// default one. The plugin-api plan (Phase 1) widens the catalog to
//// compiled ∪ providers: `by_names_with` also resolves the boot-built
//// provider table (`ProviderTable`, built by `nexus/tools/plugin` from each
//// provider actor's `ListTools`), so a plugin's qualified tools
//// (`<provider>__<tool>`) behave exactly like compiled names —
//// resolvable offline, snapshot-pinnable, loudly refused when stale —
//// while never entering the DEFAULT set (config gates a provider's
//// availability, never default membership; the default envelope
//// cannot change under config drift).

import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import glopenai/chat.{type ChatCompletionTool}
import glopenai/shared.{FunctionObject}
import nexus/config.{type Config}
import nexus/thread/delivery.{type Delivery}
import nexus/tools/codemode
import nexus/tools/http_fetch
import nexus/tools/tool_provider
import nexus/tools/web_fetch
import nexus/tools/web_fetch_cache
import nexus/tools/web_search
import nexus/workspace.{type Environment}

/// Per-turn context handed to every executor alongside the raw arguments.
/// `cancel` is the turn's cancel subject (owned by the per-turn worker):
/// a `Stop` during tool execution delivers `Nil` to it. Interruptible
/// executors (codemode, the environment's `bash`) select on it so a
/// script or command dies mid-run; every other tool simply ignores it,
/// exactly as before the seam existed. `delivery` is the bot-to-bot
/// delivery identity (bots plan P3c, #97): `Some` only on threads
/// created from a bot, injected by the registry's per-thread runner
/// wrapper — the `bot_message` executor's only source of identity (a
/// plain thread has no bot to send from). `environment` is the
/// environment handle (environments plan Phase 1): `Some` only on
/// threads whose frozen toolset carries env tools, injected by the
/// SAME registry wrapper — every env tool's only source of routing
/// (workspace root + thread id); `None` renders an honest tool error,
/// never a crash (a hand-built test toolset may name env tools).
pub type ToolCtx {
  ToolCtx(
    cancel: Subject(Nil),
    delivery: Option(Delivery),
    environment: Option(Environment),
  )
}

/// One tool: its wire schema plus the executor. `run` receives the
/// per-turn context and the raw arguments JSON string, and returns the
/// tool-result content (already sanitised and truncated) or an error
/// string.
pub type ToolSpec {
  ToolSpec(
    tool: ChatCompletionTool,
    run: fn(ToolCtx, String) -> Result(String, String),
  )
}

/// One entry in the boot-built provider half of the catalog: the
/// executable `ToolSpec` paired with its optional human-facing `title`
/// (issue #162; display-only, never sent in the LLM request envelope).
pub type ProviderTool {
  ProviderTool(title: Option(String), spec: ToolSpec)
}

/// The boot-built provider half of the catalog (plugin-api plan):
/// qualified wire name (`<provider>__<tool>`) → provider tool, with the
/// executor addressing its provider actor BY NAME. Built once at boot
/// from each provider's `ListTools` and handed to the surfaces that
/// resolve names (`thread_registry`, the bot registry's validation
/// closure) — the same resolution path as compiled names, so plugin
/// tools are snapshot-pinnable by bots and refuse loudly when stale.
/// An empty table is exactly the pre-plugin catalog.
pub type ProviderTable =
  Dict(String, ProviderTool)

/// One configured MCP server's mount (plugin-api plan Phase 2): the
/// minted registered name of its adapter actor — threaded as a VALUE
/// from boot, never re-derived — plus the server's resolved per-call
/// deadline. MCP tools resolve through this map, never the provider
/// table: their schemas freeze at create-time into the thread
/// manifest, so a spec is built from FROZEN text, not from a boot
/// snapshot (`foreign_spec`).
pub type ForeignServer {
  ForeignServer(name: process.Name(tool_provider.Msg), timeout_ms: Int)
}

/// One entry of a thread's persisted toolset manifest — the ordered
/// snapshot replacing the plain name list (plugin-api plan Phase 2).
/// `None` schema: a plain in-process name (compiled or plugin — its
/// schema lives in code). `Some(schema_json)`: a FOREIGN entry — an
/// MCP tool whose schema was validated and canonicalized at create,
/// frozen byte-stable; hydration replays this text and never contacts
/// the server. The list order IS the envelope order.
/// One entry of a thread's persisted toolset manifest — the ordered
/// snapshot replacing the plain name list (plugin-api plan Phase 2).
/// `schema_json = None`: a plain in-process name (compiled or plugin —
/// its schema and description live in code, and `description` is
/// unused). `Some(schema_json)`: a FOREIGN entry — an MCP tool whose
/// schema AND description were validated and canonicalized at create,
/// frozen byte-stable (both ride the request envelope, so both must
/// survive restarts identical); hydration replays this text and never
/// contacts the server. The list order IS the envelope order.
pub type ToolsetEntry {
  ToolsetEntry(name: String, description: String, schema_json: Option(String))
}

/// The create-time freeze's `ListTools` ask budget (plugin-api plan
/// Phase 2). STRICTLY SMALLER than the registry create wrapper's
/// 5-second `actor.call` budget (the HTTP/UI caller's clock): the
/// registry actor blocks on this ask, and a freeze that outlived its
/// caller would let a thread materialize after the caller had already
/// seen a timeout — a zombie create. A healthy server answers in
/// milliseconds; the boot ask (no caller, no budget) stays at 10 s.
pub const freeze_ask_ms = 4000

/// Every compiled-in tool name, in display order (issue #121's checkbox
/// list reads this; so does `is_compiled_name`, which is now derived
/// from it — one list, no drift). `default_names` filters this list by
/// per-tool usability, so a tool added here surfaces in the picker AND
/// the default set in one edit (unless it needs its own gate line
/// there).
pub fn catalog_names() -> List(String) {
  [
    "http_fetch",
    "web_fetch",
    "web_search",
    "bot_message",
    "list_bots",
    "codemode",
    ..workspace.tool_names()
  ]
  |> list.sort(string.compare)
}

/// Plugin-api plan: `__` is the reserved provider separator, so a
/// compiled name containing it would admit a colliding qualified name —
/// `is_compiled_name` is the registration-time guard's lookup, and every
/// future compiled tool must keep its name `__`-free and add itself to
/// `catalog_names`.
pub fn is_compiled_name(name: String) -> Bool {
  list.contains(catalog_names(), name)
}

/// The default toolset's NAMES: every catalog tool that WORKS in this
/// deployment — the operator's "everything usable" posture, with tools
/// added to nexus later joining automatically (the catalog is the
/// source; the live-template NULL bots and plain threads track it). The
/// filter drops exactly the tools that would error or refuse here:
/// `bot_message` and `list_bots` (the registry injects both into
/// bot-default threads itself — a plain thread has no delivery identity
/// to send from, and nobody to list for),
/// `web_search` without a SearxNG base URL and `codemode` with the flag
/// off (the existing gates; with the flag off the codemode schema stays
/// out — KV-cache contract rule 4), and the environment tools without a
/// workspace root to freeze (the same usability gate a create applies
/// to explicit env names). The result is a pure function of the boot
/// config, so the default envelope stays config-stable (the
/// environments plan's stated concern for keeping env tools out —
/// amended: with a root configured they join the default). A future
/// compiled tool joins automatically unless it needs its own gate line
/// here. The order is the sorted catalog order — the wire order of the
/// resolved schemas, with codemode still registering last wherever
/// named (`by_names_with`).
pub fn default_names(cfg: Config) -> List(String) {
  catalog_names()
  |> list.filter(fn(name) {
    case name {
      "bot_message" | "list_bots" | "http_fetch" -> False
      "web_search" -> option.is_some(cfg.searxng_base_url)
      "codemode" -> cfg.codemode
      name -> !workspace.is_env_name(name) || option.is_some(cfg.workspace_root)
    }
  })
}

/// The default toolset names for a bot whose `tools` column is `None`:
/// every config-usable built-in tool (`default_names`) plus the
/// bot-to-bot delivery tools (`bot_message`, `list_bots`). Shared by
/// `thread_registry` (thread creation) and `boot` (the Settings tool
/// picker's `(default)` badges and `Defaults` preset) so the two stay
/// in lockstep.
pub fn bot_default_names(cfg: Config) -> List(String) {
  list.append(default_names(cfg), ["bot_message", "list_bots"])
}

/// Resolve tool NAMES into specs against the compiled-in catalog — the
/// execution half of the split. Selection is config-INDEPENDENT (bots
/// plan P2: a snapshot pins its tools past later config gating — the
/// freeze overrides the gate), so every name in the compiled catalog
/// builds regardless of today's flags; the config only fills executor
/// constants (limits, timeouts, endpoints). An unknown name fails
/// loudly: a snapshot naming a tool that no longer exists in the code
/// must never be silently dropped.
pub fn by_names(
  cfg: Config,
  names: List(String),
) -> Result(List(ToolSpec), String) {
  by_names_with(cfg, dict.new(), names)
}

/// The full catalog resolution (plugin-api plan Phase 1): compiled ∪
/// providers. A name is looked up in the compiled set first, then in
/// the boot-built provider table — disjoint by construction (qualified
/// names contain `__`, compiled names never do), so the order is
/// cosmetic. Everything else is `by_names`'s contract unchanged:
/// unique names in list order, an unknown name fails loudly, codemode
/// registers LAST over the full sibling list — provider tools included,
/// so a script can call them like any sibling.
pub fn by_names_with(
  cfg: Config,
  providers: ProviderTable,
  names: List(String),
) -> Result(List(ToolSpec), String) {
  by_names_with_cache(cfg, providers, None, names)
}

/// Like `by_names_with`, wiring an optional `web_fetch_cache.Seam` into
/// `web_fetch` specs (used by `thread_registry` at boot).
pub fn by_names_with_cache(
  cfg: Config,
  providers: ProviderTable,
  cache: Option(web_fetch_cache.Seam),
  names: List(String),
) -> Result(List(ToolSpec), String) {
  // A toolset is a set: duplicates would send one schema twice and make
  // the name tuple → envelope mapping order-dependent.
  let names = list.unique(names)
  let built =
    list.try_map(names, fn(name) {
      case name {
        "http_fetch" -> Ok([fetch_spec(cfg)])
        "web_fetch" -> Ok([web_fetch_spec(cfg, cache)])
        "web_search" -> Ok([web_search_spec(cfg)])
        "bot_message" -> Ok([bot_message_spec()])
        "list_bots" -> Ok([list_bots_spec()])
        // Codemode is built last below, over the full sibling list.
        "codemode" -> Ok([])
        // The environment tools (environments plan Phase 1): compiled
        // names resolving config-INDEPENDENTLY like every other — a
        // thread created while `workspace_root` was set keeps its env
        // tools past the config being removed (the freeze overrides
        // the gate, the web_search rule); CREATE refuses when no root
        // can be frozen (the registry's gate), and hydration replays
        // the persisted per-thread root.
        "bash" -> Ok([env_bash_spec(cfg)])
        "read_file" ->
          Ok([env_spec(cfg, workspace.read_file_schema(), env_read_run)])
        "write_file" ->
          Ok([env_spec(cfg, workspace.write_file_schema(), env_write_run)])
        "list_dir" ->
          Ok([env_spec(cfg, workspace.list_dir_schema(), env_list_run)])
        other ->
          case dict.get(providers, other) {
            Ok(ProviderTool(spec: spec, ..)) -> Ok([spec])
            Error(Nil) -> Error(other)
          }
      }
    })
  case built {
    Error(unknown) -> Error("unknown tool name: " <> unknown)
    Ok(groups) -> {
      let specs = list.flatten(groups)
      // Codemode registers LAST wherever its name sat in the list,
      // capturing the sibling list it may call. With per-toolset
      // resolution those siblings are exactly the thread's toolset minus
      // codemode — everything a script can reach — and codemode itself is
      // structurally absent from them (recursion guard).
      case list.contains(names, "codemode") {
        True -> Ok(list.append(specs, [codemode_spec(specs, cfg)]))
        False -> Ok(specs)
      }
    }
  }
}

/// The default M3 toolset: the config-gated default names resolved
/// through the catalog. The default names are all compiled-in, so the
/// unwrap cannot fail — a failure would be a programmer error and crashes
/// loudly at boot (the no-silent-fallback philosophy).
pub fn default(cfg: Config) -> List(ToolSpec) {
  let assert Ok(specs) = by_names(cfg, default_names(cfg))
  specs
}

/// Where a pinnable catalog tool originates (issue #162): lets the bot
/// settings UI group external plugin/MCP tools separately from built-in
/// tools while keeping canonical wire order sorted by qualified `name`.
pub type ToolSource {
  Builtin
  Plugin(provider: String)
  Mcp(server: String)
}

/// One tool in the pinnable catalog (issues #121, #162): its wire name,
/// its resolved human-facing `title` (explicit `title` when provided,
/// otherwise the first N characters of `description` with an ellipsis),
/// its full `description` (for hover/detail inspection), and its source.
/// `title`, `description`, and `source` are display-only metadata for
/// bot configuration and never alter the LLM request envelope.
pub type CatalogTool {
  CatalogTool(
    name: String,
    title: String,
    description: String,
    source: ToolSource,
  )
}

/// The pinnable catalog (issue #121, #162): every tool a bot save can
/// accept, for the bot forms' checkbox list. Compiled tools are static;
/// plugin tools come from the boot-built provider table (both ONE
/// values shared with the validation closure — the same threading rule);
/// FOREIGN tools come from ONE bounded live `ListTools` ask per distinct
/// mounted server — the freeze's shape (a wedged server stalls its own
/// ask at the freeze budget, never the others) — so a server that has
/// come and gone since boot still shows truthfully here. A server whose
/// ask fails DEGRADES: its name lands in `unavailable` and its tools are
/// simply not listed (the save-side gate still passes any
/// `<server>__<tool>` while the server is mounted, so this is display
/// honesty, never a refusal). Entries come back sorted and deduplicated
/// by `name`; the order is canonical (a picked toolset's envelope order
/// is the picker's catalog order).
pub type Catalog {
  Catalog(tools: List(CatalogTool), unavailable: List(String))
}

pub fn catalog(
  providers: ProviderTable,
  foreign: Dict(String, ForeignServer),
  collect_deadline_ms: Int,
) -> Catalog {
  let compiled = list.map(catalog_names(), compiled_catalog_tool)
  let plugin_tools =
    providers
    |> dict.to_list
    |> list.map(fn(entry) {
      let #(qualified, ProviderTool(title: title, spec: spec)) = entry
      let desc = tool_description(spec)
      let provider = case tool_provider.split(qualified) {
        Ok(#(p, _)) -> p
        Error(Nil) -> qualified
      }
      CatalogTool(
        name: qualified,
        title: tool_provider.resolve_title(title, desc),
        description: desc,
        source: Plugin(provider),
      )
    })
  let plain = list.append(compiled, plugin_tools)
  // One bounded live ask per DISTINCT mounted server, asked
  // CONCURRENTLY (the mcp boot probe's shape — one spawned asker per
  // server, one shared reply subject owned by the CALLING process, so
  // the receive is legal): the caller blocks once for the whole
  // collection instead of once per server, so the bot forms' picker
  // stays fast no matter how many servers are mounted. Boot passes
  // freeze_ask_ms + slack (every asker self-bounds inside the freeze
  // budget; the deadline is defensive). A failed or silent server
  // DEGRADES: its name lands in `unavailable`, its tools are
  // display-omitted — the save-side gate still passes any
  // `<server>__<tool>` while the server is mounted, so this is display
  // honesty, never a refusal.
  let reply = process.new_subject()
  dict.each(foreign, fn(server, mount) {
    process.spawn_unlinked(fn() {
      process.send(reply, #(
        server,
        tool_provider.list_tools(mount.name, freeze_ask_ms),
      ))
    })
  })
  let #(foreign_tools, unavailable) =
    collect_catalog(reply, dict.keys(foreign), collect_deadline_ms, [], [])
  Catalog(
    tools: sort_and_dedup_catalog(list.append(plain, foreign_tools)),
    unavailable: list.sort(list.unique(unavailable), string.compare),
  )
}

fn sort_and_dedup_catalog(items: List(CatalogTool)) -> List(CatalogTool) {
  let sorted = list.sort(items, fn(a, b) { string.compare(a.name, b.name) })
  let #(_seen, deduped) =
    list.fold(sorted, #(dict.new(), []), fn(acc, item) {
      let #(seen, kept) = acc
      case dict.has_key(seen, item.name) {
        True -> acc
        False -> #(dict.insert(seen, item.name, Nil), [item, ..kept])
      }
    })
  list.reverse(deduped)
}

/// Build the display-only `CatalogTool` for one compiled-in tool name.
fn compiled_catalog_tool(name: String) -> CatalogTool {
  let #(title, schema) = case name {
    "http_fetch" -> #(Some(http_fetch.title), Some(http_fetch.schema()))
    "web_fetch" -> #(Some(web_fetch.title), Some(web_fetch.schema()))
    "web_search" -> #(Some(web_search.title), Some(web_search.schema()))
    "bot_message" -> #(
      Some("Send an async message to another bot"),
      Some(bot_message_spec().tool),
    )
    "list_bots" -> #(
      Some("List available bots and whether they accept messages"),
      Some(list_bots_spec().tool),
    )
    "codemode" -> #(Some(codemode.title), Some(codemode.schema()))
    "bash" -> #(Some(workspace.bash_title), Some(workspace.bash_schema()))
    "read_file" -> #(
      Some(workspace.read_file_title),
      Some(workspace.read_file_schema()),
    )
    "write_file" -> #(
      Some(workspace.write_file_title),
      Some(workspace.write_file_schema()),
    )
    "list_dir" -> #(
      Some(workspace.list_dir_title),
      Some(workspace.list_dir_schema()),
    )
    // Every name in `catalog_names` must have a case line here (title +
    // schema), or this fallback blanks the picker's title/description for
    // it — keep both lists in lockstep when adding a compiled tool.
    _ -> #(None, None)
  }
  let desc = case schema {
    Some(tool) -> schema_description(tool)
    None -> ""
  }
  CatalogTool(
    name: name,
    title: tool_provider.resolve_title(title, desc),
    description: desc,
    source: Builtin,
  )
}

/// Collect the spawned per-server ask results off the shared subject,
/// within the deadline (the mcp boot probe's collection rule). The
/// PENDING server names are tracked, not a count: a result that never
/// lands within the budget joins `unavailable` with its NAME — the
/// picker omits its tools AND says so, never silently. (Each asker
/// self-bounds inside the freeze budget, so the deadline is defensive;
/// this path keeps it honest.) Public for the timeout-path test — pass
/// a tiny deadline instead of sleeping for the real one.
pub fn collect_catalog(
  reply: Subject(#(String, Result(List(tool_provider.ToolDef), String))),
  pending: List(String),
  deadline_ms: Int,
  collected: List(CatalogTool),
  unavailable: List(String),
) -> #(List(CatalogTool), List(String)) {
  case pending {
    [] -> #(collected, unavailable)
    _ ->
      case process.receive(reply, deadline_ms) {
        Error(Nil) -> #(collected, list.append(unavailable, pending))
        Ok(#(server, Ok(defs))) ->
          collect_catalog(
            reply,
            list.filter(pending, fn(p) { p != server }),
            deadline_ms,
            list.append(
              collected,
              list.map(defs, fn(def) {
                CatalogTool(
                  name: tool_provider.qualified(server, def.name),
                  title: tool_provider.resolve_title(def.title, def.description),
                  description: def.description,
                  source: Mcp(server),
                )
              }),
            ),
            unavailable,
          )
        Ok(#(server, Error(_))) ->
          collect_catalog(
            reply,
            list.filter(pending, fn(p) { p != server }),
            deadline_ms,
            collected,
            [server, ..unavailable],
          )
      }
  }
}

/// The full ENTRY resolution (plugin-api plan Phase 2): compiled ∪
/// providers ∪ foreign. `by_names_with`'s contract, extended one rung:
/// a `ToolsetEntry` with no schema resolves like a plain name (compiled
/// dispatch, then the provider table); a FOREIGN entry builds its spec
/// from the FROZEN canonical schema text — hydration's path, which
/// never contacts the server — with the executor addressing the
/// server's adapter actor by name. Unknown names fail loudly exactly
/// as before; a foreign entry naming an unmounted server fails loudly
/// too (hydration must never silently narrow). Codemode registers LAST
/// over the assembled spec list, foreign tools included, so a script
/// can call them like any sibling.
pub fn by_entries_with(
  cfg cfg: Config,
  providers providers: ProviderTable,
  foreign foreign: Dict(String, ForeignServer),
  entries entries: List(ToolsetEntry),
) -> Result(List(ToolSpec), String) {
  by_entries_with_cache(
    cfg: cfg,
    providers: providers,
    foreign: foreign,
    web_fetch_cache: None,
    entries: entries,
  )
}

/// Like `by_entries_with`, threading an optional `web_fetch_cache.Seam` into
/// `web_fetch` specs.
pub fn by_entries_with_cache(
  cfg cfg: Config,
  providers providers: ProviderTable,
  foreign foreign: Dict(String, ForeignServer),
  web_fetch_cache web_fetch_cache: Option(web_fetch_cache.Seam),
  entries entries: List(ToolsetEntry),
) -> Result(List(ToolSpec), String) {
  // A toolset is a set: duplicates would send one schema twice and
  // make the entry tuple → envelope mapping order-dependent.
  let names = list.map(entries, fn(entry) { entry.name })
  case list.length(names) == list.length(list.unique(names)) {
    False -> Error("duplicate tool name in toolset")
    True -> {
      let built =
        list.try_map(entries, fn(entry) {
          // A schema on a plain (compiled/plugin) name is a corrupt
          // manifest row: refused loudly, never silently ignored (the
          // check runs outside the dispatch, whose guards cannot call
          // functions).
          let plain_with_schema = case entry.schema_json {
            None -> False
            Some(_) ->
              tools_is_compiled_name(entry.name)
              || dict.has_key(providers, entry.name)
          }
          case plain_with_schema {
            True ->
              Error(Reason("corrupt manifest entry '" <> entry.name <> "'"))
            False ->
              dispatch_entry(cfg, providers, foreign, web_fetch_cache, entry)
          }
        })
      case built {
        Error(UnknownName(name)) -> Error("unknown tool name: " <> name)
        Error(Reason(text)) -> Error(text)
        Ok(groups) -> {
          let specs = list.flatten(groups)
          // Codemode registers LAST wherever its name sat in the
          // entries — capturing the sibling list it may call, foreign
          // tools included, itself structurally absent from them.
          case list.contains(names, "codemode") {
            True -> Ok(list.append(specs, [codemode_spec(specs, cfg)]))
            False -> Ok(specs)
          }
        }
      }
    }
  }
}

/// One entry's dispatch (the corruption pre-check in `by_entries_with`
/// has already filtered schema-on-plain-name rows).
fn dispatch_entry(
  cfg: Config,
  providers: ProviderTable,
  foreign: Dict(String, ForeignServer),
  web_fetch_cache: Option(web_fetch_cache.Seam),
  entry: ToolsetEntry,
) -> Result(List(ToolSpec), ResolutionError) {
  case entry {
    ToolsetEntry("http_fetch", _, _) -> Ok([fetch_spec(cfg)])
    ToolsetEntry("web_fetch", _, _) ->
      Ok([web_fetch_spec(cfg, web_fetch_cache)])
    ToolsetEntry("web_search", _, _) -> Ok([web_search_spec(cfg)])
    ToolsetEntry("bot_message", _, _) -> Ok([bot_message_spec()])
    ToolsetEntry("list_bots", _, _) -> Ok([list_bots_spec()])
    // Codemode is built last below, over the full sibling list.
    ToolsetEntry("codemode", _, _) -> Ok([])
    ToolsetEntry("bash", _, _) -> Ok([env_bash_spec(cfg)])
    ToolsetEntry("read_file", _, _) ->
      Ok([
        env_spec(cfg, workspace.read_file_schema(), env_read_run),
      ])
    ToolsetEntry("write_file", _, _) ->
      Ok([
        env_spec(cfg, workspace.write_file_schema(), env_write_run),
      ])
    ToolsetEntry("list_dir", _, _) ->
      Ok([
        env_spec(cfg, workspace.list_dir_schema(), env_list_run),
      ])
    ToolsetEntry(name, _, None) ->
      case dict.get(providers, name) {
        Ok(ProviderTool(spec: spec, ..)) -> Ok([spec])
        Error(Nil) -> Error(UnknownName(name))
      }
    ToolsetEntry(name, description, Some(schema_json)) ->
      case tool_provider.split(name) {
        Error(Nil) ->
          // A foreign entry whose name carries no reserved
          // separator is a corrupt manifest row, not a
          // resolution miss: refused loudly, never narrowed.
          Error(Reason(
            "frozen entry '" <> name <> "' has no reserved separator",
          ))
        Ok(#(server, tool)) ->
          case dict.get(foreign, server) {
            Error(Nil) ->
              Error(Reason("mcp server '" <> server <> "' is not available"))
            Ok(server_mount) ->
              // Belt-and-braces: the frozen text was validated
              // at freeze; a corrupted row refuses hydration
              // loudly rather than encoding garbage.
              case tool_provider.valid_parameters(schema_json) {
                True ->
                  Ok([
                    foreign_spec(
                      cfg: cfg,
                      qualified: name,
                      description: description,
                      tool: tool,
                      server: server_mount,
                      schema_json: schema_json,
                    ),
                  ])
                False ->
                  Error(Reason(
                    "frozen schema for '"
                    <> name
                    <> "' failed boundary validation",
                  ))
              }
          }
      }
  }
}

/// `by_entries_with`'s internal error vocabulary: a name the catalog
/// does not know (the loud `by_names` wording) versus a foreign entry
/// with its own reason text (already phrased for the operator).
type ResolutionError {
  UnknownName(String)
  Reason(String)
}

fn tools_is_compiled_name(name: String) -> Bool {
  is_compiled_name(name)
}

/// The FOREIGN spec executor (plugin-api plan Phase 2): identical to a
/// plugin spec's — the executor addresses its adapter actor BY NAME
/// (the pre-minted value from `ForeignServer`) through the SAME select
/// loop (`tool_provider.run`), deadline, monitor, cancel re-signal and
/// all — but the wire schema is the FROZEN canonical text, not live
/// catalog state. A server that died after create renders the honest
/// tool error; nothing about the frozen envelope changes.
pub fn foreign_spec(
  cfg cfg: Config,
  qualified qualified: String,
  description description: String,
  tool tool: String,
  server server: ForeignServer,
  schema_json schema_json: String,
) -> ToolSpec {
  let provider = server.name
  let timeout_ms = server.timeout_ms
  let max_output_chars = cfg.plugin_max_output_chars
  ToolSpec(
    tool: function_tool(
      name: qualified,
      description: description,
      parameters_json: schema_json,
    ),
    run: fn(ctx, arguments) {
      tool_provider.run(
        provider: provider,
        tool: tool,
        timeout_ms: timeout_ms,
        max_output_chars: max_output_chars,
        cancel: ctx.cancel,
        arguments: arguments,
      )
    },
  )
}

/// The bot-to-bot delivery tool (bots plan P3c, #97). Never part of the
/// HUMAN default toolset — a plain thread has no bot identity to send
/// from, so its executor errors honestly if a hand-built toolset ever
/// names it. Create-from-bot with `bot.tools = NULL` resolves to the
/// human default PLUS this name (the registry's bot-default transform),
/// so ordinary bots get the feature without listing it; a bot that wants
/// it gone names an explicit list without it. The executor is a thin
/// adapter over the ctx's `Delivery` closures: resolve the sender's
/// current display name (ask-at-send — renames stay current, a deleted
/// sender is an honest tool error), then ask the thread registry to
/// route + deliver. Async by decision (#77): the result is the receipt —
/// it never waits for the target's turn. Guard refusals and a busy
/// target render as failed tool results (tool errors are not loop
/// errors); the receipt names the thread the conversation landed in.
fn bot_message_spec() -> ToolSpec {
  ToolSpec(
    tool: function_tool(
      name: "bot_message",
      description: "Send an async message to another bot. `to` is the bot's"
        <> " name (matching is case-insensitive), or a thread id from a"
        <> " previous bot_message receipt (precise addressing). Returns a"
        <> " receipt naming the thread the"
        <> " message landed in; the target bot answers on its own next turn"
        <> " — replies arrive as user messages prefixed `From <bot> (thread"
        <> " <id>):`. Refused when the target is unknown, archived, has"
        <> " inbound disabled, is yourself, or the hop-depth limit is hit;"
        <> " busy when it is mid-turn (retry then).",
      parameters_json: "{\"type\":\"object\",\"properties\":{\"to\":{\"type\":\"string\","
        <> "\"description\":\"Target bot name, or a thread id (s<N>) from a"
        <> " previous receipt\"},\"text\":{\"type\":\"string\","
        <> "\"description\":\"Message to deliver\"}},\"required\":[\"to\","
        <> "\"text\"],\"additionalProperties\":false}",
    ),
    run: fn(ctx, arguments) { bot_message_run(ctx.delivery, arguments) },
  )
}

fn bot_message_run(
  delivery: Option(Delivery),
  arguments: String,
) -> Result(String, String) {
  case delivery {
    // Only reachable through a hand-built toolset naming the tool on a
    // plain thread (snapshots persist what they were created with): the
    // thread has no bot identity to send from.
    None -> Error("bot_message: this thread has no bot identity to send from")
    Some(d) -> {
      use parsed <- result.try(parse_bot_message_args(arguments))
      use sender <- result.try(case d.sender_name() {
        Ok(name) -> Ok(name)
        Error(Nil) ->
          // Both honest causes: a deleted sender (ON DELETE SET NULL left
          // the thread without a working identity) or an ask that timed
          // out — the model cannot tell them apart, so neither does the
          // error text (cubic PR review).
          Error(
            "bot_message: the sender bot is unavailable (deleted, or the"
            <> " registry ask timed out)",
          )
      })
      let request =
        delivery.Request(
          from_bot_id: d.bot_id,
          from_bot_name: sender,
          from_thread_id: d.thread_id,
          depth: d.depth,
          to: parsed.to,
          text: parsed.text,
        )
      case d.deliver(request) {
        Error(_) ->
          // At-most-once, honestly stated: the timeout means the outcome
          // is UNKNOWN — the registry may have taken the line and be
          // delivering it right now, so a blind retry can duplicate it
          // (cubic PR review).
          Error(
            "bot_message: delivery timed out; outcome unknown — the message"
            <> " may still have been delivered",
          )
        Ok(delivery.Delivered(thread_id)) ->
          Ok(
            "delivered to "
            <> parsed.to
            <> " in thread "
            <> thread_id
            <> " — replies arrive as a user message; address yours to"
            <> " thread "
            <> thread_id
            <> " or the bot's name",
          )
        Ok(delivery.Busy) ->
          Error(
            "bot_message: "
            <> parsed.to
            <> " is mid-turn; try again on its next turn",
          )
        Ok(delivery.Refused(reason)) -> Error("bot_message refused: " <> reason)
      }
    }
  }
}

type BotMessageArgs {
  BotMessageArgs(to: String, text: String)
}

fn parse_bot_message_args(arguments: String) -> Result(BotMessageArgs, String) {
  let decoder = {
    use to <- decode.field("to", decode.string)
    use text <- decode.field("text", decode.string)
    decode.success(BotMessageArgs(to: string.trim(to), text: text))
  }
  case json.parse(arguments, decoder) {
    Ok(args) ->
      case args.to, string.trim(args.text) == "" {
        "", _ | _, True ->
          Error("bot_message requires a non-empty `to` and `text`")
        _, False -> Ok(args)
      }
    Error(_) -> Error("invalid bot_message arguments: {\"to\", \"text\"}")
  }
}

/// Bot discoverability (#127): the list half of bot-to-bot messaging.
/// Injected wherever `bot_message` is — the registry's bot-default
/// sentinel — never in the human default set (nobody to list for on a
/// plain thread). Lookups on the delivery path are case-insensitive, so
/// the receipt hands the model the exact DISPLAY names but does not
/// demand they be copied verbatim.
fn list_bots_spec() -> ToolSpec {
  ToolSpec(
    tool: function_tool(
      name: "list_bots",
      description: "List the bots available to message. Returns each bot's"
        <> " exact name and whether it accepts inbound bot messages."
        <> " Addressing in bot_message is case-insensitive, so casing"
        <> " need not be copied.",
      parameters_json: "{\"type\":\"object\",\"properties\":{},"
        <> "\"additionalProperties\":false}",
    ),
    run: fn(ctx, _arguments) { list_bots_run(ctx.delivery) },
  )
}

fn list_bots_run(delivery: Option(Delivery)) -> Result(String, String) {
  case delivery {
    // Only reachable through a hand-built toolset naming the tool on a
    // plain thread (snapshots persist what they were created with): the
    // thread has no bot identity — and no peer bots to list.
    None -> Error("list_bots: this thread has no bot identity to list for")
    Some(d) ->
      case d.list_bots() {
        Error(Nil) ->
          Error("list_bots: the bot registry is unavailable; try again")
        Ok(bots) -> Ok(render_bot_list(d.bot_id, bots))
      }
  }
}

/// One line per bot: exact display name, a `(you)` marker for the
/// sender, and the inbound gate (the delivery guard's own vocabulary,
/// so the model can predict a refusal before spending the round trip).
fn render_bot_list(
  own_bot_id: String,
  bots: List(delivery.BotListing),
) -> String {
  case bots {
    [] -> "no bots exist yet — ask the operator to create one"
    _ ->
      bots
      |> list.map(fn(bot) {
        let you = case bot.bot_id == own_bot_id {
          True -> " (you)"
          False -> ""
        }
        "- "
        <> flatten_bot_name(bot.name)
        <> you
        <> ": "
        <> inbound_label(bot.allow_inbound)
      })
      |> string.join("\n")
  }
}

fn inbound_label(allow_inbound: Bool) -> String {
  case allow_inbound {
    True -> "accepts bot messages"
    False -> "does NOT accept bot messages"
  }
}

/// Bot names ride display surfaces that are one ENTRY per line (the
/// roster above) or one LINE (the delivery path's unknown-target
/// refusal): a name containing a line break would fabricate entries in
/// what the model reads as a list, so it flattens to spaces here, at
/// the render sites. `validate_name` only trims, and pre-existing rows
/// keep whatever they were saved with — naming validation is a wider
/// question than either surface, deliberately out of scope here.
pub fn flatten_bot_name(name: String) -> String {
  name
  |> string.replace("\n", " ")
  |> string.replace("\r", " ")
}

/// The environment tools' spec assembly (environments plan Phase 1):
/// the schema and executor live in the leaf `nexus/workspace`; this bridge
/// closes over the CONFIG constants (timeout, output cap) exactly like
/// `fetch_spec`, and the executor reads its routing from the ctx's
/// `environment` handle — the registry's per-thread runner wrapper's
/// injection. Env tools are ordinary catalog siblings: codemode
/// scripts call them like any other (the plan's synergy rule), and a
/// toolset naming them without a handle errors honestly at run time
/// (mirroring `bot_message` on a plain thread).
type EnvRun =
  fn(Int, Int, Option(Environment), Subject(Nil), String) ->
    Result(String, String)

fn env_bash_spec(cfg: Config) -> ToolSpec {
  let sandbox = sandbox_config(cfg)
  ToolSpec(tool: workspace.bash_schema(), run: fn(ctx, arguments) {
    workspace.bash_with_sandbox(
      timeout_ms: cfg.env_timeout_ms,
      max_output_bytes: cfg.env_max_output_bytes,
      sandbox: sandbox,
      environment: ctx.environment,
      cancel: ctx.cancel,
      arguments: arguments,
    )
  })
}

fn sandbox_config(cfg: Config) -> workspace.SandboxConfig {
  let backend = case cfg.workspace_sandbox {
    config.SandboxNone -> workspace.SandboxNone
    config.SandboxBwrap -> workspace.SandboxBwrap
    config.SandboxNono -> workspace.SandboxNono
  }
  workspace.SandboxConfig(
    backend: backend,
    sandbox_bin: cfg.workspace_sandbox_bin,
    toolchain: cfg.workspace_toolchain,
    state_dir: cfg.workspace_state_dir,
    max_memory_mb: cfg.workspace_max_memory_mb,
    max_pids: cfg.workspace_max_pids,
  )
}

fn env_read_run(
  _timeout_ms: Int,
  max_bytes: Int,
  environment: Option(Environment),
  cancel: Subject(Nil),
  arguments: String,
) -> Result(String, String) {
  workspace.read_file(
    max_output_bytes: max_bytes,
    environment: environment,
    cancel: cancel,
    arguments: arguments,
  )
}

fn env_write_run(
  _timeout_ms: Int,
  _max_bytes: Int,
  environment: Option(Environment),
  cancel: Subject(Nil),
  arguments: String,
) -> Result(String, String) {
  workspace.write_file(
    environment: environment,
    cancel: cancel,
    arguments: arguments,
  )
}

fn env_list_run(
  _timeout_ms: Int,
  _max_bytes: Int,
  environment: Option(Environment),
  cancel: Subject(Nil),
  arguments: String,
) -> Result(String, String) {
  workspace.list_dir(
    environment: environment,
    cancel: cancel,
    arguments: arguments,
  )
}

fn env_spec(cfg: Config, schema: ChatCompletionTool, run: EnvRun) -> ToolSpec {
  let timeout_ms = cfg.env_timeout_ms
  let max_output_bytes = cfg.env_max_output_bytes
  ToolSpec(tool: schema, run: fn(ctx, arguments) {
    run(timeout_ms, max_output_bytes, ctx.environment, ctx.cancel, arguments)
  })
}

fn fetch_spec(cfg: Config) -> ToolSpec {
  let exec =
    http_fetch.run(
      cfg.http_fetch_max_bytes,
      cfg.http_fetch_timeout_ms,
      cfg.http_fetch_allow_private,
    )
  ToolSpec(
    tool: http_fetch.schema(),
    // ctx-ignoring adapter: http_fetch itself stays a pure fn(String).
    run: fn(_ctx, arguments) { exec(arguments) },
  )
}

fn web_fetch_spec(
  cfg: Config,
  cache: Option(web_fetch_cache.Seam),
) -> ToolSpec {
  let opts =
    web_fetch.Options(
      max_raw_bytes: cfg.web_fetch_max_raw_bytes,
      timeout_ms: cfg.http_fetch_timeout_ms,
      allow_private: cfg.http_fetch_allow_private,
      default_chars: cfg.web_fetch_default_chars,
      max_chars: cfg.web_fetch_max_chars,
      max_decompressed_bytes: cfg.web_fetch_max_decompressed_bytes,
      cache: cache,
    )
  ToolSpec(tool: web_fetch.schema(), run: fn(_ctx, arguments) {
    web_fetch.run(opts)(arguments)
  })
}

fn web_search_spec(cfg: Config) -> ToolSpec {
  let searxng_base_url = cfg.searxng_base_url
  let searxng_token = cfg.searxng_token
  let timeout_ms = cfg.http_fetch_timeout_ms
  ToolSpec(tool: web_search.schema(), run: fn(_ctx, arguments) {
    // A snapshot can pin web_search past losing the SearxNG config
    // (the freeze overrides the gate); the call then fails loudly at
    // run time — the executor error renders as tool content.
    case searxng_base_url {
      Some(base) -> web_search.run(base, searxng_token, timeout_ms)(arguments)
      None -> Error("web_search: SearxNG is not configured")
    }
  })
}

/// The codemode spec over the already-built sibling list. codemode.gleam
/// is a leaf module (no import of this one — Gleam forbids the cycle), so
/// the bridge lives here: hosts are the siblings, and each host call
/// reuses this turn's ToolCtx. Only `(name, spec.run)` pairs and the two
/// codemode scalars are captured, keeping `Config` and wire schemas out
/// of the codemode engine child's copied heap.
fn codemode_spec(siblings: List(ToolSpec), cfg: Config) -> ToolSpec {
  let timeout_ms = cfg.codemode_timeout_ms
  let max_output_chars = cfg.codemode_max_output_chars
  let sibling_runners =
    list.map(siblings, fn(spec) { #(tool_name(spec), spec.run) })
  ToolSpec(tool: codemode.schema(), run: fn(ctx, arguments) {
    let hosts =
      list.map(sibling_runners, fn(pair) {
        let #(name, run) = pair
        codemode.HostTool(name: name, call: fn(args) { run(ctx, args) })
      })
    codemode.run(hosts, timeout_ms, max_output_chars, ctx.cancel, arguments)
  })
}

/// The wire schemas, in registry order — this exact list goes into every
/// request.
pub fn schemas(specs: List(ToolSpec)) -> List(ChatCompletionTool) {
  list.map(specs, fn(spec: ToolSpec) { spec.tool })
}

/// Execute a call by tool name. Unknown tools and failing executors both
/// produce an error rendered as tool content by the agent loop.
pub fn execute(
  specs: List(ToolSpec),
  ctx: ToolCtx,
  name: String,
  arguments: String,
) -> Result(String, String) {
  case list.find(specs, fn(spec: ToolSpec) { tool_name(spec) == name }) {
    Error(_) -> Error("unknown tool: " <> name)
    Ok(spec) -> spec.run(ctx, arguments)
  }
}

pub fn tool_name(spec: ToolSpec) -> String {
  let chat.FunctionTool(function: function) = spec.tool
  function.name
}

pub fn tool_description(spec: ToolSpec) -> String {
  schema_description(spec.tool)
}

fn schema_description(tool: ChatCompletionTool) -> String {
  let chat.FunctionTool(function: function) = tool
  option.unwrap(function.description, "")
}

/// Build a function schema from raw JSON parameter-schema text.
pub fn function_tool(
  name name: String,
  description description: String,
  parameters_json parameters_json: String,
) -> ChatCompletionTool {
  let parameters = case json.parse(parameters_json, decode.dynamic) {
    Ok(dynamic) -> Some(dynamic)
    Error(_) -> None
  }
  chat.FunctionTool(function: FunctionObject(
    name: name,
    description: Some(description),
    parameters: parameters,
    strict: None,
  ))
}
