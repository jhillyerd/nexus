//// The M3 bounded agent loop: stream → assemble native tool calls →
//// execute tools → append results → stream again, until the model stops
//// calling tools, the iteration guard trips, the user cancels, or the
//// transport fails.
////
//// Invariants preserved:
////
//// - the transcript is only ever appended to, through `nexus/thread/transcript`;
////   every model call re-encodes the whole (immutable) message list, so
////   prefixes stay byte-identical (KV-cache contract rule 4);
//// - the tool schema is whatever the caller passes — built once per
////   toolset (boot for the default set, first use for any other; bots
////   plan P2), frozen for the registry's lifetime;
//// - cancellation: the cancel subject is threaded through every stream
////   call; a stop between iterations aborts immediately, and a stop
////   observed mid-round (before a dispatch) skips every not-yet-started
////   sibling call — each answered with a synthetic cancelled result so
////   the transcript stays a valid request shape — and ends the turn
////   before another model request is opened (issue #52);
//// - a failed stream commits nothing (the caller keeps its own transcript),
////   so a retry resends a byte-identical prefix.
////
//// Streamed fragments are accumulated per iteration through the process
//// dictionary (`nexus_loop_ffi`): the transport seam pushes events through
//// a plain callback, and this module only ever runs inside the per-turn
//// worker process, never the thread actor.

import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import glopenai/chat
import glopenai/shared
import nexus/llm/openai
import nexus/skill.{type SkillLoader}
import nexus/support/timing
import nexus/thread/delivery
import nexus/thread/tool_calls.{type Accumulator}
import nexus/thread/transcript.{type Options, type Transcript}
import nexus/tools.{type ToolSpec}
import nexus/tools/tool_provider.{type CallContext}
import nexus/workspace.{type Environment}

@external(erlang, "nexus_loop_ffi", "cell_init")
fn cell_init() -> Nil

@external(erlang, "nexus_loop_ffi", "put_text")
fn put_text(text: String) -> Nil

@external(erlang, "nexus_loop_ffi", "take_text")
fn take_text() -> String

@external(erlang, "nexus_loop_ffi", "put_calls")
fn put_calls(calls: Accumulator) -> Nil

@external(erlang, "nexus_loop_ffi", "take_calls")
fn take_calls() -> Accumulator

@external(erlang, "nexus_loop_ffi", "put_reasoning")
fn put_reasoning(text: String) -> Nil

@external(erlang, "nexus_loop_ffi", "take_reasoning")
fn take_reasoning() -> String

@external(erlang, "nexus_loop_ffi", "peek_reasoning")
fn peek_reasoning() -> String

/// The stream seam: one (cancellable) model round-trip. Production wraps
/// `openai.stream_with_cancel`; tests inject fakes.
pub type StreamFn =
  fn(Transcript, Options, fn(openai.StreamEvent) -> Nil, Subject(Nil)) ->
    openai.StreamOutcome

pub type LoopEvent {
  /// A raw transport event forwarded while streaming (token/tool deltas).
  StreamEvent(openai.StreamEvent)
  /// One fully-assembled native tool call about to be executed. `at` is
  /// the flushed round's stamp — the wall-clock epoch the round's
  /// assistant message was appended (and its text committed) at — so
  /// subscribers can timestamp the text they committed at first-delta
  /// time with the thread's own clock (see `nexus/ui`'s restamp).
  ToolCallAssembled(
    id: String,
    name: String,
    arguments: String,
    at: Option(Int),
  )
  /// A tool finished; `content` is the (already truncated) result or a
  /// rendered error object.
  ToolResultEvent(call_id: String, name: String, ok: Bool, content: String)
  /// Loop progress: `iteration` is 1-based. `phase` is "request" before a
  /// model call, "tools" before executing calls, "guard" when the guard
  /// trips.
  LoopStatus(iteration: Int, max_iterations: Int, phase: String)
}

pub type LoopOutcome {
  LoopDone(stats: openai.StreamStats, tr: Transcript)
  LoopStopped(tr: Transcript, usage: Option(shared.CompletionUsage))
  LoopGuardHit(
    max_iterations: Int,
    tr: Transcript,
    usage: Option(shared.CompletionUsage),
  )
  LoopFailed(reason: String)
}

