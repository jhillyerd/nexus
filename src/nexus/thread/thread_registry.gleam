//// M2 thread registry: a supervised actor that owns the user-visible
//// thread IDs, the model aliases pinned per thread, the thread subjects
//// and their monitors, and the child-start specification handed to the
//// factory supervisor.
////
//// Multi-provider P3: creation and lazy hydration resolve each thread's
//// provider id into a FROZEN `openai.Endpoint` through an injected
//// resolver (boot maps `nexus/llm/provider_registry`; tests inject a pure
//// fn) — a thread only ever exists with its (provider, model) pin in
//// place, and the endpoint rides the spec for the actor's whole life.
////
//// Supervision model (M2 §4.1): thread children run under the named
//// factory supervisor with a **temporary** restart strategy, so the factory
//// never silently replaces a PID behind our back. The registry owns the
//// monitors and asks the factory to start the *same* specification again
//// when a thread actor exits — the replacement reuses the registered name
//// and keeps the user-visible ID.
////
//// Dependency direction is strictly registry → thread: the registry calls
//// `thread.describe`, and no thread code path ever calls back into the
//// registry (that would deadlock). Phase 2 persistence keeps this: the
//// thread actor only sees an injected `commit_hook` closure (the store's
//// write-behind lane), exactly like the injected turn runner.
////
//// Phase 2 (durable persistence): the registry hydrates the **dormant**
//// set (stored-but-not-live threads) from the store seam at boot and
//// mints ids past every stored id. Never-used threads (system prompt
//// only, untitled, unpinned) past a grace window do not survive a boot:
//// one bulk delete (the seam's `prune_never_used`) runs before
//// hydration, so abandoned empties cannot accumulate in the sidebar —
//// threads exist because someone put a message in them. The
//// first `Get` of a dormant id lazily
//// starts a hydrated actor — the transcript is rebuilt through
//// `nexus/thread/transcript.new(model, system_prompt)` + the existing `append_*`
//// functions only, so the request prefix is byte-identical across the
//// restart (KV-cache contract). Turn commits persist write-behind through
//// the hook; metadata mutations write through synchronously. A dead
//// actor's replacement rehydrates from the store instead of starting
//// empty (Phase 1 semantics survive only for threads whose row insert
//// failed at create).

import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order.{type Order, Eq, Gt, Lt}
import gleam/otp/actor
import gleam/otp/factory_supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string
import glopenai/chat
import nexus/bot
import nexus/bot_registry
import nexus/config.{type Config}
import nexus/llm/openai
import nexus/project
import nexus/project_registry
import nexus/skill
import nexus/store.{type Store, type StoredSummary}
import nexus/support/log
import nexus/support/rescue
import nexus/support/timing
import nexus/thread
import nexus/thread/delivery
import nexus/thread/transcript.{type Transcript}
import nexus/thread/utility
import nexus/tools
import nexus/tools/plugin
import nexus/tools/tool_provider
import nexus/tools/web_fetch_cache
import nexus/workspace
import nexus/workspace/gc as workspace_gc
import nexus/workspace/skill_stage

/// The factory's child-start argument: everything needed to (re)start one
/// thread actor identically.
pub type ChildArgument {
  ChildArgument(spec: thread.ThreadSpec, name: process.Name(thread.Msg))
}

/// The creation request (bots prep, #73): everything a new thread freezes
/// at birth. `system_prompt: None` means the global default, resolved HERE
/// at creation — the one NULL/default resolution point, and the value the
/// same insert persists, so hydration rebuilds a byte-identical prefix.
///
/// `bot_id` is REQUIRED: every thread is created from a bot (the bots
/// plan, amended — the provider+model create shape is gone). The bot
/// supplies the frozen provider/model/prompt/toolset template, and the id
/// rides along as provenance; the bot-default toolset transform keys off
/// it. Channels pass the TARGET bot's id; ordinary creates pass the
/// creating bot's. A blank id refuses (`BotRequired`) — the registry's
/// backstop behind the surfaces' own refusals. Display-only after that —
/// the frozen columns are the thread's truth; the bot row is never read
/// back, and deleting the bot NULLs the stored column (SET NULL).
pub type NewThread {
  NewThread(
    provider_id: String,
    model: String,
    system_prompt: Option(String),
    bot_id: String,
    /// The toolset the new thread snapshots (bots plan P2): `None` = the
    /// default set PLUS `bot_message` and `list_bots` — every thread is
    /// bot-sourced now, so every default-toolset thread carries the
    /// delivery tool and its roster plus the discovery half; `Some(names)`
    /// = an explicit list, resolved against the config-independent catalog
    /// ∪ mounted MCP servers (unknown name or unmounted server →
    /// `UnknownToolset` — a stale bot is refused, never silently narrowed).
    /// The FREEZE step (plugin-api plan Phase 2) turns these names into the
    /// manifest entries — plain names pass through; foreign names ask
    /// their server LIVE and persist the frozen (description, schema)
    /// into `thread_toolset`.
    toolset: Option(List(String)),
    /// Whole MCP server names enabled for the creating bot (`[]` = none).
    /// At creation every tool exposed by each enabled server is frozen into
    /// `thread_toolset` in deterministic sorted order.
    mcp_servers: List(String),
    /// The parent link (bot-channels plan, #123): `Some` ONLY on bot
    /// channels — the DM thread a `bot_message` delivery hangs off the
    /// originating thread. `None` ("" never appears here) on every
    /// ordinary create.
    parent_thread_id: Option(String),
    /// Optional project membership frozen at creation (`docs/plans/projects.md`,
    /// Phase 2): binds the thread's local `"workspace"` to `projects/<slug>`
    /// (overriding `workspace_mode`) and propagates to spawned DM channels.
    project_slug: Option(String),
    /// Optional pre-formatted project brief section (`project.format_brief`)
    /// appended to the resolved system prompt at creation. Frozen onto the
    /// thread's `system_prompt` column; editing the project brief later never
    /// mutates existing threads (KV-cache contract).
    project_brief: Option(String),
    /// Provenance pointer to the schedule that created this thread
    /// (`docs/plans/scheduled-tasks.md`). `None` on human/DM threads.
    schedule_id: Option(String),
    /// The starting title: "" opens the auto path (a plain thread's
    /// first message titles it); a channel is named DIRECTLY — the
    /// target bot's name, set at insert (bot-channels plan: a channel's
    /// purpose is known at creation, so no title economy runs on it —
    /// the registry's guarded AutoTitle also refuses a non-empty title,
    /// which is the heuristic skip).
    title: String,
    /// Optional context-window budget copied from the creating bot (`None`
    /// falls back to `NEXUS_DEFAULT_CONTEXT_WINDOW` at freeze time).
    context_window: Option(Int),
    /// Workspace directory sharing mode copied from the creating bot
    /// (workspace-sandbox plan Phase 3).
    workspace_mode: bot.WorkspaceMode,
    /// Workspace outbound network tier snapshot stored at creation (used as
    /// fallback if the bot is deleted; live turns resolve current bot config).
    workspace_net: bot.WorkspaceNet,
    /// Workspace proxy domain allowlist snapshot stored at creation (used as
    /// fallback if the bot is deleted; live turns resolve current bot config).
    workspace_domains: List(String),
    /// Skill selection mode copied from the creating bot (`selected` or `all`).
    skill_mode: bot.SkillMode,
    /// Canonical skill reference IDs copied from the creating bot.
    skill_ids: List(String),
  )
}

/// Reply payload for `Create`: a failure the HTTP layer maps onto a
/// status code. Success carries the fresh `ThreadSummary` directly, so
/// neither surface (HTTP, UI) ever hand-builds one (#73).
pub type CreateError {
  /// The create named no bot (blank id): every thread is born from one.
  /// The surfaces refuse earlier — this is the registry's own backstop.
  /// A 400-class client error.
  BotRequired
  EmptyModel
  /// The pinned provider could not be resolved into a streaming
  /// endpoint (unknown / disabled / key unavailable). Carries the typed
  /// reason so callers can answer 400 vs 502 without string matching.
  ProviderFailed(ProviderError)
  /// The requested toolset named a tool outside the compiled-in catalog
  /// (bots plan P2 — a bot can go stale past an upgrade). A 400-class
  /// client error: the create is refused, never silently narrowed.
  UnknownToolset(reason: String)
  /// A CHANNEL create whose thread-row insert failed (CodeRabbit PR
  /// review on #137): refused outright — without the persisted parent
  /// link the channel is unreachable by re-derivation, and starting it
  /// anyway would strand the delivery on an unpersisted phantom thread
  /// behind a Delivered reply. Ordinary (parent-less) creates keep the
  /// Phase 1 unpersisted fallback, so this arm is reachable only from
  /// the delivery path. A store-side failure: 502-class.
  ChannelPersistFailed
  StartFailed(reason: String)
}

/// The tail of `start_new_thread` resolved: the channel-persistence
/// refusal kept apart from the factory's start result, so each failure
/// arm keeps its own vocabulary (and the factory's diagnostic reason).
type Starting {
  ChannelStarted(actor.Started(process.Subject(thread.Msg)))
  ChannelRefused
  ChannelStartRefused(reason: String)
}

/// Why a provider id could not be turned into a frozen endpoint. The
/// registry's own vocabulary, decoupled from `nexus/llm/provider_registry`
/// (the resolver is an injected fn; boot maps the registry's errors onto
/// these, tests build them directly).
pub type ProviderError {
  ProviderUnknown
  ProviderDisabled
  /// The stored envelope failed authentication (a rotated-away master
  /// key or a tampered row): the thread cannot stream until an operator
  /// intervenes. Surfaced as a server-side failure, not a client error.
  ProviderKeyUnavailable
}

/// The provider seam: `provider_id` → the endpoint a thread freezes for
/// its lifetime. Production resolves through `nexus/llm/provider_registry`;
/// tests inject a pure fn.
pub type ResolveProvider =
  fn(String) -> Result(openai.Endpoint, ProviderError)

/// Reply payload for `UpgradeAutoTitle`: what the guard decided. Carries
/// the fresh display metadata on success so the thread actor can broadcast
/// `MetaUpdated` truthfully without a second round-trip.
pub type UpgradeOutcome {
  /// Applied: the thread's fresh title + merged display tags.
  UpgradeApplied(title: String, tags: List(String))
  /// Refused: `title_source` OR `tags_source` is manual (a rename or a
  /// manual tag edit each win forever), the id is unknown, or the title
  /// was empty.
  UpgradeRefused
}

/// Outcome of `join_thread`: either the subscriber joined a live thread actor,
/// the thread failed to start (e.g. an unknown tool name or disabled provider)
/// and its persisted history was replayed read-only onto the subscriber, or
/// the thread id does not exist.
pub type JoinResult {
  Joined
  ReadOnly(reason: String)
  NotFound
}

pub type Msg {
  /// Start a new thread from `NewThread` (provider pin + model + optional
  /// explicit system prompt + optional explicit toolset) — the toolset
  /// resolves through the per-toolset bundle cache (the default set
  /// shares the boot-built bundle; bots plan P2). Replies with the fresh
  /// `ThreadSummary`.
  Create(
    requested: NewThread,
    reply: Subject(Result(thread.ThreadSummary, CreateError)),
  )
  /// Test seam: start a thread with an injected toolset bundle — its own
  /// specs and turn + utility runners, carried verbatim into the thread
  /// spec (no cache consult: an injected bundle means "use THIS one").
  CreateWithToolset(
    requested: NewThread,
    toolset: thread.Toolset,
    reply: Subject(Result(thread.ThreadSummary, CreateError)),
  )
  /// Resolve a thread subject — live, or a stored-but-not-live id
  /// (Phase 2: which lazily starts a hydrated actor). `Error(Nil)` for
  /// unknown ids or for threads whose restart failed.
  Get(id: String, reply: Subject(Result(Subject(thread.Msg), Nil)))
  /// Join a thread as an event subscriber. When a dormant thread fails
  /// `lazy_start`, replays persisted history read-only onto `sub` when
  /// readable and replies `ReadOnly(reason)` so the UI can display the
  /// conversation and failure reason instead of a blank pane.
  Join(
    id: String,
    sub: Subject(thread.ThreadEvent),
    visit: Int,
    reply: Subject(JoinResult),
  )
  /// Detach an event subscriber from an already-live thread actor without
  /// triggering `lazy_start` on dormant threads.
  Leave(id: String, sub: Subject(thread.ThreadEvent))
  /// Does the thread's frozen toolset include environment tools?
  /// (environments plan Phase 2b-3): the node route's join-authorization
  /// check — an environment-role join is refused on threads with no
  /// env tools, the `UnknownToolset` loud-refusal philosophy.
  EnvCapable(id: String, reply: Subject(Bool))
  /// All threads (live + dormant), pinned first then most-recently-active
  /// first. Archiving does not hide a thread from the list — callers
  /// (HTTP, UI) filter by the `archived` flag.
  List(reply: Subject(List(thread.ThreadSummary)))
  /// Manual rename: always wins and marks the title `ManualTitle` so no
  /// later auto-generation can clobber it.
  SetTitle(id: String, title: String, reply: Subject(Bool))
  /// Auto-title from the first user message (HTTP send boundary). Applies
  /// only while the title is still the untouched auto default, so a manual
  /// rename is never overwritten. Keeps `title_source` auto.
  AutoTitle(id: String, title: String, reply: Subject(Bool))
  /// Model-generated metadata upgrade (utility-titles plan §4.3 +
  /// utility-tags plan §3.5): replaces the heuristic placeholder title
  /// AND merges the model's tags into the display set while
  /// `title_source = 'auto'` AND `tags_source = 'auto'` — a manual rename
  /// or a manual tag edit each close their side forever, refusing the
  /// whole ask. The reply says what happened (and carries the fresh
  /// metadata); the store write-through carries the same guard, so the
  /// twin invariant of the `AutoTitle` pair holds on both provenance
  /// columns.
  UpgradeAutoTitle(
    id: String,
    title: String,
    tags: List(String),
    reply: Subject(UpgradeOutcome),
  )
  /// The reuse-vocabulary ask (utility-tags plan §3.3): the top tags
  /// across every thread the registry knows (active + dormant),
  /// normalized before counting, frequency-floored, count-ordered with
  /// alphabetical tie-break. Asked by the utility WORKER through the
  /// real runner's corpus closure — never by the registry's own process.
  TagCorpus(reply: Subject(List(String)))
  SetPinned(id: String, pinned: Bool, reply: Subject(Bool))
  SetTags(id: String, tags: List(String), reply: Subject(Bool))
  SetArchived(id: String, archived: Bool, reply: Subject(Bool))
  /// Hard removal: stop the child actor (factory children are Temporary,
  /// and the registry owns the monitors), delete the stored rows, then
  /// drop the record. `False` for unknown IDs.
  Delete(id: String, reply: Subject(Bool))
  /// A bot was deleted (bots plan P1): scrub that id from every summary
  /// half's provenance pointer. The caller orchestrates — registries
  /// never call each other. No store write (the FK's SET NULL already
  /// fixed every row inside the delete itself).
  BotDeleted(id: String, reply: Subject(Nil))
  /// A schedule was deleted (`docs/plans/scheduled-tasks.md`): scrub its
  /// provenance pointer from live records (`meta.schedule_id` + `spec.schedule_id`)
  /// and dormant summaries, mirroring `thread.schedule_id ON DELETE SET NULL`.
  ScheduleDeleted(id: String, reply: Subject(Nil))
  /// A project was soft-deleted (`docs/plans/projects.md`, Phase 2):
  /// sync live + dormant `ThreadMeta` (`archived = True`, `pinned = False`,
  /// `read_only = True`), detach `workspaces`, notify live actors with
  /// `SetArchived(True)`, and cancel/collect any in-flight turn worker PIDs
  /// so `project_registry` can await their exit before removing
  /// `projects/<slug>` from disk.
  ProjectDeleted(
    slug: String,
    archived_thread_ids: List(String),
    reply: Subject(Result(List(Pid), Nil)),
  )
  /// Bot-to-bot delivery (bots P3c, #97): route + guard + send one
  /// message from a bot's turn into another thread as a user turn.
  /// Asked ONLY from the unlinked turn worker (the `bot_message` tool's
  /// `Delivery.deliver` closure) — never from a thread actor, so the §8
  /// rule-1 exception class holds. The reply vocabulary is the tool's
  /// receipt: `Delivered(thread_id) | Busy | Refused(reason)`.
  Deliver(request: delivery.Request, reply: Subject(delivery.Reply))
  /// Resolve a thread's non-workspace environment target to its
  /// execution plane (environments plan Phase 2b-2): the per-turn
  /// worker's ROUTING ask, forwarded to the live thread actor (manual
  /// send + bounded receive on a registry-owned reply subject — the
  /// same non-fatal pattern as the `Deliver` forward). `Error` carries
  /// the thread actor's honest fail-fast wording verbatim (not
  /// attached / attached but not routable), or the ask's own
  /// unavailability/timeout text.
  RouteEnv(
    thread_id: String,
    target: String,
    reply: Subject(Result(thread.EnvExec, String)),
  )
  /// Monitor plumbing (internal): a monitored thread actor exited.
  Down(pid: Pid, monitor: Monitor)
  /// The thread info pane's channel list (bot-channels plan, #123):
  /// every child channel hanging off `parent_id`, answered FROM STATE —
  /// live records carry running + last-active from `describe`, dormant
  /// summaries report idle — with bot names resolved through the
  /// `bots_name` handle (the same bounded ask `sender_name_ask` uses; no
  /// new cross-registry edge, §8 holds). The store is never consulted at
  /// ask time: the boot load already has every summary.
  Channels(parent_id: String, reply: Subject(List(ChannelInfo)))
  /// The pane's reverse lookup (bot-channels plan Phase 2): is `id` a
  /// CHANNEL, and of which parent? `Ok` carries the context the UI needs
  /// to render a selected channel — the parent id (breadcrumb + sidebar
  /// highlight), the bot pointer, the frozen creation title, and the
  /// archived flag (the header's archive chip). `Error(Nil)` when the id
  /// is unknown or names an ordinary thread. Answered FROM STATE (§8):
  /// live record metas + dormant summaries — the boot load already has
  /// every row, so the store is never consulted at ask time.
  ChannelOf(id: String, reply: Subject(Result(ChannelContext, Nil)))
  /// The per-thread HTTP routes' resolution (bot-channels plan Phase 2
  /// finding): the sidebar projection hides channels, so `List` cannot
  /// address one — but the routes still must (Get/state/delete/send keep
  /// answering for channels; the debug dump is never a UI data source).
  /// `Error(Nil)` when the id is unknown. Answered FROM STATE (§8): a
  /// live record summarises through its actor (the List arm's describe
  /// discipline), a dormant summary reads its store snapshot; an actor
  /// killed a moment ago answers from its meta rather than blocking.
  /// No lazy start — `Get` owns that, and the routes ask it first.
  SummaryOf(id: String, reply: Subject(Result(thread.ThreadSummary, Nil)))
  /// Admin plugin toggle (docs/plans/completed/plugin-config.md, Phase 2): update the
  /// live enabled `ProviderTable`, drop affected cached bundles, and refresh
  /// running thread actors whose manifest mentions compiled-in plugin tools
  /// (applied between turns without disturbing in-flight workers).
  PluginsChanged(providers: tools.ProviderTable)
  McpChanged(foreign: Dict(String, tools.ForeignServer))
  /// Selector plumbing for non-process monitors; always ignored.
  MonitorNoise
}

/// One channel row of the `Channels` ask (bot-channels plan, #123).
/// Display-only — rides no transcript and no request. `bot_name` is the
/// resolved display name (None = the bot was deleted since creation; the
/// pane falls back to `title` — the target bot's name frozen at creation,
/// which channels keep forever: the utility-title arm never runs on
/// them). `archived` drives the pane's dimmed rendering (archived
/// channels stay navigable, never hidden).
pub type ChannelInfo {
  ChannelInfo(
    thread_id: String,
    bot_id: Option(String),
    bot_name: Option(String),
    title: String,
    running: Bool,
    archived: Bool,
    last_active_s: Int,
  )
}

/// The pane's reverse-lookup answer (bot-channels plan Phase 2): what
/// the UI needs about the SELECTED thread when that thread is a channel.
/// Display-only. `title` is the frozen creation title (the target bot's
/// name at `create_dm` time) — the header's label fallback when the bot
/// row is gone (`bot_id` is then None: rehydrate NULLs the pointer).
pub type ChannelContext {
  ChannelContext(
    parent_id: String,
    bot_id: Option(String),
    title: String,
    archived: Bool,
  )
}

type Record {
  Record(
    id: String,
    /// The frozen provider pin (multi-provider plan §8): carried so
    /// summaries can report it without reaching into the spec's endpoint.
    provider_id: String,
    model: String,
    subject: Subject(thread.Msg),
    pid: Pid,
    monitor: Monitor,
    /// Retained so a dead actor can be restarted identically.
    spec: thread.ThreadSpec,
    name: process.Name(thread.Msg),
    /// Set when a restart failed: the thread stays listed but reports as
    /// unavailable, rather than the registry looping on start attempts.
    start_error: Option(String),
    // ---- Organizational metadata (beside the transcript, never in it) ----
    /// Shared verbatim with the dormant store summaries
    /// (`thread.ThreadMeta`, issue #75): one type, so a new metadata
    /// column is one field in one place and every meta mutation below
    /// has a single guard instead of twin Record/StoredSummary closures.
    meta: thread.ThreadMeta,
    /// Phase 2: the thread row was persisted. Unpersisted threads (the
    /// insert failed at create) keep Phase 1 restart semantics — empty
    /// transcript, no rehydration attempts.
    persisted: Bool,
    /// The thread's full persisted/requested toolset manifest (unfiltered),
    /// retained so live plugin toggles can re-filter and rebuild this
    /// thread's bundle (re-enabling a plugin restores its tools).
    entries: List(tools.ToolsetEntry),
    /// Frozen workspace metadata retained so live plugin refreshes preserve
    /// the thread's env wrapper identically.
    workspace_root: Option(String),
    workspaces: Option(store.ThreadWorkspaces),
    workspace_net: bot.WorkspaceNet,
    workspace_domains: List(String),
    /// Frozen per-thread skill bindings (`thread_skill`), retained so live
    /// plugin/MCP refreshes preserve the `skills_toolset` wrapper and
    /// summaries expose the frozen skill names.
    skills: List(skill.ThreadSkill),
  )
}

