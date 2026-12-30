//// The M1 thread actor: one process owns the single thread's transcript,
//// fan-out to SSE subscribers, and the per-turn worker lifecycle.
////
//// Concurrency model (PRD: "one actor per thread"):
////
//// - The actor never blocks on the network. Each turn spawns an **unlinked,
////   monitored** worker process that runs the seam (`stream_with_cancel`)
////   and reports deltas back as messages; a crashed worker or SSE handler
////   (verdict finding 9) therefore cannot take the thread actor down.
//// - One turn at a time (M1). A `Send` while a turn is streaming is
////   rejected as `Busy`.
//// - `Stop` cancels the in-flight turn through the seam's cancel subject;
////   partial text received so far is committed as the assistant turn.
////
//// Utility side-call (utility-titles plan §4.2): after the first committed
//// exchange, a debounced, once-per-thread title branch runs in its own
//// unlinked worker beside the turn machinery. It is invisible to callers —
//// a `Send` cancels it instead of reporting `Busy` — and structurally
//// isolated: the branch never enters the thread's transcript, like the
//// reasoning sidecar.
////
//// KV-cache contract: the transcript is only ever appended to
//// (`append_user` / `append_assistant`), and every request is rebuilt from
//// the immutable message list through `nexus/thread/transcript.to_request` — the
//// single encode path guarded by the golden test. A failed turn commits
//// nothing, so retrying sends a byte-identical prefix.
////
//// M2 adds per-thread model pinning (`ThreadSpec`), turn metrics kept
//// outside the transcript, and the `Describe` request the registry uses to
//// build sidebar summaries.

import gleam/dict
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import glopenai/chat
import glopenai/shared.{type CompletionUsage}
import nexus/config.{type Config}
import nexus/llm/openai
import nexus/skill
import nexus/support/log
import nexus/support/timing
import nexus/thread/compaction
import nexus/thread/delivery
import nexus/thread/loop
import nexus/thread/transcript.{type Transcript}
import nexus/thread/utility
import nexus/tools
import nexus/tools/tool_provider
import nexus/workspace.{type Environment}

/// One attached remote environment's EXECUTION plane (environments plan
/// Phase 2b-2): the node adapter's provider-protocol subject and the
/// adapter process's pid, registered in the thread actor's execution
/// map at attach. The subject speaks `tool_provider.Msg` — the
/// plugin-api seam (the adapter executor's monitor/deadline/cancel
/// machinery answers calls against exactly this pair via
/// `tool_provider.run_remote`) — and the pid is what the actor monitors
/// so a dying node detaches. A plain VALUE handed out by the `RouteEnv`
/// ask: the per-turn worker dispatches against it directly, so a
/// slow remote call never blocks this actor.
pub type EnvExec {
  EnvExec(sub: Subject(tool_provider.Msg), pid: Pid)
}

/// One fan-out delivery: the emitting thread's id and the receiving
/// subscriber's current visit generation, stamped beside the payload
/// (`EventKind`). Both are filter keys, not bookkeeping: a subscriber
/// shares ONE event subject across every thread it visits
/// (`nexus/ui.events_effect`), and `Leave` cannot stop broadcasts that
/// are already in the subscriber's mailbox when it lands — cross-actor
/// message ordering gives no guarantee. Carrying both lets the UI drop
/// anything not from the thread it is viewing NOW: the id covers
/// deliveries from other threads, the visit generation covers stale
/// deliveries from an EARLIER visit to the same thread (a rapid
/// A→B→A switch would otherwise re-apply queued first-visit events on
/// top of the second visit's replay — the cross-thread
/// stream-contamination bug and its same-thread cousin).
pub type ThreadEvent {
  ThreadEvent(thread_id: String, visit: Int, kind: EventKind)
}

/// The fan-out payload. Always delivered inside a `ThreadEvent` envelope
/// stamped with the emitting thread's id.
pub type EventKind {
  /// Sent once to a fresh subscriber after `Join` (before any replay).
  Hello(
    model: String,
    messages: Int,
    metrics: List(MetricSample),
    usage: ContextUsage,
  )
  /// A user turn, echoed so every tab sees it. Also used for history replay.
  /// `at` is the message's display stamp — wall-clock epoch seconds from
  /// the transcript's timestamp sidecar (None for unstamped history) —
  /// so every tab and a post-reload replay render the same age. `author`
  /// is the message's display provenance from the origin sidecar (bots
  /// P3b): the bot that delivered it, `None` for a human send — so every
  /// path that renders a user line (live echo, mid-turn join, hydration
  /// replay) carries the same author and a reload never drops a badge.
  UserEcho(text: String, at: Option(Int), author: Option(String))
  /// A complete assistant turn, used for history replay on (re)connect.
  /// `at` mirrors UserEcho's display stamp.
  AssistantFull(text: String, at: Option(Int))
  /// A committed assistant message's full reasoning — history replay,
  /// always sent just before that message's own events.
  ReasoningFull(text: String)
  /// A streamed fragment of the assistant turn in flight.
  Token(text: String)
  /// A streamed fragment of the model's reasoning (chain of thought),
  /// emitted before any content. Display-only — reasoning is never
  /// replayed into a request.
  Reasoning(text: String)
  /// The turn finished; stats for the metrics line. `at` is the committed
  /// turn's final assistant-text stamp (`transcript.last_text_stamp`) —
  /// the UI's live bubble commit carries it so live display and a
  /// post-reload replay render the same absolute timestamp for that
  /// message, sourced from ONE clock (the transcript sidecar), never the
  /// UI's own.
  TurnDone(stats: openai.StreamStats, at: Option(Int))
  /// The turn was stopped by the user; `chars` were committed. `at`
  /// mirrors TurnDone's committed stamp (the loop commits the partial
  /// text on stop).
  TurnStopped(chars: Int, at: Option(Int))
  /// The turn failed (non-200 / transport / decode); nothing was
  /// committed. When the failure is a tripped iteration guard the final
  /// partial text and completed rounds WERE committed — that arm carries
  /// the committed stamp (`at`) so the UI's surviving bubble renders the
  /// same timestamp a replay will; the pure-error arm passes None.
  TurnFailed(reason: String, at: Option(Int))
  /// M3: a fragment of a native tool call, still unassembled.
  ToolCallDelta(
    index: Int,
    id: Option(String),
    name: Option(String),
    fragment: String,
  )
  /// M3: a fully-assembled tool call about to be executed. Also used for
  /// history replay of assistant tool-call messages. `at` is the flushed
  /// round's committed stamp — the wall-clock epoch the round's assistant
  /// message was appended at — so the UI can timestamp the text it
  /// committed at first-fragment time with the thread's own clock
  /// (None when the replay carries no committed stamp).
  ToolCallAssembled(
    id: String,
    name: String,
    arguments: String,
    at: Option(Int),
  )
  /// M3: a tool finished. `content` is truncated/inert. Also used for
  /// replay of tool result messages.
  ToolResult(call_id: String, name: String, ok: Bool, content: String)
  /// M3: loop progress — `iteration` is 1-based; `phase` is "request",
  /// "tools", or "guard" (terminal rendering when the guard trips).
  LoopStatus(iteration: Int, max_iterations: Int, phase: String)
  /// The thread's organizational metadata changed server-side — P2: the
  /// model-generated title upgrade landed. Broadcast to subscribers ONLY
  /// when something applied, so every connected tab refreshes its sidebar
  /// (the registry mutations of the acting client refresh via their own
  /// reply path). Display metadata; never enters a request body.
  MetaUpdated(title: Option(String), tags: List(String))
  /// Latest active context usage snapshot (Phase 1 context monitoring):
  /// delivered to fresh subscribers via `Hello.usage` on `Join`, and
  /// broadcast after every turn (before the terminal event). Even when a
  /// request fails, the user message committed in `start_send_turn` remains
  /// in the transcript, so the broadcast reflects the updated estimate.
  /// Display/budget metadata only — never enters a request body.
  UsageUpdated(usage: ContextUsage)
  /// Compaction started on this thread (Phase 2 manual `/compact`).
  CompactionStarted(trigger: transcript.CompactionTrigger)
  /// A compaction checkpoint was installed (or replayed at `cutoff_index` on
  /// `Join`). `kept_user_messages` is the count of `UserMessage`s at indices
  /// `>= checkpoint.cutoff_index` when broadcast live (0 during `Join` replay)
  /// so live UI inserts the divider at the exact same chronological boundary
  /// as reload replay.
  Compacted(checkpoint: transcript.Compaction, kept_user_messages: Int)
  /// Compaction finished (succeeded, cancelled, or failed). Clears any
  /// foreground `"Compacting context…"` state; `error` is `Some` on cancel or
  /// failure.
  CompactionFinished(
    trigger: transcript.CompactionTrigger,
    error: Option(String),
  )
}

/// How `ContextUsage.tokens` was produced.
pub type TokenSource {
  /// Derived from server-reported `usage.prompt_tokens + completion_tokens`.
  Measured
  /// Estimated from serialized request bytes (calibrated if any measured
  /// sample was seen) or seeded from persisted `last_context_tokens`.
  Estimated
}

/// Per-thread context occupancy and budget snapshot tracked by the actor.
/// Display/budget state only — never encoded into requests.
pub type ContextUsage {
  ContextUsage(
    /// Current active context size in tokens (measured or estimated).
    tokens: Int,
    source: TokenSource,
    /// Configured budget frozen on the thread (`None` = unconfigured).
    context_window: Option(Int),
    /// Last turn's `prompt_tokens` from backend `usage` (for tooltip).
    last_prompt_tokens: Option(Int),
    /// Last turn's `cached_tokens` from backend `usage` (for cache-hit tooltip).
    last_cached_tokens: Option(Int),
    /// Calibrated bytes-per-token ratio (default 4.0, clamped to 2.0..6.0).
    bytes_per_token: Float,
  )
}

pub const default_bytes_per_token = 4.0

pub const min_bytes_per_token = 2.0

pub const max_bytes_per_token = 6.0

/// Clamp a measured bytes-per-token ratio into `[2.0, 6.0]`.
pub fn clamp_bytes_per_token(ratio: Float) -> Float {
  ratio
  |> float.max(min_bytes_per_token)
  |> float.min(max_bytes_per_token)
}

/// Estimate tokens from serialized request byte length using a clamped
/// bytes-per-token ratio (ceiling so non-empty requests never round to 0).
pub fn estimate_tokens_from_bytes(bytes: Int, bytes_per_token: Float) -> Int {
  case bytes <= 0 {
    True -> 0
    False ->
      int.to_float(bytes) /. clamp_bytes_per_token(bytes_per_token)
      |> float.ceiling
      |> float.truncate
  }
}

/// Seed `ContextUsage` at actor start (fresh create or hydration).
pub fn initial_usage(
  tr: Transcript,
  base_opts: transcript.Options,
  context_window: Option(Int),
  last_context_tokens: Option(Int),
  hydrated: Bool,
) -> ContextUsage {
  let tokens = case last_context_tokens {
    Some(n) -> int.max(0, n)
    None ->
      case hydrated && transcript.length(tr) > 1 {
        True ->
          estimate_tokens_from_bytes(
            string.byte_size(transcript.request_body(tr, base_opts)),
            default_bytes_per_token,
          )
        False -> 0
      }
  }
  ContextUsage(
    tokens: tokens,
    source: Estimated,
    context_window: context_window,
    last_prompt_tokens: None,
    last_cached_tokens: None,
    bytes_per_token: default_bytes_per_token,
  )
}

/// Update `ContextUsage` after a committed turn. When `usage` is present and
/// `exact_for_usage` is True (`StreamDone` / `StreamGuard`, where `usage` came
/// from the final model request), calibrates `bytes_per_token` from
/// `without_trailing_assistant(tr)` bytes divided by `usage.prompt_tokens`
/// (clamped to `2.0..6.0`) and reports `prompt_tokens + completion_tokens` as
/// `Measured`. When `exact_for_usage` is False (`StreamStopped`, where extra
/// tool results or partial text may follow the last completed round's usage),
/// preserves `bytes_per_token` and uses the larger of the measured total and
/// the calibrated byte estimate. When `usage` is absent, falls back to the
/// calibrated byte estimate (`Estimated`).
pub fn update_usage(
  prev: ContextUsage,
  tr: Transcript,
  base_opts: transcript.Options,
  usage: Option(CompletionUsage),
  exact_for_usage: Bool,
) -> ContextUsage {
  case usage {
    Some(u) -> {
      let next_bpt = case exact_for_usage && u.prompt_tokens > 0 {
        True -> {
          let prompt_bytes =
            tr
            |> transcript.without_trailing_assistant
            |> transcript.request_body(base_opts)
            |> string.byte_size
          case prompt_bytes > 0 {
            True ->
              clamp_bytes_per_token(
                int.to_float(prompt_bytes) /. int.to_float(u.prompt_tokens),
              )
            False -> prev.bytes_per_token
          }
        }
        False -> prev.bytes_per_token
      }
      let measured_total = int.max(0, u.prompt_tokens + u.completion_tokens)
      let #(tokens, source) = case exact_for_usage {
        True -> #(measured_total, Measured)
        False -> {
          let est =
            estimate_tokens_from_bytes(
              string.byte_size(transcript.request_body(tr, base_opts)),
              next_bpt,
            )
          case est > measured_total {
            True -> #(est, Estimated)
            False -> #(measured_total, Measured)
          }
        }
      }
      ContextUsage(
        tokens: tokens,
        source: source,
        context_window: prev.context_window,
        last_prompt_tokens: Some(u.prompt_tokens),
        last_cached_tokens: usage_cached(Some(u)),
        bytes_per_token: next_bpt,
      )
    }
    None -> {
      let est =
        estimate_tokens_from_bytes(
          string.byte_size(transcript.request_body(tr, base_opts)),
          prev.bytes_per_token,
        )
      ContextUsage(
        ..prev,
        tokens: est,
        source: Estimated,
        last_prompt_tokens: None,
        last_cached_tokens: None,
      )
    }
  }
}

/// What a turn runner reports when its blocking stream returns. The
/// worker owns the transcript mutation for the turn (M3 tool rounds append
/// assistant tool-call and tool-result messages as they happen); on every
/// non-error outcome it returns the extended transcript, which the actor
/// installs wholesale. On `StreamErrored` nothing is committed — the
/// actor's own transcript is untouched, so a retry resends a
/// byte-identical prefix.
pub type TurnOutcome {
  StreamDone(stats: openai.StreamStats, transcript: Transcript)
  StreamStopped(transcript: Transcript, usage: Option(CompletionUsage))
  StreamGuard(
    max_iterations: Int,
    transcript: Transcript,
    usage: Option(CompletionUsage),
  )
  StreamErrored(reason: String)
}

/// A blocking turn runner. Runs inside a dedicated worker process; must
/// honour the cancel subject (see `agent_runner` for the real one and the
/// tests for fakes). The endpoint is the thread's frozen provider
/// endpoint — resolved once at create/hydration, never swapped mid-thread
/// (multi-provider plan §8; a provider change is a fork, not an edit).
/// `delivery` is the bot-to-bot identity for this turn (bots P3c, #97):
/// `None` on plain threads; on bot threads the registry's per-thread
/// runner wrapper builds it from the initiating user message's sidecar
/// depth + 1 and hands it to the base runner here, so the agent loop can
/// put it into every tool executor's `ToolCtx`. The `environment`
/// parameter (environments plan Phase 1) follows the same injection
/// pattern: the registry's per-thread wrapper wraps env-carrying
/// toolsets with the thread's frozen workspace handle, and the base
/// runner (or a plain thread's unwrap) passes it into the loop.
pub type TurnRunner =
  fn(
    openai.Endpoint,
    Transcript,
    Subject(Nil),
    Option(delivery.Delivery),
    Option(Environment),
    tool_provider.CallContext,
    Option(skill.SkillLoader),
    fn(loop.LoopEvent) -> Nil,
  ) -> TurnOutcome

/// The utility side-call seam (utility-titles plan §4.2): ONE blocking
/// model round-trip over a committed transcript snapshot — the title
/// branch. Returns `Ok(utility.Pass)` when the model defers (honored only
/// while passes remain — the actor owns that policy), `Ok(utility.Title)`
/// for a parsed title, or `Error` for anything unusable (transport
/// failure, cancellation, a tool-call answer, a refusal, or a PASS under
/// the forced instruction): best-effort, discarded, never retried. The
/// endpoint is the thread's frozen one; `cancel` must be owned by the
/// calling process.
pub type UtilityRunner =
  fn(openai.Endpoint, Transcript, Subject(Nil), Bool) ->
    Result(utility.Verdict, String)

/// The compaction side-call seam (context-compaction plan §5.3): ONE blocking
/// cache-piggybacked summarization stream over the active prefix up to
/// `cutoff_index`. Returns `Ok(summary)` or `Error(reason)`. `cancel` must be
/// owned by the calling worker process.
pub type CompactionRunner =
  fn(
    openai.Endpoint,
    Transcript,
    Int,
    Option(String),
    Option(Int),
    Float,
    Subject(Nil),
  ) -> Result(String, String)

/// One frozen toolset bundle (bots plan P2 prep, #76): the resolved tool
/// names, the specs built from them, and the turn + utility + compaction
/// runners built over THOSE specs. One value per toolset, so a thread's turn
/// requests and its side-calls ride one identical `tools` / `tool_choice`
/// envelope by construction (KV-cache contract) — the property the boot
/// path always had (`agent_runner` + `utility_runner` over the same
/// `specs`), preserved per toolset. The registry caches bundles keyed by
/// the ENTRY tuple (plugin-api plan Phase 2 — names plus frozen foreign
/// schemas, so only byte-identical snapshots share) and hands every
/// thread of one toolset the SAME bundle;
/// the boot-built default is the default snapshot's entry. `names` is the
/// identity — what a create persists and what a later hydration resolves
/// through `tools.by_names` — and must agree with `specs`.
pub type Toolset {
  Toolset(
    names: List(String),
    specs: List(tools.ToolSpec),
    runner: TurnRunner,
    utility_runner: UtilityRunner,
    compaction_runner: CompactionRunner,
  )
}