/// Production stream seam over the transport module. The endpoint is the
/// thread's frozen one (resolved from the provider registry at creation
/// and never swapped — the multi-provider plan §8): one thread, one
/// endpoint, for every round-trip of every turn.
pub fn endpoint_stream(endpoint: openai.Endpoint) -> StreamFn {
  fn(tr, opts, on_event, cancel) {
    openai.stream_with_cancel(endpoint, tr, opts, on_event, cancel)
  }
}

/// The frozen request envelope: streaming on, the toolset's schemas, auto
/// tool choice — the ONE construction site. Both the agent loop and the
/// utility runner consume it, so their envelopes are byte-identical by
/// construction (KV-cache contract): the tool schema is built once per
/// toolset at registry boot or first use, never per request, and
/// generation-side params (the utility's only delta,
/// `max_completion_tokens`) do not tokenize into the prompt.
///
/// The no-tools envelope is OMISSION (bots plan P2): an empty toolset —
/// a chat-only thread — sends neither `tools` nor `tool_choice`. The
/// encoder already skips both for empty/None; this is where the
/// per-toolset shape is decided, and the omitted-fields envelope is
/// frozen at creation like any other.
pub fn frozen_options(specs: List(ToolSpec)) -> Options {
  transcript.Options(
    ..transcript.default_options(),
    stream: True,
    include_usage: True,
    tools: tools.schemas(specs),
    tool_choice: case specs {
      [] -> None
      _ -> Some(chat.ToolChoiceModeChoice(chat.ToolChoiceAuto))
    },
  )
}

/// Run the loop for one user turn. `tr` must already include the user
/// message; the returned transcript (on non-failed outcomes) extends it.
/// `delivery` is the bot-to-bot identity handed to every tool executor
/// this turn (bots P3c, #97): `None` on plain threads, `Some` when the
/// registry's per-thread runner wrapper built it — computed from the
/// initiating user message's sidecar depth + 1, so it is derived from
/// persisted data and survives restarts. `environment` is the
/// environment handle (environments plan Phase 1): `None` on threads
/// whose frozen toolset carries no env tools, `Some` from the same
/// registry wrapper — per-thread static (frozen workspace root), so it
/// too survives restarts from persisted data.
pub fn run(
  specs: List(ToolSpec),
  max_iterations: Int,
  stream: StreamFn,
  tr: Transcript,
  cancel: Subject(Nil),
  delivery: Option(delivery.Delivery),
  environment: Option(Environment),
  call_context: CallContext,
  on_event: fn(LoopEvent) -> Nil,
) -> LoopOutcome {
  run_with_skills(
    specs,
    max_iterations,
    stream,
    tr,
    cancel,
    delivery,
    environment,
    call_context,
    None,
    on_event,
  )
}

/// Like `run`, also threading the per-thread `SkillLoader` into `ToolCtx.skills`.
pub fn run_with_skills(
  specs: List(ToolSpec),
  max_iterations: Int,
  stream: StreamFn,
  tr: Transcript,
  cancel: Subject(Nil),
  delivery: Option(delivery.Delivery),
  environment: Option(Environment),
  call_context: CallContext,
  skills: Option(SkillLoader),
  on_event: fn(LoopEvent) -> Nil,
) -> LoopOutcome {
  cell_init()
  iterate(
    specs,
    max_iterations,
    stream,
    tr,
    cancel,
    delivery,
    environment,
    call_context,
    skills,
    on_event,
    1,
    StatsAcc(None, 0, 0, 0, 0, 0, 0, False, None),
  )
}

type StatsAcc {
  StatsAcc(
    ttft_ms: Option(Int),
    duration_ms: Int,
    token_deltas: Int,
    reasoning_deltas: Int,
    tool_call_deltas: Int,
    events_parsed: Int,
    decode_errors: Int,
    saw_done: Bool,
    usage: Option(shared.CompletionUsage),
  )
}

