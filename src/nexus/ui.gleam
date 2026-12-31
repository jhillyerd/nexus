//// The M3 chat UI as a Lustre server component: Model, Msg, init, update,
//// and view. This module is the pure half — transport, WebSocket upgrade,
//// and runtime wiring live in `nexus/ui/runtime`.
////
//// The component mirrors the M2 client plus the M3 tool surface: alias
//// picker, thread sidebar, streaming log with a single in-flight assistant
//// bubble, **typed tool-call cards** (name, stable call id, argument
//// preview, running/completed/failed status, compact inert result
//// picker, thread sidebar, streaming log with a single in-flight assistant
//// bubble, **typed tool-call cards** (name, stable call id, argument
//// preview, running/completed/failed status) rendered as compact
//// clickable chips — clicking one opens the **full-call popup** (a Pico
//// `<dialog>` carrying the entire argument and result text; codemode
//// scripts render decoded, not as escaped JSON), loop/iteration status, the model's streamed **reasoning**
//// (chain of thought, as an inert collapsible block whose commit/rollback
//// mirrors the server's). Log
//// auto-follow and the jump-to-latest control are browser-only behaviour
//// driven by the page shell's static autoscroll script. Tool and
//// reasoning events are never rendered as model text, live or on Hello
//// replay. All dynamic text is produced with Lustre `text` nodes; there is
//// no `innerHTML` anywhere.
////
//// The shell hosts two views (per client): the chat layout and the
//// Settings page (`nexus/ui/settings`, provider management), swapped
//// via the header button. Settings state is a lifted sub-component —
//// `ui.Settings(msg)` delegates to `ui_settings.update` and folds its
//// signals back into this model.

import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import lustre/attribute as attr
import lustre/effect.{type Effect}
import lustre/element.{type Element}
import lustre/element/html
import lustre/element/keyed
import lustre/event
import lustre/server_component
import nexus/auth
import nexus/bot.{type Bot}
import nexus/bot_registry
import nexus/llm/provider.{type Provider}
import nexus/llm/provider_registry
import nexus/node
import nexus/project.{type Project}
import nexus/project_registry
import nexus/schedule_registry
import nexus/skill.{type SkillView}
import nexus/skill_registry
import nexus/store
import nexus/support/rescue
import nexus/support/timing
import nexus/thread.{type ThreadEvent}
import nexus/thread/compaction
import nexus/thread/thread_create
import nexus/thread/thread_registry
import nexus/thread/transcript
import nexus/tools/mcp_registry.{type McpServerInfo}
import nexus/tools/plugin_registry.{type PluginInfo}
import nexus/ui/markdown
import nexus/ui/settings as ui_settings
import nexus/ui/settings_schedules
import nexus/workspace

/// Everything the component needs to talk to the rest of the app. The
/// registry subjects are resolved from their names at boot and stay
/// stable across component restarts.
///
/// `models_timeout_ms` is the shared live-model budget
/// (`thread_create.models_timeout`): the ONE `list_models` timeout rule,
/// used by every live-list fetch this connection makes — the picker
/// reload, the Settings Test control, and the bot-form comboboxes.
/// (The create path no longer fetches the list: aliases are not
/// validated at create.)
///
/// `thread` is the client-supplied last-selected thread (the `/ws`
/// route's `thread` query parameter, persisted by the page shell): each
/// connection gets a fresh runtime and model, so this is what re-opens the
/// same thread after a reload instead of falling back to the arbitrary
/// auto-selection. `None` for a first-time visitor.
pub type Flags {
  Flags(
    /// Authenticated caller identity from `web.gleam` (docs/plans/completed/auth.md §1.5).
    principal: auth.Principal,
    registry: Subject(thread_registry.Msg),
    providers: Subject(provider_registry.Msg),
    /// The bot registry: the Settings Bots section's CRUD and the
    /// composer's compose-new picker both go through it.
    bots: Subject(bot_registry.Msg),
    /// The plugin registry: the Settings Plugins section reads masked
    /// metadata and applies live enable/configure mutations through it.
    plugins: Subject(plugin_registry.Msg),
    /// The MCP server registry: the Settings MCP section manages stdio MCP
    /// servers directly.
    mcp: Subject(mcp_registry.Msg),
    /// The project registry: Settings → Projects CRUD, sidebar filter,
    /// compose-new project picker, and thread/header project badges.
    projects: Subject(project_registry.Msg),
    /// The skill registry: Settings → Skills CRUD and bot skill picker.
    skills: Subject(skill_registry.Msg),
    /// Optional schedule registry: Settings → Schedules CRUD & run history.
    schedules: Option(Subject(schedule_registry.Msg)),
    /// Default IANA timezone (browser `Intl.DateTimeFormat` when available,
    /// else `NEXUS_SCHEDULE_DEFAULT_TIMEZONE`).
    default_timezone: String,
    models_timeout_ms: Int,
    thread: Option(String),
    /// Optional initial Settings tab requested via `/?settings=<tab>` (e.g.
    /// returning from `/mcp/oauth/callback` to `/?settings=mcp`). Admin-only
    /// tabs are ignored for non-admin principals.
    settings_tab: Option(ui_settings.SettingsTab),
    /// The store seam (tui-pairing plan Phase C): the info pane's
    /// Environments section reads node + grant rows through it and
    /// mints/revokes through it. The first UI-side store access —
    /// architecturally identical to the web routes, which call the seam
    /// directly from request processes (the pool is process-safe). No
    /// node/grant registry ACTOR was added: the rows carry no in-memory
    /// state or lifecycle (unlike providers/bots), so an actor would be
    /// ceremony.
    store: store.Store,
    /// The server's own origin as boot knows it (the configured bind
    /// and port): the base of a minted pairing URL. The page shell's
    /// `pairing_js` rewrites the URL to the BROWSING origin on mount —
    /// a `0.0.0.0` bind or a LAN hostname must not leak into the link
    /// the operator copies for a TUI host.
    pair_base: String,
  )
}

/// Status of one assistant tool call.
pub type ToolStatus {
  /// The call is streaming its arguments or executing.
  ToolRunning
  /// The tool finished; `ok` is the executor's verdict.
  ToolDone(ok: Bool)
}

/// Sidebar project filter selection: show all threads, only unassigned
/// threads, or only threads belonging to one project `slug`.
pub type ProjectFilter {
  FilterAllProjects
  FilterNoProject
  FilterProject(slug: String)
}

/// Recovery actions attached to an actionable error alert (`AlertLine`, Wave 6 F12).
pub type AlertAction {
  /// Open Settings directly (optionally targeting Providers or Bots).
  AlertOpenSettings(tab: Option(ui_settings.SettingsTab))
  /// Re-send the human prompt that preceded a failed turn.
  AlertRetrySend(text: String)
  /// Retry loading providers, bots, or threads after a load failure.
  AlertRetryProviders
  AlertRetryBots
  AlertRetryThreads
}

/// One completed line in the chat log. The in-flight assistant bubble is
/// kept separately (like M2) so tokens can be appended cheaply. `at` on
/// the text lines is the message's display stamp (wall-clock epoch
/// seconds; None = unstamped history) — display metadata like the
/// reasoning sidecar it mirrors, never a request byte. `author` on the
/// user line is the message's display provenance (bots P3b): the bot
/// that delivered it, None = a human sent it. An authored line folds up
/// as a bot chip (issue #122) instead of reading as the user's own
/// bubble; a human line renders as before.
pub type Line {
  UserLine(text: String, author: Option(String), at: Option(Int))
  AssistantLine(text: String, at: Option(Int))
  /// The reasoning (chain of thought) a committed assistant message was
  /// preceded by — replayed from history or committed from the live
  /// thinking stream. Rendered as an inert, collapsed block.
  ReasoningLine(text: String)
  /// One assistant tool call. Rendered as a compact card: tool name, stable
  /// call id, truncated argument preview, status, and (once available) a
  /// truncated inert result preview. `result` is None while running.
  ToolLine(
    id: String,
    name: String,
    arguments: String,
    status: ToolStatus,
    result: Option(String),
  )
  /// An append-only compaction checkpoint divider rendered inline at its
  /// chronological `cutoff_index` using Pico-native `<details>` / `<summary>`.
  CompactionLine(checkpoint: transcript.Compaction)
  NoteLine(err: Bool, text: String)
  /// An actionable error alert in the chat log (Wave 6 F12): renders as a
  /// clear bordered `.note.err` (`role="alert"`) with optional rollback or
  /// recovery detail and explicit recovery buttons (Open Settings, Retry).
  AlertLine(text: String, detail: Option(String), actions: List(AlertAction))
}

/// A tool call still streaming its arguments (before assembly). Keyed by
/// the stream chunk index so fragments from parallel calls stay separate.
pub type PendingCall {
  PendingCall(
    index: Int,
    id: Option(String),
    name: Option(String),
    args: String,
  )
}

/// Which tool call the full-call popup shows, if any. One popup at a time.
/// A committed call is keyed by its stable call id (resolved against the
/// log at render time — a rolled-back turn's id resolves to nothing and
/// the popup silently disappears); a still-streaming call has no stable id
/// yet, so it is keyed by its chunk index and resolved against `pending`.
/// Display-only per-client state: it never touches a request byte.
pub type Pop {
  CallPop(id: String)
  PendingPop(index: Int)
}

/// Live loop state for the turn in flight (M3 iteration chip).
pub type LoopState {
  LoopState(iteration: Int, max_iterations: Int, phase: String)
}

/// Sidebar recency bucket for a thread's last activity. Pure UTC-day
/// arithmetic over epoch seconds — deliberately deterministic, with frozen
/// boundary fixtures in the tests.
pub type Bucket {
  Today
  Yesterday
  Previous7Days
  Older
}

/// Which recency bucket `at` falls into relative to `now_epoch`. Same UTC
/// day → Today (future timestamps too — clock skew must not crash the
/// view); then Yesterday, the previous 7 days, and Older.
pub fn bucket(now_epoch: Int, at: Int) -> Bucket {
  case day_index(now_epoch) - day_index(at) {
    days if days <= 0 -> Today
    1 -> Yesterday
    days if days <= 7 -> Previous7Days
    _ -> Older
  }
}

fn day_index(epoch: Int) -> Int {
  epoch / 86_400
}

pub fn bucket_label(bucket: Bucket) -> String {
  case bucket {
    Today -> "Today"
    Yesterday -> "Yesterday"
    Previous7Days -> "Previous 7 days"
    Older -> "Older"
  }
}

/// Compact relative age for the row subtitle ("just now", "12m", "3h",
/// "2d", "5w", "1y"). Pure; `at` in the future reads as "just now".
pub fn rel_time(now_epoch: Int, at: Int) -> String {
  let seconds = int.max(0, now_epoch - at)
  case seconds {
    s if s < 60 -> "just now"
    s if s < 3600 -> int.to_string(s / 60) <> "m"
    s if s < 86_400 -> int.to_string(s / 3600) <> "h"
    s if s < 7 * 86_400 -> int.to_string(s / 86_400) <> "d"
    s if s < 365 * 86_400 -> int.to_string(s / { 7 * 86_400 }) <> "w"
    s -> int.to_string(s / { 365 * 86_400 }) <> "y"
  }
}

/// Which main view the shell renders. The header (title, thread context,
/// connection state, settings button) persists across both; the `#layout`
/// area swaps between the chat triple and the settings page.
pub type UiView {
  ChatView
  SettingsView
}

pub type Model {
  Model(
    /// Authenticated caller identity for this WebSocket connection.
    principal: auth.Principal,
    providers: Subject(provider_registry.Msg),
    registry: Subject(thread_registry.Msg),
    /// The bot registry subject (Settings Bots CRUD, start-from-bot).
    bots: Subject(bot_registry.Msg),
    /// The store seam (see Flags): the info pane's Environments reads
    /// and grant/node writes go through it, from unlinked workers only.
    store: store.Store,
    /// The plugin registry subject (see Flags).
    plugins: Subject(plugin_registry.Msg),
    /// The MCP server registry subject (see Flags).
    mcp: Subject(mcp_registry.Msg),
    /// The project registry subject (see Flags).
    projects: Subject(project_registry.Msg),
    /// The skill registry subject (see Flags).
    skills: Subject(skill_registry.Msg),
    /// Optional schedule registry subject (see Flags).
    schedules: Option(Subject(schedule_registry.Msg)),
    /// Default IANA timezone for new schedules (see Flags).
    default_timezone: String,
    /// The shared live-model budget (`thread_create.models_timeout`):
    /// every list_models call this connection makes — the picker
    /// reload, the Settings Test control, the bot-form comboboxes.
    /// (The create path fetches nothing: aliases are not validated.)
    models_timeout_ms: Int,
    /// The minted pairing URL's base (see Flags): rewritten to the
    /// browsing origin by the page shell's `pairing_js`.
    pair_base: String,
    // Long-lived subscription to the selected thread's events, owned by
    // this connection's runtime (one runtime per /ws client since the
    // per-client break; a reload is a new subject, and the thread actor
    // de-duplicates re-Joins by subject).
    events: Option(Subject(ThreadEvent)),
    /// All providers as masked metadata (the Settings page and
    /// provider-name resolution for thread subtitles). `has_key` only —
    /// key material never reaches this model.
    provider_list: List(Provider),
    /// All bots (the Settings page's Bots section, the composer's
    /// compose-new picker, and bot-name resolution for thread
    /// subtitles). Reloaded whenever a bot mutation lands.
    bot_list: List(Bot),
    /// All non-deleted projects (Settings → Projects, sidebar project
    /// filter, compose-new project picker, and project badge display names).
    project_list: List(Project),
    /// All skills (DB + built-in read-only) for Settings → Skills and bot picker.
    skill_list: List(SkillView),
    /// All compiled-in plugins as masked metadata (Settings → Plugins).
    plugin_list: List(PluginInfo),
    /// All configured MCP servers as masked metadata (Settings → MCP).
    mcp_list: List(McpServerInfo),
    /// All user accounts (Settings → Users, admin only).
    account_list: List(auth.Account),
    api_key_list: List(auth.ApiKeyRecord),
    /// The bot selected in the COMPOSER's picker (compose-new mode — no
    /// thread selected): the bot the next send will start the thread
    /// from, sourcing provider/model/prompt/toolset exactly like the
    /// old create panel's start-from-bot. Defaults to the first bot so
    /// a fresh compose state is one send away from live; changing it is
    /// a pure model write that never touches the (uncontrolled) draft.
    create_bot: Option(String),
    /// Optional project slug selected in the composer's compose-new project
    /// picker. Defaults to the active sidebar project filter when one is
    /// selected; cleared if the project is archived or deleted.
    create_project: Option(String),
    /// True once the user explicitly changes `#project-picker` during
    /// compose-new; prevents sidebar filter changes or background
    /// `ProjectsLoaded` refreshes from overriding a deliberate choice
    /// (including an explicit "No project"). Reset on `NewThreadToggled`.
    create_project_touched: Bool,
    /// Active sidebar project filter (`All`, `No project`, or a specific slug).
    project_filter: ProjectFilter,
    /// Active sidebar source filter (`All`, `Manual`, or `Scheduled`).
    source_filter: SourceFilter,
    /// The draft held aside while its bot-sourced create is in flight
    /// (compose-new send): `SendRequested` with no selection stashes the
    /// trimmed text here and starts the create worker; `Created` sends
    /// it into the fresh thread (the textarea is never re-keyed in
    /// between, so the visible draft and this stash stay the same text);
    /// `CreateFailed` clears it (the visible draft survives — the user
    /// fixes the problem and sends again). Cleared nowhere else: the
    /// `Created` reply selects the fresh thread itself, so a selection
    /// change mid-create cannot strand the send.
    pending_send: Option(String),
    /// The per-connection pending-creation guard (#88): True from the
    /// moment a create request (the compose-new send's bot-sourced
    /// create) is handed to its worker until that worker's reply lands.
    /// A duplicate request while one is pending is rejected, so a slow
    /// (or hung) create worker cannot accumulate a queue of creates
    /// behind it. Cleared by `Created`/`CreateFailed`, success and
    /// failure alike, so a refused create never locks the composer.
    create_pending: Bool,
    /// Which main view the shell renders (chat vs settings).
    view: UiView,
    /// The Settings sub-component's state (provider editors + the
    /// on-demand connection test), lifted through `ui.Settings(msg)`.
    settings: ui_settings.State,
    /// Latest Settings mutation or Settings-view load failure (Wave 6 F13),
    /// surfaced in a visible `#settings-alert` banner inside `SettingsView`
    /// instead of writing into the hidden chat `#log`.
    settings_error: Option(String),
    /// True once the user has toggled the settings view BY HAND: the
    /// first-run auto-open rule (empty provider list → settings) then
    /// stops firing.
    settings_manual: Bool,
    /// The provider list's load lifecycle (`ui_settings.LoadSeen`):
    /// `Loading` until the connection's first load concludes, `Loaded`
    /// or `LoadFailed` from then on, `Retrying` while a user-asked
    /// retry is in flight. The auto-open rule fires only while
    /// `Loading` — the FIRST load, never a retry — so a provider list
    /// that later becomes empty (e.g. external deletes + reconnect
    /// refresh) never hijacks a thread in progress back into settings;
    /// the Settings sections use the states to tell "settled empty"
    /// from "failed" from "still loading" (`F11`, re-critique R1).
    providers_seen: ui_settings.LoadSeen,
    /// The bot list's load lifecycle (same states): Settings' Bots
    /// section distinguishes "settled empty" ("No bots yet…"), "failed"
    /// (the failed-settled retry row), "retrying", and "still loading"
    /// (`F11`, re-critique R1) — an empty list before the first load is
    /// not known to be empty.
    bots_seen: ui_settings.LoadSeen,
    /// The project list's load lifecycle (Settings → Projects).
    projects_seen: ui_settings.LoadSeen,
    /// Monotonic generation stamped onto `projects_effect` replies.
    projects_gen: Int,
    /// The skill list's load lifecycle (Settings → Skills).
    skills_seen: ui_settings.LoadSeen,
    /// Monotonic generation stamped onto `skills_effect` replies.
    skills_gen: Int,
    /// The plugin list's load lifecycle (Settings → Plugins).
    plugins_seen: ui_settings.LoadSeen,
    /// Monotonic generation stamped onto `plugins_effect` replies so out-of-order
    /// loads from unlinked spawned workers never overwrite newer state.
    plugins_gen: Int,
    /// The MCP server list's load lifecycle (Settings → MCP).
    mcp_seen: ui_settings.LoadSeen,
    /// Monotonic generation stamped onto `mcp_effect` replies so out-of-order
    /// loads from unlinked spawned workers never overwrite newer state.
    mcp_gen: Int,
    /// The user accounts list's load lifecycle (Settings → Users, admin only).
    accounts_seen: ui_settings.LoadSeen,
    /// Monotonic generation stamped onto `accounts_effect` replies.
    accounts_gen: Int,
    /// The API keys list's load lifecycle (Settings → Account & Users).
    api_keys_seen: ui_settings.LoadSeen,
    /// Monotonic generation stamped onto `api_keys_effect` replies.
    api_keys_gen: Int,
    /// Whether the PREVIOUS load saw an ENABLED provider: the "no
    /// provider configured" note fires on the first empty load and on
    /// the enabled-to-none TRANSITION — never per refresh. Tracking the
    /// previous load (not "ever seen") is what keeps repeated empty
    /// refreshes silent: the transition fires once, then the flag drops.
    providers_enabled_last: Bool,
    /// Set by the deliberate no-selection entry points (archiving the
    /// open thread, the New-thread button): the loaded list must not
    /// auto-select a replacement — an empty selection is a real state,
    /// not a gap to paper over. Cleared whenever a selection exists or
    /// lands (auto-select or `Select`), so the boot auto-selection and
    /// the vanished-selection reselect keep working unchanged.
    suppress_autoselect: Bool,
    threads: List(thread.ThreadSummary),
    /// Monotonic generation for `ThreadsRefreshed` replies, bumped on
    /// `Created`: a thread-list refresh captured before the unlinked
    /// create worker's `Created` reply landed carries an older generation
    /// and is dropped + re-fetched rather than overwriting `threads` and
    /// deselecting the just-created thread.
    threads_gen: Int,
    selected: Option(String),
    /// Monotonic per-connection visit generation, bumped on every thread
    /// join (`GotEvents`, `Select`, the `ThreadsLoaded` auto-switch) and
    /// sent with `thread.Join`; the actor echoes it on every delivery to
    /// this subscriber. `ThreadScoped` applies a delivery only when BOTH
    /// the thread id and this generation match — a rapid A→B→A switch
    /// must not re-apply thread A's queued first-visit events (same id,
    /// stale generation) on top of the second visit's replay.
    visit: Int,
    /// The text the `ToolCallDelta` arm committed ahead of the worker's
    /// append (the loop commits round text at assembly time, but the UI
    /// commits at the first fragment so the pill lands above the pending
    /// card — pinned display behaviour). Its authoritative stamp arrives
    /// on the round's `ToolCallAssembled` (`loop.append_calls`' sidecar
    /// entry), which restamps all of them; `finish_turn` restamps with the
    /// terminal event's stamp for a Stop that landed between the fragments
    /// and the assembly. Text and call fragments can interleave within one
    /// round, so a round may flush MORE THAN ONE segment — all are tracked,
    /// newest-first. Cleared when the selection changes or the thread
    /// ends: a stale entry must never stamp another thread's (possibly
    /// unstamped) line that happens to carry the same text.
    flushed: List(String),
    log: List(Line),
    bubble: Option(String),
    /// Whether the live bubble must not render: either there is no bubble
    /// or its text renders to nothing under markdown (whitespace-only, or
    /// e.g. a lone footnote definition) — the SAME rule the commit and
    /// replay paths apply to `AssistantLine`s, so the bubble can never
    /// show text that then vanishes at commit. True whenever the bubble
    /// resets; the `Token` arm flips it to False the first time the
    /// accumulated text renders non-empty and never flips back (the
    /// bubble only grows), so the parse never re-runs per streamed token.
    bubble_hidden: Bool,
    // The reasoning (chain of thought) streaming in ahead of the bubble —
    // the display-side twin of the server's reasoning-only-commit rule:
    // it is committed to the log only when the turn's assistant output
    // commits, and rolls back with a failed turn.
    thinking: Option(String),
    streaming: Bool,
    // Tool calls whose arguments are still streaming (not yet assembled).
    pending: List(PendingCall),
    // Iteration chip for the turn in flight ("Step 2/8 · Running tools").
    loop: Option(LoopState),
    // The loop guard fired this turn: the final partial text *is* committed
    // server-side, so the terminal handler must not roll the turn back.
    guard: Bool,
    // Log length (in lines) at the start of the live turn — the rollback
    // point when a turn fails without committing anything server-side.
    turn_base: Int,
    // Monotonic generation counter for the keyed composer textarea: bumping
    // it after an accepted send replaces the (uncontrolled) textarea, which
    // is the only way a server component can clear it — see `composer` below.
    // NOTHING else bumps it: the compose-new bot picker must be able to
    // change while a draft is typed, and a re-key would wipe the draft.
    composer: Int,
    // Header fallback label: what the `#model` span shows when the
    // selection cannot resolve to a title. Blank while nothing is
    // selected — the empty span reads as "no thread open", and a
    // "connecting…" placeholder would claim a connection state the
    // `.conn` indicator on the right already owns. The genuine feedback
    // labels keep their role: "thread ended" after the selection drops,
    // and the deselect entry points pass their own ("new thread",
    // "no thread selected"). With a selection the header shows the
    // thread's title instead (see `header_title`).
    model_label: String,
    // ---- Thread organization (registry metadata, display only) ----
    /// Free-text filter over titles + tags, case-insensitive.
    tag_filter: String,
    /// Bumped on every *programmatic* filter change (chip click, clear) so
    /// the keyed filter input is replaced wholesale — an uncontrolled
    /// input cannot be patched, only replaced (the composer pattern).
    filter_gen: Int,
    /// Soft-hidden threads are listed only while this is on.
    show_archived: Bool,
    /// The row whose inline rename editor is open (at most one).
    rename_open: Option(String),
    /// The row whose inline tag editor is open (at most one).
    tags_open: Option(String),
    /// The row whose compact overflow menu (`More`: Tags, Delete) is open
    /// (at most one).
    menu_open: Option(String),
    /// The row whose two-step delete confirmation is armed.
    confirm_delete: Option(String),
    /// Direct child bot channel count for the thread currently armed in
    /// `confirm_delete`, used to warn explicitly before CASCADE deletion.
    confirm_delete_channels: Option(Int),
    /// Inline Undo banner state set when archiving the currently open
    /// thread: `#(thread_id, display_title)`. Cleared on Undo, Dismiss,
    /// selection change, New, or restoring/deleting that thread.
    archived_undo: Option(#(String, String)),
    /// The tool call the full-call popup shows, if any (at most one).
    /// See `Pop` — cleared on thread switch, turn rollback, and when a
    /// new turn begins (call ids are only unique within a turn); a stale
    /// entry whose call no longer resolves simply renders nothing.
    pop: Option(Pop),
    /// Rendered markdown element trees for committed assistant lines,
    /// keyed by exact message text. Populated when a turn commits, never
    /// in the view: the log re-renders on every streamed token, and
    /// reparsing every committed message each time would make long
    /// transcripts quadratic. assistant_turn reads it, falling back to a
    /// direct parse on a miss (render is pure, so a stale hit is
    /// impossible — equal text means equal tree).
    md_cache: dict.Dict(String, List(Element(Msg))),
    // ---- Thread info pane (bot-channels plan Phase 2, #123) ----
    /// The SELECTED thread's channel rows — the pane's Channels section
    /// and the header badge's count, refreshed by the same effect that
    /// loads the thread list (event-driven re-asks, never a poll: a
    /// channel finishing elsewhere lands on the next refresh, the same
    /// staleness class the sidebar rows already accept). Empty for a
    /// thread with no channels — the badge renders nothing then.
    channels: List(thread_registry.ChannelInfo),
    /// Set when the SELECTED thread is itself a CHANNEL (the pane's
    /// reverse lookup): the parent id (breadcrumb + sidebar highlight),
    /// the bot pointer (header label), the frozen creation title (the
    /// deleted-bot fallback), and the archived flag (the header chip).
    /// None on every ordinary selection — cleared by Select, deselect,
    /// and the ended-selection sweep; a stale value can only ever name
    /// the current selection's context.
    channel_ctx: Option(thread_registry.ChannelContext),
    /// The selection awaiting its `ChannelResolved` reply, if any. The
    /// validity third-state in `after_threads`: in-list (ordinary),
    /// context (channel), or pending (resolution in flight — keep, a
    /// queued list refresh must not drop the selection in the window).
    /// Cleared by the stamped reply (Ok or Error) and on any selection
    /// change that clears or seeds the context instead.
    channel_pending: Option(String),
    /// The popover's visibility. Pure display state — like `pop`, closed
    /// by any selection change and by entering Settings.
    pane_open: Bool,
    /// Mobile sidebar drawer visibility (below 900px, `#sidebar` hides
    /// behind a collapsible overlay drawer triggered by `#drawer-toggle`).
    /// Auto-closes on thread selection, New, Settings, or opening Info.
    drawer_open: Bool,
    // ---- Thread info pane: Environments (tui-pairing plan Phase C) ----
    /// Node + grant rows as of the pane's last open/refresh. Loaded by
    /// the pane-open effect (store reads in an unlinked worker — see
    /// `env_load_effect`), refreshed after each mint/revoke the same
    /// way. Roster TARGET NAMES are not stored here: they re-derive
    /// from the UI's own log at render (the newest roster row wins,
    /// exactly the server's hydration rule), so a live attach/detach
    /// broadcast updates the section with no extra ask.
    env_nodes: List(node.Node),
    /// Every stored grant; the pane filters to the selected thread's
    /// (`grant.thread_id`) at render. Expired-but-unswept rows still
    /// render — labelled "expired", revoke-able — because the boot
    /// sweep only collects them at the next restart.
    env_grants: List(node.Grant),
    /// Monotonic generation for the pane's environment replies: bumped
    /// on every MUTATION (mint request, revoke request), captured by
    /// every store read at spawn. A reply applies only when its
    /// generation still matches — a slow pane-open read that lands
    /// after a mint/revoke must not erase the mutation's fresher
    /// result (the `visit`-generation rule, scoped to this section).
    env_generation: Int,
    /// The ONE-TIME mint display: the plaintext code exists only in
    /// this connection's server-side runtime (one per /ws — the server
    /// stores only the hash; the browser holds nothing), so the URL
    /// renders only while this model holds it. Cleared when the pane
    /// CLOSES (toggle or Settings — "shown once" is literal: this model
    /// outlives the pane and would re-render the live credential on
    /// every reopen), on selection change, a newer mint, or revoking
    /// that grant; a mint landing on an already-closed pane is dropped.
    /// A lost URL is re-minted — cheap by design (the
    /// token-answers-once precedent).
    grant_minted: Option(#(String, node.Grant)),
    /// The single mint in flight (the `create_pending` rule): the mint
    /// button disables, the guard releases on `GrantMinted` /
    /// `GrantMintFailed` alike, so a refused mint never locks the pane.
    grant_minting: Bool,
    /// The section's last failure note (a store hiccup, a refused
    /// revoke). Cleared by the next successful load and on selection
    /// change; display-only, never a chat-log line.
    env_error: Option(String),
    /// True while `env_load_effect` is fetching paired nodes and grants on
    /// pane open (Wave 5 F20), preventing the Environments section from
    /// flashing empty or "Credentials revoked" before store reads land.
    env_loading: Bool,
    /// Inline 2-step Revoke confirmation target in Thread Info Environments
    /// (Wave 5 F6). Cleared on Cancel, confirmation, pane close, or switch.
    confirm_revoke: Option(EnvRevoke),
    /// The single node/grant revocation currently in flight (Wave 5 F6):
    /// serialized one-at-a-time so `env_generation` never drops an earlier
    /// revoke's self-refresh. Disables the target row's button with
    /// `"Revoking…"` and guards concurrent revokes/mints until the matching
    /// `EnvLoaded`/`EnvFailed` lands.
    env_revoking: Option(EnvRevoke),
    /// Current context usage for the selected thread (context-compaction
    /// Phase 1): populated on `Join` and after each committed turn; reset
    /// on selection change or deselect.
    usage: Option(thread.ContextUsage),
    /// True while a foreground manual `/compact` is running on the selected
    /// thread: disables Send, enables Stop, and shows `"Compacting context…"`.
    compacting: Bool,
    /// True after `StopRequested` while awaiting worker cancellation (Wave 6
    /// F20): disables `#stop` with `"Stopping…"` and surfaces `"Stopping…"`
    /// in `#loop-status` until the turn or compaction settles. The stop
    /// watchdog (`stop_watchdog_effect`, OCR Wave 6) self-settles a stop the
    /// worker never answers, so the flag cannot wedge on a hung stream.
    stopping: Bool,
    /// Generation of the current `StopRequested` arm (OCR Wave 6): bumped on
    /// every arm so a late `StopSettled` (watchdog or missed lookup) from an
    /// EARLIER stop can never clear a LATER one's `stopping` flag.
    stop_gen: Int,
    /// Terminal polite announcement surfaced in the visually-hidden
    /// `#loop-status` live region when a turn or manual compaction completes
    /// (`"Reply complete"`, `"Reply stopped"`, `"Context compacted"`), so
    /// screen readers receive a completion signal after `#log` dropped
    /// `aria-live` (Wave 4 F10 / OCR). Cleared on the next turn or switch.
    turn_notice: Option(String),
    /// Non-empty when the currently selected thread failed `lazy_start` and
    /// is being displayed in read-only mode (persisted history replayed from
    /// the store without a live actor). Cleared on every selection change or
    /// deselect.
    read_only_reason: Option(String),
  )
}

pub type Msg {
  Ignored
  // The thread-event subscription created by the select effect in `init`.
  // A per-client runtime's connect point: the load cascade (and the
  // re-Join of the client-supplied thread) starts once the subject is in
  // the model. There is deliberately no ClientConnected/ClientDisconnected
  // — one runtime serves exactly one client for its whole life, so connect
  // is `init` and disconnect is the runtime dying with its socket.
  GotEvents(Subject(ThreadEvent))
  /// One thread event delivered on the subscription, stamped with the
  /// emitting thread's id AND the receiving subscriber's visit
  /// generation (`thread.ThreadEvent`). Both are the filter: the subject
  /// is shared by every thread this connection visits, and `Leave`
  /// cannot stop broadcasts already in the mailbox when it lands (nor a
  /// replay sliced mid-flight by a fast double switch). The id drops
  /// deliveries from other threads; the generation drops deliveries left
  /// over from an EARLIER visit to the same thread (rapid A→B→A).
  /// Without these, a thread that kept streaming after being switched
  /// away from rendered its tokens into the OTHER thread's view.
  /// `MetaUpdated` deliberately passes the filter: sidebar metadata is
  /// global.
  ThreadScoped(thread_id: String, visit: Int, event: Msg)
  // ---- Providers (P5: management; CRUD lives in ui_settings) ----
  /// Masked metadata for every provider (the Settings page and thread
  /// subtitles).
  ProvidersLoaded(List(Provider))
  ProvidersFailed(String)
  // ---- Bots (bots plan P1) ----
  /// Every bot (Settings Bots section, the composer's compose-new
  /// picker, thread subtitle provenance names).
  BotsLoaded(List(Bot))
  BotsFailed(String)
  // ---- Projects (docs/plans/completed/projects.md, Phase 4) ----
  ProjectsLoaded(gen: Int, projects: List(Project))
  ProjectsFailed(gen: Int, reason: String)
  // ---- Skills (`docs/plans/skills.md`, Phase 1) ----
  SkillsLoaded(gen: Int, skills: List(SkillView))
  SkillsFailed(gen: Int, reason: String)
  /// Sidebar project filter changed (`All`, `No project`, or specific slug).
  ProjectFilterChanged(ProjectFilter)
  SourceFilterChanged(SourceFilter)
  /// Compose-new project picker changed.
  CreateProjectChanged(Option(String))
  // ---- Plugins (docs/plans/completed/plugin-config.md, Phase 3) ----
  PluginsLoaded(gen: Int, plugins: List(PluginInfo))
  PluginsFailed(gen: Int, reason: String)
  // ---- MCP servers (docs/plans/completed/plugin-config.md, Phase 4) ----
  McpLoaded(gen: Int, servers: List(McpServerInfo))
  McpFailed(gen: Int, reason: String)
  // ---- User accounts (docs/plans/completed/auth.md, Phase 1c) ----
  AccountsLoaded(gen: Int, accounts: List(auth.Account))
  AccountsFailed(gen: Int, reason: String)
  // ---- Scoped API keys (docs/plans/completed/auth.md, Phase 2) ----
  ApiKeysLoaded(gen: Int, keys: List(auth.ApiKeyRecord))
  ApiKeysFailed(gen: Int, reason: String)
  /// The composer's bot select changed (compose-new mode): the bot the
  /// next send starts the thread from. A pure model write — the draft
  /// in the uncontrolled textarea is untouched.
  CreateBotChanged(String)
  /// The header button toggled between the chat and Settings views.
  SettingsToggled
  /// Direct entry into Settings from an error alert action (Wave 6 F12),
  /// optionally selecting the relevant tab (Providers or Bots).
  OpenSettings(tab: Option(ui_settings.SettingsTab))
  /// Retry loading providers, bots, or threads from an error alert (Wave 6 F12).
  RetryLoadProviders
  RetryLoadBots
  RetryLoadThreads
  /// A message for the Settings sub-component (`nexus/ui/settings`),
  /// lifted into this app: `update` delegates to `ui_settings.update`
  /// and folds the returned signals back into this model.
  Settings(ui_settings.Msg)
  ThreadsLoaded(List(thread.ThreadSummary))
  /// Stamped thread-list refresh dispatched by `load_threads_asks`. Carries
  /// the `threads_gen` captured when the effect ran; a reply older than
  /// `model.threads_gen` (predating a `Created`) is discarded and re-fetched
  /// so a stale snapshot cannot drop or deselect a newly created thread.
  ThreadsRefreshed(gen: Int, summaries: List(thread.ThreadSummary))
  ThreadsFailed(String)
  Select(String)
  /// The sidebar's New button: enters compose-new mode (deselect — the
  /// chat pane blanks and the composer grows its bot picker). There is
  /// no separate panel anymore; the bot is picked above the entry
  /// field and the first send creates the thread.
  NewThreadToggled
  /// The create worker's success reply (#88): the fresh thread lands in
  /// the list, is selected, and — compose-new — any stashed draft is
  /// sent into it as the first message.
  Created(thread.ThreadSummary)
  CreateFailed(String)
  // The composer is uncontrolled: its text rides the event itself (the
  // keydown's `target.value` for Enter, `detail.formData` for submits).
  // With NO thread selected the send starts one: the picked bot sources
  // the create, the text becomes its first message.
  SendRequested(String)
  SendAccepted
  SendRejected(String)
  /// Selected thread failed `lazy_start` (or could not be found) on `Join`:
  /// carry `id` and `visit` so a slow reply from a previous selection cannot
  /// taint a newer visit.
  JoinReadOnly(id: String, visit: Int, reason: String)
  CompactAccepted
  /// Manual compaction accepted after clicking `Compact context` in Thread
  /// Info (Wave 5 F25): unlike `/compact` from the composer, this must not
  /// rotate `model.composer` and wipe an unsent draft in the textarea.
  PaneCompactAccepted
  /// Clicked `Compact context` in Thread Info Details (Wave 5 F25).
  PaneCompactRequested
  CompactRejected(String)
  StopRequested
  /// Safety settlement for `stop_effect`'s missed-lookup path and the stop
  /// watchdog (`stop_watchdog_effect`, OCR Wave 6), ensuring `stopping` never
  /// wedges. `gen` must match the armed `stop_gen`, so a stale settlement
  /// never clears a newer stop.
  StopSettled(gen: Int)
  Hello(model: String, usage: thread.ContextUsage)
  /// A committed user line. `at` is its display stamp — wall-clock epoch
  /// seconds from the thread's echo (live and replay carry the same
  /// value); None = unstamped history, rendered without a time. `author`
  /// is its display provenance (bots P3b): the bot that delivered it,
  /// None = a human send — live echoes and both replay paths carry the
  /// same value, so a reload never drops the badge.
  UserEcho(String, Option(Int), Option(String))
  /// A committed assistant line, replayed from history (or seen by a
  /// second tab). `at` mirrors UserEcho's display stamp.
  AssistantFull(String, Option(Int))
  /// A committed assistant message's reasoning, replayed with history
  /// (always just before that message's own events).
  ReasoningFull(String)
  Token(String)
  /// A streamed fragment of the model's reasoning (chain of thought).
  Reasoning(String)
  /// The turn's terminal state. `at` is the committed turn's final
  /// assistant-text stamp from the thread actor (`transcript
  /// .last_text_stamp` — the SAME value a post-reload replay attaches to
  /// that message), so the live bubble commit renders the same absolute
  /// timestamp as replay; None = nothing committed (or unstamped).
  TurnDone(Option(Int))
  TurnStopped(Option(Int))
  TurnFailed(String, Option(Int))
  /// The thread's organizational metadata changed server-side (the
  /// model-generated title upgrade landed). Refreshes the thread list so
  /// EVERY connected tab's sidebar updates — not just the client that
  /// happens to be mid-turn.
  MetaUpdated(title: Option(String), tags: List(String))
  /// Context-usage update from the selected thread actor (context-compaction
  /// Phase 1): emitted after every turn (including failed turns, whose user
  /// message stays committed); Join delivers the same snapshot via `Hello.usage`.
  UsageUpdated(thread.ContextUsage)
  /// Foreground compaction started on the selected thread.
  CompactionStarted(transcript.CompactionTrigger)
  /// A compaction checkpoint was installed (or replayed at `cutoff_index`).
  Compacted(checkpoint: transcript.Compaction, kept_user_messages: Int)
  /// Compaction finished (succeeded, cancelled, or failed).
  CompactionFinished(transcript.CompactionTrigger, Option(String))
  // M3 tool events: translated 1:1 so the replay/live pipelines carry them;
  // rendering lands with the M3 UI workstream. No-ops in `update` for now.
  ToolCallDelta(
    index: Int,
    id: Option(String),
    name: Option(String),
    fragment: String,
  )
  /// A tool call fully assembled (about to execute). `at` is the flushed
  /// round's committed stamp from the loop: the wall-clock epoch the
  /// round's assistant message (and the text the UI committed at
  /// first-fragment time) was appended at — the authoritative value for
  /// the pending-flush restamp. None = a replay with no committed stamp.
  ToolCallAssembled(
    id: String,
    name: String,
    arguments: String,
    at: Option(Int),
  )
  ToolResult(id: String, name: String, ok: Bool, content: String)
  LoopStatus(iteration: Int, max_iterations: Int, phase: String)
  /// A chip's "view" control was clicked: open the full-call popup for
  /// that call (see `Pop`). Pure display state — the popup re-resolves
  /// the call from the log/pending lists on every render, so it live-
  /// updates while the call streams and vanishes if the turn rolls back.
  ToolViewOpened(Pop)
  /// The popup's close control was clicked.
  ToolViewClosed
  // ---- Thread organization ----
  /// The filter input while typing (uncontrolled: text rides the event).
  TagFilterChanged(String)
  /// Programmatic filter set (tag-chip click, clear button): stores the
  /// text AND rotates the keyed input so it is re-created with the value.
  TagFilterSet(String)
  ArchivedToggled
  RenameToggled(id: String)
  RenameRequested(id: String, text: String)
  TagsToggled(id: String)
  TagsEdited(id: String, raw: String)
  /// Toggle the compact secondary-actions overflow menu (`Tags`, `Delete`)
  /// on a thread row so at most 4 controls are visible at once.
  MenuToggled(id: String)
  PinToggled(id: String)
  Archived(id: String, archived: Bool)
  /// Follow-up if an `Archived` mutation failed in the registry: nothing was
  /// archived, so the optimistic banner-armed + selection-cleared state is
  /// false. Clears the banner for this id, re-opens the still-active row when
  /// the user has not switched threads meanwhile, and surfaces the note.
  ArchiveFailed(id: String, reason: String)
  /// Clicked Undo on the inline banner shown after archiving the open thread.
  ArchiveUndoRequested(id: String)
  /// Follow-up after `ArchiveUndoRequested` succeeded in the registry: re-opens
  /// the restored thread only if the Undo banner is still armed for this id
  /// (so intervening New/Select/Dismiss/Send cancels auto-re-open).
  ArchiveUndoRestored(id: String)
  /// Follow-up if `ArchiveUndoRequested` failed in the registry: clears the
  /// banner for this id and surfaces the failure note.
  ArchiveUndoFailed(id: String, reason: String)
  /// Dismissed the inline archive Undo banner without restoring.
  ArchiveUndoDismissed
  DeleteRequested(id: String)
  /// Stamped reply with the child bot channel count for the delete-confirm
  /// target, powering the explicit CASCADE-delete warning.
  DeleteChannelsLoaded(id: String, count: Int)
  DeleteCancelled
  DeleteConfirmed(id: String)
  /// A registry mutation failed (thread vanished mid-edit); surfaces a
  /// note in the log instead of failing silently.
  ThreadOpFailed(String)
  // ---- Thread info pane (bot-channels plan Phase 2, #123) ----
  /// The header's `Info` button toggled the popover.
  PaneToggled
  /// Mobile sidebar drawer toggled from the header's `Threads` button.
  DrawerToggled
  /// Mobile sidebar drawer dismissed (backdrop click or drawer close button).
  DrawerClosed
  /// A channel row in the pane's Channels section was clicked: the
  /// channel becomes the selection (selection-without-listing — the
  /// sidebar stays human-shaped and the parent's row highlights). The
  /// pane closes (the mock: navigating un-targets the popover), and the
  /// clicked row's data seeds `channel_ctx` immediately — the ask that
  /// would re-derive it rides the next list refresh.
  ChannelRowSelected(thread_registry.ChannelInfo)
  /// The selected thread's channel rows landed (the `Channels` ask in
  /// `threads_effect`), stamped with the parent they were asked FOR: a
  /// selection change between effect start and dispatch drops the stale
  /// reply (the `ChannelResolved` rule).
  ChannelsLoaded(parent_id: String, rows: List(thread_registry.ChannelInfo))
  /// The selected thread's channel-context resolution landed (the
  /// `ChannelOf` ask in `threads_effect`), stamped with the id it was
  /// asked for — a selection change mid-effect must not apply another
  /// thread's context. Dispatched BEFORE the list in the same effect
  /// closure, so `after_threads` always sees it: a channel selection is
  /// not in the (channel-free) list and would otherwise be dropped as
  /// vanished on the very first refresh after a reload.
  ChannelResolved(
    asked_id: String,
    ctx: Result(thread_registry.ChannelContext, Nil),
  )
  // ---- Thread info pane: Environments (tui-pairing plan Phase C) ----
  /// The pane's store reads landed (nodes + grants, the `env_load_effect`
  /// / `env_revoke_effect` workers), stamped with the GENERATION they
  /// were read at and the selection they were asked FOR: a mutation
  /// between read and reply (or a selection change) drops the stale
  /// reply. Also the self-refresh of a completed revoke (delete, then
  /// re-read).
  EnvLoaded(
    gen: Int,
    id: Option(String),
    nodes: List(node.Node),
    grants: List(node.Grant),
  )
  /// The pane's store reads failed (a store hiccup) or a worker crashed
  /// — every exit dispatches, so no pending state wedges (the `rescue`
  /// contract). Stamped like `EnvLoaded`; surfaces as the section's
  /// muted note, never a log line.
  EnvFailed(gen: Int, id: Option(String), reason: String)
  /// The "Pair a TUI…" button: arms the single-mint guard and spawns
  /// the mint worker. One mint at a time (the `create_pending` rule).
  GrantMintRequested
  /// A mint landed: the row is persisted (write-through at mint) and
  /// the ONE-TIME URL display takes the plaintext code. Stamped with
  /// the grant's thread: a mint answering for a superseded selection is
  /// dropped, as is one landing after the pane closed (the display
  /// exists only while the pane is open — the "shown once" rule; the
  /// guard releases regardless — it is section-level).
  GrantMinted(code: String, grant: node.Grant)
  /// The mint's insert failed or the worker crashed: the guard releases
  /// always; the section notes the reason only while the minting
  /// thread is still selected (the same stamp the success path
  /// carries — a late failure must not surface on another thread).
  GrantMintFailed(id: Option(String), reason: String)
  /// Step 1 of the inline 2-step Revoke confirmation on a node row (Wave 5 F6).
  NodeRevokeArmed(id: String)
  /// Step 1 of the inline 2-step Revoke confirmation on a grant row (Wave 5 F6).
  GrantRevokeArmed(id: String)
  /// Cancel an armed inline 2-step Revoke confirmation (Wave 5 F6).
  RevokeCancelled
  /// A roster row's confirmed Revoke action: delete the NODE row (token
  /// revoke; a live connection survives until it disconnects — the shipped
  /// posture). The worker re-reads and dispatches `EnvLoaded`.
  NodeRevokeRequested(id: String)
  /// A grant row's confirmed Revoke action: delete the grant row (future
  /// exchanges answer the merged unknown/expired 404). Same self-refresh.
  GrantRevokeRequested(id: String)
}

/// Translate a `thread.EventKind` into a typed component message.
/// Thread events arrive on the subject selected in `init` and flow through
/// the same `update` as DOM events. The emitting thread's id rides the
/// `thread.ThreadEvent` envelope and is handled by `ThreadScoped` —
/// this function sees only the payload.
pub fn from_thread_event(event: thread.EventKind) -> Msg {
  case event {
    thread.Hello(model, _messages, _metrics, usage) -> Hello(model, usage)
    thread.UserEcho(text, at, author) -> UserEcho(text, at, author)
    thread.AssistantFull(text, at) -> AssistantFull(text, at)
    thread.ReasoningFull(text) -> ReasoningFull(text)
    thread.Token(text) -> Token(text)
    thread.Reasoning(text) -> Reasoning(text)
    thread.TurnDone(_stats, at) -> TurnDone(at)
    thread.TurnStopped(_chars, at) -> TurnStopped(at)
    thread.TurnFailed(reason, at) -> TurnFailed(reason, at)
    thread.MetaUpdated(title, tags) -> MetaUpdated(title, tags)
    thread.UsageUpdated(usage) -> UsageUpdated(usage)
    thread.CompactionStarted(trigger) -> CompactionStarted(trigger)
    thread.Compacted(checkpoint, kept_user_messages) ->
      Compacted(checkpoint, kept_user_messages)
    thread.CompactionFinished(trigger, error) ->
      CompactionFinished(trigger, error)
    thread.ToolCallDelta(index, id, name, fragment) ->
      ToolCallDelta(index, id, name, fragment)
    thread.ToolCallAssembled(id, name, arguments, at) ->
      ToolCallAssembled(id, name, arguments, at)
    thread.ToolResult(id, name, ok, content) ->
      ToolResult(id, name, ok, content)
    thread.LoopStatus(iteration, max, phase) ->
      LoopStatus(iteration, max, phase)
  }
}

// ---------------------------------------------------------------------------
// Init / update
// ---------------------------------------------------------------------------

pub fn init(flags: Flags) -> #(Model, Effect(Msg)) {
  let #(initial_view, initial_settings, initial_manual) = case
    flags.settings_tab
  {
    Some(tab) ->
      case
        auth.can_admin(flags.principal.role) || tab == ui_settings.AccountTab
      {
        True -> #(
          SettingsView,
          ui_settings.init_for(flags.principal.role)
            |> ui_settings.select_tab(tab),
          True,
        )
        False -> #(ChatView, ui_settings.init_for(flags.principal.role), False)
      }
    None -> #(ChatView, ui_settings.init_for(flags.principal.role), False)
  }
  let model =
    Model(
      principal: flags.principal,
      providers: flags.providers,
      registry: flags.registry,
      bots: flags.bots,
      plugins: flags.plugins,
      mcp: flags.mcp,
      projects: flags.projects,
      skills: flags.skills,
      schedules: flags.schedules,
      default_timezone: flags.default_timezone,
      store: flags.store,
      models_timeout_ms: flags.models_timeout_ms,
      pair_base: flags.pair_base,
      events: None,
      provider_list: [],
      bot_list: [],
      project_list: [],
      skill_list: [],
      plugin_list: [],
      mcp_list: [],
      account_list: [],
      api_key_list: [],
      create_bot: None,
      create_project: None,
      create_project_touched: False,
      project_filter: FilterAllProjects,
      source_filter: FilterAllSources,
      pending_send: None,
      create_pending: False,
      view: initial_view,
      settings: initial_settings,
      settings_error: None,
      settings_manual: initial_manual,
      providers_seen: ui_settings.Loading,
      bots_seen: ui_settings.Loading,
      projects_seen: ui_settings.Loading,
      projects_gen: 0,
      skills_seen: ui_settings.Loading,
      skills_gen: 0,
      plugins_seen: ui_settings.Loading,
      plugins_gen: 0,
      mcp_seen: ui_settings.Loading,
      mcp_gen: 0,
      accounts_seen: ui_settings.Loading,
      accounts_gen: 0,
      api_keys_seen: ui_settings.Loading,
      api_keys_gen: 0,
      providers_enabled_last: False,
      suppress_autoselect: False,
      threads: [],
      threads_gen: 0,
      // A reload re-opens the client's last-selected thread: the page
      // shell persists it and supplies it on the /ws route. If it has since
      // vanished, `after_threads` drops it and the auto-selection rules
      // take over — same as any stale selection.
      selected: flags.thread,
      visit: 0,
      // The text the delta arm committed ahead of the worker's append
      // (see the ToolCallDelta arm): its authoritative stamp arrives on
      // the round's ToolCallAssembled and restamps the line.
      flushed: [],
      log: [],
      bubble: None,
      bubble_hidden: True,
      thinking: None,
      streaming: False,
      pending: [],
      loop: None,
      guard: False,
      turn_base: 0,
      composer: 0,
      model_label: "",
      tag_filter: "",
      filter_gen: 0,
      show_archived: False,
      rename_open: None,
      tags_open: None,
      menu_open: None,
      confirm_delete: None,
      confirm_delete_channels: None,
      archived_undo: None,
      pop: None,
      md_cache: dict.new(),
      channels: [],
      channel_ctx: None,
      // A selection whose channel-context resolution is still in flight
      // (set by selection changes whose target is NOT in the loaded
      // list — i.e. it can only be a channel; an in-list target is
      // already known-ordinary and never needs it). `after_threads`
      // keeps the selection while it matches, so a list refresh queued
      // BEFORE the selection change cannot drop a channel selection in
      // the window before its resolution lands. Boot sets None: the
      // connect cascade is one ordered closure (resolution before
      // list), so no window exists there. Cleared by the stamped reply
      // — Ok or Error alike: the window is over either way.
      channel_pending: None,
      pane_open: False,
      drawer_open: False,
      env_nodes: [],
      env_grants: [],
      env_generation: 0,
      grant_minted: None,
      grant_minting: False,
      env_error: None,
      env_loading: False,
      confirm_revoke: None,
      env_revoking: None,
      usage: None,
      compacting: False,
      stopping: False,
      stop_gen: 0,
      turn_notice: None,
      read_only_reason: None,
    )
  let schedule_events_eff = case auth.can_admin(flags.principal.role) {
    True -> schedule_events_effect(flags.schedules)
    False -> effect.none()
  }
  let boot_schedule_eff = case
    initial_view,
    auth.can_admin(flags.principal.role)
  {
    SettingsView, True ->
      settings_schedules.load_effect(flags.schedules)
      |> effect.map(fn(m) { Settings(ui_settings.SchedulesMsg(m)) })
    _, _ -> effect.none()
  }
  #(
    model,
    effect.batch([events_effect(), schedule_events_eff, boot_schedule_eff]),
  )
}