type State {
  State(
    cfg: Config,
    /// The boot-built provider table (plugin-api plan Phase 1):
    /// qualified plugin tool names → specs, merged into every EXPLICIT
    /// toolset resolution — the same resolution path as compiled
    /// names, so bot templates can pin plugin tools and stale names
    /// refuse loudly. The default set never consults it (a provider's
    /// availability is not default membership).
    providers: tools.ProviderTable,
    /// The mounted MCP servers (plugin-api plan Phase 2): server name
    /// → its adapter actor's minted name + resolved deadline. NOT the
    /// provider table — MCP tools never resolve from a boot snapshot;
    /// their specs build from the FROZEN manifest schema (`by_entries_with`
    /// → `foreign_spec`), and a create-time freeze asks the server
    /// LIVE through the mount here. A server that degraded at boot is
    /// absent: creates naming its tools are the honest 400.
    foreign: Dict(String, tools.ForeignServer),
    /// Optional in-memory `web_fetch` document cache seam wired at boot
    /// (isolated OneForOne actor; `None` when disabled or in tests).
    web_fetch_cache: Option(web_fetch_cache.Seam),
    /// Boot-loaded read-only static `SkillSource`s (e.g. `builtin:nexus` from
    /// `priv/docs/`), used for thread creation resolution and `SkillLoader`.
    static_sources: List(skill.SkillSource),
    /// The default toolset's resolved names — the key under which the
    /// boot-built bundle is cached below (as plain entries), and what
    /// plain creates resolve through the cache (the default snapshot
    /// IS the boot bundle).
    default_names: List(String),
    /// Per-toolset runner bundles, cached by the ENTRY tuple (bots
    /// plan P2 prep, #76; plugin-api Phase 2 widens the key from the
    /// plain name tuple — two threads naming the same MCP tool at
    /// different times froze different schemas, and only a
    /// byte-identical entry list may share a bundle). Seeded at boot
    /// with the default bundle; every distinct entry list builds its
    /// bundle exactly once, so threads of one toolset keep
    /// byte-identical `tools` / `tool_choice` envelopes and each
    /// bundle's utility side-call rides its own turn envelope by
    /// construction.
    toolsets: Dict(List(tools.ToolsetEntry), thread.Toolset),
    /// This actor's own subject: the utility apply closures ask the
    /// UpgradeAutoTitle guard through it from the (unlinked) utility
    /// worker process.
    self: Subject(Msg),
    /// The provider seam: resolves the endpoint frozen into each thread
    /// spec at create and lazy-hydration time.
    resolve_provider: ResolveProvider,
    factory: Factory,
    threads: Dict(String, Record),
    /// Phase 2: stored-but-not-live threads (boot hydration). The first
    /// Get of such an id lazily starts a hydrated actor and promotes the
    /// entry to `threads`.
    dormant: Dict(String, StoredSummary),
    /// ID minting only — list order is computed at list time (pinned
    /// first, then last activity, newest ties first). Boot-seeded past
    /// every stored id so a fresh create can never collide.
    counter: Int,
    /// The swappable persistence seam (mockable for offline tests).
    store: Store,
    /// The bot registry's NAME (bots P3c): not an edge between the
    /// registries — no message ever flows registry→registry. It exists so
    /// the per-thread runner wrapper can build the `bot_message` tool's
    /// `sender_name` closure, which resolves this name to a subject AT
    /// ASK TIME inside the unlinked turn worker (the `tag_corpus_for`
    /// pattern). The registry itself never calls it.
    bots_name: process.Name(bot_registry.Msg),
    /// Optional project registry NAME (`docs/plans/projects.md`, Phase 2):
    /// resolved via `try_send_named` when `create_dm` inherits a parent
    /// thread's project brief (and in Phase 3 for plugin `CallContext`).
    projects_name: Option(process.Name(project_registry.Msg)),
    /// The in-memory per (SENDER THREAD, target bot) channel map (bots
    /// P3c, re-keyed by the bot-channels plan #123): bot-name-addressed
    /// deliveries find-or-create their DM channel through it — one
    /// channel per (parent thread, target bot), so parallel parents
    /// never share a transcript or serialize on one busy target.
    /// Deliberately volatile — a restart loses the map and re-derivation
    /// (`find_channel`) re-finds the stored channel instead of
    /// duplicating it; receipts and `From` prefixes carry thread ids
    /// precisely so models can bypass the map by addressing the id.
    dm: Dict(#(String, String), String),
  )
}

/// How `Join` should replay history when `resolve_for_get` returns `Failed`.
type ReadOnlyReplay {
  /// History itself could not be read; skip replay and reply immediately.
  NoReplay
  /// Load and replay persisted history from the store on a one-shot process.
  LoadFromStore
  /// Reuse the transcript already rebuilt before actor startup failed.
  Rebuilt(transcript: Transcript, last_context_tokens: Option(Int))
}

/// The outcome of resolving a Get/Join: either a live subject, a state
/// transition the caller must install (lazy start / retry), a start failure
/// with a human-readable reason (so `Join` can fall back to read-only replay),
/// or truly missing.
type Resolved {
  Subject(subject: Subject(thread.Msg))
  Missing
  Failed(reason: String, context_window: Option(Int), replay: ReadOnlyReplay)
  Started(next: State)
}

pub type Factory =
  factory_supervisor.Supervisor(ChildArgument, Subject(thread.Msg))

/// The named factory supervisor's child template: start one thread actor
/// under its own registered name.
pub fn thread_child(
  argument: ChildArgument,
) -> actor.StartResult(Subject(thread.Msg)) {
  thread.supervised(argument.spec, argument.name)
}

/// Builder for the boot-time factory supervisor: thread actors are started
/// dynamically as temporary children, so only the registry replaces them.
pub fn factory_builder(
  name: process.Name(
    factory_supervisor.Message(ChildArgument, Subject(thread.Msg)),
  ),
) -> factory_supervisor.Builder(ChildArgument, Subject(thread.Msg)) {
  factory_builder_with_child(name, thread_child)
}

/// Test seam: build the factory with a custom child starter so a startup
/// failure can be produced without touching the real thread constructor.
pub fn factory_builder_with_child(
  name: process.Name(
    factory_supervisor.Message(ChildArgument, Subject(thread.Msg)),
  ),
  child: fn(ChildArgument) -> actor.StartResult(Subject(thread.Msg)),
) -> factory_supervisor.Builder(ChildArgument, Subject(thread.Msg)) {
  factory_supervisor.worker_child(child)
  |> factory_supervisor.restart_strategy(supervision.Temporary)
  // The registry — not the factory — drives replacements, so give it room:
  // a burst of thread churn must not take the factory itself down.
  |> factory_supervisor.restart_tolerance(intensity: 20, period: 60)
  |> factory_supervisor.named(name)
}

/// Start the registry actor (boot and tests). The name is registered so
/// HTTP handlers can resolve it at request time, even after a restart.
///
/// Phase 2: takes the persistence seam and hydrates the dormant set from
/// it at start — if the store is unreachable, starting FAILS (persistence
/// is mandatory; there is no silent ephemeral mode).
pub fn start(
  cfg: Config,
  factory: Factory,
  name: process.Name(Msg),
  persistence: Store,
  resolve_provider: ResolveProvider,
  bots_name: process.Name(bot_registry.Msg),
  projects_name: Option(process.Name(project_registry.Msg)),
  providers: tools.ProviderTable,
  foreign: Dict(String, tools.ForeignServer),
  web_fetch_cache: Option(web_fetch_cache.Seam),
) -> actor.StartResult(Subject(Msg)) {
  start_with_skills(
    cfg,
    factory,
    name,
    persistence,
    resolve_provider,
    bots_name,
    projects_name,
    providers,
    foreign,
    web_fetch_cache,
    [],
  )
}

/// Like `start`, also wiring boot-loaded read-only static `SkillSource`s
/// (such as `skill_builtin.builtin_source()` for `priv/docs/`).
pub fn start_with_skills(
  cfg: Config,
  factory: Factory,
  name: process.Name(Msg),
  persistence: Store,
  resolve_provider: ResolveProvider,
  bots_name: process.Name(bot_registry.Msg),
  projects_name: Option(process.Name(project_registry.Msg)),
  providers: tools.ProviderTable,
  foreign: Dict(String, tools.ForeignServer),
  web_fetch_cache: Option(web_fetch_cache.Seam),
  static_sources: List(skill.SkillSource),
) -> actor.StartResult(Subject(Msg)) {
  // The tool registry is built once, here, from the global config — before
  // any thread exists — so every request any thread of the default toolset
  // ever sends carries the identical (byte-stable) tool schema. The SAME
  // specs build the utility side-call runner, so the title branch's
  // envelope is the turn envelope by construction (KV-cache contract);
  // bundling them into one Toolset keeps that property per toolset. The
  // runner's corpus closure asks THIS registry (by name) for the reuse
  // vocabulary from inside the utility worker — Y is the tail message,
  // generation-side only, so the dynamic corpus can never touch the
  // cached prefix (utility-tags plan §3.3).
  let names = tools.default_names(cfg)
  let assert Ok(specs) =
    tools.by_names_with_cache(cfg, dict.new(), web_fetch_cache, names)
  let corpus = tag_corpus_for(name)
  let default_toolset =
    thread.Toolset(
      names: names,
      specs: specs,
      runner: thread.agent_runner(cfg.max_tool_iterations, specs),
      utility_runner: thread.utility_runner(specs, corpus),
      compaction_runner: thread.compaction_runner(
        specs,
        cfg.compaction_max_tokens,
      ),
    )
  do_start(
    cfg,
    factory,
    name,
    persistence,
    default_toolset,
    corpus,
    resolve_provider,
    bots_name,
    projects_name,
    providers,
    foreign,
    web_fetch_cache,
    static_sources,
  )
}

/// Test seam: the same registry with an injected default toolset bundle —
/// hydration (boot, lazy start, restart recovery) then uses it for every
/// thread it starts, exactly like production uses the boot-built bundle.
/// `_corpus` is the TagCorpus seam the real utility runner asks (§3.3):
/// accepted beside the bundle so the seam mirrors `start`'s plumbing (a
/// test booting the real runner closes over its corpus the same way), and
/// deliberately unused here — whether a corpus is asked at all is the
/// injected runner's business, and fakes never ask. `foreign` is the
/// mounted MCP servers (empty in every test that has none).
pub fn start_with_toolset(
  cfg: Config,
  factory: Factory,
  name: process.Name(Msg),
  persistence: Store,
  default_toolset: thread.Toolset,
  corpus: fn() -> List(String),
  resolve_provider: ResolveProvider,
  bots_name: process.Name(bot_registry.Msg),
  providers: tools.ProviderTable,
  foreign: Dict(String, tools.ForeignServer),
) -> actor.StartResult(Subject(Msg)) {
  do_start(
    cfg,
    factory,
    name,
    persistence,
    default_toolset,
    corpus,
    resolve_provider,
    bots_name,
    None,
    providers,
    foreign,
    None,
    [],
  )
}

/// Test seam: `start_with_toolset` plus a named `project_registry` for tests
/// exercising project brief inheritance in `create_dm`.
pub fn start_with_toolset_and_projects(
  cfg: Config,
  factory: Factory,
  name: process.Name(Msg),
  persistence: Store,
  default_toolset: thread.Toolset,
  corpus: fn() -> List(String),
  resolve_provider: ResolveProvider,
  bots_name: process.Name(bot_registry.Msg),
  projects_name: process.Name(project_registry.Msg),
  providers: tools.ProviderTable,
  foreign: Dict(String, tools.ForeignServer),
) -> actor.StartResult(Subject(Msg)) {
  do_start(
    cfg,
    factory,
    name,
    persistence,
    default_toolset,
    corpus,
    resolve_provider,
    bots_name,
    Some(projects_name),
    providers,
    foreign,
    None,
    [],
  )
}

fn do_start(
  cfg: Config,
  factory: Factory,
  name: process.Name(Msg),
  persistence: Store,
  default_toolset: thread.Toolset,
  _corpus: fn() -> List(String),
  resolve_provider: ResolveProvider,
  bots_name: process.Name(bot_registry.Msg),
  projects_name: Option(process.Name(project_registry.Msg)),
  providers: tools.ProviderTable,
  foreign: Dict(String, tools.ForeignServer),
  web_fetch_cache: Option(web_fetch_cache.Seam),
  static_sources: List(skill.SkillSource),
) -> actor.StartResult(Subject(Msg)) {
  let builder =
    actor.new_with_initialiser(5000, fn(self) {
      // Boot sweep first — ONE bulk delete through the seam (a per-row
      // loop here would put unbounded work inside this initialiser's
      // 5s deadline), then hydrate whatever survived. A prune error is
      // logged and ignored: nothing was deleted, so the list still
      // matches the store, and the next boot retries.
      let pruned = boot_sweep(persistence)
      case persistence.list_summaries() {
        Error(error) ->
          Error("thread store unreachable, cannot hydrate: " <> error)
        Ok(#(summaries, corrupt_ids)) -> {
          let dormant =
            list.fold(summaries, dict.new(), fn(dormant, summary) {
              dict.insert(dormant, summary.id, summary)
            })
          actor.initialised(State(
            cfg: cfg,
            providers: providers,
            foreign: foreign,
            web_fetch_cache: web_fetch_cache,
            static_sources: static_sources,
            default_names: default_toolset.names,
            toolsets: dict.from_list([
              #(plain_entries(default_toolset.names), default_toolset),
            ]),
            self: self,
            resolve_provider: resolve_provider,
            factory: factory,
            threads: dict.new(),
            dormant: dormant,
            // Seeded past the survivors AND the pruned ids: the bulk
            // prune is atomic, so reuse of a pruned id could not
            // collide — but minted ids stay monotonically increasing
            // across sweeps anyway (a deleted s5 must not come back as
            // a different thread).
            // Seeded past the survivors AND the corrupt ids AND the
            // pruned ids: a corrupt row is skipped from hydration but
            // its id must never be reminted (the insert would
            // collide).
            counter: int.max(
              max_stored_counter(list.append(
                summaries,
                list.map(corrupt_ids, fn(id) { stored_summary_with_id(id) }),
              )),
              max_id_suffix(pruned),
            ),
            store: persistence,
            bots_name: bots_name,
            projects_name: projects_name,
            dm: dict.new(),
          ))
          |> actor.returning(self)
          |> actor.selecting(
            process.new_selector()
            |> process.select(self)
            |> process.select_monitors(fn(down) {
              case down {
                process.ProcessDown(monitor, pid, _reason) -> Down(pid, monitor)
                process.PortDown(_, _, _) -> MonitorNoise
              }
            }),
          )
          |> Ok
        }
      }
    })
    |> actor.on_message(handle)
    |> actor.named(name)
  actor.start(builder)
}

/// The highest numeric suffix among stored `s<N>` ids, so freshly minted
/// ids never collide with dormant (stored-but-not-live) threads.
/// A minimal summary shell for a SKIPPED row's id — only `id` is read
/// by `max_stored_counter`; the placeholder fields exist to satisfy the
/// record.
fn stored_summary_with_id(id: String) -> StoredSummary {
  store.StoredSummary(
    id: id,
    provider_id: "",
    model: "",
    meta: thread.ThreadMeta(
      title: "",
      title_source: thread.AutoTitle,
      pinned: False,
      tags: [],
      tags_manual: [],
      tags_source: thread.AutoTags,
      archived: False,
      bot_id: None,
      parent_thread_id: None,
      project_slug: None,
      schedule_id: None,
      read_only: False,
      created_at: 0,
    ),
    toolset: [],
    skills: [],
    workspace_root: None,
    workspaces: None,
    workspace_net: bot.NetNone,
    workspace_domains: [],
    roster: None,
    last_active_at: 0,
    message_count: 0,
    context_window: None,
    last_context_tokens: None,
  )
}

fn max_stored_counter(summaries: List(StoredSummary)) -> Int {
  max_id_suffix(list.map(summaries, fn(summary) { summary.id }))
}

/// The highest numeric suffix among `s<N>`-shaped ids, 0 for none.
fn max_id_suffix(ids: List(String)) -> Int {
  ids
  |> list.fold(0, fn(max, id) {
    case string.split(id, on: "s") {
      ["", suffix] ->
        case int.parse(suffix) {
          Ok(n) -> int.max(max, n)
          Error(_) -> max
        }
      _ -> max
    }
  })
}

/// The boot sweep: delete every stored never-used thread older than
/// the grace window (see `prune_never_used.sql` for the full contract),
/// returning the ids it deleted ([] when the store had none or the
/// prune failed — a failure deletes nothing).
///
/// Why a boot-time sweep: threads used to be minted unconditionally at
/// every server start, so restarts (and nothing else) accumulated empty
/// rows forever. Creation is now always user-initiated, and this sweep
/// retires whatever empties earlier runs left behind — including one
/// created and abandoned mid-run, which is indistinguishable from those
/// rows and costs nothing (there is no content to lose; a first message
/// only counts once its turn committed). The grace window is what keeps
/// a thread another concurrently-running server created moments ago
/// (still empty until its first commit) from being deleted under its
/// live actor — 15 minutes is far past any first turn.
fn boot_sweep(persistence: Store) -> List(String) {
  case persistence.prune_never_used() {
    Ok([]) -> []
    Ok(ids) -> {
      log.info("registry", "boot sweep deleted never-used threads", [
        log.int("count", list.length(ids)),
        log.str("ids", string.join(list.take(ids, 100), ",")),
      ])
      ids
    }
    Error(error) -> {
      log_store_error("prune never-used", error)
      []
    }
  }
}

fn handle(state: State, msg: Msg) -> actor.Next(State, Msg) {
  case msg {
    Create(requested, reply) ->
      case string.trim(requested.bot_id) {
        // Every thread is born from a bot (the NewThread contract): a
        // blank id refuses BEFORE anything freezes — no live MCP asks,
        // no bundle-cache population, no partial work. The surfaces
        // refuse earlier; this is the registry's backstop, kept ahead
        // of the freeze on purpose (a malformed botless create with an
        // explicit foreign toolset would otherwise perform live tool
        // discovery before refusing).
        "" -> {
          process.send(reply, Error(BotRequired))
          actor.continue(state)
        }
        _ ->
          // The bot-default toolset transform (bots P3c, #97; #127
          // added the discovery half; amended — botless threads are
          // gone): EVERY thread is created from a bot, so the default
          // sentinel now resolves for ALL creates to the default set
          // PLUS `bot_message` and `list_bots` — every thread carries a
          // bot identity, so every default-toolset thread gets the
          // delivery tool (and its roster) and the discovery half. A
          // bot that wants them gone names an explicit list without
          // them; a chat-only `'{}'` bot already excludes them.
          // Everything resolves through the same bundle cache as any
          // other snapshot (the default+delivery-tools entry list is
          // its own cache entry, built once). The create-time freeze
          // (plugin-api plan Phase 2) turns names → manifest entries,
          // asking mounted MCP servers LIVE — then the entries resolve
          // through the bundle cache.
          case resolve_requested_skills(state, requested) {
            Error(reason) -> {
              process.send(reply, Error(StartFailed(reason)))
              actor.continue(state)
            }
            Ok(#(skill_bindings, skill_tier1)) ->
              case
                freeze_entries(
                  state,
                  effective_toolset_with_skills(
                    state,
                    requested,
                    !list.is_empty(skill_bindings),
                  ),
                  requested.mcp_servers,
                )
              {
                Error(reason) -> {
                  process.send(reply, Error(UnknownToolset(reason)))
                  actor.continue(state)
                }
                Ok(entries) ->
                  case resolve_entries(state, entries) {
                    Error(reason) -> {
                      process.send(reply, Error(UnknownToolset(reason)))
                      actor.continue(state)
                    }
                    Ok(#(state, toolset)) ->
                      handle_create(
                        state,
                        requested,
                        toolset,
                        entries,
                        skill_bindings,
                        skill_tier1,
                        reply,
                      )
                  }
              }
          }
      }

    CreateWithToolset(requested, toolset, reply) ->
      // Injected bundle = "use THIS one" verbatim: skip skill resolution on
      // this test seam so no thread_skill rows or <available_skills> block
      // can advertise a `read_skill` tool that the injected bundle omits.
      handle_create(
        state,
        requested,
        toolset,
        plain_entries(toolset.names),
        [],
        [],
        reply,
      )

    Deliver(request, reply) -> {
      let #(state, outcome) = deliver_message(state, request)
      process.send(reply, outcome)
      actor.continue(state)
    }

    RouteEnv(thread_id, target, reply) -> {
      // The registry is the resolver of LIVE thread subjects (the
      // runner wrap is built before the actor starts, at create and
      // hydrate alike, so the env router closure can never capture one
      // — it captures THIS registry and asks per call, the
      // `deliver_ask` precedent). A brief, bounded block while the
      // thread actor answers a pure lookup; an unresolvable thread is
      // the honest unavailability, never a panic. `resolve_thread` may
      // lazily start a dormant thread — the returned state is the one
      // to keep.
      case resolve_thread(state, thread_id) {
        Error(_) -> {
          process.send(reply, Error("thread is unavailable"))
          actor.continue(state)
        }
        Ok(#(state, record)) -> {
          let inner = process.new_subject()
          process.send(record.subject, thread.RouteEnv(target, inner))
          let outcome = case
            process.receive(inner, route_env_forward_timeout_ms)
          {
            Ok(outcome) -> outcome
            Error(Nil) -> Error("environment routing ask timed out")
          }
          process.send(reply, outcome)
          actor.continue(state)
        }
      }
    }

    _ -> handle_rest(state, msg)
  }
}

/// The effective toolset NAMES a create request resolves through: the
/// requested explicit list, or — with the default sentinel — the default
/// set plus `bot_message` and `list_bots` (see `handle`; #127 adds the
/// discovery half). Total now: every create is bot-sourced, so there is
/// no plain-default branch left.
fn effective_toolset(state: State, requested: NewThread) -> List(String) {
  case requested.toolset {
    None -> tools.bot_default_names(state.cfg)
    Some(names) -> names
  }
}

/// Include `read_skill` automatically in the frozen toolset whenever a thread
/// resolves >= 1 skills (`docs/plans/skills.md` §1, §3), while leaving
/// 0-skill threads byte-identical.
fn effective_toolset_with_skills(
  state: State,
  requested: NewThread,
  has_skills: Bool,
) -> List(String) {
  let base = effective_toolset(state, requested)
  case has_skills && !list.contains(base, "read_skill") {
    True -> list.append(base, ["read_skill"])
    False -> base
  }
}

/// Resolve a creating bot's `skill_mode` / `skill_ids` against `state.store`
/// and `state.static_sources`. Zero-skill bots (`SkillsSelected` + `[]`)
/// return `Ok(#([], []))` without hitting the store.
fn resolve_requested_skills(
  state: State,
  requested: NewThread,
) -> Result(#(List(skill.ThreadSkill), List(#(String, String))), String) {
  case requested.skill_mode, requested.skill_ids {
    bot.SkillsSelected, [] -> Ok(#([], []))
    mode, refs ->
      case state.store.list_skills() {
        Error(err) -> Error("skill store unavailable: " <> err)
        Ok(db_skills) ->
          case
            skill.resolve_for_thread(
              mode == bot.SkillsAll,
              refs,
              db_skills,
              state.static_sources,
            )
          {
            Error(reason) -> Error(reason)
            Ok(#(bindings, tier1, missing_refs)) -> {
              case missing_refs {
                [] -> Nil
                _ ->
                  log.warn("registry", "stale skill refs dropped at create", [
                    log.str("bot_id", requested.bot_id),
                    log.str("missing", string.join(missing_refs, ",")),
                  ])
              }
              Ok(#(bindings, tier1))
            }
          }
      }
  }
}

/// Plain manifest entries for a name list — no frozen schema, no
/// description (both live in code for compiled and plugin names).
pub fn plain_entries(names: List(String)) -> List(tools.ToolsetEntry) {
  list.map(names, fn(name) {
    tools.ToolsetEntry(name: name, description: "", schema_json: None)
  })
}

/// The CREATE-time freeze (plugin-api plan Phase 2; amended for per-bot MCP
/// toggles): plain requested NAMES (compiled ∪ provider table) pass through as
/// bare entries, and each enabled MCP SERVER in `mcp_servers` is asked ONCE
/// (`ListTools` under `freeze_ask_ms`) and ALL of its tools are validated and
/// frozen (canonical schema text + description) in deterministic sorted order.
/// Hydration replays the persisted manifest without ever contacting the server.
/// Unknown names and unavailable servers fail loudly (the honest 400 at
/// create).
fn freeze_entries(
  state: State,
  names: List(String),
  mcp_servers: List(String),
) -> Result(List(tools.ToolsetEntry), String) {
  let names = list.unique(names)
  use plain <- result.try(
    list.try_map(names, fn(name) {
      case tools.is_compiled_name(name) || dict.has_key(state.providers, name) {
        True ->
          // Environments plan Phase 1: the create-time gate — an env thread
          // cannot exist without a root to FREEZE. Hydration is gate-free
          // because the frozen root rides the thread row.
          case workspace.is_env_name(name), state.cfg.workspace_root {
            True, None ->
              Error(
                name
                <> ": workspace tools require NEXUS_WORKSPACE_ROOT to be"
                <> " set",
              )
            _, _ ->
              Ok(tools.ToolsetEntry(
                name: name,
                description: "",
                schema_json: None,
              ))
          }
        False -> Error("unknown tool name: " <> name)
      }
    }),
  )
  let servers =
    mcp_servers
    |> list.unique
    |> list.sort(string.compare)
  // Resolve every enabled server's mount BEFORE spawning asks so an unmounted
  // server fails fast without kicking off unnecessary RPCs.
  use mounts <- result.try(
    list.try_map(servers, fn(server) {
      case dict.get(state.foreign, server) {
        Error(Nil) -> Error("mcp server '" <> server <> "' is not available")
        Ok(mount) -> Ok(#(server, mount))
      }
    }),
  )
  // Query all enabled MCP servers concurrently under ONE shared total deadline
  // (`tools.freeze_ask_ms`, strictly below the 5 s create/deliver caller
  // budgets) so N slow servers can never sum past the caller's timeout.
  use catalogs <- result.try(fetch_mcp_catalogs(mounts, tools.freeze_ask_ms))
  use foreign_groups <- result.try(
    list.try_map(servers, fn(server) {
      let assert Ok(defs) = dict.get(catalogs, server)
      defs
      |> list.sort(fn(a, b) { string.compare(a.name, b.name) })
      |> list.try_map(fn(def) {
        case
          tool_provider.valid_tool_name(def.name)
          && tool_provider.valid_parameters(def.parameters_json)
        {
          True ->
            Ok(tools.ToolsetEntry(
              name: tool_provider.qualified(server, def.name),
              description: def.description,
              schema_json: Some(def.parameters_json),
            ))
          False ->
            Error(
              "mcp server '"
              <> server
              <> "' refused: tool '"
              <> def.name
              <> "' failed boundary validation",
            )
        }
      })
    }),
  )
  Ok(list.append(plain, list.flatten(foreign_groups)))
}

/// Ask every mounted MCP server for its tool list concurrently and collect all
/// replies under a single shared `budget_ms` deadline.
fn fetch_mcp_catalogs(
  mounts: List(#(String, tools.ForeignServer)),
  budget_ms: Int,
) -> Result(Dict(String, List(tool_provider.ToolDef)), String) {
  case mounts {
    [] -> Ok(dict.new())
    _ -> {
      let reply = process.new_subject()
      let start_us = timing.now_us()
      list.each(mounts, fn(entry) {
        let #(server, mount) = entry
        process.spawn_unlinked(fn() {
          process.send(reply, #(
            server,
            tool_provider.list_tools(mount.name, budget_ms),
          ))
        })
      })
      let pending = list.map(mounts, fn(entry) { entry.0 })
      collect_mcp_catalogs(reply, pending, start_us, budget_ms, dict.new())
    }
  }
}

fn collect_mcp_catalogs(
  reply: Subject(#(String, Result(List(tool_provider.ToolDef), String))),
  pending: List(String),
  start_us: Int,
  budget_ms: Int,
  acc: Dict(String, List(tool_provider.ToolDef)),
) -> Result(Dict(String, List(tool_provider.ToolDef)), String) {
  case pending {
    [] -> Ok(acc)
    [first, ..] -> {
      let remaining = budget_ms - timing.elapsed_ms(start_us, timing.now_us())
      case remaining <= 0 {
        True -> Error("mcp server '" <> first <> "' is unavailable: timed out")
        False ->
          case process.receive(reply, remaining) {
            Error(Nil) ->
              Error("mcp server '" <> first <> "' is unavailable: timed out")
            Ok(#(server, Error(reason))) ->
              Error("mcp server '" <> server <> "' is unavailable: " <> reason)
            Ok(#(server, Ok(defs))) ->
              collect_mcp_catalogs(
                reply,
                list.filter(pending, fn(p) { p != server }),
                start_us,
                budget_ms,
                dict.insert(acc, server, defs),
              )
          }
      }
    }
  }
}

/// Resolve manifest ENTRIES into the cached bundle, building and
/// caching on first use (bots plan P2; plugin-api Phase 2 widens the
/// key from names to entries). The default snapshot's entries hit the
/// boot-seeded entry, so default threads share the boot-built runner;
/// every distinct entry list builds its own bundle exactly once (specs
/// via `tools.by_entries_with` — compiled ∪ provider table ∪ FROZEN
/// foreign schemas, config-independent — turn + utility runners over
/// the SAME specs, the same-specs property per toolset, by
/// construction). Unknown names and unavailable foreign servers fail
/// loudly (`UnknownToolset` at create; hydration refuses to start the
/// thread). Returns the possibly cache-extended state beside the
/// bundle — the caller threads it through.
fn resolve_entries(
  state: State,
  entries: List(tools.ToolsetEntry),
) -> Result(#(State, thread.Toolset), String) {
  case dict.get(state.toolsets, entries) {
    Ok(toolset) -> Ok(#(state, toolset))
    Error(_) ->
      case
        tools.by_entries_with_cache(
          cfg: state.cfg,
          providers: state.providers,
          foreign: state.foreign,
          web_fetch_cache: state.web_fetch_cache,
          entries: entries,
        )
      {
        Error(reason) -> Error(reason)
        Ok(specs) -> {
          // Same build recipe as `start`'s boot bundle: the turn
          // runner AND the utility runner over the same specs, so
          // each bundle's utility side call shares its turn
          // envelope. The corpus closure asks THIS registry (its
          // own subject) from inside the utility worker — the same
          // §3.3 pattern as `tag_corpus_for`, which cannot run
          // here: the actor already exists by the time a bundle is
          // first needed.
          let names = list.map(entries, fn(entry) { entry.name })
          // Bind `self` outside the closure: referencing `state.self`
          // inside `fn()` captures the entire `State` (including prior
          // `toolsets` and `threads`), chaining snapshots into a DAG that
          // explodes on cross-process term copy.
          let registry = state.self
          let toolset =
            thread.Toolset(
              names: names,
              specs: specs,
              runner: thread.agent_runner(state.cfg.max_tool_iterations, specs),
              utility_runner: thread.utility_runner(specs, fn() {
                tag_corpus(registry)
              }),
              compaction_runner: thread.compaction_runner(
                specs,
                state.cfg.compaction_max_tokens,
              ),
            )
          Ok(#(
            State(
              ..state,
              toolsets: dict.insert(state.toolsets, entries, toolset),
            ),
            toolset,
          ))
        }
      }
  }
}

fn handle_create(
  state: State,
  requested: NewThread,
  toolset: thread.Toolset,
  entries: List(tools.ToolsetEntry),
  skill_bindings: List(skill.ThreadSkill),
  skill_tier1: List(#(String, String)),
  reply: Subject(Result(thread.ThreadSummary, CreateError)),
) -> actor.Next(State, Msg) {
  let #(state, started) =
    start_new_thread(
      state,
      requested,
      toolset,
      entries,
      skill_bindings,
      skill_tier1,
    )
  case started {
    // The create reply IS the summary (#73): the same shape a following
    // List would report (message_count 1 = the system prompt, activity =
    // creation) — web and UI never hand-build one again.
    Ok(record) -> process.send(reply, Ok(record_summary(record)))
    Error(error) -> process.send(reply, Error(error))
  }
  actor.continue(state)
}

/// The ONE thread-start path — fresh creates AND bot-to-bot DM
/// find-or-create (bots P3c) share it, so there is no second way to
/// freeze values or persist a row. Returns the new `Record` on success so
/// the DM path can route into the fresh actor immediately.
fn start_new_thread(
  state: State,
  requested: NewThread,
  toolset: thread.Toolset,
  entries: List(tools.ToolsetEntry),
  skill_bindings: List(skill.ThreadSkill),
  skill_tier1: List(#(String, String)),
) -> #(State, Result(Record, CreateError)) {
  case string.trim(requested.bot_id) {
    // Every thread is born from a bot (the NewThread contract): a blank
    // id refuses before anything freezes. The Create arm refuses EARLIER
    // (ahead of the freeze's live asks); this second guard is the
    // backstop for the paths that skip that arm — the injected-bundle
    // test seam and DM find-or-create.
    "" -> #(state, Error(BotRequired))
    _ ->
      start_new_thread_bot(
        state,
        requested,
        toolset,
        entries,
        skill_bindings,
        skill_tier1,
      )
  }
}

/// The body of `start_new_thread`, past the bot-id guard.
fn start_new_thread_bot(
  state: State,
  requested: NewThread,
  toolset: thread.Toolset,
  entries: List(tools.ToolsetEntry),
  skill_bindings: List(skill.ThreadSkill),
  skill_tier1: List(#(String, String)),
) -> #(State, Result(Record, CreateError)) {
  case string.trim(requested.model) {
    "" -> #(state, Error(EmptyModel))
    alias ->
      // Resolve the endpoint FIRST: a thread is only ever created with
      // its frozen (provider, model) pin in place — there is no
      // create-then-attach path (multi-provider plan §8).
      case state.resolve_provider(requested.provider_id) {
        Error(reason) -> #(state, Error(ProviderFailed(reason)))
        Ok(endpoint) -> {
          let counter = state.counter + 1
          let id = "s" <> int.to_string(counter)
          let name = process.new_name("nexus_thread_" <> id)
          let created_at = timing.wall_now_s()
          // The registry resolves the system prompt at creation: an
          // explicit request prompt (a bot's, from the bots plan) or the
          // config default — the ONE NULL/default resolution point (#72).
          // It is frozen into the transcript here — the ONE construction
          // path — and the same prompt is persisted by insert_thread
          // below, so create and hydration always agree byte-identically.
          let base_prompt =
            option.unwrap(requested.system_prompt, state.cfg.system_prompt)
          let prompt =
            project.append_brief(base_prompt, requested.project_brief)
            |> skill.append_available_skills(skill_tier1)
          // Freeze the thread's context-window budget at creation: the bot's
          // explicit budget wins, falling back to NEXUS_DEFAULT_CONTEXT_WINDOW.
          let context_window =
            option.or(
              requested.context_window,
              state.cfg.default_context_window,
            )
          // Environments plan Phase 1: the frozen workspace root. Any
          // env entry in the manifest freezes the config's RESOLVED
          // root onto the thread (the gate above proved it is `Some`
          // on the freeze path; the injected-bundle test seam can
          // bypass the gate, and then the honest answer is `None` —
          // the env tools error at run time, like bot_message on a
          // plain thread).
          let has_env_tools =
            list.any(entries, fn(entry) { workspace.is_env_name(entry.name) })
          let configured_root = case has_env_tools {
            True -> state.cfg.workspace_root
            False -> None
          }
          // Workspace-sandbox plan Phase 1 + Phase 3 (Option B) + Projects
          // plan Phase 2:
          // - `project_slug = Some(slug)`: overrides bot `workspace_mode` and
          //   idempotently binds to the project's shared `projects/<slug>`
          //   workspace while keeping per-thread ephemeral `tmp/<id>`.
          // - `WorkspaceThread`: fresh `threads/<id>` + `tmp/<id>` persisted
          //   atomically with the thread row.
          // - `WorkspaceBot`: idempotently find-or-create the bot's single
          //   live `bots/<bot_id>` workspace row (preserving its existing root
          //   if `NEXUS_WORKSPACE_ROOT` moved) while still giving every thread
          //   its own ephemeral `tmp/<id>`.
          let workspace_setup = case
            configured_root,
            requested.project_slug,
            requested.workspace_mode
          {
            None, _, _ -> Ok(#(None, None))
            Some(cfg_root), Some(slug), _ ->
              case
                state.store.ensure_project_workspace(
                  slug,
                  cfg_root,
                  "projects/" <> slug,
                  created_at,
                )
              {
                Ok(ws) ->
                  Ok(#(
                    Some(ws.root),
                    Some(store.ThreadWorkspaces(
                      workspace_id: ws.id,
                      rel_path: ws.rel_path,
                      tmp_id: Some("ws-tmp-" <> id),
                      tmp_rel_path: Some("tmp/" <> id),
                    )),
                  ))
                Error(error) -> {
                  log_store_error("ensure_project_workspace " <> slug, error)
                  Error(case requested.parent_thread_id {
                    Some(_) -> ChannelPersistFailed
                    None -> StartFailed("project workspace unavailable")
                  })
                }
              }
            Some(cfg_root), None, bot.WorkspaceThread ->
              Ok(#(
                Some(cfg_root),
                Some(store.ThreadWorkspaces(
                  workspace_id: "ws-thread-" <> id,
                  rel_path: "threads/" <> id,
                  tmp_id: Some("ws-tmp-" <> id),
                  tmp_rel_path: Some("tmp/" <> id),
                )),
              ))
            Some(cfg_root), None, bot.WorkspaceBot ->
              case
                state.store.ensure_bot_workspace(
                  requested.bot_id,
                  cfg_root,
                  "bots/" <> requested.bot_id,
                  created_at,
                )
              {
                Ok(ws) ->
                  Ok(#(
                    Some(ws.root),
                    Some(store.ThreadWorkspaces(
                      workspace_id: ws.id,
                      rel_path: ws.rel_path,
                      tmp_id: Some("ws-tmp-" <> id),
                      tmp_rel_path: Some("tmp/" <> id),
                    )),
                  ))
                Error(error) -> {
                  log_store_error(
                    "ensure_bot_workspace " <> requested.bot_id,
                    error,
                  )
                  Error(case requested.parent_thread_id {
                    Some(_) -> ChannelPersistFailed
                    None -> StartFailed("bot workspace unavailable")
                  })
                }
              }
          }
          case workspace_setup {
            Error(err) -> #(State(..state, counter: counter), Error(err))
            Ok(#(workspace_root, workspaces)) ->
              finish_start_new_thread(
                state,
                requested,
                toolset,
                entries,
                skill_bindings,
                endpoint,
                alias,
                counter,
                id,
                name,
                created_at,
                prompt,
                context_window,
                workspace_root,
                workspaces,
              )
          }
        }
      }
  }
}

fn finish_start_new_thread(
  state: State,
  requested: NewThread,
  toolset: thread.Toolset,
  entries: List(tools.ToolsetEntry),
  skill_bindings: List(skill.ThreadSkill),
  endpoint: openai.Endpoint,
  alias: String,
  counter: Int,
  id: String,
  name: process.Name(thread.Msg),
  created_at: Int,
  prompt: String,
  context_window: Option(Int),
  workspace_root: Option(String),
  workspaces: Option(store.ThreadWorkspaces),
) -> #(State, Result(Record, CreateError)) {
  let transcript = transcript.new(alias, prompt)
  // The creation-time roster message (environments plan):
  // roster changes ride MESSAGES, never the envelope — a
  // user-role row with the display-only author sidecar
  // `system`, replayed and persisted like any other row. It
  // never triggers a turn; the user's first Send carries it.
  // It rides the STARTING transcript and persists with the
  // first commit (nothing was requested before that, so
  // hydration byte-determinism cannot be affected).
  let transcript = case workspace_root {
    Some(_) ->
      transcript
      |> transcript.append_user(workspace.roster_attach_text(
        "workspace",
        workspace.attached_targets(),
      ))
      |> transcript.mark_origin(Some("system"), 0)
      |> transcript.stamp(created_at)
    None -> transcript
  }
  // The organizational block, built ONCE and shared by the stored
  // row and the live record (issue #75) — the reply summary below
  // only projects the same VALUES into the deliberately flat
  // `ThreadSummary`. "" title (open auto path), open auto paths,
  // unlisted — EXCEPT on a channel create (bot-channels plan,
  // #123): the target bot's name IS the title, persisted at
  // insert; no title economy ever runs on a channel.
  let meta =
    thread.ThreadMeta(
      title: requested.title,
      title_source: thread.AutoTitle,
      pinned: False,
      tags: [],
      tags_manual: [],
      tags_source: thread.AutoTags,
      archived: False,
      // Provenance only (bots plan P1): never read back — the
      // frozen columns above are the thread's truth.
      bot_id: Some(requested.bot_id),
      // The parent link (bot-channels plan, #123): routing/
      // display only — never a request byte.
      parent_thread_id: requested.parent_thread_id,
      // Optional project membership frozen at creation (projects plan):
      // display/routing metadata only — never a request byte.
      project_slug: requested.project_slug,
      schedule_id: requested.schedule_id,
      read_only: False,
      created_at: created_at,
    )
  // Write-through BEFORE the child starts: the thread row lands
  // now, with the frozen alias and the frozen system prompt
  // (contract rule 2), so hydration can rebuild the frozen prefix
  // byte-identically — and so the delivery wrapper below is
  // decided on the SAME fact the provenance pointer reflects.
  let persisted = case
    state.store.insert_thread(
      store.StoredSummary(
        id: id,
        provider_id: requested.provider_id,
        model: alias,
        meta: meta,
        // The creation-time manifest (plugin-api plan Phase
        // 2): the FROZEN entries this thread will run with —
        // plain names and foreign (schema, description)
        // snapshots — always persisted, never NULL-for-default,
        // so no config change, bot edit, or server drift can
        // re-aim this envelope.
        toolset: entries,
        skills: skill_bindings,
        // Environments plan Phase 1: the frozen root (None =
        // no env tools).
        workspace_root: workspace_root,
        workspaces: workspaces,
        workspace_net: case workspace_root {
          Some(_) -> requested.workspace_net
          None -> bot.NetNone
        },
        workspace_domains: case workspace_root {
          Some(_) -> requested.workspace_domains
          None -> []
        },
        // The roster row rides the INSERT (persisted
        // atomically — see StoredSummary.roster) so the
        // write-behind watermark matches the stored rows.
        roster: case workspace_root {
          Some(_) ->
            Some(#(
              workspace.roster_attach_text(
                "workspace",
                workspace.attached_targets(),
              ),
              created_at,
            ))
          None -> None
        },
        last_active_at: created_at,
        // The STARTING transcript's length (system prompt, plus
        // the roster row on env threads) — the count the live
        // actor and every later summary will report, so the
        // create reply, GET /threads, and the first persisted
        // state agree (cubic PR review).
        message_count: transcript.length(transcript),
        context_window: context_window,
        last_context_tokens: None,
      ),
      // The RESOLVED prompt — the exact bytes frozen into the
      // transcript above, never the config default an explicit
      // request may have overridden.
      prompt,
    )
  {
    Ok(_) -> True
    Error(error) -> {
      log_store_error("insert_thread " <> id, error)
      False
    }
  }
  // The provenance pointer mirrors a STORED row's FK-maintained
  // column, so an unpersisted create (the insert failed — store
  // down, or the bot deleted between the orchestration's lookup
  // and this insert) must not claim one: the bot-delete scrub
  // cannot reach this record (it did not exist at delete time),
  // making this the one place a dead id could otherwise ride a
  // summary for the session's whole life. The insert ATTEMPT
  // above still carries the pointer — the FK is what rejects a
  // dead one.
  let meta = case persisted {
    True -> meta
    False ->
      thread.ThreadMeta(
        ..meta,
        bot_id: None,
        parent_thread_id: None,
        project_slug: None,
        schedule_id: None,
      )
  }
  // The delivery wrapper (bots P3c, #97): identity is per-THREAD,
  // never per-toolset — bundles are cached by name tuple and
  // shared across a bot's threads — so the registry wraps the
  // bundle's turn fn HERE, per thread, closing over this thread's
  // id + bot id. The cache keeps the unwrapped bundle. ONLY a
  // persisted bot thread wraps: an unpersisted one presents as
  // human (pointer scrubbed above), so it must BEHAVE human too —
  // an unwrapped runner builds no delivery context and its
  // `bot_message` errors honestly, instead of a bot-capable
  // runner hiding behind a human summary and skipping the
  // inbound gate (cubic PR review, P1).
  let spec =
    thread.ThreadSpec(
      id: id,
      cfg: state.cfg,
      endpoint: endpoint,
      toolset: toolset,
      commit_hook: commit_hook_for(state.store, id),
      transcript: transcript,
      hydrated: False,
      // Fresh threads seed the roster from the FROZEN fact still in
      // scope — gated on `persisted` (matching bot_id/delivery_toolset)
      // so an unpersisted create with no durable workspace row never
      // presents or runs local env tools against an untracked dir.
      roster: case workspace_root, persisted {
        Some(_), True -> workspace.attached_targets()
        _, _ -> []
      },
      utility_apply: utility_apply_for(state.self, id),
      parent_thread_id: case requested.parent_thread_id, persisted {
        // The channel guard keys ride only a PERSISTED channel
        // (bot-channels plan, #123) — the same rule as the bot_id
        // scrub above: an unpersisted create presents ordinary
        // and behaves ordinary (the insert failed, so the store
        // does not know the parent link and the registry's meta
        // is scrubbed to match).
        Some(_), True -> requested.parent_thread_id
        _, _ -> None
      },
      schedule_id: case requested.schedule_id, persisted {
        Some(_), True -> requested.schedule_id
        _, _ -> None
      },
      archived: False,
      context_window: context_window,
      last_context_tokens: None,
      usage_hook: usage_hook_for(state.store, id),
      compaction_hook: compaction_hook_for(state.store, id),
    )
  // The environment wrapper (environments plan Phase 1): the
  // SAME per-thread injection point as the delivery wrapper —
  // the bundle stays cached unwrapped, and an env-carrying
  // thread's runner closes over its FROZEN root + id. The two
  // wrappers compose (each passes the other's parameter
  // through untouched).
  let spec = case workspace_root, persisted {
    Some(root), True ->
      thread.ThreadSpec(
        ..spec,
        toolset: env_toolset(
          toolset,
          id,
          meta.bot_id,
          state.bots_name,
          root,
          workspaces,
          requested.workspace_net,
          requested.workspace_domains,
          skill_bindings,
          state.store,
          state.self,
          state.cfg,
        ),
      )
    _, _ -> spec
  }
  let spec = case persisted {
    // Every thread is bot-sourced now: a PERSISTED one wraps (the
    // unpersisted scrub below presents human and must behave
    // human — see the meta scrub above).
    True ->
      thread.ThreadSpec(
        ..spec,
        // `spec.toolset`, not the base bundle: it may already
        // carry the environment wrapper above, and a wrap of
        // the base would silently drop it.
        toolset: delivery_toolset(
          state.self,
          state.bots_name,
          spec.toolset,
          id,
          requested.bot_id,
        ),
      )
    False -> spec
  }
  let spec =
    thread.ThreadSpec(
      ..spec,
      toolset: call_context_toolset(
        state.projects_name,
        spec.toolset,
        id,
        meta.bot_id,
        meta.project_slug,
      ),
    )
  let spec = case skill_bindings {
    [] -> spec
    _ ->
      thread.ThreadSpec(
        ..spec,
        toolset: skills_toolset(
          state.store,
          state.static_sources,
          state.cfg.skill_max_bytes,
          scripts_mount_for(
            workspace_root,
            workspaces,
            state.cfg.workspace_sandbox,
          ),
          spec.toolset,
          skill_bindings,
        ),
      )
  }
  // The channel-persistence refusal (bot-channels plan, #123;
  // CodeRabbit PR review on #137) + project-persistence refusal (projects plan,
  // Phase 2): a channel or project thread whose insert failed (e.g. concurrent
  // project soft-delete) never starts — without the persisted row it cannot be
  // archived by a delete cascade or re-derived cleanly. Ordinary non-project
  // creates keep the Phase 1 unpersisted fallback.
  let starting = case
    requested.parent_thread_id,
    requested.project_slug,
    persisted
  {
    Some(_), _, False -> ChannelRefused
    None, Some(_), False ->
      ChannelStartRefused("project thread could not be persisted")
    _, _, _ ->
      case
        factory_supervisor.start_child(
          state.factory,
          ChildArgument(spec:, name:),
        )
      {
        Ok(started) -> ChannelStarted(started)
        Error(reason) -> ChannelStartRefused(string.inspect(reason))
      }
  }
  case starting {
    ChannelStarted(started) -> {
      let record =
        Record(
          id: id,
          provider_id: requested.provider_id,
          model: alias,
          subject: started.data,
          pid: started.pid,
          monitor: process.monitor(started.pid),
          spec: spec,
          name: name,
          start_error: None,
          meta: meta,
          persisted: persisted,
          entries: entries,
          workspace_root: workspace_root,
          workspaces: workspaces,
          workspace_net: requested.workspace_net,
          workspace_domains: requested.workspace_domains,
          skills: skill_bindings,
        )
      #(
        State(
          ..state,
          threads: dict.insert(state.threads, id, record),
          counter: counter,
        ),
        Ok(record),
      )
    }
    ChannelRefused -> #(
      State(..state, counter: counter),
      Error(ChannelPersistFailed),
    )
    ChannelStartRefused(reason) -> {
      // A failed START (factory refused the child) deletes the
      // ghost row, or the next create would reuse this id against
      // a durable half-thread and a restart would hydrate it
      // (cubic PR review). The counter stays bumped either way —
      // minted ids never recycle (the boot-sweep rule) — and the
      // unpersisted lane (insert failed, no row, no child) just
      // pays the counter bump for the same monotonic guarantee.
      // The CHANNEL-persistence refusal above carries no ghost
      // row either (persisted is False — no delete runs).
      let state = case persisted {
        True ->
          case state.store.delete_thread(id) {
            Ok(tombstoned) -> {
              workspace_gc.cleanup_async(state.store, tombstoned)
              state
            }
            Error(error) -> {
              log_store_error("delete ghost thread " <> id, error)
              state
            }
          }
        False -> state
      }
      #(State(..state, counter: counter), Error(StartFailed(reason)))
    }
  }
}

/// The create-reply projection of a fresh record: flat summary, empty
/// display metadata (the record's meta carries the defaults #73 fixed),
/// message_count from the starting transcript (system prompt, plus the
/// roster row on env threads), activity = creation.
fn record_summary(record: Record) -> thread.ThreadSummary {
  thread.ThreadSummary(
    id: record.id,
    provider_id: record.provider_id,
    model: record.model,
    title: record.meta.title,
    title_source: record.meta.title_source,
    pinned: record.meta.pinned,
    tags: record.meta.tags,
    archived: record.meta.archived,
    bot_id: record.meta.bot_id,
    project_slug: record.meta.project_slug,
    schedule_id: record.meta.schedule_id,
    read_only: record.meta.read_only,
    toolset: record.spec.toolset.names,
    skills: list.map(record.skills, fn(s) { s.name }),
    message_count: transcript.length(record.spec.transcript),
    streaming: False,
    created_at: record.meta.created_at,
    // Until the first commit, a thread's activity is its creation.
    last_active_at: record.meta.created_at,
    metrics: [],
  )
}

fn handle_rest(state: State, msg: Msg) -> actor.Next(State, Msg) {
  case msg {
    EnvCapable(id, reply) -> {
      // Read from what the registry already holds, never a
      // re-resolution: the answer is as frozen as the envelope it
      // guards. A LIVE record answers from its `ThreadSpec.toolset`
      // (resolved names at create/hydrate); a DORMANT thread answers
      // from its STORED summary's manifest (the persisted frozen
      // toolset) WITHOUT waking the actor; an unknown id is False.
      let capable = case dict.get(state.threads, id) {
        Ok(record) -> list.any(record.spec.toolset.names, workspace.is_env_name)
        Error(_) ->
          case dict.get(state.dormant, id) {
            Ok(summary) ->
              list.any(summary.toolset, fn(entry) {
                workspace.is_env_name(entry.name)
              })
            Error(_) -> False
          }
      }
      process.send(reply, capable)
      actor.continue(state)
    }
    Get(id, reply) -> {
      case resolve_for_get(state, id) {
        Subject(subject) -> {
          process.send(reply, Ok(subject))
          actor.continue(state)
        }
        Missing | Failed(..) -> {
          process.send(reply, Error(Nil))
          actor.continue(state)
        }
        Started(next) -> {
          case dict.get(next.threads, id) {
            Ok(record) -> process.send(reply, Ok(record.subject))
            Error(_) -> process.send(reply, Error(Nil))
          }
          actor.continue(next)
        }
      }
    }

    Join(id, sub, visit, reply) -> {
      case resolve_for_get(state, id) {
        Subject(subject) -> {
          process.send(subject, thread.Join(sub, visit))
          process.send(reply, Joined)
          actor.continue(state)
        }
        Started(next) -> {
          case dict.get(next.threads, id) {
            Ok(record) -> {
              process.send(record.subject, thread.Join(sub, visit))
              process.send(reply, Joined)
            }
            Error(_) -> process.send(reply, NotFound)
          }
          actor.continue(next)
        }
        Failed(reason, context_window, replay) -> {
          // Reply immediately so `join_thread`'s 5s call deadline cannot expire
          // while a slow store read runs (production store reads allow 15s) and
          // so a replay worker crash never strands the caller.
          process.send(reply, ReadOnly(reason))
          case replay {
            NoReplay -> Nil
            LoadFromStore | Rebuilt(..) -> {
              // Run store reads, usage estimation, and message replay on an
              // unlinked one-shot process so the registry actor stays
              // responsive to concurrent Get/Create/List calls.
              let store = state.store
              let _ =
                process.spawn_unlinked(fn() {
                  replay_read_only(
                    store,
                    id,
                    visit,
                    sub,
                    context_window,
                    replay,
                  )
                })
              Nil
            }
          }
          actor.continue(state)
        }
        Missing -> {
          process.send(reply, NotFound)
          actor.continue(state)
        }
      }
    }

    Leave(id, sub) -> {
      case dict.get(state.threads, id) {
        Ok(record) ->
          case record.start_error, process.is_alive(record.pid) {
            None, True -> process.send(record.subject, thread.Leave(sub))
            _, _ -> Nil
          }
        Error(_) -> Nil
      }
      actor.continue(state)
    }

    List(reply) -> {
      // Second-class channels (bot-channels plan, #123): the projection
      // EXCLUDES threads with a parent — registry-side, never SQL, so
      // the store stays complete and `Get`/`state` keep answering for
      // channels (the debug dump is never a UI data source). Channels
      // surface through the `Channels` ask + the info pane instead.
      let live =
        state.threads
        |> dict.values()
        |> list.filter(fn(record) {
          option.is_none(record.meta.parent_thread_id)
        })
        |> list.filter_map(fn(record) {
          case record.start_error {
            Some(_) -> Error(Nil)
            None ->
              // A thread killed a moment ago may still be listed with
              // its down message queued; skip it rather than blocking
              // the whole list on a dead subject.
              case process.is_alive(record.pid) {
                True -> Ok(summarise(record, thread.describe(record.subject)))
                False -> Error(Nil)
              }
          }
        })
      // Dormant (stored-but-not-live) threads are listed too: metadata
      // comes from the store; metrics are in-memory only by design, so
      // they resume empty. Channels excluded with the same rule.
      let dormant =
        state.dormant
        |> dict.values()
        |> list.filter(fn(summary) {
          option.is_none(summary.meta.parent_thread_id)
        })
        |> list.map(stored_summary_as)
      process.send(
        reply,
        list.sort(list.append(live, dormant), compare_summaries),
      )
      actor.continue(state)
    }

    SetTitle(id, title, reply) ->
      apply_meta(
        state,
        id,
        reply,
        fn(meta) {
          thread.ThreadMeta(
            ..meta,
            title: string.trim(title),
            title_source: thread.ManualTitle,
          )
        },
        fn() { state.store.set_title(id, string.trim(title)) },
      )

    AutoTitle(id, title, reply) ->
      // Only while the auto title is untouched: a manual rename (or an
      // earlier auto title) must never be clobbered. The reply says whether
      // it actually applied. The store's auto_title carries the same guard
      // in SQL, so the write-through cannot resurrect a clobbered title.
      apply_meta_guarded(state, id, reply, fn(meta) {
        case meta.title_source, meta.title {
          thread.AutoTitle, "" -> {
            write_through_or_log(id, fn() {
              state.store.auto_title(id, string.trim(title))
              |> result.map(fn(_) { Nil })
            })
            Ok(thread.ThreadMeta(..meta, title: string.trim(title)))
          }
          _, _ -> Error(Nil)
        }
      })

    UpgradeAutoTitle(id, title, tags, reply) -> {
      // Model-metadata upgrade (utility-titles plan §4.3, extended by
      // utility-tags plan §3.5): the guard is provenance ONLY — the
      // title may upgrade while `title_source = 'auto'`, the display
      // tags may be written while `tags_source = 'auto'`; a manual
      // rename OR a manual tag edit refuses the whole ask (one request,
      // one guard, both writes — the review-caught P1). The in-memory
      // update and the store write-through carry the same guard
      // (twin-invariant pattern of the AutoTitle pair: the SQL refuses
      // what the memory would have refused, so a write-through cannot
      // resurrect a clobbered title or a frozen tag set). Unlike
      // AutoTitle there is no empty-title precondition: an auto title
      // may be REPLACED.
      //
      // Tags are MERGED, never clobbered: existing display entries pass
      // through VERBATIM (never re-canonicalized — a legacy `Work Notes`
      // stays `Work Notes`), the model's tags are normalized and appended
      // when not already present (case-insensitive, so `Work Notes` and
      // `work-notes` do not duplicate), and the union preserves existing
      // order, appends the new, then truncates at 5 — `utility.merge_tags`,
      // the one merge rule. The outcome carries the fresh display set so
      // the caller can broadcast it truthfully.
      let title = string.trim(title)
      // One guard + merge + store handshake over the shared meta
      // (issue #75): the live-record half and the dormant-summary half
      // differ only in WHICH dict they write back to. The store guard
      // has the final word (twin-invariant): `Ok(False)` means a
      // concurrent write changed the row's provenance behind this
      // instance's back — refuse and leave the in-memory state
      // untouched. An unreachable store keeps the documented degrade
      // mode: log, and keep the in-memory write so the UI stays
      // consistent.
      let upgrade = fn(meta: thread.ThreadMeta) -> Result(
        thread.ThreadMeta,
        UpgradeOutcome,
      ) {
        case meta.title_source, meta.tags_source {
          thread.AutoTitle, thread.AutoTags -> {
            let merged = utility.merge_tags(meta.tags, tags)
            case state.store.auto_meta_upgrade(id, title, merged) {
              Ok(True) ->
                Ok(thread.ThreadMeta(..meta, title: title, tags: merged))
              Ok(False) -> Error(UpgradeRefused)
              Error(error) -> {
                log_store_error("write-through " <> id, error)
                Ok(thread.ThreadMeta(..meta, title: title, tags: merged))
              }
            }
          }
          // A manual rename OR a manual tag edit wins forever:
          // refuse the whole ask, touch nothing. (For a dormant
          // summary the stored row is its ONLY state, so its refusal
          // is final.)
          _, _ -> Error(UpgradeRefused)
        }
      }
      let #(state, outcome) = case title {
        "" -> #(state, UpgradeRefused)
        _ ->
          case dict.get(state.threads, id) {
            Ok(record) ->
              case upgrade(record.meta) {
                Ok(meta) -> #(
                  State(
                    ..state,
                    threads: dict.insert(
                      state.threads,
                      id,
                      Record(..record, meta: meta),
                    ),
                  ),
                  UpgradeApplied(title, meta.tags),
                )
                Error(refused) -> #(state, refused)
              }
            Error(_) ->
              case dict.get(state.dormant, id) {
                Ok(summary) ->
                  case upgrade(summary.meta) {
                    Ok(meta) -> #(
                      State(
                        ..state,
                        dormant: dict.insert(
                          state.dormant,
                          id,
                          store.StoredSummary(..summary, meta: meta),
                        ),
                      ),
                      UpgradeApplied(title, meta.tags),
                    )
                    Error(refused) -> #(state, refused)
                  }
                Error(_) -> #(state, UpgradeRefused)
              }
          }
      }
      process.send(reply, outcome)
      actor.continue(state)
    }

    SetPinned(id, pinned, reply) ->
      // Invariant: an archived thread is never pinned. Pinning is
      // refused (reply False, state untouched) so a pin can never
      // resurface from behind the archive toggle — pairing with
      // `SetArchived`, which clears the pin when archiving.
      apply_meta_guarded(state, id, reply, fn(meta) {
        case pinned, meta.archived {
          True, True -> Error(Nil)
          _, _ -> {
            let _ = state.store.set_pinned(id, pinned)
            Ok(thread.ThreadMeta(..meta, pinned: pinned))
          }
        }
      })

    SetTags(id, tags, reply) -> {
      // The manual tags save (utility-tags plan §3.5): the user's exact
      // (normalized) set becomes the display set AND the manual set, and
      // the row's auto path closes — `set_tags.sql` writes
      // `tags = $1, tags_manual = $1, tags_source = 'manual'` in ONE
      // statement, so the freeze itself is atomic (all three fields or
      // nothing). A manual edit freezes the display set as the user wrote
      // it: no later merge can alter it, in flight or otherwise — the
      // in-memory twin check refuses a racing utility apply before the
      // store is ever consulted. On a store error the in-memory freeze
      // stands (the apply_meta degrade mode): the persisted row may lag,
      // the next manual save re-attempts the triple-write and heals it.
      let normalized = normalize_tags(tags)
      apply_meta(
        state,
        id,
        reply,
        fn(meta) {
          thread.ThreadMeta(
            ..meta,
            tags: normalized,
            tags_manual: normalized,
            tags_source: thread.ManualTags,
          )
        },
        fn() { state.store.set_tags(id, normalized) },
      )
    }

    SetArchived(id, archived, reply) ->
      // The archive cascade (bot-channels plan, #123) is PERSISTENCE-FIRST:
      // ONE idempotent recursive store update (archive.sql's CTE walking
      // parent_thread_id) is the authority — the registry must NOT inherit
      // the memory-first `write_through_or_log` habit here, because a
      // logged failure with memory updated anyway would hydrate back
      // ACTIVE after restart and the child would accept deliveries again.
      // On store success the registry syncs memory from the acknowledged
      // outcome (subtree metas — the apply_meta pattern — so the pane
      // badge and the `Channels` ask are correct immediately) and notifies
      // each LIVE child actor by bounded ask, so its own Send-refusal
      // state applies without a restart. No `thread.Stop` anywhere: the
      // no-cancel rule — an in-flight descendant turn is preserved (the
      // actor answers `SetArchived` promptly even MID-TURN), and a notify
      // failure means the actor is DOWN — the ordinary crash case, healed
      // by rehydration FROM THE STORE (the row is already written, so the
      // replacement actor is born archived), never an archive decision.
      case dict.has_key(state.threads, id) || dict.has_key(state.dormant, id) {
        False -> {
          process.send(reply, False)
          actor.continue(state)
        }
        True ->
          case
            !archived
            && { is_read_only(state, id) || has_archived_ancestor(state, id) }
          {
            // Invariants:
            // - A read_only thread (owning project was deleted) is permanently
            //   archived and cannot be restored (also enforced by unarchive.sql).
            // - An active channel must never sit under an archived parent.
            True -> {
              process.send(reply, False)
              actor.continue(state)
            }
            False -> {
              let subtree = channel_subtree(state, id)
              let write = case archived {
                True -> state.store.archive(id)
                False -> state.store.unarchive(id)
              }
              case write {
                Error(error) -> {
                  // The cascade aborts LOUDLY with memory untouched: both
                  // dicts still say active (or archived) — a consistent
                  // state. Retry re-runs the idempotent update; nothing
                  // hydrates archived behind the failed write.
                  log_store_error(
                    "archive cascade "
                      <> id
                      <> " ("
                      <> int.to_string(list.length(subtree))
                      <> " threads)",
                    error,
                  )
                  process.send(reply, False)
                  actor.continue(state)
                }
                Ok(_) -> {
                  let flip = fn(meta: thread.ThreadMeta) -> thread.ThreadMeta {
                    case archived {
                      True ->
                        thread.ThreadMeta(..meta, archived: True, pinned: False)
                      False ->
                        case meta.read_only {
                          True -> meta
                          False -> thread.ThreadMeta(..meta, archived: False)
                        }
                    }
                  }
                  let state =
                    list.fold(subtree, state, fn(state, sid) {
                      case dict.get(state.threads, sid) {
                        Ok(record) ->
                          State(
                            ..state,
                            threads: dict.insert(
                              state.threads,
                              sid,
                              Record(..record, meta: flip(record.meta)),
                            ),
                          )
                        Error(_) ->
                          case dict.get(state.dormant, sid) {
                            Ok(summary) ->
                              State(
                                ..state,
                                dormant: dict.insert(
                                  state.dormant,
                                  sid,
                                  store.StoredSummary(
                                    ..summary,
                                    meta: flip(summary.meta),
                                  ),
                                ),
                              )
                            // Written by the store but unknown here: a row
                            // another instance created — the acknowledged
                            // store write already governs it.
                            Error(_) -> state
                          }
                      }
                    })
                  // Notify every LIVE subtree member (bounded ask, the
                  // non-fatal manual-send pattern): the actor flips its own
                  // refusal flag. Records with a failed start or a queued
                  // DOWN are skipped — their subject is dead — and no
                  // liveness check closes the check→send window, so the
                  // send itself runs rescued (try_send_named, the provider
                  // adapter's discipline): a dying descendant is the
                  // tolerated skip, never a crashed registry. The
                  // rehydrated replacement reads its archived state from
                  // the store (born archived), closing the stale-Send
                  // window by construction. A live actor that simply
                  // answers slowly within the bound is tolerated the same
                  // way.
                  list.each(subtree, fn(sid) {
                    case dict.get(state.threads, sid) {
                      Ok(record) -> {
                        let reply_subject = process.new_subject()
                        case
                          try_send_named(
                            record.name,
                            thread.SetArchived(archived, reply_subject),
                          )
                        {
                          True ->
                            case process.receive(reply_subject, 5000) {
                              Ok(_) -> Nil
                              Error(_) ->
                                log.warn(
                                  "registry",
                                  "archive notify unreachable",
                                  [
                                    log.str("thread_id", sid),
                                  ],
                                )
                            }
                          False -> Nil
                        }
                      }
                      Error(_) -> Nil
                    }
                  })
                  process.send(reply, True)
                  actor.continue(state)
                }
              }
            }
          }
      }

    Delete(id, reply) -> {
      // The delete cascade (bot-channels plan, #123): hop chains make
      // channels of channels, and the store's FK deletes the whole
      // SUBTREE — so the registry's cleanup must be equally transitive:
      // a fixpoint walk over parent_thread_id (live + dormant), stopping
      // and demonitoring every live descendant, then dropping each one's
      // records and `dm` entries — not just direct children (a scan on
      // the deleted parent's id alone would orphan grandchild actors
      // whose rows are gone).
      let subtree = channel_subtree(state, id)
      let known =
        dict.has_key(state.threads, id) || dict.has_key(state.dormant, id)
      case known {
        False -> {
          process.send(reply, False)
          actor.continue(state)
        }
        True -> {
          // Hard delete in the store FIRST — the authority. On failure
          // the registry keeps the whole subtree (live actors, records,
          // dormant summaries, `dm` entries untouched): memory follows
          // the acknowledged outcome, the same persistence-first rule
          // as the archive cascade — a logged failure with memory
          // dropped anyway would resurrect the tree from hydration
          // while its actors are dead. Replying False maps to the
          // route's 404; the delete is idempotent, retry re-runs it.
          case state.store.delete_thread(id) {
            Error(error) -> {
              log_store_error("delete_thread " <> id, error)
              process.send(reply, False)
              actor.continue(state)
            }
            Ok(tombstoned) -> {
              // Stop + kill every LIVE member in the subtree. Ask `CancelTurn`
              // BEFORE `process.kill` so an active unlinked turn worker actually
              // receives its cancel signal and hands back its PID for disk GC
              // to await before removing directories and dropping tombstones.
              let #(worker_pids, uncertain_workers) =
                list.fold(subtree, #([], False), fn(acc, sid) {
                  let #(pids, uncertain) = acc
                  case dict.get(state.threads, sid) {
                    Ok(record) -> {
                      let _ = process.demonitor_process(record.monitor)
                      let #(next_pids, next_uncertain) = case
                        try_ask_cancel_turn(record.name)
                      {
                        Ok(Some(worker)) -> #([worker, ..pids], uncertain)
                        Ok(None) -> #(pids, uncertain)
                        Error(Nil) -> #(pids, True)
                      }
                      process.kill(record.pid)
                      #(next_pids, next_uncertain)
                    }
                    Error(_) -> acc
                  }
                })
              // Spawn guarded disk GC once cancelled workers have exited; if a
              // live actor failed to answer `CancelTurn` within the bound, keep
              // the tombstones for boot sweep rather than racing an unknown
              // worker.
              case uncertain_workers {
                True ->
                  log.warn(
                    "registry",
                    "deferring workspace cleanup to boot sweep: actor did not answer CancelTurn",
                    [log.str("thread_id", id)],
                  )
                False ->
                  workspace_gc.cleanup_async_after(
                    state.store,
                    tombstoned,
                    worker_pids,
                  )
              }
              process.send(reply, True)
              actor.continue(
                State(
                  ..state,
                  threads: drop_ids(state.threads, subtree),
                  dormant: drop_ids(state.dormant, subtree),
                  // Stale `dm` entries pointing at dropped channels (as
                  // sender or target) are dropped with the tree; any that
                  // slip through are tolerated anyway (the known-ness check
                  // repoints).
                  dm: dict.filter(state.dm, fn(key, thread_id) {
                    !list.contains(subtree, thread_id)
                    && !list.contains(subtree, key.0)
                  }),
                ),
              )
            }
          }
        }
      }
    }

    ScheduleDeleted(id, reply) -> {
      let scrub_meta = fn(meta: thread.ThreadMeta) -> thread.ThreadMeta {
        case meta.schedule_id {
          Some(sid) if sid == id -> thread.ThreadMeta(..meta, schedule_id: None)
          _ -> meta
        }
      }
      let threads =
        dict.map_values(state.threads, fn(_, record) {
          case record.meta.schedule_id {
            Some(sid) if sid == id ->
              Record(
                ..record,
                meta: thread.ThreadMeta(..record.meta, schedule_id: None),
                spec: thread.ThreadSpec(..record.spec, schedule_id: None),
              )
            _ -> record
          }
        })
      let dormant =
        dict.map_values(state.dormant, fn(_, summary) {
          store.StoredSummary(..summary, meta: scrub_meta(summary.meta))
        })
      process.send(reply, Nil)
      actor.continue(State(..state, threads: threads, dormant: dormant))
    }

    BotDeleted(id, reply) -> {
      // One guard over the shared meta (issue #75 shape): the
      // live-record half and the dormant-summary half differ only in
      // WHICH dict they write back to. Everything but the pointer is
      // preserved; a stale pointer would otherwise ride both summary
      // paths until the next rehydration (`bot_display`'s missing-name
      // fallback hides it in the UI, but GET /threads would still
      // report a dead id). bot_id rides no query but insert_thread, so
      // nothing can write the dead pointer back behind this scrub.
      let scrub = fn(meta: thread.ThreadMeta) -> thread.ThreadMeta {
        case meta.bot_id {
          Some(bot_id) if bot_id == id -> thread.ThreadMeta(..meta, bot_id: None)
          _ -> meta
        }
      }
      let scrub_record = fn(record: Record) {
        case record.meta.bot_id {
          Some(bot_id) if bot_id == id -> {
            let wrapped =
              call_context_toolset(
                state.projects_name,
                record.spec.toolset,
                record.id,
                None,
                record.meta.project_slug,
              )
            case record.start_error {
              None -> {
                let _ =
                  try_send_named(record.name, thread.UpdateToolset(wrapped))
                Nil
              }
              Some(_) -> Nil
            }
            Record(
              ..record,
              meta: thread.ThreadMeta(..record.meta, bot_id: None),
              spec: thread.ThreadSpec(..record.spec, toolset: wrapped),
            )
          }
          _ -> record
        }
      }
      let threads =
        state.threads
        |> dict.to_list
        |> list.map(fn(pair) {
          let #(id, record) = pair
          #(id, scrub_record(record))
        })
        |> dict.from_list
      let dormant =
        state.dormant
        |> dict.to_list
        |> list.map(fn(pair) {
          let #(id, summary) = pair
          #(id, store.StoredSummary(..summary, meta: scrub(summary.meta)))
        })
        |> dict.from_list
      process.send(reply, Nil)
      actor.continue(State(..state, threads: threads, dormant: dormant))
    }

    ProjectDeleted(slug, archived_thread_ids, reply) -> {
      // Persistence-first soft-delete already committed in Postgres (and
      // archived/locked every thread in the project + its channel subtrees,
      // clearing `workspace_id`). Sync in-memory live + dormant metadata,
      // notify live actors with `SetArchived(True)`, and cancel + collect
      // any in-flight turn worker PIDs so `project_registry` can wait for
      // them to exit before removing `projects/<slug>` from disk.
      let memory_matches =
        list.append(
          state.threads
            |> dict.values
            |> list.filter_map(fn(record) {
              case record.meta.project_slug == Some(slug) {
                True -> Ok(record.id)
                False -> Error(Nil)
              }
            }),
          state.dormant
            |> dict.values
            |> list.filter_map(fn(summary) {
              case summary.meta.project_slug == Some(slug) {
                True -> Ok(summary.id)
                False -> Error(Nil)
              }
            }),
        )
      let affected =
        list.append(archived_thread_ids, memory_matches)
        |> list.flat_map(fn(tid) { channel_subtree(state, tid) })
        |> list.unique
      let lock_meta = fn(meta: thread.ThreadMeta) -> thread.ThreadMeta {
        thread.ThreadMeta(
          ..meta,
          archived: True,
          pinned: False,
          read_only: True,
        )
      }
      let state =
        list.fold(affected, state, fn(acc, sid) {
          case dict.get(acc.threads, sid) {
            Ok(record) ->
              State(
                ..acc,
                threads: dict.insert(
                  acc.threads,
                  sid,
                  Record(
                    ..record,
                    meta: lock_meta(record.meta),
                    workspaces: None,
                  ),
                ),
              )
            Error(_) ->
              case dict.get(acc.dormant, sid) {
                Ok(summary) ->
                  State(
                    ..acc,
                    dormant: dict.insert(
                      acc.dormant,
                      sid,
                      store.StoredSummary(
                        ..summary,
                        meta: lock_meta(summary.meta),
                        workspaces: None,
                      ),
                    ),
                  )
                Error(_) -> acc
              }
          }
        })
      let #(worker_pids, uncertain_workers) =
        list.fold(affected, #([], False), fn(acc, sid) {
          let #(pids, uncertain) = acc
          case dict.get(state.threads, sid) {
            Ok(record) -> {
              let notify_reply = process.new_subject()
              case
                try_send_named(
                  record.name,
                  thread.SetArchived(True, notify_reply),
                )
              {
                True ->
                  case process.receive(notify_reply, 5000) {
                    Ok(_) -> Nil
                    Error(_) ->
                      log.warn(
                        "registry",
                        "project delete archive notify unreachable",
                        [log.str("thread_id", sid), log.str("slug", slug)],
                      )
                  }
                False -> Nil
              }
              case try_ask_cancel_turn(record.name) {
                Ok(Some(worker)) -> #([worker, ..pids], uncertain)
                Ok(None) -> #(pids, uncertain)
                Error(Nil) -> #(pids, True)
              }
            }
            Error(_) -> acc
          }
        })
      case uncertain_workers {
        True -> process.send(reply, Error(Nil))
        False -> process.send(reply, Ok(worker_pids))
      }
      actor.continue(state)
    }

    Channels(parent_id, reply) -> {
      // Every child channel of `parent_id` across live records + dormant
      // summaries (§8: answered from state — live: running + last-active
      // known via the same bounded `describe` the List arm uses;
      // dormant: idle). Sorted newest activity first — the pane's rows
      // read like the sidebar's.
      let live_infos =
        state.threads
        |> dict.values()
        |> list.filter(fn(record) {
          record.meta.parent_thread_id == option.Some(parent_id)
        })
        |> list.map(fn(record) {
          // The List arm's alive discipline: a thread killed a moment ago
          // may still be listed with its down message queued — skip the
          // describe ask rather than blocking the pane on a dead actor
          // (running reads False; the DOWN replacement re-derives).
          let #(running, last_commit_at) = case
            record.start_error,
            process.is_alive(record.pid)
          {
            None, True -> {
              let status = thread.describe(record.subject)
              #(status.streaming, status.last_commit_at)
            }
            _, _ -> #(False, 0)
          }
          ChannelInfo(
            thread_id: record.id,
            bot_id: record.meta.bot_id,
            bot_name: None,
            title: record.meta.title,
            running: running,
            archived: record.meta.archived,
            // Until the first commit, a channel's activity is its
            // creation (the same rule the sidebar summarise uses).
            last_active_s: case last_commit_at {
              0 -> record.meta.created_at
              committed -> committed
            },
          )
        })
      let dormant_infos =
        state.dormant
        |> dict.values()
        |> list.filter(fn(summary) {
          summary.meta.parent_thread_id == option.Some(parent_id)
        })
        |> list.map(fn(summary) {
          ChannelInfo(
            thread_id: summary.id,
            bot_id: summary.meta.bot_id,
            bot_name: None,
            title: summary.meta.title,
            running: False,
            archived: summary.meta.archived,
            last_active_s: summary.last_active_at,
          )
        })
      let infos =
        list.sort(list.append(live_infos, dormant_infos), fn(a, b) {
          int.compare(b.last_active_s, a.last_active_s)
        })
      // Bot names resolve through the EXISTING bounded bots ask (the
      // `sender_name_ask` handle — no new cross-registry edge, §8
      // holds), deduped per distinct bot id; a deleted bot leaves the
      // name unresolved (the pane falls back, P2).
      let names =
        list.fold(infos, dict.new(), fn(names, info) {
          case info.bot_id {
            Some(id) ->
              case dict.has_key(names, id) {
                True -> names
                False ->
                  dict.insert(
                    names,
                    id,
                    sender_name_ask(state.bots_name, id)
                      |> option.from_result,
                  )
              }
            None -> names
          }
        })
      let infos =
        list.map(infos, fn(info) {
          case info.bot_id {
            Some(id) ->
              ChannelInfo(
                ..info,
                bot_name: dict.get(names, id)
                  |> option.from_result
                  |> option.flatten,
              )
            None -> info
          }
        })
      process.send(reply, infos)
      actor.continue(state)
    }

    ChannelOf(id, reply) -> {
      // FROM STATE (§8): the boot load carries every thread — a live
      // record's meta or a dormant summary's meta. A hit whose meta has
      // NO parent is an ordinary thread (`Error(Nil)`); a miss is an
      // unknown id (`Error(Nil)` too — the caller treats both as "not a
      // channel"; a deleted channel's CASCADE parent is equally gone,
      // so no stale context can survive a delete). Direct dict lookups:
      // both maps are keyed by id — a scan would be O(live + dormant)
      // per pane open (the cubic PR review nit).
      let live = dict.get(state.threads, id)
      let dormant = dict.get(state.dormant, id)
      let answer = case live, dormant {
        Ok(record), _ ->
          case record.meta.parent_thread_id {
            Some(parent) ->
              Ok(ChannelContext(
                parent_id: parent,
                bot_id: record.meta.bot_id,
                title: record.meta.title,
                archived: record.meta.archived,
              ))
            None -> Error(Nil)
          }
        Error(_), Ok(summary) ->
          case summary.meta.parent_thread_id {
            Some(parent) ->
              Ok(ChannelContext(
                parent_id: parent,
                bot_id: summary.meta.bot_id,
                title: summary.meta.title,
                archived: summary.meta.archived,
              ))
            None -> Error(Nil)
          }
        Error(_), Error(_) -> Error(Nil)
      }
      process.send(reply, answer)
      actor.continue(state)
    }

    SummaryOf(id, reply) -> {
      // FROM STATE (§8) — the sibling of `ChannelOf` for the per-thread
      // HTTP routes: the sidebar projection hides channels, so `List`
      // cannot address one and `with_thread` must not lean on it. A live
      // record summarises through its actor (the List arm's describe
      // discipline: a thread killed a moment ago answers from its meta
      // rather than blocking on a dead subject); a dormant summary reads
      // its store snapshot. NO lazy start — `Get` owns that, and the
      // routes ask it before this, so an unknown id never reaches here
      // and a dormant one is already live.
      let answer = case dict.get(state.threads, id) {
        Ok(record) ->
          case record.start_error, process.is_alive(record.pid) {
            None, True -> Ok(summarise(record, thread.describe(record.subject)))
            _, _ -> Ok(meta_summary(record))
          }
        Error(_) ->
          case dict.get(state.dormant, id) {
            Ok(summary) -> Ok(stored_summary_as(summary))
            Error(_) -> Error(Nil)
          }
      }
      process.send(reply, answer)
      actor.continue(state)
    }

    Down(pid, monitor) -> {
      case find_by_pid(state.threads, pid) {
        None -> actor.continue(state)
        Some(record) -> {
          // Drop the stale monitor before restarting so a duplicate down
          // for the dead actor cannot loop the restart.
          let _ = process.demonitor_process(monitor)
          // Phase 2: a persisted thread's replacement rehydrates from the
          // store (its commits were persisted write-behind, in order,
          // before this DOWN was processed). If ANY hydration read fails,
          // keep the record unavailable (`start_error`) rather than
          // restarting from the empty initial `record.spec` — subsequent
          // accesses retry hydration via `retry_rehydrate`. Unpersisted
          // threads keep the Phase 1 empty-restart semantics.
          let maybe_spec = case record.persisted {
            True ->
              case rebuild_transcript(state, record.id) {
                Ok(#(transcript, roster, last_context_tokens)) ->
                  Ok(
                    thread.ThreadSpec(
                      ..record.spec,
                      transcript: transcript,
                      // The replacement is a hydrated restart: its first
                      // exchange predates the new actor, so it never
                      // attempts the utility-titles upgrade — and its
                      // roster re-derives from the persisted rows. The
                      // archived flag re-derives from the record's synced
                      // meta (bot-channels plan, #123): a thread archived
                      // while this actor was dying restarts born-archived.
                      roster: roster,
                      hydrated: True,
                      archived: record.meta.archived,
                      last_context_tokens: last_context_tokens,
                    ),
                  )
                Error(error) -> {
                  log_store_error("rehydrate " <> record.id, error)
                  Error(error)
                }
              }
            False -> Ok(record.spec)
          }
          case maybe_spec {
            Error(error) -> {
              let failed = Record(..record, start_error: Some(error))
              actor.continue(
                State(
                  ..state,
                  threads: dict.insert(state.threads, record.id, failed),
                ),
              )
            }
            Ok(spec) -> {
              let argument = ChildArgument(spec: spec, name: record.name)
              case restart(state.factory, argument) {
                Ok(started) -> {
                  let restarted =
                    Record(
                      ..record,
                      subject: started.data,
                      pid: started.pid,
                      monitor: process.monitor(started.pid),
                      start_error: None,
                    )
                  actor.continue(
                    State(
                      ..state,
                      threads: dict.insert(state.threads, record.id, restarted),
                    ),
                  )
                }
                Error(reason) -> {
                  // Keep the record so the failure is visible (HTTP 503) rather
                  // than silently dropping the thread.
                  let failed =
                    Record(..record, start_error: Some(string.inspect(reason)))
                  actor.continue(
                    State(
                      ..state,
                      threads: dict.insert(state.threads, record.id, failed),
                    ),
                  )
                }
              }
            }
          }
        }
      }
    }

    TagCorpus(reply) -> {
      // The reuse-vocabulary ask (§3.3): answered from registry state
      // alone — the registry never calls into a thread, so the worker's
      // ask cannot deadlock.
      process.send(reply, compute_tag_corpus(state.threads, state.dormant))
      actor.continue(state)
    }

    PluginsChanged(new_providers) -> {
      let next_state = handle_plugins_changed(state, new_providers)
      actor.continue(next_state)
    }

    McpChanged(new_foreign) -> {
      let next_state = handle_mcp_changed(state, new_foreign)
      actor.continue(next_state)
    }

    MonitorNoise -> actor.continue(state)

    // Create, Deliver, and RouteEnv cases are handled in `handle`
    // before delegating here.
    Create(..) | CreateWithToolset(..) | Deliver(..) | RouteEnv(..) ->
      actor.continue(state)
  }
}

// ---------------------------------------------------------------------------
// Phase 2: hydration, lazy start, write-through plumbing
// ---------------------------------------------------------------------------

/// The store's write-behind lane for one thread — the injected commit
/// hook. A closure over the seam and the id, exactly like the injected
/// turn runner: the thread module never learns about the registry or the
/// store.
fn commit_hook_for(persistence: Store, id: String) -> fn(Transcript) -> Nil {
  fn(transcript) { persistence.commit(id, transcript) }
}

/// Write-behind context-token watermark observer for one thread.
fn usage_hook_for(persistence: Store, id: String) -> fn(Int) -> Nil {
  fn(tokens) { persistence.set_last_context_tokens(id, tokens) }
}

/// Write-behind atomic compaction observer for one thread.
fn compaction_hook_for(
  persistence: Store,
  id: String,
) -> fn(Transcript, transcript.Compaction) -> Nil {
  fn(tr, checkpoint) { persistence.record_compaction(id, tr, checkpoint) }
}

/// The utility apply seam for one thread — the injected `UtilityApply`.
/// A closure over this actor's subject and the id (exactly like the
/// commit hook), performing the `UpgradeAutoTitle` ask with the parsed
/// title AND tags. It runs inside the unlinked utility WORKER process —
/// never the thread actor — so the ask cannot deadlock: the registry
/// answers it without ever calling back into a thread. The outcome's
/// fresh metadata (title + the merged display set) feeds the thread's
/// `MetaUpdated` broadcast.
fn utility_apply_for(
  registry: Subject(Msg),
  id: String,
) -> fn(String, List(String)) -> Result(thread.UtilityMeta, Nil) {
  fn(title, tags) {
    case upgrade_auto_title(registry, id, title, tags) {
      UpgradeApplied(title, tags) -> Ok(thread.UtilityMeta(title, tags))
      UpgradeRefused -> Error(Nil)
    }
  }
}

/// Rebuild a stored thread's transcript through the one construction
/// path: `transcript.new(model, system_prompt)` + `append_*` over the rows
/// in seq order. Returns the transcript AND the re-derived roster
/// (environments plan Phase 2b): the newest persisted roster row names
/// the CURRENT attached list, so a restart rebuilds the actor's roster
/// from the store instead of re-seeding `["workspace"]`. `[]` when the
/// thread has no roster row AND no workspace root (a plain, env-free
/// thread); an env thread with no prefix-matching row re-seeds the
/// constant `["workspace"]` (the legacy-fallback, see the `None` branch).
fn rebuild_transcript(
  state: State,
  id: String,
) -> Result(#(Transcript, List(String), Option(Int)), String) {
  rebuild_transcript_from_store(state.store, id)
}

fn rebuild_transcript_from_store(
  store_seam: store.Store,
  id: String,
) -> Result(#(Transcript, List(String), Option(Int)), String) {
  use stored <- result.try(store_seam.get_thread(id))
  use rows <- result.try(store_seam.load_messages(id))
  use compactions <- result.try(store_seam.load_compactions(id))
  let base_transcript =
    store.transcript_from_rows(stored.summary.model, stored.system_prompt, rows)
  let total = transcript.length(base_transcript)
  // Defensively validate stored compaction checkpoints against the hydrated
  // transcript length (and monotonicity): inconsistent rows are logged and
  // skipped rather than crashing hydration or producing invalid cutoffs.
  let transcript =
    list.fold(compactions, base_transcript, fn(acc, cp) {
      let prev_cutoff = case transcript.latest_compaction(acc) {
        Some(prev) -> prev.cutoff_index
        None -> 0
      }
      case
        cp.cutoff_index > 0
        && cp.cutoff_index <= total
        && cp.cutoff_index >= prev_cutoff
      {
        True -> transcript.apply_compaction(acc, cp)
        False -> {
          log.warn("registry", "ignoring inconsistent compaction checkpoint", [
            log.str("thread_id", id),
            log.int("cutoff_index", cp.cutoff_index),
            log.int("transcript_length", total),
            log.int("prev_cutoff", prev_cutoff),
          ])
          acc
        }
      }
    })
  let roster = case roster_from_rows(rows) {
    option.Some(list_) -> list_
    // No roster row matched. A plain env-free thread seeds `[]`; an env
    // thread whose persisted rows predate the Phase 2a tail-short line
    // (the Phase 1 `environment attached: "workspace"...` wording) has
    // no prefix-matching row but lived with the constant `["workspace"]`
    // roster — nothing could attach before 2a — so re-seed that
    // constant. This is the one place the fallback is provably exact.
    option.None ->
      case stored.summary.workspace_root {
        option.Some(_) -> workspace.attached_targets()
        option.None -> []
      }
  }
  Ok(#(transcript, roster, stored.summary.last_context_tokens))
}

/// Re-derive the live attached-target roster from persisted rows
/// (environments plan Phase 2b's hydration re-derivation): the NEWEST
/// roster row — a user-role row whose `author` sidecar is `system` and
/// whose content carries the roster-line prefix — names the CURRENT
/// full attached list, self-healing by design (every attach/detach
/// re-appends the whole list). Scan in seq order and keep the last
/// match, so the roster survives a restart even after nodes attached
/// mid-life. `None` when no prefix-matching row exists (a plain
/// env-free thread, or a pre-2a env thread whose creation row used the
/// Phase 1 wording) — the caller's fallback is workspace-root-keyed.
fn roster_from_rows(rows: List(store.MessageRow)) -> Option(List(String)) {
  rows
  |> list.fold(option.None, fn(acc, row) {
    case row {
      store.UserRow(content: content, author: Some("system"), ..) ->
        case string.starts_with(content, workspace.roster_prefix) {
          True -> workspace.roster_parse(content)
          False -> acc
        }
      _ -> acc
    }
  })
}

fn replay_read_only(
  store_seam: store.Store,
  id: String,
  visit: Int,
  sub: Subject(thread.ThreadEvent),
  context_window: Option(Int),
  replay: ReadOnlyReplay,
) -> Nil {
  let loaded = case replay {
    Rebuilt(tr, last_context_tokens) -> Ok(#(tr, last_context_tokens))
    LoadFromStore ->
      case rebuild_transcript_from_store(store_seam, id) {
        Ok(#(tr, _roster, last_context_tokens)) ->
          Ok(#(tr, last_context_tokens))
        Error(error) -> {
          log_store_error("read_only_replay " <> id, error)
          Error(Nil)
        }
      }
    NoReplay -> Error(Nil)
  }
  case loaded {
    Ok(#(tr, last_context_tokens)) -> {
      // Display-only estimate: tool resolution may be why lazy_start failed,
      // so `default_options()` (`tools: []`) is used when `last_context_tokens`
      // is absent, which slightly undercounts relative to a live tool envelope.
      let usage =
        thread.initial_usage(
          tr,
          transcript.default_options(),
          context_window,
          last_context_tokens,
          True,
        )
      thread.replay_transcript(
        id,
        visit,
        sub,
        transcript.model(tr),
        transcript.length(tr),
        [],
        usage,
        tr,
      )
    }
    Error(Nil) -> Nil
  }
}

fn resolve_for_get(state: State, id: String) -> Resolved {
  case dict.get(state.threads, id) {
    Ok(record) ->
      case record.start_error {
        Some(_) ->
          // A persisted thread whose rehydrating restart failed:
          // retry now rather than staying unavailable (the store may
          // have come back). Unpersisted ones stay Phase 1.
          case record.persisted {
            True -> retry_rehydrate(state, record)
            False -> Missing
          }
        None ->
          // A dead actor with its DOWN still queued passes the same
          // retry: a subject to a dead process is useless to every
          // caller (the routes ask it and would crash), and the
          // restart is exactly the failed-start machinery. The stale
          // Down for the OLD pid arrives later and misses the
          // replaced record (find_by_pid) — ignored.
          case process.is_alive(record.pid) {
            True -> Subject(record.subject)
            False ->
              case record.persisted {
                True -> retry_rehydrate(state, record)
                False -> Missing
              }
          }
      }
    Error(_) ->
      // Phase 2: a stored-but-not-live id lazily starts hydrated.
      case dict.get(state.dormant, id) {
        Ok(summary) -> lazy_start(state, summary)
        Error(_) -> Missing
      }
  }
}

/// Lazily start a dormant (stored-but-not-live) thread, hydrated from the
/// store. Replies through the returned state transition; unknown-store
/// failures keep the thread dormant (the next Get retries).
fn lazy_start(state: State, summary: StoredSummary) -> Resolved {
  // The dormant row pins its provider: resolve the endpoint by the
  // persisted id, exactly like create did. A provider that went away
  // (disabled, or its envelope no longer decrypts) keeps the thread
  // dormant rather than starting an actor that cannot stream — the same
  // Get later (e.g. after re-enabling) retries it.
  case state.resolve_provider(summary.provider_id) {
    Error(reason) -> {
      let #(log_reason, user_reason) = case reason {
        ProviderUnknown -> #(
          "unknown",
          "provider \"" <> summary.provider_id <> "\" is not configured",
        )
        ProviderDisabled -> #(
          "disabled",
          "provider \"" <> summary.provider_id <> "\" is disabled",
        )
        ProviderKeyUnavailable -> #(
          "key unavailable",
          "provider \""
            <> summary.provider_id
            <> "\" credentials are unavailable",
        )
      }
      log.warn("registry", "lazy_start failed", [
        log.str("thread_id", summary.id),
        log.str("provider_id", summary.provider_id),
        log.str("reason", log_reason),
      ])
      Failed(user_reason, summary.context_window, LoadFromStore)
    }
    Ok(endpoint) -> {
      // Filter out known compiled-in plugin tools and unmounted/disabled MCP
      // server tools (docs/plans/completed/plugin-config.md, Phases 2 & 4). Genuine
      // unknown plain tool names still fail hydration loudly.
      let effective_entries =
        filter_unavailable_entries(
          summary.toolset,
          state.providers,
          state.foreign,
        )
      case resolve_entries(state, effective_entries) {
        Error(reason) -> {
          log.warn("registry", "lazy_start failed", [
            log.str("thread_id", summary.id),
            log.str(
              "toolset",
              string.join(
                list.map(summary.toolset, fn(entry) { entry.name }),
                ",",
              ),
            ),
            log.str("reason", reason),
          ])
          Failed(reason, summary.context_window, LoadFromStore)
        }
        Ok(#(state, resolved)) -> {
          // The environment wrapper rides hydration (environments plan
          // Phase 1): the root comes from the THREAD ROW, never the
          // config — the frozen-endpoint property. A dormant env
          // thread rehydrates its handle even after NEXUS_WORKSPACE_ROOT
          // changed or was removed (its files stay where they were).
          let resolved = case summary.workspace_root {
            Some(root) ->
              env_toolset(
                resolved,
                summary.id,
                summary.meta.bot_id,
                state.bots_name,
                root,
                summary.workspaces,
                summary.workspace_net,
                summary.workspace_domains,
                summary.skills,
                state.store,
                state.self,
                state.cfg,
              )
            None -> resolved
          }
          // The delivery wrapper rides hydration too (bots P3c, #97): a
          // rehydrated bot thread must be able to send exactly like a
          // freshly created one — depth comes from the persisted sidecar,
          // so the counter survives the restart. The cache keeps the
          // unwrapped bundle; the wrap is per thread.
          let toolset = case summary.meta.bot_id {
            Some(bot_id) ->
              delivery_toolset(
                state.self,
                state.bots_name,
                resolved,
                summary.id,
                bot_id,
              )
            None -> resolved
          }
          let toolset =
            call_context_toolset(
              state.projects_name,
              toolset,
              summary.id,
              summary.meta.bot_id,
              summary.meta.project_slug,
            )
          let toolset = case summary.skills {
            [] -> toolset
            bindings ->
              skills_toolset(
                state.store,
                state.static_sources,
                state.cfg.skill_max_bytes,
                scripts_mount_for(
                  summary.workspace_root,
                  summary.workspaces,
                  state.cfg.workspace_sandbox,
                ),
                toolset,
                bindings,
              )
          }
          case rebuild_transcript(state, summary.id) {
            Error(error) -> {
              log_store_error("lazy_start " <> summary.id, error)
              Failed(
                "thread history could not be loaded",
                summary.context_window,
                NoReplay,
              )
            }
            Ok(#(transcript, roster, last_context_tokens)) -> {
              // The roster row persists AT INSERT (insert_thread's
              // roster CTE) and every attach/detach appends a fresh
              // one, so this rebuild — like the Down and retry paths —
              // re-derives the CURRENT attached list from the newest
              // row; no in-memory repair is needed or wanted here.
              let spec =
                thread.ThreadSpec(
                  id: summary.id,
                  cfg: state.cfg,
                  endpoint: endpoint,
                  toolset: toolset,
                  commit_hook: commit_hook_for(state.store, summary.id),
                  transcript: transcript,
                  hydrated: True,
                  roster: roster,
                  utility_apply: utility_apply_for(state.self, summary.id),
                  // Bot channels (bot-channels plan, #123): a rehydrated
                  // channel carries its parent link AND its stored
                  // archived flag — born archived from the row, so the
                  // archive cascade's no-stale-Send rule holds without
                  // any notify on the new actor.
                  parent_thread_id: summary.meta.parent_thread_id,
                  schedule_id: summary.meta.schedule_id,
                  archived: summary.meta.archived,
                  context_window: summary.context_window,
                  last_context_tokens: last_context_tokens,
                  usage_hook: usage_hook_for(state.store, summary.id),
                  compaction_hook: compaction_hook_for(state.store, summary.id),
                )
              let argument =
                ChildArgument(
                  spec: spec,
                  name: process.new_name("nexus_thread_" <> summary.id),
                )
              case restart(state.factory, argument) {
                Ok(started) -> {
                  let record =
                    Record(
                      id: summary.id,
                      provider_id: summary.provider_id,
                      model: summary.model,
                      subject: started.data,
                      pid: started.pid,
                      monitor: process.monitor(started.pid),
                      spec: spec,
                      name: argument.name,
                      start_error: None,
                      meta: summary.meta,
                      persisted: True,
                      entries: summary.toolset,
                      workspace_root: summary.workspace_root,
                      workspaces: summary.workspaces,
                      workspace_net: summary.workspace_net,
                      workspace_domains: summary.workspace_domains,
                      skills: summary.skills,
                    )
                  Started(
                    State(
                      ..state,
                      threads: dict.insert(state.threads, summary.id, record),
                      dormant: dict.delete(state.dormant, summary.id),
                    ),
                  )
                }
                Error(reason) -> {
                  log_store_error(
                    "lazy_start " <> summary.id,
                    string.inspect(reason),
                  )
                  Failed(
                    "thread actor failed to start",
                    summary.context_window,
                    Rebuilt(transcript, last_context_tokens),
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

/// Retry the rehydrating restart of a persisted thread whose last attempt
/// failed (its record carries `start_error`).
fn retry_rehydrate(state: State, record: Record) -> Resolved {
  case rebuild_transcript(state, record.id) {
    Error(error) -> {
      log_store_error("retry_rehydrate " <> record.id, error)
      Failed(
        "thread history could not be loaded",
        record.spec.context_window,
        NoReplay,
      )
    }
    Ok(#(transcript, roster, last_context_tokens)) -> {
      let spec =
        thread.ThreadSpec(
          ..record.spec,
          transcript: transcript,
          // Same rule as the Down replacement: a rehydrating restart
          // never attempts the utility-titles upgrade, and its roster
          // re-derives from the persisted rows. The archived flag
          // re-derives too (bot-channels plan, #123): the record's meta
          // is the registry's synced truth — a thread archived while
          // this actor was down restarts born-archived.
          roster: roster,
          hydrated: True,
          archived: record.meta.archived,
          last_context_tokens: last_context_tokens,
        )
      let argument = ChildArgument(spec: spec, name: record.name)
      case restart(state.factory, argument) {
        Ok(started) -> {
          let restarted =
            Record(
              ..record,
              subject: started.data,
              pid: started.pid,
              monitor: process.monitor(started.pid),
              start_error: None,
            )
          Started(
            State(
              ..state,
              threads: dict.insert(state.threads, record.id, restarted),
            ),
          )
        }
        Error(reason) -> {
          log_store_error(
            "retry_rehydrate " <> record.id,
            string.inspect(reason),
          )
          Failed(
            "thread actor failed to start",
            record.spec.context_window,
            Rebuilt(transcript, last_context_tokens),
          )
        }
      }
    }
  }
}

/// Apply `f` to the organizational metadata — of the live record or the
/// dormant summary, whichever holds the id (both carry the SAME
/// `thread.ThreadMeta`, issue #75, so ONE mutator serves both) — and
/// write the change through to the store. `False` when the id is
/// unknown.
fn apply_meta(
  state: State,
  id: String,
  reply: Subject(Bool),
  on_meta: fn(thread.ThreadMeta) -> thread.ThreadMeta,
  write_through: fn() -> Result(Nil, String),
) -> actor.Next(State, Msg) {
  let #(next, applied) = case dict.get(state.threads, id) {
    Ok(record) -> {
      write_through_or_log(id, write_through)
      #(
        State(
          ..state,
          threads: dict.insert(
            state.threads,
            id,
            Record(..record, meta: on_meta(record.meta)),
          ),
        ),
        True,
      )
    }
    Error(_) ->
      case dict.get(state.dormant, id) {
        Ok(summary) -> {
          write_through_or_log(id, write_through)
          #(
            State(
              ..state,
              dormant: dict.insert(
                state.dormant,
                id,
                store.StoredSummary(..summary, meta: on_meta(summary.meta)),
              ),
            ),
            True,
          )
        }
        Error(_) -> #(state, False)
      }
  }
  process.send(reply, applied)
  actor.continue(next)
}

/// Like `apply_meta`, but the mutator can refuse (e.g. pinning an archived
/// thread, auto-title with an existing title): a `None` result replies
/// `False` and mutates nothing. The mutators perform their own guarded
/// write-through.
fn apply_meta_guarded(
  state: State,
  id: String,
  reply: Subject(Bool),
  on_meta: fn(thread.ThreadMeta) -> Result(thread.ThreadMeta, Nil),
) -> actor.Next(State, Msg) {
  let #(next, applied) = case dict.get(state.threads, id) {
    Ok(record) ->
      case on_meta(record.meta) {
        Ok(meta) -> #(
          State(
            ..state,
            threads: dict.insert(
              state.threads,
              id,
              Record(..record, meta: meta),
            ),
          ),
          True,
        )
        Error(Nil) -> #(state, False)
      }
    Error(_) ->
      case dict.get(state.dormant, id) {
        Ok(summary) ->
          case on_meta(summary.meta) {
            Ok(meta) -> #(
              State(
                ..state,
                dormant: dict.insert(
                  state.dormant,
                  id,
                  store.StoredSummary(..summary, meta: meta),
                ),
              ),
              True,
            )
            Error(Nil) -> #(state, False)
          }
        Error(_) -> #(state, False)
      }
  }
  process.send(reply, applied)
  actor.continue(next)
}

fn write_through_or_log(id: String, write: fn() -> Result(Nil, String)) -> Nil {
  case write() {
    Ok(_) -> Nil
    Error(error) -> log_store_error("write-through " <> id, error)
  }
}

fn log_store_error(context: String, error: String) -> Nil {
  log.error("registry", "store operation failed", [
    log.str("context", context),
    log.str("error", error),
  ])
}

/// Tags are normalized on write through the ONE shared rule
/// (`nexus/thread/utility.normalize_tags`, utility-tags plan §3.1): trimmed,
/// lowercased, internal whitespace collapsed to kebab-case, empties
/// dropped, duplicates removed (first occurrence wins — insertion order
/// is display order), each tag truncated at 24 characters. Manual saves
/// and model tags share this rule, so the two can never drift apart.
fn normalize_tags(tags: List(String)) -> List(String) {
  utility.normalize_tags(tags)
}

// ---------------------------------------------------------------------------
// Tag corpus (utility-tags plan §3.3)
// ---------------------------------------------------------------------------

/// The frequency floor: a tag becomes reuse vocabulary once at least 2
/// threads carry it. A singleton tag is not yet vocabulary — it stays
/// out of Y, so one thread's fresh tag does not immediately promote
/// itself to a reuse candidate for the next.
const corpus_floor = 2

/// The corpus cap: top entries by thread count, ties broken
/// alphabetically — deterministic for a given registry state. With the
/// per-tag cap in `nexus/thread/utility` this bounds Y's corpus share at
/// 30 × 24 characters, whatever older rows contain.
const corpus_size = 30

/// The reuse vocabulary across every thread the registry knows — active
/// records plus dormant summaries (both hold their threads' display
/// tags in memory). Every candidate is normalized with the SAME rule as
/// manual and model tags BEFORE counting — `utility.normalize_tags` also
/// dedupes within a thread, so the floor counts THREADS, not mentions —
/// and counting pools case-insensitively (after normalization a legacy
/// `Work Notes` and a canonical `work-notes` are one entry; the display
/// sets themselves are never rewritten). Tags used by ≥ `corpus_floor`
/// threads survive, ordered by count descending, alphabetical tie-break,
/// capped at `corpus_size`.
fn compute_tag_corpus(
  threads: Dict(String, Record),
  dormant: Dict(String, StoredSummary),
) -> List(String) {
  let per_thread =
    list.append(
      list.map(dict.values(threads), fn(record) {
        utility.normalize_tags(record.meta.tags)
      }),
      list.map(dict.values(dormant), fn(summary) {
        utility.normalize_tags(summary.meta.tags)
      }),
    )
  let counts =
    list.fold(per_thread, dict.new(), fn(counts, tags) {
      list.fold(tags, counts, fn(counts, tag) {
        let count = case dict.get(counts, tag) {
          Ok(n) -> n + 1
          Error(_) -> 1
        }
        dict.insert(counts, tag, count)
      })
    })
  counts
  |> dict.to_list
  |> list.filter(fn(entry) { entry.1 >= corpus_floor })
  |> list.sort(fn(a, b) {
    case int.compare(b.1, a.1) {
      order.Eq -> string.compare(a.0, b.0)
      ord -> ord
    }
  })
  |> list.map(fn(entry) { entry.0 })
  |> list.take(corpus_size)
}

/// The corpus closure the real utility runner asks (§3.3): built from the
/// registry's NAME — it exists before the actor starts, so no subject
/// capture is needed at build time — and resolved to a subject at ask
/// time, from inside the utility WORKER. Exactly the `utility_apply_for`
/// ask pattern: the registry never blocks on itself.
fn tag_corpus_for(name: process.Name(Msg)) -> fn() -> List(String) {
  fn() { tag_corpus(process.named_subject(name)) }
}

/// Sidebar title from a first user message: collapse whitespace runs to
/// single spaces, trim, truncate (with an ellipsis) at 60 characters. No
/// LLM call — organizational metadata that lives beside the transcript and
/// never enters a request body. Shared by the HTTP send boundary and the
/// UI component's send effect (both are places that already hold the
/// outgoing text; message content never crosses thread→registry).
///
/// The shaping rule lives in `nexus/thread/utility.shape_title` — the SAME rule
/// caps a model-generated title, so the two can never drift apart.
pub fn title_from_first_message(text: String) -> String {
  utility.shape_title(text)
}

/// Sidebar order: pinned first, then most recently active first; ties break
/// newest-created first, then by ID — deterministic and stable.
fn compare_summaries(
  a: thread.ThreadSummary,
  b: thread.ThreadSummary,
) -> Order {
  case a.pinned, b.pinned {
    True, False -> Lt
    False, True -> Gt
    _, _ ->
      case int.compare(b.last_active_at, a.last_active_at) {
        Eq ->
          case int.compare(b.created_at, a.created_at) {
            Eq -> string.compare(a.id, b.id)
            ord -> ord
          }
        ord -> ord
      }
  }
}

fn summarise(
  record: Record,
  status: thread.ThreadStatus,
) -> thread.ThreadSummary {
  thread.ThreadSummary(
    id: record.id,
    provider_id: record.provider_id,
    model: record.model,
    title: record.meta.title,
    title_source: record.meta.title_source,
    pinned: record.meta.pinned,
    tags: record.meta.tags,
    archived: record.meta.archived,
    bot_id: record.meta.bot_id,
    project_slug: record.meta.project_slug,
    schedule_id: record.meta.schedule_id,
    read_only: record.meta.read_only,
    toolset: record.spec.toolset.names,
    skills: list.map(record.skills, fn(s) { s.name }),
    message_count: status.message_count,
    streaming: status.streaming,
    created_at: record.meta.created_at,
    // Until the first commit, a thread's activity is its creation.
    last_active_at: case status.last_commit_at {
      0 -> record.meta.created_at
      committed -> committed
    },
    metrics: status.metrics,
  )
}

/// A record's summary without its actor (the `SummaryOf` dead-actor
/// branch): the hydrated transcript is the best in-memory count,
/// streaming is False, metric history is in-memory only. Ordering falls
/// back to creation — the actor is gone, so nothing newer is knowable
/// here; the route asked `Get` first, which retried the restart.
fn meta_summary(record: Record) -> thread.ThreadSummary {
  thread.ThreadSummary(
    id: record.id,
    provider_id: record.provider_id,
    model: record.model,
    title: record.meta.title,
    title_source: record.meta.title_source,
    pinned: record.meta.pinned,
    tags: record.meta.tags,
    archived: record.meta.archived,
    bot_id: record.meta.bot_id,
    project_slug: record.meta.project_slug,
    schedule_id: record.meta.schedule_id,
    read_only: record.meta.read_only,
    toolset: record.spec.toolset.names,
    skills: list.map(record.skills, fn(s) { s.name }),
    message_count: transcript.messages(record.spec.transcript) |> list.length,
    streaming: False,
    created_at: record.meta.created_at,
    last_active_at: record.meta.created_at,
    metrics: [],
  )
}

/// A dormant thread's summary: stored metadata, never streaming, and
/// metrics empty by design (MetricSample history is in-memory only).
fn stored_summary_as(summary: StoredSummary) -> thread.ThreadSummary {
  thread.ThreadSummary(
    id: summary.id,
    provider_id: summary.provider_id,
    model: summary.model,
    title: summary.meta.title,
    title_source: summary.meta.title_source,
    pinned: summary.meta.pinned,
    tags: summary.meta.tags,
    archived: summary.meta.archived,
    bot_id: summary.meta.bot_id,
    project_slug: summary.meta.project_slug,
    schedule_id: summary.meta.schedule_id,
    read_only: summary.meta.read_only,
    toolset: list.map(summary.toolset, fn(entry) { entry.name }),
    skills: list.map(summary.skills, fn(s) { s.name }),
    message_count: summary.message_count,
    streaming: False,
    created_at: summary.meta.created_at,
    last_active_at: summary.last_active_at,
    metrics: [],
  )
}

fn find_by_pid(threads: Dict(String, Record), pid: Pid) -> Option(Record) {
  let found =
    threads
    |> dict.values()
    |> list.filter(fn(record: Record) { record.pid == pid })
    |> list.first
  case found {
    Ok(record) -> Some(record)
    Error(_) -> None
  }
}

/// Start a thread child, retrying once after a short pause. A killed
/// actor's registered name frees asynchronously, so the first attempt can
/// hit `already_started` even though the process is gone (M2 §9 restart
/// races). One retry keeps the loop bounded and the failure visible.
fn restart(
  factory: Factory,
  argument: ChildArgument,
) -> Result(actor.Started(Subject(thread.Msg)), actor.StartError) {
  // Rescue-wrapped (the ui_settings worker pattern): at teardown, a
  // thread actor's DOWN can reach this handler after the FACTORY has
  // begun shutting down — start_child then panics (an unregistered or
  // dying named target), which would take the whole registry actor
  // down long after the owning test ended. A crashed start ask is the
  // honest "start failed" this function already reports; the record
  // keeps its start_error and the registry lives.
  case
    rescue.rescue(fn() { factory_supervisor.start_child(factory, argument) })
  {
    Error(crash) -> Error(actor.InitFailed("factory ask crashed: " <> crash))
    Ok(Error(already_started)) -> {
      process.sleep(50)
      case
        rescue.rescue(fn() { factory_supervisor.start_child(factory, argument) })
      {
        Ok(Ok(started)) -> Ok(started)
        _ -> Error(already_started)
      }
      |> result.replace_error(already_started)
    }
    Ok(other) -> other
  }
}

// ---------------------------------------------------------------------------
// Bot-to-bot delivery (bots plan P3c, issue #97)
// ---------------------------------------------------------------------------

/// The ask budget shared by every ask on the delivery path — the tool's
/// worker-side asks (built below) and the send into the target thread —
/// the same 5s every other registry/thread ask in the repo uses.
const delivery_ask_timeout_ms = 5000

/// The env routing ask's budget: the worker-side ask into THIS registry
/// and the registry's forward into the thread actor (environments plan
/// Phase 2b-2). The thread side is a pure map lookup, so this bounds
/// only scheduling — but a wedged actor must answer the WORKER with an
/// honest timeout error, never a burned tool deadline.
const route_env_forward_timeout_ms = 5000

/// Handle one `Deliver` ask (always from the unlinked turn worker — the
/// `bot_message` tool's `Delivery.deliver` closure). Guards, in the
/// settled order: unknown target; self-addressing — any RESOLVED target
/// whose bot is the sender's own, refused BEFORE routing (a
/// name-addressed self-send would otherwise find-or-create a different,
/// idle A-thread; the busy guard alone only covers thread-id addressing
/// of the in-flight thread); archived target (refuse — archived is
/// quiescent); `allow_inbound` (#95 — a STORE read, never a
/// bot-registry call); hop depth; busy target (the target actor answers
/// immediately in both states — it never blocks on its own worker, so
/// this ask is bounded).
fn deliver_message(
  state: State,
  request: delivery.Request,
) -> #(State, delivery.Reply) {
  case thread_known(state, request.from_thread_id) {
    // The deleted-sender guard (CodeRabbit PR review on #137), FIRST
    // beside the archive guard: Delete stops the actor but an in-flight
    // turn worker can still deliver — its parent row is already gone
    // (the parent FK would refuse any create it triggered), so the
    // honest verdict is refusal, never a phantom channel behind a
    // Delivered reply. Dormant senders count as known (an orphaned
    // worker outliving a registry restart delivers to a rehydrating
    // thread normally).
    False -> #(state, delivery.Refused("sender thread is gone"))
    True ->
      case sender_archived(state, request.from_thread_id) {
        // The sender-side archive guard (bot-channels plan, #123),
        // FIRST in the chain: archive does not cancel turns, so a turn
        // already in flight when its parent was archived keeps running
        // and can still call `bot_message` — without this check
        // `create_dm` would open a BRAND-NEW ACTIVE channel under an
        // archived parent (existing channels refuse via their archived
        // rows; only the creation path could escape). In-memory: the
        // registry owns the sender's record — the worker's parent
        // thread is live by construction, so this costs nothing. A
        // refusal here can create nothing (it precedes find-or-create).
        True -> #(state, delivery.Refused("sender thread is archived"))
        False ->
          case classify_target(state, request.to) {
            MissingTarget(names) -> #(
              state,
              refused_unknown_target(request.to, names),
            )
            // A store outage during the bot-name lookup is not an "unknown
            // target" — the honest verdict names the failure so the sender can
            // retry instead of giving up on a target that may well exist
            // (cubic PR review).
            LookupUnavailable -> #(
              state,
              delivery.Refused("target lookup failed; try again"),
            )
            FoundBot(bot) ->
              case bot.id == request.from_bot_id {
                True -> #(state, delivery.Refused("self-addressed delivery"))
                False ->
                  // The name path pre-checks the gate and the hop count BEFORE
                  // find-or-create: a refused delivery must not leave a fresh,
                  // never-used DM thread behind. The resolved-thread path
                  // re-checks both below (idempotent — one store read extra at
                  // most), which is where the settled guard order lives.
                  case bot.allow_inbound {
                    False -> #(
                      state,
                      delivery.Refused(
                        "target does not accept inbound bot messages",
                      ),
                    )
                    True ->
                      case request.depth > state.cfg.max_bot_hops {
                        True -> #(
                          state,
                          delivery.Refused("max bot hops exceeded"),
                        )
                        False ->
                          case find_or_create_dm(state, request, bot) {
                            #(state, Ok(record)) ->
                              deliver_to_thread(state, request, record)
                            #(state, Error(reason)) -> #(
                              state,
                              delivery.Refused(reason),
                            )
                          }
                      }
                  }
              }
            FoundThread(state, record) ->
              case record.meta.bot_id {
                Some(bot_id) if bot_id == request.from_bot_id -> #(
                  state,
                  delivery.Refused("self-addressed delivery"),
                )
                _ -> deliver_to_thread(state, request, record)
              }
          }
      }
  }
}

