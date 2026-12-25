//// The tool-provider protocol (docs/plans/completed/plugin-api.md): the ONE
//// in-process seam every external tool source speaks. A provider is a
//// named OTP actor registered under `nexus_plugin_<name>`; tool
//// executors address it BY NAME (never a captured `Subject`), so a
//// restart cannot dangle a reference in the catalog.
////
//// Three deployments share this protocol: compiled-in plugin actors
//// (tier-1 via `nexus/tools/plugin`, v1 compiled into the release), MCP
//// client adapters (a config option, Phase 2), and remote node
//// adapters (the environments plan's tool plane). The agent loop never
//// learns what a provider is — `nexus/tools/plugin` turns ToolDefs into
//// ordinary `ToolSpec`s at the catalog, and the loop executes them like
//// any compiled tool.
////
//// This module is deliberately a LEAF (gleam_erlang + stdlib + the
//// tiny `nexus/support/rescue` catch-all — nothing nexus-side imports back):
//// the protocol types, the boundary validation every ToolDef passes
//// before its name may enter the catalog, the per-call adapter
//// executor (the select loop), and the bounded boot-time ListTools
//// ask. Catalog assembly (`ToolSpec` construction, bundle wiring)
//// lives in `nexus/tools/plugin`, which imports this module; nothing here
//// imports `nexus/tools` — no cycle, and the protocol stays testable
//// against fake actors alone.
////
//// Subject ownership (the AGENTS.md pitfall): only the CALLER of
//// `run` — the per-turn worker — receives on its subjects. The reply
//// subject is minted inside `run` (caller-owned), the cancel subject
//// arrives from the caller, and providers only ever RECEIVE messages;
//// plugins never see a Gleam subject they don't own.