/// Create the long-lived thread-event subscription. The fresh subject is
/// stored in the model via `GotEvents`; the registry/thread lookups then
/// happen in ordinary effects.
fn events_effect() -> Effect(Msg) {
  server_component.select(fn(dispatch, subject: Subject(ThreadEvent)) {
    dispatch(GotEvents(subject))
    process.new_selector()
    |> process.select_map(subject, fn(delivery) {
      let thread.ThreadEvent(thread_id, visit, kind) = delivery
      ThreadScoped(thread_id, visit, from_thread_event(kind))
    })
  })
}

/// Subscribe this runtime to live `schedule_registry` mutations and run
/// transitions. The registry monitors the runtime process and prunes the
/// subscription automatically when the WebSocket closes.
fn schedule_events_effect(
  schedules: Option(Subject(schedule_registry.Msg)),
) -> Effect(Msg) {
  case schedules {
    None -> effect.none()
    Some(reg) ->
      server_component.select(fn(_dispatch, subject: Subject(Nil)) {
        schedule_registry.subscribe(reg, subject)
        process.new_selector()
        |> process.select_map(subject, fn(_) {
          Settings(ui_settings.SchedulesMsg(settings_schedules.RegistryChanged))
        })
      })
  }
}

pub fn update(model: Model, msg: Msg) -> #(Model, Effect(Msg)) {
  // Defense in depth (docs/plans/completed/auth.md §1.5): deny-by-default gate for
  // `readonly` principals — only pure display, navigation, server-event, and
  // Settings-delegated messages (which apply their own Account-only gate) pass;
  // any unclassified or future mutation message fails closed.
  case
    auth.can_mutate_threads(model.principal.role)
    || is_readonly_allowed_msg(msg)
  {
    False -> #(model, effect.none())
    True -> update_authorized(model, msg)
  }
}

fn is_readonly_allowed_msg(msg: Msg) -> Bool {
  case msg {
    Ignored
    | GotEvents(_)
    | ThreadScoped(_, _, _)
    | ProvidersLoaded(_)
    | ProvidersFailed(_)
    | BotsLoaded(_)
    | BotsFailed(_)
    | ProjectsLoaded(_, _)
    | ProjectsFailed(_, _)
    | SkillsLoaded(_, _)
    | SkillsFailed(_, _)
    | ProjectFilterChanged(_)
    | SourceFilterChanged(_)
    | PluginsLoaded(_, _)
    | PluginsFailed(_, _)
    | McpLoaded(_, _)
    | McpFailed(_, _)
    | AccountsLoaded(_, _)
    | AccountsFailed(_, _)
    | ApiKeysLoaded(_, _)
    | ApiKeysFailed(_, _)
    | SettingsToggled
    | OpenSettings(_)
    | RetryLoadProviders
    | RetryLoadBots
    | RetryLoadThreads
    | Settings(_)
    | ThreadsLoaded(_)
    | ThreadsRefreshed(_, _)
    | ThreadsFailed(_)
    | Select(_)
    | JoinReadOnly(_, _, _)
    | Hello(_, _)
    | UserEcho(_, _, _)
    | AssistantFull(_, _)
    | ReasoningFull(_)
    | Token(_)
    | Reasoning(_)
    | TurnDone(_)
    | TurnStopped(_)
    | TurnFailed(_, _)
    | MetaUpdated(_, _)
    | UsageUpdated(_)
    | CompactionStarted(_)
    | Compacted(_, _)
    | CompactionFinished(_, _)
    | ToolCallDelta(_, _, _, _)
    | ToolCallAssembled(_, _, _, _)
    | ToolResult(_, _, _, _)
    | LoopStatus(_, _, _)
    | ToolViewOpened(_)
    | ToolViewClosed
    | TagFilterChanged(_)
    | TagFilterSet(_)
    | ArchivedToggled
    | PaneToggled
    | DrawerToggled
    | DrawerClosed
    | ChannelRowSelected(_)
    | ChannelsLoaded(_, _)
    | ChannelResolved(_, _)
    | EnvLoaded(_, _, _, _)
    | EnvFailed(_, _, _) -> True
    _ -> False
  }
}