/// What `to` resolved to. Thread ids win over bot names (the precise
/// channel); a bot literally named like a thread id is reachable by name
/// only while no thread owns that id — acceptable at personal scale.
/// `MissingTarget` carries the names the same table scan saw (#127) —
/// the refusal can name the available bots, so a mistyped or miscased
/// address self-corrects in one round trip.
type Target {
  MissingTarget(names: List(String))
  LookupUnavailable
  FoundBot(bot: store.StoredBot)
  FoundThread(state: State, record: Record)
}

fn classify_target(state: State, to: String) -> Target {
  case resolve_thread(state, to) {
    Ok(#(state, record)) -> FoundThread(state, record)
    Error(_) ->
      case find_bot_by_name(state, to) {
        BotFound(bot) -> FoundBot(bot)
        NoSuchBot(names) -> MissingTarget(names)
        LookupFailed -> LookupUnavailable
      }
  }
}

/// Resolve a thread id to a live record, lazily starting a dormant one
/// and retrying a failed restart — the same resolution the `Get` arm
/// performs, returning the state transition beside the record so the
/// delivery path can thread it through. `Error` = unknown or unstartable.
fn resolve_thread(state: State, id: String) -> Result(#(State, Record), Nil) {
  case dict.get(state.threads, id) {
    Ok(record) ->
      case record.start_error {
        Some(_) ->
          // Guard on `persisted` FIRST: case subjects evaluate eagerly,
          // and an unpersisted record must never reach the store — or
          // start a child the discarded state would orphan (the same
          // guard shape as the `Get` arm; cubic PR review).
          case record.persisted {
            True ->
              case retry_rehydrate(state, record) {
                Started(next) ->
                  case dict.get(next.threads, id) {
                    Ok(record) -> Ok(#(next, record))
                    Error(_) -> Error(Nil)
                  }
                _ -> Error(Nil)
              }
            False -> Error(Nil)
          }
        None -> Ok(#(state, record))
      }
    Error(_) ->
      case dict.get(state.dormant, id) {
        Ok(summary) ->
          case lazy_start(state, summary) {
            Started(next) ->
              case dict.get(next.threads, id) {
                Ok(record) -> Ok(#(next, record))
                Error(_) -> Error(Nil)
              }
            _ -> Error(Nil)
          }
        Error(_) -> Error(Nil)
      }
  }
}

/// Bot-name lookup — a STORE read (the whole bot table; a personal-scale
/// settings entity, the same shape the bot registry loads at boot), never
/// a bot-registry call (§8 no-cross-registry-edges). A store failure is
/// distinct from "no such bot": the caller must be able to tell a
/// transient outage from a genuinely unknown target.
///
/// Matching is exact-first, then case-insensitive (#127): names are
/// case-insensitively unique (`bot_name` on `lower(name)`), so at most
/// one bot can match the fallback — unambiguous by construction — and a
/// sender that mistypes the casing still reaches its target. A miss
/// carries the table's names (sorted, for a stable refusal roster).
type BotLookup {
  BotFound(bot: store.StoredBot)
  NoSuchBot(names: List(String))
  LookupFailed
}

fn find_bot_by_name(state: State, name: String) -> BotLookup {
  case state.store.list_bots() {
    Ok(bots) -> {
      let found = case list.find(bots, fn(bot) { bot.name == name }) {
        Ok(bot) -> Ok(bot)
        Error(_) -> {
          let lowered = string.lowercase(name)
          list.find(bots, fn(bot) { string.lowercase(bot.name) == lowered })
        }
      }
      case found {
        Ok(bot) -> BotFound(bot)
        Error(_) ->
          NoSuchBot(
            bots
            |> list.map(fn(bot) { bot.name })
            |> list.sort(string.compare),
          )
      }
    }
    Error(error) -> {
      log_store_error("deliver target lookup", error)
      LookupFailed
    }
  }
}

/// The unknown-target verdict (#127): the refusal names the bots the
/// lookup's table scan saw, so the sender can correct itself without a
/// discovery round trip. An empty table gets its own honest line (the
/// roster is empty because nobody exists, not because the target is
/// mistyped).
fn refused_unknown_target(to: String, names: List(String)) -> delivery.Reply {
  case names {
    [] -> delivery.Refused("unknown target: no bots exist yet")
    _ ->
      delivery.Refused(
        "unknown target \""
        <> to
        <> "\" — available bots: "
        <> string.join(list.map(names, tools.flatten_bot_name), ", "),
      )
  }
}

/// Name-addressed routing: the per (SENDER THREAD, target bot) channel
/// map (bot-channels plan, #123) — keyed by `request.from_thread_id`, not
/// the sender bot, so two parent threads running the same sender bot get
/// their OWN channels to a target (no pair-wide busy serialization, no
/// mongrel transcript). A hit resolves to a live record; a miss is
/// RE-DERIVED from the store (`find_channel`) before any creation — a
/// restart empties this map, and blind find-or-create would open a
/// duplicate channel behind the first post-restart delivery. A store
/// ERROR is never a miss: re-derivation refuses retryably instead.
/// Guard discipline as before: find-or-create runs only through
/// `start_new_thread` — the one creation path, no new frozen-value path;
/// the registry-side create performs no live model-alias validation (see
/// `nexus/thread/thread_create`'s module doc) and no network call runs inside
/// this actor (§8 — the registry answers from state + bounded asks only).
fn find_or_create_dm(
  state: State,
  request: delivery.Request,
  bot: store.StoredBot,
) -> #(State, Result(Record, String)) {
  case dict.get(state.dm, #(request.from_thread_id, bot.id)) {
    Ok(thread_id) -> {
      // Guards cannot call functions: resolve the known-ness first (see
      // the branches below).
      let known = thread_known(state, thread_id)
      case resolve_thread(state, thread_id) {
        Ok(#(state, record)) -> #(state, Ok(record))
        // Known to the registry (live or dormant) but unresolvable right
        // now — a failed restart/start: refuse and KEEP the map entry, so
        // the next delivery retries the SAME thread instead of opening a
        // duplicate DM behind a transient failure (cubic PR review).
        Error(_) if known -> #(state, Error("target thread unavailable"))
        // Absent from both dicts: the map entry is STALE — but the
        // store may still hold the row (for example one written by
        // another instance sharing the database). Drop the entry and
        // take the miss path: re-derivation delivers into a stored
        // channel, creates only when no row exists, and refuses
        // retryably on a store error — a blind create_dm here would
        // attempt a duplicate insert the unique index rejects (and
        // strand the delivery on an unpersisted thread). The arm is
        // live-map only: after a restart the map starts empty and
        // re-derivation answers first (CodeRabbit PR review on #137).
        Error(_) ->
          find_or_create_dm(
            State(
              ..state,
              dm: dict.delete(state.dm, #(request.from_thread_id, bot.id)),
            ),
            request,
            bot,
          )
      }
    }
    Error(_) ->
      // Map miss: re-derive (bot-channels plan, #123). The partial
      // unique index thread_channel makes the answer unambiguous.
      case state.store.find_channel(request.from_thread_id, bot.id) {
        Ok(Some(thread_id)) -> {
          // Hit: the channel already exists (pre-restart, or created by
          // a concurrent instance) — repoint the map and deliver into
          // it. A hit that cannot resolve is refused with the map-hit
          // discipline above and KEEPS the repoint: the row exists, so
          // creation is forbidden (it would violate the unique index);
          // the next delivery retries the SAME thread. (A deleted
          // channel cannot produce a hit — CASCADE removed its row.)
          let state =
            State(
              ..state,
              dm: dict.insert(
                state.dm,
                #(request.from_thread_id, bot.id),
                thread_id,
              ),
            )
          case resolve_thread(state, thread_id) {
            Ok(#(state, record)) -> #(state, Ok(record))
            Error(_) -> #(state, Error("target thread unavailable"))
          }
        }
        // No row: genuinely new pair — create, as the map-miss path
        // always has.
        Ok(None) -> create_dm(state, request, bot)
        // Store outage during re-derivation: refuse retryably, NEVER
        // fall through to creation — a transient outage must not
        // duplicate a channel that may well exist (the same honest
        // verdict as the bot-name lookup).
        Error(_) -> #(state, Error("target lookup failed; try again"))
      }
  }
}

/// True when the id still belongs to a record the registry knows — the
/// map-miss fallback may only replace an entry the registry has truly
/// forgotten (a delete), never one it merely failed to resolve.
fn thread_known(state: State, id: String) -> Bool {
  dict.has_key(state.threads, id) || dict.has_key(state.dormant, id)
}

/// The sender-side archive guard (bot-channels plan, #123): a delivery
/// may not ORIGINATE from an archived thread — archive does not cancel
/// turns, so the check rides the delivery path, not the loop. Pure
/// memory: the sender is the worker's parent thread, a record of this
/// registry. Unknown senders are refused upstream (the deleted-sender
/// guard — a worker whose parent was deleted mid-turn), so this only
/// ever answers for known records.
fn sender_archived(state: State, from_thread_id: String) -> Bool {
  case dict.get(state.threads, from_thread_id) {
    Ok(record) -> record.meta.archived
    // Dormant senders (the deleted-sender guard admits them — an
    // orphaned worker outliving a registry restart delivers to a
    // rehydrating thread) read the stored summary: its meta carries the
    // archived flag a restart must not drop, or an archived dormant
    // parent could open a BRAND-NEW ACTIVE channel (CodeRabbit PR
    // review on #137).
    Error(_) ->
      case dict.get(state.dormant, from_thread_id) {
        Ok(summary) -> summary.meta.archived
        Error(_) -> False
      }
  }
}

/// The channel subtree of `root` (bot-channels plan, #123): a fixpoint
/// walk over `parent_thread_id` across live records AND dormant
/// summaries — hop chains make channels of channels, so the archive
/// cascade and the delete cleanup must reach grandchildren too, exactly
/// like the SQL's recursive CTE / CASCADE. The root itself is included.
fn channel_subtree(state: State, root: String) -> List(String) {
  let children_of = fn(parent) {
    list.append(
      state.threads
        |> dict.values()
        |> list.filter_map(fn(record) {
          case record.meta.parent_thread_id {
            Some(id) if id == parent -> Ok(record.id)
            _ -> Error(Nil)
          }
        }),
      state.dormant
        |> dict.values()
        |> list.filter_map(fn(summary) {
          case summary.meta.parent_thread_id {
            Some(id) if id == parent -> Ok(summary.id)
            _ -> Error(Nil)
          }
        }),
    )
  }
  subtree_grow(children_of, [root], [root])
}

fn subtree_grow(
  children_of: fn(String) -> List(String),
  frontier: List(String),
  acc: List(String),
) -> List(String) {
  case frontier {
    [] -> acc
    [head, ..rest] -> {
      let fresh =
        children_of(head)
        |> list.filter(fn(id) { !list.contains(acc, id) })
      subtree_grow(
        children_of,
        list.append(rest, fresh),
        list.append(acc, fresh),
      )
    }
  }
}

/// True when `id` has any ancestor (via `parent_thread_id`) whose
/// metadata currently reads `archived: True` — across live records and
/// dormant summaries alike. Guards `SetArchived(id, False)` so a child
/// channel can never be restored into an active state underneath an
/// archived parent.
fn has_archived_ancestor(state: State, id: String) -> Bool {
  has_archived_ancestor_loop(state, id, [id])
}

fn has_archived_ancestor_loop(
  state: State,
  current: String,
  visited: List(String),
) -> Bool {
  let parent_id = case dict.get(state.threads, current) {
    Ok(record) -> record.meta.parent_thread_id
    Error(_) ->
      case dict.get(state.dormant, current) {
        Ok(summary) -> summary.meta.parent_thread_id
        Error(_) -> None
      }
  }
  case parent_id {
    None -> False
    Some(pid) ->
      case list.contains(visited, pid) {
        True -> False
        False -> {
          let parent_archived = case dict.get(state.threads, pid) {
            Ok(record) -> record.meta.archived
            Error(_) ->
              case dict.get(state.dormant, pid) {
                Ok(summary) -> summary.meta.archived
                // Fail closed when an ancestor is missing from registry state
                // (e.g. skipped during hydration) so unarchiving never bypasses
                // an unverified parent's archive state.
                Error(_) -> True
              }
          }
          case parent_archived {
            True -> True
            False -> has_archived_ancestor_loop(state, pid, [pid, ..visited])
          }
        }
      }
  }
}

fn is_read_only(state: State, id: String) -> Bool {
  case dict.get(state.threads, id) {
    Ok(record) -> record.meta.read_only
    Error(_) ->
      case dict.get(state.dormant, id) {
        Ok(summary) -> summary.meta.read_only
        Error(_) -> False
      }
  }
}

fn thread_project_slug(state: State, id: String) -> Option(String) {
  case dict.get(state.threads, id) {
    Ok(record) -> record.meta.project_slug
    Error(_) ->
      case dict.get(state.dormant, id) {
        Ok(summary) -> summary.meta.project_slug
        Error(_) -> None
      }
  }
}

fn drop_ids(
  dict_in: dict.Dict(String, v),
  ids: List(String),
) -> dict.Dict(String, v) {
  list.fold(ids, dict_in, fn(acc, id) { dict.delete(acc, id) })
}

fn create_dm(
  state: State,
  request: delivery.Request,
  bot: store.StoredBot,
) -> #(State, Result(Record, String)) {
  // Projects plan §2: a DM channel spawned from a project thread inherits
  // the parent's `project_slug`, shared `projects/<slug>` workspace, and
  // frozen project brief so collaborating bots share files and context.
  let inherited_project_slug =
    thread_project_slug(state, request.from_thread_id)
  let inherited_project_brief = case inherited_project_slug {
    None -> None
    Some(slug) -> project_brief_ask(state.projects_name, slug)
  }
  let requested =
    NewThread(
      provider_id: bot.provider_id,
      model: bot.model,
      system_prompt: bot.system_prompt,
      // The same bot-default transform a user-facing create-from-bot
      // gets: `None` (the live-template sentinel) resolves to the
      // default set plus `bot_message`.
      toolset: bot.tools,
      mcp_servers: bot.mcp_servers,
      bot_id: bot.id,
      // The channel identity (bot-channels plan, #123): hangs off the
      // ORIGINATING thread — the routing key this whole plan re-derives
      // — under the target bot's creation-time template, exactly as P3c
      // built them.
      parent_thread_id: Some(request.from_thread_id),
      project_slug: inherited_project_slug,
      project_brief: inherited_project_brief,
      schedule_id: None,
      // The deterministic channel title (bot-channels plan): the target
      // bot's name, set at insert — a channel's purpose is known at
      // creation, so no title economy (heuristic or model) ever runs on
      // it.
      title: bot.name,
      context_window: bot.context_window,
      workspace_mode: bot.workspace_mode,
      workspace_net: bot.workspace_net,
      workspace_domains: bot.workspace_domains,
      skill_mode: bot.skill_mode,
      skill_ids: bot.skill_ids,
    )
  case resolve_requested_skills(state, requested) {
    Error(reason) -> #(
      state,
      Error("target bot skills unavailable: " <> reason),
    )
    Ok(#(skill_bindings, skill_tier1)) ->
      case
        freeze_entries(
          state,
          effective_toolset_with_skills(
            state,
            requested,
            !list.is_empty(skill_bindings),
          ),
          requested.mcp_servers,
        )
      {
        Error(reason) -> #(
          state,
          Error("target bot toolset unavailable: " <> reason),
        )
        Ok(entries) ->
          case resolve_entries(state, entries) {
            Error(reason) -> #(
              state,
              Error("target bot toolset unavailable: " <> reason),
            )
            Ok(#(state, toolset)) ->
              case
                start_new_thread(
                  state,
                  requested,
                  toolset,
                  entries,
                  skill_bindings,
                  skill_tier1,
                )
              {
                #(state, Ok(record)) -> {
                  let state =
                    State(
                      ..state,
                      dm: dict.insert(
                        state.dm,
                        #(request.from_thread_id, bot.id),
                        record.id,
                      ),
                    )
                  #(state, Ok(record))
                }
                #(state, Error(_)) -> #(
                  state,
                  Error("target bot's thread could not be started"),
                )
              }
          }
      }
  }
}

/// The resolved-thread guards + the send. The model-visible identity
/// rides CONTENT only — one append-only user turn whose bytes carry the
/// `From <bot> (thread <id>):` prefix (the sender's CURRENT display name,
/// resolved ask-at-send; the sender's thread id, so the target can reply
/// by addressing it precisely). Bot targets whose frozen toolset
/// actually carries `bot_message` get an explicit reply instruction
/// appended: the prefix alone carries the address but not the PROTOCOL,
/// and a target that answers in plain text strands the reply in its own
/// thread — the sender is never notified (observed in the field as
/// one-way bot-to-bot messaging). The tool check matters: an explicit
/// bot toolset or a pre-P3c persisted snapshot can omit `bot_message`,
/// and the hint must never name a tool the target cannot call. Human
/// threads addressed by id keep the bare prefix. UI attribution rides
/// the display-only origin sidecar (`Send`'s author/depth, marked by
/// the target actor).
fn deliver_to_thread(
  state: State,
  request: delivery.Request,
  record: Record,
) -> #(State, delivery.Reply) {
  case record.meta.archived {
    True -> #(state, delivery.Refused("target thread is archived"))
    False ->
      case inbound_gate(state, record.meta.bot_id) {
        Error(reason) -> #(state, delivery.Refused(reason))
        Ok(Nil) ->
          // Hop guard: `depth` is this delivery's hop count (the
          // initiating user message's sidecar depth + 1 — a human send
          // reset it to 0, so the first bot turn delivers at depth 1).
          // Refusing at depth > max_bot_hops caps the chain at N
          // bot-to-bot hops, the inter-bot analogue of
          // `max_tool_iterations`.
          case request.depth > state.cfg.max_bot_hops {
            True -> #(state, delivery.Refused("max bot hops exceeded"))
            False -> {
              let prefix =
                "From "
                <> request.from_bot_name
                <> " (thread "
                <> request.from_thread_id
                <> "): "
                <> request.text
              let text = case
                record.meta.bot_id,
                list.contains(record.spec.toolset.names, "bot_message")
              {
                Some(_), True ->
                  prefix
                  <> "\n\n(reply via the bot_message tool with to \""
                  <> request.from_thread_id
                  <> "\" — a plain reply stays in this thread and never"
                  <> " reaches the sender)"
                _, _ -> prefix
              }
              // The ONE turn-machine path (`thread.Send`, bots P3b): no
              // parallel Deliver variant. The target replies immediately
              // in both states — idle: append + commit + spawn the
              // worker, then `Sent`; busy: `Busy` — it never blocks on
              // its own worker, so the ask is bounded. The ask itself is
              // a manual send + bounded receive on a subject THIS actor
              // owns (the same non-fatal pattern as the worker-side
              // asks): this is the first synchronous registry→thread
              // edge, and an `actor.call` would panic the registry on a
              // target that dies or stalls mid-ask — a refusal is the
              // honest verdict instead. (A timeout after the target
              // already took the line leaves it delivered — at-most-once
              // with a conservative receipt, the MVP's accepted
              // ambiguity.)
              let reply = process.new_subject()
              process.send(
                record.subject,
                thread.Send(
                  text,
                  Some(request.from_bot_name),
                  request.depth,
                  reply,
                ),
              )
              case process.receive(reply, delivery_ask_timeout_ms) {
                Ok(thread.Sent) -> #(state, delivery.Delivered(record.id))
                Ok(thread.Busy) -> #(state, delivery.Busy)
                // The actor-level refusal (bot-channels plan, #123):
                // unreachable through the guards above (archived targets
                // refuse in `deliver_to_thread` before any send) — but
                // the honest mapping if it ever surfaces (e.g. a notify
                // raced a concurrent archive): an ordinary tool refusal,
                // not a loop error.
                Ok(thread.Refused(reason)) -> #(state, delivery.Refused(reason))
                Error(Nil) -> #(
                  state,
                  delivery.Refused("target thread unavailable"),
                )
              }
            }
          }
      }
  }
}