/// Fresh display metadata as the apply step reports it: what actually
/// landed, carried to the `MetaUpdated` broadcast.
pub type UtilityMeta {
  UtilityMeta(title: String, tags: List(String))
}

/// The apply seam: guarded title + tags application — in production the
/// registry `UpgradeAutoTitle` ask (guard: `title_source = 'auto'` AND
/// `tags_source = 'auto'`, utility-tags plan §3.5), injected exactly like
/// the turn runner so this module never depends on the registry
/// (dependency direction stays registry → thread, and the thread actor
/// never blocks on an ask). `Error` when the guard refused (a manual
/// rename or a manual tag edit wins forever, unknown id, empty title).
/// The title argument is line 1 of the utility reply; the tags argument
/// is the parsed, normalized, corpus-capped line 2 (zero tags when the
/// reply had none — best-effort).
pub type UtilityApply =
  fn(String, List(String)) -> Result(UtilityMeta, Nil)

/// What a completed utility attempt reports to the actor.
pub type UtilityResult {
  /// The guard applied the title; carries the fresh display metadata.
  UtilityApplied(title: String, tags: List(String))
  /// The model replied PASS (honored only on an allow-pass attempt): no
  /// title yet, and the once-per-thread attempt is NOT consumed — the
  /// debounce re-arms at the next turn-commit point. Exactly
  /// `max_utility_passes` passes are honored; later attempts run under
  /// the forced instruction, where a PASS reply arrives as
  /// `UtilityFailed` instead (the forced attempt cannot defer again).
  UtilityPassed
  /// Nothing applied: stream failed/cancelled, or the guard refused.
  UtilityFailed
}

/// The real utility runner (utility-titles plan §4.2, extended by the
/// utility-tags plan §3.3), built ONCE at boot beside `agent_runner`:
/// closes over the shared frozen envelope (`loop.frozen_options` —
/// byte-identical to every turn request by construction), so the only
/// per-call delta is the generation-side token cap applied inside
/// `utility.run`. `specs` is the same boot-frozen tool registry the agent
/// loop uses — never a per-thread set.
///
/// `corpus` supplies the reuse vocabulary for the instruction (Y): a
/// closure asked from INSIDE the utility worker right before the one
/// request — in production the registry's `TagCorpus` ask over its
/// registered name, exactly the `utility_apply_for` ask pattern. Y is the
/// tail message (generation-side, never committed), so a dynamic corpus
/// cannot touch the cached prefix.
pub fn utility_runner(
  specs: List(tools.ToolSpec),
  corpus: fn() -> List(String),
) -> UtilityRunner {
  let base = loop.frozen_options(specs)
  fn(endpoint, tr, cancel, allow_pass) {
    utility.run(endpoint, tr, base, cancel, allow_pass, corpus())
  }
}

/// The real compaction runner (context-compaction plan §5.3), built ONCE per
/// toolset bundle beside `agent_runner` and `utility_runner`: closes over the
/// identical frozen envelope (`loop.frozen_options`) so the only per-call
/// delta is generation-side `max_completion_tokens`.
pub fn compaction_runner(
  specs: List(tools.ToolSpec),
  max_tokens: Int,
) -> CompactionRunner {
  let base = loop.frozen_options(specs)
  fn(endpoint, tr, cutoff_index, focus, context_window, bytes_per_token, cancel) {
    compaction.run(
      endpoint,
      tr,
      cutoff_index,
      focus,
      base,
      max_tokens,
      context_window,
      bytes_per_token,
      cancel,
    )
  }
}

pub type SendResult {
  Sent
  Busy
  /// Refused without taking the line: an ARCHIVED THREAD (ordinary or
  /// channel) refuses human Sends — archived is quiescent (the same
  /// rule the delivery path applies to archived targets, applied on the
  /// thread's own Send surface). The reason is display text for the
  /// UI/web; it never enters any transcript.
  Refused(String)
}

/// Reply payload for manual `Compact(focus, reply)`.
pub type CompactResult {
  /// Foreground manual compaction worker spawned.
  Compacting
  /// A turn or compaction is already in flight.
  CompactBusy
  /// No valid compaction cut-point exists past the active start.
  NothingToCompact
  /// `/compact <focus>` exceeded `compaction.max_focus_chars`.
  FocusTooLong(max_chars: Int)
  /// Refused (e.g. archived thread).
  CompactRefused(reason: String)
}

/// Everything needed to construct one thread actor. The starting
/// transcript is frozen at construction: the REGISTRY resolves the
/// system prompt (config default today, a bot's prompt from the bots
/// plan) and builds the transcript through `transcript.new(model,
/// prompt)` — the one construction path — so this module never reads
/// `cfg.system_prompt` and the config itself is never mutated.
///
/// Multi-provider P3 adds the second frozen half of the pin: `endpoint`,
/// the provider transport resolved by the registry at create/hydration
/// and held for the thread's lifetime. Together the transcript's model
/// + `endpoint` fix every request byte of the thread (KV-cache contract
/// rule 5).
///
/// Phase 2 adds two seams, both injected by the registry so this module
/// never depends on it (dependency direction stays registry → thread):
///
/// - `commit_hook` is called with the committed transcript at every commit
///   point (user append, turn completion). It is a non-blocking observer —
///   the store's write-behind lane — and must never mutate or encode
///   anything; the transcript it receives is the immutable actor state.
/// - `transcript` supplies the transcript to start from — fresh or
///   rebuilt from the store, both built by the registry. It must have
///   been built through `nexus/thread/transcript.new` + the `append_*`
///   functions (the one construction path); a hydrated actor therefore
///   re-encodes byte-identically by construction. `hydrated` says which
///   kind it was (a restored thread never attempts the utility-titles
///   upgrade — see `utility_attempted` below).
///
/// Utility-titles P2 adds two more injected seams, again built by the
/// registry so the dependency direction stays registry → thread:
///
/// - `toolset` carries the thread's frozen toolset bundle (see
///   `Toolset`): the turn runner AND the utility side-call runner over
///   the same specs. The registry resolves it — the boot-built default
///   bundle for plain creates, a cached per-toolset bundle for the bots
///   plan — so the dependency direction stays registry → thread; tests
///   inject bundles with fake runners through the same field.
/// - `utility_apply` lands the parsed title + tags behind the registry's
///   provenance guards (`title_source` AND `tags_source` both 'auto'; a
///   manual rename or manual tag edit wins forever).
pub type ThreadSpec {
  ThreadSpec(
    /// The thread's own id (registry-assigned). Stamped onto every
    /// fan-out event as the subscriber-side filter key — see
    /// `ThreadEvent`.
    id: String,
    cfg: Config,
    /// The frozen provider endpoint — what the runner streams through.
    endpoint: openai.Endpoint,
    /// The frozen toolset bundle: specs + turn + utility runners over
    /// them (see `Toolset`).
    toolset: Toolset,
    /// Write-behind observer; `fn(_) { Nil }` when nobody persists.
    commit_hook: fn(Transcript) -> Nil,
    /// The starting transcript, built by the registry through
    /// `transcript.new` + the `append_*` functions (the one construction
    /// path), whether fresh or rebuilt from the store.
    transcript: Transcript,
    /// Whether `transcript` was restored from the store: a hydrated
    /// thread's first exchange predates this actor, so it never attempts
    /// the utility-titles upgrade.
    hydrated: Bool,
    /// The attached-target roster to SEED (environments plan Phase 2a/2b):
    /// `["workspace"]` (or the registry's re-derived live list at
    /// hydration) on env-toolset threads, `[]` on plain threads. The
    /// registry derives it — fresh threads seed the constant, hydrated
    /// threads re-derive from the persisted roster rows — so the actor
    /// never guesses from the toolset names alone.
    roster: List(String),
    /// Guarded title application — see `UtilityApply`.
    utility_apply: UtilityApply,
    /// The parent thread id (bot-channels plan, #123): `Some` ONLY on
    /// bot channels. The utility arm keys its channel guard off this —
    /// a channel's purpose is known at creation (the target bot's name
    /// is its title), so `arm_utility` no-ops and no model title/tag
    /// call ever fires for one.
    parent_thread_id: Option(String),
    /// Provenance pointer to the schedule that created this thread (`None` on
    /// human threads). Like `parent_thread_id`, display/routing metadata only —
    /// never enters request bytes, and causes `arm_utility` to no-op.
    schedule_id: Option(String),
    /// The STARTING archived flag, from the same fact the registry's
    /// meta holds at start time (`False` on fresh creates; a hydrated
    /// archived thread rehydrates born-archived from its stored row —
    /// the archive cascade's no-stale-Send rule). Live changes ride the
    /// `SetArchived` message from the registry's cascade; this is only
    /// the value at actor birth, never a request byte.
    archived: Bool,
    /// Frozen context-window budget in tokens (`None` = unconfigured).
    /// Display/budget metadata only — never enters request bytes.
    context_window: Option(Int),
    /// Persisted context token count seeded at hydration (`None` on fresh
    /// threads or legacy rows).
    last_context_tokens: Option(Int),
    /// Write-behind observer for `last_context_tokens` updates;
    /// `fn(_) { Nil }` when nobody persists.
    usage_hook: fn(Int) -> Nil,
    /// Write-behind atomic compaction observer (`store.record_compaction`);
    /// `fn(_, _) { Nil }` when nobody persists.
    compaction_hook: fn(Transcript, transcript.Compaction) -> Nil,
  )
}

/// How a turn ended. Drives the metrics panel row.
pub type MetricOutcome {
  Completed
  Stopped
  Failed
}

/// One turn's metrics. Display state only — never passed to
/// `nexus/thread/transcript` or into any request body.
pub type MetricSample {
  MetricSample(
    outcome: MetricOutcome,
    ttft_ms: Option(Int),
    duration_ms: Int,
    token_deltas: Int,
    prompt_tokens: Option(Int),
    cached_tokens: Option(Int),
    stopped_chars: Option(Int),
    failure_reason: Option(String),
  )
}

/// How a thread's display title came to be. Organizational metadata —
/// lives beside the transcript in the registry, never in a request body.
pub type TitleSource {
  AutoTitle
  ManualTitle
}

/// How a thread's tag set is governed (utility-tags plan §3.4):
/// `AutoTags` — model tags may still merge into the display set;
/// `ManualTags` — a manual tag edit froze the set forever (the guard IS
/// the tombstone: a user-deleted auto tag can never resurrect). Mirrors
/// `tags_source` in the schema ('auto' | 'manual'). Organizational
/// metadata beside the transcript; carried on `ThreadMeta` (registry
/// `Record` + store `StoredSummary` — the two types whose update guards
/// need it) but NOT on the UI-facing `ThreadSummary` — chips are
/// provenance-indistinguishable.
pub type TagsSource {
  AutoTags
  ManualTags
}

/// The organizational metadata a thread carries beside its transcript,
/// shared verbatim by the registry's live `Record` and the store's
/// `StoredSummary` (issue #75): ONE type so a new metadata column (the
/// bots plan's `bot_id`, later `toolset`) is one field added here, not
/// paired edits across ~40 constructions plus twin update guards.
/// Never enters a request body — KV-cache contract (guarded by the
/// golden metadata-isolation test). The UI-facing `ThreadSummary`
/// deliberately stays flat: it is derived FROM this type by the
/// registry's `summarise`/`stored_summary_as`, minus the provenance
/// half (`tags_manual`, `tags_source`) the UI must not see.
pub type ThreadMeta {
  ThreadMeta(
    /// Display title; "" until the first user message auto-titles it.
    title: String,
    /// Auto titles are generated once from the first user message; a
    /// manual rename pins the title forever.
    title_source: TitleSource,
    pinned: Bool,
    /// The display union (auto ∪ manual). Manual saves are normalized
    /// on write through the ONE shared rule (`utility.normalize_tags`):
    /// trimmed, lowercased, kebab-cased, empties and duplicates dropped,
    /// each tag capped at 24 characters. Auto merges
    /// (`utility.merge_tags`) deliberately pass existing entries through
    /// VERBATIM — a legacy `Work Notes` stays — and normalize only the
    /// newly appended model tags, so the union's spellings are not all
    /// guaranteed canonical.
    tags: List(String),
    /// The user's exact (normalized) set — the manual half of the
    /// display union (utility-tags plan §3.4): `tags − tags_manual` is
    /// the auto contribution. Written verbatim by `set_tags`, never by
    /// a merge.
    tags_manual: List(String),
    /// Auto: model tags may still merge into the display set. Manual: a
    /// manual tag edit froze the set forever — the in-memory half of the
    /// twin invariant (the store's `tags_source` column is the other).
    tags_source: TagsSource,
    /// Soft-hide flag: archived threads stay restorable until deleted.
    archived: Bool,
    /// Provenance pointer to the bot this thread's frozen columns were
    /// sourced from (bots plan P1): `None` = created without a bot.
    /// Display-only — never joined at request-encoding time, never a
    /// request byte; the bot row is NOT the thread's truth (editing or
    /// deleting a bot never changes an existing thread, which is why the
    /// column is ON DELETE SET NULL in the schema).
    bot_id: Option(String),
    /// The parent thread this thread hangs off (bot-channels plan, #123):
    /// `Some` ONLY on bot channels — DM threads created by `bot_message`
    /// delivery, keyed per parent so parallel parents never share one
    /// transcript or serialize on one busy target. `None` on every
    /// ordinary thread. Routing/display metadata riding beside the
    /// transcript — never a request byte. Persisted as
    /// `thread.parent_thread_id` (FK CASCADE: a channel is meaningless
    /// outside its parent's context).
    parent_thread_id: Option(String),
    /// Optional project membership frozen at creation (`docs/plans/projects.md`):
    /// display/routing metadata — never a request byte. Retained even after
    /// project soft-delete as provenance on the archived read-only threads.
    project_slug: Option(String),
    /// Provenance pointer to the schedule that created this thread
    /// (`docs/plans/scheduled-tasks.md`): display/routing metadata only — never
    /// a request byte. `ON DELETE SET NULL` preserves threads if the schedule
    /// is deleted.
    schedule_id: Option(String),
    /// True once the owning project has been deleted: the thread stays
    /// permanently archived and cannot be restored.
    read_only: Bool,
    /// Wall-clock epoch seconds at creation (display ordering only).
    created_at: Int,
  )
}

/// What a thread reports about itself; the registry fills in the
/// user-visible `id` and the organizational metadata when it builds a
/// `ThreadSummary`.
pub type ThreadStatus {
  ThreadStatus(
    model: String,
    message_count: Int,
    streaming: Bool,
    metrics: List(MetricSample),
    /// Wall-clock epoch seconds of the newest committed message (0 while
    /// the transcript holds only the system prompt). Display ordering
    /// only — the transcript itself never stores a timestamp.
    last_commit_at: Int,
  )
}

/// One point-in-time read of everything a thread holds — committed
/// transcript, status, and the display-only live-turn mirror — served as
/// a single ask so the `/threads/<id>/state` debug dump (and its tests)
/// sees one consistent snapshot instead of three racing ones. Read-only:
/// nothing here is ever encoded into a request.
pub type ThreadInspect {
  ThreadInspect(
    status: ThreadStatus,
    transcript: Transcript,
    live_turn: Option(LiveTurn),
    usage: ContextUsage,
    compacting: Bool,
  )
}

/// Sidebar row (M2 §4.2). `id` is assigned by the registry, never by the
/// thread, and never enters the transcript. The M3 organization fields
/// (title, title_source, pinned, tags, archived, created_at,
/// last_active_at) are registry-owned metadata: they ride beside the
/// transcript and must never alter a single request byte (KV-cache
/// contract — guarded by the golden metadata-isolation test).
pub type ThreadSummary {
  ThreadSummary(
    id: String,
    /// The pinned provider (its registry id; display names are resolved
    /// by the caller — the UI looks the name up in its provider list, so
    /// the thread registry stays decoupled from the provider registry).
    /// A rename never reaches summaries; a provider cannot be deleted
    /// while threads pin it, so the id always resolves.
    provider_id: String,
    model: String,
    title: String,
    title_source: TitleSource,
    pinned: Bool,
    tags: List(String),
    archived: Bool,
    /// The bot this thread was created from (`None` = no bot) — the
    /// provenance half of `ThreadMeta` the UI DOES see (the sidebar's
    /// bot-name subtitle). The name resolves against the caller's bot
    /// list; a bot deleted since creation leaves nothing to resolve.
    bot_id: Option(String),
    /// Optional project membership frozen at creation (`docs/plans/projects.md`).
    project_slug: Option(String),
    /// Optional schedule provenance frozen at creation (`docs/plans/scheduled-tasks.md`).
    schedule_id: Option(String),
    /// True when the owning project was deleted (permanently archived, no Restore).
    read_only: Bool,
    /// The frozen toolset names resolved for this thread at creation
    /// (display-only projection of `ThreadSpec.toolset.names` / stored
    /// `thread_toolset` manifest). Empty list means chat-only (no tools).
    toolset: List(String),
    /// The frozen skill names attached to this thread at creation
    /// (display-only projection of `thread_skill.name`, sorted ascending).
    skills: List(String),
    message_count: Int,
    streaming: Bool,
    created_at: Int,
    last_active_at: Int,
    metrics: List(MetricSample),
  )
}