fn update_authorized(model: Model, msg: Msg) -> #(Model, Effect(Msg)) {
  case msg {
    Ignored -> #(model, effect.none())

    // Per-thread delivery filter — see the `ThreadScoped` msg. One level
    // of recursion applies (or drops) the inner event.
    ThreadScoped(thread_id, visit, event) ->
      case model.selected {
        Some(selected) if selected == thread_id && model.visit == visit ->
          update(model, event)
        _ ->
          case event {
            // Sidebar metadata is global by design: a title upgrade lands
            // while some OTHER client is mid-turn, and every connected
            // tab's sidebar must refresh. Applied wherever it lands.
            MetaUpdated(_, _) -> update(model, event)
            _ -> #(model, effect.none())
          }
      }

    GotEvents(subject) -> {
      // The connect point of a per-client runtime: the subscription
      // subject exists, so load everything (and re-Join the client's
      // thread — Hello + replay is idempotent). This is the old
      // ClientConnected arm minus the stale-view clearing a fresh model
      // makes unnecessary.
      //
      // No alias load fires here: the fresh model has no provider
      // selection yet (that is what `ProvidersLoaded` establishes), so
      // "no provider selected" means NOT LOADED, not "none exist" —
      // the connect-time alias effect that used to run here read it as
      // the latter and logged a bogus "no provider configured" note on
      // every fresh connection. Alias loads key off the provider load:
      // the first `ProvidersLoaded` re-aims the picker (None → some
      // enabled row) and fetches that row's models, so a transient
      // registry/model-list failure still refreshes on every reconnect.
      let model =
        Model(
          ..model,
          events: Some(subject),
          visit: model.visit + 1,
          projects_gen: model.projects_gen + 1,
          plugins_gen: model.plugins_gen + 1,
          mcp_gen: model.mcp_gen + 1,
          accounts_gen: case model.view {
            SettingsView -> model.accounts_gen + 1
            ChatView -> model.accounts_gen
          },
          api_keys_gen: case model.view {
            SettingsView -> model.api_keys_gen + 1
            ChatView -> model.api_keys_gen
          },
        )
      let settings_extras = case model.view {
        SettingsView ->
          case auth.can_admin(model.principal.role) {
            True -> [accounts_effect(model), api_keys_effect(model)]
            False -> [api_keys_effect(model)]
          }
        ChatView -> []
      }
      let base_effects = case model.selected {
        Some(id) -> [
          join_effect(model, id),
          // Provider metadata refreshes here: the load re-aims the
          // picker and pulls the selected provider's models with it.
          providers_effect(model),
          bots_effect(model),
          projects_effect(model),
          skills_effect(model),
          plugins_effect(model),
          mcp_effect(model),
          threads_effect(model),
        ]
        None -> [
          providers_effect(model),
          bots_effect(model),
          projects_effect(model),
          skills_effect(model),
          plugins_effect(model),
          mcp_effect(model),
          threads_effect(model),
        ]
      }
      let eff = effect.batch(list.append(base_effects, settings_extras))
      #(model, eff)
    }

    // ---- Providers: metadata only (P5; CRUD lives in ui_settings) ----
    ProvidersLoaded(providers) -> {
      let settings_error =
        clear_surface_error(
          model.settings_error,
          ui_settings.load_providers_error_prefix,
        )
      let model =
        Model(..model, provider_list: providers, settings_error: settings_error)
      let enabled = list.any(providers, fn(p) { p.enabled })
      // Prune stale provider load alerts on any successful load, and clear
      // the first-run "no provider configured" alert once an enabled provider
      // exists so returning to chat never greets the operator with a stale error.
      let pruned_log =
        list.filter(model.log, fn(line) {
          case line {
            AlertLine(text, _, _) ->
              !string.starts_with(text, ui_settings.load_providers_error_prefix)
              && {
                !enabled
                || text != "no provider configured — add one in Settings"
              }
            _ -> True
          }
        })
      let model = Model(..model, log: pruned_log)
      // A load that concludes there is no enabled provider notes the
      // chat log — only here, where "none exist" is actually known (a
      // bot needs a provider to exist, so this is first-run guidance
      // too). The note fires on the connection's first load and on the
      // TRANSITION from an enabled provider to none — never per refresh,
      // so ordinary Settings reloads while nothing is enabled cannot
      // stack duplicates in the log (`providers_enabled_seen` is the
      // transition detector).
      let no_provider_alert =
        AlertLine(
          text: "no provider configured — add one in Settings",
          detail: None,
          actions: [AlertOpenSettings(Some(ui_settings.ProvidersTab))],
        )
      let model = case
        enabled,
        model.providers_enabled_last,
        model.providers_seen
      {
        // The enabled-to-none transition is new information.
        False, True, _ -> Model(..model, log: [no_provider_alert, ..model.log])
        // The FIRST load concluding none is too; later empties are not.
        // `Loading` alone — never `Retrying`: a retried load that lands
        // empty must not re-log the note (the OCR review of R1).
        False, False, ui_settings.Loading ->
          Model(..model, log: [no_provider_alert, ..model.log])
        _, _, _ -> model
      }
      // First run: the connection's FIRST provider load arriving empty
      // auto-opens the Settings view on the Providers tab (the guided
      // path: a user must add a provider before bots are usable) —
      // unless the user toggled the view by hand. Later loads never
      // re-open it (a list that becomes empty mid-thread must not
      // hijack the chat view).
      let model = case
        auth.can_admin(model.principal.role),
        providers,
        model.providers_seen,
        model.settings_manual
      {
        // `Loading` alone — never `Retrying` (the OCR review of R1): a
        // retried load landing empty must not re-open or re-aim the
        // settings view; only the pristine first load guides admins.
        True, [], ui_settings.Loading, False ->
          Model(
            ..model,
            view: SettingsView,
            settings: ui_settings.select_tab(
              model.settings,
              ui_settings.ProvidersTab,
            ),
          )
        _, _, _, _ -> model
      }
      let model =
        Model(
          ..model,
          providers_seen: ui_settings.Loaded,
          providers_enabled_last: enabled,
        )
      #(model, effect.none())
    }

    ProvidersFailed(reason) -> {
      let text = ui_settings.load_providers_error_prefix <> " " <> reason
      // A failed first load is SETTLED (`F11`) — the tri-state marks the
      // direction: the section's failed-settled state (with Retry,
      // re-critique R1) replaces the false-empty copy, and the error
      // banner carries the failure story.
      case model.view {
        SettingsView -> #(
          Model(
            ..model,
            providers_seen: ui_settings.LoadFailed,
            settings_error: Some(text),
          ),
          effect.none(),
        )
        ChatView -> {
          // Repeated failures while a retry is in flight refresh the one
          // card instead of stacking duplicates (`replace_alert`, OCR Wave 6).
          let alert =
            AlertLine(text: text, detail: None, actions: [
              AlertRetryProviders,
              AlertOpenSettings(Some(ui_settings.ProvidersTab)),
            ])
          #(
            Model(
              ..model,
              providers_seen: ui_settings.LoadFailed,
              log: replace_alert(
                model.log,
                ui_settings.load_providers_error_prefix,
                alert,
              ),
            ),
            effect.none(),
          )
        }
      }
    }

    // ---- Bots (bots plan P1) ----
    BotsLoaded(bots) -> {
      let settings_error =
        clear_surface_error(
          model.settings_error,
          ui_settings.load_bots_error_prefix,
        )
      // The composer's picker re-aims (the pick_provider rule, bot
      // edition): a bot deleted elsewhere must not stay selected, and a
      // fresh or deselected picker falls to the FIRST bot — compose-new
      // is always one send away from live, with the selection changeable
      // until the send lands.
      let create_bot = case model.create_bot {
        Some(selected) ->
          case list.any(bots, fn(bot) { bot.id == selected }) {
            True -> model.create_bot
            False -> first_bot_id(bots)
          }
        None -> first_bot_id(bots)
      }
      let #(settings, settings_eff) =
        ui_settings.sync_edited_bot(
          model.settings,
          bots,
          model.providers,
          model.models_timeout_ms,
        )
      let pruned_log =
        list.filter(model.log, fn(line) {
          case line {
            AlertLine(text, _, _) ->
              !string.starts_with(text, ui_settings.load_bots_error_prefix)
            _ -> True
          }
        })
      #(
        Model(
          ..model,
          log: pruned_log,
          bot_list: bots,
          create_bot: create_bot,
          settings: settings,
          settings_error: settings_error,
          bots_seen: ui_settings.Loaded,
        ),
        effect.map(settings_eff, Settings),
      )
    }

    BotsFailed(reason) -> {
      let text = ui_settings.load_bots_error_prefix <> " " <> reason
      // A failed first load is SETTLED (`F11`) — same tri-state rule as
      // the provider arm above: the section shows its failed-settled
      // state (with Retry, re-critique R1) instead of a stuck "loading…"
      // or a false "No bots yet", and the error banner owns the story.
      case model.view {
        SettingsView -> #(
          Model(
            ..model,
            bots_seen: ui_settings.LoadFailed,
            settings_error: Some(text),
          ),
          effect.none(),
        )
        ChatView -> {
          let alert =
            AlertLine(text: text, detail: None, actions: [
              AlertRetryBots,
              AlertOpenSettings(Some(ui_settings.BotsTab)),
            ])
          #(
            Model(
              ..model,
              bots_seen: ui_settings.LoadFailed,
              log: replace_alert(
                model.log,
                ui_settings.load_bots_error_prefix,
                alert,
              ),
            ),
            effect.none(),
          )
        }
      }
    }

    CreateBotChanged(id) ->
      // The composer's bot picker (compose-new mode). A pure model
      // write: the uncontrolled textarea keeps its draft — changing
      // your mind about the bot must never cost you the typed text.
      case string.trim(id) {
        "" -> #(Model(..model, create_bot: None), effect.none())
        bot_id -> #(Model(..model, create_bot: Some(bot_id)), effect.none())
      }

    // ---- Projects (docs/plans/completed/projects.md, Phase 4) ----
    ProjectsLoaded(gen, projects) ->
      case gen == model.projects_gen {
        False -> #(model, effect.none())
        True -> {
          let settings_error =
            clear_surface_error(
              model.settings_error,
              ui_settings.load_projects_error_prefix,
            )
          let create_project = case model.create_project {
            Some(slug) ->
              case is_active_project(projects, slug) {
                True -> Some(slug)
                False -> None
              }
            None ->
              case model.selected, model.create_project_touched {
                None, False ->
                  default_create_project(model.project_filter, projects)
                _, _ -> None
              }
          }
          #(
            Model(
              ..model,
              project_list: projects,
              create_project: create_project,
              settings_error: settings_error,
              projects_seen: ui_settings.Loaded,
            ),
            effect.none(),
          )
        }
      }

    ProjectsFailed(gen, reason) ->
      case gen == model.projects_gen {
        False -> #(model, effect.none())
        True -> {
          let text = ui_settings.load_projects_error_prefix <> " " <> reason
          case model.view {
            SettingsView -> #(
              Model(
                ..model,
                projects_seen: ui_settings.LoadFailed,
                settings_error: Some(text),
              ),
              effect.none(),
            )
            ChatView -> #(
              Model(..model, projects_seen: ui_settings.LoadFailed),
              effect.none(),
            )
          }
        }
      }

    // ---- Skills (`docs/plans/skills.md`, Phase 1) ----
    SkillsLoaded(gen, skills) ->
      case gen == model.skills_gen {
        False -> #(model, effect.none())
        True -> {
          let settings_error =
            clear_surface_error(
              model.settings_error,
              ui_settings.load_skills_error_prefix,
            )
          #(
            Model(
              ..model,
              skill_list: skills,
              settings_error: settings_error,
              skills_seen: ui_settings.Loaded,
            ),
            effect.none(),
          )
        }
      }

    SkillsFailed(gen, reason) ->
      case gen == model.skills_gen {
        False -> #(model, effect.none())
        True -> {
          let text = ui_settings.load_skills_error_prefix <> " " <> reason
          case model.view {
            SettingsView -> #(
              Model(
                ..model,
                skills_seen: ui_settings.LoadFailed,
                settings_error: Some(text),
              ),
              effect.none(),
            )
            ChatView -> #(
              Model(..model, skills_seen: ui_settings.LoadFailed),
              effect.none(),
            )
          }
        }
      }

    ProjectFilterChanged(filter) -> {
      let create_project = case model.selected, model.create_project_touched {
        None, False -> default_create_project(filter, model.project_list)
        _, _ -> model.create_project
      }
      #(
        Model(..model, project_filter: filter, create_project: create_project),
        effect.none(),
      )
    }

    SourceFilterChanged(filter) -> #(
      Model(..model, source_filter: filter),
      effect.none(),
    )

    CreateProjectChanged(slug) ->
      case slug {
        None -> #(
          Model(..model, create_project: None, create_project_touched: True),
          effect.none(),
        )
        Some(raw) ->
          case string.trim(raw) {
            "" -> #(
              Model(..model, create_project: None, create_project_touched: True),
              effect.none(),
            )
            trimmed -> #(
              Model(
                ..model,
                create_project: Some(trimmed),
                create_project_touched: True,
              ),
              effect.none(),
            )
          }
      }

    PluginsLoaded(gen, plugins) ->
      case gen == model.plugins_gen {
        False -> #(model, effect.none())
        True -> #(
          Model(
            ..model,
            plugin_list: plugins,
            plugins_seen: ui_settings.Loaded,
            settings_error: clear_surface_error(
              model.settings_error,
              ui_settings.load_plugins_error_prefix,
            ),
          ),
          effect.none(),
        )
      }

    PluginsFailed(gen, reason) ->
      case gen == model.plugins_gen {
        False -> #(model, effect.none())
        True -> {
          let text = ui_settings.load_plugins_error_prefix <> " " <> reason
          #(
            Model(
              ..model,
              plugins_seen: ui_settings.LoadFailed,
              settings_error: case model.view {
                SettingsView -> Some(text)
                ChatView -> model.settings_error
              },
            ),
            effect.none(),
          )
        }
      }

    McpLoaded(gen, servers) ->
      case gen == model.mcp_gen {
        False -> #(model, effect.none())
        True -> #(
          Model(
            ..model,
            mcp_list: servers,
            mcp_seen: ui_settings.Loaded,
            settings_error: clear_surface_error(
              model.settings_error,
              ui_settings.load_mcp_error_prefix,
            ),
          ),
          effect.none(),
        )
      }

    AccountsLoaded(gen, accounts) ->
      case gen == model.accounts_gen {
        False -> #(model, effect.none())
        True -> #(
          Model(
            ..model,
            account_list: accounts,
            accounts_seen: ui_settings.Loaded,
            settings_error: clear_surface_error(
              model.settings_error,
              ui_settings.load_accounts_error_prefix,
            ),
          ),
          effect.none(),
        )
      }

    AccountsFailed(gen, reason) ->
      case gen == model.accounts_gen {
        False -> #(model, effect.none())
        True -> {
          let text = ui_settings.load_accounts_error_prefix <> " " <> reason
          #(
            Model(
              ..model,
              accounts_seen: ui_settings.LoadFailed,
              settings_error: case model.view {
                SettingsView -> Some(text)
                ChatView -> model.settings_error
              },
            ),
            effect.none(),
          )
        }
      }

    ApiKeysLoaded(gen, keys) ->
      case gen == model.api_keys_gen {
        False -> #(model, effect.none())
        True -> #(
          Model(
            ..model,
            api_key_list: keys,
            api_keys_seen: ui_settings.Loaded,
            settings_error: clear_surface_error(
              model.settings_error,
              ui_settings.load_api_keys_error_prefix,
            ),
          ),
          effect.none(),
        )
      }

    ApiKeysFailed(gen, reason) ->
      case gen == model.api_keys_gen {
        False -> #(model, effect.none())
        True -> {
          let text = ui_settings.load_api_keys_error_prefix <> " " <> reason
          #(
            Model(
              ..model,
              api_keys_seen: ui_settings.LoadFailed,
              settings_error: case model.view {
                SettingsView -> Some(text)
                ChatView -> model.settings_error
              },
            ),
            effect.none(),
          )
        }
      }

    McpFailed(gen, reason) ->
      case gen == model.mcp_gen {
        False -> #(model, effect.none())
        True -> {
          let text = ui_settings.load_mcp_error_prefix <> " " <> reason
          #(
            Model(
              ..model,
              mcp_seen: ui_settings.LoadFailed,
              settings_error: case model.view {
                SettingsView -> Some(text)
                ChatView -> model.settings_error
              },
            ),
            effect.none(),
          )
        }
      }

    SettingsToggled ->
      case model.view {
        SettingsView ->
          case ui_settings.guard_exit(model.settings) {
            #(guarded, False) -> #(
              Model(..model, settings: guarded),
              effect.none(),
            )
            #(guarded, True) -> {
              let next =
                Model(
                  ..model,
                  view: ChatView,
                  projects_gen: model.projects_gen + 1,
                  settings: case auth.can_admin(model.principal.role) {
                    True -> ui_settings.clear_status(guarded)
                    False ->
                      ui_settings.select_tab(guarded, ui_settings.AccountTab)
                      |> ui_settings.clear_status
                  },
                  settings_manual: True,
                  settings_error: None,
                  pane_open: False,
                  drawer_open: False,
                  grant_minted: None,
                  env_loading: False,
                  confirm_revoke: None,
                )
              #(
                next,
                effect.batch([
                  providers_effect(next),
                  bots_effect(next),
                  projects_effect(next),
                  threads_effect(next),
                ]),
              )
            }
          }
        ChatView -> {
          let next =
            Model(
              ..model,
              view: SettingsView,
              projects_gen: model.projects_gen + 1,
              skills_gen: model.skills_gen + 1,
              plugins_gen: model.plugins_gen + 1,
              mcp_gen: model.mcp_gen + 1,
              accounts_gen: model.accounts_gen + 1,
              api_keys_gen: model.api_keys_gen + 1,
              settings: case auth.can_admin(model.principal.role) {
                True -> ui_settings.clear_status(model.settings)
                False ->
                  ui_settings.select_tab(model.settings, ui_settings.AccountTab)
                  |> ui_settings.clear_status
              },
              settings_manual: True,
              pane_open: False,
              drawer_open: False,
              grant_minted: None,
              env_loading: False,
              confirm_revoke: None,
            )
          let eff = case auth.can_admin(model.principal.role) {
            True ->
              effect.batch([
                providers_effect(next),
                bots_effect(next),
                projects_effect(next),
                skills_effect(next),
                plugins_effect(next),
                mcp_effect(next),
                accounts_effect(next),
                api_keys_effect(next),
                settings_schedules.load_effect(next.schedules)
                  |> effect.map(fn(m) { Settings(ui_settings.SchedulesMsg(m)) }),
              ])
            False -> api_keys_effect(next)
          }
          #(next, eff)
        }
      }

    OpenSettings(tab) -> {
      let effective_tab = case auth.can_admin(model.principal.role) {
        True -> tab
        False -> Some(ui_settings.AccountTab)
      }
      let settings =
        case effective_tab {
          Some(target) -> ui_settings.select_tab(model.settings, target)
          None -> model.settings
        }
        |> ui_settings.clear_status
      let next =
        Model(
          ..model,
          view: SettingsView,
          plugins_gen: model.plugins_gen + 1,
          mcp_gen: model.mcp_gen + 1,
          accounts_gen: model.accounts_gen + 1,
          api_keys_gen: model.api_keys_gen + 1,
          settings: settings,
          settings_manual: True,
          pane_open: False,
          drawer_open: False,
          grant_minted: None,
          env_loading: False,
          confirm_revoke: None,
        )
      #(next, case auth.can_admin(model.principal.role) {
        True ->
          effect.batch([
            providers_effect(next),
            bots_effect(next),
            plugins_effect(next),
            mcp_effect(next),
            accounts_effect(next),
            api_keys_effect(next),
            settings_schedules.load_effect(next.schedules)
              |> effect.map(fn(m) { Settings(ui_settings.SchedulesMsg(m)) }),
          ])
        False -> api_keys_effect(next)
      })
    }

    // The chat alert cards' Retry (OCR review of R1): same lifecycle
    // reset as the Settings-surface retries — `Retrying`, so a Settings
    // visit mid-retry shows "loading…", not a stale failed state. The
    // card itself stays up (it IS the chat's retry-in-flight signal)
    // until the outcome prunes (success) or refreshes (failure) it.
    RetryLoadProviders -> #(
      Model(..model, providers_seen: ui_settings.Retrying),
      providers_effect(model),
    )

    RetryLoadBots -> #(
      Model(..model, bots_seen: ui_settings.Retrying),
      bots_effect(model),
    )

    RetryLoadThreads -> #(model, threads_effect(model))

    // Re-critique R1: the Settings surface's load retries. The banner's
    // Retry and the sections' failed-settled Retry buttons dispatch these
    // ui_settings msgs; the shell intercepts them BEFORE the sub-component
    // delegation because the reload effects, the seen flags, and the
    // surface banner are all SHELL state — `ui_settings.update` has none
    // of them. The seen flag re-enters `Loading` so the section shows
    // loading… instead of its failed state, and the matching surface
    // banner drops — the retry's own outcome re-arms both.
    Settings(ui_settings.LoadRetryProviders) -> {
      let settings_error =
        clear_surface_error(
          model.settings_error,
          ui_settings.load_providers_error_prefix,
        )
      #(
        Model(
          ..model,
          providers_seen: ui_settings.Retrying,
          settings_error: settings_error,
        ),
        providers_effect(model),
      )
    }

    Settings(ui_settings.LoadRetryBots) -> {
      let settings_error =
        clear_surface_error(
          model.settings_error,
          ui_settings.load_bots_error_prefix,
        )
      #(
        Model(
          ..model,
          bots_seen: ui_settings.Retrying,
          settings_error: settings_error,
        ),
        bots_effect(model),
      )
    }

    Settings(ui_settings.LoadRetryProjects) -> {
      let settings_error =
        clear_surface_error(
          model.settings_error,
          ui_settings.load_projects_error_prefix,
        )
      let next =
        Model(
          ..model,
          projects_seen: ui_settings.Retrying,
          projects_gen: model.projects_gen + 1,
          settings_error: settings_error,
        )
      #(next, projects_effect(next))
    }

    Settings(ui_settings.LoadRetrySkills) -> {
      let settings_error =
        clear_surface_error(
          model.settings_error,
          ui_settings.load_skills_error_prefix,
        )
      let next =
        Model(
          ..model,
          skills_seen: ui_settings.Retrying,
          skills_gen: model.skills_gen + 1,
          settings_error: settings_error,
        )
      #(next, skills_effect(next))
    }

    Settings(ui_settings.LoadRetryPlugins) -> {
      let settings_error =
        clear_surface_error(
          model.settings_error,
          ui_settings.load_plugins_error_prefix,
        )
      let next =
        Model(
          ..model,
          plugins_seen: ui_settings.Retrying,
          plugins_gen: model.plugins_gen + 1,
          settings_error: settings_error,
        )
      #(next, plugins_effect(next))
    }

    Settings(ui_settings.LoadRetryMcp) -> {
      let settings_error =
        clear_surface_error(
          model.settings_error,
          ui_settings.load_mcp_error_prefix,
        )
      let next =
        Model(
          ..model,
          mcp_seen: ui_settings.Retrying,
          mcp_gen: model.mcp_gen + 1,
          settings_error: settings_error,
        )
      #(next, mcp_effect(next))
    }

    Settings(ui_settings.LoadRetryAccounts) ->
      case auth.can_admin(model.principal.role) {
        False -> #(model, effect.none())
        True -> {
          let settings_error =
            clear_surface_error(
              model.settings_error,
              ui_settings.load_accounts_error_prefix,
            )
          let next =
            Model(
              ..model,
              accounts_seen: ui_settings.Retrying,
              accounts_gen: model.accounts_gen + 1,
              settings_error: settings_error,
            )
          #(next, accounts_effect(next))
        }
      }

    Settings(ui_settings.LoadRetryApiKeys) -> {
      let settings_error =
        clear_surface_error(
          model.settings_error,
          ui_settings.load_api_keys_error_prefix,
        )
      let next =
        Model(
          ..model,
          api_keys_seen: ui_settings.Retrying,
          api_keys_gen: model.api_keys_gen + 1,
          settings_error: settings_error,
        )
      #(next, api_keys_effect(next))
    }

    Settings(ui_settings.SchedulesMsg(settings_schedules.GoToBotsClicked)) ->
      case auth.can_admin(model.principal.role) {
        False -> #(model, effect.none())
        True ->
          update(model, Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
      }

    Settings(ui_settings.SchedulesMsg(sub_msg)) ->
      case auth.can_admin(model.principal.role) {
        False -> #(model, effect.none())
        True -> {
          let tab_active =
            model.view == SettingsView
            && model.settings.tab == ui_settings.SchedulesTab
          let #(next_sch, sch_eff, open_tid) =
            settings_schedules.update(
              model.settings.schedules,
              sub_msg,
              model.schedules,
              model.store,
              model.bot_list,
              model.default_timezone,
              tab_active,
            )
          let was_sch_dirty =
            settings_schedules.is_dirty(model.settings.schedules)
          let is_sch_dirty = settings_schedules.is_dirty(next_sch)
          let next_settings =
            ui_settings.State(
              ..model.settings,
              schedules: next_sch,
              status_notice: case option.is_some(next_sch.status) {
                True -> None
                False -> model.settings.status_notice
              },
              dialog_dirty: case was_sch_dirty, is_sch_dirty {
                _, True -> True
                True, False -> False
                False, False -> model.settings.dialog_dirty
              },
              discard_pending: case was_sch_dirty, is_sch_dirty {
                True, False -> None
                _, _ -> model.settings.discard_pending
              },
            )
          let mapped_eff =
            effect.map(sch_eff, fn(m) { Settings(ui_settings.SchedulesMsg(m)) })
          let delete_sync_eff = case sub_msg {
            settings_schedules.Deleted(_gen, deleted_id, Ok(Nil)) -> [
              effect.from(fn(_dispatch) {
                thread_registry.schedule_deleted(model.registry, deleted_id)
              }),
              threads_effect(model),
            ]
            _ -> []
          }
          case open_tid {
            None -> #(
              Model(..model, settings: next_settings),
              effect.batch([mapped_eff, ..delete_sync_eff]),
            )
            Some(tid) -> {
              // Exiting Settings directly into a schedule run's thread must
              // refresh the sidebar list (and supporting catalogs) just like
              // `SettingsToggled`: the run may have created `tid` while this
              // client sat in Settings, so without `threads_effect` the chat
              // pane joins `tid` while the sidebar stays stale until reload.
              // Bump `threads_gen` so any pre-click refresh cannot race ahead
              // of the new snapshot and drop `tid`.
              let closed =
                Model(
                  ..model,
                  view: ChatView,
                  threads_gen: model.threads_gen + 1,
                  projects_gen: model.projects_gen + 1,
                  settings: ui_settings.clear_status(next_settings),
                  settings_manual: True,
                  settings_error: None,
                  pane_open: False,
                  drawer_open: False,
                  grant_minted: None,
                  env_loading: False,
                  confirm_revoke: None,
                )
              let #(selected_model, select_eff) = update(closed, Select(tid))
              #(
                selected_model,
                effect.batch([
                  mapped_eff,
                  select_eff,
                  providers_effect(selected_model),
                  bots_effect(selected_model),
                  projects_effect(selected_model),
                  threads_effect(selected_model),
                  ..delete_sync_eff
                ]),
              )
            }
          }
        }
      }

    Settings(msg) -> {
      let prev_tab = model.settings.tab
      // The lifted Settings sub-component: delegate, then fold its
      // signals (list reload / bot cleanup / Settings-view alert) into this
      // model. The sub-effect rides along mapped back into `Settings`.
      let prev_had_error =
        option.is_some(model.settings.last_error)
        || option.is_some(model.settings.bot_last_error)
        || option.is_some(model.settings.project_last_error)
        || option.is_some(model.settings.skill_last_error)
        || option.is_some(model.settings.plugin_last_error)
        || option.is_some(model.settings.mcp_last_error)
      let #(settings, inner_eff, signals) =
        ui_settings.update(
          model.settings,
          msg,
          model.principal,
          model.store,
          model.providers,
          model.bots,
          model.plugins,
          model.mcp,
          model.projects,
          model.skills,
          model.models_timeout_ms,
        )
      let extra_schedule_eff = case
        auth.can_admin(model.principal.role),
        prev_tab != ui_settings.SchedulesTab,
        settings.tab == ui_settings.SchedulesTab
      {
        True, True, True -> [
          settings_schedules.load_effect(model.schedules)
          |> effect.map(fn(m) { Settings(ui_settings.SchedulesMsg(m)) }),
        ]
        _, _, _ -> []
      }
      let next_has_error =
        option.is_some(settings.last_error)
        || option.is_some(settings.bot_last_error)
        || option.is_some(settings.project_last_error)
        || option.is_some(settings.skill_last_error)
        || option.is_some(settings.plugin_last_error)
        || option.is_some(settings.mcp_last_error)
      let base_settings_error = case prev_had_error && !next_has_error {
        True -> None
        False -> model.settings_error
      }
      let #(model, signal_effs) =
        list.fold(
          signals,
          #(
            Model(
              ..model,
              settings: settings,
              settings_error: base_settings_error,
            ),
            [],
          ),
          fn(acc, signal) {
            let #(model, effs) = acc
            case signal {
              ui_settings.ProvidersChanged -> #(
                // A successful provider mutation clears only a
                // PROVIDER-surface banner: a still-relevant "could not load
                // bots: …" must survive it (`clear_surface_error`, OCR Wave 6).
                Model(
                  ..model,
                  settings_error: clear_surface_error(
                    model.settings_error,
                    ui_settings.load_providers_error_prefix,
                  ),
                ),
                [providers_effect(model), ..effs],
              )
              ui_settings.BotsChanged -> #(
                Model(
                  ..model,
                  settings_error: clear_surface_error(
                    model.settings_error,
                    ui_settings.load_bots_error_prefix,
                  ),
                ),
                [bots_effect(model), ..effs],
              )
              ui_settings.ProjectsChanged -> {
                let next =
                  Model(
                    ..model,
                    projects_gen: model.projects_gen + 1,
                    settings_error: clear_surface_error(
                      model.settings_error,
                      ui_settings.load_projects_error_prefix,
                    ),
                  )
                #(next, [projects_effect(next), ..effs])
              }
              ui_settings.SkillsChanged -> {
                let next =
                  Model(
                    ..model,
                    skills_gen: model.skills_gen + 1,
                    settings_error: clear_surface_error(
                      model.settings_error,
                      ui_settings.load_skills_error_prefix,
                    ),
                  )
                #(next, [skills_effect(next), ..effs])
              }
              ui_settings.ProjectDeleted(slug) -> {
                let next =
                  Model(
                    ..model,
                    create_project: case model.create_project == Some(slug) {
                      True -> None
                      False -> model.create_project
                    },
                    project_filter: case model.project_filter {
                      FilterProject(s) if s == slug -> FilterAllProjects
                      other -> other
                    },
                    threads_gen: model.threads_gen + 1,
                  )
                #(next, [threads_effect(next), ..effs])
              }
              ui_settings.PluginsChanged -> {
                let next =
                  Model(
                    ..model,
                    plugins_gen: model.plugins_gen + 1,
                    settings_error: clear_surface_error(
                      model.settings_error,
                      ui_settings.load_plugins_error_prefix,
                    ),
                  )
                #(next, [plugins_effect(next), ..effs])
              }
              ui_settings.McpChanged -> {
                let next =
                  Model(
                    ..model,
                    mcp_gen: model.mcp_gen + 1,
                    settings_error: clear_surface_error(
                      model.settings_error,
                      ui_settings.load_mcp_error_prefix,
                    ),
                  )
                #(next, [mcp_effect(next), ..effs])
              }
              ui_settings.AccountsChanged -> {
                let next =
                  Model(
                    ..model,
                    accounts_gen: model.accounts_gen + 1,
                    api_keys_gen: model.api_keys_gen + 1,
                    settings_error: clear_surface_error(
                      model.settings_error,
                      ui_settings.load_accounts_error_prefix,
                    ),
                  )
                #(next, [accounts_effect(next), api_keys_effect(next), ..effs])
              }
              ui_settings.ApiKeysChanged -> {
                let next =
                  Model(
                    ..model,
                    api_keys_gen: model.api_keys_gen + 1,
                    settings_error: clear_surface_error(
                      model.settings_error,
                      ui_settings.load_api_keys_error_prefix,
                    ),
                  )
                #(next, [api_keys_effect(next), ..effs])
              }
              ui_settings.BotRemoved(id) -> #(model, [
                // The bot delete already NULLed the stored rows (the
                // FK's SET NULL fired inside the delete itself); scrub
                // the thread registry's in-memory provenance mirror so
                // both summary halves stop reporting the dead id
                // before the next rehydration. The list reload rides
                // the paired BotsChanged signal.
                effect.from(fn(_dispatch) {
                  thread_registry.bot_deleted(model.registry, id)
                }),
                ..effs
              ])
              ui_settings.OpFailed(reason) -> #(
                // Wave 6 F13: surface Settings mutation errors inside a
                // visible alert banner in SettingsView instead of writing
                // into the hidden chat `#log`.
                Model(..model, settings_error: Some(reason)),
                effs,
              )
              ui_settings.ErrorCleared -> #(
                Model(..model, settings_error: None),
                effs,
              )
              ui_settings.ExitSettings -> {
                let next =
                  Model(
                    ..model,
                    view: ChatView,
                    settings: ui_settings.clear_status(model.settings),
                    settings_manual: True,
                    settings_error: None,
                    pane_open: False,
                    drawer_open: False,
                    grant_minted: None,
                    env_loading: False,
                    confirm_revoke: None,
                  )
                #(next, [
                  providers_effect(next),
                  bots_effect(next),
                  threads_effect(next),
                  ..effs
                ])
              }
            }
          },
        )
      #(
        model,
        effect.batch(list.append(
          [effect.map(inner_eff, Settings), ..extra_schedule_eff],
          signal_effs,
        )),
      )
    }

    ThreadsLoaded(summaries) -> apply_threads_loaded(model, summaries)

    ThreadsRefreshed(gen, summaries) ->
      case gen < model.threads_gen {
        True -> #(model, threads_effect(model))
        False -> apply_threads_loaded(model, summaries)
      }

    ThreadsFailed(reason) -> {
      let alert =
        AlertLine(
          text: "could not load threads: " <> reason,
          detail: None,
          actions: [AlertRetryThreads],
        )
      #(
        Model(
          ..model,
          log: replace_alert(model.log, "could not load threads:", alert),
        ),
        effect.none(),
      )
    }

    Select(id) ->
      case model.selected {
        Some(current) if current == id -> #(
          Model(..model, drawer_open: False),
          effect.none(),
        )
        _ -> select_with_primary(model, id, join_effect)
      }

    NewThreadToggled ->
      // The New button enters COMPOSE-NEW: deselect (the chat pane goes
      // blank) and mark the no-selection state deliberate, so a later
      // refresh must not auto-select a replacement (see `deselect`).
      // There is no separate panel anymore — the bot picker rides the
      // composer. The button can be clicked BEFORE the first thread list
      // arrives (the sidebar renders immediately on a fresh connection):
      // the deliberate mark must land then too, or the arriving list
      // auto-selects right over the compose-new state. Re-ask for fresh
      // providers, bots, and threads so the compose-new bot picker and
      // sidebar reflect any additions from another session.
      case model.selected {
        Some(current) -> {
          let next =
            Model(
              ..deselect(model, "new thread"),
              drawer_open: False,
              projects_gen: model.projects_gen + 1,
              create_project: default_create_project(
                model.project_filter,
                model.project_list,
              ),
              create_project_touched: False,
            )
          #(
            next,
            effect.batch([
              leave_effect(model, current),
              providers_effect(next),
              bots_effect(next),
              projects_effect(next),
              threads_effect(next),
            ]),
          )
        }
        // Already composing (or boot with an unloaded list): re-arm the
        // deliberate mark so the arriving list cannot auto-select over
        // the compose-new state.
        None -> {
          let next =
            Model(
              ..model,
              suppress_autoselect: True,
              drawer_open: False,
              archived_undo: None,
              menu_open: None,
              projects_gen: model.projects_gen + 1,
              create_project: default_create_project(
                model.project_filter,
                model.project_list,
              ),
              create_project_touched: False,
            )
          #(
            next,
            effect.batch([
              providers_effect(next),
              bots_effect(next),
              projects_effect(next),
              threads_effect(next),
            ]),
          )
        }
      }

    Created(summary) -> {
      // The worker's success reply (#88): the guard opens again before
      // anything else — a later create must be able to proceed — then
      // bump `threads_gen` (invalidating any in-flight refresh captured
      // before this creation), add the row (deduplicating against a
      // concurrent refresh that already listed it), and select the new
      // thread.
      let model =
        Model(
          ..model,
          threads: [
            summary,
            ..list.filter(model.threads, fn(t) { t.id != summary.id })
          ],
          threads_gen: model.threads_gen + 1,
          create_pending: False,
        )
      // COMPOSE-NEW: the stashed draft is the fresh thread's first
      // message. Lustre's `effect.batch` reverses its synchronous task
      // list (and explicitly guarantees no order), so batching
      // `join_effect` with `send_effect` sent the turn BEFORE
      // subscribing — dropping initial tokens streamed before Join
      // landed. When a draft rides along, sequence Join strictly BEFORE
      // Send inside ONE effect (`join_and_send_effect`) so the
      // subscription is registered in the thread actor's mailbox ahead
      // of `thread.send_message`.
      case model.pending_send {
        Some(text) -> {
          let #(next, eff) = select_for_create(model, summary.id, text)
          #(Model(..next, pending_send: None), eff)
        }
        None -> update(model, Select(summary.id))
      }
    }

    CreateFailed(reason) -> {
      // The worker's failure reply (#88) clears the guard too: a refused
      // create must not lock the composer — the alert is the user's cue
      // to fix Settings or retry. The stashed draft clears with it (the
      // visible draft in the untouched textarea survives — no re-key
      // happened — so the user can just send again once the problem is fixed).
      // The tab pick reads only the reason's own tokens: a bot-shaped
      // refusal targets BotsTab; every generic reason ("thread unavailable:
      // …", crash text) lands on ProvidersTab — the most common
      // misconfiguration — instead of presuming a bot problem (OCR Wave 6).
      // Whole-token match, so "both"/"bottleneck" never pick BotsTab
      // (cubic PR review).
      let tab = case contains_word(string.lowercase(reason), "bot") {
        True -> ui_settings.BotsTab
        False -> ui_settings.ProvidersTab
      }
      #(
        Model(..model, create_pending: False, pending_send: None, log: [
          AlertLine(
            text: "could not create thread: " <> reason,
            detail: Some("Your draft was kept in the composer."),
            actions: [AlertOpenSettings(Some(tab))],
          ),
          ..model.log
        ]),
        effect.none(),
      )
    }

    SendRequested(text) -> {
      let text = string.trim(text)
      case selected_archived(model) || is_read_only(model) {
        True -> #(model, effect.none())
        False ->
          case compaction.parse_command(text) {
            Some(compaction.Compact(focus)) ->
              case model.streaming || model.compacting || model.create_pending {
                True -> #(model, effect.none())
                False ->
                  case model.selected {
                    None -> #(
                      Model(..model, log: [
                        NoteLine(False, "Nothing to compact in a new thread"),
                        ..model.log
                      ]),
                      effect.none(),
                    )
                    Some(thread_id) ->
                      case compaction.validate_focus(focus) {
                        Error(_) -> #(
                          Model(..model, log: [
                            NoteLine(
                              True,
                              "Compact instructions must be at most "
                                <> int.to_string(compaction.max_focus_chars)
                                <> " characters",
                            ),
                            ..model.log
                          ]),
                          effect.none(),
                        )
                        Ok(clean_focus) -> #(
                          Model(..model, compacting: True),
                          compact_effect(model, thread_id, clean_focus, True),
                        )
                      }
                  }
              }
            None ->
              case
                text,
                model.streaming || model.compacting,
                model.selected,
                model.create_pending
              {
                // Empty text: nothing to send in either mode.
                "", _, _, _ -> #(model, effect.none())
                // The streaming/compacting guard: a turn or manual compact is in flight.
                _, True, _, _ -> #(model, effect.none())
                // The create guard (compose-new): the bot-sourced create is in
                // flight; its `Created` reply will send the stashed draft.
                _, _, _, True -> #(model, effect.none())
                // A selected thread: the ordinary send.
                text, False, Some(_), False -> #(
                  model,
                  send_effect(model, text),
                )
                // COMPOSE-NEW: the text starts the thread. The picked bot sources
                // the create (bots-required — there is no provider+model shape);
                // the draft is stashed so `Created` can send it into the fresh
                // thread. The textarea is NOT re-keyed here: the visible draft
                // and the stash stay the same text, and changing the bot picker
                // meanwhile is just a model write — the draft survives every
                // change of mind (requirement: type first, pick the bot second).
                text, False, None, False ->
                  case model.create_bot {
                    Some(bot_id) -> #(
                      Model(
                        ..model,
                        create_pending: True,
                        pending_send: Some(text),
                        archived_undo: None,
                      ),
                      create_from_bot_effect(model, bot_id),
                    )
                    // No bot to source the thread from: the picker is empty
                    // (no bots exist yet) and the composer is disabled — the
                    // defensive arm stays a no-op.
                    None -> #(model, effect.none())
                  }
              }
          }
      }
    }

    // Rotate the keyed composer so the client replaces the textarea with a
    // fresh, empty one (and re-focuses it via its autofocus attribute).
    SendAccepted -> #(
      Model(
        ..model,
        composer: model.composer + 1,
        streaming: True,
        stopping: False,
        turn_notice: None,
      ),
      effect.none(),
    )

    SendRejected(reason) -> {
      let note = case reason {
        "busy" -> "a reply is already streaming — stop it first"
        "gone" -> "thread ended"
        other -> "send failed: " <> other
      }
      #(Model(..model, log: [NoteLine(True, note), ..model.log]), effect.none())
    }

    JoinReadOnly(id, visit, reason) ->
      case model.selected == Some(id) && model.visit == visit {
        True -> #(Model(..model, read_only_reason: Some(reason)), effect.none())
        False -> #(model, effect.none())
      }

    // Only rotate the composer here; `compacting` is armed on dispatch and
    // cleared by `CompactionFinished` / `CompactRejected` so a fast compaction
    // finishing before `CompactAccepted` arrives cannot re-lock the composer.
    CompactAccepted -> #(
      Model(..model, composer: model.composer + 1),
      effect.none(),
    )

    // Accepted compaction triggered from Thread Info: preserve the composer's
    // uncontrolled draft (do not rotate `model.composer`).
    PaneCompactAccepted -> #(model, effect.none())

    PaneCompactRequested ->
      case
        selected_archived(model) || is_read_only(model),
        model.streaming
        || model.compacting
        || model.create_pending
        || model.grant_minting,
        model.selected
      {
        False, False, Some(thread_id) -> #(
          Model(
            ..model,
            compacting: True,
            pane_open: False,
            grant_minted: None,
            env_loading: False,
            confirm_revoke: None,
            turn_notice: None,
          ),
          compact_effect(model, thread_id, None, False),
        )
        _, _, _ -> #(model, effect.none())
      }

    CompactRejected(reason) -> {
      let #(is_err, note) = case reason {
        "busy" -> #(
          True,
          "a reply or compaction is already in progress — stop it first",
        )
        "nothing_to_compact" -> #(
          False,
          "Not enough conversation history to compact yet",
        )
        "focus_too_long" -> #(
          True,
          "Compact instructions must be at most "
            <> int.to_string(compaction.max_focus_chars)
            <> " characters",
        )
        "gone" -> #(True, "thread ended")
        other -> #(True, "compact failed: " <> other)
      }
      #(
        Model(..model, compacting: False, stopping: False, log: [
          NoteLine(is_err, note),
          ..model.log
        ]),
        effect.none(),
      )
    }

    StopRequested ->
      case { model.streaming || model.compacting } && !model.stopping {
        True -> {
          // A worker hung past every cancel path (a stream honoring neither
          // the cancel signal nor any read timeout) never emits a terminal
          // event: the watchdog self-settles the arm after a few seconds so
          // `#stop` re-arms, and `stop_gen` keeps a stale settlement from
          // clearing a LATER stop's flag (OCR Wave 6).
          let gen = model.stop_gen + 1
          #(
            Model(..model, stopping: True, stop_gen: gen),
            effect.batch([stop_effect(model, gen), stop_watchdog_effect(gen)]),
          )
        }
        False -> #(model, effect.none())
      }

    StopSettled(gen) ->
      case model.stopping && gen == model.stop_gen {
        True -> #(Model(..model, stopping: False), effect.none())
        False -> #(model, effect.none())
      }

    Hello(name, usage) -> #(
      Model(
        ..model,
        model_label: name,
        usage: Some(usage),
        streaming: model.streaming
          || case model.selected {
            Some(id) ->
              case list.find(model.threads, fn(s) { s.id == id }) {
                Ok(summary) -> summary.streaming
                Error(_) -> False
              }
            None -> False
          },
      ),
      effect.none(),
    )

    UserEcho(text, at, author) -> #(
      Model(
        ..model,
        log: [UserLine(text, author, at), ..model.log],
        // A bot-delivered line (issue #122) renders its body through the
        // same security-safe markdown renderer as assistant turns; parse
        // once here, at the echo every path (live, mid-turn join, reload
        // replay) delivers, and the view reads the cached tree.
        md_cache: case author {
          Some(_) -> dict.insert(model.md_cache, text, markdown.render(text))
          None -> model.md_cache
        },
        // The user message marks the start of a (possibly live) turn: lines
          // beyond this point belong to it and roll back on a failed turn.
          turn_base: list.length(model.log) + 1,
        // A new turn is beginning: drop any open popup. Call ids are only
        // unique WITHIN a turn (providers may omit ids, and the loop's
        // fallback `call_<index>` restarts at 0 every turn), so a popup
        // left open across turns could silently switch to the new turn's
        // same-named call. The user can re-click the chip.
        pop: None,
        turn_notice: None,
      ),
      effect.none(),
    )

    // A committed assistant turn replayed from history (or seen by a
    // second tab). Text that renders to nothing under markdown — a model's
    // bare leading/trailing newlines beside tool calls is the live case —
    // is skipped wholesale: an AssistantLine for it would be an empty
    // tinted pill, and the live commit path skips the same shapes, so
    // replay and live display stay identical.
    AssistantFull(text, at) -> {
      let elements = markdown.render(text)
      case elements {
        [] -> #(model, effect.none())
        _ -> #(
          Model(
            ..model,
            log: [AssistantLine(text, at), ..model.log],
            md_cache: dict.insert(model.md_cache, text, elements),
          ),
          effect.none(),
        )
      }
    }

    ReasoningFull(text) -> #(
      Model(..model, log: [ReasoningLine(text), ..model.log]),
      effect.none(),
    )

    // Reasoning streams ahead of the content bubble and accumulates in
    // its own buffer — the display twin of the loop's reasoning cell.
    Reasoning(text) -> {
      let thinking = case model.thinking {
        Some(acc) -> Some(acc <> text)
        None -> Some(text)
      }
      #(Model(..model, thinking: thinking, streaming: True), effect.none())
    }

    // The first content token ends the reasoning phase: commit the
    // thinking buffer as a line (pushed BEFORE the bubble's own eventual
    // commit, so it renders above the text it preceded).
    Token(text) -> {
      let model = commit_thinking(model)
      let bubble = case model.bubble {
        Some(acc) -> Some(acc <> text)
        None -> Some(text)
      }
      // The live bubble's visibility uses the SAME render-empty decision
      // the commit and replay paths apply — a cheaper whitespace check
      // would show trim-nonempty text (a lone footnote definition, say)
      // that vanishes at commit. Decided here, when the bubble changes,
      // so the per-token view render never reparses the accumulated
      // text; once visible it stays visible, so the parse only runs
      // while the bubble is still render-empty.
      let bubble_hidden = case model.bubble_hidden {
        False -> False
        True -> markdown.render(option.unwrap(bubble, "")) == []
      }
      #(
        Model(
          ..model,
          bubble: bubble,
          bubble_hidden: bubble_hidden,
          streaming: True,
        ),
        effect.none(),
      )
    }

    TurnDone(at) -> #(
      Model(
        ..finish_turn(model, CommitBubble(at)),
        turn_notice: Some("Reply complete"),
      ),
      threads_effect(model),
    )

    TurnStopped(at) -> #(
      Model(
        ..finish_turn(model, CommitBubble(at)),
        turn_notice: Some("Reply stopped"),
      ),
      threads_effect(model),
    )

    // Server-side metadata change (title upgrade): the payload is display
    // metadata — the refresh re-reads the whole list from the registry, so
    // every subscribed tab's sidebar re-renders with the new title. Titles
    // render as text nodes, so hostile model output stays inert.
    MetaUpdated(_title, _tags) -> #(model, threads_effect(model))

    UsageUpdated(usage) -> #(Model(..model, usage: Some(usage)), effect.none())

    CompactionStarted(trigger) ->
      case trigger {
        transcript.ManualCompact -> #(
          Model(..model, compacting: True, turn_notice: None),
          effect.none(),
        )
        // Overflow recovery supersedes a FAILED turn whose terminal event
        // is suppressed (§6.4): roll the failed attempt's uncommitted
        // display back to the user line here — same shape as a non-guard
        // `TurnFailed` — so the retry's tokens rebuild the bubble over a
        // clean log instead of leaving abandoned tool chips behind
        // (CodeRabbit PR review).
        transcript.OverflowCompact -> {
          let model =
            Model(
              ..settle_flushed(model, None),
              log: rollback_log(model.log, model.turn_base),
              bubble: None,
              bubble_hidden: True,
              thinking: None,
              pop: None,
              pending: [],
              loop: None,
              turn_notice: None,
            )
          #(model, effect.none())
        }
        // Background auto-compaction is invisible.
        transcript.AutoCompact -> #(model, effect.none())
      }

    Compacted(checkpoint, kept_user_messages) -> #(
      Model(
        ..model,
        log: insert_compaction_line(model.log, checkpoint, kept_user_messages),
      ),
      effect.none(),
    )

    CompactionFinished(trigger, error) -> {
      let model = case trigger {
        transcript.ManualCompact ->
          Model(..model, compacting: False, stopping: False)
        _ -> model
      }
      let model = case trigger, error {
        transcript.ManualCompact, None ->
          Model(..model, turn_notice: Some("Context compacted"))
        transcript.ManualCompact, Some("cancelled") ->
          Model(..model, turn_notice: Some("Compaction cancelled"), log: [
            NoteLine(False, "Compaction cancelled"),
            ..model.log
          ])
        transcript.ManualCompact, Some(reason) ->
          Model(..model, turn_notice: None, log: [
            NoteLine(True, "Compaction failed: " <> reason),
            ..model.log
          ])
        _, _ -> model
      }
      #(model, effect.none())
    }

    // A tool call's arguments are streaming in fragments. Any assistant
    // text seen so far belongs *before* the call (the loop commits text at
    // assembly time), so the bubble is committed first; the fragments then
    // accumulate into a pending card keyed by the chunk index. The
    // thinking buffer defers to the assembly commit unless text already
    // commits it: on a stop the loop commits only non-empty text (with
    // its reasoning), so with no text yet an early commit here would
    // orphan the reasoning line after a stop.
    ToolCallDelta(index, id, name, fragment) -> {
      // Commit the bubble with NO timestamp yet: the worker has not
      // appended (and stamped) the round's message at fragment time — its
      // instant does not exist. The authoritative stamp arrives on the
      // round's `ToolCallAssembled` and restamps this line (see `flushed`);
      // a Stop landing first restamps via the terminal event instead. No
      // UI clock read anywhere.
      let model = case model.bubble {
        Some(text) ->
          Model(..model, flushed: [text, ..model.flushed])
          |> commit_thinking
          |> commit_bubble(None)
        None -> model
      }
      let pending =
        upsert_pending(model.pending, PendingCall(index, id, name, fragment))
      #(Model(..model, pending: pending, streaming: True), effect.none())
    }

    // The call is assembled and about to execute: drop its pending card
    // (and any sibling fragments — the "tools" phase boundary clears the
    // rest), then commit a running card for the stable id.
    ToolCallAssembled(id, name, arguments, at) -> {
      // The loop's flush stamp has arrived: first restamp the line the
      // delta arm committed ahead of the append (matching by text — the
      // exact string this connection committed — so an older unstamped
      // line can never be hit), then commit anything still in the bubble
      // (the empty-arguments case: no fragments ever fired, so this is
      // its first commit) with the stamp directly.
      let model =
        Model(
          ..model,
          flushed: [],
          log: restamp_flushed(model.log, model.flushed, at),
        )
      let model = model |> commit_thinking |> commit_bubble(at)
      let pending = drop_pending(model.pending, id, name)
      // If the popup was open on the call that just assembled, its
      // resolution source (the pending entry) is about to disappear:
      // migrate the selection to the stable id so the popup stays live
      // through execution and completion. Same id-or-name match as
      // drop_pending above.
      let pop = case model.pop {
        Some(PendingPop(index)) ->
          case
            list.find(model.pending, fn(call) {
              call.id == Some(id) || call.name == Some(name)
            })
          {
            Ok(assembled) if assembled.index == index -> Some(CallPop(id))
            _ -> model.pop
          }
        _ -> model.pop
      }
      #(
        Model(..model, pending: pending, pop: pop, log: [
          ToolLine(id, name, arguments, ToolRunning, None),
          ..model.log
        ]),
        effect.none(),
      )
    }

    // The tool finished: attach the compact result preview to the matching
    // card (live or replayed). An unmatched result becomes a completed card
    // of its own — replay guarantees ordering, this is just belt and braces.
    ToolResult(id, name, ok, content) -> {
      let line = ToolLine(id, name, "", ToolDone(ok), Some(content))
      let log = attach_result(model.log, id, line)
      #(Model(..model, log: log), effect.none())
    }

    // Iteration status drives the chip above the composer. The "tools"
    // phase boundary is also when leftover pending fragments are stale.
    LoopStatus(iteration, max, phase) -> {
      let pending = case phase {
        "tools" -> []
        _ -> model.pending
      }
      let guard = case phase {
        "guard" -> True
        _ -> model.guard
      }
      #(
        Model(
          ..model,
          pending: pending,
          guard: guard,
          loop: Some(LoopState(iteration, max, phase)),
          turn_notice: None,
        ),
        effect.none(),
      )
    }

    ToolViewOpened(pop) -> #(
      Model(
        ..model,
        pop: Some(pop),
        pane_open: False,
        grant_minted: None,
        env_loading: False,
        confirm_revoke: None,
      ),
      effect.none(),
    )

    ToolViewClosed -> #(Model(..model, pop: None), effect.none())

    // Terminal failures: how much of the turn survives depends on what the
    // server committed. After the guard tripped, the final partial text and
    // all completed tool rounds ARE committed (only the trailing,
    // never-run call is dropped); any other failure commits nothing, so the
    // whole turn's display rolls back to the user line and the partial
    // bubble is discarded.
    TurnFailed(reason, at) -> {
      let was_guard = model.guard
      let rolled_back =
        !was_guard
        && {
          list.length(model.log) > model.turn_base
          || option.is_some(model.bubble)
          || option.is_some(model.thinking)
          || model.pending != []
        }
      let model = case was_guard {
        // The guard committed: the surviving bubble carries the thread's
        // own stamp, exactly as a replay of that transcript will.
        True -> commit_turn_output(settle_flushed(model, at), at)
        False ->
          // Nothing committed — the whole turn's display rolls back, so
          // the pending flush goes with it (unrestamped, like its line).
          Model(
            ..settle_flushed(model, None),
            log: rollback_log(model.log, model.turn_base),
            bubble: None,
            bubble_hidden: True,
            thinking: None,
            // Nothing committed — any popup on this turn's calls now
            // points at rolled-back lines; drop it with the rest.
            pop: None,
          )
      }
      let detail = case rolled_back {
        True -> Some("Partial output was rolled back.")
        False -> None
      }
      let retry_actions = case was_guard, model.log {
        False, [UserLine(prompt, None, _), ..] -> [AlertRetrySend(prompt)]
        _, _ -> []
      }
      let settings_actions = case
        !was_guard && is_provider_or_bot_error(reason)
      {
        True -> [AlertOpenSettings(Some(ui_settings.ProvidersTab))]
        False -> []
      }
      let alert =
        AlertLine(
          text: "turn failed: " <> reason,
          detail: detail,
          actions: list.append(retry_actions, settings_actions),
        )
      #(
        Model(
          ..model,
          pending: [],
          loop: None,
          guard: False,
          streaming: False,
          stopping: False,
          turn_notice: None,
          log: [alert, ..model.log],
        ),
        threads_effect(model),
      )
    }

    // ---- Thread organization (registry metadata mutations) ----
    TagFilterChanged(text) -> #(Model(..model, tag_filter: text), effect.none())

    TagFilterSet(text) -> #(
      Model(..model, tag_filter: text, filter_gen: model.filter_gen + 1),
      effect.none(),
    )

    ArchivedToggled -> #(
      Model(..model, show_archived: !model.show_archived),
      effect.none(),
    )

    RenameToggled(id) -> #(
      Model(
        ..model,
        rename_open: ui_settings.toggle_open(model.rename_open, id),
        tags_open: None,
        menu_open: None,
        confirm_delete: None,
        confirm_delete_channels: None,
      ),
      effect.none(),
    )

    RenameRequested(id, text) -> {
      // Close the editor regardless; an empty rename is a no-op.
      let model = Model(..model, rename_open: None)
      case string.trim(text) {
        "" -> #(model, effect.none())
        title -> #(
          model,
          mutate_effect(model, fn(registry) {
            thread_registry.set_title(registry, id, title)
          }),
        )
      }
    }

    TagsToggled(id) -> #(
      Model(
        ..model,
        tags_open: ui_settings.toggle_open(model.tags_open, id),
        rename_open: None,
        menu_open: None,
        confirm_delete: None,
        confirm_delete_channels: None,
      ),
      effect.none(),
    )

    TagsEdited(id, raw) -> #(
      Model(..model, tags_open: None),
      mutate_effect(model, fn(registry) {
        thread_registry.set_tags(registry, id, parse_tags(raw))
      }),
    )

    MenuToggled(id) -> #(
      Model(
        ..model,
        menu_open: ui_settings.toggle_open(model.menu_open, id),
        rename_open: None,
        tags_open: None,
        confirm_delete: None,
        confirm_delete_channels: None,
      ),
      effect.none(),
    )

    PinToggled(id) -> {
      let pinned = case summary_by_id(model, id) {
        Ok(summary) -> summary.pinned
        Error(_) -> False
      }
      #(
        Model(..model, menu_open: None),
        mutate_effect(model, fn(registry) {
          thread_registry.set_pinned(registry, id, !pinned)
        }),
      )
    }

    Archived(id, archived) -> {
      // Archiving the OPEN thread ends the visit: the selection clears
      // (the row is soft-hidden, so a kept selection would highlight
      // nothing while the chat pane keeps showing the archived content —
      // the ghost-selection bug), the pane goes blank, and the refresh
      // that the registry write triggers must not auto-select a
      // replacement (see `deselect`). An inline "Thread archived — [Undo]"
      // banner lets the operator recover in one click (Wave 3 F17).
      // Archiving any OTHER thread — or restoring — leaves the selection
      // alone.
      case archived, model.selected {
        True, Some(current) if current == id -> {
          let title = case summary_by_id(model, id) {
            Ok(summary) -> display_title(summary)
            Error(_) -> "Untitled thread"
          }
          let next =
            Model(
              ..deselect(model, "no thread selected"),
              archived_undo: Some(#(id, title)),
              drawer_open: False,
              rename_open: None,
              tags_open: None,
              menu_open: None,
              confirm_delete: None,
              confirm_delete_channels: None,
            )
          #(
            next,
            effect.batch([
              leave_effect(model, current),
              archive_mutate_effect(next, id, fn(registry) {
                thread_registry.set_archived(registry, id, archived)
              }),
            ]),
          )
        }
        _, _ -> {
          let archived_undo = case archived, model.archived_undo {
            False, Some(#(undo_id, _)) if undo_id == id -> None
            _, existing -> existing
          }
          let next =
            Model(
              ..model,
              archived_undo: archived_undo,
              menu_open: case model.menu_open {
                Some(open_id) if open_id == id -> None
                other -> other
              },
            )
          #(
            next,
            archive_mutate_effect(next, id, fn(registry) {
              thread_registry.set_archived(registry, id, archived)
            }),
          )
        }
      }
    }

    ArchiveFailed(id, reason) -> {
      // The archive mutation refused: NOTHING was archived, so the
      // optimistic state `Archived` armed is now false — the Undo banner
      // claims an archive that never happened, and the open thread's
      // selection was cleared for nothing. Clear the banner (armed for this
      // exact id only) and re-open the still-active row, guarded like
      // `ArchiveUndoRestored` so a selection or compose-new the user entered
      // while the mutation was in flight is never hijacked.
      let was_armed = case model.archived_undo {
        Some(#(undo_id, _)) if undo_id == id -> True
        _ -> False
      }
      let next =
        Model(..model, archived_undo: case was_armed {
          True -> None
          False -> model.archived_undo
        })
      let note = NoteLine(True, "thread update failed: " <> reason)
      case
        was_armed,
        model.selected,
        list.any(model.threads, fn(s) { s.id == id })
      {
        // Re-open the still-active row. `Select` resets the log (a new
        // visit), so the failure note is re-applied on top of the fresh
        // pane state — the user must still learn the archive failed.
        True, None, True -> {
          let #(selected, effect) = update(next, Select(id))
          #(Model(..selected, log: [note, ..selected.log]), effect)
        }
        _, _, _ -> #(Model(..next, log: [note, ..model.log]), effect.none())
      }
    }

    ArchiveUndoRequested(id) -> #(model, undo_archive_effect(model, id))

    ArchiveUndoRestored(id) -> {
      // Only re-open if the Undo banner is still armed for this exact id,
      // nothing else has been selected, and the refreshed thread list still
      // contains the restored row (prevents hijacking compose-new after an
      // intervening New/Dismiss/Send or selecting a concurrently vanished id).
      let still_armed = case model.archived_undo {
        Some(#(undo_id, _)) if undo_id == id -> True
        _ -> False
      }
      let next = case still_armed {
        True -> Model(..model, archived_undo: None)
        False -> model
      }
      case
        still_armed,
        model.selected,
        list.any(model.threads, fn(s) { s.id == id })
      {
        True, None, True -> update(next, Select(id))
        _, _, _ -> #(next, effect.none())
      }
    }

    ArchiveUndoFailed(id, reason) -> {
      let archived_undo = case model.archived_undo {
        Some(#(undo_id, _)) if undo_id == id -> None
        other -> other
      }
      #(
        Model(..model, archived_undo: archived_undo, log: [
          NoteLine(True, "thread update failed: " <> reason),
          ..model.log
        ]),
        effect.none(),
      )
    }

    ArchiveUndoDismissed -> #(
      Model(..model, archived_undo: None),
      effect.none(),
    )

    DeleteRequested(id) -> {
      // Seed immediately from `model.channels` when arming delete on the
      // currently open ordinary thread (zero flicker), and always query
      // the registry for the freshest child-channel count so unselected
      // threads and newly spawned channels show the CASCADE warning too.
      let seeded = case model.selected, model.channel_ctx {
        Some(sel), None if sel == id -> Some(list.length(model.channels))
        _, _ -> None
      }
      let next =
        Model(
          ..model,
          confirm_delete: Some(id),
          confirm_delete_channels: seeded,
          rename_open: None,
          tags_open: None,
          menu_open: None,
        )
      #(next, delete_channels_effect(next, id))
    }

    DeleteChannelsLoaded(id, count) ->
      case model.confirm_delete {
        Some(armed) if armed == id -> #(
          Model(..model, confirm_delete_channels: Some(count)),
          effect.none(),
        )
        _ -> #(model, effect.none())
      }

    DeleteCancelled -> #(
      Model(..model, confirm_delete: None, confirm_delete_channels: None),
      effect.none(),
    )

    DeleteConfirmed(id) -> {
      let archived_undo = case model.archived_undo {
        Some(#(undo_id, _)) if undo_id == id -> None
        existing -> existing
      }
      let next =
        Model(
          ..model,
          confirm_delete: None,
          confirm_delete_channels: None,
          menu_open: None,
          archived_undo: archived_undo,
        )
      #(
        next,
        mutate_effect(next, fn(registry) {
          thread_registry.delete_thread(registry, id)
        }),
      )
    }

    ThreadOpFailed(reason) -> #(
      Model(..model, log: [
        NoteLine(True, "thread update failed: " <> reason),
        ..model.log
      ]),
      effect.none(),
    )

    // ---- Thread info pane (bot-channels plan Phase 2, #123) ----
    DrawerToggled -> #(
      Model(..model, drawer_open: !model.drawer_open),
      effect.none(),
    )

    DrawerClosed -> #(Model(..model, drawer_open: False), effect.none())

    PaneToggled -> {
      let opening = !model.pane_open
      let should_load =
        opening
        && option.is_some(model.selected)
        && option.is_none(model.env_revoking)
      let next =
        Model(
          ..model,
          pane_open: opening,
          drawer_open: False,
          pop: case opening {
            True -> None
            False -> model.pop
          },
          // Closing retires the one-time mint display (the "shown once"
          // promise): the URL is a LIVE credential, and this server-
          // component model outlives the pane — without the clear, the
          // plaintext would re-render on every reopen for the whole /ws
          // connection. Reopening answers with the mint button; a lost
          // URL is re-minted.
          grant_minted: case opening {
            False -> None
            True -> model.grant_minted
          },
          // Bumping `env_generation` on each fresh load invalidates any
          // slower read from an earlier open. When a revoke is already in
          // flight, skip spawning a competing read so it cannot clear
          // `env_revoking` before the delete worker's own refresh lands.
          env_generation: case should_load {
            True -> model.env_generation + 1
            False -> model.env_generation
          },
          env_loading: should_load,
          confirm_revoke: None,
        )
      #(next, {
        // Opening re-asks: the badge refreshes on the usual events, but
        // the moment the user opens the pane is when freshness matters —
        // a channel that finished while the thread sat idle must not
        // show a stale dot (the ask is state-only, so it is cheap).
        // Phase C: the Environments section loads on the same open —
        // but through the unlinked-worker path, because its reads hit
        // Postgres through the seam instead of registry memory. It does
        // NOT ride the every-refresh cascade the channels ask rides
        // (that would put a store read behind every commit bump); it
        // refreshes on open and after each mint/revoke instead — the
        // same freshness contract, scoped to when the section is used.
        let registry = next.registry
        case opening, next.selected {
          True, Some(id) -> {
            let channels_eff =
              effect.from(fn(dispatch) {
                dispatch(ChannelsLoaded(
                  id,
                  thread_registry.channels(registry, id),
                ))
              })
            case should_load {
              True -> effect.batch([channels_eff, env_load_effect(next)])
              False -> channels_eff
            }
          }
          _, _ -> effect.none()
        }
      })
    }

    ChannelsLoaded(parent_id, rows) -> {
      let confirm_delete_channels = case model.confirm_delete {
        Some(armed) if armed == parent_id -> Some(list.length(rows))
        _ -> model.confirm_delete_channels
      }
      case model.selected {
        // The stamp rule (see the msg): rows asked for a thread that is
        // no longer selected are dropped — a pane never renders another
        // thread's channels.
        Some(id) if id == parent_id -> #(
          Model(
            ..model,
            channels: rows,
            confirm_delete_channels: confirm_delete_channels,
          ),
          effect.none(),
        )
        _ -> #(
          Model(..model, confirm_delete_channels: confirm_delete_channels),
          effect.none(),
        )
      }
    }

    ChannelResolved(asked_id, ctx) ->
      case model.selected {
        Some(id) if id == asked_id -> #(
          Model(
            ..model,
            channel_ctx: option.from_result(ctx),
            // The window is over either way: Ok means the context is
            // in hand, Error means the id is not a channel (ordinary
            // or deleted) — the next refresh may drop the selection.
            channel_pending: None,
          ),
          effect.none(),
        )
        _ -> #(model, effect.none())
      }

    // ---- Thread info pane: Environments (tui-pairing plan Phase C) ----
    // The pane's store reads/writes all run OFF the runtime loop (they
    // hit Postgres through the seam — the `models_effect` pattern, with
    // the `rescue` wrap: every worker exit dispatches, no wedged state).
    // Replies are stamped with the selection they were asked for.
    EnvLoaded(gen, id, nodes, grants) ->
      case model.env_generation == gen, model.selected == id {
        // A self-refresh that no longer carries the displayed mint's
        // grant (it was revoked — or swept) drops the one-time URL
        // display with it: a revoked code must not linger.
        True, True -> {
          // Node rows are scoped to THIS thread: names are per-thread
          // (environments 2b-2), so another thread's rows are different
          // nodes entirely and never render here — not rostered, not in
          // the "not attached" group.
          let nodes = list.filter(nodes, fn(n) { Some(n.thread_id) == id })
          let grant_minted = case model.grant_minted {
            Some(#(code, g)) ->
              case list.any(grants, fn(other) { other.id == g.id }) {
                True -> Some(#(code, g))
                False -> None
              }
            None -> None
          }
          let confirm_revoke = case model.confirm_revoke {
            Some(RevokeNode(node_id)) ->
              case list.any(nodes, fn(n) { n.id == node_id }) {
                True -> Some(RevokeNode(node_id))
                False -> None
              }
            Some(RevokeGrant(grant_id)) ->
              case list.any(grants, fn(g) { g.id == grant_id }) {
                True -> Some(RevokeGrant(grant_id))
                False -> None
              }
            None -> None
          }
          #(
            Model(
              ..model,
              env_nodes: nodes,
              env_grants: grants,
              env_error: None,
              env_loading: False,
              env_revoking: None,
              confirm_revoke: confirm_revoke,
              grant_minted: grant_minted,
            ),
            effect.none(),
          )
        }
        _, _ -> #(model, effect.none())
      }

    EnvFailed(gen, id, reason) ->
      case model.env_generation == gen, model.selected == id {
        True, True -> #(
          Model(
            ..model,
            env_error: Some(reason),
            env_loading: False,
            env_revoking: None,
          ),
          effect.none(),
        )
        _, _ -> #(model, effect.none())
      }

    GrantMintRequested ->
      case
        model.grant_minting,
        model.env_revoking,
        model.env_loading,
        model.selected
      {
        // The single-mint guard (the `create_pending` rule): a mint
        // already in flight cannot queue a second one behind it, and
        // we wait for any in-flight pane load or revoke to land before
        // bumping `env_generation` so pending `EnvLoaded` replies are
        // never dropped as stale.
        False, None, False, Some(id) -> #(
          Model(
            ..model,
            grant_minting: True,
            confirm_revoke: None,
            env_generation: model.env_generation + 1,
          ),
          env_mint_effect(model, id),
        )
        _, _, _, _ -> #(model, effect.none())
      }

    GrantMinted(code, grant) -> #(
      Model(
        ..model,
        // The guard releases ALWAYS (section-level, not per-thread);
        // only the one-time display is stamped: a mint answering for a
        // superseded selection is dropped.
        grant_minting: False,
        grant_minted: case model.selected == grant.thread_id, model.pane_open {
          True, True -> Some(#(code, grant))
          _, _ -> model.grant_minted
        },
        // The row IS persisted (the write-through succeeded — this msg
        // only lands then), so the grants list reflects it immediately
        // instead of waiting for the next pane open.
        env_grants: case model.selected == grant.thread_id {
          True -> [grant, ..model.env_grants]
          False -> model.env_grants
        },
      ),
      effect.none(),
    )

    GrantMintFailed(id, reason) ->
      // The guard releases ALWAYS (section-level, not per-thread); the
      // note is stamped: a late failure must not surface as another
      // thread's pane error.
      case model.selected == id {
        True -> #(
          Model(..model, grant_minting: False, env_error: Some(reason)),
          effect.none(),
        )
        False -> #(Model(..model, grant_minting: False), effect.none())
      }

    NodeRevokeArmed(id) ->
      case model.env_revoking, model.grant_minting {
        None, False -> #(
          Model(..model, confirm_revoke: Some(RevokeNode(id))),
          effect.none(),
        )
        _, _ -> #(model, effect.none())
      }

    GrantRevokeArmed(id) ->
      case model.env_revoking, model.grant_minting {
        None, False -> #(
          Model(..model, confirm_revoke: Some(RevokeGrant(id))),
          effect.none(),
        )
        _, _ -> #(model, effect.none())
      }

    RevokeCancelled -> #(Model(..model, confirm_revoke: None), effect.none())

    NodeRevokeRequested(id) -> {
      let target = RevokeNode(id)
      case
        model.env_revoking,
        model.grant_minting,
        model.confirm_revoke == Some(target)
      {
        None, False, True -> {
          // A mutation: the generation bumps, so any read already in flight
          // is stale; the revoke worker's own re-read spawns with the NEW
          // generation and applies cleanly.
          let next =
            Model(
              ..model,
              confirm_revoke: None,
              env_loading: False,
              env_revoking: Some(target),
              env_generation: model.env_generation + 1,
            )
          #(next, env_revoke_effect(next, target))
        }
        _, _, _ -> #(model, effect.none())
      }
    }

    GrantRevokeRequested(id) -> {
      let target = RevokeGrant(id)
      case
        model.env_revoking,
        model.grant_minting,
        model.confirm_revoke == Some(target)
      {
        None, False, True -> {
          let next =
            Model(
              ..model,
              confirm_revoke: None,
              env_loading: False,
              env_revoking: Some(target),
              env_generation: model.env_generation + 1,
            )
          #(next, env_revoke_effect(next, target))
        }
        _, _, _ -> #(model, effect.none())
      }
    }

    ChannelRowSelected(info) ->
      case model.selected {
        // The pane belongs to a selection; without one there are no rows
        // to click. Picking the viewed channel's OWN row cannot happen
        // (the pane lists the selection's children, never itself).
        Some(parent) if parent != info.thread_id -> {
          // Selection-without-listing (the plan): the channel takes the
          // main chat area via the ordinary Join/replay machinery — it
          // is a full thread actor, nothing new in the event path. The
          // sidebar highlights the PARENT's row instead (see
          // `thread_row`), the header swaps to the breadcrumb, and the
          // clicked row seeds the context immediately — the re-deriving
          // ask rides the next refresh and must land on the same truth.
          let next =
            Model(
              ..model,
              selected: Some(info.thread_id),
              visit: model.visit + 1,
              log: [],
              flushed: [],
              bubble: None,
              bubble_hidden: True,
              thinking: None,
              streaming: False,
              stopping: False,
              pending: [],
              loop: None,
              guard: False,
              turn_base: 0,
              turn_notice: None,
              read_only_reason: None,
              model_label: "",
              pop: None,
              suppress_autoselect: False,
              channel_ctx: Some(thread_registry.ChannelContext(
                parent_id: parent,
                bot_id: info.bot_id,
                title: info.title,
                archived: info.archived,
              )),
              // The new selection's OWN children (hop chains make
              // channels of channels — its pane lists grandchildren).
              channels: [],
              // The clicked row seeded the context — no validity window
              // (unlike Select, nothing is awaited), so pending stays
              // None. The re-resolution below CONFIRMS the seed against
              // the registry: rows are loaded moments before the click,
              // but an archive (or delete) landing in between would
              // otherwise render from the stale row until some later
              // refresh (the cubic PR review finding).
              channel_pending: None,
              // Navigating un-targets the popover (the mock: the pane
              // shows for one thread at a time).
              pane_open: False,
              // Pane state is per-selection (the Select rule): the
              // navigated-to channel's rows load on its next pane open.
              env_nodes: [],
              env_grants: [],
              env_generation: model.env_generation + 1,
              grant_minted: None,
              env_error: None,
              env_loading: False,
              confirm_revoke: None,
              env_revoking: None,
              usage: None,
              menu_open: None,
              archived_undo: None,
            )
          // The outer match guarantees a selection (the pane belongs
          // to one), so the leave always fires and the batches build
          // from `parent` directly.
          let eff =
            effect.batch([
              leave_effect(model, parent),
              join_effect(next, info.thread_id),
              channels_effect(next),
              resolve_effect(next),
            ])
          #(next, eff)
        }
        _ -> #(model, effect.none())
      }
  }
}