/// The #95 inbound gate: a STORE read by the target thread's bot id —
/// never a bot-registry call (the same store-count/guard pattern as the
/// provider delete guard). A thread with no bot (a human thread
/// addressed by id) has no gate to read.
fn inbound_gate(state: State, bot_id: Option(String)) -> Result(Nil, String) {
  case bot_id {
    None -> Ok(Nil)
    Some(id) ->
      case state.store.get_bot(id) {
        Ok(bot) ->
          case bot.allow_inbound {
            True -> Ok(Nil)
            False -> Error("target does not accept inbound bot messages")
          }
        Error(_) -> Error("target bot is unavailable")
      }
  }
}

/// Wrap a toolset bundle's turn fn with THIS thread's environment
/// handle (environments plan Phase 1). The bundle stays cached
/// unwrapped (shared across threads of one toolset); the wrap is per
/// thread, closing over the FROZEN root, the thread id, and — Phase
/// 2b-2 — the REMOTE router closure: every non-`workspace` target an
/// env tool names is asked through THIS registry (`RouteEnv`) and
/// dispatched over the provider-protocol adapter executor against the
/// thread actor's execution map. Plain threads unwrap to `None`
/// inside their base runner call, and env tools on a handle-less
/// thread error honestly at run time.
fn env_toolset(
  toolset: thread.Toolset,
  thread_id: String,
  bot_id: Option(String),
  bots_name: process.Name(bot_registry.Msg),
  workspace_root: String,
  workspaces: Option(store.ThreadWorkspaces),
  fallback_net: bot.WorkspaceNet,
  fallback_domains: List(String),
  skill_bindings: List(skill.ThreadSkill),
  persistence: Store,
  registry: Subject(Msg),
  cfg: Config,
) -> thread.Toolset {
  let workspace_rel_path = option.map(workspaces, fn(ws) { ws.rel_path })
  let tmp_rel_path = option.then(workspaces, fn(ws) { ws.tmp_rel_path })
  let stage_skills = case workspaces, has_db_skill_bindings(skill_bindings) {
    Some(_), True -> {
      let deps =
        skill_stage.StageDeps(
          ensure_skill_workspace: persistence.ensure_skill_workspace,
          list_skill_files: persistence.list_skill_files,
          now: timing.wall_now_s,
        )
      Some(fn() {
        skill_stage.stage_thread_skills(
          deps,
          workspace_root,
          thread_id,
          skill_bindings,
        )
      })
    }
    _, _ -> None
  }
  let base = toolset.runner
  // Bind only the needed scalars outside `router` so the full `Config`
  // (including secrets and system prompt) is not captured into per-thread
  // closures or copied into codemode engine processes.
  let timeout_ms = cfg.env_timeout_ms
  let max_output_bytes = cfg.env_max_output_bytes
  let router: workspace.RemoteRouter = fn(target, tool, arguments, cancel) {
    case route_env_ask(registry, thread_id, target, cancel) {
      Ok(exec) ->
        tool_provider.run_remote(
          provider: exec.sub,
          owner: exec.pid,
          tool: tool,
          timeout_ms: timeout_ms,
          max_output_chars: max_output_bytes,
          cancel: cancel,
          ctx: tool_provider.empty_call_context(),
          arguments: arguments,
        )
      Error(reason) -> Error(reason)
    }
  }
  thread.Toolset(
    ..toolset,
    runner: fn(
      endpoint,
      tr,
      cancel,
      delivery,
      _environment,
      call_context,
      skills,
      on_event,
    ) {
      let #(live_net, live_domains) =
        workspace_net_ask(bots_name, bot_id, fallback_net, fallback_domains)
      let env_net = case live_net {
        bot.NetNone -> workspace.NetNone
        bot.NetProxy -> workspace.NetProxy
        bot.NetHost -> workspace.NetHost
      }
      base(
        endpoint,
        tr,
        cancel,
        delivery,
        Some(workspace.Environment(
          workspace_root: workspace_root,
          thread_id: thread_id,
          workspace_rel_path: workspace_rel_path,
          tmp_rel_path: tmp_rel_path,
          workspace_net: env_net,
          workspace_domains: live_domains,
          roster: workspace.attached_targets(),
          remote: Some(router),
          stage_skills: stage_skills,
        )),
        call_context,
        skills,
        on_event,
      )
    },
  )
}

