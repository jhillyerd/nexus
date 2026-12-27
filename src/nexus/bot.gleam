//// Pure bot domain (docs/plans/completed/bots.md, Phase 1): the profile shape
//// other modules see, input validation, and the PATCH merge semantics.
//// A bot is a named, user-editable **creation-time template** — default
//// provider + model + system prompt that a new thread is created FROM.
//// Creating a thread copies the bot's values into the thread's
//// frozen-at-creation columns and keeps `bot_id` as a provenance
//// pointer; editing or deleting a bot never changes an existing thread.
////
//// Like `nexus/llm/provider` this module never touches the network or the
//// store. Unlike providers, bots carry no secret material — nothing to
//// mask — so the stored row and the public shape are ONE type
//// (`Bot`), shared verbatim by the store seam and the registry the
//// same way `thread.ThreadMeta` is (issue #75's one-type rule).
//// Everything bot-sourced is hostile text under the UI contract.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import nexus/config
import nexus/workspace/egress_proxy

/// Workspace lifecycle mode for threads created from a bot
/// (docs/plans/completed/workspace-sandbox.md, Phase 3).
/// - `WorkspaceThread`: each thread gets its own isolated workspace directory
///   (`threads/<thread_id>`) wiped on thread delete.
/// - `WorkspaceBot`: all threads of this bot share one persistent workspace
///   directory (`bots/<bot_id>`); each thread still gets its own isolated
///   ephemeral `/tmp` (`tmp/<thread_id>`).
pub type WorkspaceMode {
  WorkspaceThread
  WorkspaceBot
}

pub fn workspace_mode_to_string(mode: WorkspaceMode) -> String {
  case mode {
    WorkspaceThread -> "thread"
    WorkspaceBot -> "bot"
  }
}

pub fn workspace_mode_from_string(raw: String) -> Result(WorkspaceMode, Nil) {
  case string.trim(raw) |> string.lowercase {
    "thread" -> Ok(WorkspaceThread)
    "bot" -> Ok(WorkspaceBot)
    _ -> Error(Nil)
  }
}

/// Outbound network egress tier for local workspace `bash`
/// (docs/plans/completed/workspace-sandbox.md, Phase 3).
/// - `NetNone`: offline `bash` (`--unshare-net` / `--block-net`, default).
/// - `NetProxy`: SSRF-guarded HTTP/HTTPS egress proxy + optional
///   `workspace_domains` allowlist; direct TCP/UDP/ICMP blocked.
/// - `NetHost`: explicit opt-in unrestricted host networking (FS/PID/cgroup
///   isolation still enforced).
pub type WorkspaceNet {
  NetNone
  NetProxy
  NetHost
}

/// How a bot selects skills for new threads (`docs/plans/skills.md`, Phase 1):
/// - `SkillsSelected`: default; uses the bot's explicit `skill_ids` (empty =
///   no skills).
/// - `SkillsAll`: live template that snapshots all currently defined DB and
///   static skills at thread creation.
pub type SkillMode {
  SkillsSelected
  SkillsAll
}

pub fn skill_mode_to_string(mode: SkillMode) -> String {
  case mode {
    SkillsSelected -> "selected"
    SkillsAll -> "all"
  }
}

pub fn skill_mode_from_string(raw: String) -> Result(SkillMode, Nil) {
  case string.trim(raw) |> string.lowercase {
    "selected" -> Ok(SkillsSelected)
    "all" -> Ok(SkillsAll)
    _ -> Error(Nil)
  }
}

pub fn workspace_net_to_string(net: WorkspaceNet) -> String {
  case net {
    NetNone -> "none"
    NetProxy -> "proxy"
    NetHost -> "host"
  }
}

pub fn workspace_net_from_string(raw: String) -> Result(WorkspaceNet, Nil) {
  case string.trim(raw) |> string.lowercase {
    "none" -> Ok(NetNone)
    "proxy" -> Ok(NetProxy)
    "host" -> Ok(NetHost)
    _ -> Error(Nil)
  }
}