fn summary_by_id(
  model: Model,
  id: String,
) -> Result(thread.ThreadSummary, Nil) {
  list.find(model.threads, fn(summary) { summary.id == id })
}

/// Comma-separated editor input → the tag list handed to the registry
/// (trimmed, empties dropped, de-duplicated — the same rules the registry
/// re-applies on write).
pub fn parse_tags(raw: String) -> List(String) {
  raw
  |> string.split(",")
  |> list.map(string.trim)
  |> list.filter(fn(tag) { tag != "" })
  |> list.unique
}

/// Case-insensitive free-text match over a thread's title and tags. The
/// empty filter matches everything.
pub fn matches_filter(summary: thread.ThreadSummary, filter: String) -> Bool {
  case string.trim(filter) {
    "" -> True
    query -> {
      let needle = string.lowercase(query)
      string.contains(string.lowercase(summary.title), needle)
      || list.any(summary.tags, fn(tag) {
        string.contains(string.lowercase(tag), needle)
      })
    }
  }
}

/// How a terminal event treats the streaming bubble. `CommitBubble(at)`
/// carries the committed turn's stamp from the terminal event — the
/// thread's own clock (`transcript.last_text_stamp`, read by the actor
/// off the committed transcript), never a second UI-side read.
type BubblePolicy {
  CommitBubble(at: Option(Int))
  DropBubble
}

/// Terminal turn handling: commit or drop the streamed bubble, fold away
/// per-turn tool state, and stop streaming. Tool cards already in the log
/// stay (completed rounds are committed server-side on done/stopped/guard).
fn finish_turn(model: Model, policy: BubblePolicy) -> Model {
  let model = case policy {
    CommitBubble(at) ->
      // A Stop (or guard) can land between the delta-time flush commit
      // and its round's assembly: the terminal stamp is the committed
      // transcript's (`last_text_stamp` — the loop commits the partial
      // text on stop), so restamp the pending line with it before the
      // bubble commit (which is a no-op when the delta arm already
      // consumed it).
      // settle_flushed is a no-op without a pending flush, so one call
      // covers both cases.
      commit_turn_output(settle_flushed(model, at), at)
    DropBubble ->
      Model(
        ..settle_flushed(model, None),
        bubble: None,
        bubble_hidden: True,
        thinking: None,
      )
  }
  Model(
    ..model,
    pending: [],
    loop: None,
    guard: False,
    streaming: False,
    stopping: False,
  )
}

/// True when a `TurnFailed` reason indicates a provider, auth, endpoint,
/// or transport configuration issue where opening Settings is an
/// actionable recovery path (Wave 6 F12). Matches the STRUCTURED prefixes
/// `thread`/`loop` actually emit (`"non-200 response: …"`,
/// `"transport error: …"`, `"decode error: …"`) plus reasons naming
/// providers or bots outright — never free-text body tokens like
/// `"model"` or `"404"`, which also appear inside arbitrary provider
/// error bodies and would silently misroute operators to Settings when
/// an emitter format drifts (OCR Wave 6). The provider/bot mentions are
/// matched as WHOLE tokens, so "both" or "bottleneck" never read as a bot
/// mention (cubic PR review). Pure.
pub fn is_provider_or_bot_error(reason: String) -> Bool {
  let lower = string.lowercase(reason)
  string.starts_with(lower, "non-200 response:")
  || string.starts_with(lower, "transport error:")
  || string.starts_with(lower, "decode error:")
  || contains_word(lower, "provider")
  || contains_word(lower, "bot")
}

/// Whole-token containment: `needle` must appear as one alphanumeric run
/// bounded by non-word characters (or the string edges), so `"bot"`
/// matches `"bot required"` but not `"both"` or `"bottleneck"` (cubic PR
/// review). `haystack` is expected pre-lowercased; `needle` lowercase.
/// Pure.
fn contains_word(haystack: String, needle: String) -> Bool {
  words(haystack)
  |> list.contains(needle)
}

/// Split a lowercase string into its alphanumeric word tokens.
fn words(lower: String) -> List(String) {
  words_loop(string.to_graphemes(lower), [], [])
}

fn words_loop(
  graphemes: List(String),
  current: List(String),
  acc: List(String),
) -> List(String) {
  case graphemes {
    [] ->
      case current {
        [] -> list.reverse(acc)
        _ -> list.reverse([string.concat(list.reverse(current)), ..acc])
      }
    [g, ..rest] ->
      case is_word_grapheme(g) {
        True -> words_loop(rest, [g, ..current], acc)
        False ->
          case current {
            [] -> words_loop(rest, [], acc)
            _ ->
              words_loop(rest, [], [string.concat(list.reverse(current)), ..acc])
          }
      }
  }
}

fn is_word_grapheme(g: String) -> Bool {
  string.contains("abcdefghijklmnopqrstuvwxyz0123456789", g)
}

/// Clear a surface-scoped settings error only when it belongs to the same
/// surface (`prefix`): a successful provider mutation must not wipe a
/// still-relevant `"could not load bots: …"` banner (OCR Wave 6). Pure and
/// public so the offline test suite can pin the surface scoping.
pub fn clear_surface_error(
  err: Option(String),
  prefix: String,
) -> Option(String) {
  case err {
    Some(text) ->
      case string.starts_with(text, prefix) {
        True -> None
        False -> err
      }
    None -> None
  }
}

/// Prepend `alert` while removing any existing alert from the same surface
/// (`prefix`): repeated load failures while a retry is in flight refresh the
/// one card instead of stacking duplicates (OCR Wave 6). Pure.
fn replace_alert(log: List(Line), prefix: String, alert: Line) -> List(Line) {
  let kept =
    list.filter(log, fn(line) {
      case line {
        AlertLine(text, _, _) -> !string.starts_with(text, prefix)
        _ -> True
      }
    })
  [alert, ..kept]
}

/// Settle a pending delta-time flush: give the line the delta arm
/// committed ahead of the worker's append its authoritative stamp (`at` —
/// None on a rollback, where the line is about to be dropped anyway) and
/// clear the pending marker. No-op without a pending flush.
fn settle_flushed(model: Model, at: Option(Int)) -> Model {
  case model.flushed {
    [] -> model
    texts ->
      Model(..model, flushed: [], log: restamp_flushed(model.log, texts, at))
  }
}

/// Restamp every pending flush text (see the `flushed` field) with `at`.
/// Matching is by the exact committed text — it cannot hit an unrelated
/// line, and within one thread rounds are serial, so the
/// first (newest) match per text is the right line. A text that is
/// already restamped (or absent — replay, where no delta-time commit
/// happens) is a no-op.
fn restamp_flushed(
  log: List(Line),
  texts: List(String),
  at: Option(Int),
) -> List(Line) {
  case texts {
    [] -> log
    [text, ..rest] -> restamp_flushed(restamp_one(log, text, at), rest, at)
  }
}

/// The single-text worker of `restamp_flushed`.
fn restamp_one(log: List(Line), text: String, at: Option(Int)) -> List(Line) {
  case log {
    [] -> []
    [line, ..rest] ->
      case line {
        AssistantLine(t, None) ->
          case t == text {
            True -> [AssistantLine(t, at), ..rest]
            False -> [line, ..restamp_one(rest, text, at)]
          }
        other -> [other, ..restamp_one(rest, text, at)]
      }
  }
}

/// Commit one finished turn's visible output, mirroring the loop's own
/// commit rule: reasoning commits only alongside the assistant output it
/// preceded. A turn that produced reasoning but no text/tool output
/// commits NOTHING server-side, so the thinking buffer is dropped here
/// too — display state must mirror the server's transcript exactly.
fn commit_turn_output(model: Model, at: Option(Int)) -> Model {
  case model.bubble {
    Some(_text) -> model |> commit_thinking |> commit_bubble(at)
    None -> Model(..model, thinking: None)
  }
}

/// Commit the streaming bubble (if any) as a completed assistant line —
/// matching the thread's own commit rules. Text that renders to nothing
/// under markdown (whitespace-only fragments this model streams beside
/// tool calls) commits nothing visible — the transcript keeps it, and a
/// replay skips it through the same render — so no empty pill appears and
/// live display matches the post-reload rebuild.
fn commit_bubble(model: Model, at: Option(Int)) -> Model {
  case model.bubble {
    Some(text) -> {
      let elements = markdown.render(text)
      case elements {
        [] -> Model(..model, bubble: None, bubble_hidden: True)
        _ ->
          Model(
            ..model,
            bubble: None,
            bubble_hidden: True,
            // `at` rode the terminal event from the actor: the stamp of
            // the committed turn's final assistant-text message, read off
            // the transcript sidecar — the exact value a post-reload
            // replay attaches to that message's AssistantFull. One clock
            // end to end; the UI never stamps from its own read. None =
            // unstamped, rendering without a timestamp — same as the
            // replay it mirrors.
            log: [AssistantLine(text, at), ..model.log],
            md_cache: dict.insert(model.md_cache, text, elements),
          )
      }
    }
    None -> model
  }
}

/// Commit the streaming thinking buffer (if any) as a reasoning line.
/// Pushed BEFORE whatever assistant line follows it in the same turn, so
/// in the rendered (oldest-first) log it sits above its own message.
fn commit_thinking(model: Model) -> Model {
  case model.thinking {
    Some(text) ->
      Model(..model, thinking: None, log: [ReasoningLine(text), ..model.log])
    None -> model
  }
}

/// Restore the log to its state at turn start: entries added during the
/// turn sit at the head of the newest-first list, so keep the oldest
/// `turn_base` entries (the tail).
fn rollback_log(log: List(Line), turn_base: Int) -> List(Line) {
  let extra = list.length(log) - turn_base
  case extra > 0 {
    True -> list.drop(log, extra)
    False -> log
  }
}

/// Insert or update a pending call, keeping ascending chunk-index order so
/// parallel calls render in the order the model issued them.
fn upsert_pending(
  pending: List(PendingCall),
  delta: PendingCall,
) -> List(PendingCall) {
  let updated =
    list.map(pending, fn(call: PendingCall) {
      case call.index == delta.index {
        False -> call
        True ->
          PendingCall(
            index: call.index,
            id: case delta.id {
              Some(id) -> Some(id)
              None -> call.id
            },
            name: case delta.name {
              Some(name) -> Some(name)
              None -> call.name
            },
            args: call.args <> delta.args,
          )
      }
    })
  case list.any(updated, fn(call: PendingCall) { call.index == delta.index }) {
    True -> updated
    False ->
      list.sort([delta, ..updated], fn(a: PendingCall, b: PendingCall) {
        int.compare(a.index, b.index)
      })
  }
}

/// Drop the pending card that an assembled call supersedes: by id when the
/// fragments carried one, else by name. Assembly ends the iteration that
/// produced the fragments, so any still-unmatched siblings go too.
fn drop_pending(
  pending: List(PendingCall),
  id: String,
  name: String,
) -> List(PendingCall) {
  list.filter(pending, fn(call: PendingCall) {
    call.id != Some(id) && call.name != Some(name)
  })
}

/// Attach a tool result to its call card. The log is newest-first, so the
/// head-first search finds the most recent card with the id; when no card
/// exists (unexpected), the result itself becomes a completed card.
fn attach_result(log: List(Line), id: String, line: Line) -> List(Line) {
  case log {
    [] -> [line]
    [head, ..rest] ->
      case head {
        ToolLine(head_id, name, arguments, ToolRunning, None) if head_id == id -> [
          ToolLine(id, name, arguments, line_status(line), line_result(line)),
          ..rest
        ]
        _ -> [head, ..attach_result(rest, id, line)]
      }
  }
}

fn line_status(line: Line) -> ToolStatus {
  case line {
    ToolLine(_id, _name, _arguments, status, _result) -> status
    _ -> ToolRunning
  }
}

fn line_result(line: Line) -> Option(String) {
  case line {
    ToolLine(_id, _name, _arguments, _status, result) -> result
    _ -> None
  }
}

/// Enter the deliberate no-selection state: the chat pane goes blank and
/// refresh auto-selection stays off until the user picks a row (the same
/// reset `Select` performs, minus the join — the caller sends a `Leave`
/// for the thread that was selected). Shared by the archive-of-selection
/// and New-thread entry points; `label` feeds the header's fallback.
fn deselect(model: Model, label: String) -> Model {
  Model(
    ..model,
    selected: None,
    visit: model.visit + 1,
    log: [],
    flushed: [],
    bubble: None,
    bubble_hidden: True,
    thinking: None,
    streaming: False,
    pending: [],
    loop: None,
    guard: False,
    turn_base: 0,
    model_label: label,
    pop: None,
    suppress_autoselect: True,
    // Pane state is per-selection (the Select rule).
    channels: [],
    channel_ctx: None,
    channel_pending: None,
    pane_open: False,
    env_nodes: [],
    env_grants: [],
    env_generation: model.env_generation + 1,
    grant_minted: None,
    env_error: None,
    env_loading: False,
    confirm_revoke: None,
    env_revoking: None,
    usage: None,
    compacting: False,
    stopping: False,
    turn_notice: None,
    read_only_reason: None,
    menu_open: None,
    archived_undo: None,
  )
}

/// Insert a `CompactionLine` into the newest-first `log` at its exact
/// chronological `cutoff_index`. During `Join` replay, `kept_user_messages` is
/// `0` and the line prepends at the replay cursor; on a live compaction with
/// `k > 0` user messages kept verbatim after `cutoff_index`, walk past `k`
/// `UserLine`s from the newest end and insert immediately after the `k`-th one
/// (i.e. right before that user turn chronologically).
fn insert_compaction_line(
  log: List(Line),
  checkpoint: transcript.Compaction,
  kept_user_messages: Int,
) -> List(Line) {
  case kept_user_messages <= 0 {
    True -> [CompactionLine(checkpoint), ..log]
    False -> do_insert_compaction_line(log, checkpoint, kept_user_messages, [])
  }
}

fn do_insert_compaction_line(
  log: List(Line),
  checkpoint: transcript.Compaction,
  remaining_users: Int,
  prefix: List(Line),
) -> List(Line) {
  case log {
    [] -> list.reverse([CompactionLine(checkpoint), ..prefix])
    [UserLine(..) as u, ..rest] ->
      case remaining_users <= 1 {
        True ->
          list.append(list.reverse([u, ..prefix]), [
            CompactionLine(checkpoint),
            ..rest
          ])
        False ->
          do_insert_compaction_line(rest, checkpoint, remaining_users - 1, [
            u,
            ..prefix
          ])
      }
    [other, ..rest] ->
      do_insert_compaction_line(rest, checkpoint, remaining_users, [
        other,
        ..prefix
      ])
  }
}