fn has_db_skill_bindings(bindings: List(skill.ThreadSkill)) -> Bool {
  list.any(bindings, fn(b) {
    case b.binding {
      skill.DbBinding(Some(_)) -> True
      _ -> False
    }
  })
}

fn scripts_mount_for(
  workspace_root: Option(String),
  workspaces: Option(store.ThreadWorkspaces),
  sandbox: config.WorkspaceSandbox,
) -> Option(skill.ScriptsMount) {
  case workspace_root, workspaces {
    Some(_), Some(_) ->
      case sandbox {
        config.SandboxBwrap -> Some(skill.BwrapMounted)
        config.SandboxNono | config.SandboxNone ->
          Some(skill.PathPrefix("$NEXUS_SKILLS_DIR"))
      }
    _, _ -> None
  }
}

/// The thread's CURRENT workspace network policy, resolved live from
/// the bot registry at turn start (same `try_send_named` manual ask
/// pattern as `sender_name_ask`). Editing a bot's `workspace_net` or
/// `workspace_domains` therefore takes effect on the very next turn of
/// existing threads without forcing a new thread. Falls back to the
/// thread's stored creation-time snapshot when the bot was deleted
/// (`bot_id == None` or `Unknown`) or the bot registry is unreachable.
fn workspace_net_ask(
  bots_name: process.Name(bot_registry.Msg),
  bot_id: Option(String),
  fallback_net: bot.WorkspaceNet,
  fallback_domains: List(String),
) -> #(bot.WorkspaceNet, List(String)) {
  case bot_id {
    None -> #(fallback_net, fallback_domains)
    Some(id) -> {
      let reply = process.new_subject()
      case try_send_named(bots_name, bot_registry.Get(id, reply)) {
        False -> #(fallback_net, fallback_domains)
        True ->
          case process.receive(reply, delivery_ask_timeout_ms) {
            Ok(Ok(row)) -> #(row.workspace_net, row.workspace_domains)
            _ -> #(fallback_net, fallback_domains)
          }
      }
    }
  }
}