/// A bot profile — the stored row AND the public shape (no secrets, so
/// no masked twin; see the module docs). `system_prompt: None` is the
/// global default, resolved AT CREATION into the new thread's frozen
/// prompt (never at request time — the KV-cache contract's rule 2).
/// The store seam aliases this as `StoredBot` (one type, like
/// `thread.ThreadMeta`).
pub type Bot {
  Bot(
    id: String,
    /// Display + lookup key (unique across bots).
    name: String,
    /// Free-form one-liner shown in the settings list. Hostile text.
    description: String,
    /// The provider new threads pin (canonical registry id). Validated
    /// by the CALLER against the provider registry (no
    /// registry-to-registry edge); the FK is the backstop. A stale
    /// model alias is legitimate at rest — nothing re-validates it; a
    /// dead alias fails its thread's first turn at stream time.
    provider_id: String,
    /// The model alias new threads freeze.
    model: String,
    /// `None` = the global default prompt; `Some(prompt)` = used
    /// verbatim, never amended (the same default-versus-explicit rule
    /// as an explicit `NEXUS_SYSTEM_PROMPT`).
    system_prompt: Option(String),
    /// The toolset new threads snapshot (bots plan P2, the live template
    /// half): `None` = the CURRENT default set, resolved at thread
    /// creation so the bot stays a live template; `Some([])` =
    /// deliberately empty (a chat-only bot, unless MCP servers are enabled);
    /// `Some(names)` = an explicit list of compiled-in / plugin tools,
    /// validated at save time and re-resolved at thread create. Order
    /// here is the wire order of the resolved schemas.
    tools: Option(List(String)),
    /// Whole MCP server names enabled for this bot (`[]` = none). At thread
    /// creation every tool exposed by each enabled server is frozen into the
    /// thread's manifest in deterministic sorted order.
    mcp_servers: List(String),
    /// The inbound gate (bots plan P3a, issue #95): `False` blocks other
    /// bots from delivering messages into this bot's threads. Nothing
    /// ENFORCES it until P3c's delivery guard reads it — via a STORE
    /// read, never a bot-registry call (the §8 no-cross-registry-edges
    /// rule); the wire shape and Settings toggle already display and
    /// patch it. Create always opens the gate; PATCH moves it.
    allow_inbound: Bool,
    /// Optional context-window budget in tokens (`>= 4096`), copied onto
    /// new threads at creation (`thread.context_window`, with
    /// `NEXUS_DEFAULT_CONTEXT_WINDOW` fallback when `None`). Display/budget
    /// metadata only — never enters request bytes.
    context_window: Option(Int),
    /// Workspace directory sharing mode (`thread` or `bot`).
    workspace_mode: WorkspaceMode,
    /// Workspace outbound network tier (`none`, `proxy`, or `host`), frozen
    /// onto new threads at creation.
    workspace_net: WorkspaceNet,
    /// Optional domain allowlist for `workspace_net == NetProxy` (`[]` =
    /// public internet via SSRF-checked proxy), frozen onto new threads at
    /// creation.
    workspace_domains: List(String),
    /// Skill selection mode for new threads (`selected` or `all`).
    skill_mode: SkillMode,
    /// Canonical skill reference IDs (`sk<N>`, `builtin:<name>`, `disk:<name>`)
    /// assigned when `skill_mode == SkillsSelected`.
    skill_ids: List(String),
    /// Epoch seconds.
    created_at: Int,
    /// Epoch seconds; bumped on update.
    updated_at: Int,
  )
}

/// Minimum valid context window in tokens (re-exported from
/// `config.min_context_window`; matches the Postgres CHECK constraint).
pub const min_context_window = config.min_context_window

/// Maximum valid context window in tokens (re-exported from
/// `config.max_context_window`; matches PostgreSQL `int4` range).
pub const max_context_window = config.max_context_window