fn iterate(
  specs,
  max_iterations,
  stream,
  tr,
  cancel,
  delivery,
  environment,
  call_context,
  skills,
  on_event,
  iteration,
  stats: StatsAcc,
) -> LoopOutcome {
  on_event(LoopStatus(iteration, max_iterations, "request"))
  let opts = frozen_options(specs)
  cell_init()
  put_text("")
  put_calls(tool_calls.new())
  put_reasoning("")
  let outcome = stream(tr, opts, fn(event) { forward(event, on_event) }, cancel)
  let partial_text = take_text()
  let assembled =
    take_calls()
    |> tool_calls.tool_calls
  case outcome {
    openai.Failed(reason) -> LoopFailed(error_string(reason))
    openai.Cancelled -> {
      // Commit whatever partial output arrived, exactly like a plain stop.
      let tr2 = append_iteration_output(tr, partial_text)
      LoopStopped(tr2, stats.usage)
    }
    openai.Completed(iteration_stats) -> {
      let stats = fold_stats(stats, iteration_stats)
      case assembled {
        [] -> {
          let tr2 = append_iteration_output(tr, partial_text)
          LoopDone(stats_to_openai(stats), tr2)
        }
        _ ->
          case iteration >= max_iterations {
            True -> {
              // Guard: another model round-trip would exceed the limit.
              // The trailing assistant tool-call message is NOT appended
              // (its results would dangle) and the calls are not run.
              on_event(LoopStatus(iteration, max_iterations, "guard"))
              let tr2 = append_iteration_output(tr, partial_text)
              LoopGuardHit(max_iterations, tr2, stats.usage)
            }
            False -> {
              on_event(LoopStatus(iteration, max_iterations, "tools"))
              let #(tr2, flushed_at) = append_calls(tr, partial_text, assembled)
              case
                execute_all(
                  specs,
                  cancel,
                  delivery,
                  environment,
                  call_context,
                  skills,
                  assembled,
                  flushed_at,
                  on_event,
                  tr2,
                )
              {
                // A Stop observed mid-round ends the turn here: re-entering
                // the stream would open one more model request before its
                // cancel select fires (stream_request starts Hackney
                // first), so the stop is honoured before any of that.
                ExecRoundStopped(tr3) -> LoopStopped(tr3, stats.usage)
                ExecRoundDone(tr3) ->
                  iterate(
                    specs,
                    max_iterations,
                    stream,
                    tr3,
                    cancel,
                    delivery,
                    environment,
                    call_context,
                    skills,
                    on_event,
                    iteration + 1,
                    stats,
                  )
              }
            }
          }
      }
    }
  }
}

/// Forward one raw event, updating this iteration's accumulators.
fn forward(event: openai.StreamEvent, on_event: fn(LoopEvent) -> Nil) -> Nil {
  case event {
    openai.TokenDelta(fragment) -> put_text(take_text_fresh() <> fragment)
    openai.ReasoningDelta(fragment) ->
      put_reasoning(peek_reasoning() <> fragment)
    openai.ToolCallDelta(index, id, name, args_fragment) -> {
      let chunk =
        chat.ToolCallChunk(
          index: index,
          id: id,
          function: Some(chat.FunctionCallStream(
            name: name,
            arguments: Some(args_fragment),
          )),
        )
      put_calls(tool_calls.push(take_calls_fresh(), chunk))
    }
    _ -> Nil
  }
  on_event(StreamEvent(event))
}

// During forwarding the cells always exist (cell_init ran); these wrappers
// only exist because `take_text`/`take_calls` erase.
fn take_text_fresh() -> String {
  fresh_text()
}

@external(erlang, "nexus_loop_ffi", "peek_text")
fn fresh_text() -> String

fn take_calls_fresh() -> Accumulator {
  fresh_calls()
}

@external(erlang, "nexus_loop_ffi", "peek_calls")
fn fresh_calls() -> Accumulator

fn append_calls(
  tr: Transcript,
  text: String,
  assembled: List(tool_calls.ToolCall),
) -> #(Transcript, Int) {
  let calls =
    list.map(assembled, fn(call: tool_calls.ToolCall) {
      #(call_id(call), option.unwrap(call.name, "unknown"), call.arguments)
    })
  let text = case text {
    "" -> None
    content -> Some(content)
  }
  // Emit assembled events here (not during streaming): arguments are only
  // complete once the stream closes. The caller already saw the fragments.
  // The flush's stamp is returned beside the transcript: the appended
  // message's sidecar entry IS the round's committed timestamp, and the
  // assembled events below carry it to subscribers.
  let flushed_at = timing.wall_now_s()
  let tr2 =
    transcript.append_assistant_tool_calls(
      tr,
      text: text,
      calls: calls,
      reasoning: reasoning_opt(take_reasoning()),
    )
    |> transcript.stamp(flushed_at)
  #(tr2, flushed_at)
}