/// The `RouteEnv` ask, built for the turn worker (environments plan
/// Phase 2b-2): a worker-OWNED reply subject with a manual send +
/// bounded select — the `deliver_ask` ask shape (`process.receive` is
/// only legal on a subject the calling process created, and this
/// closure only ever runs inside the per-turn worker) — with one
/// hardening over it (cubic review): the select also races the TURN'S
/// CANCEL subject, so a Stop while the ask is stalled answers
/// "cancelled" at once instead of burning the fixed 5s budget before
/// the tool deadline even starts. On the cancel path the one-shot Nil
/// is RE-SIGNALLED (the codemode rule: an interruptible executor must
/// put it back for the loop's LAST-call path). A slow or dead registry
/// is a retryable tool error, never an `actor.call` panic.
fn route_env_ask(
  registry: Subject(Msg),
  thread_id: String,
  target: String,
  cancel: Subject(Nil),
) -> Result(thread.EnvExec, String) {
  let reply = process.new_subject()
  process.send(registry, RouteEnv(thread_id, target, reply))
  let selector =
    process.new_selector()
    |> process.select_map(reply, RouteReply)
    |> process.select_map(cancel, fn(_) { RouteCancelled })
  case process.selector_receive(selector, route_env_forward_timeout_ms) {
    Ok(RouteReply(outcome)) -> outcome
    Ok(RouteCancelled) -> {
      process.send(cancel, Nil)
      Error("cancelled")
    }
    Error(Nil) -> Error("environment routing ask timed out")
  }
}