/// Apply the M2 refresh rules to the loaded thread list: drop a vanished
/// selection, auto-select the first ACTIVE (non-archived) thread — unless
/// the no-selection state is deliberate (`suppress_autoselect`: compose-
/// new has no panel anymore, the composer's bot picker is the surface).
/// An archived selection stays selected (the chat pane keeps showing
/// what the user just archived, and a deliberately re-opened archived
/// row survives a refresh) but never auto-selects.
fn after_threads(model: Model, summaries: List(thread.ThreadSummary)) -> Model {
  let active = list.filter(summaries, fn(summary) { !summary.archived })
  let selected = case model.selected {
    Some(id) ->
      case
        // A channel selection never appears in the list (the registry
        // projection hides channels from the sidebar) — it stays valid
        // on the context's word (`channel_ctx` is only ever Some for
        // the current selection: every setter/clearer is keyed to it).
        // The ask that resolves it rides the SAME effect as this list
        // and dispatches first, so the context is always in hand here —
        // except when this list was queued BEFORE the selection change
        // (a refresh in flight across a crumb click): `channel_pending`
        // holds the selection for that window, and the stamped reply
        // settles it (Error clears pending, so a deleted selection
        // drops on the NEXT refresh — a bounded one-refresh grace).
        list.any(summaries, fn(s) { s.id == id })
        || option.is_some(model.channel_ctx)
        || model.channel_pending == Some(id)
      {
        True -> Some(id)
        False -> None
      }
    None -> None
  }
  let selected = case selected, active, model.suppress_autoselect {
    Some(id), _, _ -> Some(id)
    None, [first, ..], False -> Some(first.id)
    None, _, _ -> None
  }
  let ended = option.is_some(model.selected) && option.is_none(selected)
  // Pane state is per-selection: when the refresh swaps the selection
  // (a dropped thread replaced by the auto-select, or any other identity
  // change), the old thread's rows and context must not dress the new
  // one — the same rule as `pop` below.
  let switched = model.selected != selected
  Model(
    ..model,
    threads: summaries,
    selected: selected,
    // A landed selection re-arms the auto-selection window (the next
    // deliberate deselect must suppress again); a deliberate no-selection
    // state keeps the suppression across refreshes.
    suppress_autoselect: case selected {
      Some(_) -> False
      None -> model.suppress_autoselect
    },
    // Per-selection transcript state resets when the selection is gone
    // (ended) OR swapped for a replacement (switched: a dropped thread
    // auto-replaced by the first active one). The replacement's Join
    // replay appends to the log — without the switch reset, a vanished
    // channel's (or externally deleted thread's) transcript bled into
    // the replacement's (the CodeRabbit review finding; routine for
    // channels, whose CASCADE delete drops a viewed channel while the
    // user watches). A changed label role: ended says "thread ended",
    // a switch clears the stale label — the replacement's title rides
    // the list lookup, so there is nothing for the fallback to say.
    log: case ended || switched {
      True -> []
      False -> model.log
    },
    // The pending flushes belong to the ended thread's log; a stale
    // entry must never stamp another thread's (possibly unstamped)
    // line that happens to carry the same text.
    flushed: case ended || switched {
      True -> []
      False -> model.flushed
    },
    bubble: case ended || switched {
      True -> None
      False -> model.bubble
    },
    // The hidden flag belongs to the cleared bubble: a stale False (the
    // ended thread's bubble was visible) would let the NEXT thread's
    // first streamed token — even whitespace-only — render, bypassing the
    // render-empty rule the Token arm applies.
    bubble_hidden: case ended || switched {
      True -> True
      False -> model.bubble_hidden
    },
    thinking: case ended || switched {
      True -> None
      False -> model.thinking
    },
    streaming: case ended || switched {
      True -> False
      False -> model.streaming
    },
    pending: case ended || switched {
      True -> []
      False -> model.pending
    },
    loop: case ended || switched {
      True -> None
      False -> model.loop
    },
    guard: case ended || switched {
      True -> False
      False -> model.guard
    },
    turn_base: case ended || switched {
      True -> 0
      False -> model.turn_base
    },
    model_label: case ended, switched {
      True, _ -> "thread ended"
      False, True -> ""
      False, False -> model.model_label
    },
    // The popup belongs to the ended thread's log — same rule as the
    // pending flushes above it.
    pop: case ended || switched {
      True -> None
      False -> model.pop
    },
    // Pane state is per-selection (the Select rule): a vanished channel
    // takes its context and rows with it — either ended outright or
    // swapped for an auto-selected replacement — so no stale badge or
    // breadcrumb survives the refresh.
    channels: case ended || switched {
      True -> []
      False -> model.channels
    },
    channel_ctx: case ended || switched {
      True -> None
      False -> model.channel_ctx
    },
    channel_pending: case ended || switched {
      True -> None
      False -> model.channel_pending
    },
    // Pane state is per-selection (the Select rule): the environment
    // rows and the one-time mint display belong to the ended thread and
    // go with it.
    env_nodes: case ended || switched {
      True -> []
      False -> model.env_nodes
    },
    env_grants: case ended || switched {
      True -> []
      False -> model.env_grants
    },
    env_generation: case ended || switched {
      True -> model.env_generation + 1
      False -> model.env_generation
    },
    grant_minted: case ended || switched {
      True -> None
      False -> model.grant_minted
    },
    env_error: case ended || switched {
      True -> None
      False -> model.env_error
    },
    env_loading: case ended || switched {
      True -> False
      False -> model.env_loading
    },
    confirm_revoke: case ended || switched {
      True -> None
      False -> model.confirm_revoke
    },
    env_revoking: case ended || switched {
      True -> None
      False -> model.env_revoking
    },
    usage: case ended || switched {
      True -> None
      False -> model.usage
    },
    compacting: case ended || switched {
      True -> False
      False -> model.compacting
    },
    stopping: case ended || switched {
      True -> False
      False -> model.stopping
    },
  )
}

/// The composer picker's fallback: the FIRST bot's id, or None when no
/// bots exist (compose-new then has nothing to start from — the chat
/// hint points at Settings).
fn first_bot_id(bots: List(Bot)) -> Option(String) {
  case bots {
    [first, ..] -> Some(first.id)
    [] -> None
  }
}

// ---------------------------------------------------------------------------
// Effects (registry / thread / model API glue)
// ---------------------------------------------------------------------------

/// All providers as masked metadata: the Settings page and subtitle
/// name resolution read this list.
fn providers_effect(model: Model) -> Effect(Msg) {
  let providers = model.providers
  effect.from(fn(dispatch) {
    case provider_registry.list_providers(providers) {
      Ok(all) -> dispatch(ProvidersLoaded(all))
      Error(error) ->
        dispatch(ProvidersFailed(provider_registry.describe(error)))
    }
  })
}

/// All bots: the Settings Bots section, the composer's compose-new
/// picker, and subtitle provenance names read this list.
fn bots_effect(model: Model) -> Effect(Msg) {
  let bots = model.bots
  effect.from(fn(dispatch) {
    case bot_registry.list_bots(bots) {
      Ok(all) -> dispatch(BotsLoaded(all))
      Error(error) -> dispatch(BotsFailed(bot_registry.describe(error)))
    }
  })
}

/// All non-deleted projects (Settings → Projects, sidebar filter, compose-new picker).
fn projects_effect(model: Model) -> Effect(Msg) {
  let projects = model.projects
  let gen = model.projects_gen
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      case rescue.rescue(fn() { project_registry.list_projects(projects) }) {
        Ok(Ok(all)) -> dispatch(ProjectsLoaded(gen, all))
        Ok(Error(error)) ->
          dispatch(ProjectsFailed(gen, project_registry.describe(error)))
        Error(_) ->
          dispatch(ProjectsFailed(gen, "project registry is unavailable"))
      }
    })
    Nil
  })
}

/// All skills (DB + built-in read-only) for Settings → Skills and bot picker.
fn skills_effect(model: Model) -> Effect(Msg) {
  let skills = model.skills
  let gen = model.skills_gen
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      case rescue.rescue(fn() { skill_registry.list_skills(skills) }) {
        Ok(Ok(all)) -> dispatch(SkillsLoaded(gen, all))
        Ok(Error(error)) ->
          dispatch(SkillsFailed(gen, skill_registry.describe(error)))
        Error(_) -> dispatch(SkillsFailed(gen, "skill registry is unavailable"))
      }
    })
    Nil
  })
}

/// All compiled-in plugins as masked metadata (Settings → Plugins).
fn plugins_effect(model: Model) -> Effect(Msg) {
  let plugins = model.plugins
  let gen = model.plugins_gen
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      case rescue.rescue(fn() { plugin_registry.list_plugins(plugins) }) {
        Ok(all) -> dispatch(PluginsLoaded(gen, all))
        Error(_) ->
          dispatch(PluginsFailed(gen, "plugin registry is unavailable"))
      }
    })
    Nil
  })
}

/// All configured MCP servers as masked metadata (Settings → MCP).
fn mcp_effect(model: Model) -> Effect(Msg) {
  let mcp = model.mcp
  let gen = model.mcp_gen
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      case rescue.rescue(fn() { mcp_registry.list_servers(mcp) }) {
        Ok(all) -> dispatch(McpLoaded(gen, all))
        Error(_) -> dispatch(McpFailed(gen, "MCP registry is unavailable"))
      }
    })
    Nil
  })
}

fn accounts_effect(model: Model) -> Effect(Msg) {
  let store = model.store
  let gen = model.accounts_gen
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      case rescue.rescue(fn() { store.list_accounts() }) {
        Ok(Ok(all)) -> dispatch(AccountsLoaded(gen, all))
        Ok(Error(reason)) -> dispatch(AccountsFailed(gen, reason))
        Error(_) -> dispatch(AccountsFailed(gen, "store is unavailable"))
      }
    })
    Nil
  })
}

fn api_keys_effect(model: Model) -> Effect(Msg) {
  let store = model.store
  let gen = model.api_keys_gen
  let is_admin = auth.can_admin(model.principal.role)
  let account_id = model.principal.account_id
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome = case is_admin, account_id {
        True, _ -> rescue.rescue(fn() { store.list_all_api_keys() })
        False, Some(id) ->
          rescue.rescue(fn() { store.list_api_keys_for_account(id) })
        False, None -> Ok(Ok([]))
      }
      case outcome {
        Ok(Ok(all)) -> dispatch(ApiKeysLoaded(gen, all))
        Ok(Error(reason)) -> dispatch(ApiKeysFailed(gen, reason))
        Error(_) -> dispatch(ApiKeysFailed(gen, "store is unavailable"))
      }
    })
    Nil
  })
}

// ---------------------------------------------------------------------------
// Thread / registry effects
// ---------------------------------------------------------------------------

fn apply_threads_loaded(
  model: Model,
  summaries: List(thread.ThreadSummary),
) -> #(Model, Effect(Msg)) {
  let model =
    Model(
      ..model,
      log: list.filter(model.log, fn(line) {
        case line {
          AlertLine(text, _, _) ->
            !string.starts_with(text, "could not load threads:")
          _ -> True
        }
      }),
    )
  let next = after_threads(model, summaries)
  // A fresh per-client model can see Hello (replay) before the
  // summaries land: Hello then found an empty thread list and
  // reported `streaming: False`. Reconcile from the authoritative
  // summary when the selection is unchanged, so the composer shows
  // the true busy state instead of accepting a send that the thread
  // will reject with "busy".
  let next = case next.selected, model.selected {
    Some(id), Some(previous) if id == previous ->
      case list.find(summaries, fn(s) { s.id == id }) {
        Ok(summary) ->
          Model(
            ..next,
            streaming: summary.streaming,
            stopping: case summary.streaming || next.compacting {
              True -> next.stopping
              False -> False
            },
          )
        Error(_) -> next
      }
    _, _ -> next
  }
  // The selection changed under us (boot auto-selection, or the
  // previous one vanished): a NEW visit — bump the generation so any
  // stale deliveries cannot ride along. A vanished thread fails the
  // registry lookup harmlessly. The bump lands on the RETURNED model:
  // the join fires carrying `next.visit`, and a delivery only applies
  // when the model's generation matches — a bump that lives only in
  // the effect leaves the model one generation behind, deaf to the
  // whole replay (the blank-chat-on-boot regression from #58).
  let #(next, eff) = case next.selected, model.selected {
    Some(id), Some(prev) if prev == id -> #(next, effect.none())
    Some(id), Some(prev) -> {
      let next =
        Model(
          ..next,
          visit: next.visit + 1,
          read_only_reason: None,
          // The new selection's resolution is in flight (batched
          // below) — hold it against any further queued refresh,
          // but only when it is absent from this list (only a
          // channel can be): an in-list selection is known-ordinary
          // and keeps today's vanish-on-refresh semantics.
          channel_pending: case list.any(summaries, fn(s) { s.id == id }) {
            True -> None
            False -> Some(id)
          },
        )
      #(
        next,
        effect.batch([
          leave_effect(next, prev),
          join_effect(next, id),
          // The pane's asks captured the OLD selection (or none —
          // the boot auto-selection): fetch the new one's rows and
          // context here, or a thread with channels selected by the
          // auto-selection never sees its badge until an unrelated
          // refresh lands (the flaky-badge e2e finding).
          channels_effect(next),
          resolve_effect(next),
        ]),
      )
    }
    Some(id), None -> {
      let next =
        Model(
          ..next,
          visit: next.visit + 1,
          read_only_reason: None,
          channel_pending: case list.any(summaries, fn(s) { s.id == id }) {
            True -> None
            False -> Some(id)
          },
        )
      #(
        next,
        effect.batch([
          join_effect(next, id),
          channels_effect(next),
          resolve_effect(next),
        ]),
      )
    }
    None, _ -> #(Model(..next, read_only_reason: None), effect.none())
  }
  #(next, eff)
}

fn threads_effect(model: Model) -> Effect(Msg) {
  let registry = model.registry
  let selected = model.selected
  let gen = model.threads_gen
  effect.from(fn(dispatch) {
    load_threads_asks(registry, selected, gen, dispatch)
  })
}

/// The body of a thread-list refresh, shared by `threads_effect` (the
/// connect cascade and every event-driven refresh) and `mutate_effect`
/// (registry mutations: delete, archive, pin, rename, tags). The two
/// pane asks ride EVERY refresh (the plan's re-ask rule): the resolution
/// must land BEFORE the summaries (dispatch order within one effect is
/// delivery order, and `after_threads` consults the context to decide
/// selection validity), and the rows keep the badge honest across the
/// mutation — deleting a viewed channel's parent, or archiving it, must
/// not leave the selection or the rows stale. The stamped ids drop
/// replies for a selection that changed while the asks ran, and `gen`
/// drops a pre-`Created` snapshot so a newly created thread cannot be
/// deselected by an older refresh.
fn load_threads_asks(
  registry: process.Subject(thread_registry.Msg),
  selected: Option(String),
  gen: Int,
  dispatch: fn(Msg) -> Nil,
) -> Nil {
  case selected {
    Some(id) ->
      dispatch(ChannelResolved(id, thread_registry.channel_of(registry, id)))
    None -> Nil
  }
  dispatch(ThreadsRefreshed(gen, thread_registry.list_threads(registry)))
  case selected {
    Some(id) ->
      dispatch(ChannelsLoaded(id, thread_registry.channels(registry, id)))
    None -> Nil
  }
}

/// The pane's context-resolution ask, dispatched on its own (the
/// `ChannelOf` half of `threads_effect`): reused when the selection
/// changes under a refresh — the boot auto-selection — since that
/// effect's closure captured the old selection. Stamped, so a reply
/// for a superseded selection is dropped.
fn resolve_effect(model: Model) -> Effect(Msg) {
  let registry = model.registry
  case model.selected {
    Some(id) ->
      effect.from(fn(dispatch) {
        dispatch(ChannelResolved(id, thread_registry.channel_of(registry, id)))
      })
    None -> effect.none()
  }
}

/// The selected thread's channel rows (the pane + the header badge).
/// A dedicated effect for selection changes and pane opens; the every-
/// refresh case rides `threads_effect` (the plan's re-ask rule). The
/// reply is stamped by the ask itself (`ChannelsLoaded`) and dropped if
/// the selection moved meanwhile.
fn channels_effect(model: Model) -> Effect(Msg) {
  let registry = model.registry
  case model.selected {
    Some(id) ->
      effect.from(fn(dispatch) {
        dispatch(ChannelsLoaded(id, thread_registry.channels(registry, id)))
      })
    None -> effect.none()
  }
}

fn join_effect(model: Model, id: String) -> Effect(Msg) {
  let registry = model.registry
  let visit = model.visit
  case model.events {
    Some(events) ->
      effect.from(fn(dispatch) {
        case thread_registry.join_thread(registry, id, events, visit) {
          thread_registry.Joined -> Nil
          thread_registry.ReadOnly(reason) ->
            dispatch(JoinReadOnly(id, visit, reason))
          thread_registry.NotFound ->
            dispatch(JoinReadOnly(id, visit, "thread is no longer available"))
        }
      })
    None -> effect.none()
  }
}

/// Detach this connection's subscription from a thread it is leaving.
/// The thread-event subject is ONE long-lived subject per connection
/// (see `events_effect`), so a thread switch must explicitly Leave the
/// old thread: the thread actor only prunes subscribers whose process
/// died — a live subject stays in the fan-out forever, and without the
/// Leave the old thread's stream kept rendering into the new thread's
/// view. Fan-out hygiene, not correctness: correctness is the per-event
/// id filter (`ThreadScoped`), because broadcasts already in the
/// subscriber's mailbox when Leave lands still arrive. Routed through
/// `thread_registry.leave_thread` so leaving a dormant/read-only thread
/// never triggers `lazy_start`.
fn leave_effect(model: Model, id: String) -> Effect(Msg) {
  let registry = model.registry
  case model.events {
    Some(events) ->
      effect.from(fn(_dispatch) {
        thread_registry.leave_thread(registry, id, events)
      })
    None -> effect.none()
  }
}

/// Shared per-selection reset and effect batch used by both `Select` and
/// compose-new `Created` (one single definition of every per-selection field
/// and batched follow-up effect so they cannot drift).
fn select_with_primary(
  model: Model,
  id: String,
  primary_effect: fn(Model, String) -> Effect(Msg),
) -> #(Model, Effect(Msg)) {
  // A new visit: the view resets AND the generation bumps, so the
  // old thread's stale deliveries (and any leftovers from an
  // earlier visit to THIS thread) cannot render after the reset.
  let next =
    Model(
      ..model,
      selected: Some(id),
      visit: model.visit + 1,
      log: [],
      flushed: [],
      bubble: None,
      bubble_hidden: True,
      thinking: None,
      streaming: False,
      pending: [],
      loop: None,
      guard: False,
      turn_base: 0,
      turn_notice: None,
      read_only_reason: None,
      // The fallback label clears with the old thread's state:
      // a row click's title renders from the list, but a
      // breadcrumb click can target a channel (absent from the
      // list), which stays blank until its context resolution
      // lands.
      model_label: "",
      // The popup belongs to the previous thread's log; its
      // ids cannot resolve against the new selection's.
      pop: None,
      // An explicit pick re-arms the refresh auto-selection
      // window (see `suppress_autoselect`).
      suppress_autoselect: False,
      // Pane state is per-selection: the sidebar lists only
      // ordinary threads, so a ROW click is never a channel —
      // but the BREADCRUMB can be: hop chains make channels of
      // channels, so a grandchild's crumb targets a channel.
      // The context clears here and the re-resolution restores
      // it (ChannelOf answers Error(Nil) for ordinary targets,
      // so the ordinary path is untouched), and the fresh
      // selection's own rows load below. Until the resolution
      // lands, `channel_pending` holds the selection against
      // any list refresh queued before this click — without it
      // the channel would be dropped as vanished in that
      // window (the crumb race). Set ONLY for a target absent
      // from the loaded list (only a channel can be): an
      // ordinary selection keeps today's vanish-on-refresh
      // semantics. The popover closes with the selection it
      // was opened on (the `pop` rule).
      channel_ctx: None,
      channel_pending: case list.any(model.threads, fn(s) { s.id == id }) {
        True -> None
        False -> Some(id)
      },
      channels: [],
      pane_open: False,
      drawer_open: False,
      // Pane state is per-selection (the same rule the channel
      // rows above follow): the fresh selection's rows load on
      // its next pane open, and a minted URL belongs to the
      // thread it was minted for.
      env_nodes: [],
      env_grants: [],
      env_generation: model.env_generation + 1,
      grant_minted: None,
      env_error: None,
      env_loading: False,
      confirm_revoke: None,
      env_revoking: None,
      usage: None,
      compacting: False,
      stopping: False,
      menu_open: None,
      archived_undo: None,
    )
  let primary = primary_effect(next, id)
  let eff = case model.selected {
    Some(current) if current != id ->
      effect.batch([
        leave_effect(model, current),
        primary,
        channels_effect(next),
        resolve_effect(next),
      ])
    _ ->
      effect.batch([
        primary,
        channels_effect(next),
        resolve_effect(next),
      ])
  }
  #(next, eff)
}

fn select_for_create(
  model: Model,
  id: String,
  initial_send: String,
) -> #(Model, Effect(Msg)) {
  // If a sidebar refresh listed the new thread and the user selected it before
  // `Created` arrived, keep that existing visit/subscription intact and send
  // the draft directly instead of resetting or leaving the same thread.
  case model.selected {
    Some(current) if current == id -> #(model, send_effect(model, initial_send))
    _ ->
      select_with_primary(model, id, fn(next, target_id) {
        join_and_send_effect(next, target_id, initial_send)
      })
  }
}

fn join_and_send_effect(model: Model, id: String, text: String) -> Effect(Msg) {
  let registry = model.registry
  let visit = model.visit
  let events = model.events
  let gen = model.threads_gen
  effect.from(fn(dispatch) {
    case thread_registry.get(registry, id) {
      Ok(subject) -> {
        case events {
          Some(ev) -> process.send(subject, thread.Join(ev, visit))
          None -> Nil
        }
        send_into_subject(registry, Some(id), gen, subject, text, dispatch)
      }
      Error(_) -> dispatch(SendRejected("gone"))
    }
  })
}

fn send_effect(model: Model, text: String) -> Effect(Msg) {
  let registry = model.registry
  let id = model.selected
  let gen = model.threads_gen
  effect.from(fn(dispatch) {
    let resolved = case id {
      Some(thread_id) -> thread_registry.get(registry, thread_id)
      None -> Error(Nil)
    }
    case resolved {
      Ok(subject) ->
        send_into_subject(registry, id, gen, subject, text, dispatch)
      Error(_) -> dispatch(SendRejected("gone"))
    }
  })
}

fn send_into_subject(
  registry: Subject(thread_registry.Msg),
  id: Option(String),
  gen: Int,
  subject: Subject(thread.Msg),
  text: String,
  dispatch: fn(Msg) -> Nil,
) -> Nil {
  // Auto-title at the send boundary — the twin of the HTTP route's
  // rule. The transcript always carries the system prompt, so "no
  // user message yet" is a count of 1; the registry refuses to
  // clobber a manual (or already generated) title regardless.
  // <= 2, not <= 1: an environment thread starts at 2 (system
  // prompt + roster row) and its first human send must still
  // auto-title (CodeRabbit review). A plain thread can never sit
  // at 2 on a send boundary — its first send commits user +
  // assistant (>= 3) or fails with nothing (1).
  let is_first = thread.describe(subject).message_count <= 2
  case thread.send_message(subject, text) {
    thread.Sent -> {
      case is_first, id {
        True, Some(thread_id) -> {
          let _ =
            thread_registry.auto_title(
              registry,
              thread_id,
              thread_registry.title_from_first_message(text),
            )
          Nil
        }
        _, _ -> Nil
      }
      // Refresh on EVERY send, not just the first: the thread
      // bumps its activity at the send itself (the user message
      // commits on append, even if the turn later fails), so a
      // previous-day conversation re-buckets to Today and jumps to
      // the top the moment the message lands. Waiting for the
      // reply's TurnDone refresh left the row under Yesterday for
      // the whole turn. The first-message case also lands the new
      // title here; the turn's own events follow. The pane asks
      // ride along (the shared refresh shape): a send into a
      // parent is what CREATES channels — the relay — so the
      // badge must move on this refresh, not a later one.
      load_threads_asks(registry, id, gen, dispatch)
      dispatch(SendAccepted)
    }
    thread.Busy -> dispatch(SendRejected("busy"))
    // An archived thread refuses human Sends: same rejection surface as
    // busy, with the honest reason text.
    thread.Refused(reason) -> dispatch(SendRejected(reason))
  }
}

fn stop_effect(model: Model, gen: Int) -> Effect(Msg) {
  let registry = model.registry
  let id = model.selected
  effect.from(fn(dispatch) {
    let resolved = case id {
      Some(thread_id) -> thread_registry.get(registry, thread_id)
      None -> Error(Nil)
    }
    case resolved {
      Ok(subject) -> thread.stop(subject)
      Error(_) -> dispatch(StopSettled(gen))
    }
  })
}

/// How long a stop arm may outwait its terminal event (`StopSettled`
/// watchdog, OCR Wave 6). Long enough that any honest cancel path — worker
/// crash, `TurnStopped`, compaction settlement — lands first; short enough
/// that `#stop` comes back while the operator is still watching it.
const stop_watchdog_ms = 5000

/// The stop watchdog (OCR Wave 6): every terminal path clears `stopping`
/// (`TurnDone`/`TurnStopped`/`TurnFailed`/`CompactionFinished`/thread
/// switch), but a worker hung past every cancel path never emits one —
/// after `stop_watchdog_ms` this self-settles the arm so `#stop` re-arms.
/// Spawned UNLINKED so a watchdog crash can never take the runtime down,
/// and `gen`-tagged so a late settlement is ignored by `StopSettled`.
fn stop_watchdog_effect(gen: Int) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      process.sleep(stop_watchdog_ms)
      dispatch(StopSettled(gen))
    })
    Nil
  })
}

fn compact_effect(
  model: Model,
  thread_id: String,
  focus: Option(String),
  from_composer: Bool,
) -> Effect(Msg) {
  let registry = model.registry
  effect.from(fn(dispatch) {
    case thread_registry.compact(registry, thread_id, focus) {
      Ok(thread.Compacting) ->
        dispatch(case from_composer {
          True -> CompactAccepted
          False -> PaneCompactAccepted
        })
      Ok(thread.CompactBusy) -> dispatch(CompactRejected("busy"))
      Ok(thread.NothingToCompact) ->
        dispatch(CompactRejected("nothing_to_compact"))
      Ok(thread.FocusTooLong(_)) -> dispatch(CompactRejected("focus_too_long"))
      Ok(thread.CompactRefused(reason)) -> dispatch(CompactRejected(reason))
      Error(Nil) -> dispatch(CompactRejected("gone"))
    }
  })
}

/// Start a thread FROM a bot (bots plan P1, amended: the ONLY create
/// orchestration resolves the bot and copies its frozen values — the
/// alias pinned as-is, like the plain flow. A deleted bot (the row
/// vanished between the pick and the click) reads as a create failure
/// note, same vocabulary as every other refusal.
fn create_from_bot_effect(model: Model, bot_id: String) -> Effect(Msg) {
  let registry = model.registry
  let providers = model.providers
  let bots = model.bots
  let projects = model.projects
  let project_slug = model.create_project
  effect.from(fn(dispatch) {
    // OFF the runtime loop (#88), the `models_effect` shape: the
    // worker's registry asks must never block this connection's UI.
    process.spawn_unlinked(fn() {
      // Every exit dispatches, so a crashed worker releases the pending
      // guard (#90 review).
      let outcome =
        rescue.rescue(fn() {
          case
            thread_create.create_thread_from_bot_in_project(
              bots,
              providers,
              projects,
              registry,
              bot_id,
              project_slug,
            )
          {
            Ok(summary) -> Ok(summary)
            Error(problem) -> Error(thread_create.describe(problem))
          }
        })
      case outcome {
        Ok(Ok(summary)) -> dispatch(Created(summary))
        Ok(Error(reason)) -> dispatch(CreateFailed(reason))
        Error(crash) -> dispatch(CreateFailed(crash))
      }
    })
    Nil
  })
}

// ---------------------------------------------------------------------------
// Thread info pane: Environments (tui-pairing plan Phase C)
// ---------------------------------------------------------------------------

/// Which stored row a pane revoke targets (the two Revoke buttons of
/// the Environments section).
pub type EnvRevoke {
  RevokeNode(id: String)
  RevokeGrant(id: String)
}

/// The pane's one store read: node rows (the roster's last-seen ages
/// and revoke targets) plus grant rows (the pairing links list). A
/// store error is the caller's Error — the workers wrap it below.
fn env_read(
  store: store.Store,
) -> Result(#(List(node.Node), List(node.Grant)), String) {
  case store.list_nodes() {
    Error(error) -> Error(error)
    Ok(nodes) ->
      case store.list_node_grants() {
        Error(error) -> Error(error)
        Ok(grants) -> Ok(#(nodes, grants))
      }
  }
}

/// The pane-open load (also every mint/revoke's self-refresh): spawn
/// UNLINKED (the `models_effect` pattern) — these reads hit Postgres
/// through the seam, and a wedged store must not freeze this
/// connection's UI. The `rescue` wrap dispatches on every exit path,
/// so the reply always lands and nothing pending wedges. The reply is
/// stamped with the selection it was asked FOR (the `ChannelsLoaded`
/// rule): a selection change between effect start and dispatch drops
/// it. Unlike the channels ask this does NOT ride the every-refresh
/// cascade — a store read behind every commit bump would be real
/// per-commit work; the section refreshes on open and after each of
/// its own mutations instead.
fn env_load_effect(model: Model) -> Effect(Msg) {
  let store = model.store
  let selected = model.selected
  let gen = model.env_generation
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome = rescue.rescue(fn() { env_read(store) })
      case outcome {
        Ok(Ok(#(nodes, grants))) ->
          dispatch(EnvLoaded(gen, selected, nodes, grants))
        Ok(Error(reason)) -> dispatch(EnvFailed(gen, selected, reason))
        Error(crash) -> dispatch(EnvFailed(gen, selected, crash))
      }
    })
    Nil
  })
}

/// The mint worker (the "Pair a TUI…" button): mint the grant row
/// (hash-only at rest; the plaintext code answers ONCE, here, like a
/// node token) and write it through the seam. Purely side-effect-free
/// with respect to the THREAD — one `node_grant` insert, no transcript
/// row, no roster change, no thread-actor ask — so it cannot disturb
/// connected environments or an in-flight turn, and a new mint never
/// invalidates an earlier grant (independent rows, each with its own
/// expiry). Same unlinked + rescue contract as `env_load_effect`.
fn env_mint_effect(model: Model, thread_id: String) -> Effect(Msg) {
  let store = model.store
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome =
        rescue.rescue(fn() {
          let #(code, grant) =
            node.mint_grant(Some(thread_id), timing.wall_now_s())
          case store.insert_node_grant(grant) {
            Ok(_) -> Ok(#(code, grant))
            Error(error) -> Error(error)
          }
        })
      case outcome {
        Ok(Ok(#(code, grant))) -> dispatch(GrantMinted(code, grant))
        Ok(Error(reason)) -> dispatch(GrantMintFailed(Some(thread_id), reason))
        Error(crash) -> dispatch(GrantMintFailed(Some(thread_id), crash))
      }
    })
    Nil
  })
}

/// A Revoke button's worker: delete the row, then re-read both lists
/// and dispatch the stamped `EnvLoaded` — one round trip, the section
/// refreshes itself (a failed delete dispatches `EnvFailed` and leaves
/// the lists alone). Idempotent deletes: revoking an already-vanished
/// row still refreshes to truth.
fn env_revoke_effect(model: Model, revoke: EnvRevoke) -> Effect(Msg) {
  let store = model.store
  let selected = model.selected
  // The caller bumped the generation BEFORE spawning: this worker's
  // re-read is the NEWEST environment reply and applies over any
  // earlier one (while an even newer mutation invalidates it in turn).
  let gen = model.env_generation
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome =
        rescue.rescue(fn() {
          let deleted = case revoke {
            RevokeNode(id) -> store.delete_node(id)
            RevokeGrant(id) -> store.delete_node_grant(id)
          }
          case deleted {
            Error(error) -> Error(error)
            Ok(_) -> env_read(store)
          }
        })
      case outcome {
        Ok(Ok(#(nodes, grants))) ->
          dispatch(EnvLoaded(gen, selected, nodes, grants))
        Ok(Error(reason)) -> dispatch(EnvFailed(gen, selected, reason))
        Error(crash) -> dispatch(EnvFailed(gen, selected, crash))
      }
    })
    Nil
  })
}

/// Run one registry metadata mutation, then refresh the thread list so
/// the sidebar reflects it immediately (pins re-order, archive hides,
/// delete drops the row). A `False` reply means the thread vanished
/// mid-edit — surface it as a note.
fn mutate_effect(
  model: Model,
  run: fn(process.Subject(thread_registry.Msg)) -> Bool,
) -> Effect(Msg) {
  let registry = model.registry
  let selected = model.selected
  let gen = model.threads_gen
  effect.from(fn(dispatch) {
    case run(registry) {
      // The SAME refresh shape as threads_effect (see
      // `load_threads_asks`): a mutation that removes or flips the
      // viewed thread's row — deleting its parent (CASCADE takes the
      // channel), archiving it — must re-resolve the selection and
      // refresh the pane rows, or a deleted channel stayed selected on
      // the cached context's word until some unrelated refresh
      // (the cubic PR review finding).
      True -> load_threads_asks(registry, selected, gen, dispatch)
      False -> {
        // Refresh even on refusal so stale client state (e.g. a parent
        // archived concurrently by another session) reconciles immediately.
        load_threads_asks(registry, selected, gen, dispatch)
        dispatch(ThreadOpFailed("thread could not be updated"))
      }
    }
  })
}

/// The archive flavor of `mutate_effect`: a refusal dispatches
/// `ArchiveFailed(id, …)` instead of the id-less `ThreadOpFailed`, so the
/// handler can reconcile the optimistic archive state — the Undo banner
/// armed for this id and the selection `Archived` cleared. The success path
/// is byte-identical to `mutate_effect`.
fn archive_mutate_effect(
  model: Model,
  id: String,
  run: fn(process.Subject(thread_registry.Msg)) -> Bool,
) -> Effect(Msg) {
  let registry = model.registry
  let selected = model.selected
  let gen = model.threads_gen
  effect.from(fn(dispatch) {
    case run(registry) {
      True -> load_threads_asks(registry, selected, gen, dispatch)
      False -> {
        load_threads_asks(registry, selected, gen, dispatch)
        dispatch(ArchiveFailed(id, "thread could not be archived"))
      }
    }
  })
}

/// Ask the registry for the delete-confirm target's child bot channel count
/// (state-only ask, cheap) so Delete confirmation warns explicitly when
/// child channels will be CASCADE-deleted.
fn delete_channels_effect(model: Model, id: String) -> Effect(Msg) {
  let registry = model.registry
  effect.from(fn(dispatch) {
    let count = list.length(thread_registry.channels(registry, id))
    dispatch(DeleteChannelsLoaded(id, count))
  })
}

/// Restore a just-archived thread from the inline Undo banner and re-open it
/// if the user has not switched to another thread meanwhile.
fn undo_archive_effect(model: Model, id: String) -> Effect(Msg) {
  let registry = model.registry
  let selected = model.selected
  let gen = model.threads_gen
  effect.from(fn(dispatch) {
    case thread_registry.set_archived(registry, id, False) {
      True -> {
        load_threads_asks(registry, None, gen, dispatch)
        dispatch(ArchiveUndoRestored(id))
      }
      False -> {
        load_threads_asks(registry, selected, gen, dispatch)
        dispatch(ArchiveUndoFailed(id, "thread could not be restored"))
      }
    }
  })
}

// ---------------------------------------------------------------------------
// View
// ---------------------------------------------------------------------------