pub type Msg {
  /// Subscribe `sub` to thread events (replies with Hello + replay).
  /// `visit` is the subscriber-issued generation for THIS visit; the
  /// actor echoes it on every delivery to `sub` (replacing any previous
  /// generation for the same subject), so the subscriber can drop
  /// deliveries left over from an earlier visit to this thread.
  Join(sub: Subject(ThreadEvent), visit: Int)
  /// Unsubscribe `sub` from thread events (unknown subs are ignored).
  Leave(sub: Subject(ThreadEvent))
  /// Append a user turn and start streaming a reply. `author`/`depth`
  /// are the display provenance of a bot-delivered message (bots P3b):
  /// the sender's frozen display name and its hop count; the human UI
  /// path passes `None`/`0` through `send_message` — this ONE message is
  /// the turn-machine path (no parallel Deliver variant), and P3c's
  /// registry delivery reuses it. Never request bytes: the author/depth
  /// land in the transcript's display-only origin sidecar.
  Send(
    text: String,
    author: Option(String),
    depth: Int,
    reply: Subject(SendResult),
  )
  /// Cancel the in-flight turn or foreground manual compaction, if any.
  Stop
  /// Request foreground manual context compaction (`/compact [focus]`).
  Compact(focus: Option(String), reply: Subject(CompactResult))
  /// Cancel the in-flight turn (if any) and reply with the active turn
  /// worker's PID so thread deletion can wait for worker exit before
  /// removing workspace directories and dropping tombstone rows.
  CancelTurn(reply: Subject(Option(Pid)))
  /// The registry's archive cascade flagged this thread (bot-channels
  /// plan, #123): update the live `archived` flag so an archived thread
  /// refuses human Sends and manual compaction from now on. A bounded
  /// ask — the actor answers promptly even MID-TURN (the loop never
  /// blocks on its worker, §8 fairness rule), so the cascade never has
  /// to stop a live actor: the in-flight turn is preserved untouched.
  /// Display state only — no transcript or request-byte change.
  SetArchived(archived: Bool, reply: Subject(Nil))
  /// Admin plugin toggle (docs/plans/completed/plugin-config.md, Phase 2): replace the
  /// active toolset bundle for subsequent turns without disturbing any
  /// in-flight turn worker (which already captured its own runner before
  /// spawning).
  UpdateToolset(toolset: Toolset)
  /// Attach a target to the live roster (environments plan Phase 2a).
  /// The name is validated (charset, `workspace` reserved, no duplicate
  /// live) and the change applies immediately when the thread is idle, or
  /// queues behind an in-flight turn (applied at `WorkerDone`) — a reply
  /// carries `Ok(Nil)` on accept (now or queued) or `Error` on refusal.
  /// Does NOT trigger a turn; appends the tail roster line as a
  /// system-author status row (never a request-byte change).
  ///
  /// Phase 2b-2: an attach may carry the target's EXECUTION plane. The
  /// roster line still obeys the turn ordering above, but the execution
  /// map registers IMMEDIATELY — routing is not transcript state, there
  /// is nothing to clobber — so a freshly attached node serves calls
  /// even while the announcing line queues behind the in-flight turn.
  /// The adapter process is monitored: its DOWN detaches the target
  /// through the same queueing rules as an explicit `DetachTarget`.
  AttachTarget(
    name: String,
    exec: Option(EnvExec),
    reply: Subject(Result(Nil, String)),
  )
  /// Detach a target from the live roster (symmetric to `AttachTarget`):
  /// the roster line obeys the turn ordering; any execution entry drops
  /// IMMEDIATELY (routing stops now).
  DetachTarget(name: String, reply: Subject(Result(Nil, String)))
  /// Resolve a non-workspace target to its execution plane (environments
  /// plan Phase 2b-2): the registry forwards the per-turn worker's ask
  /// here. `Ok(EnvExec)` when the target has a live execution entry;
  /// `Error` otherwise — the honest three-shape wording the plan's
  /// fail-fast requires (not attached, naming the live roster / attached
  /// but not routable / the target's node is not connected). A pure
  /// lookup: the reply never blocks on a call in flight.
  RouteEnv(target: String, reply: Subject(Result(EnvExec, String)))
  /// Current transcript (for M2 thread resume / tests).
  Snapshot(reply: Subject(Transcript))
  /// Current status for the registry's thread list (M2 §4.2).
  Describe(reply: Subject(ThreadStatus))
  /// Full state for the `/threads/<id>/state` debug dump: transcript +
  /// status + live-turn mirror in one consistent reply. Read-only.
  Inspect(reply: Subject(ThreadInspect))
  /// Worker plumbing (internal).
  TurnStarted(worker: Pid, cancel: Subject(Nil))
  WorkerEvent(worker: Pid, event: loop.LoopEvent)
  WorkerDone(worker: Pid, outcome: TurnOutcome)
  /// Utility plumbing (internal, utility-titles plan §4.2): the debounce
  /// fired, a worker took the cancel subject, an attempt completed.
  UtilityStart
  UtilityStarted(worker: Pid, cancel: Subject(Nil))
  UtilityDone(worker: Pid, result: UtilityResult)
  /// Compaction plumbing (internal, context-compaction plan §6.1).
  CompactStarted(worker: Pid, cancel: Subject(Nil))
  CompactDone(
    worker: Pid,
    cutoff_index: Int,
    focus: Option(String),
    before_tokens: Int,
    result: Result(String, String),
  )
  /// Auto-compaction plumbing (Phase 3): the post-turn debounce fired.
  /// Every arming condition is re-checked at fire time, so a stale or
  /// racing timer is simply dropped.
  CompactionDebounce
  /// Monitor plumbing: a monitored process went down.
  WorkerDown(worker: Pid)
  /// Selector plumbing for non-process monitors; always ignored.
  MonitorNoise
}

/// One fan-out subscriber: its current visit generation (echoed on every
/// delivery — the subscriber-side filter key, see `ThreadEvent`) and the
/// owner monitor taken at Join, demonitored on Leave so cycling away and
/// back cannot accumulate monitors on the same connection.
type Subscriber {
  Subscriber(visit: Int, monitor: Option(Monitor))
}

type TurnState {
  Idle
  Starting(worker: Pid, monitor: Monitor, stop_requested: Bool, started_us: Int)
  Streaming(
    worker: Pid,
    monitor: Monitor,
    cancel: Subject(Nil),
    acc: String,
    deltas: Int,
    started_us: Int,
    first_delta_us: Option(Int),
  )
}

/// One queued roster mutation (environments plan Phase 2a): an attach or
/// detach that arrived while a turn was in flight, held in
/// `State.pending_roster` and applied — in arrival order — after
/// `WorkerDone`. `name` is already VALIDATED (reserved/duplicate/charset
/// checked at enqueue so a bad request refuses fast rather than silently
/// queueing).
type RosterChange {
  RosterAttach(name: String)
  RosterDetach(name: String)
}

/// Display-only mirror of the turn in flight: the transcript as of `Send`
/// (committed prefix + the user message) plus every round the worker has
/// appended so far, rebuilt from the same loop events that are broadcast
/// to subscribers. The worker owns the real extended transcript and only
/// hands it over at `WorkerDone`, so without this mirror a client that
/// joins mid-turn — a page reload or a thread switch — replays nothing
/// of the running turn: its already-executed tool rounds and reasoning
/// would never render (regression: chips vanished on refresh mid-turn).
///
/// It never touches request encoding: `to_request` reads only the
/// committed `transcript`, and the mirror is dropped at `WorkerDone`
/// (committed or failed alike), so the KV-cache byte contract is
/// structurally unaffected. Fidelity note: an iteration's text flushes at
/// the loop's first assembled call (with the loop's own flush stamp), so
/// the FINAL iteration's still-streaming text is not mirrored — no event
/// fires between stream close and the terminal broadcast. Chips and
/// reasoning — the parts that made refreshes lose history — are.
pub type LiveTurn {
  LiveTurn(
    view: Transcript,
    /// Content tokens accumulated since the iteration began (reset at the
    /// loop's "request" phase, flushed into `view` at the round's first
    /// ToolCallAssembled, stamped with the loop's flush stamp).
    text: String,
    /// Reasoning accumulated since the iteration began. Consumed by the
    /// text flush when text exists, else attached to the first assembled
    /// call — mirroring `append_calls`' one-message-with-reasoning shape.
    reasoning: String,
  )
}

/// Utility side-call lifecycle (utility-titles plan §4.2). Mirrors the
/// turn lifecycle but is invisible to callers: the thread never reports
/// `Busy` because of a side call. `cancelled` is set when a `Send` raced
/// the attempt — a cancelled attempt's completion must not consume
/// `utility_attempted`.
type UtilityState {
  UtilityIdle
  UtilityStarting(worker: Pid, monitor: Monitor, cancelled: Bool)
  UtilityRunning(
    worker: Pid,
    monitor: Monitor,
    cancel: Subject(Nil),
    cancelled: Bool,
  )
}

/// Compaction worker lifecycle (context-compaction plan §6.1). Mirrors
/// `UtilityState` with the deferred-cancel handshake during `CompactStarting`
/// so neither manual `Stop` nor future Send-raced auto-compaction can miss
/// the spawn → handshake window.
type CompactionState {
  CompactIdle
  CompactStarting(
    worker: Pid,
    monitor: Monitor,
    trigger: transcript.CompactionTrigger,
    cancelled: Bool,
    base_len: Int,
  )
  CompactRunning(
    worker: Pid,
    monitor: Monitor,
    cancel: Subject(Nil),
    trigger: transcript.CompactionTrigger,
    cancelled: Bool,
    base_len: Int,
  )
}

/// Newest-first cap on stored metric samples (M2 §4.2).
const metrics_cap = 20

/// How many PASS replies the thread honors before the forced instruction
/// takes over (utility-titles §4.2, PASS postpone): one. A postponed
/// attempt is nearly free under the cached prefix (~Y + title tokens), but
/// an uncapped pass-forever policy would re-arm a side call after every
/// turn of a perpetual small-talk thread and never converge to a title.
const max_utility_passes = 1

type State {
  State(
    /// This thread's id (`ThreadSpec.id`): stamped onto every fan-out
    /// event as the subscriber-side filter key — see `ThreadEvent`.
    id: String,
    cfg: Config,
    endpoint: openai.Endpoint,
    runner: TurnRunner,
    transcript: Transcript,
    /// Fan-out subscribers by event subject, each carrying its current
    /// visit generation (echoed on every delivery) and the owner monitor
    /// taken at Join — demonitored on Leave so cycling away and back
    /// cannot accumulate monitors.
    subs: dict.Dict(Subject(ThreadEvent), Subscriber),
    turn: TurnState,
    /// The in-flight turn's display mirror (see `LiveTurn`). `Some` from
    /// `Send` until `WorkerDone`/`WorkerDown` — committed or failed alike.
    /// Read by `Join` replay only.
    turn_view: Option(LiveTurn),
    self: Subject(Msg),
    metrics: List(MetricSample),
    /// Wall-clock epoch seconds of the newest committed message (0 until
    /// the first user turn). Display ordering only.
    last_commit_s: Int,
    /// Phase 2 write-behind observer — the store's commit lane. Runs at
    /// commit points only, is a plain send, and never blocks.
    commit_hook: fn(Transcript) -> Nil,
    /// The LIVE attached-target roster (environments plan Phase 2a/2b):
    /// the list the routing ask's errors name, in stable order with
    /// `workspace` first (seeded `["workspace"]` on env-toolset
    /// threads, `[]` on plain threads) and grown/shrunk by
    /// `AttachTarget`/`DetachTarget` (re-derived from persisted roster
    /// rows at hydrate, 2b-1). The MODEL-facing truth: the newest
    /// roster line names it. EXECUTION truth lives beside it in
    /// `env_execs` (2b-2) — the roster names targets, the map routes
    /// them.
    roster: List(String),
    /// The live EXECUTION map (environments plan Phase 2b-2): target
    /// name → the attached node's execution plane. Keyed beside
    /// `roster`, but a SEPARATE lifecycle decision: entries register at
    /// attach and drop at detach/down IMMEDIATELY (execution routing is
    /// not transcript state), while the roster line obeys the turn
    /// ordering through `pending_roster`. The `RouteEnv` ask reads this
    /// map — the roster names targets, the map routes them.
    env_execs: dict.Dict(String, ExecEntry),
    /// Roster changes queued while a turn is in flight (environments
    /// plan Phase 2a ordering): an attach/detach landing mid-turn must
    /// NOT append to the transcript the worker still owns (an actor-side
    /// append before `WorkerDone` would be clobbered on install), so it
    /// lands here and applies — in arrival order — after `WorkerDone`
    /// installs the worker's transcript and before the next request is
    /// built. Validation happens at ENQUEUE (fast refusal), not at
    /// apply.
    pending_roster: List(RosterChange),
    /// Pending toolset swap queued while a turn is in flight
    /// (`docs/plans/completed/plugin-config.md`, Phase 2): applied in `WorkerDone` /
    /// `WorkerDown` after terminal usage accounting so an active turn always
    /// measures against its own envelope while the next turn uses the new one.
    pending_toolset: Option(Toolset),
    /// Utility side-call state (utility-titles plan §4.2).
    utility: UtilityState,
    /// A debounce is OWED: `UtilityStart` fired while a turn was in flight
    /// (the side call must not queue behind it), or the turn-commit-point
    /// arm ran while a side call was still unreported — the trigger is
    /// deferred to the turn's end (committed or failed) or to the running
    /// attempt's completion, instead of being dropped or rescheduled (a
    /// timer-based re-arm would spin at delay 0). Whoever finds the
    /// thread idle consumes this: the commit-point arm and
    /// `finish_utility` both deliver through `arm_utility`.
    utility_pending: Bool,
    /// The thread's ONE title attempt (utility-titles plan §4.2). Flips
    /// only when an attempt COMPLETES (applied or failed) — never when one
    /// is armed or cancelled — so a fast follow-up can kill at most the
    /// in-flight try, never the thread's only one.
    utility_attempted: Bool,
    /// PASS replies honored so far. Gates the instruction variant handed
    /// to the runner: below `max_utility_passes` the attempt may pass,
    /// after it the forced instruction applies and a PASS reply counts as
    /// a failure. Bumped only when a `UtilityPassed` completes.
    utility_passes: Int,
    /// The injected side-call seams (see `ThreadSpec`): the LLM branch
    /// and the guarded title application, both run by the unlinked worker.
    utility_runner: UtilityRunner,
    utility_apply: UtilityApply,
    /// The parent thread id (bot-channels plan, #123): `Some` ONLY on bot
    /// channels. Keys the utility-arm guard (a channel never runs it) —
    /// display/routing metadata, never a request byte.
    parent_thread_id: Option(String),
    schedule_id: Option(String),
    /// The LIVE archived flag: born from the spec (a hydrated archived
    /// thread starts archived; a fresh thread does not), updated by the
    /// registry's archive-cascade notify so any archived thread (ordinary
    /// or channel) refuses human Sends and manual compaction without a
    /// restart. Never a request byte.
    archived: Bool,
    /// Active request options derived from `toolset.specs` at actor start and
    /// refreshed between turns by `UpdateToolset` (`loop.frozen_options`).
    /// Used to serialize the transcript through the single encode path
    /// (`transcript.request_body`) for bytes-per-token calibration and
    /// fallback estimation.
    base_opts: transcript.Options,
    /// Current context usage (display/budget metadata — never enters
    /// request bytes).
    usage: ContextUsage,
    /// Write-behind observer for `last_context_tokens` updates;
    /// `fn(_) { Nil }` when nobody persists.
    usage_hook: fn(Int) -> Nil,
    /// Write-behind atomic compaction observer (`store.record_compaction`);
    /// `fn(_, _) { Nil }` when nobody persists.
    compaction_hook: fn(Transcript, transcript.Compaction) -> Nil,
    /// Compaction worker state (context-compaction plan §6.1).
    compaction: CompactionState,
    /// Cache-piggybacked compaction runner from the thread's frozen `Toolset`.
    compaction_runner: CompactionRunner,
    /// Phase 3: an auto-compaction trigger is OWED — the debounce armed
    /// (or fired) while a turn or the utility side call owned the request
    /// slot. Mirrors `utility_pending`: whoever finds the thread idle
    /// consumes it (`WorkerDone` / `finish_utility` / `finish_compaction`
    /// all deliver through `arm_compaction`).
    compaction_pending: Bool,
    /// Phase 3 failure backoff (§6.1): the transcript length at which an
    /// auto-compaction attempt failed on its own (never when cancelled).
    /// Prevents infinite auto-retry when a model refuses compaction; clears
    /// when the transcript grows (next committed turn or roster row) or a
    /// manual `/compact` runs.
    compaction_failed_at_len: Option(Int),
    /// Phase 3 (§6.4): overflow recoveries armed since the last human `Send`.
    /// At most one automatic emergency compaction + retry per Send, so a
    /// model that overflows even on the compacted window surfaces its error
    /// instead of looping. Reset in the `Send` message arm only.
    overflow_recoveries: Int,
    /// Phase 3 (§6.4): the suppressed terminal error of the turn currently
    /// being recovered by an overflow compaction. The original `TurnFailed`
    /// is emitted from here when recovery fails, is cancelled, or its worker
    /// dies; cleared when the retry turn starts.
    overflow_reason: Option(String),
  )
}

/// The real turn runner (M3): the bounded agent loop over the given
/// toolset's specs. The specs come from the registry's per-toolset bundle
/// — built once per toolset (boot for the default, first use for any
/// other; bots plan P2), never per request — so the tool schema is
/// identical in every request of every thread of that toolset; the
/// endpoint arrives per call and is the thread's frozen one.
pub fn agent_runner(
  max_iterations: Int,
  specs: List(tools.ToolSpec),
) -> TurnRunner {
  fn(
    endpoint,
    tr,
    cancel,
    delivery,
    environment,
    call_context,
    skills,
    on_event,
  ) {
    case
      loop.run_with_skills(
        specs,
        max_iterations,
        // The thread's frozen endpoint threads straight through: one
        // provider per thread for every iteration of every turn
        // (byte-identical prefixes, single encode path).
        loop.endpoint_stream(endpoint),
        tr,
        cancel,
        delivery,
        environment,
        call_context,
        skills,
        on_event,
      )
    {
      loop.LoopDone(stats, tr) -> StreamDone(stats, tr)
      loop.LoopStopped(tr, usage) -> StreamStopped(tr, usage)
      loop.LoopGuardHit(max, tr, usage) -> StreamGuard(max, tr, usage)
      loop.LoopFailed(reason) -> StreamErrored(reason)
    }
  }
}