/// The routing ask's select messages (see `route_env_ask`).
type RouteAskMsg {
  RouteReply(Result(thread.EnvExec, String))
  RouteCancelled
}

/// Wrap a toolset bundle's turn fn with THIS thread's delivery identity
/// (bots P3c, #97). The bundle itself stays cached by name tuple and
/// shared across the bot's threads — the wrap is per thread, applied at
/// create/hydrate, closing over the thread id + bot id and the two ask
/// closures. Depth is computed per turn from the initiating user
/// message's sidecar depth + 1 (a human send resets to 0): persisted
/// data, so the counter survives restarts. The ignored `delivery`
/// parameter is always `None` here — the base bundle runner receives the
/// wrapper-built context instead.
/// Take `registry` and `bots_name` directly — NEVER `state: State`:
/// capturing `State` in the runner closure retains every prior thread's
/// `Record` (and its own captured `State`), forming a DAG whose flattened
/// size grows exponentially with thread count and blows past codemode's
/// `max_heap_size` when BEAM copies `hosts` into the engine child.
fn delivery_toolset(
  registry: Subject(Msg),
  bots_name: process.Name(bot_registry.Msg),
  toolset: thread.Toolset,
  thread_id: String,
  bot_id: String,
) -> thread.Toolset {
  let base = toolset.runner
  let deliver = fn(request) { deliver_ask(registry, request) }
  let sender_name = fn() { sender_name_ask(bots_name, bot_id) }
  let list_bots = fn() { list_bots_ask(bots_name) }
  thread.Toolset(
    ..toolset,
    runner: fn(
      endpoint,
      tr,
      cancel,
      _delivery,
      environment,
      call_context,
      skills,
      on_event,
    ) {
      let ctx =
        delivery.Delivery(
          thread_id: thread_id,
          bot_id: bot_id,
          depth: initiating_depth(tr) + 1,
          deliver: deliver,
          sender_name: sender_name,
          list_bots: list_bots,
        )
      base(
        endpoint,
        tr,
        cancel,
        Some(ctx),
        environment,
        call_context,
        skills,
        on_event,
      )
    },
  )
}