pub fn view(model: Model) -> Element(Msg) {
  // The connection dot always renders live: one runtime serves exactly
  // one connected client, so a dead client cannot be rendered for. The
  // browser-side indicator script still flips the dot on the client
  // runtime's own lustre:close/lustre:connect transport events.
  html.div([attr.id("app")], [
    // Wave 5 (F8): the class mirrors the Settings view onto the header so
    // the mobile stylesheet can stand the wrapped `.header-context` row
    // down (`#layout` carries `settings-mode` too, but CSS cannot reach
    // backwards from it to this earlier sibling).
    html.header(
      case model.view {
        SettingsView -> [attr.class("settings-mode")]
        ChatView -> []
      },
      [
        // Mobile sidebar drawer toggle (hidden on desktop >900px, shown
        // below 900px in ChatView). Keeps the sidebar off-canvas at rest
        // so the transcript and composer keep full viewport height.
        case model.view {
          ChatView ->
            html.button(
              [
                attr.id("drawer-toggle"),
                attr.class("drawer-toggle"),
                attr.type_("button"),
                attr.aria("controls", "sidebar"),
                attr.aria("expanded", bool_aria(model.drawer_open)),
                attr.aria("label", case model.drawer_open {
                  True -> "Close threads"
                  False -> "Open threads"
                }),
                event.on_click(DrawerToggled),
              ],
              [html.text("Threads")],
            )
          SettingsView -> element.none()
        },
        html.h1([], [html.text("nexus")]),
        // Thread context group: inline between brand and status on desktop,
        // wrapping onto a clean second header row below 900px so `Settings`
        // and `#drawer-toggle` never clip off-screen at 390px.
        html.div([attr.class("header-context")], [
          // Viewing a channel: the breadcrumb back to the parent (the mock's
          // `‹ <parent title>`). A plain Select — the parent is an ordinary
          // thread in the list — nothing new in the event path. Renders as a
          // text node; hostile titles stay inert.
          case model.channel_ctx, model.view {
            Some(ctx), ChatView ->
              html.button(
                [
                  attr.id("crumb"),
                  attr.class("crumb"),
                  attr.type_("button"),
                  attr.title("Back to the parent thread"),
                  attr.aria("label", "Back to " <> parent_title(model)),
                  event.on_click(Select(ctx.parent_id)),
                ],
                [html.text("‹ " <> parent_title(model))],
              )
            _, _ -> element.none()
          },
          // Wave 5 (F8): the Settings view is its own context — the selected
          // thread's title is stale chat state here, so the span names the
          // surface instead (on mobile the whole row stands down; the class
          // on the header above drives that).
          html.span([attr.id("model"), attr.class("muted")], [
            html.text(case model.view {
              SettingsView -> "Settings"
              ChatView -> header_title(model)
            }),
          ]),
          // The archived chip rides the header while any archived thread or
          // channel is viewed: the actor refuses Sends and the composer stands
          // down, so the state is legible at a glance.
          case selected_project_slug(model), model.view {
            Some(slug), ChatView ->
              html.span(
                [
                  attr.class("project-badge header-project-badge"),
                  attr.title("Project: " <> slug),
                ],
                [html.text(project_display(model, slug))],
              )
            _, _ -> element.none()
          },
          case
            selected_archived(model),
            selected_project_read_only(model),
            model.view
          {
            True, True, ChatView ->
              html.span([attr.class("ch-archived-chip")], [
                html.text("read-only"),
              ])
            True, False, ChatView ->
              html.span([attr.class("ch-archived-chip")], [
                html.text("archived"),
              ])
            _, _, _ -> element.none()
          },
          info_button(model),
          usage_pill(model),
        ]),
        // The connection state is a labelled group, not a bare dot
        // (ui-polish F8): the dot plus a text twin, so the state stays
        // legible without color. The label flips with the dot via the
        // page's static indicator script (nexus/ui/page.gleam); the server
        // always renders "connected" — one runtime serves exactly one
        // live client, the only truth it can know — exactly like the
        // dot's green render above.
        html.span(
          [
            attr.class("conn"),
            attr.role("status"),
            attr.aria("live", "polite"),
          ],
          [
            html.span(
              [
                attr.id("status"),
                attr.class("dot live"),
                attr.title("connection"),
                attr.aria("hidden", "true"),
              ],
              [html.text("●")],
            ),
            html.span([attr.id("status-label"), attr.class("muted")], [
              html.text("connected"),
            ]),
          ],
        ),
        html.button(
          [
            attr.id("settings"),
            attr.type_("button"),
            attr.title(case model.view {
              ChatView -> "Open settings"
              SettingsView -> "Back to chat"
            }),
            event.on_click(SettingsToggled),
          ],
          [
            html.text(case model.view {
              ChatView -> "Settings"
              SettingsView -> "Back to chat"
            }),
          ],
        ),
      ],
    ),
    // `data-selected` mirrors the (per-client) selection into the DOM so
    // the page shell's static script can persist it and re-supply it on
    // the next connection's /ws route. The attribute stays live in the
    // Settings view too (entering settings never changes the selection;
    // the settings page simply replaces the layout's chat children).
    html.div(
      [
        attr.id("layout"),
        ..list.append(
          case model.view, model.drawer_open {
            SettingsView, _ -> [attr.class("settings-mode")]
            ChatView, True -> [attr.class("drawer-open")]
            ChatView, False -> []
          },
          [attr.attribute("data-selected", option.unwrap(model.selected, ""))],
        )
      ],
      // The chat children stay MOUNTED in the Settings view (hidden via
      // CSS, `#layout.settings-mode`): the composer's textarea is
      // uncontrolled, so unmounting it would destroy an unsent draft —
      // peeking at settings must not cost the user their message. The
      // backdrop stays fixed at slot 0 so toggling the mobile drawer
      // never shifts child indices of sidebar or chat.
      case model.view {
        ChatView -> [drawer_backdrop(), sidebar(model), chat(model)]
        SettingsView -> [
          drawer_backdrop(),
          sidebar(model),
          chat(model),
          element.map(
            ui_settings.view(
              model.settings,
              model.principal,
              model.provider_list,
              model.bot_list,
              model.project_list,
              model.skill_list,
              model.plugin_list,
              model.mcp_list,
              model.account_list,
              model.api_key_list,
              model.providers_seen,
              model.bots_seen,
              model.projects_seen,
              model.skills_seen,
              model.plugins_seen,
              model.mcp_seen,
              model.accounts_seen,
              model.api_keys_seen,
              model.settings_error,
            ),
            Settings,
          ),
        ]
      },
    ),
    // The full-call popup (`tool_pop`) renders at the shell's top level,
    // not inside the chat pane: it overlays whatever view is up, and its
    // `<dialog>` is position-fixed anyway. Renders nothing when closed.
    tool_pop(model),
    // The thread info pane (bot-channels Phase 2): the same top-level
    // `<dialog>` overlay pattern, opened by the header badge. Renders
    // nothing when closed.
    info_pane(model),
  ])
}

fn drawer_backdrop() -> Element(Msg) {
  html.div(
    [
      attr.id("drawer-backdrop"),
      attr.class("drawer-backdrop"),
      attr.aria("hidden", "true"),
      event.on_click(DrawerClosed),
    ],
    [],
  )
}

/// The header's `Info` button: a dot + the word + channel count chip.
/// Renders for EVERY selected thread since Phase C (tui-pairing): the
/// pane is the Environments/mint surface, so it must be reachable on a
/// channel-less thread too. At rest with channels it carries a quiet
/// total-channel count chip (replacing the old permanent composer footer
/// hint); while any channel is running, the dot pulses and the chip
/// shifts to the live Signal Blue running count.
fn info_button(model: Model) -> Element(Msg) {
  let total = list.length(model.channels)
  let running =
    model.channels |> list.filter(fn(info) { info.running }) |> list.length
  let aria_label = case running > 0, total {
    True, _ -> "Thread info — " <> int.to_string(running) <> " running"
    False, 0 -> "Thread info"
    False, 1 -> "Thread info — 1 channel"
    False, n -> "Thread info — " <> int.to_string(n) <> " channels"
  }
  case model.view, model.selected {
    ChatView, Some(_) ->
      html.button(
        [
          attr.id("info-btn"),
          attr.class("infobtn"),
          attr.type_("button"),
          attr.title("Thread info (i)"),
          attr.aria("expanded", bool_aria(model.pane_open)),
          attr.aria("label", aria_label),
          event.on_click(PaneToggled),
        ],
        [
          html.span(
            [
              attr.class(case running > 0 {
                True -> "info-dot live"
                False -> "info-dot"
              }),
              attr.aria("hidden", "true"),
            ],
            [html.text("●")],
          ),
          html.span([], [html.text("Info")]),
          case running > 0, total > 0 {
            True, _ ->
              html.span([attr.class("n")], [html.text(int.to_string(running))])
            False, True ->
              html.span([attr.class("n idle")], [
                html.text(int.to_string(total)),
              ])
            False, False -> element.none()
          },
        ],
      )
    _, _ -> element.none()
  }
}

/// Format a token count compactly for the header usage pill:
/// `850` → `"850"`, `1500` → `"1.5k"`, `42180` → `"42k"`, `128000` → `"128k"`,
/// `1000000` → `"1M"`, `1500000` → `"1.5M"`. Pure.
pub fn format_tokens_compact(n: Int) -> String {
  let n = int.max(0, n)
  case n {
    _ if n < 1000 -> int.to_string(n)
    _ if n < 9950 -> {
      let tenths = { n + 50 } / 100
      let whole = tenths / 10
      let rem = tenths % 10
      case rem {
        0 -> int.to_string(whole) <> "k"
        _ -> int.to_string(whole) <> "." <> int.to_string(rem) <> "k"
      }
    }
    _ if n < 999_500 -> int.to_string({ n + 500 } / 1000) <> "k"
    _ -> {
      let tenths_m = { n + 50_000 } / 100_000
      let whole = tenths_m / 10
      let rem = tenths_m % 10
      case rem {
        0 -> int.to_string(whole) <> "M"
        _ -> int.to_string(whole) <> "." <> int.to_string(rem) <> "M"
      }
    }
  }
}

/// Primary label for the context-usage pill: `"42k / 128k (33%)"` when a
/// context window is configured, `"42k tok"` when unconfigured, prefixed
/// with `"~"` when estimated. Pure.
pub fn usage_pill_label(usage: thread.ContextUsage) -> String {
  let prefix = case usage.source {
    thread.Measured -> ""
    thread.Estimated -> "~"
  }
  case usage.context_window {
    Some(limit) if limit > 0 -> {
      let pct = { usage.tokens * 100 } / limit
      prefix
      <> format_tokens_compact(usage.tokens)
      <> " / "
      <> format_tokens_compact(limit)
      <> " ("
      <> int.to_string(pct)
      <> "%)"
    }
    _ -> prefix <> format_tokens_compact(usage.tokens) <> " tok"
  }
}

/// True when the thread is at or above 80% of its configured context window.
pub fn usage_pill_warn(usage: thread.ContextUsage) -> Bool {
  case usage.context_window {
    Some(limit) if limit > 0 -> usage.tokens * 100 >= limit * 80
    _ -> False
  }
}

/// Detailed hover tooltip for the context-usage pill: exact comma-formatted
/// token count (and budget when configured), plus the last turn's prompt
/// and prompt-cache hit breakdown when reported by the provider. Pure.
pub fn usage_pill_tooltip(usage: thread.ContextUsage) -> String {
  let prefix = case usage.source {
    thread.Measured -> ""
    thread.Estimated -> "~"
  }
  let base = case usage.context_window {
    Some(limit) if limit > 0 ->
      prefix
      <> ui_settings.format_int_commas(usage.tokens)
      <> " / "
      <> ui_settings.format_int_commas(limit)
      <> " tokens"
    _ -> prefix <> ui_settings.format_int_commas(usage.tokens) <> " tokens"
  }
  let source_note = case usage.source {
    thread.Measured -> ""
    thread.Estimated -> " (estimated)"
  }
  let cache_note = case usage.last_prompt_tokens {
    Some(prompt) if prompt > 0 ->
      case usage.last_cached_tokens {
        Some(cached) -> {
          let hit = { cached * 100 } / prompt
          "\nPrompt: "
          <> ui_settings.format_int_commas(prompt)
          <> " · Cached: "
          <> ui_settings.format_int_commas(cached)
          <> " ("
          <> int.to_string(hit)
          <> "%)"
        }
        None -> "\nPrompt: " <> ui_settings.format_int_commas(prompt)
      }
    _ -> ""
  }
  base <> source_note <> cache_note
}

/// Exact token-occupancy summary for Thread Info `Details` (Wave 5 F5):
/// `"42,180 / 128,000 tokens (33%)"` (with `"~"` prefix and `" (estimated)"`
/// suffix when estimated), or `"42,180 tokens"` when unconfigured. Pure.
pub fn context_usage_detail(usage: thread.ContextUsage) -> String {
  let prefix = case usage.source {
    thread.Measured -> ""
    thread.Estimated -> "~"
  }
  let source_note = case usage.source {
    thread.Measured -> ""
    thread.Estimated -> " (estimated)"
  }
  case usage.context_window {
    Some(limit) if limit > 0 -> {
      let pct = { usage.tokens * 100 } / limit
      prefix
      <> ui_settings.format_int_commas(usage.tokens)
      <> " / "
      <> ui_settings.format_int_commas(limit)
      <> " tokens ("
      <> int.to_string(pct)
      <> "%)"
      <> source_note
    }
    _ ->
      prefix
      <> ui_settings.format_int_commas(usage.tokens)
      <> " tokens"
      <> source_note
  }
}

/// Last-turn prompt and KV-cache telemetry line for Thread Info `Details`
/// (Wave 5 F5), no longer trapped in a hover-only `title`. Pure.
pub fn cache_telemetry_detail(usage: thread.ContextUsage) -> Option(String) {
  case usage.last_prompt_tokens {
    Some(prompt) if prompt > 0 ->
      case usage.last_cached_tokens {
        Some(cached) -> {
          let hit = { cached * 100 } / prompt
          Some(
            "Last prompt: "
            <> ui_settings.format_int_commas(prompt)
            <> " · KV cache: "
            <> ui_settings.format_int_commas(cached)
            <> " ("
            <> int.to_string(hit)
            <> "% hit)",
          )
        }
        None ->
          Some(
            "Last prompt: "
            <> ui_settings.format_int_commas(prompt)
            <> " · KV cache: not reported",
          )
      }
    _ -> None
  }
}

/// Quiet interactive context-usage pill in the header beside `info_button`
/// (context-compaction Phase 1; interactive button opening Thread Info in
/// Wave 5 F5): hidden when no thread is open, in Settings, or on a brand-new
/// unconfigured thread with zero tokens.
fn usage_pill(model: Model) -> Element(Msg) {
  case model.view, model.selected, model.usage {
    ChatView, Some(_), Some(usage) ->
      case usage.tokens > 0 || option.is_some(usage.context_window) {
        False -> element.none()
        True -> {
          let label = usage_pill_label(usage)
          html.button(
            [
              attr.id("context-usage"),
              attr.type_("button"),
              attr.class(case usage_pill_warn(usage) {
                True -> "usage-pill warn"
                False -> "usage-pill"
              }),
              attr.title(usage_pill_tooltip(usage)),
              attr.aria("expanded", bool_aria(model.pane_open)),
              attr.aria(
                "label",
                "Context usage: " <> label <> " — open thread info",
              ),
              event.on_click(PaneToggled),
            ],
            [html.text(label)],
          )
        }
      }
    _, _, _ -> element.none()
  }
}

/// The thread info pane (the mock, the `tool_pop` overlay precedent):
/// Channels — the selected thread's DM channels, one row each; Details —
/// the selected thread's metadata, KV-cache telemetry, and Compact context
/// action; Environments — paired nodes, grants, and TUI pairing. Click-outside
/// dismissal rides the same invisible hit layer `tool_pop` uses (a server
/// component cannot stop an event's bubble); modal ARIA, Escape close, Tab
/// focus trap, and focus restoration ride `dialog_js` in `nexus/ui/page`.
fn info_pane(model: Model) -> Element(Msg) {
  case model.pane_open {
    False -> element.none()
    True ->
      html.dialog(
        [
          attr.open(True),
          attr.aria("modal", "true"),
          attr.aria("labelledby", "info-pop-title"),
        ],
        [
          html.div(
            [
              attr.class("info-pop-hit"),
              attr.aria("hidden", "true"),
              event.on_click(PaneToggled),
            ],
            [],
          ),
          html.article([attr.class("info-pop")], [
            html.header([], [
              html.h2([attr.id("info-pop-title")], [html.text("Thread info")]),
              html.button(
                [
                  attr.type_("button"),
                  attr.class("close"),
                  attr.aria("label", "Close"),
                  attr.title("Close"),
                  event.on_click(PaneToggled),
                ],
                [html.text("×")],
              ),
            ]),
            html.section([attr.class("sec")], [
              html.h3([], [html.text("Channels")]),
              case model.channels {
                [] ->
                  html.p([attr.class("sec-none")], [
                    html.text("no channels"),
                  ])
                rows ->
                  html.div([attr.class("ch-list")], list.map(rows, channel_row))
              },
            ]),
            details_section(model),
            env_section(model),
          ]),
        ],
      )
  }
}

/// The pane's Environments section (tui-pairing plan Phase C): the
/// thread's environment roster (the newest roster row in the log — the
/// server's own hydration rule — joined with the store's node rows for
/// last-seen ages and revokes), THIS thread's stored rows that are not
/// on that roster (detached TUIs awaiting the idle sweep — the
/// EnvLoaded handler already filtered out every other thread's rows),
/// the "Pair a TUI…" mint with its ONE-TIME URL display, and the
/// selected thread's pairing grants. Everything rendered is a Lustre
/// text node — roster target names are transcript text (hostile-text
/// rule), codes and node names are server-minted but still rendered
/// inert.
fn env_section(model: Model) -> Element(Msg) {
  let loading_note = case model.env_loading {
    True ->
      html.p(
        [
          attr.class("sec-none env-loading"),
          attr.role("status"),
          attr.aria("live", "polite"),
        ],
        [html.text("Loading environments…")],
      )
    False -> element.none()
  }
  html.section([attr.class("sec")], [
    html.h3([], [html.text("Environments")]),
    case env_roster(model) {
      // No roster row anywhere: the thread was created without a
      // workspace — no env tools, so no TUI could SERVE it (env-role
      // joins 403) and the mint button does not render (an unpinnable
      // TUI is not mintable). A node ROW can still exist here (POST
      // /nodes only asks that the thread exist), so the unattached
      // group renders regardless — the 409's revoke advice stays
      // reachable from the row's own thread.
      None ->
        html.div([], [
          html.p([attr.class("sec-none")], [html.text("no environment")]),
          loading_note,
          env_unattached_area(model, []),
        ])
      Some(targets) ->
        html.div(
          [attr.class("env-list")],
          list.flatten([
            list.map(targets, fn(target) { env_row(model, target) }),
            [loading_note],
            [env_unattached_area(model, targets)],
            [mint_area(model)],
            [grants_area(model)],
          ]),
        )
    },
    case model.env_error {
      Some(reason) ->
        html.p([attr.class("sec-none env-err"), attr.role("alert")], [
          html.text("environments: " <> reason),
        ])
      None -> element.none()
    },
  ])
}

/// The selected thread's live roster, re-derived from the UI's own log
/// the SAME way the server re-derives at hydration: the newest
/// system-authored roster row wins (each row names the full CURRENT
/// list, so the newest is the truth). The log is newest-first, so the
/// first hit wins. None = no roster row at all: no environment.
fn env_roster(model: Model) -> Option(List(String)) {
  model.log
  |> list.find_map(fn(line) {
    case line {
      UserLine(text, Some("system"), _) ->
        case workspace.roster_parse(text) {
          Some(targets) -> Ok(targets)
          None -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
  |> option.from_result
}

/// Inline 2-step Revoke control shared by rostered nodes, disconnected nodes,
/// and pairing grants (Wave 5 F6):
/// - Idle: `.danger` `Revoke` button arming confirmation.
/// - Armed: `Revoke? [Revoke now] [Cancel]` (plus `"Takes effect on next
///   disconnect"` for active rostered nodes whose live connection survives
///   token deletion until disconnect).
/// - In flight: disabled `.danger` button reading `"Revoking…"`.
fn revoke_control(
  model: Model,
  target: EnvRevoke,
  item_label: String,
  active_rostered: Bool,
) -> Element(Msg) {
  case auth.can_manage_nodes(model.principal.role) {
    False -> element.none()
    True -> revoke_control_inner(model, target, item_label, active_rostered)
  }
}

fn revoke_control_inner(
  model: Model,
  target: EnvRevoke,
  item_label: String,
  active_rostered: Bool,
) -> Element(Msg) {
  let #(data_attr, arm_msg, confirm_msg) = case target {
    RevokeNode(id) -> #(
      attr.attribute("data-revoke-node", id),
      NodeRevokeArmed(id),
      NodeRevokeRequested(id),
    )
    RevokeGrant(id) -> #(
      attr.attribute("data-revoke-grant", id),
      GrantRevokeArmed(id),
      GrantRevokeRequested(id),
    )
  }
  case
    model.env_revoking,
    model.grant_minting,
    model.confirm_revoke == Some(target)
  {
    Some(active), _, _ if active == target ->
      html.button(
        [
          attr.type_("button"),
          attr.class("mini danger"),
          data_attr,
          attr.disabled(True),
          attr.aria("busy", "true"),
          attr.aria("label", "Revoking " <> item_label),
        ],
        [html.text("Revoking…")],
      )
    Some(_), _, _ | _, True, _ ->
      html.button(
        [
          attr.type_("button"),
          attr.class("mini danger"),
          data_attr,
          attr.disabled(True),
          attr.aria("label", "Revoke " <> item_label),
        ],
        [html.text("Revoke")],
      )
    None, False, True ->
      html.span([attr.class("confirm-revoke")], [
        html.span([], [html.text("Revoke?")]),
        case active_rostered {
          True ->
            html.span([attr.class("confirm-revoke-note")], [
              html.text("Takes effect on next disconnect"),
            ])
          False -> element.none()
        },
        html.button(
          [
            attr.type_("button"),
            attr.class("mini danger"),
            data_attr,
            attr.aria("label", "Confirm revoke " <> item_label),
            event.on_click(confirm_msg),
          ],
          [html.text("Revoke now")],
        ),
        html.button(
          [
            attr.type_("button"),
            attr.class("mini"),
            attr.aria("label", "Cancel revoking " <> item_label),
            event.on_click(RevokeCancelled),
          ],
          [html.text("Cancel")],
        ),
      ])
    None, False, False ->
      html.button(
        [
          attr.type_("button"),
          attr.class("mini danger"),
          data_attr,
          attr.aria("label", "Revoke " <> item_label),
          event.on_click(arm_msg),
        ],
        [html.text("Revoke")],
      )
  }
}

/// One roster row. `workspace` is the thread's own (local) environment
/// — nothing to revoke. A node target joins its stored row: the
/// last-seen age beside a 2-step Revoke control (a token-row delete; a live
/// connection survives until it disconnects — the shipped posture). A
/// rostered target with NO row shows `"Loading…"` while `env_loading` is
/// active, or `"Credentials revoked"` once loaded.
fn env_row(model: Model, target: String) -> Element(Msg) {
  case target {
    "workspace" ->
      html.div([attr.class("env-row")], [
        html.span([attr.class("nm")], [html.text(target)]),
        html.span([attr.class("age")], [
          html.text("local workspace"),
        ]),
      ])
    _ ->
      case list.find(model.env_nodes, fn(n) { n.name == target }) {
        Ok(n) ->
          html.div([attr.class("env-row")], [
            html.span([attr.class("nm")], [html.text(target)]),
            last_seen_age(n),
            revoke_control(model, RevokeNode(n.id), n.name, True),
          ])
        Error(_) ->
          html.div([attr.class("env-row")], [
            html.span([attr.class("nm")], [html.text(target)]),
            html.span([attr.class("age")], [
              html.text(case model.env_loading {
                True -> "Loading…"
                False -> "Credentials revoked"
              }),
            ]),
          ])
      }
  }
}

/// THIS thread's stored node rows whose name is not on its roster:
/// paired-but-disconnected credentials — a disconnect detaches the TUI
/// from the roster while its row lives on (idle sweep, default 7
/// days), and a paired-never-connected row lands here too. These are
/// exactly the ghost rows the pairing exchange's 409 ("already paired
/// on this thread — revoke it in the thread info pane") names; this
/// group is their reachable Revoke.
fn env_unattached_area(model: Model, targets: List(String)) -> Element(Msg) {
  let unattached =
    list.filter(model.env_nodes, fn(n) { !list.contains(targets, n.name) })
  case unattached {
    [] -> element.none()
    rows ->
      html.div(
        [attr.class("env-unattached")],
        list.flatten([
          [
            html.p([attr.class("sec-none")], [
              html.text("Paired (disconnected)"),
            ]),
          ],
          list.map(rows, fn(n) { env_unattached_row(model, n) }),
        ]),
      )
  }
}

fn env_unattached_row(model: Model, n: node.Node) -> Element(Msg) {
  html.div([attr.class("env-row unattached")], [
    html.span([attr.class("nm")], [html.text(n.name)]),
    last_seen_age(n),
    revoke_control(model, RevokeNode(n.id), n.name, False),
  ])
}

/// A node's last-seen age rendered via live-aging `<time data-epoch>` (Wave 5
/// F28) so pane timestamps stay fresh and localize hover tooltips.
fn last_seen_age(n: node.Node) -> Element(Msg) {
  case n.last_seen_at {
    None -> html.span([attr.class("age")], [html.text("never connected")])
    Some(at) ->
      html.span([attr.class("age")], [
        html.text("last seen "),
        time_stamp(Some(at)),
      ])
  }
}

/// The mint area: the "Pair a TUI…" button while nothing is displayed;
/// once a mint lands, the ONE-TIME pairing URL (the code exists only in
/// the connection's server-side runtime — the server stores the hash —
/// and the display retires when the pane closes), a copy button
/// (the page shell's `pairing_js` writes the clipboard), and the
/// expiry, ticking via the timestamps script's `[data-expires]` span.
fn mint_area(model: Model) -> Element(Msg) {
  case model.grant_minted {
    Some(#(code, grant)) -> {
      let url = model.pair_base <> "/pair/" <> code
      html.div([attr.class("pair-area")], [
        html.p([attr.class("pair-note")], [
          html.text(
            "pairing URL — shown once; copy it now. A lost URL is re-minted.",
          ),
        ]),
        html.div([attr.class("pair-url-row")], [
          html.code(
            [attr.id("pair-url"), attr.attribute("data-pair-url", code)],
            [html.text(url)],
          ),
          html.button(
            [
              attr.type_("button"),
              attr.class("pair-copy"),
              attr.attribute("data-pair-copy", code),
            ],
            [html.text("Copy")],
          ),
        ]),
        html.p([attr.class("sec-none")], [
          html.span(
            [
              attr.attribute("data-expires", int.to_string(grant.expires_at)),
            ],
            [html.text(expires_in_label(timing.wall_now_s(), grant.expires_at))],
          ),
        ]),
      ])
    }
    None ->
      case auth.can_manage_nodes(model.principal.role) {
        False -> element.none()
        True ->
          html.div([attr.class("pair-area")], [
            html.button(
              [
                attr.type_("button"),
                attr.id("pair-tui"),
                attr.disabled(
                  model.grant_minting
                  || option.is_some(model.env_revoking)
                  || model.env_loading,
                ),
                event.on_click(GrantMintRequested),
              ],
              [
                html.text(case model.grant_minting {
                  True -> "Pairing…"
                  False -> "Pair a TUI…"
                }),
              ],
            ),
          ])
      }
  }
}

/// Pure label for a grant's remaining window: "expires in 42m", the
/// last-minute "expires <1m", and "expired" past it. The page shell's
/// timestamps script re-renders `[data-expires]` spans on its 30s tick
/// with the same thresholds (its rel_time/label twin rule).
pub fn expires_in_label(now: Int, expires_at: Int) -> String {
  let left = expires_at - now
  case left <= 0, left < 60 {
    True, _ -> "expired"
    False, True -> "expires <1m"
    False, False -> "expires in " <> int.to_string(left / 60) <> "m"
  }
}

/// The selected thread's pairing links (the pane filters the loaded
/// grants by `thread_id` at render). Each renders its state line —
/// "active · expires in 42m · paired 2 TUIs" — with 2-step revoke; expired-
/// but-unswept rows stay listed (labelled) because the boot sweep only
/// collects them at the next restart.
fn grants_area(model: Model) -> Element(Msg) {
  let mine = case model.selected {
    Some(id) -> list.filter(model.env_grants, fn(g) { g.thread_id == Some(id) })
    None -> []
  }
  case mine {
    [] -> element.none()
    grants ->
      html.div(
        [attr.class("grant-list")],
        list.map(grants, fn(g) {
          let state_line = grant_state(g)
          html.div([attr.class("env-row grant-row")], [
            html.span([attr.class("nm")], [html.text(state_line)]),
            revoke_control(model, RevokeGrant(g.id), "pairing link", False),
          ])
        }),
      )
  }
}

/// A grant's state line. `use_count` is diagnostics (the pane's "paired
/// K TUIs"); there is no max_uses in v1 — multi-use is the feature.
fn grant_state(g: node.Grant) -> String {
  let now = timing.wall_now_s()
  let state = case node.grant_live(g, now) {
    True -> "active"
    False -> "expired"
  }
  let paired = case g.use_count {
    1 -> "paired 1 TUI"
    n -> "paired " <> int.to_string(n) <> " TUIs"
  }
  state <> " · " <> expires_in_label(now, g.expires_at) <> " · " <> paired
}

/// One Channels row (the mock, hardened in Wave 5 F15 + F28): distinct
/// `●` / `○` glyph (`aria-hidden="true"`), `↳ <bot name>` label, visible
/// `"running"` pill when active, archive badge when archived, live-aging
/// `<time data-epoch data-compact="true">` age, and decorative chevron
/// (`aria-hidden="true"`). Button `aria-label` carries running/archived state.
/// Hostile text rule: names, titles and ages are text nodes — a bot name (or
/// a deleted bot's frozen title) carrying markup renders inert. Archived rows
/// keep their chevron: reading is allowed, the row navigates like any other.
fn channel_row(info: thread_registry.ChannelInfo) -> Element(Msg) {
  let label = case info.bot_name {
    Some(name) -> name
    None ->
      case info.title {
        "" -> info.thread_id
        titled -> titled
      }
  }
  let status_parts =
    list.flatten([
      case info.running {
        True -> ["running"]
        False -> []
      },
      case info.archived {
        True -> ["archived"]
        False -> []
      },
    ])
  let aria_label = case status_parts {
    [] -> "Open channel " <> label
    parts -> "Open channel " <> label <> " (" <> string.join(parts, ", ") <> ")"
  }
  let instant = timing.wall_to_rfc3339(info.last_active_s)
  html.button(
    [
      attr.class(case info.archived {
        True -> "ch archived"
        False -> "ch"
      }),
      attr.type_("button"),
      attr.data("thread-id", info.thread_id),
      attr.aria("label", aria_label),
      event.on_click(ChannelRowSelected(info)),
    ],
    [
      html.span(
        [
          attr.class(case info.running {
            True -> "ch-dot run"
            False -> "ch-dot idle"
          }),
          attr.aria("hidden", "true"),
        ],
        [
          html.text(case info.running {
            True -> "●"
            False -> "○"
          }),
        ],
      ),
      html.span([attr.class("nm")], [html.text("↳ " <> label)]),
      case info.running {
        True -> html.span([attr.class("badge running")], [html.text("running")])
        False -> element.none()
      },
      case info.archived {
        True -> html.span([attr.class("badge")], [html.text("archived")])
        False -> element.none()
      },
      html.time(
        [
          attr.class("age"),
          attr.datetime(instant),
          attr.title(instant),
          attr.attribute("data-epoch", int.to_string(info.last_active_s)),
          attr.attribute("data-compact", "true"),
        ],
        [html.text(rel_time(timing.wall_now_s(), info.last_active_s))],
      ),
      html.span([attr.class("chev"), attr.aria("hidden", "true")], [
        html.text("›"),
      ]),
    ],
  )
}

/// The Details section: the SELECTED thread's metadata, frozen toolset, tags,
/// and live Context & Cache telemetry + manual Compact context action (Wave 5
/// F5 + F25 + F23, completed by `nexus-vrba`). An ordinary selection reads the
/// summary (bot, provider·model, live-aging created timestamp, frozen toolset
/// chips, tags); a channel selection reads the context (bot, parent). Both
/// surface Context & Cache telemetry whenever `usage` is populated. All values
/// render as Lustre text nodes.
fn details_section(model: Model) -> Element(Msg) {
  let base_rows = case model.selected, model.channel_ctx {
    None, _ -> []
    Some(_), Some(ctx) -> [
      kv_text_row("Bot", bot_display(model, ctx.bot_id) |> option.unwrap("—")),
      kv_text_row("Parent", parent_title(model)),
    ]
    Some(id), None ->
      case summary_by_id(model, id) {
        Ok(summary) ->
          list.flatten([
            [
              kv_text_row(
                "Bot",
                bot_display(model, summary.bot_id) |> option.unwrap("—"),
              ),
              kv_text_row(
                "Provider / model",
                provider_name(model, summary.provider_id)
                  <> " · "
                  <> summary.model,
              ),
              kv_row("Created", time_stamp(Some(summary.created_at))),
              kv_row("Tools", toolset_chips_view(summary.toolset)),
            ],
            case summary.skills {
              [] -> []
              skills -> [kv_row("Skills", toolset_chips_view(skills))]
            },
            case summary.tags {
              [] -> []
              tags -> [
                kv_row(
                  "Tags",
                  html.div(
                    [attr.class("info-tags")],
                    list.map(tags, fn(tag) {
                      html.span([attr.class("badge")], [html.text(tag)])
                    }),
                  ),
                ),
              ]
            },
          ])
        Error(_) -> []
      }
  }
  let context_rows = case model.usage {
    Some(usage) -> [
      kv_row("Context & Cache", context_detail_view(model, usage)),
    ]
    None -> []
  }
  html.section([attr.class("sec"), attr.id("info-details")], [
    html.h3([], [html.text("Details")]),
    html.div([attr.class("kv-list")], list.append(base_rows, context_rows)),
  ])
}

fn toolset_chips_view(toolset: List(String)) -> Element(Msg) {
  case toolset {
    [] -> html.span([attr.class("muted")], [html.text("None (chat only)")])
    names ->
      html.div(
        [attr.class("info-tools")],
        list.map(names, fn(name) {
          html.span([attr.class("tool-chip")], [html.text(name)])
        }),
      )
  }
}

fn kv_text_row(label: String, value: String) -> Element(Msg) {
  kv_row(label, html.text(value))
}

fn kv_row(label: String, value: Element(Msg)) -> Element(Msg) {
  html.div([attr.class("kv")], [
    html.span([attr.class("k")], [html.text(label)]),
    html.div([attr.class("kv-val")], [value]),
  ])
}

fn context_detail_view(
  model: Model,
  usage: thread.ContextUsage,
) -> Element(Msg) {
  let warn = usage_pill_warn(usage)
  let archived = selected_archived(model)
  let read_only = is_read_only(model)
  let compact_disabled =
    archived
    || read_only
    || model.streaming
    || model.compacting
    || model.create_pending
    || model.grant_minting
    || option.is_none(model.selected)
  html.div([attr.class("context-detail")], [
    html.span(
      [
        attr.class(case warn {
          True -> "telemetry-line warn"
          False -> "telemetry-line"
        }),
      ],
      [html.text(context_usage_detail(usage))],
    ),
    case cache_telemetry_detail(usage) {
      Some(line) ->
        html.span([attr.class("telemetry-line muted")], [html.text(line)])
      None -> element.none()
    },
    case warn && !archived && !read_only {
      True ->
        html.p([attr.class("context-tip")], [
          html.text(
            "Context ≥80% — compact now or send /compact [focus] to keep specific details.",
          ),
        ])
      False -> element.none()
    },
    case auth.can_mutate_threads(model.principal.role) {
      False -> element.none()
      True ->
        html.div([attr.class("context-actions")], [
          html.button(
            [
              attr.id("compact-context"),
              attr.type_("button"),
              attr.class("mini"),
              attr.disabled(compact_disabled),
              attr.aria("busy", bool_aria(model.compacting)),
              event.on_click(PaneCompactRequested),
            ],
            [
              html.text(case model.compacting {
                True -> "Compacting…"
                False -> "Compact context"
              }),
            ],
          ),
        ])
    },
  ])
}

fn provider_name(model: Model, provider_id: String) -> String {
  case list.find(model.provider_list, fn(p) { p.id == provider_id }) {
    Ok(p) -> p.name
    Error(_) -> provider_id
  }
}

fn sidebar(model: Model) -> Element(Msg) {
  // The create panel is GONE (threads are bot-only now, and the bot is
  // picked beside the chat entry field): the sidebar is the thread list
  // alone. The New button (`#new-thread`, same spot as ever) enters
  // compose-new mode — deselect — and the composer grows its bot picker.
  html.aside([attr.id("sidebar")], [
    html.section([], [
      html.div([attr.class("section-head")], [
        html.h2([], [html.text("Threads")]),
        html.div([attr.class("section-actions")], [
          case auth.can_mutate_threads(model.principal.role) {
            False -> element.none()
            True ->
              html.button(
                [
                  attr.id("new-thread"),
                  attr.type_("button"),
                  attr.title(
                    "Start a new thread (n) — pick a bot above the composer",
                  ),
                  event.on_click(NewThreadToggled),
                ],
                [html.text("New")],
              )
          },
          html.button(
            [
              attr.id("drawer-close"),
              attr.class("drawer-close"),
              attr.type_("button"),
              attr.aria("label", "Close threads"),
              event.on_click(DrawerClosed),
            ],
            [html.text("×")],
          ),
        ]),
      ]),
      project_filter_row(model),
      source_filter_row(model),
      tag_filter_row(model),
      html.div(
        [attr.id("thread-list"), attr.class("thread-list")],
        thread_rows(model),
      ),
      // The archived toggle sits BETWEEN the active rows and the archive
      // group (#107 follow-up): clicking it grows the section underneath,
      // so the control never moves. `#show-archived` keeps its id — the
      // browser suite drives it.
      html.div([attr.class("archive-toggle-row")], [
        html.button(
          [
            attr.id("show-archived"),
            attr.type_("button"),
            attr.class(case model.show_archived {
              True -> "toggle on"
              False -> "toggle"
            }),
            attr.aria("pressed", bool_aria(model.show_archived)),
            event.on_click(ArchivedToggled),
          ],
          [
            html.text(case model.show_archived {
              True -> "Hide archived"
              False -> "Show archived"
            }),
          ],
        ),
      ]),
      archived_rows(model),
      shortcuts_legend(),
    ]),
  ])
}

/// Discoverable compact keyboard-shortcut legend at the bottom of `#sidebar`
/// (Wave 6 F19): native `<details>` toggled by click or `?` (`shortcuts_js`),
/// styled with Pico `<kbd>` badges and zero resting noise.
fn shortcuts_legend() -> Element(Msg) {
  html.details(
    [
      attr.id("shortcuts-legend"),
      attr.class("shortcuts-legend"),
    ],
    [
      html.summary([attr.class("shortcuts-summary")], [
        html.text("Shortcuts"),
        html.kbd(
          [attr.class("shortcut-hint-kbd"), attr.aria("hidden", "true")],
          [
            html.text("?"),
          ],
        ),
      ]),
      html.dl([attr.class("shortcuts-list")], [
        shortcut_item(
          [
            html.kbd([], [html.text("/")]),
            html.text(" or "),
            html.kbd([], [html.text("Ctrl/⌘+K")]),
          ],
          "Filter threads",
        ),
        shortcut_item([html.kbd([], [html.text("n")])], "New thread"),
        shortcut_item([html.kbd([], [html.text("i")])], "Open thread info"),
        shortcut_item(
          [html.kbd([], [html.text("Ctrl/⌘+,")])],
          "Toggle settings",
        ),
        shortcut_item(
          [html.kbd([], [html.text("Esc")])],
          "Close, return to chat, or stop",
        ),
        shortcut_item([html.kbd([], [html.text("Enter")])], "Send message"),
        shortcut_item([html.kbd([], [html.text("Shift+Enter")])], "New line"),
      ]),
    ],
  )
}

fn shortcut_item(keys: List(Element(Msg)), label: String) -> Element(Msg) {
  html.div([attr.class("shortcut-row")], [
    html.dt([], keys),
    html.dd([], [html.text(label)]),
  ])
}

/// The composer's compose-new bot picker: a labelled select rendered
/// directly ABOVE the entry field whenever no thread is selected. The
/// bot the next send starts the thread from — type the message first,
/// then pick (or change your mind about) the bot; the select is a pure
/// model write and the uncontrolled textarea never moves, so the draft
/// survives every change. Kept the `#bot-picker` id the browser suite
/// drives. No empty "— pick —" placeholder option: the mode itself is
/// the empty state, and `BotsLoaded` defaults the selection to the first
/// bot — with bots present, a send is always one Enter away.
fn bot_picker_bar(model: Model) -> Element(Msg) {
  case model.bot_list {
    [] ->
      html.div([attr.id("composer-bot")], [
        html.span([attr.class("muted")], [
          html.text("No bots configured yet."),
        ]),
        html.button(
          [
            attr.id("open-settings-empty"),
            attr.type_("button"),
            attr.class("open-settings-btn"),
            event.on_click(SettingsToggled),
          ],
          [html.text("Open Settings")],
        ),
      ])
    bots -> {
      let active_projects =
        list.filter(model.project_list, fn(p) { !project.is_archived(p) })
      html.div(
        [attr.id("composer-bot")],
        list.flatten([
          [
            html.label([attr.for("bot-picker")], [html.text("Bot")]),
            html.select(
              [
                attr.id("bot-picker"),
                attr.aria("label", "Bot for the new thread"),
                create_bot_change(),
              ],
              list.map(bots, fn(bot) {
                html.option(
                  [
                    attr.value(bot.id),
                    attr.selected(model.create_bot == Some(bot.id)),
                  ],
                  bot.name,
                )
              }),
            ),
          ],
          case active_projects {
            [] -> []
            projects -> [
              html.label([attr.for("project-picker")], [html.text("Project")]),
              html.select(
                [
                  attr.id("project-picker"),
                  attr.aria("label", "Project for the new thread"),
                  create_project_change(),
                ],
                [
                  html.option(
                    [
                      attr.value(""),
                      attr.selected(model.create_project == None),
                    ],
                    "No project",
                  ),
                  ..list.map(projects, fn(p) {
                    html.option(
                      [
                        attr.value(p.slug),
                        attr.selected(model.create_project == Some(p.slug)),
                      ],
                      p.name,
                    )
                  })
                ],
              ),
            ]
          },
        ]),
      )
    }
  }
}

/// The selected thread's parent id when it is a channel (the pane's
/// selection-without-listing mapping): `Some(parent)` while a channel is
/// viewed, None otherwise.
fn channel_ctx_of(model: Model) -> Option(String) {
  model.channel_ctx |> option.map(fn(ctx) { ctx.parent_id })
}

/// The tag-filter input. Uncontrolled like the composer: its text rides the
/// `input` event, and programmatic changes (chip click, clear) rotate the
/// key so the client replaces the element with the new value baked in —
/// no value patch can race the user's typing that way. The clear × floats
/// INSIDE the input (#107): `.filter-box` is the positioning context, and
/// the whole box rides the keyed rotation so a programmatic set rebuilds
/// input and button together.
fn tag_filter_row(model: Model) -> Element(Msg) {
  keyed.element("div", [attr.class("filter-row")], [
    #(
      "tag-filter-" <> int.to_string(model.filter_gen),
      html.div([attr.class("filter-box")], [
        html.input([
          attr.id("tag-filter"),
          attr.type_("text"),
          attr.value(model.tag_filter),
          attr.placeholder("Filter by title or tag… (/)"),
          attr.aria("label", "Filter threads"),
          filter_changed(),
        ]),
        case string.trim(model.tag_filter) {
          "" -> element.none()
          _ ->
            html.button(
              [
                attr.id("filter-clear"),
                attr.type_("button"),
                attr.title("Clear filter"),
                // The × glyph alone is a weak accessible name; say it.
                attr.aria("label", "Clear filter"),
                event.on_click(TagFilterSet("")),
              ],
              [html.text("×")],
            )
        },
      ]),
    ),
  ])
}