/// Commit one iteration's final assistant output (no tool calls): the
/// text plus its reasoning. An EMPTY text commits nothing — including the
/// reasoning — matching the pre-reasoning `"" -> tr` guard exactly: no
/// empty assistant messages, so a reasoning model that produced only
/// chain-of-thought leaves the request bytes untouched.
fn append_iteration_output(tr: Transcript, partial_text: String) -> Transcript {
  case partial_text {
    "" -> tr
    text ->
      transcript.append_assistant_with_reasoning(
        tr,
        text,
        reasoning: reasoning_opt(take_reasoning()),
      )
      |> transcript.stamp(timing.wall_now_s())
  }
}

fn reasoning_opt(text: String) -> Option(String) {
  case text {
    "" -> None
    reasoning -> Some(reasoning)
  }
}

/// Fold state for one tool round. `ExecCancelled` is entered the first
/// time a queued Stop is observed before a dispatch: from then on every
/// remaining call in the round is answered with a synthetic cancelled
/// result instead of being started — a complete `http_fetch`/`web_search`
/// sibling must not run to completion (network timeouts included) after
/// the user already asked the turn to stop (issue #52). Tool errors are
/// NOT loop errors: they become failed tool results and the round
/// continues, so there is no failure state here.
type ExecState {
  ExecRunning(tr: Transcript)
  ExecCancelled(tr: Transcript)
}

/// Outcome of one tool round: the calls ran (the loop continues with the
/// next model request), or a Stop was observed mid-round (the turn ends
/// without another model request).
type ExecOutcome {
  ExecRoundDone(tr: Transcript)
  ExecRoundStopped(tr: Transcript)
}

fn execute_all(
  specs: List(ToolSpec),
  cancel: Subject(Nil),
  delivery: Option(delivery.Delivery),
  environment: Option(workspace.Environment),
  call_context: CallContext,
  skills: Option(SkillLoader),
  assembled: List(tool_calls.ToolCall),
  flushed_at: Int,
  on_event: fn(LoopEvent) -> Nil,
  tr: Transcript,
) -> ExecOutcome {
  // The per-turn context: the turn's cancel subject reaches tool
  // execution (the streaming seam's input), which is what makes a
  // mid-script `Stop` interruptible — a Stop sent while a tool runs
  // lands in the subject's queue and wakes an interruptible executor.
  // `delivery` rides beside it (bots P3c): the bot_message executor's
  // per-thread identity, built by the registry's runner wrapper.
  // `environment` rides beside it too (environments plan Phase 1):
  // every env tool executor's routing, built by the same wrapper.
  // `call_context` rides beside them (projects plan §4): trusted-side
  // project/thread/bot provenance for compiled-in plugins.
  // `skills` rides beside them (skills plan Phase 1): per-thread frozen
  // skill bindings loader for `read_skill`.
  let ctx =
    tools.ToolCtx(cancel:, delivery:, environment:, call_context:, skills:)
  let stamped = Some(flushed_at)
  let state =
    list.fold(assembled, ExecRunning(tr), fn(state, call: tool_calls.ToolCall) {
      case state {
        ExecCancelled(tr) ->
          ExecCancelled(skip_call(tr, call, stamped, on_event))
        ExecRunning(tr) ->
          case cancel_pending(cancel) {
            True -> ExecCancelled(skip_call(tr, call, stamped, on_event))
            False -> {
              let id = call_id(call)
              let name = option.unwrap(call.name, "unknown")
              on_event(ToolCallAssembled(id, name, call.arguments, stamped))
              let #(ok, content) = case tool_calls.is_complete(call) {
                False -> #(False, render_error("incomplete tool call"))
                True ->
                  case tools.execute(specs, ctx, name, call.arguments) {
                    Ok(content) -> #(True, content)
                    Error(reason) -> #(False, render_error(reason))
                  }
              }
              on_event(ToolResultEvent(id, name, ok, content))
              ExecRunning(
                transcript.append_tool_result(
                  tr,
                  tool_call_id: id,
                  content: content,
                  ok: ok,
                )
                |> transcript.stamp(timing.wall_now_s()),
              )
            }
          }
      }
    })
  case state {
    ExecRunning(tr) -> ExecRoundDone(tr)
    ExecCancelled(tr) -> ExecRoundStopped(tr)
  }
}