/// Create input: the add-form / POST body fields. A blank
/// `system_prompt` (after trimming) means the default — there is no
/// distinct "empty explicit prompt" bot.
pub type BotParams {
  BotParams(
    name: String,
    description: String,
    provider_id: String,
    model: String,
    system_prompt: Option(String),
    /// Same three-state semantics as `Bot.tools`; normalized by
    /// `normalize_tools` (trimmed, blank entries dropped, deduplicated).
    tools: Option(List(String)),
    /// Whole MCP server names enabled for this bot; normalized by
    /// `normalize_mcp_servers` (trimmed, deduplicated, sorted).
    mcp_servers: List(String),
    /// Optional context window in tokens (`>= 4096`).
    context_window: Option(Int),
    /// Workspace directory sharing mode (`thread` or `bot`).
    workspace_mode: WorkspaceMode,
    /// Workspace outbound network tier (`none`, `proxy`, or `host`).
    workspace_net: WorkspaceNet,
    /// Optional domain allowlist for `NetProxy` (validated & normalized).
    workspace_domains: List(String),
    /// Skill selection mode (`selected` or `all`).
    skill_mode: SkillMode,
    /// Canonical skill reference IDs (`sk<N>`, `builtin:<name>`, `disk:<name>`).
    skill_ids: List(String),
  )
}

/// PATCH input: present fields replace, absent fields keep. Two field
/// classes, deliberately: the identity fields (`name`, `model`,
/// `provider_id`) treat a BLANK present value as "keep" — they can
/// never be empty, so a prefilled form's untouched field just resubmits
/// the stored value — while the free-text fields (`description`,
/// `system_prompt`) treat a present value as a true replace (blank
/// CLEARS: back to "" and back to the default prompt respectively).
/// The HTTP/UI decoders keep absent and present-blank distinct so this
/// rule stays expressible.
pub type BotUpdate {
  BotUpdate(
    /// Blank or absent keeps the stored name.
    name: Option(String),
    /// Present replaces (blank clears); absent keeps.
    description: Option(String),
    /// `Some(id)` moves the bot to another provider (a friendly-400
    /// existence check against the provider registry lives with the
    /// CALLER; the FK is the backstop).
    provider_id: Option(String),
    /// Blank or absent keeps the stored model.
    model: Option(String),
    /// Present replaces (blank clears back to the default); absent
    /// keeps.
    system_prompt: Option(String),
    /// Three-state (present-null vs present-list vs absent must stay
    /// distinct, so the decoder nests): absent keeps the stored list;
    /// `Some(None)` clears back to the default; `Some(Some(names))`
    /// replaces with an explicit list (validated like a create).
    tools: Option(Option(List(String))),
    /// Present replaces the enabled MCP server list (`[]` = none); absent
    /// keeps the stored list.
    mcp_servers: Option(List(String)),
    /// Present flips the inbound gate (bots plan P3a); absent keeps.
    allow_inbound: Option(Bool),
    /// Three-state (same pattern as `tools`): `None` keeps the stored
    /// budget; `Some(None)` clears it to `None`; `Some(Some(n))` replaces
    /// with `n` (validated `>= min_context_window`).
    context_window: Option(Option(Int)),
    /// Present replaces the workspace sharing mode; absent keeps.
    workspace_mode: Option(WorkspaceMode),
    /// Present replaces the workspace network tier; absent keeps.
    workspace_net: Option(WorkspaceNet),
    /// Present replaces the proxy domain allowlist; absent keeps.
    workspace_domains: Option(List(String)),
    /// Present replaces the skill selection mode; absent keeps.
    skill_mode: Option(SkillMode),
    /// Present replaces the explicit skill reference list; absent keeps.
    skill_ids: Option(List(String)),
  )
}