/// Start the thread actor standalone with an explicit spec (M2 §7 step 1).
pub fn start_with_spec(spec: ThreadSpec) -> actor.StartResult(Subject(Msg)) {
  start_builder(spec) |> actor.start
}

/// Child specification for the supervision tree (boot).
pub fn supervised(
  spec: ThreadSpec,
  name: process.Name(Msg),
) -> actor.StartResult(Subject(Msg)) {
  start_builder(spec)
  |> actor.named(name)
  |> actor.start
}

fn start_builder(spec: ThreadSpec) {
  let ThreadSpec(
    id: id,
    cfg: cfg,
    endpoint: endpoint,
    toolset: toolset,
    commit_hook: commit_hook,
    transcript: transcript,
    hydrated: hydrated,
    roster: roster,
    utility_apply: utility_apply,
    parent_thread_id: parent_thread_id,
    schedule_id: schedule_id,
    archived: archived,
    context_window: context_window,
    last_context_tokens: last_context_tokens,
    usage_hook: usage_hook,
    compaction_hook: compaction_hook,
  ) = spec
  let base_opts = loop.frozen_options(toolset.specs)
  let usage =
    initial_usage(
      transcript,
      base_opts,
      context_window,
      last_context_tokens,
      hydrated,
    )
  actor.new_with_initialiser(1000, fn(self) {
    actor.initialised(State(
      id: id,
      cfg: cfg,
      endpoint: endpoint,
      // The bundle unpacks into the flat runtime fields: the turn loop
      // and the utility worker read them independently, but they came
      // from ONE toolset value, so both ride the same specs.
      runner: toolset.runner,
      utility_runner: toolset.utility_runner,
      compaction_runner: toolset.compaction_runner,
      compaction: CompactIdle,
      compaction_pending: False,
      compaction_failed_at_len: None,
      overflow_recoveries: 0,
      overflow_reason: None,
      compaction_hook: compaction_hook,
      // The starting transcript is the registry's, verbatim — fresh
      // threads get `transcript.new(model, prompt)` built at create,
      // hydrated ones a store-rebuilt twin of the same construction
      // path, so the actor re-encodes byte-identically either way
      // (KV-cache contract).
      transcript: transcript,
      subs: dict.new(),
      turn: Idle,
      turn_view: None,
      utility: UtilityIdle,
      utility_pending: False,
      // A hydrated (restored) thread's first exchange predates this actor:
      // the utility-titles plan's §8 proposal — only threads whose first
      // exchange happens in the actor's lifetime attempt the upgrade. A
      // restart therefore never re-titles an already-upgraded thread (the
      // upgrade leaves title_source = 'auto', so the store alone cannot
      // tell "upgraded" from "still the heuristic placeholder").
      utility_attempted: hydrated,
      // A hydrated thread never attempts anyway (above), so the pass
      // count starts at zero in both cases and never moves.
      utility_passes: 0,
      self: self,
      metrics: [],
      last_commit_s: 0,
      // Bot channels (bot-channels plan, #123): the guard keys + the
      // starting archived flag ride the spec (the registry derives both
      // — a hydrated channel is born archived from its stored row).
      parent_thread_id: parent_thread_id,
      schedule_id: schedule_id,
      archived: archived,
      base_opts: base_opts,
      usage: usage,
      usage_hook: usage_hook,
      commit_hook: commit_hook,
      // Roster seed (environments plan Phase 2a/2b): the registry
      // derives it — fresh env threads seed `["workspace"]`, hydrated
      // threads re-derive the CURRENT live list from the persisted
      // roster rows (Phase 2b's hydration re-derivation), so a
      // restart never forgets an attached node.
      roster: roster,
      env_execs: dict.new(),
      pending_roster: [],
      pending_toolset: None,
      utility_apply: utility_apply,
    ))
    |> actor.returning(self)
    |> actor.selecting(
      process.new_selector()
      |> process.select(self)
      |> process.select_monitors(fn(down) {
        case down {
          process.ProcessDown(_, pid, _) -> WorkerDown(pid)
          process.PortDown(_, _, _) -> MonitorNoise
        }
      }),
    )
    |> Ok
  })
  |> actor.on_message(handle)
}