import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process.{type Name, type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import nexus/support/rescue
import nexus/support/text

/// The byte bound on a ToolDef's `parameters_json`: schemas are small;
/// anything bigger is refused at the boundary before it can enter the
/// catalog or a frozen manifest (Phase 2). Generous by an order of
/// magnitude against every schema in this repo.
pub const max_parameters_bytes = 16_384

/// The character cap on a ToolDef's explicit human-facing `title`.
/// Titles are display-only (never sent in the LLM request envelope),
/// and bounding them keeps untrusted MCP servers from bloating the
/// settings UI.
pub const max_title_chars = 200

/// When a tool omits `title` (or provides a blank one), `resolve_title`
/// derives a UI title from the first N characters of `description`
/// (with whitespace collapsed) plus an ellipsis when truncated.
pub const fallback_title_max_chars = 120

/// One tool a provider exposes. `name` is UNQUALIFIED ("fetch"); the
/// catalog qualifies it to "<provider>__fetch" so wire names stay in
/// `^[a-zA-Z0-9_-]+$`. `title` is an optional concise human-facing
/// summary for the bot-configuration UI (matching MCP's `title` field;
/// never sent in the LLM request envelope). `description` is the
/// LLM-facing tool description. `parameters_json` is raw JSON-schema
/// text — the same convention as `tools.function_tool`, except here it
/// is UNTRUSTED input and must pass `valid_parameters` before use.
pub type ToolDef {
  ToolDef(
    name: String,
    title: Option(String),
    description: String,
    parameters_json: String,
  )
}

/// A provider's reply to one call. Plain text plus an ok/err flag —
/// the ADAPTER truncates centrally (hostile-text invariant enforced at
/// the boundary, not delegated to untrusted sources). `ToolErr` is a
/// failed tool result, never a loop error: the round commits and the
/// model self-corrects.
pub type ToolReply {
  ToolOk(content: String)
  ToolErr(message: String)
}

/// Project provenance for a tool call (`docs/plans/projects.md` §4):
/// `slug` is the immutable partition key; `name` is the display name
/// resolved at turn time (falling back to `slug` when the project
/// cannot be resolved, e.g. deleted or registry unavailable).
pub type ProjectContext {
  ProjectContext(slug: String, name: String)
}

/// Trusted-side per-call context delivered to compiled-in plugins and
/// tool providers (`docs/plans/projects.md` §4). Never supplied by the
/// LLM and never encoded into LLM request bytes.
pub type CallContext {
  CallContext(
    project: Option(ProjectContext),
    thread_id: Option(String),
    bot_id: Option(String),
  )
}

/// Empty call context (unassigned thread, no thread/bot metadata).
pub fn empty_call_context() -> CallContext {
  CallContext(project: None, thread_id: None, bot_id: None)
}

/// A tier-1 plugin DECLARATION (the vocabulary; the actor that runs it
/// lives in `nexus/tools/plugin`). One synchronous `call` fn serves every
/// tool — dispatch by `tool` name is the plugin's business — and the
/// SDK gives each call its own process, so `call` may block and a
/// crash is answered as a tool error, never an actor death.
/// `timeout_ms` overrides the config default per provider. Hosted here
/// (not in `nexus/tools/plugin`) so plugin declarations — `nexus/tools/plugin_*` —
/// import only this leaf, never the SDK module that imports them
/// (the codemode↔tools cycle rule).
pub type Plugin {
  Plugin(
    name: String,
    tools: List(ToolDef),
    call: fn(CallContext, String, String) -> Result(String, String),
    timeout_ms: Option(Int),
  )
}

/// The UI/validation type of one plugin configuration field
/// (`docs/plans/completed/plugin-config.md`, Phase 1). Hosted in this leaf module so
/// compiled-in plugin declarations (`plugin_example`, `plugin_searxng`, …)
/// import only `tool_provider` without creating a cycle through `plugin`.
pub type FieldKind {
  StringField
  UrlField
  SecretField
  IntField
  BoolField
}

/// One configuration field declared by a compiled-in plugin. Drives both
/// schema validation in `plugin_registry` and generic form rendering in
/// Settings → Plugins.
pub type ConfigField {
  ConfigField(
    key: String,
    label: String,
    description: String,
    kind: FieldKind,
    required: Bool,
    default: Option(String),
  )
}

/// Validated, decrypted configuration handed to a plugin's `build` function:
/// non-secret fields in `settings`, decrypted `SecretField` values in
/// `secrets`.
pub type ResolvedConfig {
  ResolvedConfig(settings: Dict(String, String), secrets: Dict(String, String))
}

/// Operational boot context passed to a plugin's `build` function alongside
/// its DB-backed `ResolvedConfig` (values that come from server guardrails
/// rather than per-plugin Settings forms).
pub type BuildContext {
  BuildContext(http_fetch_timeout_ms: Int)
}

/// Static declaration of a compiled-in plugin: metadata, config schema,
/// exposed tools (visible in Settings even when disabled), and a pure builder
/// that turns operational context + resolved config into a runnable `Plugin`.
pub type PluginDefinition {
  PluginDefinition(
    name: String,
    title: String,
    description: String,
    config_schema: List(ConfigField),
    tools: List(ToolDef),
    build: fn(BuildContext, ResolvedConfig) -> Result(Plugin, String),
  )
}

/// The protocol. `Call`'s `reply` is created by and owned by the
/// CALLER (the per-turn worker); exactly one reply must eventually
/// arrive, and the adapter enforces the deadline regardless.
/// `Cancelled` is a best-effort notice (user Stop or adapter deadline):
/// the transcript already carries its cancelled/timeout result — this
/// lets the provider stop work. Mirrors MCP's notifications/cancelled.
pub type Msg {
  ListTools(reply: Subject(Result(List(ToolDef), String)))
  Call(
    ref: Reference,
    tool: String,
    arguments: String,
    ctx: CallContext,
    reply: Subject(ToolReply),
  )
  Cancelled(ref: Reference)
}

// ---------------------------------------------------------------------------
// Names and boundary validation
// ---------------------------------------------------------------------------

/// Mint a provider's registered name. Names are atoms: minted ONCE at
/// boot and threaded as a value (`process.new_name` suffixes a unique
/// counter, so a second mint is a DIFFERENT name — never re-derive a
/// provider's name from its string).
pub fn name(provider: String) -> Name(Msg) {
  process.new_name("nexus_plugin_" <> provider)
}

/// The qualified wire name `<provider>__<tool>`. `__` is reserved on
/// the provider half (see `valid_name`), so qualification is unambiguous
/// even when the tool half contains `__` or leading/trailing `_`, and a
/// qualified name can never equal a compiled-in tool name (none of which
/// contain `__`).
pub fn qualified(provider: String, tool: String) -> String {
  provider <> "__" <> tool
}

/// Split a qualified wire name back into its halves — the provider
/// (MCP server / plugin) and the unqualified tool — at the FIRST `__`.
/// Because a valid provider half contains no `__` and does not end with
/// `_`, the first `__` is guaranteed to be the separator even when the
/// tool half contains `__` or leading/trailing `_` (e.g.
/// `Home_Assist__assist_satellite__broadcast` splits to
/// `#("Home_Assist", "assist_satellite__broadcast")` and `a___b` splits
/// to `#("a", "_b")`, since `a_` is not a valid provider name).
pub fn split(qualified: String) -> Result(#(String, String), Nil) {
  case string.split_once(qualified, "__") {
    Ok(#(provider, tool)) ->
      case valid_name(provider) && valid_tool_name(tool) {
        True -> Ok(#(provider, tool))
        False -> Error(Nil)
      }
    Error(Nil) -> Error(Nil)
  }
}

/// A provider (plugin or MCP server) name is admissible when it is
/// non-empty, every character is in `[a-zA-Z0-9_-]`, it contains no
/// `__`, and it neither starts nor ends with `_`. Keeping `__` and
/// trailing `_` out of the provider half ensures the first `__` in
/// `qualified(provider, tool)` is always the exact separator.
pub fn valid_name(name: String) -> Bool {
  name != ""
  && !string.contains(name, "__")
  && !string.starts_with(name, "_")
  && !string.ends_with(name, "_")
  && list.all(string.to_graphemes(name), is_name_char)
}

/// A tool half-name is admissible when it is non-empty and every
/// character is in `[a-zA-Z0-9_-]` (the OpenAI-compatible wire charset).
/// Unlike provider names, external MCP servers routinely expose tool
/// names containing `__` or edge underscores (e.g. Home Assistant's
/// `assist_satellite__broadcast`); `split` recovers them unambiguously
/// because the provider half forbids `__` and trailing `_`.
pub fn valid_tool_name(name: String) -> Bool {
  name != "" && list.all(string.to_graphemes(name), is_name_char)
}

fn is_name_char(g: String) -> Bool {
  case g {
    "a"
    | "b"
    | "c"
    | "d"
    | "e"
    | "f"
    | "g"
    | "h"
    | "i"
    | "j"
    | "k"
    | "l"
    | "m"
    | "n"
    | "o"
    | "p"
    | "q"
    | "r"
    | "s"
    | "t"
    | "u"
    | "v"
    | "w"
    | "x"
    | "y"
    | "z" -> True
    "A"
    | "B"
    | "C"
    | "D"
    | "E"
    | "F"
    | "G"
    | "H"
    | "I"
    | "J"
    | "K"
    | "L"
    | "M"
    | "N"
    | "O"
    | "P"
    | "Q"
    | "R"
    | "S"
    | "T"
    | "U"
    | "V"
    | "W"
    | "X"
    | "Y"
    | "Z" -> True
    "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9" -> True
    "-" | "_" -> True
    _ -> False
  }
}

/// A `parameters_json` is admissible when it fits the byte bound,
/// parses as JSON, and has an OBJECT root (a tool schema is always an
/// object; arrays/scalars are refused). Unlike `tools.function_tool`'s
/// forgiving parse — right for compiled-in programmer error — this is
/// the boundary check for UNTRUSTED provider input.
pub fn valid_parameters(parameters_json: String) -> Bool {
  string.byte_size(parameters_json) <= max_parameters_bytes
  && case
    json.parse(parameters_json, decode.dict(decode.string, decode.dynamic))
  {
    Ok(_) -> True
    Error(_) -> False
  }
}

/// Resolve the human-facing UI title for a tool (issue #162):
///
/// 1. When `title` is `Some` and non-blank after collapsing whitespace,
///    use it (capped at `max_title_chars`).
/// 2. Otherwise fall back to `description` (whitespace-collapsed),
///    taking at most `fallback_title_max_chars` characters with a
///    trailing ellipsis (`…`) when truncated (breaking cleanly at a
///    word boundary when one lies in the second half of the budget).
/// 3. When both are blank, returns `""`.
pub fn resolve_title(title: Option(String), description: String) -> String {
  let explicit = case title {
    Some(text) -> normalize_inline_whitespace(text)
    None -> ""
  }
  case explicit {
    "" ->
      description
      |> normalize_inline_whitespace
      |> truncate_inline(fallback_title_max_chars)
    text -> truncate_inline(text, max_title_chars)
  }
}

/// Collapse runs of whitespace (spaces, tabs, newlines, vertical tabs,
/// form feeds) into single spaces and trim both ends so multi-line
/// plugin/MCP descriptions render cleanly on one compact summary line.
/// Shares `nexus/support/text.collapse_whitespace` with `thread/utility`
/// and `ui/settings`.
pub fn normalize_inline_whitespace(text: String) -> String {
  text.collapse_whitespace(text)
}

/// Truncate normalized text to at most `max_chars` graphemes, appending
/// `"…"` when cut. Prefers a word boundary in the second half of the
/// budget so ordinary prose is not sliced mid-word.
pub fn truncate_inline(text: String, max_chars: Int) -> String {
  case max_chars <= 0 {
    True -> ""
    False ->
      case string.length(text) <= max_chars {
        True -> text
        False -> {
          let budget = max_chars - 1
          let prefix = string.slice(text, 0, budget)
          let next = string.slice(text, budget, 1)
          let cut = case next == " " {
            True -> string.trim_end(prefix)
            False ->
              case last_space_prefix(prefix) {
                Some(word_prefix) ->
                  case string.length(word_prefix) * 2 >= budget {
                    True -> word_prefix
                    False -> string.trim_end(prefix)
                  }
                None -> string.trim_end(prefix)
              }
          }
          cut <> "…"
        }
      }
  }
}

fn last_space_prefix(text: String) -> Option(String) {
  case string.split(text, " ") {
    [] | [_] -> None
    parts -> {
      let without_last =
        parts
        |> list.reverse
        |> list.drop(1)
        |> list.reverse
        |> string.join(" ")
        |> string.trim_end
      case without_last {
        "" -> None
        _ -> Some(without_last)
      }
    }
  }
}

// ---------------------------------------------------------------------------
// The adapter executor
// ---------------------------------------------------------------------------

/// Send to a provider's named subject WITHOUT ever panicking the
/// caller. The pinned `process.send` on a NamedSubject is
/// `let assert Ok(pid) = named(name)` — it badargs on an unregistered
/// name, and a provider that died mid-call unregisters itself the
/// moment it exits. A liveness check before the send narrows the race
/// but cannot close it (check→send window), so the send itself runs
/// under Erlang's catch-all: `False` means "best not sent" — for the
/// dispatch that is an honest unavailability, for a `Cancelled`
/// notice exactly its documented best-effort contract.
fn try_send(subject: Subject(Msg), msg: Msg) -> Bool {
  case rescue.rescue(fn() { process.send(subject, msg) }) {
    Ok(_done) -> True
    Error(_crash) -> False
  }
}

/// The per-call executor, run inside the per-turn worker. Ordering is
/// the contract: liveness is resolved and the monitor armed BEFORE the
/// dispatch, so a provider already down fails without a send and one
/// that dies mid-call is answered by the monitor instead of a burned
/// deadline.
///
/// Exit paths: `GotReply` (demonitor; truncate centrally), `Cancel`
/// (demonitor; RE-SIGNAL the cancel subject — an interruptible
/// executor consumes the `Nil` to wake its select, and the loop's
/// LAST-call path relies on the re-signal reaching the next
/// `cancel_pending` check; then best-effort `Cancelled`), `Down`
/// (demonitor already fired), `Timeout` (demonitor; `Cancelled`;
/// honest timeout text). Every send is panic-guarded (`try_send`): a
/// provider that died with its DOWN still in flight must degrade to a
/// tool error, never crash the worker. A late reply after
/// timeout/cancel is inert: the reply subject is minted fresh per call,
/// so no later select can ever match it, and the per-turn worker dies
/// at turn end, dropping the queue. `demonitor_process` in the pinned
/// FFI flushes, so no stale `DOWN` can survive a settled call.
pub fn run(
  provider provider: Name(Msg),
  tool tool: String,
  timeout_ms timeout_ms: Int,
  max_output_chars max_output_chars: Int,
  cancel cancel: Subject(Nil),
  ctx ctx: CallContext,
  arguments arguments: String,
) -> Result(String, String) {
  case process.named(provider) {
    Error(Nil) -> Error("tool provider is unavailable")
    Ok(pid) -> {
      let reply = process.new_subject()
      let ref = reference.new()
      let mon = process.monitor(pid)
      let subject = process.named_subject(provider)
      case try_send(subject, Call(ref, tool, arguments, ctx, reply)) {
        // The provider died between the liveness check and the
        // dispatch (name unregistered): same honest answer as the
        // entry check, and the monitor is demonitored first so a
        // racing DOWN (noproc fires immediately on a dead pid) is
        // flushed instead of queueing as garbage in the worker.
        False -> {
          process.demonitor_process(mon)
          Error("tool provider is unavailable")
        }
        True ->
          select(subject, ref, mon, reply, cancel, timeout_ms, max_output_chars)
      }
    }
  }
}

/// The adapter executor against an EXPLICIT `(subject, pid)` pair —
/// the environments plan's node execution path (Phase 2b-2). Identical
/// contract to `run` — monitor armed before the dispatch, the cancel
/// re-signal, the per-call deadline, central truncation — but the
/// provider is addressed by the CAPTURED SUBJECT the thread actor's
/// execution map handed out, not a registered name: a node adapter is
/// per-thread-per-connection (two threads can host same-named nodes),
/// so a global name would collide — the map is the registry. A
/// captured-subject send is a plain message send to the owner's pid
/// (never a badarg), so liveness is the monitor's business alone: an
/// owner that died between the `is_alive` check and the dispatch
/// answers through the immediate `noproc` DOWN, not a burned deadline.
///
/// Byte-cap posture (cubic review): the post-receipt truncation here
/// is DISPLAY HYGIENE ONLY — an in-process reply is trusted code, the
/// same posture as compiled plugins (`truncate`'s rule). NODE bytes
/// are external provider content: the 2b-3 node adapter's TRANSPORT
/// READ must cap while accumulating (the plugin-api external-transport
/// rule), so no unbounded node result ever crosses into this seam.
pub fn run_remote(
  provider provider: Subject(Msg),
  owner owner: process.Pid,
  tool tool: String,
  timeout_ms timeout_ms: Int,
  max_output_chars max_output_chars: Int,
  cancel cancel: Subject(Nil),
  ctx ctx: CallContext,
  arguments arguments: String,
) -> Result(String, String) {
  case process.is_alive(owner) {
    False -> Error("tool provider is unavailable")
    True -> {
      let reply = process.new_subject()
      let ref = reference.new()
      let mon = process.monitor(owner)
      process.send(provider, Call(ref, tool, arguments, ctx, reply))
      select(provider, ref, mon, reply, cancel, timeout_ms, max_output_chars)
    }
  }
}

fn select(
  subject: Subject(Msg),
  ref: Reference,
  mon: process.Monitor,
  reply: Subject(ToolReply),
  cancel: Subject(Nil),
  timeout_ms: Int,
  max_output_chars: Int,
) -> Result(String, String) {
  let selector =
    process.new_selector()
    |> process.select_map(reply, GotReply)
    |> process.select_map(cancel, fn(_) { Cancel })
    |> process.select_specific_monitor(mon, Down)
  case process.selector_receive(selector, timeout_ms) {
    Ok(GotReply(ToolOk(content))) -> {
      process.demonitor_process(mon)
      Ok(truncate(content, max_output_chars))
    }
    Ok(GotReply(ToolErr(message))) -> {
      process.demonitor_process(mon)
      Error(truncate(message, max_output_chars))
    }
    Ok(Cancel) -> {
      process.demonitor_process(mon)
      // The re-signal is mandatory (the codemode rule): this select
      // consumed the turn's `Nil`, and the loop's LAST-call path
      // still needs to observe the Stop.
      process.send(cancel, Nil)
      // Best-effort by contract; the provider may already be gone.
      let _ = try_send(subject, Cancelled(ref))
      Error("cancelled")
    }
    Ok(Down(_)) -> Error("tool provider is unavailable")
    Error(Nil) -> {
      process.demonitor_process(mon)
      let _ = try_send(subject, Cancelled(ref))
      Error("timed out after " <> int.to_string(timeout_ms) <> " ms")
    }
  }
}

type SelectMsg {
  GotReply(ToolReply)
  Cancel
  Down(process.Down)
}

/// Central truncation for provider bytes — display hygiene, not the
/// memory bound: an in-process plugin is trusted code (the same trust
/// as compiled tools), and external transports (MCP, Phase 2) cap
/// while READING. Marker format matches codemode's omission note.
pub fn truncate(text: String, cap: Int) -> String {
  case string.length(text) > cap {
    True ->
      string.slice(text, 0, cap)
      <> "\n[... truncated at "
      <> int.to_string(cap)
      <> " chars ...]"
    False -> text
  }
}

// ---------------------------------------------------------------------------
// Boot-time ask
// ---------------------------------------------------------------------------

/// The bounded boot-time `ListTools`: the provider actor is the single
/// source of truth for its tool list (no module-vs-actor drift). The
/// caller (boot main, or a test) owns the reply subject, so the
/// receive is local and legal. A provider that will not answer within
/// `timeout_ms` fails — loudly at boot (a compiled plugin is part of
/// the release); nothing external can hang boot on this path.
pub fn list_tools(
  provider provider: Name(Msg),
  timeout_ms timeout_ms: Int,
) -> Result(List(ToolDef), String) {
  // Liveness FIRST, exactly like `run`; the send itself is
  // panic-guarded for the check→send window (an unregistered named
  // subject badargs at the send — a provider that just died must be
  // answered, not crashed on).
  case process.named(provider) {
    Error(Nil) -> Error("tool provider is unavailable")
    Ok(_pid) -> {
      let reply = process.new_subject()
      case try_send(process.named_subject(provider), ListTools(reply)) {
        False -> Error("tool provider is unavailable")
        True ->
          case process.receive(reply, timeout_ms) {
            Ok(Ok(defs)) -> Ok(defs)
            Ok(Error(reason)) -> Error(reason)
            Error(Nil) ->
              Error(
                "no ListTools reply within "
                <> int.to_string(timeout_ms)
                <> " ms",
              )
          }
      }
    }
  }
}