/// Validation failures — closed, fixed strings, no operator input
/// echoed beyond what the HTTP layer chooses to include.
pub type BotError {
  InvalidName
  /// The name is the reserved roster-message author (`system`,
  /// environments plan Phase 1) — distinct from InvalidName so the
  /// operator sees the actual restriction, not "non-empty after
  /// trimming" for a perfectly trimmed name (cubic PR review).
  ReservedName
  /// A blank model alias (the create-time rule: a thread only ever
  /// exists with a non-empty pin).
  InvalidModel
  /// A submitted toolset whose entries are all blank (the structural
  /// half of tool validation — see `validate_tools`). Unknown NAMES are
  /// refused by the registry's catalog check, not here: this module has
  /// no catalog access (it stays pure domain).
  InvalidTools
  /// A submitted MCP server list whose entries are all blank.
  InvalidMcpServers
  /// A submitted context window outside `min_context_window..max_context_window`.
  InvalidContextWindow
  /// One or more submitted proxy domain allowlist entries were malformed.
  InvalidWorkspaceDomains(reason: String)
  /// A submitted skill_ids list was structurally malformed (all-blank).
  InvalidSkills
  /// A chat-only bot (`tools == Some([])`) attempted to enable skills.
  ChatOnlyWithSkills
}

/// Fixed human-readable error text.
pub fn describe(error: BotError) -> String {
  case error {
    // Human phrasing leads, the diagnostic stays (`F10`): "after
    // trimming" alone read as system-speak for what is usually just a
    // blank field.
    InvalidName -> "Bot name can't be blank (must be non-empty after trimming)"
    ReservedName ->
      "bot name 'system' is reserved (roster messages are authored by"
      <> " \"system\")"
    InvalidModel ->
      "Bot model can't be blank (must be non-empty after trimming)"
    InvalidTools ->
      "bot tools must contain at least one non-blank name when set"
    InvalidMcpServers ->
      "bot MCP servers must contain at least one non-blank name when set"
    InvalidContextWindow ->
      "context window must be between "
      <> int.to_string(min_context_window)
      <> " and "
      <> int.to_string(max_context_window)
      <> " tokens when set"
    InvalidWorkspaceDomains(reason) -> reason
    InvalidSkills ->
      "bot skills must contain at least one non-blank skill ID when set"
    ChatOnlyWithSkills -> "chat-only bots cannot enable skills"
  }
}

/// A display/lookup name: trimmed and non-empty, like providers.
pub fn validate_name(name: String) -> Result(String, BotError) {
  case string.trim(name) {
    "" -> Error(InvalidName)
    // `system` is reserved (environments plan Phase 1): roster
    // messages ride the display-only origin sidecar with author
    // `system`, and the UI branches on that exact string to render a
    // status line — a bot named `system` would have its messages
    // render as status lines on every path (live echo, mid-turn
    // join, replay).
    "system" -> Error(ReservedName)
    trimmed -> Ok(trimmed)
  }
}

/// The frozen pin a bot templates: trimmed and non-empty (an empty
/// model would only defer the refusal to thread create — refuse it at
/// save time, where the operator still has the form open).
pub fn validate_model(model: String) -> Result(String, BotError) {
  case string.trim(model) {
    "" -> Error(InvalidModel)
    trimmed -> Ok(trimmed)
  }
}

/// Normalize a submitted prompt: trimmed, blank collapses to `None`
/// (the default). The ONE rule for create and patch alike.
pub fn normalize_prompt(prompt: Option(String)) -> Option(String) {
  case prompt {
    Some(text) ->
      case string.trim(text) {
        "" -> None
        trimmed -> Some(trimmed)
      }
    None -> None
  }
}

/// Normalize a submitted toolset (bots plan P2): each entry trimmed,
/// blanks dropped, duplicates removed (first occurrence wins — a
/// toolset is a set, and duplicates would send one schema twice and
/// make the name tuple → envelope mapping order-dependent). `None`
/// passes through (the default). An input that held entries but
/// normalizes to nothing (`[""]`) is a structural refusal — the caller
/// meant an explicit list and wrote none; the DELIBERATE empty list is
/// written as `[]`, not `[""]`.
pub fn normalize_tools(
  tools: Option(List(String)),
) -> Result(Option(List(String)), BotError) {
  case tools {
    None -> Ok(None)
    Some(names) -> {
      let cleaned =
        names
        |> list.map(string.trim)
        |> list.filter(fn(name) { name != "" })
        |> list.unique
      case cleaned, names {
        [], [_, ..] -> Error(InvalidTools)
        _, _ -> Ok(Some(cleaned))
      }
    }
  }
}