fn handle(state: State, msg: Msg) -> actor.Next(State, Msg) {
  case msg {
    Join(sub, visit) -> {
      // Deliveries to the JOINING subscriber carry its visit generation:
      // the filter key that lets it drop leftovers from an earlier visit
      // to this thread (see `ThreadEvent`).
      //
      // While a turn is in flight the worker holds the extended
      // transcript, so the committed one would replay nothing of the
      // running turn. Replay the display mirror instead: the rounds the
      // worker already finished (chips + reasoning) render as history,
      // and the client then joins the live stream from the current point.
      let replay = case state.turn_view {
        Some(live) -> live.view
        None -> state.transcript
      }
      replay_transcript(
        state.id,
        visit,
        sub,
        transcript.model(state.transcript),
        transcript.length(state.transcript),
        state.metrics,
        state.usage,
        replay,
      )
      // If a foreground manual compaction is in flight, inform the joining
      // subscriber so reload / second tab shows "Compacting context…".
      case is_manual_compacting(state.compaction) {
        True ->
          process.send(
            sub,
            ThreadEvent(
              state.id,
              visit,
              CompactionStarted(transcript.ManualCompact),
            ),
          )
        False -> Nil
      }
      // M3: the UI component keeps one long-lived subscription across
      // reconnects, so a re-Join must not duplicate the fan-out entry —
      // it REFRESHES the visit generation instead (the stale-delivery
      // filter keys off it, see `ThreadEvent`) and keeps the existing
      // owner monitor. Per-client break: subscriber subjects are owned
      // by per-connection Lustre runtimes that die with their sockets —
      // monitor a new subscriber's owner so its exit prunes the entry in
      // the `WorkerDown` arm (every monitored ProcessDown funnels there).
      let subs = case dict.get(state.subs, sub) {
        Ok(subscriber) ->
          dict.insert(state.subs, sub, Subscriber(..subscriber, visit: visit))
        Error(_) -> {
          let monitor = case process.subject_owner(sub) {
            Ok(owner) -> Some(process.monitor(owner))
            Error(_) -> None
          }
          dict.insert(state.subs, sub, Subscriber(visit:, monitor:))
        }
      }
      actor.continue(State(..state, subs: subs))
    }

    Leave(sub) -> {
      // A subscriber that moved to another thread. The UI component keeps
      // ONE long-lived event subject per connection and re-Joins it on
      // every thread switch (`nexus/ui.join_effect`), so a switch must
      // Leave here explicitly: nothing else removes a live subscriber —
      // the owner monitor only fires when the subscriber's process dies —
      // and without the removal this thread's stream kept fanning out to
      // the shared subject, rendering into the OTHER thread's view
      // (cross-thread contamination while a turn was in flight).
      //
      // Demonitor on the way out: a subscriber that cycles away and back
      // would otherwise accumulate one dangling monitor per visit on the
      // same connection.
      let state = case dict.get(state.subs, sub) {
        Ok(subscriber) -> {
          case subscriber.monitor {
            Some(monitor) -> process.demonitor_process(monitor)
            None -> Nil
          }
          State(..state, subs: dict.delete(state.subs, sub))
        }
        Error(_) -> state
      }
      actor.continue(state)
    }

    Send(text, author, depth, reply) -> {
      // An ARCHIVED THREAD (ordinary or channel) refuses human Sends:
      // archived is quiescent — the same rule the delivery path applies
      // to archived targets ("target thread is archived"), applied on
      // every thread's own Send surface. The refusal takes no line,
      // appends nothing, starts no turn — and wins over Busy (an
      // archived thread answers the same whether mid-turn or idle).
      case state.archived {
        True -> {
          process.send(reply, Refused("thread is archived"))
          actor.continue(state)
        }
        False -> start_send_turn(state, text, author, depth, reply)
      }
    }

    SetArchived(archived, reply) -> {
      // The registry's archive cascade (bot-channels plan, #123): flip
      // the live flag and answer immediately — even MID-TURN (the actor
      // loop never blocks on its worker). The in-flight turn continues
      // untouched: no cancel, no rollback — the archive mechanic never
      // stops a turn (the no-cancel rule). Display state only.
      process.send(reply, Nil)
      actor.continue(State(..state, archived: archived))
    }

    UpdateToolset(toolset) ->
      case state.turn {
        Idle -> actor.continue(apply_toolset(state, toolset))
        _ -> actor.continue(State(..state, pending_toolset: Some(toolset)))
      }

    Stop -> {
      let state = case state.turn {
        Idle -> state
        Starting(_worker, _monitor, True, _started_us) -> state
        Starting(worker, monitor, False, started_us) ->
          State(..state, turn: Starting(worker, monitor, True, started_us))
        Streaming(_, _, cancel, _, _, _, _) -> {
          process.send(cancel, Nil)
          state
        }
      }
      let state = cancel_manual_compaction(state)
      actor.continue(state)
    }

    Compact(focus, reply) -> handle_manual_compact(state, focus, reply)

    CancelTurn(reply) -> {
      // Deletion kills this actor right after replying, so a deferred
      // `CompactStarting` cancel handshake would never complete. Kill any
      // compaction worker directly so doomed provider calls stop immediately.
      let state = case state.compaction {
        CompactIdle -> state
        CompactStarting(worker, monitor, _, _, _) -> {
          process.demonitor_process(monitor)
          process.kill(worker)
          State(..state, compaction: CompactIdle)
        }
        CompactRunning(worker, monitor, cancel, _, _, _) -> {
          process.send(cancel, Nil)
          process.demonitor_process(monitor)
          process.kill(worker)
          State(..state, compaction: CompactIdle)
        }
      }
      case state.turn {
        Idle -> {
          process.send(reply, None)
          actor.continue(state)
        }
        Starting(worker, monitor, _stop_requested, started_us) -> {
          process.send(reply, Some(worker))
          actor.continue(
            State(..state, turn: Starting(worker, monitor, True, started_us)),
          )
        }
        Streaming(worker, _, cancel, _, _, _, _) -> {
          process.send(cancel, Nil)
          process.send(reply, Some(worker))
          actor.continue(state)
        }
      }
    }

    AttachTarget(name, exec, reply) -> {
      handle_roster_change(state, RosterAttach(name), exec, reply)
    }

    DetachTarget(name, reply) -> {
      handle_roster_change(state, RosterDetach(name), None, reply)
    }

    RouteEnv(target, reply) -> {
      process.send(reply, route_env(state, target))
      actor.continue(state)
    }

    Snapshot(reply) -> {
      process.send(reply, state.transcript)
      actor.continue(state)
    }

    Describe(reply) -> {
      process.send(reply, current_status(state))
      actor.continue(state)
    }

    Inspect(reply) -> {
      process.send(
        reply,
        ThreadInspect(
          status: current_status(state),
          transcript: state.transcript,
          live_turn: state.turn_view,
          usage: state.usage,
          compacting: is_manual_compacting(state.compaction),
        ),
      )
      actor.continue(state)
    }

    TurnStarted(worker, cancel) ->
      case state.turn {
        Starting(candidate, monitor, stop_requested, started_us)
          if candidate == worker
        -> {
          case stop_requested {
            True -> process.send(cancel, Nil)
            False -> Nil
          }
          actor.continue(
            State(
              ..state,
              turn: Streaming(worker, monitor, cancel, "", 0, started_us, None),
            ),
          )
        }
        _ -> actor.continue(state)
      }

    WorkerEvent(worker, event) ->
      case state.turn, event {
        Streaming(candidate, monitor, cancel, acc, deltas, started_us, first),
          loop.StreamEvent(openai.TokenDelta(text))
          if candidate == worker
        -> {
          emit(state, Token(text))
          actor.continue(
            State(
              ..state,
              turn: Streaming(
                candidate,
                monitor,
                cancel,
                acc <> text,
                deltas + 1,
                started_us,
                case first {
                  Some(_) -> first
                  None -> Some(timing.now_us())
                },
              ),
              turn_view: option.map(state.turn_view, fn(live) {
                LiveTurn(..live, text: live.text <> text)
              }),
            ),
          )
        }

        // Reasoning is forwarded to subscribers only — it is display
        // state that never joins the turn's committed text accounting
        // (chars/deltas keep counting content, like the metrics do). The
        // first reasoning delta still starts the turn's TTFT clock:
        // reasoning models lead with it, so the displayed TTFT must
        // match the stream stats (send → first reasoning/content/tool
        // delta) instead of waiting for a content token that a
        // reasoning-only turn never produces.
        Streaming(candidate, monitor, cancel, acc, deltas, started_us, first),
          loop.StreamEvent(openai.ReasoningDelta(text))
          if candidate == worker
        -> {
          emit(state, Reasoning(text))
          actor.continue(
            State(
              ..state,
              turn: Streaming(
                candidate,
                monitor,
                cancel,
                acc,
                deltas,
                started_us,
                case first {
                  Some(_) -> first
                  None -> Some(timing.now_us())
                },
              ),
              turn_view: option.map(state.turn_view, fn(live) {
                LiveTurn(..live, reasoning: live.reasoning <> text)
              }),
            ),
          )
        }

        Streaming(candidate, ..),
          loop.StreamEvent(openai.ToolCallDelta(index, id, name, fragment))
          if candidate == worker
        -> {
          emit(state, ToolCallDelta(index, id, name, fragment))
          actor.continue(state)
        }

        Streaming(candidate, ..),
          loop.ToolCallAssembled(id, name, arguments, flushed_at)
          if candidate == worker
        -> {
          // The worker's own flush stamp rides the loop event: the round's
          // assistant message was appended (and its text committed) at
          // that instant, so subscribers can timestamp the text and the
          // mirror can record the AUTHORITATIVE value instead of a local
          // clock read. (Worker-origin events always carry Some — the loop
          // stamps every append — but `stamp_opt` keeps the mirror honest
          // for the None case without an assert.)
          emit(state, ToolCallAssembled(id, name, arguments, flushed_at))
          actor.continue(
            State(
              ..state,
              turn_view: option.map(state.turn_view, fn(live) {
                // The worker's own flush stamp: the round's message was
                // appended (and its text committed) at that instant, and
                // EVERY mirror half of the round — the text the loop
                // flushed and the calls — carries it, so a mid-turn join
                // renders the same timestamp a post-commit replay will.
                // (Worker-origin events always stamp; stamp_opt keeps the
                // mirror honest without an assert.)
                // The pending iteration text flushes FIRST, as its own
                // message carrying the same stamp, consuming the
                // iteration's reasoning — the mirror's twin of
                // `append_calls` attaching reasoning to the text-bearing
                // message. When no text streamed, the reasoning rides the
                // first call's message instead, exactly as before.
                let live = case live.text {
                  "" -> live
                  text ->
                    LiveTurn(
                      view: transcript.append_assistant_with_reasoning(
                        live.view,
                        text,
                        reasoning: case live.reasoning {
                          "" -> None
                          r -> Some(r)
                        },
                      )
                        |> transcript.stamp_opt(flushed_at),
                      text: "",
                      reasoning: "",
                    )
                }
                let #(view, reasoning) = case live.reasoning {
                  "" -> #(
                    transcript.append_assistant_tool_call(
                      live.view,
                      id: id,
                      name: name,
                      arguments: arguments,
                    )
                      |> transcript.stamp_opt(flushed_at),
                    "",
                  )
                  r -> #(
                    transcript.append_assistant_tool_calls(
                      live.view,
                      text: None,
                      calls: [#(id, name, arguments)],
                      reasoning: Some(r),
                    )
                      |> transcript.stamp_opt(flushed_at),
                    "",
                  )
                }
                LiveTurn(..live, view: view, reasoning: reasoning)
              }),
            ),
          )
        }

        Streaming(candidate, ..),
          loop.ToolResultEvent(call_id, name, ok, content)
          if candidate == worker
        -> {
          emit(state, ToolResult(call_id, name, ok, content))
          actor.continue(
            State(
              ..state,
              turn_view: option.map(state.turn_view, fn(live) {
                LiveTurn(
                  ..live,
                  view: transcript.append_tool_result(
                      live.view,
                      tool_call_id: call_id,
                      content: content,
                      ok: ok,
                    )
                    |> transcript.stamp(timing.wall_now_s()),
                )
              }),
            ),
          )
        }

        Streaming(candidate, ..), loop.LoopStatus(iteration, max, phase)
          if candidate == worker
        -> {
          emit(state, LoopStatus(iteration, max, phase))
          let turn_view = case phase {
            // New iteration: the loop reset its accumulator cells, so the
            // mirror's per-iteration text/reasoning restart too.
            "request" ->
              option.map(state.turn_view, fn(live) {
                LiveTurn(..live, text: "", reasoning: "")
              })
            // Tool phase: the loop appends the iteration's assistant
            // message (text + calls + reasoning, stamped at append) right
            // after this event, then executes. The mirror's text half is
            // NOT flushed here — the worker's stamp does not exist yet —
            // it flushes with the loop's own flush stamp on the round's
            // first ToolCallAssembled event instead (see that arm).
            "tools" -> state.turn_view
            _ -> state.turn_view
          }
          actor.continue(State(..state, turn_view: turn_view))
        }

        // Usage rides on the outcome's stats; raw usage events need no
        // thread-level handling. Stale worker events are ignored.
        _, _ -> actor.continue(state)
      }

    WorkerDone(worker, outcome) -> {
      let is_current = case state.turn {
        Starting(candidate, ..) | Streaming(candidate, ..) ->
          candidate == worker
        Idle -> False
      }
      case is_current {
        False -> actor.continue(state)
        True -> {
          case state.turn {
            Starting(_, monitor, _, _) | Streaming(_, monitor, ..) ->
              process.demonitor_process(monitor)
            Idle -> Nil
          }
          // Terminal-outcome logging. The failure reasons here are already
          // user-visible (the TurnFailed event carries them into the chat
          // log), but a turn watched by nobody left no server-side trace;
          // same for the decode-error counts, which were folded across
          // rounds and then dropped. `format_value` in nexus/support/log quotes and
          // escapes model-derived reason text, so the line stays logfmt.
          case outcome {
            StreamDone(stats, _) if stats.decode_errors > 0 ->
              log.warn("thread", "stream completed with decode errors", [
                log.str("thread_id", state.id),
                log.int("decode_errors", stats.decode_errors),
                log.int("events_parsed", stats.events_parsed),
              ])
            StreamGuard(max_iterations, _, _) ->
              log.warn("thread", "iteration guard tripped", [
                log.str("thread_id", state.id),
                log.int("rounds", max_iterations),
              ])
            StreamErrored(reason) ->
              log.warn("thread", "turn failed", [
                log.str("thread_id", state.id),
                log.str("reason", reason),
              ])
            StreamDone(_, _) | StreamStopped(_, _) -> Nil
          }
          let #(tr, event, sample, turn_usage, exact_for_usage) =
            finish_outcome(state.turn, state.transcript, outcome)
          // Done/stopped/guard outcomes install the worker's extended
          // transcript (a commit); only a pure error leaves it untouched.
          let committed = case outcome {
            StreamErrored(_) -> False
            _ -> True
          }
          let _ = case committed {
            True -> state.commit_hook(tr)
            False -> Nil
          }
          // Even when the model request fails (`StreamErrored`), the user
          // message appended in `start_send_turn` stays committed in `tr`
          // (and Postgres) so retries preserve the prefix. Recomputing usage
          // on every outcome (`turn_usage = None` on error → calibrated byte
          // estimate) keeps the pill, `/state`, and `last_context_tokens`
          // accurate across failed sends too. Broadcast UsageUpdated BEFORE
          // the terminal event so subscribers see the updated context count
          // when TurnDone/TurnStopped/TurnFailed lands and any post-turn
          // events (queued roster lines, MetaUpdated) follow strictly after.
          let next_usage =
            update_usage(
              state.usage,
              tr,
              state.base_opts,
              turn_usage,
              exact_for_usage,
            )
          let _ = state.usage_hook(next_usage.tokens)
          emit(state, UsageUpdated(next_usage))
          // Phase 3 reactive overflow recovery (§6.4): a context-length
          // HTTP 400 arms ONE emergency compaction per `Send` and retries
          // the turn on the compacted window. The original `TurnFailed` is
          // suppressed while recovery is armed and surfaces only when
          // recovery fails, is cancelled (a racing `Send` supersedes it),
          // or its worker dies. Unmatched 400s are logged so operators can
          // extend `compaction.is_overflow_error` from evidence.
          // A turn that already EXECUTED tool rounds must not be retried
          // (CodeRabbit PR review): the loop's error path commits nothing,
          // so a retry re-sends from the user message and the model can
          // re-issue side-effecting calls (a `bot_message` delivered
          // twice). The turn mirror is the honest signal: it is the
          // send-time transcript plus every round the worker appended,
          // while an errored turn's `tr` is still the send-time transcript
          // — longer mirror means rounds ran.
          let turn_had_activity = case state.turn_view {
            Some(live) -> transcript.length(live.view) > transcript.length(tr)
            None -> False
          }
          let overflow_reason = case event, state.overflow_recoveries {
            TurnFailed(reason, _), recoveries ->
              case
                recoveries < 1
                && !turn_had_activity
                && compaction.is_overflow_error(reason)
              {
                True -> Some(reason)
                False -> {
                  case compaction.is_unmatched_400(reason) {
                    True ->
                      log.warn("thread", "unmatched http 400 on model request", [
                        log.str("reason", reason),
                      ])
                    False -> Nil
                  }
                  None
                }
              }
            _, _ -> None
          }
          case overflow_reason {
            Some(_) -> Nil
            None -> emit(state, event)
          }
          let state =
            State(
              ..state,
              transcript: tr,
              turn: Idle,
              // The turn is over — committed (the real transcript now
              // carries everything) or failed (nothing committed, so the
              // mirror must not leak into the next turn's replay).
              turn_view: None,
              metrics: push_metric(state.metrics, sample),
              usage: next_usage,
              last_commit_s: case committed {
                True -> timing.wall_now_s()
                False -> state.last_commit_s
              },
              overflow_recoveries: case overflow_reason {
                Some(_) -> state.overflow_recoveries + 1
                None -> state.overflow_recoveries
              },
              overflow_reason: overflow_reason,
            )
          // The utility trigger (utility-titles plan §4.2): the turn
          // committed → maybe arm the title-branch debounce. A failed turn
          // (nothing committed) never triggers it. Queued roster changes
          // (environments plan Phase 2a) drain FIRST — they must land
          // after the worker's transcript installs and before the next
          // request is built, and the utility arm reads commit state.
          actor.continue(case overflow_reason {
            Some(_) ->
              // Queued roster rows and deferred toolset swaps drain first
              // (after terminal usage accounting above), then the recovery
              // worker spawns on the drained snapshot.
              arm_overflow_compaction(
                state
                |> drain_pending_toolset
                |> drain_pending_roster,
              )
            None ->
              // The auto-compaction trigger (Phase 3): a committed turn
              // over threshold arms the post-turn debounce behind the
              // utility arm (§6.2 serialization — the utility side call
              // wins the slot, the compaction trigger is owed if blocked).
              arm_compaction(
                arm_utility(
                  state
                    |> drain_pending_toolset
                    |> drain_pending_roster,
                  committed,
                ),
                committed,
              )
          })
        }
      }
    }

    UtilityStart ->
      // The debounce fired. Every condition is re-checked at fire time, so
      // a stale or racing timer is simply dropped. When the ONLY blocker is
      // a turn in flight, mark a trigger OWED instead: the side call must
      // not queue behind a turn (serialized backends), and the owed trigger
      // is delivered when the turn ends — even a turn that then FAILS (a
      // failed turn re-arms nothing itself), so the already-committed first
      // exchange is never stranded untitled. Deliberately NOT a timer
      // re-arm: with NEXUS_UTILITY_DELAY_MS = 0 that would busy-loop for
      // the whole turn.
      case
        state.turn,
        state.compaction,
        state.utility,
        state.utility_attempted,
        state.cfg.utility_enabled,
        transcript.length(state.transcript) >= 3
      {
        Idle, CompactIdle, UtilityIdle, False, True, True -> {
          // Unlinked worker (mirror of the turn worker): holds the
          // committed transcript snapshot — an immutable value, and the
          // branch (Y + reply B) never enters the thread's transcript,
          // structurally unable to change a request byte — and creates its
          // own cancel subject (stream_with_cancel ownership rule). The
          // WORKER applies the title through the registry ask (the actor
          // never blocks), then reports the outcome.
          let snapshot = state.transcript
          // The instruction variant is fixed at spawn time: below the
          // pass cap the model may reply PASS; after it the forced
          // instruction applies and a PASS reply comes back as a failure.
          let allow_pass = state.utility_passes < max_utility_passes
          let self = state.self
          let endpoint = state.endpoint
          let utility_runner = state.utility_runner
          let utility_apply = state.utility_apply
          let worker =
            process.spawn_unlinked(fn() {
              let cancel = process.new_subject()
              let pid = process.self()
              process.send(self, UtilityStarted(pid, cancel))
              let result = case
                utility_runner(endpoint, snapshot, cancel, allow_pass)
              {
                // A PASS counts only on an attempt that offered it: under
                // the forced instruction the attempt cannot defer again,
                // so a PASS reply is an unusable title — a failure that
                // spends the once-flag. (The parser already rejects it;
                // this guard pins the invariant at the actor boundary
                // too, so no runner can smuggle an endless postpone
                // through.)
                Ok(utility.Pass) ->
                  case allow_pass {
                    True -> UtilityPassed
                    False -> {
                      // Defensive double-guard (see above): the model
                      // replied PASS despite the forced instruction.
                      log.warn("thread", "utility attempt failed", [
                        log.str("thread_id", state.id),
                        log.str("reason", "PASS under the forced instruction"),
                      ])
                      UtilityFailed
                    }
                  }
                Ok(utility.Title(title, tags)) ->
                  case utility_apply(title, tags) {
                    Ok(meta) -> UtilityApplied(meta.title, meta.tags)
                    Error(Nil) -> {
                      log.warn("thread", "utility apply failed", [
                        log.str("thread_id", state.id),
                      ])
                      UtilityFailed
                    }
                  }
                Error(reason) -> {
                  // The once-flag silently spent a failed attempt until
                  // now — the reason (decode error, tool-call reply,
                  // unusable title) never left the worker. A cancel is a
                  // normal Send race, not a failure: debug, not warn.
                  case reason == utility.cancelled_reason {
                    True ->
                      log.debug("thread", "utility attempt cancelled", [
                        log.str("thread_id", state.id),
                      ])
                    False ->
                      log.warn("thread", "utility attempt failed", [
                        log.str("thread_id", state.id),
                        log.str("reason", reason),
                      ])
                  }
                  UtilityFailed
                }
              }
              process.send(self, UtilityDone(pid, result))
            })
          let monitor = process.monitor(worker)
          actor.continue(
            State(
              ..state,
              utility: UtilityStarting(worker, monitor, False),
              utility_pending: False,
            ),
          )
        }
        _, _, UtilityIdle, False, True, True ->
          actor.continue(State(..state, utility_pending: True))
        // Genuinely terminal (attempt in flight, flag consumed, feature
        // off): drop, and with it any owed trigger that can no longer
        // matter.
        _, _, _, _, _, _ ->
          actor.continue(State(..state, utility_pending: False))
      }

    UtilityStarted(worker, cancel) ->
      case state.utility {
        UtilityStarting(pid, monitor, cancelled) if pid == worker -> {
          // A Send raced the handshake: cancel immediately, exactly like a
          // turn's stop_requested.
          case cancelled {
            True -> process.send(cancel, Nil)
            False -> Nil
          }
          actor.continue(
            State(
              ..state,
              utility: UtilityRunning(worker, monitor, cancel, cancelled),
            ),
          )
        }
        _ -> actor.continue(state)
      }

    UtilityDone(worker, result) ->
      case state.utility {
        UtilityStarting(pid, monitor, cancelled) if pid == worker ->
          finish_utility(state, monitor, cancelled, result)
        UtilityRunning(pid, monitor, _, cancelled) if pid == worker ->
          finish_utility(state, monitor, cancelled, result)
        _ -> actor.continue(state)
      }

    CompactionDebounce ->
      // The auto-compaction debounce fired (Phase 3). Every condition is
      // re-checked here, so a stale or racing timer is simply dropped. A
      // turn or the utility side call owning the request slot (`-np 1`
      // fairness) converts to an owed trigger instead of queueing.
      case state.cfg.compaction_enabled {
        False -> actor.continue(State(..state, compaction_pending: False))
        True -> {
          let len = transcript.length(state.transcript)
          let armed =
            compaction.should_auto_compact(
              state.cfg.compaction_threshold_pct,
              state.cfg.compaction_max_tokens,
              state.usage.tokens,
              state.usage.context_window,
            )
            && state.compaction_failed_at_len != Some(len)
          case state.turn, state.utility, state.compaction, armed {
            Idle, UtilityIdle, CompactIdle, True -> {
              let keep_tail =
                compaction.active_keep_tail_tokens(
                  state.cfg.compaction_keep_tail_pct,
                  state.cfg.compaction_max_tokens,
                  state.usage.context_window,
                  state.usage.tokens,
                )
              case
                compaction.pick_cutoff(
                  state.transcript,
                  keep_tail,
                  state.usage.context_window,
                  state.usage.bytes_per_token,
                )
              {
                Ok(cutoff_index) ->
                  actor.continue(spawn_compaction_worker(
                    state,
                    transcript.AutoCompact,
                    cutoff_index,
                    None,
                  ))
                // Over threshold but nothing safely cuttable yet (e.g. one
                // giant exchange): drop the trigger; the next commit
                // re-arms it.
                Error(_) ->
                  actor.continue(State(..state, compaction_pending: False))
              }
            }
            // A turn or the utility side call owns the request slot, or a
            // compaction is already running: owe the trigger — the owner's
            // completion point (`WorkerDone` / `finish_utility` /
            // `finish_compaction`) re-delivers through `arm_compaction`,
            // which re-checks the threshold against post-activity usage.
            _, _, _, True ->
              actor.continue(State(..state, compaction_pending: True))
            _, _, _, False ->
              actor.continue(State(..state, compaction_pending: False))
          }
        }
      }

    CompactStarted(worker, cancel) ->
      case state.compaction {
        CompactStarting(pid, monitor, trigger, cancelled, base_len)
          if pid == worker
        -> {
          // Stop raced the spawn → handshake window: signal cancel at once.
          case cancelled {
            True -> process.send(cancel, Nil)
            False -> Nil
          }
          actor.continue(
            State(
              ..state,
              compaction: CompactRunning(
                worker,
                monitor,
                cancel,
                trigger,
                cancelled,
                base_len,
              ),
            ),
          )
        }
        _ -> actor.continue(state)
      }

    CompactDone(worker, cutoff_index, focus, before_tokens, result) ->
      case state.compaction {
        CompactStarting(pid, monitor, trigger, cancelled, base_len)
          if pid == worker
        ->
          finish_compaction(
            state,
            monitor,
            trigger,
            cancelled,
            base_len,
            cutoff_index,
            focus,
            before_tokens,
            result,
          )
        CompactRunning(pid, monitor, _, trigger, cancelled, base_len)
          if pid == worker
        ->
          finish_compaction(
            state,
            monitor,
            trigger,
            cancelled,
            base_len,
            cutoff_index,
            focus,
            before_tokens,
            result,
          )
        _ -> actor.continue(state)
      }

    WorkerDown(worker) -> {
      // Every monitored process funnels here (the selector maps all
      // ProcessDowns), not just turn workers: a subscriber runtime that
      // died with its socket prunes its fan-out entry. Without this,
      // stale subjects accumulate per historical connection — sends to
      // them are silent no-ops, but the list would grow unboundedly.
      // Their owner monitors are spent; demonitor them on the way out.
      let #(kept, dead) =
        dict.to_list(state.subs)
        |> list.partition(fn(entry) {
          case process.subject_owner(entry.0) {
            Ok(owner) -> owner != worker
            Error(_) -> True
          }
        })
      list.each(dead, fn(entry) {
        case entry.1.monitor {
          Some(monitor) -> process.demonitor_process(monitor)
          None -> Nil
        }
      })
      let state = State(..state, subs: dict.from_list(kept))
      // An attached environment's execution plane whose owner died
      // (environments plan Phase 2b-2): the node is gone. Drop the
      // routing entry and detach the target through the SAME queueing
      // rules as an explicit `DetachTarget` — the roster line may land
      // behind the in-flight turn, routing stops immediately, and an
      // in-flight CALL to the dead node answers through the caller's
      // executor-side monitor (an ordinary failed tool result). A
      // queued mid-turn attach followed by the node's death needs no
      // special case: the pending FIFO applies the attach line, then
      // this detach queues after it — the honest sequence.
      let dead_targets =
        dict.to_list(state.env_execs)
        |> list.filter_map(fn(entry) {
          case entry.1.exec.pid == worker {
            True -> Ok(entry.0)
            False -> Error(Nil)
          }
        })
      let state =
        list.fold(dead_targets, state, fn(state, name) {
          let #(state, _verdict) =
            accept_roster_change(state, RosterDetach(name), None)
          state
        })
      let is_current = case state.turn {
        Starting(candidate, ..) | Streaming(candidate, ..) ->
          candidate == worker
        Idle -> False
      }
      // A crashed UTILITY worker is best-effort: reset the side-call state
      // WITHOUT consuming `utility_attempted` (a crash must not eat the
      // thread's only attempt) — and deliver any trigger already recorded
      // as owed right here: the slot is idle again, and waiting for the
      // next turn-commit point would strand the retry when no further turn
      // ever commits.
      case state.utility, state.compaction {
        UtilityStarting(pid, _, _), _
        | UtilityRunning(pid, _, _, _), _
          if pid == worker
        -> {
          let state = State(..state, utility: UtilityIdle)
          actor.continue(arm_compaction(arm_utility(state, False), False))
        }
        _, CompactStarting(pid, _, trigger, cancelled, _)
        | _, CompactRunning(pid, _, _, trigger, cancelled, _)
          if pid == worker
        -> {
          let reason = case cancelled {
            True -> "cancelled"
            False -> "compaction worker exited unexpectedly"
          }
          case cancelled {
            False ->
              log.error("thread", "compaction worker exited unexpectedly", [
                log.str("thread_id", state.id),
              ])
            True -> Nil
          }
          emit(state, CompactionFinished(trigger, Some(reason)))
          // The crash teardown is exactly `finish_compaction_failure`
          // (backoff when not cancelled, suppressed-overflow surfacing,
          // slot reset + drain + both side-call re-arms) — delegate so the
          // two paths cannot drift.
          actor.continue(finish_compaction_failure(state, trigger, cancelled))
        }
        _, _ ->
          case is_current {
            False -> actor.continue(state)
            True -> {
              // The user message appended in `start_send_turn` remains
              // committed in `state.transcript`; refresh the estimated usage
              // so a worker crash never leaves the pill or `/state` stale.
              let next_usage =
                update_usage(
                  state.usage,
                  state.transcript,
                  state.base_opts,
                  None,
                  False,
                )
              let _ = state.usage_hook(next_usage.tokens)
              emit(state, UsageUpdated(next_usage))
              // A worker crash is a bug (the loop is expected to return a
              // failure), not an ordinary model error: error level, not warn.
              log.error("thread", "turn worker exited unexpectedly", [
                log.str("thread_id", state.id),
              ])
              emit(state, TurnFailed("turn worker exited unexpectedly", None))
              let state =
                State(
                  ..state,
                  turn: Idle,
                  // The worker died mid-turn: nothing further will be
                  // mirrored, and the turn committed nothing — drop the
                  // mirror so the next turn's replay starts clean.
                  turn_view: None,
                  usage: next_usage,
                  metrics: push_metric(
                    state.metrics,
                    MetricSample(
                      outcome: Failed,
                      ttft_ms: None,
                      duration_ms: turn_duration_ms(state.turn),
                      token_deltas: turn_deltas(state.turn),
                      prompt_tokens: None,
                      cached_tokens: None,
                      stopped_chars: None,
                      failure_reason: Some("turn worker exited unexpectedly"),
                    ),
                  ),
                )
                // Queued toolset swaps and roster changes drain here too
                // (`WorkerDone` is unreachable after a worker crash).
                |> drain_pending_toolset
                |> drain_pending_roster
              // A crashed turn committed nothing, but an auto-compaction
              // trigger owed from before the turn (finish_utility delivery)
              // must not be stranded: re-deliver it — usage was just
              // refreshed above.
              actor.continue(arm_compaction(state, False))
            }
          }
      }
    }

    MonitorNoise -> actor.continue(state)
  }
}