/// Wrap a toolset bundle's turn fn with THIS thread's trusted-side
/// `CallContext` (`docs/plans/projects.md` §4). Resolves the project's
/// current display `name` from `project_registry` at turn start (falling
/// back to `slug` if the project registry is absent or unreachable so the
/// immutable partition key is never lost). Take `projects_name` directly —
/// NEVER `state: State` (same closure-DAG rule as `delivery_toolset`).
fn call_context_toolset(
  projects_name: Option(process.Name(project_registry.Msg)),
  toolset: thread.Toolset,
  thread_id: String,
  bot_id: Option(String),
  project_slug: Option(String),
) -> thread.Toolset {
  let base = toolset.runner
  thread.Toolset(
    ..toolset,
    runner: fn(
      endpoint,
      tr,
      cancel,
      delivery,
      environment,
      incoming: tool_provider.CallContext,
      skills,
      on_event,
    ) {
      let ctx = case incoming.thread_id {
        // Already populated by an outer `call_context_toolset` re-wrap (e.g.
        // `BotDeleted` scrubbing `bot_id` on a live actor): preserve it.
        Some(_) -> incoming
        None ->
          tool_provider.CallContext(
            project: project_context_ask(projects_name, project_slug),
            thread_id: Some(thread_id),
            bot_id: bot_id,
          )
      }
      base(endpoint, tr, cancel, delivery, environment, ctx, skills, on_event)
    },
  )
}

/// Wrap a toolset bundle's turn fn with THIS thread's frozen `SkillLoader`
/// (`docs/plans/skills.md`, Phase 1). Closes over `store.get_skill`,
/// `static_sources`, `max_bytes`, and the thread's frozen `bindings` — NEVER
/// `state: State` (same closure-DAG rule as `delivery_toolset`).
fn skills_toolset(
  persistence: Store,
  static_sources: List(skill.SkillSource),
  max_bytes: Int,
  scripts_mount: Option(skill.ScriptsMount),
  toolset: thread.Toolset,
  bindings: List(skill.ThreadSkill),
) -> thread.Toolset {
  let base = toolset.runner
  let loader =
    skill.build_loader_with_staging(
      bindings,
      skill.DbSkillReader(
        get_skill: persistence.get_skill,
        list_file_paths: persistence.list_skill_file_paths,
        get_file: persistence.get_skill_file,
      ),
      static_sources,
      max_bytes,
      scripts_mount,
    )
  thread.Toolset(
    ..toolset,
    runner: fn(
      endpoint,
      tr,
      cancel,
      delivery,
      environment,
      call_context,
      _skills,
      on_event,
    ) {
      base(
        endpoint,
        tr,
        cancel,
        delivery,
        environment,
        call_context,
        Some(loader),
        on_event,
      )
    },
  )
}

fn project_context_ask(
  projects_name: Option(process.Name(project_registry.Msg)),
  project_slug: Option(String),
) -> Option(tool_provider.ProjectContext) {
  case project_slug {
    None -> None
    Some(slug) -> {
      let name = case projects_name {
        None -> slug
        Some(reg_name) -> {
          let reply = process.new_subject()
          case try_send_named(reg_name, project_registry.Get(slug, reply)) {
            False -> slug
            True ->
              case process.receive(reply, delivery_ask_timeout_ms) {
                Ok(Ok(proj)) -> proj.name
                _ -> slug
              }
          }
        }
      }
      Some(tool_provider.ProjectContext(slug: slug, name: name))
    }
  }
}

/// The initiating user message's sidecar depth: the LAST user message's
/// `Origin.depth`, 0 when it has none (a human send — `mark_origin`
/// records nothing for the human case) or when no user message exists.
fn initiating_depth(tr: Transcript) -> Int {
  let messages = transcript.messages(tr)
  last_user_depth(tr, list.length(messages) - 1, list.reverse(messages))
}

/// Newest-first walk over the chronological message list (reversed above):
/// the head is the transcript's LAST message at `index`, each step moves
/// one chronological slot back.
fn last_user_depth(
  tr: Transcript,
  index: Int,
  newest_first: List(chat.ChatMessage),
) -> Int {
  case newest_first {
    [] -> 0
    [chat.UserMessage(..), ..rest] ->
      case transcript.origin_at(tr, index) {
        // A system-authored roster row (env attach/detach, environments
        // plan 2b) is transcript STATUS, not an initiating message: skip
        // it — a row can land AFTER the initiating bot message (e.g. queued
        // mid-turn and drained while an overflow recovery runs before the
        // retry), and resolving it would reset the delivery depth to 1 and
        // silently bypass the bot-hop guard (CodeRabbit PR review).
        Some(transcript.Origin("system", _)) ->
          last_user_depth(tr, index - 1, rest)
        Some(transcript.Origin(_, depth)) -> depth
        None -> 0
      }
    [_, ..rest] -> last_user_depth(tr, index - 1, rest)
  }
}

/// The `Deliver` ask, built for the turn worker: a worker-OWNED reply
/// subject with a manual send + bounded receive — `process.receive` is
/// only legal on a subject the calling process created (the known Gleam
/// pitfall), and this closure only ever runs inside the unlinked turn
/// worker. The manual pattern keeps a slow or dead registry a retryable
/// tool error (`Error`) instead of an `actor.call` panic killing the
/// turn. Guard verdicts arrive as `Ok(Reply)`.
fn deliver_ask(
  registry: Subject(Msg),
  request: delivery.Request,
) -> Result(delivery.Reply, String) {
  let reply = process.new_subject()
  process.send(registry, Deliver(request, reply))
  case process.receive(reply, delivery_ask_timeout_ms) {
    Ok(outcome) -> Ok(outcome)
    Error(Nil) -> Error("delivery ask timed out")
  }
}

/// The sender's CURRENT display name, asked at send time from the bot
/// registry (same manual ask pattern as `deliver_ask`; the registry
/// answers from boot-loaded state). `Error` = the sender bot was deleted
/// (`thread.bot_id` went NULL via `ON DELETE SET NULL`, so a hydrated
/// thread of a deleted bot builds no working identity) or the ask timed
/// out — an honest tool error either way.
fn sender_name_ask(
  bots_name: process.Name(bot_registry.Msg),
  bot_id: String,
) -> Result(String, Nil) {
  // The bot registry may be mid-restart: a send to an unregistered
  // name panics the caller — from the channels arm, THIS registry —
  // and no liveness check closes the check→send window. try_send_named
  // resolves the owner and rescues the send: none or gone is the same
  // honest verdict as a timeout (the pane falls back, the delivery
  // errors) and it arrives instantly instead of after the full bound
  // (CodeRabbit PR review on #137).
  let reply = process.new_subject()
  case try_send_named(bots_name, bot_registry.Get(bot_id, reply)) {
    False -> Error(Nil)
    True ->
      case process.receive(reply, delivery_ask_timeout_ms) {
        Ok(Ok(bot)) -> Ok(bot.name)
        _ -> Error(Nil)
      }
  }
}

/// The bot table for the `list_bots` tool (#127), asked from the bot
/// registry (same manual ask pattern as `sender_name_ask`; the registry
/// answers from boot-loaded state, name-sorted by its `List` arm).
/// `Error` = the registry is down or the ask timed out — an honest tool
/// error either way. Rows render as plain listings (the leaf
/// `delivery.BotListing`), never raw `StoredBot`s — prompts and system
/// texts stay OUT of the tool receipt.
fn list_bots_ask(
  bots_name: process.Name(bot_registry.Msg),
) -> Result(List(delivery.BotListing), Nil) {
  let reply = process.new_subject()
  case try_send_named(bots_name, bot_registry.List(reply)) {
    False -> Error(Nil)
    True ->
      case process.receive(reply, delivery_ask_timeout_ms) {
        Ok(Ok(rows)) ->
          Ok(
            list.map(rows, fn(row) {
              delivery.BotListing(
                name: row.name,
                bot_id: row.id,
                allow_inbound: row.allow_inbound,
              )
            }),
          )
        _ -> Error(Nil)
      }
  }
}

/// A best-effort send to a NAMED subject's owner — the provider
/// adapter's `try_send` discipline, for name-resolved targets. The
/// pinned `process.send` on a NamedSubject is `let assert Ok(pid) =
/// named(name)`: it badargs on an unregistered name, and an actor that
/// dies between an owner check and the send unregisters itself in that
/// window, so no liveness check makes the plain send safe. Resolving
/// the owner (an instant `False` for a name nobody holds) and running
/// the send under the catch-all turns every failure shape into "best
/// not sent".
/// Ask a live thread actor to cancel its in-flight turn and return the active
/// worker's PID (if any). Returns `Ok(None)` when no process owns the name
/// (already dead / failed start) or when the thread is idle; `Error(Nil)` if a
/// live actor did not answer within the bounded timeout.
fn try_ask_cancel_turn(
  to: process.Name(thread.Msg),
) -> Result(Option(Pid), Nil) {
  let reply = process.new_subject()
  case try_send_named(to, thread.CancelTurn(reply)) {
    False -> Ok(None)
    True -> process.receive(reply, 500)
  }
}

fn try_send_named(to: process.Name(msg), msg: msg) -> Bool {
  case process.named(to) {
    Error(_) -> False
    Ok(_) ->
      rescue.rescue(fn() { process.send(process.named_subject(to), msg) })
      |> result.is_ok
  }
}

/// Best-effort bounded ask to `project_registry` for a project's formatted
/// brief section (`docs/plans/projects.md` §2). Used by `create_dm` so a
/// spawned DM channel freezes the same project brief as its parent thread.
fn project_brief_ask(
  projects_name: Option(process.Name(project_registry.Msg)),
  slug: String,
) -> Option(String) {
  case projects_name {
    None -> None
    Some(name) -> {
      let reply = process.new_subject()
      case try_send_named(name, project_registry.Get(slug, reply)) {
        False -> None
        True ->
          case process.receive(reply, delivery_ask_timeout_ms) {
            Ok(Ok(proj)) -> project.format_brief(proj)
            _ -> None
          }
      }
    }
  }
}

/// Bounded notification from `project_registry` after a persistence-first
/// project soft-delete commits (`docs/plans/projects.md`, Phase 2).
/// Syncs live + dormant thread metadata, notifies live actors with
/// `SetArchived(True)`, and cancels/collects in-flight turn worker PIDs.
/// Returns `Error(Nil)` if `thread_registry` is unavailable or any live
/// affected actor timed out on `CancelTurn` (deferring workspace disk GC
/// to the boot sweep).
pub fn notify_project_deleted(
  name: process.Name(Msg),
  slug: String,
  archived_thread_ids: List(String),
) -> Result(List(Pid), Nil) {
  let reply = process.new_subject()
  case try_send_named(name, ProjectDeleted(slug, archived_thread_ids, reply)) {
    False -> Error(Nil)
    True ->
      case process.receive(reply, 10_000) {
        Ok(result) -> result
        Error(_) -> Error(Nil)
      }
  }
}

/// Direct subject variant of `notify_project_deleted` (for offline tests).
pub fn project_deleted(
  registry: Subject(Msg),
  slug: String,
  archived_thread_ids: List(String),
) -> Result(List(Pid), Nil) {
  actor.call(registry, 10_000, fn(reply) {
    ProjectDeleted(slug, archived_thread_ids, reply)
  })
}

/// Fire-and-forget notification from `plugin_registry` when the enabled
/// `ProviderTable` changes. Rescued named send so a stopped or restarting
/// `thread_registry` never crashes `plugin_registry`.
pub fn notify_plugins_changed(
  name: process.Name(Msg),
  providers: tools.ProviderTable,
) -> Nil {
  let _ = try_send_named(name, PluginsChanged(providers))
  Nil
}

/// Direct subject variant of `notify_plugins_changed` (for offline tests).
pub fn refresh_plugins(
  registry: Subject(Msg),
  providers: tools.ProviderTable,
) -> Nil {
  process.send(registry, PluginsChanged(providers))
}

/// Fire-and-forget notification from `mcp_registry` when the mounted
/// `ForeignServer` map changes. Rescued named send so a stopped or restarting
/// `thread_registry` never crashes `mcp_registry`.
pub fn notify_mcp_changed(
  name: process.Name(Msg),
  foreign: Dict(String, tools.ForeignServer),
) -> Nil {
  let _ = try_send_named(name, McpChanged(foreign))
  Nil
}

/// Direct subject variant of `notify_mcp_changed` (for offline tests).
pub fn refresh_mcp(
  registry: Subject(Msg),
  foreign: Dict(String, tools.ForeignServer),
) -> Nil {
  process.send(registry, McpChanged(foreign))
}

fn filter_unavailable_entries(
  entries: List(tools.ToolsetEntry),
  providers: tools.ProviderTable,
  foreign: Dict(String, tools.ForeignServer),
) -> List(tools.ToolsetEntry) {
  list.filter(entries, fn(entry) {
    case entry.schema_json {
      Some(_) ->
        case tool_provider.split(entry.name) {
          Ok(#(server, _)) -> dict.has_key(foreign, server)
          Error(Nil) -> False
        }
      None ->
        case dict.has_key(providers, entry.name) {
          True -> True
          False -> !plugin.is_compiled_plugin_tool(entry.name)
        }
    }
  })
}

fn handle_plugins_changed(
  state: State,
  new_providers: tools.ProviderTable,
) -> State {
  // Drop cached bundles that mention any compiled-in plugin tool so they
  // rebuild against the new ProviderTable on demand.
  let kept_toolsets =
    dict.filter(state.toolsets, fn(entries, _toolset) {
      !list.any(entries, fn(entry) {
        plugin.is_compiled_plugin_tool(entry.name)
      })
    })
  let state = State(..state, providers: new_providers, toolsets: kept_toolsets)
  refresh_live_threads(state, fn(entries) {
    list.any(entries, fn(entry) { plugin.is_compiled_plugin_tool(entry.name) })
  })
}

fn handle_mcp_changed(
  state: State,
  new_foreign: Dict(String, tools.ForeignServer),
) -> State {
  // Drop cached bundles that mention any frozen MCP/foreign tool so they
  // rebuild against the new ForeignServer map on demand.
  let kept_toolsets =
    dict.filter(state.toolsets, fn(entries, _toolset) {
      !list.any(entries, fn(entry) { option.is_some(entry.schema_json) })
    })
  let state = State(..state, foreign: new_foreign, toolsets: kept_toolsets)
  refresh_live_threads(state, fn(entries) {
    list.any(entries, fn(entry) { option.is_some(entry.schema_json) })
  })
}

fn refresh_live_threads(
  state: State,
  affected: fn(List(tools.ToolsetEntry)) -> Bool,
) -> State {
  list.fold(dict.to_list(state.threads), state, fn(acc, pair) {
    let #(id, record) = pair
    case affected(record.entries) {
      False -> acc
      True -> {
        let effective =
          filter_unavailable_entries(record.entries, acc.providers, acc.foreign)
        case resolve_entries(acc, effective) {
          Error(reason) -> {
            log.error("registry", "live toolset refresh failed", [
              log.str("thread_id", id),
              log.str("reason", reason),
            ])
            acc
          }
          Ok(#(acc, base_toolset)) -> {
            let wrapped = case record.workspace_root, record.persisted {
              Some(root), True ->
                env_toolset(
                  base_toolset,
                  record.id,
                  record.meta.bot_id,
                  acc.bots_name,
                  root,
                  record.workspaces,
                  record.workspace_net,
                  record.workspace_domains,
                  record.skills,
                  acc.store,
                  acc.self,
                  acc.cfg,
                )
              _, _ -> base_toolset
            }
            let wrapped = case record.persisted, record.meta.bot_id {
              True, Some(bot_id) ->
                delivery_toolset(
                  acc.self,
                  acc.bots_name,
                  wrapped,
                  record.id,
                  bot_id,
                )
              _, _ -> wrapped
            }
            let wrapped =
              call_context_toolset(
                acc.projects_name,
                wrapped,
                record.id,
                record.meta.bot_id,
                record.meta.project_slug,
              )
            let wrapped = case record.skills {
              [] -> wrapped
              bindings ->
                skills_toolset(
                  acc.store,
                  acc.static_sources,
                  acc.cfg.skill_max_bytes,
                  scripts_mount_for(
                    record.workspace_root,
                    record.workspaces,
                    acc.cfg.workspace_sandbox,
                  ),
                  wrapped,
                  bindings,
                )
            }
            let updated_spec =
              thread.ThreadSpec(..record.spec, toolset: wrapped)
            let updated_record = Record(..record, spec: updated_spec)
            case record.start_error {
              None -> {
                let _ =
                  try_send_named(record.name, thread.UpdateToolset(wrapped))
                Nil
              }
              Some(_) -> Nil
            }
            State(..acc, threads: dict.insert(acc.threads, id, updated_record))
          }
        }
      }
    }
  })
}

// ---------------------------------------------------------------------------
// Client helpers
// ---------------------------------------------------------------------------

/// Create a thread from the request record. Provider resolution belongs
/// in `nexus/thread/thread_create`, OUTSIDE this loop — this ask only resolves
/// the endpoint and starts the child. Model aliases are not validated on
/// any create path (a dead alias fails its first turn at stream time).
/// Replies with the fresh summary.
pub fn create(
  registry: Subject(Msg),
  requested: NewThread,
) -> Result(thread.ThreadSummary, CreateError) {
  actor.call(registry, 5000, fn(reply) { Create(requested:, reply:) })
}

/// Test seam: create a thread with an injected toolset bundle — its own
/// specs and turn + utility runners, carried verbatim into the thread spec
/// (see `CreateWithToolset`).
pub fn create_with_toolset(
  registry: Subject(Msg),
  requested: NewThread,
  toolset: thread.Toolset,
) -> Result(thread.ThreadSummary, CreateError) {
  actor.call(registry, 5000, fn(reply) {
    CreateWithToolset(requested:, toolset:, reply:)
  })
}

pub fn get(
  registry: Subject(Msg),
  id: String,
) -> Result(Subject(thread.Msg), Nil) {
  actor.call(registry, 5000, fn(reply) { Get(id:, reply:) })
}

/// Join a thread as an event subscriber. When a dormant thread fails
/// `lazy_start`, replays persisted history read-only onto `sub` and returns
/// `ReadOnly(reason)` so the UI can show the conversation and failure reason.
pub fn join_thread(
  registry: Subject(Msg),
  id: String,
  sub: Subject(thread.ThreadEvent),
  visit: Int,
) -> JoinResult {
  actor.call(registry, 5000, fn(reply) { Join(id:, sub:, visit:, reply:) })
}

/// Detach an event subscriber from a thread if its actor is live (never
/// triggers `lazy_start` on dormant threads).
pub fn leave_thread(
  registry: Subject(Msg),
  id: String,
  sub: Subject(thread.ThreadEvent),
) -> Nil {
  process.send(registry, Leave(id:, sub:))
}

/// Dispatch manual context compaction (`/compact [focus]`) onto the resolved
/// thread actor without blocking the registry actor.
pub fn compact(
  registry: Subject(Msg),
  id: String,
  focus: Option(String),
) -> Result(thread.CompactResult, Nil) {
  get(registry, id)
  |> result.map(thread.compact(_, focus))
}

/// Whether the thread's frozen toolset includes environment tools
/// (the `/node/ws` join-authorization check, environments plan 2b-3).
pub fn env_capable(registry: Subject(Msg), id: String) -> Bool {
  actor.call(registry, 5000, fn(reply) { EnvCapable(id:, reply:) })
}

pub fn list_threads(registry: Subject(Msg)) -> List(thread.ThreadSummary) {
  actor.call(registry, 5000, List)
}

/// The info pane's channel rows for one parent (bot-channels plan,
/// #123) — see the `Channels` message. Empty for a thread with no
/// channels (the header button renders nothing).
pub fn channels(
  registry: Subject(Msg),
  parent_id: String,
) -> List(ChannelInfo) {
  actor.call(registry, 5000, fn(reply) { Channels(parent_id, reply) })
}

/// The pane's reverse lookup (bot-channels plan Phase 2): `Ok(context)`
/// when `id` names a channel (parent + bot + frozen title + archived,
/// from state), `Error(Nil)` when it is ordinary or unknown — see the
/// `ChannelOf` message.
pub fn channel_of(
  registry: Subject(Msg),
  id: String,
) -> Result(ChannelContext, Nil) {
  actor.call(registry, 5000, fn(reply) { ChannelOf(id, reply) })
}

/// The per-thread HTTP routes' resolution (bot-channels plan Phase 2):
/// the full summary for ANY thread id — channels included, which the
/// `List` projection deliberately hides. `Error(Nil)` when unknown. See
/// the `SummaryOf` message.
pub fn summary_of(
  registry: Subject(Msg),
  id: String,
) -> Result(thread.ThreadSummary, Nil) {
  actor.call(registry, 5000, fn(reply) { SummaryOf(id, reply) })
}

/// Manual rename — marks the title manual so auto-generation can never
/// clobber it. `False` when the ID is unknown.
pub fn set_title(registry: Subject(Msg), id: String, title: String) -> Bool {
  actor.call(registry, 5000, fn(reply) { SetTitle(id:, title:, reply:) })
}

/// Auto-title from the first user message; applies only while the title
/// is still the untouched auto default.
pub fn auto_title(registry: Subject(Msg), id: String, title: String) -> Bool {
  actor.call(registry, 5000, fn(reply) { AutoTitle(id:, title:, reply:) })
}

/// The model-metadata upgrade (the utility worker's apply step): title
/// AND tags from the same completion. Applies only while BOTH provenance
/// columns are 'auto' — a manual rename or a manual tag edit wins forever
/// — and merges the tags into the display set. The reply carries the
/// fresh metadata when it applied.
pub fn upgrade_auto_title(
  registry: Subject(Msg),
  id: String,
  title: String,
  tags: List(String),
) -> UpgradeOutcome {
  actor.call(registry, 5000, fn(reply) {
    UpgradeAutoTitle(id:, title:, tags:, reply:)
  })
}

/// The reuse-vocabulary ask (§3.3): the top tags across every thread
/// the registry knows. In production this is called from inside the
/// utility worker (the real runner's corpus closure); tests call it
/// directly against a booted registry.
pub fn tag_corpus(registry: Subject(Msg)) -> List(String) {
  actor.call(registry, 5000, TagCorpus)
}

pub fn set_pinned(registry: Subject(Msg), id: String, pinned: Bool) -> Bool {
  actor.call(registry, 5000, fn(reply) { SetPinned(id:, pinned:, reply:) })
}

pub fn set_tags(
  registry: Subject(Msg),
  id: String,
  tags: List(String),
) -> Bool {
  actor.call(registry, 5000, fn(reply) { SetTags(id:, tags:, reply:) })
}

pub fn set_archived(
  registry: Subject(Msg),
  id: String,
  archived: Bool,
) -> Bool {
  actor.call(registry, 5000, fn(reply) { SetArchived(id:, archived:, reply:) })
}

/// Hard removal: stops the child actor, deletes the stored rows, and drops
/// the record.
pub fn delete_thread(registry: Subject(Msg), id: String) -> Bool {
  actor.call(registry, 5000, fn(reply) { Delete(id:, reply:) })
}

/// A bot was deleted (bots plan P1): scrub its provenance pointer from both
/// summary halves. The bot delete's caller orchestrates (the registries
/// stay mutually ignorant) — the store needs nothing, `thread.bot_id` is
/// ON DELETE SET NULL and bot_id rides no query but insert_thread.
pub fn bot_deleted(registry: Subject(Msg), id: String) -> Nil {
  actor.call(registry, 5000, fn(reply) { BotDeleted(id:, reply:) })
}

/// A schedule was deleted: scrub its provenance pointer from live and dormant
/// thread summaries (mirroring `thread.schedule_id ON DELETE SET NULL`).
pub fn schedule_deleted(registry: Subject(Msg), id: String) -> Nil {
  actor.call(registry, 5000, fn(reply) { ScheduleDeleted(id:, reply:) })
}

/// Bot-to-bot delivery (bots P3c, #97): the client ask the `bot_message`
/// tool's closure performs from inside the unlinked turn worker — also
/// the direct seam the guard tests drive. The reply is the receipt
/// vocabulary: `Delivered(thread_id) | Busy | Refused(reason)`.
pub fn deliver(
  registry: Subject(Msg),
  request: delivery.Request,
) -> delivery.Reply {
  actor.call(registry, 5000, fn(reply) { Deliver(request, reply) })
}