/// Normalize a submitted MCP server list: each entry trimmed, blanks dropped,
/// deduplicated, and sorted for deterministic thread creation order. An input
/// that held entries but normalizes to nothing (`[""]`) is a structural
/// refusal; `[]` is valid (no MCP servers enabled).
pub fn normalize_mcp_servers(
  servers: List(String),
) -> Result(List(String), BotError) {
  let cleaned =
    servers
    |> list.map(string.trim)
    |> list.filter(fn(name) { name != "" })
    |> list.unique
    |> list.sort(string.compare)
  case cleaned, servers {
    [], [_, ..] -> Error(InvalidMcpServers)
    _, _ -> Ok(cleaned)
  }
}

/// Normalize a submitted skill reference list: each entry trimmed, blanks
/// dropped, deduplicated, and sorted. An input that held entries but
/// normalizes to nothing (`[""]`) is a structural refusal; `[]` is valid.
pub fn normalize_skill_ids(
  ids: List(String),
) -> Result(List(String), BotError) {
  let cleaned =
    ids
    |> list.map(string.trim)
    |> list.filter(fn(id) { id != "" })
    |> list.unique
    |> list.sort(string.compare)
  case cleaned, ids {
    [], [_, ..] -> Error(InvalidSkills)
    _, _ -> Ok(cleaned)
  }
}

/// Refuse enabling skills (`skill_mode == SkillsAll` or non-empty `skill_ids`)
/// on a chat-only bot (`tools == Some([])` and `mcp_servers == []`).
/// MCP-only bots (`tools == Some([])` with enabled `mcp_servers`) are NOT
/// chat-only and may enable skills.
pub fn validate_skills_for_tools(
  tools: Option(List(String)),
  mcp_servers: List(String),
  skill_mode: SkillMode,
  skill_ids: List(String),
) -> Result(Nil, BotError) {
  case tools, mcp_servers, skill_mode, skill_ids {
    Some([]), [], SkillsAll, _ -> Error(ChatOnlyWithSkills)
    Some([]), [], SkillsSelected, [_, ..] -> Error(ChatOnlyWithSkills)
    _, _, _, _ -> Ok(Nil)
  }
}

/// Validate an optional context window budget: `None` passes through;
/// `Some(n)` must lie in `min_context_window..max_context_window`.
pub fn validate_context_window(
  window: Option(Int),
) -> Result(Option(Int), BotError) {
  case window {
    None -> Ok(None)
    Some(n) if n >= min_context_window && n <= max_context_window -> Ok(Some(n))
    Some(_) -> Error(InvalidContextWindow)
  }
}

/// Validate, normalize, and deduplicate a workspace proxy domain allowlist.
pub fn validate_workspace_domains(
  domains: List(String),
) -> Result(List(String), BotError) {
  egress_proxy.validate_domains(domains)
  |> result.map_error(InvalidWorkspaceDomains)
}

/// Build a fresh row from validated params (id and stamps are the
/// registry's — it mints the id and owns the clock; the toolset is
/// normalized + catalog-checked before this runs).
pub fn to_row(
  params: BotParams,
  id: String,
  name: String,
  model: String,
  now: Int,
) -> Bot {
  Bot(
    id: id,
    name: name,
    description: string.trim(params.description),
    provider_id: params.provider_id,
    model: model,
    system_prompt: normalize_prompt(params.system_prompt),
    tools: params.tools,
    mcp_servers: params.mcp_servers,
    // The gate starts open (the column's DEFAULT true; there is no
    // create-time override — PATCH is the only way to close it).
    allow_inbound: True,
    context_window: params.context_window,
    workspace_mode: params.workspace_mode,
    workspace_net: params.workspace_net,
    workspace_domains: params.workspace_domains,
    skill_mode: params.skill_mode,
    skill_ids: params.skill_ids,
    created_at: now,
    updated_at: now,
  )
}