/// The Send arm's turn path, extracted so the archived-channel refusal can
/// sit in front of it (bot-channels plan, #123). The ONE turn-machine
/// path, unchanged: cancel any utility side call, then append + commit +
/// spawn the worker, or answer Busy.
fn start_send_turn(
  state: State,
  text: String,
  author: Option(String),
  depth: Int,
  reply: Subject(SendResult),
) -> actor.Next(State, Msg) {
  // Foreground manual compaction blocks Send with Busy: the user explicitly
  // asked to compact before continuing (context-compaction plan §6.2).
  case is_manual_compacting(state.compaction) {
    True -> {
      process.send(reply, Busy)
      actor.continue(state)
    }
    False -> {
      // A utility side-call in flight never blocks a send: cancel it and
      // proceed normally — the thread must never report `Busy` because of
      // a side call (required fairness on serialized backends: the side
      // call would otherwise queue the user's turn behind it). The
      // cancelled attempt does not consume `utility_attempted`; the next
      // turn-commit point re-arms the debounce.
      let state = cancel_utility(state)
      // Phase 3: an AUTO or OVERFLOW compaction in flight is equally
      // invisible (§6.2) — cancel it immediately and proceed; the turn's
      // own commit point re-arms it if still over threshold. (A MANUAL
      // compaction was refused `Busy` above.) A Send racing overflow
      // recovery supersedes the suppressed retry: the new message is the
      // user's intent.
      let state = cancel_auto_compaction(state)
      case state.turn {
        Idle -> {
          // A fresh human Send supersedes any in-flight overflow recovery
          // (§6.4) — but ONLY an ACCEPTED Send: a `Busy` reply below must
          // leave the in-flight turn's recovery allowance intact, or a
          // second overflow on the same turn would arm a second recovery.
          // The suppressed original failure surfaces HERE: the racing
          // Send cancels the recovery worker above, whose cancelled
          // completion would otherwise find the marker already cleared and
          // never emit it — leaving the overflowing message with no reply
          // and no terminal event at all. Emission is safe at this point:
          // the old turn is over (its WorkerDone set the marker) and the
          // new one has not started. The new turn then gets its own
          // single-recovery allowance.
          let state = case state.overflow_reason {
            Some(reason) -> {
              emit(state, TurnFailed(reason, None))
              State(..state, overflow_reason: None)
            }
            None -> state
          }
          let state = State(..state, overflow_recoveries: 0)
          // One stamp for the append AND the echo broadcast, so the
          // sender's bubble and every other tab's (and a reload's replay)
          // render the same wall-clock age for the same message. The
          // origin mark rides immediately after (same call-after-append
          // rule): display-only provenance, never a request byte. An
          // authored send must mark BEFORE the mirror is built from `tr`,
          // so a mid-turn join replays the author like the live echo.
          let stamped = timing.wall_now_s()
          let tr =
            state.transcript
            |> transcript.append_user(text)
            |> transcript.mark_origin(author, depth)
            |> transcript.stamp(stamped)
          // The echo's author is READ BACK from the sidecar the mark just
          // populated — the same read side every replay uses — so live and
          // persisted display metadata agree by construction: an author
          // mark_origin dropped (e.g. Some("")) is absent here too, never
          // Some("") live but None on replay. One source, one shape.
          emit(
            state,
            UserEcho(
              text,
              Some(stamped),
              transcript.origin_at(tr, transcript.length(tr) - 1)
                |> option.map(fn(origin) { origin.author }),
            ),
          )
          let self = state.self
          let runner = state.runner
          let endpoint = state.endpoint
          let worker =
            process.spawn_unlinked(fn() {
              let cancel = process.new_subject()
              let pid = process.self()
              process.send(self, TurnStarted(pid, cancel))
              let on_event = fn(event) {
                process.send(self, WorkerEvent(pid, event))
              }
              // The runner is the registry-built bundle's turn fn —
              // wrapped per thread with the delivery identity on bot
              // threads (bots P3c) and the environment handle on
              // env-carrying threads (environments Phase 1), both of
              // which ignore these arguments and build their own
              // contexts from the thread's frozen values.
              let outcome =
                runner(
                  endpoint,
                  tr,
                  cancel,
                  None,
                  None,
                  tool_provider.empty_call_context(),
                  None,
                  on_event,
                )
              process.send(self, WorkerDone(pid, outcome))
            })
          let monitor = process.monitor(worker)
          process.send(reply, Sent)
          // Write-behind: hand the committed transcript to the store's
          // lane (a plain send — never blocks the actor).
          let _ = state.commit_hook(tr)
          actor.continue(
            State(
              ..state,
              transcript: tr,
              turn: Starting(worker, monitor, False, timing.now_us()),
              // The mirror starts from the send-time transcript (user
              // message included): a mid-turn join replays it while the
              // worker streams the reply.
              turn_view: Some(LiveTurn(tr, "", "")),
              // The user message is committed the moment it is appended
              // (even a failed turn keeps it), so activity starts here.
              last_commit_s: timing.wall_now_s(),
            ),
          )
        }
        Streaming(..) | Starting(..) -> {
          process.send(reply, Busy)
          actor.continue(state)
        }
      }
    }
  }
}

/// Fan one payload out to every subscriber, stamped with this thread's
/// id AND each subscriber's current visit generation — the two
/// subscriber-side filter keys (see `ThreadEvent`).
fn emit(state: State, kind: EventKind) -> Nil {
  dict.each(state.subs, fn(sub, subscriber) {
    process.send(sub, ThreadEvent(state.id, subscriber.visit, kind))
  })
}

// ---------------------------------------------------------------------------
// Roster attach/detach (environments plan Phase 2a)
// ---------------------------------------------------------------------------

/// Compute the roster a change produces, or the loud refusal. Pure:
/// `workspace` is validated as reserved by `workspace.valid_target_name`; an
/// attach is refused when the name is already live; a detach is refused
/// when it is not (and `workspace` is never detachable — it is the
/// thread's own environment and always attached). Names-only for now.
fn compute_roster(
  roster: List(String),
  change: RosterChange,
) -> Result(List(String), String) {
  case change {
    RosterAttach(name) -> {
      use Nil <- result.try(workspace.valid_target_name(name))
      case list.contains(roster, name) {
        True -> Error("target \"" <> name <> "\" is already attached")
        False -> Ok(list.append(roster, [name]))
      }
    }
    RosterDetach(name) -> {
      case name {
        "workspace" -> Error("target 'workspace' cannot be detached")
        _ ->
          case list.contains(roster, name) {
            True -> Ok(list.filter(roster, fn(x) { x != name }))
            False -> Error("target \"" <> name <> "\" is not attached")
          }
      }
    }
  }
}

/// The tail roster line appended on every successful attach/detach: a
/// terse system-author status row naming the CURRENT full list. It is a
/// committed transcript row (replayed and persisted like any message),
/// emitted live as a `UserEcho` so clients render it without reload, and
/// never triggers a turn.
fn apply_roster_change(
  state: State,
  change: RosterChange,
  new_roster: List(String),
) -> State {
  let stamped = timing.wall_now_s()
  let text = case change {
    RosterAttach(_) -> workspace.roster_attach_text("", new_roster)
    RosterDetach(_) -> workspace.roster_detach_text("", new_roster)
  }
  let tr =
    state.transcript
    |> transcript.append_user(text)
    |> transcript.mark_origin(Some("system"), 0)
    |> transcript.stamp(stamped)
  emit(state, UserEcho(text, Some(stamped), Some("system")))
  let _ = state.commit_hook(tr)
  State(..state, roster: new_roster, transcript: tr, last_commit_s: stamped)
}

/// One execution-map entry: the attached node's plane plus the owner
/// monitor taken at registration (demonitored on an explicit detach;
/// a DOWN spends it — the flush variant makes the spent case harmless).
type ExecEntry {
  ExecEntry(exec: EnvExec, monitor: Monitor)
}

/// Replace `name`'s execution plane with a fresh connection's
/// (Phase 2b-3, reconnect-replace): the old entry's monitor is spent
/// and the old adapter KILLED — its linked socket dies with it, and its
/// in-flight calls answer through the executor-side monitor as
/// ordinary tool errors. The stale DOWN is inert for the map: the
/// `WorkerDown` scan matches entries by pid, and the entry now carries
/// the new one. A name with no live entry (a queued-attach leftover, or
/// a name-only attach) simply registers.
/// Register an execution plane under `name` (environments plan
/// 2b-2). The monitor's DOWN funnels to `WorkerDown`, which scans this
/// map for the dead pid, drops the entry, and detaches the target —
/// the fail-fast answer for a node that dies mid-call comes from the
/// CALLER's executor-side monitor (`tool_provider.run_remote`), this
/// one keeps the MAP honest.
fn register_exec(state: State, name: String, exec: EnvExec) -> State {
  let monitor = process.monitor(exec.pid)
  State(
    ..state,
    env_execs: dict.insert(state.env_execs, name, ExecEntry(exec, monitor)),
  )
}

/// Drop `name`'s execution entry (explicit detach or a refused map
/// repair). Routing stops NOW — the roster line may still queue behind
/// an in-flight turn. An absent name is a no-op.
fn drop_exec(state: State, name: String) -> State {
  case dict.get(state.env_execs, name) {
    Ok(entry) -> {
      process.demonitor_process(entry.monitor)
      State(..state, env_execs: dict.delete(state.env_execs, name))
    }
    Error(_) -> state
  }
}

fn replace_exec(state: State, name: String, plane: EnvExec) -> State {
  case dict.get(state.env_execs, name) {
    Ok(entry) -> {
      process.demonitor_process(entry.monitor)
      case entry.exec.pid == plane.pid {
        False -> process.kill(entry.exec.pid)
        True -> Nil
      }
      register_exec(state, name, plane)
    }
    Error(_) -> register_exec(state, name, plane)
  }
}

/// Resolve a non-workspace target for the per-turn worker's routing
/// ask: `Ok` when a live execution entry exists, else the honest
/// three-shape error (attached but its node is not connected /
/// not attached, naming the EFFECTIVE roster — live plus the queued
/// changes the pending queue makes imminent, so a mid-turn attach's
/// already-routable name is listed and a mid-turn detach's stopped
/// target is not, CodeRabbit review). Pure lookup — the reply never
/// blocks on a call in flight.
fn route_env(state: State, target: String) -> Result(EnvExec, String) {
  let roster = preview_roster(state)
  case dict.get(state.env_execs, target) {
    Ok(entry) -> Ok(entry.exec)
    Error(_) ->
      case list.contains(roster, target) {
        True ->
          Error(
            "target \""
            <> target
            <> "\" is attached but not routable (its node is not connected)",
          )
        False ->
          Error(
            "target \""
            <> target
            <> "\" is not attached. attached targets: "
            <> string.join(roster, ", "),
          )
      }
  }
}

/// The roster the PENDING queue makes effective: the live list plus
/// the queued changes folded in arrival order (each already validated
/// at enqueue against this same fold, so it succeeds; an impossible
/// `Error` keeps the last good list). The VALIDATION baseline of
/// `accept_roster_change` and the WORDING baseline of `route_env` —
/// the effective list, not the turn-frozen one.
fn preview_roster(state: State) -> List(String) {
  list.fold(state.pending_roster, state.roster, fn(acc, queued) {
    case compute_roster(acc, queued) {
      Ok(next) -> next
      Error(_) -> acc
    }
  })
}

/// Accept ONE roster change: validate against the CURRENT roster (or,
/// mid-turn, against the roster the already-queued changes will
/// produce), run the change's EXECUTION-plane side effect (which lands
/// immediately — idle or mid-turn alike, routing is not transcript
/// state), then either apply the roster line immediately (idle) or
/// enqueue it for `WorkerDone`. The returned verdict is `Error` on
/// refusal (nothing changed), `Ok(Nil)` on accept; the caller decides
/// whether a reply subject hears it.
///
/// Replace-on-reconnect (Phase 2b-3): an attach CARRYING an execution
/// plane whose name is already in the effective roster is a
/// RECONNECTION, not a duplicate — the new connection's plane replaces
/// the old one's immediately (the old adapter is killed; its linked
/// socket dies with it), and NO roster line lands: the attached list is
/// unchanged and the model's tail context already names the target. A
/// name-only attach of a live name still refuses (the Phase 2a rule,
/// pinned by tests).
fn accept_roster_change(
  state: State,
  change: RosterChange,
  exec: Option(EnvExec),
) -> #(State, Result(Nil, String)) {
  // The preview roster the change would act against: mid-turn, the
  // already-queued changes apply first (the live roster is frozen for
  // the turn's duration), so validation sees the SAME list the drain
  // will — no duplicate attach or double detach can squeeze through.
  let preview = preview_roster(state)
  case change, exec {
    RosterAttach(name), Some(plane) ->
      case list.contains(preview, name) {
        True -> #(replace_exec(state, name, plane), Ok(Nil))
        False -> accept_fresh_roster_change(state, change, exec, preview)
      }
    _, _ -> accept_fresh_roster_change(state, change, exec, preview)
  }
}

/// The pre-2b-3 path: a change against a roster that does not yet
/// carry the attach's name (or any detach).
fn accept_fresh_roster_change(
  state: State,
  change: RosterChange,
  exec: Option(EnvExec),
  preview: List(String),
) -> #(State, Result(Nil, String)) {
  case compute_roster(preview, change) {
    Error(reason) -> #(state, Error(reason))
    Ok(new_roster) -> {
      // The execution-plane side effect lands NOW: an attach registers
      // its plane (freshly attached nodes serve calls even while the
      // announcing line queues), a detach drops it (routing stops).
      let state = case change {
        RosterAttach(name) ->
          case exec {
            Some(plane) -> register_exec(state, name, plane)
            None -> state
          }
        RosterDetach(name) -> drop_exec(state, name)
      }
      // Queue roster lines behind both an in-flight turn AND foreground
      // manual compaction so `roster_snapshot` freezes the pre-queue roster
      // at `cutoff_index` and queued changes drain strictly after install.
      case state.turn, is_manual_compacting(state.compaction) {
        Idle, False -> #(
          apply_roster_change(state, change, new_roster),
          Ok(Nil),
        )
        _, _ -> #(
          State(
            ..state,
            pending_roster: list.append(state.pending_roster, [change]),
          ),
          Ok(Nil),
        )
      }
    }
  }
}

/// Handle one attach/detach from a caller: `accept_roster_change` plus
/// the reply. A refused change replies `Error` and changes nothing; an
/// accepted one replies `Ok(Nil)` (whether applied now or queued).
fn handle_roster_change(
  state: State,
  change: RosterChange,
  exec: Option(EnvExec),
  reply: Subject(Result(Nil, String)),
) -> actor.Next(State, Msg) {
  let #(state, verdict) = accept_roster_change(state, change, exec)
  process.send(reply, verdict)
  actor.continue(state)
}

/// Drain the queued roster changes after `WorkerDone`: the worker's
/// transcript is now installed, so each change applies to the REAL
/// transcript in arrival order (the ordering the plan requires — the
/// actor-side append must land after install, before the next request).
/// Each already validated at enqueue against the same preview, so the
/// fold succeeds; an impossible `Error` is dropped (defensive).
fn apply_toolset(state: State, toolset: Toolset) -> State {
  State(
    ..state,
    runner: toolset.runner,
    utility_runner: toolset.utility_runner,
    compaction_runner: toolset.compaction_runner,
    base_opts: loop.frozen_options(toolset.specs),
    pending_toolset: None,
  )
}

fn drain_pending_toolset(state: State) -> State {
  case state.pending_toolset {
    None -> state
    Some(toolset) -> apply_toolset(state, toolset)
  }
}

fn drain_pending_roster(state: State) -> State {
  list.fold(
    state.pending_roster,
    State(..state, pending_roster: []),
    fn(s, change) {
      case compute_roster(s.roster, change) {
        Ok(new_roster) -> apply_roster_change(s, change, new_roster)
        Error(_) -> s
      }
    },
  )
}

// ---------------------------------------------------------------------------
// Utility side-call (utility-titles plan §4.2): trigger, cancel, result
// ---------------------------------------------------------------------------

/// Cancel any in-flight utility attempt (a `Send` arriving mid-flight).
/// The attempt's completion will still arrive as `UtilityDone`, but the
/// `cancelled` mark keeps it from consuming `utility_attempted`.
fn cancel_utility(state: State) -> State {
  case state.utility {
    UtilityIdle -> state
    UtilityStarting(worker, monitor, _) ->
      State(..state, utility: UtilityStarting(worker, monitor, True))
    UtilityRunning(worker, monitor, cancel, _) -> {
      process.send(cancel, Nil)
      State(..state, utility: UtilityRunning(worker, monitor, cancel, True))
    }
  }
}