/// The visible ACTIVE rows: the filter runs first (title + tags), then
/// the list splits into the pinned section and the recency buckets.
/// Archived rows render separately, below the toggle (see `archived_rows`).
fn thread_rows(model: Model) -> List(Element(Msg)) {
  let visible =
    list.filter(model.threads, fn(summary) {
      matches_project_filter(summary, model.project_filter)
      && matches_source_filter(summary, model.source_filter)
      && matches_filter(summary, model.tag_filter)
    })
  case list.any(visible, fn(summary) { !summary.archived }) {
    False ->
      // The muted line is the active section's empty state. With the
      // archive revealed and matching archived rows below the toggle,
      // the view is NOT empty — printing "no matches" above them would
      // lie, so the line steps aside and the group speaks for itself.
      case
        model.show_archived
        && list.any(visible, fn(summary) { summary.archived })
      {
        True -> []
        False -> [
          html.p([attr.class("muted")], [html.text(empty_state_text(model))]),
        ]
      }
    True -> {
      let pinned = list.filter(visible, fn(s) { s.pinned && !s.archived })
      let unpinned = list.filter(visible, fn(s) { !s.pinned && !s.archived })
      let pinned_group = case pinned {
        [] -> element.none()
        rows ->
          html.div([attr.class("thread-group pinned-group")], [
            html.h3([attr.id("group-pinned"), attr.class("group-label")], [
              html.text("Pinned"),
            ]),
            html.ul(
              [
                attr.class("thread-group-list"),
                attr.role("list"),
                attr.aria("labelledby", "group-pinned"),
              ],
              list.map(rows, thread_row(model, _)),
            ),
          ])
      }
      [pinned_group, ..bucket_groups(model, unpinned)]
    }
  }
}

/// The archive group, rendered by `sidebar` BELOW the toggle so the
/// control sits between the active rows and the archived ones: clicking
/// the toggle grows this section underneath without moving the button.
fn archived_rows(model: Model) -> Element(Msg) {
  case model.show_archived {
    False -> element.none()
    True -> {
      let archived =
        list.filter(model.threads, fn(summary) {
          summary.archived
          && matches_project_filter(summary, model.project_filter)
          && matches_source_filter(summary, model.source_filter)
          && matches_filter(summary, model.tag_filter)
        })
      case archived {
        [] -> element.none()
        rows ->
          html.div([attr.class("thread-group archive-group")], [
            html.h3([attr.id("group-archived"), attr.class("group-label")], [
              html.text("Archived"),
            ]),
            html.ul(
              [
                attr.class("thread-group-list"),
                attr.role("list"),
                attr.aria("labelledby", "group-archived"),
              ],
              list.map(rows, thread_row(model, _)),
            ),
          ])
      }
    }
  }
}

fn empty_state_text(model: Model) -> String {
  case
    string.trim(model.tag_filter) == ""
    && model.project_filter == FilterAllProjects
    && model.source_filter == FilterAllSources
  {
    True ->
      case model.show_archived {
        // The muted line is the ACTIVE section's empty state; with the
        // archive revealed, archived rows may still sit below the toggle.
        True -> "No active threads."
        False -> "No threads yet."
      }
    False -> "No threads match the filter."
  }
}

fn bucket_id(wanted: Bucket) -> String {
  case wanted {
    Today -> "group-today"
    Yesterday -> "group-yesterday"
    Previous7Days -> "group-previous-7-days"
    Older -> "group-older"
  }
}

/// Recency buckets for the unpinned rows, oldest label last. The registry
/// already sorted by activity, so each bucket keeps that order.
fn bucket_groups(
  model: Model,
  summaries: List(thread.ThreadSummary),
) -> List(Element(Msg)) {
  let now = timing.wall_now_s()
  [Today, Yesterday, Previous7Days, Older]
  |> list.map(fn(wanted) {
    #(
      wanted,
      list.filter(summaries, fn(s) { bucket(now, s.last_active_at) == wanted }),
    )
  })
  |> list.filter(fn(entry) { entry.1 != [] })
  |> list.map(fn(entry) {
    let #(wanted, rows) = entry
    let heading_id = bucket_id(wanted)
    html.div([attr.class("thread-group")], [
      html.h3([attr.id(heading_id), attr.class("group-label")], [
        html.text(bucket_label(wanted)),
      ]),
      html.ul(
        [
          attr.class("thread-group-list"),
          attr.role("list"),
          attr.aria("labelledby", heading_id),
        ],
        list.map(rows, thread_row(model, _)),
      ),
    ])
  })
}

/// The header's thread context (ui-polish F8): the selected thread's
/// title. An untitled thread falls back to "Untitled thread" (the
/// row-title rule); with nothing selected the `model_label` fallbacks
/// render — blank until there is something to say ("thread ended"),
/// never a connection state (the `.conn` group owns that). A selected
/// CHANNEL is not in the list (the sidebar projection hides channels) —
/// its label is the target bot's name, falling back to the frozen
/// creation title when the bot row is gone (rehydrate NULLs the
/// pointer; `create_dm` titled the channel with the name, so the
/// fallback still reads as a name).
fn header_title(model: Model) -> String {
  case model.channel_ctx {
    Some(ctx) ->
      case bot_display(model, ctx.bot_id) {
        Some(bot_name) -> bot_name
        None ->
          case ctx.title {
            "" -> "channel"
            titled -> titled
          }
      }
    None ->
      case model.selected {
        Some(id) ->
          case list.find(model.threads, fn(s) { s.id == id }) {
            Ok(summary) -> display_title(summary)
            Error(_) -> model.model_label
          }
        None -> model.model_label
      }
  }
}

/// The selected channel's parent's display title (the breadcrumb's
/// label). The parent is an ordinary thread and the FK CASCADE means it
/// outlives the channel, so the list lookup always resolves — the id
/// fallback covers only the transient window before the first list
/// lands.
fn parent_title(model: Model) -> String {
  case model.channel_ctx {
    None -> ""
    Some(ctx) ->
      case list.find(model.threads, fn(s) { s.id == ctx.parent_id }) {
        Ok(summary) -> display_title(summary)
        Error(_) -> ctx.parent_id
      }
  }
}

/// Display title for a thread: its title, or "Untitled thread" until the
/// first message auto-titles it (#107 follow-up: the alias fallback was a
/// milestone-era identity cue — the same one that left the subtitle — so
/// an untitled thread reads as a plain placeholder in the row and the
/// header, not as a bare model name).
fn display_title(summary: thread.ThreadSummary) -> String {
  case summary.title {
    "" -> "Untitled thread"
    titled -> titled
  }
}

/// One sidebar row (`<li>` inside its bucket's `<ul>`): a borderless select
/// button (title + bot/live-age subtitle), tag chips, <=4 primary controls
/// (with a compact `More` overflow menu for `Tags` + `.ctl.danger` `Delete`),
/// and hidden inline editors + delete confirmation. Everything is escaped
/// Lustre text nodes — no innerHTML anywhere.
fn thread_row(model: Model, summary: thread.ThreadSummary) -> Element(Msg) {
  let id = summary.id
  // Selection-without-listing (bot-channels plan, #123): while a CHANNEL
  // is viewed, the sidebar highlights the PARENT's row — the channel
  // itself is never listed (`channel_ctx` is Some only for the current
  // selection, so exactly one row carries the highlight either way).
  let selected = model.selected == Some(id) || channel_ctx_of(model) == Some(id)
  let title = display_title(summary)
  let menu_is_open = model.menu_open == Some(id)
  let rename_is_open = model.rename_open == Some(id)
  let tags_is_open = model.tags_open == Some(id)
  let confirm_is_open = model.confirm_delete == Some(id)
  let row_active =
    menu_is_open || rename_is_open || tags_is_open || confirm_is_open
  let row_class =
    "thread-row"
    <> case selected {
      True -> " selected"
      False -> ""
    }
    <> case row_active {
      True -> " row-active"
      False -> ""
    }
  // The subtitle is provenance + live-aging compact timestamp (#107 + Wave 3
  // F28): a bot-sourced thread leads with the bot's name; a deleted bot shows
  // nothing and self-heals on rehydrate (SET NULL). The relative age rides a
  // `<time data-epoch data-compact="true">` so `timestamps_js` keeps it fresh.
  let sub_base = case bot_display(model, summary.bot_id) {
    Some(bot_name) -> [
      html.text(bot_name <> " · "),
      compact_time_stamp(summary.last_active_at),
    ]
    None -> [compact_time_stamp(summary.last_active_at)]
  }
  let sub_with_project = case summary.project_slug {
    Some(slug) ->
      list.append(sub_base, [
        html.span(
          [attr.class("project-badge"), attr.title("Project: " <> slug)],
          [html.text(project_display(model, slug))],
        ),
      ])
    None -> sub_base
  }
  let sub_children = case summary.schedule_id {
    Some(_) ->
      list.append(sub_with_project, [
        html.span(
          [
            attr.class("project-badge schedule-badge"),
            attr.title("Scheduled run"),
          ],
          [html.text("Scheduled")],
        ),
      ])
    None -> sub_with_project
  }
  let delete_prompt = case confirm_is_open, model.confirm_delete_channels {
    True, Some(1) ->
      "Delete this thread and its 1 bot channel? This cannot be undone."
    True, Some(n) if n > 1 ->
      "Delete this thread and its "
      <> int.to_string(n)
      <> " bot channels? This cannot be undone."
    _, _ -> "Delete this thread? This cannot be undone."
  }
  let menu_id = "row-menu-" <> id
  html.li([attr.class(row_class), attr.data("thread-id", id)], [
    html.button(
      [
        attr.class("thread-main"),
        attr.type_("button"),
        attr.aria("current", bool_aria(selected)),
        event.on_click(Select(id)),
      ],
      [
        html.span([attr.class("thread-title"), attr.title(title)], [
          case summary.pinned {
            True ->
              html.span([attr.class("pin-glyph"), attr.aria("hidden", "true")], [
                html.text("📌 "),
              ])
            False -> element.none()
          },
          html.text(title),
        ]),
        html.span([attr.class("thread-sub")], sub_children),
      ],
    ),
    case summary.tags {
      [] -> element.none()
      tags ->
        html.span(
          [attr.class("tag-chips")],
          list.map(tags, fn(tag) {
            html.button(
              [
                attr.class("tag-chip"),
                attr.type_("button"),
                attr.title("Filter by " <> tag),
                event.on_click(TagFilterSet(tag)),
              ],
              [html.text(tag)],
            )
          }),
        )
    },
    case summary.read_only {
      True ->
        html.span([attr.class("read-only-badge")], [
          html.text("Read-only (project deleted)"),
        ])
      False -> element.none()
    },
    case auth.can_mutate_threads(model.principal.role) {
      False -> element.none()
      True ->
        html.div([attr.class("row-controls")], [
          // Invariant: an archived thread is never pinned (archiving
          // unpins; the registry refuses pins on archived rows), so the
          // control simply does not exist there.
          case summary.archived {
            True -> element.none()
            False ->
              ui_settings.control_labeled(
                case summary.pinned {
                  True -> "Unpin"
                  False -> "Pin"
                },
                case summary.pinned {
                  True -> "Unpin this thread"
                  False -> "Pin this thread to the top"
                },
                case summary.pinned {
                  True -> "Unpin " <> title
                  False -> "Pin " <> title
                },
                PinToggled(id),
              )
          },
          ui_settings.control_labeled(
            "Rename",
            "Rename this thread",
            "Rename " <> title,
            RenameToggled(id),
          ),
          case summary.read_only {
            True -> element.none()
            False ->
              ui_settings.control_labeled(
                case summary.archived {
                  True -> "Restore"
                  False -> "Archive"
                },
                case summary.archived {
                  True -> "Restore this thread to the active list"
                  False -> "Archive (soft-hide) this thread"
                },
                case summary.archived {
                  True -> "Restore " <> title
                  False -> "Archive " <> title
                },
                Archived(id, !summary.archived),
              )
          },
          html.button(
            [
              attr.class(case menu_is_open {
                True -> "ctl row-more-btn on"
                False -> "ctl row-more-btn"
              }),
              attr.type_("button"),
              attr.title("More actions"),
              attr.aria("label", "More actions for " <> title),
              attr.aria("expanded", bool_aria(menu_is_open)),
              attr.aria("controls", menu_id),
              event.on_click(MenuToggled(id)),
            ],
            [html.text("More")],
          ),
        ])
    },
    // Secondary row actions (Wave 3 F16): keeps primary `.row-controls` at
    // <=4 visible buttons and separates destructive Delete (`.ctl.danger`).
    case auth.can_mutate_threads(model.principal.role) {
      False -> element.none()
      True ->
        html.div(
          [
            attr.id(menu_id),
            attr.class("row-menu"),
            attr.hidden(!menu_is_open),
          ],
          [
            ui_settings.control_labeled(
              "Tags",
              "Edit tags for this thread",
              "Edit tags for " <> title,
              TagsToggled(id),
            ),
            ui_settings.danger_control_labeled(
              "Delete",
              "Delete this thread forever",
              "Delete " <> title,
              DeleteRequested(id),
            ),
          ],
        )
    },
    // Inline rename editor (hidden until opened; the input is
    // uncontrolled-with-value — patches only fire when the stored title
    // itself changes, so typing is never clobbered mid-edit).
    html.form(
      [
        attr.class("inline-editor"),
        attr.action("#"),
        attr.hidden(!rename_is_open),
        rename_submitted(id),
      ],
      [
        html.input([
          attr.type_("text"),
          attr.name("title"),
          attr.value(summary.title),
          attr.placeholder("Thread title"),
          attr.aria("label", "New title for " <> title),
          attr.autofocus(rename_is_open),
        ]),
        html.button([attr.type_("submit")], [html.text("Save")]),
        html.button([attr.type_("button"), event.on_click(RenameToggled(id))], [
          html.text("Cancel"),
        ]),
      ],
    ),
    // Inline tag editor: comma-separated.
    html.form(
      [
        attr.class("inline-editor"),
        attr.action("#"),
        attr.hidden(!tags_is_open),
        tags_submitted(id),
      ],
      [
        html.input([
          attr.type_("text"),
          attr.name("tags"),
          attr.value(string.join(summary.tags, ", ")),
          attr.placeholder("Tags, comma-separated"),
          attr.aria("label", "Tags for " <> title),
          attr.autofocus(tags_is_open),
        ]),
        html.button([attr.type_("submit")], [html.text("Save")]),
        html.button([attr.type_("button"), event.on_click(TagsToggled(id))], [
          html.text("Cancel"),
        ]),
      ],
    ),
    // Two-step delete confirmation (Wave 3 F17: warns explicitly when a
    // parent thread has child bot channels that will be CASCADE-deleted).
    html.div(
      [
        attr.class("confirm-delete"),
        attr.hidden(!confirm_is_open),
      ],
      [
        html.span([], [html.text(delete_prompt)]),
        html.button(
          [
            attr.type_("button"),
            attr.class("danger"),
            attr.aria("label", "Delete " <> title <> " forever"),
            event.on_click(DeleteConfirmed(id)),
          ],
          [html.text("Delete forever")],
        ),
        html.button(
          [
            attr.type_("button"),
            attr.aria("label", "Keep " <> title),
            event.on_click(DeleteCancelled),
          ],
          [html.text("Keep")],
        ),
      ],
    ),
  ])
}

/// Compact live-aging timestamp for sidebar `.thread-sub` rows (Wave 3 F28):
/// renders `<time data-epoch data-compact="true">` with the server's `rel_time`
/// label as no-JS fallback and the RFC3339 instant as `datetime` / `title` so
/// `timestamps_js` keeps sidebar ages fresh and localizes hover tooltips.
fn compact_time_stamp(at: Int) -> Element(Msg) {
  let instant = timing.wall_to_rfc3339(at)
  html.time(
    [
      attr.class("ts-compact"),
      attr.datetime(instant),
      attr.title(instant),
      attr.attribute("data-epoch", int.to_string(at)),
      attr.attribute("data-compact", "true"),
    ],
    [html.text(rel_time(timing.wall_now_s(), at))],
  )
}

fn chat(model: Model) -> Element(Msg) {
  let has_thread = option.is_some(model.selected)
  html.main([attr.id("chat")], [
    // `#log-wrap` anchors the jump button to the log's bottom edge (the
    // log itself is the scroll container, so the button must not live in
    // it). See `jump_latest` for why the button is inert.
    html.div([attr.id("log-wrap")], [
      // `.conversation` is the centered column that keeps wide screens from
      // pinning user/assistant turns to opposite edges (ui-polish F6) — see
      // the css() comment in `nexus/ui/page`. `#log` stays the scroll container
      // (the autoscroll script observes it), so the wrapper goes inside it.
      // `#log` deliberately omits `aria-live`: streaming deltas mutate the
      // live bubble token-by-token, which would flood screen readers. Status
      // announcements live on `#loop-status`, `.conn`, and `.note.err`
      // instead (Wave 4 F10).
      html.div([attr.id("log")], [
        html.div([attr.class("conversation")], log_lines(model)),
      ]),
      jump_latest(),
    ]),
    loop_chip(model),
    archive_undo_bar(model),
    // COMPOSE-NEW (no thread selected): the bot picker sits directly
    // above the entry field — pick (or change your mind about) the bot
    // the first send will start the thread from. It is NOT keyed with
    // the textarea and replacing it never touches the draft.
    case has_thread, auth.can_mutate_threads(model.principal.role) {
      True, _ -> element.fragment([read_only_bar(model), archived_bar(model)])
      False, True -> bot_picker_bar(model)
      False, False -> element.none()
    },
    offline_banner("offline-banner", Some("offline-reload")),
    case auth.can_mutate_threads(model.principal.role) {
      True -> composer(model, has_thread)
      False ->
        html.div([attr.id("readonly-role-bar"), attr.role("status")], [
          html.text("Read-only access — sending messages is disabled."),
        ])
    },
    // The composer hints (the mock): the channel view names the parent
    // it hangs off; a thread WITH channels points at the pane, so the
    // hidden rows are discoverable. Both are plain text nodes.
    composer_hints(model),
  ])
}

/// High-contrast WebSocket disconnect/reconnect banner (Wave 6 F11). Hidden
/// via CSS while online and revealed whenever `indicator_js` sets
/// `data-offline="true"` on `#app` upon `lustre:close` (cleared on
/// `lustre:connect`). The chat view mounts it above `#composer` with the
/// `#offline-reload` anchor; Settings mounts its own in-flow copy at the top
/// of `.settings-body` (`nexus/ui/settings`, Wave 2 F7) with Settings-specific
/// copy and no reload id so `#offline-reload` stays unique. Static markup —
/// `indicator_js` delegates `[data-offline-reload]` to `location.reload()`
/// and `href=""` stays a valid no-JS fallback keeping `?token=`.
fn offline_banner(id: String, reload_id: Option(String)) -> Element(Msg) {
  html.div(
    [
      attr.id(id),
      attr.class("offline-banner"),
      attr.role("alert"),
      attr.aria("live", "assertive"),
    ],
    [
      html.span([attr.class("offline-banner-text")], [
        html.span(
          [attr.class("offline-banner-glyph"), attr.aria("hidden", "true")],
          [html.text("!")],
        ),
        html.text("Disconnected from nexus — reconnecting… Sends are paused."),
      ]),
      html.a(
        [
          attr.class("offline-reload"),
          attr.href(""),
          attr.attribute("data-offline-reload", "true"),
          ..case reload_id {
            Some(name) -> [attr.id(name)]
            None -> []
          }
        ],
        [html.text("Reload")],
      ),
    ],
  )
}

/// The muted contextual line under the composer: shown while viewing a child
/// bot channel so the operator knows which parent owns it, or when an active
/// thread reaches ≥80% context usage (Wave 5 F25) to point at manual
/// compaction (`/compact [focus]` or Thread Info). Parent threads without a
/// warning surface their channel count on `#info-btn` with no permanent footer.
fn composer_hints(model: Model) -> Element(Msg) {
  case model.view {
    SettingsView -> element.none()
    ChatView -> {
      let channel_hint = case model.channel_ctx {
        Some(_) -> [
          html.div([attr.id("hint-child"), attr.class("hint")], [
            html.text(
              "You're viewing a bot channel of \""
              <> parent_title(model)
              <> "\"",
            ),
          ]),
        ]
        None -> []
      }
      let compact_hint = case
        selected_archived(model) || is_read_only(model),
        model.compacting,
        model.usage
      {
        False, False, Some(usage) ->
          case usage_pill_warn(usage) {
            True -> [
              html.div([attr.id("hint-compact"), attr.class("hint warn")], [
                html.text(
                  "Context ≥80% full — open Info to compact or send /compact [focus]",
                ),
              ]),
            ]
            False -> []
          }
        _, _, _ -> []
      }
      case list.append(channel_hint, compact_hint) {
        [] -> element.none()
        hints -> html.div([attr.id("composer-hints")], hints)
      }
    }
  }
}

/// Server-rendered "jump to latest" control, hidden until the page
/// shell's autoscroll script un-hides it. Inert by construction — no
/// event handler, a text node, nothing derived from model output: only
/// the browser knows the scroll position and the user's intent, so the
/// static `autoscroll_js` script in `nexus/ui/page` owns the behaviour
/// (delegated click, `hidden` toggling). It starts hidden because a
/// fresh view opens at the bottom.
fn jump_latest() -> Element(Msg) {
  html.button(
    [
      attr.id("jump-latest"),
      attr.type_("button"),
      attr.aria("label", "Jump to latest"),
      attr.hidden(True),
    ],
    [html.text("↓")],
  )
}

/// Human-readable operator status for the live agent loop: maps internal
/// wire phases (`"request"`, `"tools"`, `"guard"`) to clear copy and falls
/// back to generic operator wording (`"Working"`) for any unknown phase so
/// raw wire tokens never surface verbatim.
pub fn loop_status_label(iteration: Int, max: Int, phase: String) -> String {
  let phase_label = case phase {
    "request" -> "Waiting for model"
    "tools" -> "Running tools"
    "guard" -> "Limit reached"
    _ -> "Working"
  }
  "Step "
  <> int.to_string(iteration)
  <> "/"
  <> int.to_string(max)
  <> " · "
  <> phase_label
}

/// Iteration and turn-completion status region (`#loop-status`). Always stays
/// exposed in the accessibility tree (visually hidden via `.sr-only` when idle
/// or completed instead of `hidden`/`display: none`) so screen readers never
/// miss the initial step announcement and also receive polite completion
/// signals (`"Reply complete"`, `"Reply stopped"`, `"Context compacted"`).
/// Wave 6 F20 fills the prefill (`"Waiting for model…"`) and cancellation
/// (`"Stopping…"`) gaps in the turn lifecycle.
fn loop_chip(model: Model) -> Element(Msg) {
  let busy = model.streaming || model.compacting
  let prefill =
    model.streaming
    && option.is_none(model.loop)
    && option.is_none(model.bubble)
    && option.is_none(model.thinking)
    && model.pending == []
  case model.stopping && busy, model.compacting, model.loop, prefill {
    True, _, _, _ ->
      html.div(
        [
          attr.id("loop-status"),
          attr.class("loop-status stopping"),
          attr.role("status"),
          attr.aria("live", "polite"),
          attr.aria("label", "Turn status"),
        ],
        [html.text("Stopping…")],
      )
    False, True, _, _ ->
      html.div(
        [
          attr.id("loop-status"),
          attr.class("loop-status compacting"),
          attr.role("status"),
          attr.aria("live", "polite"),
          attr.aria("label", "Compaction status"),
        ],
        [html.text("Compacting context…")],
      )
    False, False, Some(LoopState(iteration, max, phase)), _ -> {
      let phase_class = case phase {
        "request" | "tools" | "guard" -> " " <> phase
        _ -> ""
      }
      let visibility_class = case model.streaming {
        True -> ""
        False -> " sr-only"
      }
      html.div(
        [
          attr.id("loop-status"),
          attr.class("loop-status" <> phase_class <> visibility_class),
          attr.role("status"),
          attr.aria("live", "polite"),
          attr.aria("label", "Agent loop status"),
        ],
        [html.text(loop_status_label(iteration, max, phase))],
      )
    }
    False, False, None, True ->
      html.div(
        [
          attr.id("loop-status"),
          attr.class("loop-status prefill"),
          attr.role("status"),
          attr.aria("live", "polite"),
          attr.aria("label", "Agent loop status"),
        ],
        [html.text("Waiting for model…")],
      )
    False, False, None, False ->
      html.div(
        [
          attr.id("loop-status"),
          attr.class("loop-status sr-only"),
          attr.role("status"),
          attr.aria("live", "polite"),
        ],
        [html.text(option.unwrap(model.turn_notice, ""))],
      )
  }
}

/// True when the currently selected thread (ordinary or channel) is
/// archived. Compose-new (`selected: None`) is never archived.
fn selected_archived(model: Model) -> Bool {
  case model.selected, model.channel_ctx {
    None, _ -> False
    Some(_), Some(ctx) -> ctx.archived
    Some(id), None ->
      case list.find(model.threads, fn(s) { s.id == id }) {
        Ok(summary) -> summary.archived
        Error(_) -> False
      }
  }
}

/// Inline Undo banner shown after archiving the currently open thread (Wave 3
/// F17): gives the operator one-click recovery back into the archived thread
/// while keeping the compose-new state underneath. All text stays Lustre text
/// nodes (hostile-text safe).
fn archive_undo_bar(model: Model) -> Element(Msg) {
  case model.archived_undo {
    None -> element.none()
    Some(#(id, title)) ->
      html.div(
        [
          attr.id("archive-undo"),
          attr.class("archive-undo-bar"),
          attr.role("status"),
          attr.aria("live", "polite"),
        ],
        [
          html.span([attr.class("archive-undo-text")], [
            html.text("Thread archived — " <> title),
          ]),
          html.div([attr.class("archive-undo-actions")], [
            html.button(
              [
                attr.id("archive-undo-btn"),
                attr.type_("button"),
                attr.aria("label", "Undo archiving " <> title),
                event.on_click(ArchiveUndoRequested(id)),
              ],
              [html.text("Undo")],
            ),
            html.button(
              [
                attr.id("archive-undo-dismiss"),
                attr.type_("button"),
                attr.class("close"),
                attr.aria("label", "Dismiss archive notice"),
                attr.title("Dismiss"),
                event.on_click(ArchiveUndoDismissed),
              ],
              [html.text("×")],
            ),
          ]),
        ],
      )
  }
}

/// Whether the currently selected thread or channel failed `lazy_start` and
/// is displayed read-only. When both archived and read-only, `#read-only-bar`
/// renders above `#archived-bar` and the composer placeholder shows read-only.
fn is_read_only(model: Model) -> Bool {
  option.is_some(model.read_only_reason)
}

/// Inline banner shown above the disabled composer when a thread or channel
/// failed `lazy_start` and its persisted history is displayed read-only.
fn read_only_bar(model: Model) -> Element(Msg) {
  case model.read_only_reason {
    None -> element.none()
    Some(reason) -> {
      let subject = case model.channel_ctx {
        Some(_) -> "this channel"
        None -> "this thread"
      }
      html.div([attr.id("read-only-bar"), attr.role("alert")], [
        html.span([], [
          html.text(
            "Read-only — "
            <> subject
            <> " could not be started ("
            <> reason
            <> ").",
          ),
        ]),
      ])
    }
  }
}

/// Inline restore bar rendered directly above the disabled composer when
/// viewing an archived thread or channel. Ordinary threads restore
/// themselves; channels archived with a top-level parent restore that
/// parent (preserving the cascade invariant that no active channel sits
/// under an archived parent); nested grandchild channels link back to
/// their parent; individually archived channels restore themselves.
fn archived_bar(model: Model) -> Element(Msg) {
  case
    selected_archived(model),
    selected_project_read_only(model),
    model.selected,
    model.channel_ctx
  {
    False, _, _, _ | _, _, None, _ -> element.none()
    True, True, Some(_), _ ->
      html.div([attr.id("archived-bar"), attr.class("read-only-archived")], [
        html.span([attr.role("status")], [
          html.text("Read-only (project deleted)"),
        ]),
      ])
    True, False, Some(id), None ->
      html.div([attr.id("archived-bar")], [
        html.span([attr.role("status")], [html.text("This thread is archived.")]),
        case auth.can_mutate_threads(model.principal.role) {
          False -> element.none()
          True ->
            html.button(
              [
                attr.id("restore-thread"),
                attr.type_("button"),
                attr.title("Restore this thread to resume sending messages"),
                event.on_click(Archived(id, False)),
              ],
              [html.text("Restore")],
            )
        },
      ])
    True, False, Some(id), Some(ctx) -> {
      let #(notice, label, title, msg) = case
        list.find(model.threads, fn(s) { s.id == ctx.parent_id })
      {
        Ok(parent) ->
          case parent.archived {
            True -> #(
              "This channel is archived with its parent thread.",
              "Restore parent",
              "Restore the parent thread and its channels",
              Archived(parent.id, False),
            )
            False -> #(
              "This channel is archived.",
              "Restore",
              "Restore this channel to resume sending messages",
              Archived(id, False),
            )
          }
        Error(_) -> #(
          "This channel is archived with its parent thread.",
          "Go to parent",
          "Open the parent thread",
          Select(ctx.parent_id),
        )
      }
      html.div([attr.id("archived-bar")], [
        html.span([attr.role("status")], [html.text(notice)]),
        html.button(
          [
            attr.id("restore-thread"),
            attr.type_("button"),
            attr.title(title),
            event.on_click(msg),
          ],
          [html.text(label)],
        ),
      ])
    }
  }
}

/// The composer is a `<form>` holding an *uncontrolled* textarea inside a
/// *keyed* container — the pattern Lustre documents for server components.
///
/// A server component cannot cancel an event's default action conditionally
/// (its handler runs on the server, after the browser already inserted the
/// newline), so a controlled draft would always lose the race against the
/// newline's `input` echo arriving over the WebSocket. Instead the textarea
/// owns its text locally:
///
/// - Enter is read at `keydown` time, when `target.value` is still
///   newline-free, and carries the text in the message itself.
/// - The Send button is a real submit button: the browser assembles the
///   form data (`detail.formData`) for us, also newline-free.
/// - On `SendAccepted` the textarea's key changes, which replaces the
///   element wholesale — clearing it no `value` patch ever could — and its
///   `autofocus` attribute puts the caret right back for the next turn.
fn composer(model: Model, has_thread: Bool) -> Element(Msg) {
  // Where a send can go: an active selected thread, or — compose-new — any
  // bot to start one from. An archived thread stands the composer down
  // (paired with `#archived-bar` above it to restore). No bots and no
  // thread means the composer stands down entirely (the empty-state hint
  // points at Settings). While a compose-new create is in flight the Send
  // button stands down too — the update-level guard rejects duplicates,
  // and the button stays honest with it (the #88 rule, composer edition).
  let archived = selected_archived(model)
  let project_read_only = selected_project_read_only(model)
  let read_only = is_read_only(model) || project_read_only
  let can_send =
    !archived && !read_only && { has_thread || model.create_bot != None }
  let busy = model.streaming || model.compacting
  // While a compose-new create is in flight BOTH controls stand down —
  // even if the user selects some other thread in the meantime
  // (`SendRequested` rejects every send until the create's reply lands,
  // and that reply selects the fresh thread itself).
  let send_disabled = busy || !can_send || model.create_pending
  keyed.element(
    "form",
    [attr.id("composer"), attr.action("#"), submit_requested()],
    [
      #(
        "composer-" <> int.to_string(model.composer),
        html.textarea(
          [
            attr.id("input"),
            attr.name("text"),
            attr.aria("label", "Message"),
            attr.rows(3),
            attr.placeholder(
              case project_read_only, read_only, archived, has_thread {
                True, _, _, _ -> "Read-only — project deleted"
                False, True, _, _ -> "Read-only — thread could not be started"
                False, False, True, _ -> "Archived — restore to send messages"
                False, False, False, True ->
                  "Send a message… (Enter · Shift+Enter for a new line)"
                False, False, False, False ->
                  "Describe your first message — it starts the thread with"
                  <> " the picked bot (Enter to send)"
              },
            ),
            attr.autofocus(True),
            // A pending compose-new create also stands the textarea down:
            // `Created` sends the STASHED draft and `SendAccepted` re-keys
            // the element, so edits made meanwhile would be silently lost.
            attr.disabled(!can_send || model.create_pending),
            enter_key(),
            ..case read_only, archived, has_thread {
              True, _, _ | False, True, _ -> []
              False, False, True -> [
                attr.attribute("data-mobile-placeholder", "Send a message…"),
              ]
              False, False, False -> [
                attr.attribute(
                  "data-mobile-placeholder",
                  "Send a message to start the thread…",
                ),
              ]
            }
          ],
          "",
        ),
      ),
      #(
        "controls",
        html.div([attr.class("buttons")], [
          // Stop mounts only during a turn — it used to sit permanently
          // visible-and-disabled while idle (ui-polish F8). Pico's global
          // `[hidden] { display: none !important }` does the hiding,
          // mirroring `#loop-status`'s `hidden` handling.
          html.button(
            [
              attr.id("stop"),
              attr.type_("button"),
              attr.title("Stop generating (Esc)"),
              attr.hidden(!busy),
              attr.disabled(!busy || model.stopping),
              event.on_click(StopRequested),
              ..case model.stopping && busy {
                True -> [attr.aria("busy", "true")]
                False -> []
              }
            ],
            [
              html.text(case model.stopping && busy {
                True -> "Stopping…"
                False -> "Stop"
              }),
            ],
          ),
          html.button(
            [
              attr.id("send"),
              attr.type_("submit"),
              attr.disabled(send_disabled),
              ..case model.create_pending {
                True -> [attr.aria("busy", "true")]
                False -> []
              }
            ],
            [
              html.text(case model.create_pending {
                True -> "Starting…"
                False -> "Send"
              }),
            ],
          ),
        ]),
      ),
    ],
  )
}