/// Rebuild create-time params from a stored row — the clone path's
/// copy (see `bot_registry.Clone`). Every template field rides; the
/// row's identity (id, stamps) and the inbound gate are the
/// registry's to mint, exactly like a fresh create, and `to_row`
/// re-normalizes what it returns. A clone of a bot whose toolset
/// names a since-removed tool therefore still fails the create-time
/// catalog check loudly — the copy is a template, not a bypass.
pub fn params_from_row(row: Bot) -> BotParams {
  BotParams(
    name: row.name,
    description: row.description,
    provider_id: row.provider_id,
    model: row.model,
    system_prompt: row.system_prompt,
    tools: row.tools,
    mcp_servers: row.mcp_servers,
    context_window: row.context_window,
    workspace_mode: row.workspace_mode,
    workspace_net: row.workspace_net,
    workspace_domains: row.workspace_domains,
    skill_mode: row.skill_mode,
    skill_ids: row.skill_ids,
  )
}

/// Merge a PATCH onto a row: absent fields keep the stored value, a
/// present `description`/`system_prompt` replaces (blank clears — see
/// `BotUpdate`'s two field classes), and `updated_at` moves to `now`.
/// The identity fields implement the blank-keep rule HERE, not just in
/// the decoders: a blank present value keeps the stored one, so this
/// function honours `BotUpdate`'s contract standalone (a prefilled
/// form's untouched field resubmits the stored value). The merged row
/// is a FULL row — the store's update is a plain replace (no gated
/// fields, unlike providers' key envelope).
pub fn apply_update(row: Bot, update: BotUpdate, now: Int) -> Bot {
  Bot(
    ..row,
    name: replace_identity(update.name, row.name),
    description: case update.description {
      Some(text) -> string.trim(text)
      None -> row.description
    },
    provider_id: replace_identity(update.provider_id, row.provider_id),
    model: replace_identity(update.model, row.model),
    system_prompt: case update.system_prompt {
      Some(text) -> normalize_prompt(Some(text))
      None -> row.system_prompt
    },
    tools: case update.tools {
      Some(tools) -> tools
      None -> row.tools
    },
    mcp_servers: case update.mcp_servers {
      Some(servers) -> servers
      None -> row.mcp_servers
    },
    allow_inbound: case update.allow_inbound {
      Some(allow) -> allow
      None -> row.allow_inbound
    },
    context_window: case update.context_window {
      Some(window) -> window
      None -> row.context_window
    },
    workspace_mode: case update.workspace_mode {
      Some(mode) -> mode
      None -> row.workspace_mode
    },
    workspace_net: case update.workspace_net {
      Some(net) -> net
      None -> row.workspace_net
    },
    workspace_domains: case update.workspace_domains {
      Some(domains) -> domains
      None -> row.workspace_domains
    },
    skill_mode: case update.skill_mode {
      Some(mode) -> mode
      None -> row.skill_mode
    },
    skill_ids: case update.skill_ids {
      Some(ids) -> ids
      None -> row.skill_ids
    },
    updated_at: now,
  )
}

/// The identity fields' blank-keep rule, in one place: a present value
/// replaces (trimmed), a blank or absent one keeps the stored value.
fn replace_identity(update: Option(String), stored: String) -> String {
  case update {
    None -> stored
    Some(text) ->
      case string.trim(text) {
        "" -> stored
        trimmed -> trimmed
      }
  }
}

/// True when a PATCH would change nothing (the HTTP layer's "empty
/// patch" 400; the registry never sees all-absent patches).
pub fn empty_update(update: BotUpdate) -> Bool {
  option.is_none(update.name)
  && option.is_none(update.description)
  && option.is_none(update.provider_id)
  && option.is_none(update.model)
  && option.is_none(update.system_prompt)
  && option.is_none(update.tools)
  && option.is_none(update.mcp_servers)
  && option.is_none(update.allow_inbound)
  && option.is_none(update.context_window)
  && option.is_none(update.workspace_mode)
  && option.is_none(update.workspace_net)
  && option.is_none(update.workspace_domains)
  && option.is_none(update.skill_mode)
  && option.is_none(update.skill_ids)
}