/// Non-blocking poll of the turn's one-shot cancel subject. A queued Nil
/// means a Stop already landed — during a sibling tool's run, or inside a
/// codemode script (whose runner consumed the Nil to end the script and
/// re-signalled it; that re-signal is still what the LAST-call path
/// relies on, where the next stream call is the observer). The Nil is
/// consumed here and NOT re-signalled: a mid-round stop ends the turn
/// directly, before another model request is opened.
fn cancel_pending(cancel: Subject(Nil)) -> Bool {
  case process.receive(cancel, 0) {
    Ok(Nil) -> True
    Error(Nil) -> False
  }
}

/// Answer one assembled call with a synthetic failed result instead of
/// running it. The wire protocol requires a tool result for every
/// assistant tool call, so the transcript (and the thread's mirrored
/// `turn_view`) stay a valid request shape. The paired
/// `ToolCallAssembled` is still emitted — with the round's own stamp, as
/// everywhere: the mirror builds each call's entry from it, and the UI
/// keeps its call/result chip pairing.
fn skip_call(
  tr: Transcript,
  call: tool_calls.ToolCall,
  flushed_at: Option(Int),
  on_event: fn(LoopEvent) -> Nil,
) -> Transcript {
  let id = call_id(call)
  let name = option.unwrap(call.name, "unknown")
  on_event(ToolCallAssembled(id, name, call.arguments, flushed_at))
  let content = render_error("cancelled")
  on_event(ToolResultEvent(id, name, False, content))
  transcript.append_tool_result(
    tr,
    tool_call_id: id,
    content: content,
    ok: False,
  )
  |> transcript.stamp(timing.wall_now_s())
}

fn render_error(reason: String) -> String {
  json.object([#("error", json.string(reason))]) |> json.to_string
}

/// Stable id for a call even when the backend omitted one (the tool result
/// must reference the same id as the assistant message).
fn call_id(call: tool_calls.ToolCall) -> String {
  case call.id {
    Some(id) -> id
    None -> "call_" <> int.to_string(call.index)
  }
}

fn fold_stats(acc: StatsAcc, add: openai.StreamStats) -> StatsAcc {
  StatsAcc(
    ttft_ms: case acc.ttft_ms {
      Some(_) -> acc.ttft_ms
      None -> add.ttft_ms
    },
    duration_ms: acc.duration_ms + add.duration_ms,
    token_deltas: acc.token_deltas + add.token_deltas,
    reasoning_deltas: acc.reasoning_deltas + add.reasoning_deltas,
    tool_call_deltas: acc.tool_call_deltas + add.tool_call_deltas,
    events_parsed: acc.events_parsed + add.events_parsed,
    decode_errors: acc.decode_errors + add.decode_errors,
    saw_done: acc.saw_done || add.saw_done,
    // Keep only the latest completed round's usage: retaining an earlier
    // round's usage when a later round omits it would misreport stale tokens
    // as exact for a larger post-tool transcript and skew byte calibration.
    usage: add.usage,
  )
}

fn stats_to_openai(acc: StatsAcc) -> openai.StreamStats {
  openai.StreamStats(
    ttft_ms: acc.ttft_ms,
    duration_ms: acc.duration_ms,
    token_deltas: acc.token_deltas,
    reasoning_deltas: acc.reasoning_deltas,
    tool_call_deltas: acc.tool_call_deltas,
    events_parsed: acc.events_parsed,
    decode_errors: acc.decode_errors,
    saw_done: acc.saw_done,
    usage: acc.usage,
  )
}

fn error_string(error: openai.StreamError) -> String {
  case error {
    openai.Non200(status, body) ->
      "non-200 response: "
      <> int.to_string(status)
      <> ": "
      <> string.slice(body, 0, 200)
    openai.Transport(reason) -> "transport error: " <> reason
    openai.Decode(reason) -> "decode error: " <> reason
  }
}