fn log_lines(model: Model) -> List(Element(Msg)) {
  // Committed lines first, then the in-flight overlays newest-last: the
  // live thinking block, the streaming bubble, then tool calls still
  // assembling their arguments — reasoning precedes content, live and
  // committed alike. The live overlays render open (full-width blocks),
  // so only committed lines go through the chip-row grouping.
  let retry_disabled =
    model.streaming
    || model.compacting
    || model.create_pending
    || selected_archived(model)
    || is_read_only(model)
  let response_started = case model.bubble {
    Some(_) -> !model.bubble_hidden
    None -> False
  }
  let active_tail = model.streaming && !response_started
  let committed =
    group_chips(
      model.md_cache,
      retry_disabled,
      active_tail,
      list.reverse(model.log),
    )
  let with_thinking = case model.thinking {
    Some(text) -> list.append(committed, [reasoning_block(text, True)])
    None -> committed
  }
  // The live bubble stays plain pre-wrap text until the turn commits,
  // hidden while its text would render to nothing — the same rule the
  // commit path applies (see the `Token` arm, which computes
  // `bubble_hidden`), so nothing appears live that a commit would drop.
  // No timestamp: the bubble is not committed yet, and the commit rules
  // it mirrors commit nothing server-side — the stamp lands at TurnDone.
  let with_bubble = case model.bubble {
    Some(text) ->
      case model.bubble_hidden {
        True -> with_thinking
        False -> list.append(with_thinking, [turn("assistant", text, None)])
      }
    None -> with_thinking
  }
  let lines = case model.pending {
    [] -> with_bubble
    pending -> list.append(with_bubble, list.map(pending, pending_card))
  }
  case lines {
    // ui-polish F5: an empty transcript used to render a blank void above
    // the composer. Give the fresh state an intentional muted hint — a
    // Lustre text node, like every word this UI renders. With no thread
    // selected (compose-new mode) the composer carries the bot picker;
    // the hint points there — or at Settings when no bots exist yet.
    [] -> [
      html.div([attr.class("note empty-state")], [
        html.text(case model.selected {
          Some(_) ->
            "Send a message to start — tool calls and reasoning will render here"
          None ->
            case model.bot_list {
              [] ->
                "No bots yet — open Settings to add a bot, then send a"
                <> " message to start a thread."
              _ ->
                "Pick a bot above the composer, type a message, and send —"
                <> " that starts the thread."
            }
        }),
      ]),
    ]
    _ -> lines
  }
}

fn turn(kind: String, text: String, at: Option(Int)) -> Element(Msg) {
  html.div([attr.class("turn " <> kind)], [
    html.span([], [html.text(text)]),
    time_stamp(at),
  ])
}

/// A committed HUMAN user line — plain verbatim text in the user's own
/// bubble, markdown never applied (user input is rendered as-is, exactly
/// what the hostile-text rules have always pinned for this lane).
fn user_turn(text: String, at: Option(Int)) -> Element(Msg) {
  html.div([attr.class("turn user")], [
    html.span([], [html.text(text)]),
    time_stamp(at),
  ])
}

/// A roster message (environments plan Phase 1): a user-role row whose
/// display-only author sidecar is exactly `system` renders as a muted
/// status line, not a chat bubble — same inert text nodes, smaller type,
/// no pill. The reserved author string is exactly why a bot cannot be
/// named `system`.
fn system_turn(text: String, at: Option(Int)) -> Element(Msg) {
  html.div([attr.class("turn status")], [
    html.span([], [html.text(text)]),
    time_stamp(at),
  ])
}

/// A scheduled-run user prompt (`docs/plans/scheduled-tasks.md`, §1.5): renders
/// with a quiet `Scheduled` badge rather than a collapsed bot-DM turn so users
/// can distinguish automated prompts from manual human messages on persistent
/// threads. Strictly hostile-text safe (plain Lustre text node).
fn scheduled_turn(text: String, at: Option(Int)) -> Element(Msg) {
  html.div([attr.class("turn user scheduled")], [
    html.span([attr.class("badge schedule-badge")], [html.text("Scheduled")]),
    html.span([], [html.text(" " <> text)]),
    time_stamp(at),
  ])
}

/// A bot-delivered user line (bots P3b author, issue #122 display): it
/// used to render as the user's own bubble — confusing (a bot's words
/// reading as yours) and it stranded the sender's markdown as raw text.
/// It now folds up like a thinking chip: the collapsed summary names the
/// sender (frozen display name, inert text node — a bot-supplied name is
/// user content under the hostile-text rules, never markup) beside the
/// message's age, and the expanded body renders the full text through
/// the same security-safe markdown renderer as assistant turns
/// (`nexus/ui/markdown`: raw HTML stays inert text, hrefs scheme-filtered,
/// images become links). Rides the UserEcho, so live, mid-turn join, and
/// post-reload replay all render it identically (one shape per path). It
/// stands OUTSIDE the chip-row runs (`is_chip`) on purpose: it is a
/// message in the conversation, not the surrounding turn's internals.
fn bot_turn(
  md_cache: dict.Dict(String, List(Element(Msg))),
  text: String,
  author: String,
  at: Option(Int),
) -> Element(Msg) {
  let elements = case dict.get(md_cache, text) {
    Ok(elements) -> elements
    Error(_) -> markdown.render(text)
  }
  html.details([attr.class("turn bot")], [
    html.summary(
      [attr.class("bot-label"), attr.title("delivered by " <> author)],
      [html.text(author), time_stamp(at)],
    ),
    html.div([attr.class("bot-body md")], elements),
  ])
}

/// Committed assistant turns render markdown (see `nexus/ui/markdown`
/// for the hostile-text contract: raw HTML stays inert text, hrefs are
/// scheme-filtered, images become links). The `md` class switches the
/// turn from pre-wrap text flow to block flow — the live streaming
/// bubble above keeps plain `turn("assistant", …)` rendering until the
/// turn commits, so a half-streamed construct never looks committed.
fn assistant_turn(
  md_cache: dict.Dict(String, List(Element(Msg))),
  text: String,
  at: Option(Int),
) -> Element(Msg) {
  // No wrapper span: the markdown blocks are direct children of the
  // bubble, so valid HTML nesting returns and the `.turn.md >
  // :first-child`/`:last-child` margin rules reach the first and last
  // block. Cache miss renders on the fly — the miss path only exists
  // for direct view renders; both commit paths populate the cache — and
  // both reject render-empty text, so an empty element list here would
  // render an empty tinted pill; guard it anyway (defense in depth).
  // The timestamp rides AFTER the markdown blocks (it is not part of the
  // cached render — the cache is keyed by text alone) and becomes the
  // last child, where the existing `:last-child` margin reset covers it.
  let elements = case dict.get(md_cache, text) {
    Ok(elements) -> elements
    Error(_) -> markdown.render(text)
  }
  case elements {
    [] -> element.none()
    _ ->
      html.div(
        [attr.class("turn assistant md")],
        list.append(elements, [time_stamp(at)]),
      )
  }
}

/// The per-message timestamp: a `<time data-epoch>` with the compact
/// relative age ("3m ago", "just now") as its text, the RFC3339 UTC
/// instant as both `datetime` and `title` (the browser renders `title`
/// as the hover tooltip — the absolute half of the display, server-side
/// and no-JS). `data-epoch` lets the page shell's `timestamps_js` re-age
/// the labels as time passes and localize `title` to the viewer's
/// timezone; unstamped messages render no element at all.
fn time_stamp(at: Option(Int)) -> Element(Msg) {
  case at {
    None -> element.none()
    Some(at) -> {
      let instant = timing.wall_to_rfc3339(at)
      html.time(
        [
          attr.class("ts"),
          attr.datetime(instant),
          attr.title(instant),
          attr.attribute("data-epoch", int.to_string(at)),
        ],
        [html.text(age_label(timing.wall_now_s(), at))],
      )
    }
  }
}

/// The bubble's relative-age label: the sidebar's compact `rel_time`
/// ("3m", "2h", "5d") with an " ago" suffix, except "just now" which
/// reads as itself. Pure; same deterministic UTC arithmetic as rel_time.
pub fn age_label(now_epoch: Int, at: Int) -> String {
  case rel_time(now_epoch, at) {
    "just now" -> "just now"
    compact -> compact <> " ago"
  }
}

fn render_line(
  md_cache: dict.Dict(String, List(Element(Msg))),
  retry_disabled: Bool,
  line: Line,
) -> Element(Msg) {
  case line {
    UserLine(text, None, at) -> user_turn(text, at)
    // The roster row's reserved author: a status line, not a bubble and
    // not a bot chip (environments plan Phase 1).
    UserLine(text, Some("system"), at) -> system_turn(text, at)
    UserLine(text, Some("schedule"), at) -> scheduled_turn(text, at)
    UserLine(text, Some(author), at) -> bot_turn(md_cache, text, author, at)
    AssistantLine(text, at) -> assistant_turn(md_cache, text, at)
    ReasoningLine(text) -> reasoning_block(text, False)
    ToolLine(..) -> tool_card(line)
    CompactionLine(checkpoint) -> compaction_divider(checkpoint)
    NoteLine(True, text) -> error_alert_view(text, None, [], retry_disabled)
    NoteLine(False, text) -> html.div([attr.class("note")], [html.text(text)])
    AlertLine(text, detail, actions) ->
      error_alert_view(text, detail, actions, retry_disabled)
  }
}

/// Bordered actionable error alert (`role="alert"`, Wave 6 F12): renders a
/// leading crimson glyph, inert text message, optional rollback/draft detail,
/// and recovery buttons (Retry, Open Settings). Hostile-text safe: every
/// string is a Lustre text node.
fn error_alert_view(
  text: String,
  detail: Option(String),
  actions: List(AlertAction),
  retry_disabled: Bool,
) -> Element(Msg) {
  html.div([attr.class("note err"), attr.role("alert")], [
    html.div([attr.class("note-err-head")], [
      html.span([attr.class("note-err-glyph"), attr.aria("hidden", "true")], [
        html.text("✕"),
      ]),
      html.span([attr.class("note-err-msg")], [html.text(text)]),
    ]),
    case detail {
      Some(note) -> html.div([attr.class("note-err-detail")], [html.text(note)])
      None -> element.none()
    },
    case actions {
      [] -> element.none()
      items ->
        html.div(
          [attr.class("note-actions")],
          list.map(items, alert_action_button(_, retry_disabled)),
        )
    },
  ])
}

fn alert_action_button(
  action: AlertAction,
  retry_disabled: Bool,
) -> Element(Msg) {
  case action {
    AlertOpenSettings(tab) ->
      html.button(
        [
          attr.type_("button"),
          attr.class("note-action open-settings-btn"),
          event.on_click(OpenSettings(tab)),
        ],
        [html.text("Open Settings")],
      )
    AlertRetrySend(prompt) ->
      html.button(
        [
          attr.type_("button"),
          attr.class("note-action retry-btn"),
          // The ONLY retry guard: resending a prompt must wait for the turn
          // state the shared signal tracks. The load retries below stay
          // enabled while a turn is busy or the thread archived — provider/
          // bot/thread reloads are independent of turn state, and
          // `replace_alert` already keeps repeated failures to one card
          // (cubic PR review).
          attr.disabled(retry_disabled),
          event.on_click(SendRequested(prompt)),
        ],
        [html.text("Retry")],
      )
    AlertRetryProviders ->
      html.button(
        [
          attr.type_("button"),
          attr.class("note-action retry-btn"),
          event.on_click(RetryLoadProviders),
        ],
        [html.text("Retry")],
      )
    AlertRetryBots ->
      html.button(
        [
          attr.type_("button"),
          attr.class("note-action retry-btn"),
          event.on_click(RetryLoadBots),
        ],
        [html.text("Retry")],
      )
    AlertRetryThreads ->
      html.button(
        [
          attr.type_("button"),
          attr.class("note-action retry-btn"),
          event.on_click(RetryLoadThreads),
        ],
        [html.text("Retry")],
      )
  }
}

/// Runs of consecutive collapsible lines — committed reasoning and tool
/// cards — render inside one `.chip-row` wrapper, so their collapsed
/// chips flow together like inline spans on a shared row instead of each
/// stacking a full-width block (a tool-heavy turn used to cost a whole
/// row plus the conversation gap per chip). Runs of two or more chips
/// further wrap in a collapsible `<details class="chip-group">` that
/// stays open while the trailing round is running (`active_tail == True`)
/// and collapses into a single expandable summary chip as soon as the
/// assistant response starts rendering or another line follows. Any other
/// line ends the run; an expanded reasoning chip takes its full row back
/// via CSS off the native `[open]` attribute, no script involved.
/// Tail-recursive on purpose: thread history is unbounded and the
/// per-connection UI process must not grow a stack frame per transcript
/// group.
fn group_chips(
  md_cache: dict.Dict(String, List(Element(Msg))),
  retry_disabled: Bool,
  active_tail: Bool,
  lines: List(Line),
) -> List(Element(Msg)) {
  group_chips_loop(md_cache, retry_disabled, active_tail, lines, [])
}

fn group_chips_loop(
  md_cache: dict.Dict(String, List(Element(Msg))),
  retry_disabled: Bool,
  active_tail: Bool,
  lines: List(Line),
  acc: List(Element(Msg)),
) -> List(Element(Msg)) {
  case lines {
    [] -> list.reverse(acc)
    [line, ..rest] ->
      case is_chip(line) {
        False ->
          group_chips_loop(md_cache, retry_disabled, active_tail, rest, [
            render_line(md_cache, retry_disabled, line),
            ..acc
          ])
        True -> {
          let #(run, rest) = take_chips([line], rest)
          let active = active_tail && rest == []
          group_chips_loop(md_cache, retry_disabled, active_tail, rest, [
            chip_group(md_cache, retry_disabled, list.reverse(run), active),
            ..acc
          ])
        }
      }
  }
}

/// Extend a chip run with every following chip line. The run accumulates
/// reversed; the caller reverses it before rendering.
fn take_chips(run: List(Line), rest: List(Line)) -> #(List(Line), List(Line)) {
  case rest {
    [line, ..more] ->
      case is_chip(line) {
        True -> take_chips([line, ..run], more)
        False -> #(run, rest)
      }
    [] -> #(run, rest)
  }
}

fn is_chip(line: Line) -> Bool {
  case line {
    ReasoningLine(_) | ToolLine(..) -> True
    UserLine(_, _, _)
    | AssistantLine(_, _)
    | CompactionLine(_)
    | NoteLine(_, _)
    | AlertLine(_, _, _) -> False
  }
}

/// Summary line for a compaction divider: e.g.
/// `"Context compacted (manual) · 98k → 11k tokens"`. Pure.
pub fn compaction_summary_label(cp: transcript.Compaction) -> String {
  let trigger = transcript.trigger_to_string(cp.trigger)
  let delta = case cp.before_tokens, cp.after_tokens {
    Some(before), Some(after) ->
      " · "
      <> format_tokens_compact(before)
      <> " → "
      <> format_tokens_compact(after)
      <> " tokens"
    _, Some(after) -> " · " <> format_tokens_compact(after) <> " tokens"
    _, _ -> ""
  }
  "Context compacted (" <> trigger <> ")" <> delta
}

/// Render a compaction checkpoint inline at its chronological `cutoff_index`
/// using Pico-native `<details>` / `<summary>` with inert Lustre text nodes
/// (hostile-text-safe: both `summary` and optional `focus` stay escaped text).
fn compaction_divider(cp: transcript.Compaction) -> Element(Msg) {
  html.details(
    [
      attr.class("turn compaction"),
      attr.attribute("data-cutoff-index", int.to_string(cp.cutoff_index)),
      attr.attribute("data-trigger", transcript.trigger_to_string(cp.trigger)),
    ],
    [
      html.summary([attr.class("compaction-label")], [
        html.text(compaction_summary_label(cp)),
        time_stamp(Some(cp.created_at)),
      ]),
      html.div([attr.class("compaction-body")], [
        case cp.focus {
          Some(note) if note != "" ->
            html.p([attr.class("compaction-focus")], [
              html.text("Focus: " <> note),
            ])
          _ -> element.none()
        },
        html.div([attr.class("compaction-summary")], [
          html.text(cp.summary),
        ]),
      ]),
    ],
  )
}

/// Wrap a run of consecutive chips. A single chip stays a bare
/// `.chip-row` (wrapping one chip in another expandable chip adds a tap
/// for zero vertical space saved). Two or more chips wrap in a native
/// `<details class="chip-group">`: open while the round is actively
/// running (`active == True`), and collapsed into a single expandable
/// summary chip as soon as the response starts rendering or the round is
/// no longer trailing.
fn chip_group(
  md_cache: dict.Dict(String, List(Element(Msg))),
  retry_disabled: Bool,
  lines: List(Line),
  active: Bool,
) -> Element(Msg) {
  let row = chip_row(md_cache, retry_disabled, lines)
  case lines {
    [_] -> row
    _ -> {
      let #(label, has_running, has_failed) = chip_group_meta(lines)
      let class =
        "chip-group"
        <> case has_failed {
          True -> " has-failed"
          False -> ""
        }
        <> case has_running {
          True -> " has-running"
          False -> ""
        }
      html.details([attr.class(class), attr.open(active)], [
        html.summary([attr.class("chip-group-label")], [html.text(label)]),
        row,
      ])
    }
  }
}

/// Summary label for a multi-chip round, e.g. `"1 thinking · 3 tools"`
/// or `"2 tools · 1 failed"`. Pure and hostile-text safe (counts and
/// static words only).
pub fn chip_group_summary(lines: List(Line)) -> String {
  let #(label, _, _) = chip_group_meta(lines)
  label
}

fn chip_group_meta(lines: List(Line)) -> #(String, Bool, Bool) {
  let #(thinking, tools, running, failed) =
    list.fold(lines, #(0, 0, 0, 0), fn(acc, line) {
      let #(th, tl, rn, fl) = acc
      case line {
        ReasoningLine(_) -> #(th + 1, tl, rn, fl)
        ToolLine(_, _, _, ToolRunning, _) -> #(th, tl + 1, rn + 1, fl)
        ToolLine(_, _, _, ToolDone(True), _) -> #(th, tl + 1, rn, fl)
        ToolLine(_, _, _, ToolDone(False), _) -> #(th, tl + 1, rn, fl + 1)
        _ -> acc
      }
    })
  let parts =
    []
    |> fn(ps) {
      case failed {
        0 -> ps
        n -> [int.to_string(n) <> " failed", ..ps]
      }
    }
    |> fn(ps) {
      case tools {
        0 -> ps
        1 -> ["1 tool", ..ps]
        n -> [int.to_string(n) <> " tools", ..ps]
      }
    }
    |> fn(ps) {
      case thinking {
        0 -> ps
        n -> [int.to_string(n) <> " thinking", ..ps]
      }
    }
  #(string.join(parts, " · "), running > 0, failed > 0)
}

fn chip_row(
  md_cache: dict.Dict(String, List(Element(Msg))),
  retry_disabled: Bool,
  lines: List(Line),
) -> Element(Msg) {
  html.div(
    [attr.class("chip-row")],
    list.map(lines, render_line(md_cache, retry_disabled, _)),
  )
}

/// The model's reasoning (chain of thought) as an inert collapsible
/// block: one label, "thinking", in both states — the ellipsis rides only
/// the live block as its streaming cue. A native `<details>` — no script,
/// and the body is a Lustre text node, so hostile reasoning text is
/// escaped like every other model output.
fn reasoning_block(text: String, live: Bool) -> Element(Msg) {
  html.details(
    [
      attr.class(
        "turn reasoning"
        <> case live {
          True -> " live"
          False -> ""
        },
      ),
      attr.open(live),
    ],
    [
      html.summary([attr.class("reasoning-label")], [
        html.text(case live {
          True -> "thinking…"
          False -> "thinking"
        }),
      ]),
      html.div([attr.class("reasoning-body")], [html.text(text)]),
    ],
  )
}

/// One assistant tool call as a compact clickable chip: visible status
/// glyph (`⋯` running, `✓` completed, `✕` failed + subtle `failed` text on
/// failure), the tool name, border tint, and `aria-label` so status never
/// relies on color alone (Wave 4 F2). Clicking anywhere on the chip opens
/// the full-call popup (`tool_pop`). A real button, so keyboard activation
/// works too. Every label is a Lustre text node, so hostile tool output is
/// inert by construction.
fn tool_card(line: Line) -> Element(Msg) {
  let assert ToolLine(id, name, _arguments, status, _result) = line
  let #(status_label, state_class, glyph, err_tag) = case status {
    ToolRunning -> #("running", "running", "⋯", element.none())
    ToolDone(True) -> #("completed", "done", "✓", element.none())
    ToolDone(False) -> #(
      "failed",
      "failed",
      "✕",
      html.span([attr.class("tool-err"), attr.aria("hidden", "true")], [
        html.text("failed"),
      ]),
    )
  }
  html.button(
    [
      attr.type_("button"),
      attr.class("turn tool " <> state_class),
      attr.data("call-id", id),
      attr.data("tool", name),
      attr.attribute("aria-label", name <> " (" <> status_label <> ")"),
      attr.title("View full call"),
      event.on_click(ToolViewOpened(CallPop(id))),
    ],
    [
      html.span([attr.class("tool-glyph"), attr.aria("hidden", "true")], [
        html.text(glyph),
      ]),
      html.strong([attr.class("tool-name")], [html.text(name)]),
      err_tag,
    ],
  )
}

/// A tool call still streaming its arguments: the same compact clickable
/// chip as a committed card (with its `⋯` running glyph; the popup resolves
/// it against `pending`, so an open popup live-updates as fragments arrive),
/// keyed by chunk index until the backend assigns a stable call id.
fn pending_card(call: PendingCall) -> Element(Msg) {
  let name = option.unwrap(call.name, "…")
  let aria_name = case call.name {
    Some(name) -> name
    None -> "tool call"
  }
  html.button(
    [
      attr.type_("button"),
      attr.class("turn tool running pending"),
      attr.data("call-index", int.to_string(call.index)),
      attr.attribute("aria-label", aria_name <> " (running)"),
      attr.title("View full call"),
      event.on_click(ToolViewOpened(PendingPop(call.index))),
    ],
    [
      html.span([attr.class("tool-glyph"), attr.aria("hidden", "true")], [
        html.text("⋯"),
      ]),
      html.strong([attr.class("tool-name")], [html.text(name)]),
    ],
  )
}

/// The full-call popup: a native `<dialog open>` — Pico styles the open
/// dialog as the centered overlay (backdrop included, no script) and its
/// `article` child as the card. The call is re-resolved from the log /
/// pending lists on EVERY render: an open popup live-updates as arguments
/// stream and the result lands, and a popup whose call no longer resolves
/// (rolled-back turn, thread switch) renders nothing instead of going
/// stale. The full argument and result strings are Lustre text nodes
/// inside `<pre>` — inert, like everything else this UI renders; the
/// popup just doesn't truncate. Codemode calls carry their script as the
/// JSON string value of a `code` field (`codemode.gleam`'s own schema);
/// that string is decoded and shown under a "Script" label — the raw
/// JSON escapes every newline into one unreadable line.
fn tool_pop(model: Model) -> Element(Msg) {
  case pop_content(model) {
    None -> element.none()
    Some(content) -> {
      let PopContent(name, id, status_label, state_class, section, body, result) =
        content
      html.dialog(
        [
          attr.open(True),
          attr.aria("modal", "true"),
          attr.aria("labelledby", "tool-pop-title"),
        ],
        [
          // Click-outside dismissal without stopPropagation (a server
          // component cannot stop an event's bubble): an invisible layer
          // under the card covers the whole overlay and carries the close
          // handler. Clicks on the card land on the article, which paints
          // above the layer; clicks on the dimmed backdrop land on the
          // layer and close the popup.
          html.div(
            [
              attr.class("tool-pop-hit"),
              attr.aria("hidden", "true"),
              event.on_click(ToolViewClosed),
            ],
            [],
          ),
          html.article([attr.class("tool-pop " <> state_class)], [
            html.header([], [
              html.h2([attr.id("tool-pop-title")], [html.text(name)]),
              html.button(
                [
                  attr.type_("button"),
                  attr.class("close"),
                  attr.aria("label", "Close"),
                  attr.title("Close"),
                  event.on_click(ToolViewClosed),
                ],
                // A text glyph, not Pico's background-icon close: the
                // shell's #app button reset out-ranks Pico's .close rule
                // and strips the icon (an empty-looking box). The shell
                // reads as words, so the text glyph is also consistent.
                [html.text("×")],
              ),
            ]),
            html.div([attr.class("tool-meta")], [
              html.span([attr.class("call-id")], [html.text(id)]),
              html.span([attr.class("tool-status")], [html.text(status_label)]),
            ]),
            html.div([attr.class("tool-pop-sec")], [
              html.div([attr.class("tool-pop-sec-head")], [
                html.h3([], [html.text(section)]),
                html.button(
                  [
                    attr.type_("button"),
                    attr.class("code-copy"),
                    attr.attribute("data-tool-copy", "true"),
                    attr.aria("label", "Copy " <> string.lowercase(section)),
                  ],
                  [html.text("Copy")],
                ),
              ]),
              html.pre([], [html.text(body)]),
            ]),
            case result {
              Some(text) ->
                html.div([attr.class("tool-pop-sec")], [
                  html.div([attr.class("tool-pop-sec-head")], [
                    html.h3([], [html.text("Result")]),
                    html.button(
                      [
                        attr.type_("button"),
                        attr.class("code-copy"),
                        attr.attribute("data-tool-copy", "true"),
                        attr.aria("label", "Copy result"),
                      ],
                      [html.text("Copy")],
                    ),
                  ]),
                  html.pre([], [html.text(text)]),
                ])
              None -> element.none()
            },
          ]),
        ],
      )
    }
  }
}

/// The popup's resolved content: tool name, call id, status label and
/// state class, the argument section's label ("Script" when the codemode
/// `code` field decoded, "Arguments" otherwise), the full argument body,
/// and the result once available (None while the call is running).
type PopContent {
  PopContent(
    name: String,
    id: String,
    status_label: String,
    state_class: String,
    section: String,
    body: String,
    result: Option(String),
  )
}

fn pop_content(model: Model) -> Option(PopContent) {
  case model.pop {
    None -> None
    Some(CallPop(id)) ->
      case
        list.find(model.log, fn(line) {
          case line {
            ToolLine(line_id, _, _, _, _) -> line_id == id
            _ -> False
          }
        })
      {
        Error(_) -> None
        Ok(ToolLine(id, name, arguments, status, result)) -> {
          let #(status_label, state_class) = case status {
            ToolRunning -> #("running", "running")
            ToolDone(True) -> #("completed", "done")
            ToolDone(False) -> #("failed", "failed")
          }
          let #(section, body) = script_or_arguments(arguments)
          Some(PopContent(
            name: name,
            id: id,
            status_label: status_label,
            state_class: state_class,
            section: section,
            body: body,
            result: result,
          ))
        }
        Ok(_) -> None
      }
    Some(PendingPop(index)) ->
      case list.find(model.pending, fn(call) { call.index == index }) {
        Error(_) -> None
        Ok(call) -> {
          let #(section, body) = script_or_arguments(call.args)
          Some(PopContent(
            name: option.unwrap(call.name, "…"),
            id: option.unwrap(call.id, "…"),
            status_label: "running",
            state_class: "running",
            section: section,
            body: body,
            result: None,
          ))
        }
      }
  }
}

/// Codemode calls (the tool registered in `nexus/tools/codemode`, schema
/// `{"code": string}`) carry their script as a JSON string value — every
/// newline escaped, so the raw arguments render as one unreadable line.
/// Only an object whose SINGLE key is a string `code` decodes as a
/// script; anything else — extra keys (whose values would otherwise be
/// silently hidden), a non-string `code`, malformed JSON — renders the
/// raw argument text under "Arguments", hiding nothing.
fn script_or_arguments(arguments: String) -> #(String, String) {
  case json.parse(arguments, decode.dict(decode.string, decode.dynamic)) {
    Ok(fields) ->
      case dict.size(fields) == 1, dict.get(fields, "code") {
        True, Ok(code) ->
          case decode.run(code, decode.string) {
            Ok(script) -> #("Script", script)
            Error(_) -> #("Arguments", arguments)
          }
        _, _ -> #("Arguments", arguments)
      }
    Error(_) -> #("Arguments", arguments)
  }
}

// ---------------------------------------------------------------------------
// Event decoders
// ---------------------------------------------------------------------------

fn enter_key() -> attr.Attribute(Msg) {
  let decoder = {
    use key <- decode.field("key", decode.string)
    // The value at keydown time: the browser has not inserted the newline
    // yet, so this is the draft exactly as the user last saw it.
    use value <- decode.subfield(["target", "value"], decode.string)
    use shift <- decode.optional_field("shiftKey", False, decode.bool)
    use composing <- decode.optional_field("isComposing", False, decode.bool)
    case key, shift, composing {
      // Plain Enter sends; Shift+Enter falls through so the browser's
      // newline default stands (the textarea keeps its multi-line text
      // until the next plain Enter submits it). `isComposing` guards IME
      // users whose Enter confirms a composition instead of sending.
      "Enter", False, False -> SendRequested(value)
      _, _, _ -> Ignored
    }
    |> decode.success
  }
  event.on("keydown", decoder)
  |> server_component.include(["key", "target.value", "shiftKey", "isComposing"])
}

fn submit_requested() -> attr.Attribute(Msg) {
  event.on_submit(fn(entries) {
    case list.find(entries, fn(entry) { entry.0 == "text" }) {
      Ok(#(_, value)) -> SendRequested(value)
      Error(_) -> Ignored
    }
  })
  |> server_component.include(["detail.formData"])
}

/// The composer's compose-new bot select: the change carries the picked
/// bot id. A pure model write — the draft in the uncontrolled textarea
/// is untouched (change your mind about the bot, keep your text).
fn create_bot_change() -> attr.Attribute(Msg) {
  let decoder =
    decode.at(["target", "value"], decode.string)
    |> decode.map(CreateBotChanged)
  event.on("change", decoder)
  |> server_component.include(["target.value"])
}

fn create_project_change() -> attr.Attribute(Msg) {
  let decoder =
    decode.at(["target", "value"], decode.string)
    |> decode.map(fn(val) {
      case string.trim(val) {
        "" -> CreateProjectChanged(None)
        slug -> CreateProjectChanged(Some(slug))
      }
    })
  event.on("change", decoder)
  |> server_component.include(["target.value"])
}

const project_filter_none_sentinel = "__none__"

fn project_filter_change() -> attr.Attribute(Msg) {
  let decoder =
    decode.at(["target", "value"], decode.string)
    |> decode.map(fn(val) {
      case string.trim(val) {
        "" -> ProjectFilterChanged(FilterAllProjects)
        raw if raw == project_filter_none_sentinel ->
          ProjectFilterChanged(FilterNoProject)
        slug -> ProjectFilterChanged(FilterProject(slug))
      }
    })
  event.on("change", decoder)
  |> server_component.include(["target.value"])
}

fn project_filter_row(model: Model) -> Element(Msg) {
  let has_any =
    model.project_list != []
    || list.any(model.threads, fn(s) { option.is_some(s.project_slug) })
  case has_any {
    False -> element.none()
    True ->
      html.div([attr.class("filter-row project-filter-row")], [
        html.select(
          [
            attr.id("project-filter"),
            attr.aria("label", "Filter threads by project"),
            project_filter_change(),
          ],
          [
            html.option(
              [
                attr.value(""),
                attr.selected(model.project_filter == FilterAllProjects),
              ],
              "All projects",
            ),
            html.option(
              [
                attr.value(project_filter_none_sentinel),
                attr.selected(model.project_filter == FilterNoProject),
              ],
              "No project",
            ),
            ..list.map(model.project_list, fn(p) {
              let label = case project.is_archived(p) {
                True -> p.name <> " (archived)"
                False -> p.name
              }
              html.option(
                [
                  attr.value(p.slug),
                  attr.selected(model.project_filter == FilterProject(p.slug)),
                ],
                label,
              )
            })
          ],
        ),
      ])
  }
}

pub fn matches_project_filter(
  summary: thread.ThreadSummary,
  filter: ProjectFilter,
) -> Bool {
  case filter {
    FilterAllProjects -> True
    FilterNoProject -> option.is_none(summary.project_slug)
    FilterProject(slug) -> summary.project_slug == Some(slug)
  }
}

/// Sidebar source filter (`docs/plans/scheduled-tasks.md`, Phase 3).
pub type SourceFilter {
  FilterAllSources
  FilterManualOnly
  FilterScheduledOnly
}

pub fn matches_source_filter(
  summary: thread.ThreadSummary,
  filter: SourceFilter,
) -> Bool {
  case filter {
    FilterAllSources -> True
    FilterManualOnly -> option.is_none(summary.schedule_id)
    FilterScheduledOnly -> option.is_some(summary.schedule_id)
  }
}

fn source_filter_change() -> attr.Attribute(Msg) {
  let decoder =
    decode.at(["target", "value"], decode.string)
    |> decode.map(fn(val) {
      case string.trim(val) {
        "manual" -> SourceFilterChanged(FilterManualOnly)
        "scheduled" -> SourceFilterChanged(FilterScheduledOnly)
        _ -> SourceFilterChanged(FilterAllSources)
      }
    })
  event.on("change", decoder)
  |> server_component.include(["target.value"])
}

fn source_filter_row(model: Model) -> Element(Msg) {
  let has_scheduled =
    list.any(model.threads, fn(s) { option.is_some(s.schedule_id) })
    || model.source_filter != FilterAllSources
  case has_scheduled {
    False -> element.none()
    True ->
      html.div([attr.class("filter-row source-filter-row")], [
        html.select(
          [
            attr.id("source-filter"),
            attr.aria("label", "Filter threads by source"),
            source_filter_change(),
          ],
          [
            html.option(
              [
                attr.value("all"),
                attr.selected(model.source_filter == FilterAllSources),
              ],
              "All threads",
            ),
            html.option(
              [
                attr.value("manual"),
                attr.selected(model.source_filter == FilterManualOnly),
              ],
              "Manual only",
            ),
            html.option(
              [
                attr.value("scheduled"),
                attr.selected(model.source_filter == FilterScheduledOnly),
              ],
              "Scheduled only",
            ),
          ],
        ),
      ])
  }
}

fn project_display(model: Model, slug: String) -> String {
  case list.find(model.project_list, fn(p) { p.slug == slug }) {
    Ok(p) -> p.name
    Error(_) -> slug
  }
}

fn is_active_project(projects: List(Project), slug: String) -> Bool {
  case list.find(projects, fn(p) { p.slug == slug }) {
    Ok(p) -> !project.is_archived(p)
    Error(_) -> False
  }
}

fn default_create_project(
  filter: ProjectFilter,
  projects: List(Project),
) -> Option(String) {
  case filter {
    FilterProject(slug) ->
      case is_active_project(projects, slug) {
        True -> Some(slug)
        False -> None
      }
    FilterAllProjects | FilterNoProject -> None
  }
}

fn selected_project_slug(model: Model) -> Option(String) {
  case model.selected, model.channel_ctx {
    None, _ -> None
    Some(_), Some(ctx) ->
      case list.find(model.threads, fn(s) { s.id == ctx.parent_id }) {
        Ok(parent) -> parent.project_slug
        Error(_) -> None
      }
    Some(id), None ->
      case list.find(model.threads, fn(s) { s.id == id }) {
        Ok(summary) -> summary.project_slug
        Error(_) -> None
      }
  }
}

fn selected_project_read_only(model: Model) -> Bool {
  case model.selected, model.channel_ctx {
    None, _ -> False
    Some(_), Some(ctx) ->
      case list.find(model.threads, fn(s) { s.id == ctx.parent_id }) {
        Ok(parent) -> parent.read_only
        Error(_) -> False
      }
    Some(id), None ->
      case list.find(model.threads, fn(s) { s.id == id }) {
        Ok(summary) -> summary.read_only
        Error(_) -> False
      }
  }
}

/// The display name for a summary's creating bot, resolved from the
/// bot list; `None` when the thread has no bot or the bot was deleted
/// since (provenance only — the thread is self-contained, so the
/// fallback is to show nothing, and rehydration NULLs the pointer).
fn bot_display(model: Model, bot_id: Option(String)) -> Option(String) {
  case bot_id {
    None -> None
    Some(id) ->
      case list.find(model.bot_list, fn(bot) { bot.id == id }) {
        Ok(bot) -> Some(bot.name)
        Error(_) -> None
      }
  }
}

/// The tag-filter input is uncontrolled: every keystroke carries its own
/// `target.value` — no state echo can clobber the field.
fn filter_changed() -> attr.Attribute(Msg) {
  let decoder =
    decode.at(["target", "value"], decode.string)
    |> decode.map(TagFilterChanged)
  event.on("input", decoder)
  |> server_component.include(["target.value"])
}

/// The rename editor submits with the draft riding the form data (the
/// same pattern the composer uses for its textarea).
fn rename_submitted(id: String) -> attr.Attribute(Msg) {
  event.on_submit(fn(entries) {
    case list.find(entries, fn(entry) { entry.0 == "title" }) {
      Ok(#(_, value)) -> RenameRequested(id, value)
      Error(_) -> Ignored
    }
  })
  |> server_component.include(["detail.formData"])
}

fn tags_submitted(id: String) -> attr.Attribute(Msg) {
  event.on_submit(fn(entries) {
    case list.find(entries, fn(entry) { entry.0 == "tags" }) {
      Ok(#(_, value)) -> TagsEdited(id, value)
      Error(_) -> Ignored
    }
  })
  |> server_component.include(["detail.formData"])
}

fn bool_aria(value: Bool) -> String {
  case value {
    True -> "true"
    False -> "false"
  }
}