/// The utility trigger, called at the turn-commit point: when the turn
/// committed — or an earlier-committed exchange still owes a deferred
/// trigger (`utility_pending`, set when the debounce fired mid-turn) — and
/// the once-per-thread attempt is still available, the feature is
/// enabled, and no side call is in flight → arm the debounce timer
/// (`NEXUS_UTILITY_DELAY_MS`). Nothing else changes here: the timer's
/// message re-checks every condition at fire time, so racing timers are
/// harmless.
fn arm_utility(state: State, committed: Bool) -> State {
  case state.parent_thread_id, state.schedule_id {
    // A CHANNEL or SCHEDULED thread never runs the utility arm: its title is
    // deterministic at creation, so a model call to title/tag it would spend
    // tokens discovering what we already know.
    Some(_), _ | _, Some(_) -> State(..state, utility_pending: False)
    None, None ->
      case
        committed || state.utility_pending,
        state.utility_attempted,
        state.cfg.utility_enabled,
        state.utility,
        state.compaction,
        transcript.length(state.transcript) >= 3
      {
        True, False, True, UtilityIdle, CompactIdle, True -> {
          process.send_after(
            state.self,
            state.cfg.utility_delay_ms,
            UtilityStart,
          )
          State(..state, utility_pending: False)
        }
        // Compaction is active while a utility attempt is owed: defer until
        // `finish_compaction` restores `CompactIdle` and calls `arm_utility`.
        True, False, True, UtilityIdle, _, True ->
          State(..state, utility_pending: True)
        // A FAILED turn with an attempt still in flight (necessarily one the
        // turn's own Send cancelled): neither this turn nor the attempt has a
        // delivery point, so record the trigger as owed — the attempt's
        // cancelled completion must re-arm instead of stranding the thread's
        // only try. (With a COMMITTED turn this is branch one's delivery; the
        // attempt's completion needs this only when the turn failed.)
        False, False, True, UtilityStarting(..), _, True ->
          State(..state, utility_pending: True)
        False, False, True, UtilityRunning(..), _, True ->
          State(..state, utility_pending: True)
        // The side call is still busy (e.g. a cancelled-but-unreported
        // worker): record the trigger as OWED — finish_utility delivers it
        // when this attempt completes. Dropping it here would silently spend
        // the re-arm a cancelled attempt is entitled to (the once-flag is
        // still unset, so the next commit point would arm again — but there
        // may never be one).
        True, False, True, _, _, _ -> State(..state, utility_pending: True)
        _, _, _, _, _, _ -> State(..state, utility_pending: False)
      }
  }
}

/// A completed utility attempt: the once-flag flips ONLY here (never when
/// armed or cancelled), and the new metadata is broadcast to subscribers
/// ONLY when something applied — every connected tab's sidebar refreshes
/// from the event.
fn finish_utility(
  state: State,
  monitor: Monitor,
  cancelled: Bool,
  result: UtilityResult,
) -> actor.Next(State, Msg) {
  process.demonitor_process(monitor)
  // The once-flag: an APPLIED title consumes the attempt even when a Send's
  // cancellation raced it — the registry applied, so a second request would
  // be pure waste. A FAILED attempt consumes it only when it actually
  // completed on its own; a cancelled one is re-armed by the next
  // turn-commit point. A PASS never consumes it: the model said "not
  // enough signal yet" — the attempt stays available and re-arms (the
  // forced instruction takes over once `max_utility_passes` is spent).
  let utility_attempted = case result, cancelled {
    UtilityApplied(..), _ -> True
    UtilityPassed, _ -> state.utility_attempted
    UtilityFailed, True -> state.utility_attempted
    UtilityFailed, False -> True
  }
  let state =
    State(
      ..state,
      utility: UtilityIdle,
      utility_attempted: utility_attempted,
      utility_passes: case result {
        UtilityPassed -> state.utility_passes + 1
        _ -> state.utility_passes
      },
      // The once-flag is spent: an owed trigger could never fire again.
      utility_pending: case utility_attempted {
        True -> False
        False -> state.utility_pending
      },
    )
  // A CANCELLED attempt freed the side-call slot WITHOUT consuming the
  // once-flag. If the turn-commit arm ran while this worker was still
  // unreported, the trigger was recorded as owed — deliver it NOW: the
  // slot is idle again and waiting for the next commit point could
  // strand the thread's only attempt when no further turn commits. A
  // PASS that raced a Send behaves the same: nothing was consumed, so
  // the owed trigger is still deliverable.
  let state = case result, cancelled {
    UtilityFailed, True -> arm_utility(state, False)
    UtilityPassed, True -> arm_utility(state, False)
    _, _ -> state
  }
  // Phase 3: the utility slot just cleared — deliver any auto-compaction
  // trigger that armed while the side call was in flight (§6.2
  // serialization; `arm_compaction` re-checks threshold and state).
  let state = arm_compaction(state, False)
  case result {
    UtilityApplied(title, tags) -> {
      emit(state, MetaUpdated(Some(title), tags))
      actor.continue(state)
    }
    UtilityFailed | UtilityPassed -> actor.continue(state)
  }
}

/// Finalise a turn. The worker returns the full extended transcript for
/// done/stopped/guard outcomes (M3 tool rounds were appended as they
/// happened); on error the actor's transcript stays untouched so a retry
/// resends a byte-identical prefix. Text that streamed in the *final*
/// iteration was already committed by the worker.
fn finish_outcome(
  turn: TurnState,
  tr: Transcript,
  outcome: TurnOutcome,
) -> #(Transcript, EventKind, MetricSample, Option(CompletionUsage), Bool) {
  let now = timing.now_us()
  let started_us = turn_start_us(turn)
  let ttft_ms = case turn_first_us(turn) {
    Some(first) -> Some(timing.elapsed_ms(started_us, first))
    None -> None
  }
  let deltas = turn_deltas(turn)
  let duration_ms = timing.elapsed_ms(started_us, now)
  case outcome {
    StreamDone(stats, tr2) -> #(
      tr2,
      TurnDone(stats, transcript.last_text_stamp(tr2)),
      MetricSample(
        outcome: Completed,
        ttft_ms: ttft_ms,
        duration_ms: duration_ms,
        token_deltas: deltas,
        prompt_tokens: usage_prompt(stats.usage),
        cached_tokens: usage_cached(stats.usage),
        stopped_chars: None,
        failure_reason: None,
      ),
      stats.usage,
      True,
    )
    StreamStopped(tr2, usage) -> {
      let chars = turn_chars(turn)
      #(
        tr2,
        TurnStopped(chars, transcript.last_text_stamp(tr2)),
        MetricSample(
          outcome: Stopped,
          ttft_ms: ttft_ms,
          duration_ms: duration_ms,
          token_deltas: deltas,
          prompt_tokens: usage_prompt(usage),
          cached_tokens: usage_cached(usage),
          stopped_chars: Some(chars),
          failure_reason: None,
        ),
        usage,
        False,
      )
    }
    StreamGuard(max, tr2, usage) -> {
      let reason =
        "iteration guard: reached max "
        <> int.to_string(max)
        <> " model round-trips"
      #(
        tr2,
        // The guard committed the final partial text and completed
        // rounds, so the UI's surviving bubble needs the committed stamp.
        TurnFailed(reason, transcript.last_text_stamp(tr2)),
        MetricSample(
          outcome: Failed,
          ttft_ms: ttft_ms,
          duration_ms: duration_ms,
          token_deltas: deltas,
          prompt_tokens: usage_prompt(usage),
          cached_tokens: usage_cached(usage),
          stopped_chars: None,
          failure_reason: Some(reason),
        ),
        usage,
        True,
      )
    }
    // Nothing committed — `tr` is the actor's untouched transcript, so
    // its stamps (if any) belong to EARLIER turns and must not leak into
    // this terminal event: the UI rolls this turn's display back.
    StreamErrored(reason) -> #(
      tr,
      TurnFailed(reason, None),
      MetricSample(
        outcome: Failed,
        ttft_ms: ttft_ms,
        duration_ms: duration_ms,
        token_deltas: deltas,
        prompt_tokens: None,
        cached_tokens: None,
        stopped_chars: None,
        failure_reason: Some(reason),
      ),
      None,
      False,
    )
  }
}

/// Store a sample newest-first, capped at `metrics_cap`.
fn push_metric(
  metrics: List(MetricSample),
  sample: MetricSample,
) -> List(MetricSample) {
  [sample, ..metrics]
  |> list.take(metrics_cap)
}

fn turn_start_us(turn: TurnState) -> Int {
  case turn {
    Starting(_, _, _, started_us) -> started_us
    Streaming(_, _, _, _, _, started_us, _) -> started_us
    Idle -> timing.now_us()
  }
}

fn turn_first_us(turn: TurnState) -> Option(Int) {
  case turn {
    Streaming(_, _, _, _, _, _, first) -> first
    _ -> None
  }
}

fn turn_deltas(turn: TurnState) -> Int {
  case turn {
    Streaming(_, _, _, _, deltas, _, _) -> deltas
    _ -> 0
  }
}

/// Characters of assistant text streamed in the final iteration (used for
/// the TurnStopped event; the worker already committed them).
fn turn_chars(turn: TurnState) -> Int {
  case turn {
    Streaming(_, _, _, acc, _, _, _) -> string.length(acc)
    _ -> 0
  }
}

fn turn_duration_ms(turn: TurnState) -> Int {
  timing.elapsed_ms(turn_start_us(turn), timing.now_us())
}

fn usage_prompt(usage: Option(CompletionUsage)) -> Option(Int) {
  case usage {
    Some(u) -> Some(u.prompt_tokens)
    None -> None
  }
}

fn usage_cached(usage: Option(CompletionUsage)) -> Option(Int) {
  case usage {
    Some(u) ->
      case u.prompt_tokens_details {
        Some(details) -> details.cached_tokens
        None -> None
      }
    None -> None
  }
}

/// Request/response helpers over the actor's subject.
pub fn send_message(thread: Subject(Msg), text: String) -> SendResult {
  actor.call(thread, 5000, fn(reply) { Send(text, None, 0, reply) })
}

/// Request foreground manual compaction (`/compact [focus]`) on a thread.
pub fn compact(thread: Subject(Msg), focus: Option(String)) -> CompactResult {
  actor.call(thread, 5000, fn(reply) { Compact(focus, reply) })
}

// ---------------------------------------------------------------------------
// Foreground manual compaction (context-compaction plan §6.1–§6.3)
// ---------------------------------------------------------------------------

fn is_manual_compacting(compaction_state: CompactionState) -> Bool {
  case compaction_state {
    CompactStarting(trigger: transcript.ManualCompact, ..)
    | CompactRunning(trigger: transcript.ManualCompact, ..) -> True
    _ -> False
  }
}

fn cancel_manual_compaction(state: State) -> State {
  case state.compaction {
    CompactStarting(worker, monitor, transcript.ManualCompact, False, base_len) ->
      State(
        ..state,
        compaction: CompactStarting(
          worker,
          monitor,
          transcript.ManualCompact,
          True,
          base_len,
        ),
      )
    CompactRunning(
      worker,
      monitor,
      cancel,
      transcript.ManualCompact,
      False,
      base_len,
    ) -> {
      process.send(cancel, Nil)
      State(
        ..state,
        compaction: CompactRunning(
          worker,
          monitor,
          cancel,
          transcript.ManualCompact,
          True,
          base_len,
        ),
      )
    }
    _ -> state
  }
}

fn handle_manual_compact(
  state: State,
  focus: Option(String),
  reply: Subject(CompactResult),
) -> actor.Next(State, Msg) {
  case state.archived {
    True -> {
      process.send(reply, CompactRefused("thread is archived"))
      actor.continue(state)
    }
    False ->
      case state.turn, state.compaction {
        Idle, CompactIdle ->
          case compaction.validate_focus(focus) {
            Error(max_chars) -> {
              process.send(reply, FocusTooLong(max_chars))
              actor.continue(state)
            }
            Ok(clean_focus) -> {
              let keep_tail =
                compaction.active_keep_tail_tokens(
                  state.cfg.compaction_keep_tail_pct,
                  state.cfg.compaction_max_tokens,
                  state.usage.context_window,
                  state.usage.tokens,
                )
              case
                compaction.pick_cutoff(
                  state.transcript,
                  keep_tail,
                  state.usage.context_window,
                  state.usage.bytes_per_token,
                )
              {
                Error(compaction.NothingToCompact) -> {
                  process.send(reply, NothingToCompact)
                  actor.continue(state)
                }
                Ok(cutoff_index) -> {
                  // Cancel any in-flight utility side-call first so we never
                  // contend on single-slot (`-np 1`) backends; if compaction
                  // preempts an eligible attempt, mark `utility_pending` so it
                  // re-arms once both workers settle (regardless of order).
                  let utility_preempted =
                    state.utility != UtilityIdle
                    && !state.utility_attempted
                    && state.cfg.utility_enabled
                    && option.is_none(state.parent_thread_id)
                    && option.is_none(state.schedule_id)
                  let state =
                    State(
                      ..cancel_utility(state),
                      utility_pending: state.utility_pending
                        || utility_preempted,
                    )
                  // A manual `/compact` also clears the auto-compaction
                  // failure backoff (§6.1): the operator's explicit ask is
                  // a fresh attempt.
                  let state = State(..state, compaction_failed_at_len: None)
                  process.send(reply, Compacting)
                  actor.continue(spawn_compaction_worker(
                    state,
                    transcript.ManualCompact,
                    cutoff_index,
                    clean_focus,
                  ))
                }
              }
            }
          }
        _, _ -> {
          process.send(reply, CompactBusy)
          actor.continue(state)
        }
      }
  }
}

/// Spawn the (already-decided) compaction worker (Phase 3: shared by the
/// manual, auto, and overflow paths). The worker takes an immutable
/// transcript snapshot and the pre-computed `cutoff_index`, runs the frozen
/// cache-piggybacked runner with its own cancel subject (ownership rule),
/// and reports through the `CompactStarted`/`CompactDone` handshake — the
/// deferred-cancel window is covered by `CompactStarting.cancelled`.
fn spawn_compaction_worker(
  state: State,
  trigger: transcript.CompactionTrigger,
  cutoff_index: Int,
  focus: Option(String),
) -> State {
  let before_tokens = case state.usage.tokens > 0 {
    True -> state.usage.tokens
    False ->
      estimate_tokens_from_bytes(
        string.byte_size(transcript.request_body(
          state.transcript,
          state.base_opts,
        )),
        state.usage.bytes_per_token,
      )
  }
  let snapshot = state.transcript
  let base_len = transcript.length(snapshot)
  let self = state.self
  let endpoint = state.endpoint
  let runner = state.compaction_runner
  let context_window = state.usage.context_window
  let bytes_per_token = state.usage.bytes_per_token
  let worker =
    process.spawn_unlinked(fn() {
      let cancel = process.new_subject()
      let pid = process.self()
      process.send(self, CompactStarted(pid, cancel))
      let result =
        runner(
          endpoint,
          snapshot,
          cutoff_index,
          focus,
          context_window,
          bytes_per_token,
          cancel,
        )
      process.send(
        self,
        CompactDone(pid, cutoff_index, focus, before_tokens, result),
      )
    })
  let monitor = process.monitor(worker)
  emit(state, CompactionStarted(trigger))
  State(
    ..state,
    compaction: CompactStarting(worker, monitor, trigger, False, base_len),
  )
}

/// The auto-compaction trigger (Phase 3, §6.2), mirroring `arm_utility`:
/// called at the turn-commit point (and from every side-call completion)
/// to arm the post-turn debounce when the thread is over threshold. All
/// conditions re-check at fire time (`CompactionDebounce`), so a racing
/// timer is harmless. When the request slot is owned by a turn or the
/// utility side call, the trigger is owed (`compaction_pending`) rather
/// than dropped or queued behind it.
fn arm_compaction(state: State, committed: Bool) -> State {
  case
    state.cfg.compaction_enabled,
    compaction.should_auto_compact(
      state.cfg.compaction_threshold_pct,
      state.cfg.compaction_max_tokens,
      state.usage.tokens,
      state.usage.context_window,
    )
  {
    // Feature off or not over threshold: nothing owed.
    False, _ | _, False -> State(..state, compaction_pending: False)
    True, True -> {
      let len = transcript.length(state.transcript)
      case
        committed || state.compaction_pending,
        state.compaction_failed_at_len == Some(len),
        state.turn,
        state.utility,
        state.compaction
      {
        // Idle everywhere and not backed off: arm the debounce.
        True, False, Idle, UtilityIdle, CompactIdle -> {
          process.send_after(
            state.self,
            state.cfg.compaction_delay_ms,
            CompactionDebounce,
          )
          State(..state, compaction_pending: False)
        }
        // Backed off at this length: nothing owed.
        True, True, _, _, _ -> State(..state, compaction_pending: False)
        // The request slot is owned — a turn, the utility side call, or a
        // compaction still in flight (e.g. one a Send cancelled, whose
        // completion must re-deliver): owe the trigger to the owner's
        // completion point. (Losing it here would strand an over-threshold
        // committed turn until the NEXT commit — the cancelled worker's
        // `finish_compaction` re-arm has nothing to deliver otherwise.)
        True, False, _, _, _ -> State(..state, compaction_pending: True)
        // No trigger owed (failed turn, no pending): drop.
        _, _, _, _, _ -> State(..state, compaction_pending: False)
      }
    }
  }
}

/// Arm the emergency overflow compaction (Phase 3, §6.4) after a turn
/// failed with a context-length HTTP 400. The failed turn's user message is
/// the transcript's LAST row and stays committed: `pick_cutoff`'s right-side
/// rule lands the cut on a non-system `UserMessage` boundary at or before
/// it, so every candidate keeps the user's message verbatim in the tail —
/// the retry re-runs the turn on the compacted window without re-appending
/// the text (no duplicate row, no broken role alternation). When no valid
/// cut-point exists, the suppressed failure surfaces unchanged.
fn arm_overflow_compaction(state: State) -> State {
  // The utility side call cannot be in flight (the failing Send cancelled
  // it), but cancel defensively anyway — the same `-np 1` fairness rule as
  // the manual path, without the re-arm bookkeeping (a failed turn owes
  // the utility arm nothing).
  let state = cancel_utility(state)
  // Never spawn a second worker over a slot a compaction still owns: a
  // compaction running at WorkerDone is necessarily a Send-cancelled
  // leftover (turns cancel auto/overflow compaction at Send; manual blocks
  // Send with Busy). Surface the failure instead — killing the cancelled
  // worker here would race its own imminent completion, and the new turn
  // already got its fresh recovery allowance from the Send's reset.
  let slot_free = case state.compaction {
    CompactIdle -> True
    CompactStarting(..) | CompactRunning(..) -> False
  }
  case slot_free {
    False -> overflow_terminal(state)
    True -> {
      let keep_tail =
        compaction.active_keep_tail_tokens(
          state.cfg.compaction_keep_tail_pct,
          state.cfg.compaction_max_tokens,
          state.usage.context_window,
          state.usage.tokens,
        )
      case
        compaction.pick_cutoff(
          state.transcript,
          keep_tail,
          state.usage.context_window,
          state.usage.bytes_per_token,
        )
      {
        Ok(cutoff_index) ->
          spawn_compaction_worker(
            state,
            transcript.OverflowCompact,
            cutoff_index,
            None,
          )
        // No valid cut-point (e.g. a single-message thread): fall through
        // to the terminal below.
        Error(compaction.NothingToCompact) -> overflow_terminal(state)
      }
    }
  }
}

/// The no-worker terminal of overflow recovery: surface the suppressed
/// failure and re-arm any owed utility trigger — no compaction worker will
/// ever complete to deliver it (WorkerDone routed here instead of the
/// normal `arm_utility` path).
fn overflow_terminal(state: State) -> State {
  arm_utility(overflow_failed(state, transcript.OverflowCompact), False)
}

/// Surface the suppressed `TurnFailed` of an overflow recovery that could
/// not complete (failed, cancelled, crashed, or no valid cut-point) and
/// clear the marker. No-op for non-overflow triggers.
fn overflow_failed(
  state: State,
  trigger: transcript.CompactionTrigger,
) -> State {
  case trigger, state.overflow_reason {
    transcript.OverflowCompact, Some(reason) -> {
      emit(state, TurnFailed(reason, None))
      State(..state, overflow_reason: None)
    }
    _, _ -> state
  }
}

/// Retry the overflowed turn (Phase 3, §6.4) on the freshly compacted
/// window. The user message is already committed in the transcript (the
/// failed turn kept it — retries preserve the prefix), so this re-spawns
/// the turn worker WITHOUT appending: no `UserEcho` (the bubble already
/// rendered at the original Send), no extra `commit_hook` (the row is
/// already durable; the turn commits its own additions at `WorkerDone`).
fn retry_overflow_turn(state: State) -> actor.Next(State, Msg) {
  case state.turn {
    Idle -> {
      let tr = state.transcript
      let self = state.self
      let runner = state.runner
      let endpoint = state.endpoint
      let worker =
        process.spawn_unlinked(fn() {
          let cancel = process.new_subject()
          let pid = process.self()
          process.send(self, TurnStarted(pid, cancel))
          let on_event = fn(event) {
            process.send(self, WorkerEvent(pid, event))
          }
          let outcome =
            runner(
              endpoint,
              tr,
              cancel,
              None,
              None,
              tool_provider.empty_call_context(),
              None,
              on_event,
            )
          process.send(self, WorkerDone(pid, outcome))
        })
      let monitor = process.monitor(worker)
      actor.continue(
        State(
          ..state,
          turn: Starting(worker, monitor, False, timing.now_us()),
          turn_view: Some(LiveTurn(tr, "", "")),
        ),
      )
    }
    // Unreachable in practice (a Send racing recovery cancels it and the
    // retry never fires), but never start a second turn defensively.
    _ -> actor.continue(state)
  }
}

/// Cancel an in-flight AUTO or OVERFLOW compaction (Phase 3, §6.2): a Send
/// cancels it immediately and proceeds — the thread must never report
/// `Busy` because of a background compaction. Manual compaction is not
/// handled here (its Send path already refused `Busy`), and a compaction
/// already flagged cancelled is left alone.
fn cancel_auto_compaction(state: State) -> State {
  case state.compaction {
    CompactStarting(worker, monitor, trigger, False, base_len) ->
      case trigger {
        transcript.ManualCompact -> state
        _ ->
          State(
            ..state,
            compaction: CompactStarting(
              worker,
              monitor,
              trigger,
              True,
              base_len,
            ),
          )
      }
    CompactRunning(worker, monitor, cancel, trigger, False, base_len) ->
      case trigger {
        transcript.ManualCompact -> state
        _ -> {
          process.send(cancel, Nil)
          State(
            ..state,
            compaction: CompactRunning(
              worker,
              monitor,
              cancel,
              trigger,
              True,
              base_len,
            ),
          )
        }
      }
    _ -> state
  }
}

fn finish_compaction(
  state: State,
  monitor: Monitor,
  trigger: transcript.CompactionTrigger,
  cancelled: Bool,
  base_len: Int,
  cutoff_index: Int,
  focus: Option(String),
  before_tokens: Int,
  result: Result(String, String),
) -> actor.Next(State, Msg) {
  process.demonitor_process(monitor)
  // AUTO compactions additionally refuse to install behind a queued roster
  // change (§6.2): the guard trips on `base_len` anyway when the line lands,
  // but the empty-queue check keeps a mid-checkpoint queue from slipping
  // between install and drain. Manual and overflow installs drain the
  // queue immediately after (foreground discipline).
  let install_ok =
    state.turn == Idle
    && !cancelled
    && transcript.length(state.transcript) == base_len
    && case trigger {
      transcript.AutoCompact -> state.pending_roster == []
      _ -> True
    }
  case install_ok, result {
    True, Ok(summary) -> {
      let roster_snapshot = case
        state.roster != [] && !has_roster_from(state.transcript, cutoff_index)
      {
        True -> Some(workspace.roster_attach_text("", state.roster))
        False -> None
      }
      let now_s = timing.wall_now_s()
      let preliminary =
        transcript.Compaction(
          cutoff_index: cutoff_index,
          summary: summary,
          roster_snapshot: roster_snapshot,
          focus: focus,
          trigger: trigger,
          before_tokens: Some(before_tokens),
          after_tokens: None,
          created_at: now_s,
        )
      let before_bytes =
        string.byte_size(transcript.request_body(
          state.transcript,
          state.base_opts,
        ))
      let proposed_tr =
        transcript.apply_compaction(state.transcript, preliminary)
      let after_bytes =
        string.byte_size(transcript.request_body(proposed_tr, state.base_opts))
      case after_bytes >= before_bytes {
        True -> {
          log.warn("thread", "compaction failed", [
            log.str("thread_id", state.id),
            log.str("reason", "summary was not smaller than active context"),
          ])
          emit(
            state,
            CompactionFinished(
              trigger,
              Some("compaction summary was not smaller than active context"),
            ),
          )
          actor.continue(finish_compaction_failure(state, trigger, cancelled))
        }
        False -> {
          let after_tokens =
            estimate_tokens_from_bytes(after_bytes, state.usage.bytes_per_token)
          let checkpoint =
            transcript.Compaction(
              ..preliminary,
              after_tokens: Some(after_tokens),
            )
          let tr = transcript.apply_compaction(state.transcript, checkpoint)
          let _ = state.compaction_hook(tr, checkpoint)
          let next_usage =
            ContextUsage(
              ..state.usage,
              tokens: after_tokens,
              source: Estimated,
              last_prompt_tokens: None,
              last_cached_tokens: None,
            )
          let kept_users = count_user_messages_from(tr, cutoff_index)
          emit(state, Compacted(checkpoint, kept_users))
          emit(state, UsageUpdated(next_usage))
          emit(state, CompactionFinished(trigger, None))
          let drained =
            State(
              ..state,
              transcript: tr,
              compaction: CompactIdle,
              usage: next_usage,
            )
            |> drain_pending_roster
          // If queued roster rows landed after install, refresh live and
          // persisted usage from the post-drain transcript while keeping
          // `checkpoint.after_tokens` equal to the checkpoint's own size.
          let synced = case
            transcript.length(drained.transcript) > transcript.length(tr)
          {
            True -> {
              let drained_tokens =
                estimate_tokens_from_bytes(
                  string.byte_size(transcript.request_body(
                    drained.transcript,
                    drained.base_opts,
                  )),
                  drained.usage.bytes_per_token,
                )
              let drained_usage =
                ContextUsage(
                  ..drained.usage,
                  tokens: drained_tokens,
                  source: Estimated,
                )
              emit(drained, UsageUpdated(drained_usage))
              let _ = drained.usage_hook(drained_tokens)
              State(..drained, usage: drained_usage)
            }
            False -> drained
          }
          // A successful install clears the failure backoff (§6.1) and,
          // for an overflow recovery, retries the overflowed turn on the
          // compacted window (§6.4) — the user message is already in the
          // tail, so the retry re-spawns the worker WITHOUT appending.
          let state =
            State(
              ..synced,
              compaction_failed_at_len: None,
              overflow_reason: None,
            )
          case trigger {
            transcript.OverflowCompact -> retry_overflow_turn(state)
            _ ->
              actor.continue(arm_compaction(arm_utility(state, False), False))
          }
        }
      }
    }
    False, _ -> {
      let err = case cancelled {
        True -> "cancelled"
        False -> "compaction discarded because transcript changed"
      }
      emit(state, CompactionFinished(trigger, Some(err)))
      actor.continue(finish_compaction_discard(state, trigger))
    }
    True, Error(reason) -> {
      log.warn("thread", "compaction failed", [
        log.str("thread_id", state.id),
        log.str("reason", reason),
      ])
      emit(state, CompactionFinished(trigger, Some(reason)))
      actor.continue(finish_compaction_failure(state, trigger, cancelled))
    }
  }
}

/// The shared terminal of every FAILED / cancelled / discarded compaction
/// (Phase 3): reset the worker slot, drain any queued roster rows, arm the
/// failure backoff for a non-cancelled failure, surface a suppressed
/// overflow error, and re-arm both side-call triggers.
fn finish_compaction_failure(
  state: State,
  trigger: transcript.CompactionTrigger,
  cancelled: Bool,
) -> State {
  // Failure backoff (§6.1): an attempt that failed on its own (never one
  // a Send deliberately cancelled) refuses to re-fire at the same
  // transcript length. The next committed turn or roster row grows the
  // length past it; a manual `/compact` clears it outright.
  let state = case cancelled {
    False ->
      State(
        ..state,
        compaction_failed_at_len: Some(transcript.length(state.transcript)),
      )
    True -> state
  }
  let state = overflow_failed(state, trigger)
  let state =
    State(..state, compaction: CompactIdle)
    |> maybe_drain_roster
    |> arm_utility(False)
  arm_compaction(state, False)
}

/// A DISCARDED completion (cancelled, or the transcript changed under the
/// worker — a roster row landed, a turn committed): the newer transcript
/// was never attempted, so NO failure backoff is recorded (recording the
/// new length would block auto-compaction of a never-tried state), and the
/// trigger re-arms against the newer state. A cancelled worker finishing
/// under a live turn re-arms as owed — that turn's `WorkerDone` delivers
/// it.
fn finish_compaction_discard(
  state: State,
  trigger: transcript.CompactionTrigger,
) -> State {
  let state = overflow_failed(state, trigger)
  let state =
    State(..state, compaction: CompactIdle)
    |> maybe_drain_roster
    |> arm_utility(False)
  arm_compaction(state, True)
}

/// Drain the queued roster changes ONLY when no turn owns the transcript
/// (CodeRabbit PR review): a compaction completing (usually cancelled) while
/// a NEWER turn streams must NOT commit a queued roster row — the turn's
/// `WorkerDone` installs the worker's send-time snapshot, which lacks that
/// row, and the live transcript would silently lose it. `WorkerDone` /
/// `WorkerDown` drain the queue themselves once the turn slot releases.
fn maybe_drain_roster(state: State) -> State {
  case state.turn {
    Idle -> drain_pending_roster(state)
    _ -> state
  }
}

/// True when `tr` already carries a system-authored roster row at or after
/// `cutoff_index` (so the kept tail preserves the live roster verbatim).
fn has_roster_from(tr: Transcript, cutoff_index: Int) -> Bool {
  tr
  |> transcript.messages
  |> list.drop(cutoff_index)
  |> list.index_fold(False, fn(found, msg, offset) {
    case found {
      True -> True
      False ->
        case msg, transcript.origin_at(tr, cutoff_index + offset) {
          chat.UserMessage(content: chat.UserTextContent(text), ..),
            Some(transcript.Origin("system", _))
          -> string.starts_with(text, workspace.roster_prefix)
          _, _ -> False
        }
    }
  })
}

/// Count `chat.UserMessage` rows at chronological indices `>= cutoff_index`
/// so live subscribers place the compaction divider at the exact same
/// chronological position as `Join` replay.
fn count_user_messages_from(tr: Transcript, cutoff_index: Int) -> Int {
  tr
  |> transcript.messages
  |> list.drop(cutoff_index)
  |> list.fold(0, fn(count, msg) {
    case msg {
      chat.UserMessage(..) -> count + 1
      _ -> count
    }
  })
}

pub fn stop(thread: Subject(Msg)) -> Nil {
  process.send(thread, Stop)
}

pub fn snapshot(thread: Subject(Msg)) -> Transcript {
  actor.call(thread, 5000, Snapshot)
}

/// Ask a thread for its current status (model, counts, metrics).
pub fn describe(thread: Subject(Msg)) -> ThreadStatus {
  actor.call(thread, 5000, Describe)
}

/// Ask a thread for its full point-in-time state (debug dump read side).
pub fn inspect(thread: Subject(Msg)) -> ThreadInspect {
  actor.call(thread, 5000, Inspect)
}

/// Replay a transcript's history to `sub` as a `Hello` followed by
/// chronological `UserEcho` / `ReasoningFull` / `AssistantFull` /
/// `ToolCallAssembled` / `ToolResult` / `Compacted` events. Shared by live
/// `Join` and `thread_registry`'s read-only replay when a dormant thread fails
/// `lazy_start`.
pub fn replay_transcript(
  id: String,
  visit: Int,
  sub: Subject(ThreadEvent),
  model: String,
  message_count: Int,
  metrics: List(MetricSample),
  usage: ContextUsage,
  replay: Transcript,
) -> Nil {
  let deliver = fn(kind) { process.send(sub, ThreadEvent(id, visit, kind)) }
  deliver(Hello(model, message_count, metrics, usage))
  // Replay existing history so a fresh page load / reconnect sees the
  // thread (system prompt stays server-side, per the cache contract).
  // M3: tool history is replayed too — assistant tool-call messages as
  // `ToolCallAssembled`, tool results as `ToolResult` — so a reconnect
  // can rebuild the full tool state (names resolved from earlier
  // assistant messages, since tool messages only carry ids).
  let names =
    replay
    |> transcript.messages
    |> list.fold(dict.new(), fn(names, message) {
      case message {
        chat.AssistantMessage(tool_calls: Some(calls), ..) ->
          list.fold(calls, names, fn(names, call) {
            let chat.FunctionToolCall(id: call_id, function: f) = call
            dict.insert(names, call_id, f.name)
          })
        _ -> names
      }
    })
  let replay_msgs = transcript.messages(replay)
  let total_replay = list.length(replay_msgs)
  let replay_compactions = transcript.compactions(replay)
  replay_msgs
  |> list.index_fold(Nil, fn(_, message, index) {
    // Interleave compaction checkpoints at their exact chronological
    // `cutoff_index` (just before `messages[cutoff_index]`).
    list.each(replay_compactions, fn(cp) {
      case cp.cutoff_index == index {
        True -> deliver(Compacted(cp, 0))
        False -> Nil
      }
    })
    case message {
      chat.UserMessage(content: chat.UserTextContent(text), ..) ->
        deliver(UserEcho(
          text,
          transcript.stamped_at(replay, index),
          // The origin sidecar is the one author source for BOTH
          // the committed-transcript replay and the mid-turn turn_view
          // mirror (the Send handler marks the mirror's base
          // transcript), so live and replay badges agree.
          transcript.origin_at(replay, index)
            |> option.map(fn(origin) { origin.author }),
        ))
      chat.AssistantMessage(content: text, tool_calls: calls, ..) -> {
        // Reasoning replay first: it was streamed before the message's
        // own output, so it replays before it too.
        case transcript.reasoning_at(replay, index) {
          Some(reasoning) -> deliver(ReasoningFull(reasoning))
          None -> Nil
        }
        case text {
          Some(chat.AssistantTextContent(content)) ->
            deliver(AssistantFull(content, transcript.stamped_at(replay, index)))
          _ -> Nil
        }
        case calls {
          Some(calls) ->
            list.each(calls, fn(call) {
              let chat.FunctionToolCall(id: call_id, function: f) = call
              deliver(ToolCallAssembled(
                call_id,
                f.name,
                f.arguments,
                transcript.stamped_at(replay, index),
              ))
            })
          None -> Nil
        }
      }
      chat.ToolMessage(
        content: chat.ToolTextContent(content),
        tool_call_id: call_id,
      ) ->
        deliver(ToolResult(
          call_id,
          dict.get(names, call_id) |> result.unwrap("tool"),
          // The outcome rides the display-only sidecar — failed
          // calls stay failed across a reload (True when unknown,
          // e.g. rows persisted before the sidecar existed).
          transcript.tool_result_at(replay, index)
            |> option.unwrap(True),
          content,
        ))
      _ -> Nil
    }
    Nil
  })
  // Checkpoints whose cutoff_index == total_replay (compacted to the end)
  // replay after the last message.
  list.each(replay_compactions, fn(cp) {
    case cp.cutoff_index >= total_replay {
      True -> deliver(Compacted(cp, 0))
      False -> Nil
    }
  })
}

/// The Describe body, shared with Inspect so both report identically.
fn current_status(state: State) -> ThreadStatus {
  ThreadStatus(
    model: transcript.model(state.transcript),
    message_count: transcript.length(state.transcript),
    streaming: case state.turn {
      Idle -> False
      Starting(..) | Streaming(..) -> True
    },
    metrics: state.metrics,
    last_commit_at: state.last_commit_s,
  )
}
