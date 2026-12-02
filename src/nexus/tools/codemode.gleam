//// The codemode tool (phases 1–3 of the codemode plan): the model
//// authors a Lua 5.3 script; the script calls nexus's sibling tools
//// through a host API, digests the results, and returns one compact
//// tool result — N tool round-trips collapse into one model turn.
////
//// Process model: `run` executes in the per-turn worker. It spawns a
//// dedicated engine child (linked, so turn teardown and worker death reap
//// it) that builds a sandboxed glua/Luerl VM and evaluates the script.
//// `text()`/`print()` events stream to the worker as they happen — each
//// individually acknowledged, so delivery is bounded and partial output
//// survives every failure mode — and the worker blocks in a select over `{engine reply, turn cancel subject, wall-clock deadline,
//// engine exit}` — cancel, timeout, and engine death (out of memory,
//// crash) all end the run and keep the partial output. The worker traps
//// exits for the duration (the engine is its only link) and consumes the
//// engine's exit message BEFORE restoring the flag, or the delayed
//// `killed` signal would take the worker down after the run.
////
//// Tool calls follow JavaScript's async idiom (a shape every model
//// already knows): `tools.<name>(args)` STARTS the call in its own
//// BEAM process — linked to the engine, under `safe_call`, so a
//// crashing tool settles as an error value instead of an engine death
//// — and returns an opaque handle, a promise. `await(h)` blocks for
//// the settle and returns the result text, or raises the tool's error
//// at the await site like an unhandled promise rejection; awaiting a
//// settled handle returns the cached outcome. `all_settled({h, ...})`
//// is preamble-Lua over `pcall(await, h)`: one array in input order,
//// each entry a VALUE (`{ok=true, result=...}` /
//// `{ok=false, error=...}` — allSettled). Starting calls before
//// awaiting them overlaps them (the `Promise.all` shape) because the
//// start is eager. Children never outlive the engine: links reap them
//// on every death path, and engine exit kills stragglers explicitly
//// because a NORMAL exit does not propagate to links. The tool-call
//// budget is drawn at START, not await — an unawaited call still
//// costs.
////
//// This module is deliberately a leaf — it must not import
//// `nexus/tools`: the registry (`tools.by_names`; `tools.default` is its
//// boot wrapper) builds the host list from the sibling specs and appends
//// the codemode tool itself, so codemode is structurally absent from its
//// own `tools` table (recursion guard) and the schema list stays frozen
//// per toolset — per boot for the default snapshot (KV-cache contract
//// rule 4).
////
//// Bounds (all documented in the tool description):
//// - wall-clock deadline (config, default 30 s; kill, not preemption),
//// - output cap (config; head and tail kept, omission noted; the
////   renderer's item/console separators are budgeted with their
////   segments — issue #53),
//// - tool-call budget (constant, 25 calls — bounds retained host results,
////   each already truncated by its own tool's limits),
//// - engine heap ceiling (`max_heap_size`, ~64 MiB in words — bounds the
////   pure-Lua allocation the call budget cannot see).

import gleam/dynamic/decode
import gleam/erlang/process.{type ExitMessage, type Subject, ExitMessage}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import glopenai/chat
import glopenai/shared.{FunctionObject}
import glua
import nexus/support/timing

/// Per-script tool-call budget: exceeding it fails the script. Bounds
/// retained host results at budget x per-tool truncation size.
const tool_call_budget = 25

/// Engine heap ceiling: ~64 MiB counted in 8-byte words. Exceeding it
/// kills the engine (reason `killed`), reported as `out of memory`.
const max_heap_words = 8_388_608

/// A failed script's reason line is capped so a Lua stacktrace can never
/// blow past the output budget from the error path alone.
const max_reason_chars = 2000

/// The task deadline sits this far inside the script's wall-clock
/// deadline: expiring early (rather than exactly at the deadline) lets
/// a script fold its partial settles and emit output BEFORE the
/// worker's kill fires — awaits settle `deadline exceeded` instead of
/// racing the reaper.
const batch_deadline_margin_us = 50_000

// ---------------------------------------------------------------------------
// Tool surface
// ---------------------------------------------------------------------------

/// Concise human-facing title for the bot-configuration UI (issue #162).
/// Never sent in the LLM request envelope.
pub const title =
  "Run sandboxed Lua scripts to call and combine other tools in parallel"

const description =
  "Run a Lua 5.3 script that calls this assistant's other tools and "
  <> "combines their results into one answer, using JavaScript's async "
  <> "idiom. In the script: tools.<name>(args) starts a tool call and "
  <> "returns a handle immediately (args is a Lua table shaped like "
  <> "that tool's JSON schema; the call runs while the script "
  <> "continues); await(handle) waits for it and returns the tool's "
  <> "result text (the string itself, not a table), or fails the "
  <> "script with the tool's error like an "
  <> "unhandled promise rejection; all_settled({handle, ...}) waits for "
  <> "a list of handles and returns one array in input order, each "
  <> "entry {ok = true, result = ...} or {ok = false, error = ...} — "
  <> "Promise.allSettled semantics; a failing entry never aborts the "
  <> "rest. Start the calls first, then await them, to run them in "
  <> "parallel. text(value) appends an output item (strings as-is, "
  <> "other values as JSON); print(...) appends console lines; each "
  <> "value the script returns becomes a trailing output item, same "
  <> "rendering as text(). Emit the answer once — via return OR via "
  <> "text()/print(); returning a value you already emitted duplicates "
  <> "it (there is no deduplication). "
  <> "Sandboxed Lua only: no io, files, os.execute, or code loading. "
  <> "Script source must be ASCII-only (the Lua compiler rejects "
  <> "non-ASCII literals; build such strings with string.char bytes — "
  <> "tool results may freely contain non-ASCII). "
  <> "Limits: wall-clock deadline (killed at the deadline, partial output "
  <> "kept), output size cap (head and tail kept), at most 25 tool calls "
  <> "started (awaited or not), bounded VM memory. Keep scripts small: "
  <> "fetch, filter, and summarize."

const parameters =
  "{\"type\":\"object\",\"properties\":{\"code\":{\"type\":"
  <> "\"string\",\"description\":\"Lua 5.3 source. tools.<name>(args) "
  <> "starts a call and returns a handle; await(handle) waits for its "
  <> "result; all_settled({...}) settles a batch; text(...) and "
  <> "print(...) for output; return the final answer.\"}},\"required\":"
  <> "[\"code\"]}"

/// One callable sibling tool, as seen from inside a script. Built by the
/// registry from the specs: `call` runs the tool synchronously in the
/// engine process and returns its (already sanitised, truncated) content.
/// Codemode itself never appears in this list — recursion guard.
pub type HostTool {
  HostTool(name: String, call: fn(String) -> Result(String, String))
}

/// The wire schema. `parameters` is parsed the same way as every other
/// tool schema (see http_fetch).
pub fn schema() -> chat.ChatCompletionTool {
  chat.FunctionTool(function: FunctionObject(
    name: "codemode",
    description: Some(description),
    parameters: option.from_result(json.parse(parameters, decode.dynamic)),
    strict: None,
  ))
}

/// Execute one codemode call. A COMPLETED script is tool content (`Ok`);
/// a FAILED script (script error, timeout, cancellation, engine death)
/// is an `Error` carrying the exact same formatted result — status line,
/// output items, console block, `Script error: …`. The agent loop marks
/// an errored tool result failed, so the UI chip renders red and the
/// persisted `ok` keeps it red across reload (the #44 convention);
/// the model still sees every byte of the failure detail, rendered by
/// the loop like any sibling tool error. A malformed CALL (missing
/// `code`) is also an `Error`, with a short message instead.
pub fn run(
  hosts hosts: List(HostTool),
  timeout_ms timeout_ms: Int,
  max_output_chars max_output_chars: Int,
  cancel cancel: Subject(Nil),
  arguments arguments: String,
) -> Result(String, String) {
  use code <- result.try(decode_code(arguments))
  let #(succeeded, content) =
    run_script(hosts, timeout_ms, max_output_chars, cancel, code)
  case succeeded {
    True -> Ok(content)
    False -> Error(content)
  }
}

fn decode_code(arguments: String) -> Result(String, String) {
  let decoder = {
    use code <- decode.field("code", decode.string)
    decode.success(code)
  }
  case json.parse(arguments, decode.dynamic) {
    Error(_) -> Error("codemode: invalid arguments JSON")
    Ok(dynamic) ->
      case decode.run(dynamic, decoder) {
        Ok(code) -> Ok(code)
        Error(_) -> Error("codemode: missing required string field 'code'")
      }
  }
}

// ---------------------------------------------------------------------------
// Worker side: spawn, select, kill, render
// ---------------------------------------------------------------------------

/// Events streamed by the engine child as they happen — each carried
/// event blocks the engine until the worker acknowledges it, so delivery
/// is bounded (the engine can never run more than one event ahead of the
/// worker; a spamming script cannot outpace `out_add` and grow the
/// worker's mailbox). `EngineDone` is always the engine's last send, so
/// anything queued before it (partial output) is consumed first.
type EngineEvent {
  TextOut(ack: Subject(Nil), text: String)
  ConsoleLine(ack: Subject(Nil), text: String)
  EngineDone(Result(Nil, String))
}

type WorkerMsg {
  FromEngine(EngineEvent)
  TurnCancelled
  EngineExit(ExitMessage)
}

/// How the worker's select loop ended.
type Ended {
  /// The engine reported a finished script (Ok) or a script failure with
  /// a formatted reason.
  EngineReported(Result(Nil, String))
  /// The engine died without reporting (out of memory, crash) — the
  /// exit reason distinguishes them.
  EngineDied(reason: process.ExitReason)
  Cancelled
  Deadline
}

fn run_script(
  hosts: List(HostTool),
  timeout_ms: Int,
  max_output_chars: Int,
  cancel: Subject(Nil),
  code: String,
) -> #(Bool, String) {
  let started_us = timing.now_us()
  let deadline_us = started_us + timeout_ms * 1000
  let events = process.new_subject()
  // Trap while the engine is linked: its exit (normal, killed by us, or
  // killed by max_heap_size) must arrive as a message, not a crash. The
  // engine is the worker's only link, so no other EXITs are expected —
  // any that appear are consumed and discarded below.
  let was_trapping = set_trap_exit(True)
  let engine =
    process.spawn(fn() { engine_main(events, hosts, deadline_us, code) })
  let #(ended, out) =
    await(engine, events, cancel, deadline_us, new_output(max_output_chars))
  // Kill first (a no-op on a dead engine), then consume the engine's exit
  // message while still trapping: restoring the flag first would let a
  // still-in-flight `killed` exit signal destroy this worker.
  process.kill(engine)
  let already_seen = case ended {
    EngineDied(_) -> True
    _ -> False
  }
  let _ = drain_exit(engine, already_seen)
  let _ = set_trap_exit(was_trapping)
  // The cancel subject is one-shot: every other path leaves a queued Nil
  // in place for the next select (a Stop during tool execution is
  // normally observed by the NEXT stream call). codemode consumed this
  // turn's Nil to end the run, so re-signal it — otherwise a Stop that
  // landed mid-script would vanish and the agent loop would issue
  // another model request on a now-empty subject (review finding).
  case ended {
    Cancelled -> process.send(cancel, Nil)
    _ -> Nil
  }
  let succeeded = case ended {
    EngineReported(Ok(_)) -> True
    _ -> False
  }
  #(succeeded, render(ended, elapsed_ms(started_us), out))
}

/// The worker's select loop: accumulate streamed output until the engine
/// reports, the turn is cancelled, the deadline passes, or the engine
/// dies. Exits from other pids (none expected) are discarded.
fn await(
  engine: process.Pid,
  events: Subject(EngineEvent),
  cancel: Subject(Nil),
  deadline_us: Int,
  out: Output,
) -> #(Ended, Output) {
  case in_ms(deadline_us) <= 0 {
    // Deadline already passed: stop draining stream events. A queued
    // event still wins the mailbox race over an (even zero) timeout,
    // so an engine producing events as fast as they are acked could
    // otherwise keep the loop fed forever past the deadline (review
    // clarification). One final non-blocking pass accepts a queued
    // Done/cancel/exit — a script that finished in time keeps its
    // result. A stream event that raced the deadline was still
    // produced in time, so it is acked and kept (partial output is
    // kept; backpressure bounds this to one segment, and Done can
    // never queue behind an un-acked stream event). Everything else
    // ends the run as Deadline.
    True ->
      case process.selector_receive(worker_selector(events, cancel), 0) {
        Ok(FromEngine(EngineDone(report))) -> #(EngineReported(report), out)
        Ok(TurnCancelled) -> #(Cancelled, out)
        Ok(EngineExit(ExitMessage(pid, reason))) if pid == engine -> #(
          EngineDied(reason),
          out,
        )
        Ok(FromEngine(TextOut(ack, text))) -> {
          process.send(ack, Nil)
          #(Deadline, out_add(out, Item(text)))
        }
        Ok(FromEngine(ConsoleLine(ack, text))) -> {
          process.send(ack, Nil)
          #(Deadline, out_add(out, Console(text)))
        }
        _ -> #(Deadline, out)
      }
    False ->
      case
        process.selector_receive(
          worker_selector(events, cancel),
          in_ms(deadline_us),
        )
      {
        Error(Nil) -> #(Deadline, out)
        Ok(FromEngine(EngineDone(report))) -> #(EngineReported(report), out)
        Ok(FromEngine(TextOut(ack, text))) -> {
          // Acknowledge before accumulating: the reply is O(1) and keeps
          // the engine's next event from queuing behind this one.
          process.send(ack, Nil)
          await(engine, events, cancel, deadline_us, out_add(out, Item(text)))
        }
        Ok(FromEngine(ConsoleLine(ack, text))) -> {
          process.send(ack, Nil)
          await(
            engine,
            events,
            cancel,
            deadline_us,
            out_add(out, Console(text)),
          )
        }
        Ok(TurnCancelled) -> #(Cancelled, out)
        Ok(EngineExit(ExitMessage(pid, reason))) if pid == engine -> #(
          EngineDied(reason),
          out,
        )
        Ok(EngineExit(_)) -> await(engine, events, cancel, deadline_us, out)
      }
  }
}

fn worker_selector(
  events: Subject(EngineEvent),
  cancel: Subject(Nil),
) -> process.Selector(WorkerMsg) {
  process.new_selector()
  |> process.select_map(events, FromEngine)
  |> process.select_map(cancel, fn(_) { TurnCancelled })
  |> process.select_trapped_exits(EngineExit)
}

/// Consume the engine's exit message (already seen when `await` reported
/// EngineDied). Other EXITs are discarded. Bounded: with a live link the
/// exit is always imminent (we killed the engine, or it just reported).
fn drain_exit(engine: process.Pid, seen: Bool) -> Bool {
  case seen {
    True -> True
    False ->
      case process.selector_receive(exit_selector(), 250) {
        Error(Nil) -> False
        Ok(EngineExit(ExitMessage(pid, _))) if pid == engine -> True
        Ok(_) -> drain_exit(engine, False)
      }
  }
}

fn exit_selector() -> process.Selector(WorkerMsg) {
  process.new_selector()
  |> process.select_trapped_exits(EngineExit)
}

fn in_ms(deadline_us: Int) -> Int {
  let left_ms = { deadline_us - timing.now_us() } / 1000
  case left_ms < 0 {
    True -> 0
    False -> left_ms
  }
}

fn elapsed_ms(started_us: Int) -> Int {
  { timing.now_us() - started_us } / 1000
}

fn render(ended: Ended, wall_ms: Int, out: Output) -> String {
  let status = case ended {
    EngineReported(Ok(_)) ->
      "Script completed (" <> int.to_string(wall_ms) <> " ms)"
    _ -> "Script failed (" <> int.to_string(wall_ms) <> " ms)"
  }
  let parts = case render_section(out, True) {
    "" -> []
    items -> [items]
  }
  let parts = case render_section(out, False) {
    "" -> parts
    console ->
      list.append(parts, [
        "<console_output>\n" <> console <> "\n</console_output>",
      ])
  }
  let parts = case ended {
    EngineReported(Ok(_)) -> parts
    _ -> list.append(parts, ["Script error: " <> failure_reason(ended)])
  }
  string.join([status, ..parts], "\n\n")
}

fn failure_reason(ended: Ended) -> String {
  let reason = case ended {
    EngineReported(Error(reason)) -> reason
    EngineReported(Ok(_)) -> "script completed"
    EngineDied(reason) ->
      // `Killed` here is the max_heap_size reaper (our own kill never
      // reaches this arm — those paths end as Deadline/Cancelled);
      // anything else is a genuine engine crash and must not be
      // misdiagnosed as out of memory (review finding).
      case reason {
        process.Killed -> "engine died (out of memory)"
        process.Normal -> "engine exited unexpectedly"
        process.Abnormal(_) -> "engine crashed"
      }
    Cancelled -> "cancelled"
    Deadline -> "timeout"
  }
  case string.length(reason) > max_reason_chars {
    True -> string.slice(reason, 0, max_reason_chars) <> "…"
    False -> reason
  }
}

// ---------------------------------------------------------------------------
// Bounded output accumulation
// ---------------------------------------------------------------------------

/// One kept output segment in arrival order.
type Segment {
  Item(String)
  Console(String)
}

/// Amortised O(1) functional queue (front in order, back reversed) so
/// evicting the oldest tail segment cannot go quadratic under a spamming
/// script.
type SegQueue {
  SegQueue(front: List(Segment), back: List(Segment))
}

/// Bounded accumulator: keeps a head and a tail of the arrival-ordered
/// segments under one shared character budget — the configured cap,
/// charged separator-inclusively (the joins `render_section` inserts
/// count against the cap, issue #53). A
/// segment that would overflow the head goes to the tail and SEALS the
/// head (arrival order must not invert: once anything overflows, later
/// segments always go to the tail, even if they would still fit the
/// head — review finding); the tail evicts its oldest segments (counted
/// per kind) once past the half-cap, so worker memory stays O(cap) no
/// matter how much the script emits.
type Output {
  Output(
    half_cap: Int,
    head: List(Segment),
    tail: SegQueue,
    head_charge: Int,
    tail_charge: Int,
    dropped_items: Int,
    dropped_console: Int,
    sealed: Bool,
  )
}

fn new_output(cap: Int) -> Output {
  // Degenerate caps (review finding): `cap / 2` rounds to zero, which
  // would erase every nonempty segment (all counted as omitted).
  // cap 0 keeps its suppress-everything meaning; cap 1 keeps exactly
  // one character — sealed from the start, so everything flows through
  // the tail and the eviction budget alone bounds output at 1 char.
  let #(half_cap, sealed) = case cap {
    0 -> #(0, True)
    1 -> #(1, True)
    _ -> #(cap / 2, False)
  }
  Output(
    half_cap: half_cap,
    head: [],
    tail: SegQueue([], []),
    head_charge: 0,
    tail_charge: 0,
    dropped_items: 0,
    dropped_console: 0,
    sealed: sealed,
  )
}

fn out_add(out: Output, seg: Segment) -> Output {
  case seg_size(seg) {
    // Empty segments carry nothing renderable and, at size zero, would
    // ALWAYS satisfy the head test below — retaining an unbounded list
    // under the cap (review finding). Drop them: text("") adds no item
    // and print("") no console line.
    0 -> out
    _ -> {
      // The segment budgets its separator WITH its text (issue #53):
      // render_section joins items with a blank line and console lines
      // with a newline, so those joins are part of the rendered output
      // and a separator can be the drop trigger just like a character.
      let charge = seg_charge(seg)
      // `sealed`: once anything has overflowed to the tail, the head is
      // frozen — a later segment that merely *fits* the head must still
      // go to the tail, or output renders out of arrival order with no
      // omission hint (review finding).
      case out.head_charge + charge <= out.half_cap && !out.sealed {
        True ->
          Output(
            ..out,
            head: [seg, ..out.head],
            head_charge: out.head_charge + charge,
          )
        False -> push_tail(out, seg, charge)
      }
    }
  }
}

fn push_tail(out: Output, seg: Segment, charge: Int) -> Output {
  // An oversized segment (separator-inclusive charge above the tail
  // budget) would evict itself and leave a marker-only result — a
  // single big item (e.g. a large host result) would vanish entirely
  // (review finding). Front-truncate it to the budget and count the
  // remainder among the omitted chars, so its head survives. A zero
  // budget keeps nothing. The truncated segment is charged at the
  // budget itself: its text fills the half with no room left to also
  // budget the join around it (issue #53) — at most one such segment
  // survives per section, so the render stays within cap + one
  // separator.
  let #(seg, charge, extra_items, extra_console) = case charge > out.half_cap {
    False -> #(seg, charge, 0, 0)
    True ->
      case out.half_cap {
        0 ->
          case seg {
            Item(_) -> #(seg, 0, seg_size(seg), 0)
            Console(_) -> #(seg, 0, 0, seg_size(seg))
          }
        budget -> {
          let kept = string.slice(seg_text(seg), 0, budget)
          // `charge > half_cap` means text + sep overflowed, so text can
          // still fit with room to spare — a 19-char item at a 20-char
          // half-budget truncates to itself and omits nothing (negative
          // counts would corrupt the omission note; cubic review on PR
          // #56).
          let dropped = int.max(seg_size(seg) - budget, 0)
          case seg {
            Item(_) -> #(Item(kept), budget, dropped, 0)
            Console(_) -> #(Console(kept), budget, 0, dropped)
          }
        }
      }
  }
  case charge {
    0 ->
      Output(
        ..out,
        sealed: True,
        dropped_items: out.dropped_items + extra_items,
        dropped_console: out.dropped_console + extra_console,
      )
    _ -> {
      let #(tail, tail_charge, dropped_items, dropped_console) =
        evict_loop(
          SegQueue(out.tail.front, [seg, ..out.tail.back]),
          out.tail_charge + charge,
          out.dropped_items + extra_items,
          out.dropped_console + extra_console,
          out.half_cap,
        )
      Output(
        ..out,
        sealed: True,
        tail: tail,
        tail_charge: tail_charge,
        dropped_items: dropped_items,
        dropped_console: dropped_console,
      )
    }
  }
}

fn seg_text(seg: Segment) -> String {
  case seg {
    Item(text) -> text
    Console(text) -> text
  }
}

fn evict_loop(
  tail: SegQueue,
  tail_charge: Int,
  dropped_items: Int,
  dropped_console: Int,
  half_cap: Int,
) -> #(SegQueue, Int, Int, Int) {
  case tail_charge > half_cap {
    False -> #(tail, tail_charge, dropped_items, dropped_console)
    True ->
      case seg_pop(tail) {
        Error(Nil) -> #(tail, tail_charge, dropped_items, dropped_console)
        Ok(#(seg, rest)) -> {
          let dropped = seg_size(seg)
          let #(dropped_items, dropped_console) = case seg {
            Item(_) -> #(dropped_items + dropped, dropped_console)
            Console(_) -> #(dropped_items, dropped_console + dropped)
          }
          // Subtract the segment's full separator-inclusive charge: the
          // counter counts charges, and subtracting only its text would
          // leave the separator units behind — phantom units that
          // over-evict real segments and, given enough one-character
          // spam, eventually evict the newest one (cubic review on
          // PR #56). Dropped stays in text chars: the omission note
          // counts content, not joins.
          evict_loop(
            rest,
            tail_charge - seg_charge(seg),
            dropped_items,
            dropped_console,
            half_cap,
          )
        }
      }
  }
}

fn seg_size(seg: Segment) -> Int {
  case seg {
    Item(text) -> string.length(text)
    Console(text) -> string.length(text)
  }
}

/// Separator `render_section` inserts AFTER this segment when another
/// one follows it in the same section: a blank line between output
/// items, a newline between console lines. Issue #53: these are part
/// of the rendered output, so every segment budgets its separator with
/// its text — otherwise 32,768 one-character items render ~98k chars
/// (~3x the cap) before status metadata. Charging every segment (not
/// all but each section's first) overcounts by at most one separator
/// per section, keeping the bound conservative without tracking
/// section positions through head sealing and tail eviction.
fn seg_sep(seg: Segment) -> Int {
  case seg {
    Item(_) -> 2
    Console(_) -> 1
  }
}

/// A segment's budgeted size: its text plus the join around it.
fn seg_charge(seg: Segment) -> Int {
  seg_size(seg) + seg_sep(seg)
}

fn seg_pop(q: SegQueue) -> Result(#(Segment, SegQueue), Nil) {
  case q.front {
    [seg, ..rest] -> Ok(#(seg, SegQueue(rest, q.back)))
    [] ->
      case list.reverse(q.back) {
        [] -> Error(Nil)
        [seg, ..rest] -> Ok(#(seg, SegQueue(rest, [])))
      }
  }
}

fn seg_queue_to_list(q: SegQueue) -> List(Segment) {
  list.append(q.front, list.reverse(q.back))
}

/// Render one section (items or console lines): head, an omission note
/// when this section lost characters, then tail.
fn render_section(out: Output, is_items: Bool) -> String {
  let #(dropped, pick, separator) = case is_items {
    True -> #(out.dropped_items, pick_item, "\n\n")
    False -> #(out.dropped_console, pick_console, "\n")
  }
  let head = list.filter_map(list.reverse(out.head), pick)
  let tail = list.filter_map(seg_queue_to_list(out.tail), pick)
  case dropped > 0 {
    False -> string.join(list.append(head, tail), separator)
    True ->
      string.join(
        list.flatten([
          head,
          ["[... " <> int.to_string(dropped) <> " chars omitted ...]"],
          tail,
        ]),
        separator,
      )
  }
}

fn pick_item(seg: Segment) -> Result(String, Nil) {
  case seg {
    Item(text) -> Ok(text)
    Console(_) -> Error(Nil)
  }
}

fn pick_console(seg: Segment) -> Result(String, Nil) {
  case seg {
    Item(_) -> Error(Nil)
    Console(text) -> Ok(text)
  }
}

// ---------------------------------------------------------------------------
// Engine child
// ---------------------------------------------------------------------------

/// Runs in the engine process: build the sandboxed VM, evaluate the
/// script (host calls run synchronously here), stream events to the
/// worker, report once. A death before the report is the worker's
/// `EngineDied` path.
fn engine_main(
  events: Subject(EngineEvent),
  hosts: List(HostTool),
  deadline_us: Int,
  code: String,
) -> Nil {
  let _ = set_max_heap_size(max_heap_words)
  let outcome = case glua.new_sandboxed(allow: []) {
    Error(setup_error) -> Error(glua.format_error(setup_error))
    Ok(lua) ->
      glua.run(lua, engine_action(events, hosts, deadline_us, code))
      |> result.map_error(safe_format_error)
  }
  // No task may outlive the script: unawaited handles' children are
  // linked, but links cover abnormal engine death only — a NORMAL exit
  // propagates nothing — so reap them explicitly before reporting (the
  // old call_all straggler kill, now the engine-exit path for every
  // task).
  let _ = kill_pending_tasks()
  process.send(events, EngineDone(outcome))
}

fn engine_action(
  events: Subject(EngineEvent),
  hosts: List(HostTool),
  deadline_us: Int,
  code: String,
) -> glua.Action(Nil, e) {
  use _ <- glua.then(install_hosts(events, hosts, deadline_us))
  use _ <- glua.then(glua.eval(code: preamble_lua))
  use values <- glua.then(glua.eval(code: code))
  emit_return_values(events, values)
}

/// Every value the script's `return` yields becomes a trailing output
/// item, in order, with `text()`'s rendering (strings as-is, other values
/// as JSON). `nil` values — and an absent `return` — add nothing. This is
/// a deliberate amendment after live-agent review (2026-11): keeping only
/// the first value silently discarded Lua's idiomatic multi-returns.
fn emit_return_values(
  events: Subject(EngineEvent),
  values: List(glua.Value),
) -> glua.Action(Nil, e) {
  case values {
    [] -> glua.success(Nil)
    [first, ..rest] -> {
      use text <- glua.then(render_value(first))
      case text {
        Some(text) -> emit_event(events, TextOut(_, text))
        None -> Nil
      }
      emit_return_values(events, rest)
    }
  }
}

/// Send one event and block until the worker acknowledges it: bounded
/// delivery (review finding — no backpressure). The engine can never run
/// more than one event ahead of the worker, so a spamming script cannot
/// fill the worker's mailbox. Runs in the engine process, so the ack
/// subject is engine-owned and `receive` is local. The timeout is a
/// safety valve only: the worker replies from its select loop (O(1)
/// accumulation) and cannot block on the engine, so the reply always
/// comes while both processes live (and if the worker died, the link
/// killed this engine first).
fn emit_event(
  events: Subject(EngineEvent),
  make: fn(Subject(Nil)) -> EngineEvent,
) -> Nil {
  let ack = process.new_subject()
  process.send(events, make(ack))
  let _ = process.receive(ack, within: 5000)
  Nil
}

fn install_hosts(
  events: Subject(EngineEvent),
  hosts: List(HostTool),
  deadline_us: Int,
) -> glua.Action(Nil, e) {
  use tools_tbl <- glua.then(build_tools_table(hosts, deadline_us))
  use _ <- glua.then(glua.set(keys: ["tools"], value: tools_tbl))
  use _ <- glua.then(glua.set(
    keys: ["text"],
    value: glua.function(text_fn(events)),
  ))
  use _ <- glua.then(glua.set(
    keys: ["print"],
    value: glua.function(print_fn(events)),
  ))
  use _ <- glua.then(glua.set(
    keys: ["__nexus_await_raw"],
    value: glua.function(await_raw_fn(deadline_us)),
  ))
  glua.success(Nil)
}

/// Build the `tools` table explicitly so it can carry a `__index`
/// metamethod: a missing name raises `unknown tool: <name>` right at the
/// access site (plain nil would surface later as Luerl's cryptic
/// "Undefined function: nil", and the recursion guard — `tools.codemode`
/// — names itself the same way).
fn build_tools_table(
  hosts: List(HostTool),
  deadline_us: Int,
) -> glua.Action(glua.Value, e) {
  use tools_tbl <- glua.then(glua.table([]))
  use _ <- glua.then(
    hosts
    |> list.map(fn(host) {
      glua.new_index(
        table: tools_tbl,
        key: glua.string(host.name),
        value: glua.function(task_start_fn(host, deadline_us)),
      )
    })
    |> list.fold(glua.success(Nil), fn(acc, action) {
      glua.then(acc, fn(_) { action })
    }),
  )
  glua.success(tools_tbl)
}

/// `tools.<name>(args_table)`: encode the args table to JSON with the
/// Lua-side encoder, then START the call eagerly — one linked child
/// under `safe_call` — and return an opaque handle, a promise. The
/// call runs from here on, independent of the script's control flow;
/// `await` blocks for it later, and a handle nothing awaits is killed
/// at engine exit. Starting a call draws the tool-call budget whether
/// or not the script ever awaits it (the counter cell and the handle
/// registry are engine-process-local, like the budget always was).
fn task_start_fn(
  host: HostTool,
  deadline_us: Int,
) -> fn(List(glua.Value)) -> glua.Action(List(glua.Value), glua.Never) {
  let name = host.name
  let call = host.call
  fn(args) {
    // Budget before the deadline short-circuit: a near-deadline script
    // must not mint uncounted handles (the call_all rule carried over —
    // deadline-exceeded settles still draw budget).
    case counter_next("nexus_codemode_tool_calls") > tool_call_budget {
      True -> glua.error(budget_error())
      False ->
        glua.call_function_by_name(keys: ["__nexus_encode_args"], args: args)
        |> glua.then(fn(values) {
          use encoded <- glua.then(case values {
            [first, ..] -> glua.dereference(ref: first, using: decode.string)
            [] -> glua.success("{}")
          })
          let id = int.to_string(counter_next("nexus_codemode_task_id"))
          case task_wait_ms(deadline_us) {
            // No usable time left (inside the wrap-up margin): hand back
            // an already-settled handle without spawning — the worker's
            // kill is due.
            0 -> {
              task_put_settled(id, TaskErr("deadline exceeded"))
              handle_action(id, name)
            }
            _ -> {
              // Eager start: linked to this engine so worker kill,
              // deadline kill, cancel, and the max-heap reaper all reap
              // the child; the engine owns the subject, so `await`'s
              // receive (also engine-side) is legal. Only this single
              // host's `call` closure is copied into the child, never the
              // full sibling host list.
              let results = process.new_subject()
              let pid =
                process.spawn(fn() { task_child(call, encoded, results) })
              task_put_pending(id, results, pid)
              handle_action(id, name)
            }
          }
        })
    }
  }
}

/// The handle value handed to Lua: an opaque marker table. `name` rides
/// along only so an unawaited handle can render a pointed hint.
fn handle_action(id: String, name: String) -> glua.Action(List(glua.Value), e) {
  use handle <- glua.then(
    glua.table([
      #(glua.string("__nexus_task"), glua.string(id)),
      #(glua.string("name"), glua.string(name)),
    ]),
  )
  glua.success([handle])
}

fn budget_error() -> String {
  "tool call budget exceeded (" <> int.to_string(tool_call_budget) <> " calls)"
}

// ---------------------------------------------------------------------------
// Handles: task children, await, settle
// ---------------------------------------------------------------------------

/// One task's settled outcome — errors are VALUES, so a crashing or
/// failing tool never takes the engine down; `await` re-raises them as
/// Lua errors at the await site, and `all_settled` folds them as data.
type TaskOutcome {
  TaskOk(content: String)
  TaskErr(reason: String)
}

/// A task child's report to the engine: just its outcome (the subject
/// is per-task, so no index is needed).
type TaskMsg {
  TaskMsg(outcome: TaskOutcome)
}

/// One task's child: run the host closure under `safe_call` (a crash
/// becomes an error value — nothing a tool can do takes the engine
/// down), report, exit. The child always exits normally.
fn task_child(
  call: fn(String) -> Result(String, String),
  arguments: String,
  results: Subject(TaskMsg),
) -> Nil {
  // The same heap ceiling the engine sets for itself: a sibling tool
  // that balloons an intermediate or result is killed HERE (the link
  // then takes the engine, reported as out of memory) instead of
  // allocating uncapped in a child the engine's own flag never covers
  // (review on #105 -- children used to inherit no ceiling at all).
  let _ = set_max_heap_size(max_heap_words)
  let outcome = case safe_call(fn() { call(arguments) }) {
    Ok(Ok(content)) -> TaskOk(content)
    Ok(Error(reason)) -> TaskErr(reason)
    Error(crash) -> TaskErr(crash)
  }
  process.send(results, TaskMsg(outcome))
}

/// `__nexus_await_raw(handle)`: settle the task and return its outcome
/// as plain VALUES — `(true, result)` or `(false, reason)` — never an
/// error. The preamble's `await` wrapper turns the failure into a real
/// Lua `error()`; raising Lua-side is what keeps the message CLEAN under
/// pcall (a host-side glua.error surfaces to Luerl as glua's wrapped
/// error term, which pcall would hand back as an unformattable tuple).
fn await_raw_fn(
  deadline_us: Int,
) -> fn(List(glua.Value)) -> glua.Action(List(glua.Value), glua.Never) {
  fn(args) {
    case args {
      [value, ..] ->
        glua.call_function_by_name(keys: ["__nexus_task_id"], args: [value])
        |> glua.then(fn(values) {
          use id <- glua.then(case values {
            [first, ..] ->
              glua.dereference(
                ref: first,
                using: decode.optional(decode.string),
              )
            [] -> glua.success(None)
          })
          let outcome = case id {
            Some(id) -> settle_task(id, deadline_us)
            None -> TaskErr(await_usage())
          }
          case outcome {
            TaskOk(content) ->
              glua.success([glua.bool(True), glua.string(content)])
            TaskErr(reason) ->
              glua.success([glua.bool(False), glua.string(reason)])
          }
        })
      [] -> glua.success([glua.bool(False), glua.string(await_usage())])
    }
  }
}

fn await_usage() -> String {
  "await expects a tool call handle, e.g. await(tools.<name>(args))"
}

/// Resolve one handle to its outcome, blocking up to the task deadline
/// (the script deadline less the wrap-up margin, so a partial fold can
/// emit before the worker's kill). First settle wins and is cached: a
/// second await — or all_settled after await — gets the same outcome
/// instantly.
fn settle_task(id: String, deadline_us: Int) -> TaskOutcome {
  case task_get(id) {
    Ok(TaskSettled(outcome)) -> outcome
    Ok(TaskPending(subject, pid)) ->
      case task_wait_ms(deadline_us) {
        0 -> finish_deadline(id, pid)
        ms ->
          case process.receive(subject, within: ms) {
            Ok(TaskMsg(outcome)) -> {
              task_put_settled(id, outcome)
              outcome
            }
            Error(Nil) -> finish_deadline(id, pid)
          }
      }
    Error(Nil) -> TaskErr(await_usage())
  }
}

fn finish_deadline(id: String, pid: process.Pid) -> TaskOutcome {
  // Unlink first: killing through the link would deliver EXIT(killed)
  // to the engine, which does not trap.
  process.unlink(pid)
  process.kill(pid)
  task_put_settled(id, TaskErr("deadline exceeded"))
  TaskErr("deadline exceeded")
}

/// Milliseconds left before the task deadline — the script deadline
/// less the wrap-up margin — rounded up, floored at 1 ms while time
/// remains, and 0 when nothing usable is left (what stops the settle
/// and the spawn short-circuit). Rounding up keeps a sub-millisecond
/// remainder from expiring a task that still has time.
fn task_wait_ms(deadline_us: Int) -> Int {
  let remaining_us = deadline_us - batch_deadline_margin_us - timing.now_us()
  case remaining_us <= 0 {
    True -> 0
    False -> int.max({ remaining_us + 999 } / 1000, 1)
  }
}

/// `text(value)`: append one output item — strings as-is, other values as
/// JSON (rendered Lua-side, so hostile text passes through as data).
fn text_fn(
  events: Subject(EngineEvent),
) -> fn(List(glua.Value)) -> glua.Action(List(glua.Value), glua.Never) {
  fn(args) {
    case args {
      [value, ..] ->
        render_value(value)
        |> glua.then(fn(text) {
          case text {
            Some(text) -> emit_event(events, TextOut(_, text))
            None -> Nil
          }
          glua.success([glua.nil()])
        })
      [] -> glua.success([glua.nil()])
    }
  }
}

/// Overridden `print(...)`: each argument rendered (strings as-is, other
/// values as JSON), tab-joined, appended to the console block.
fn print_fn(
  events: Subject(EngineEvent),
) -> fn(List(glua.Value)) -> glua.Action(List(glua.Value), glua.Never) {
  fn(args) {
    render_values(args)
    |> glua.then(fn(parts) {
      emit_event(events, ConsoleLine(_, string.join(parts, "\t")))
      glua.success([])
    })
  }
}

/// Render one Lua value as output text (strings as-is, other values as
/// JSON, nil as no item). Generic in the action's error type so both the
/// Never-constrained host functions and the engine tail can reuse it.
fn render_value(value: glua.Value) -> glua.Action(Option(String), e) {
  glua.call_function_by_name(keys: ["__nexus_render"], args: [value])
  |> glua.then(fn(values) {
    case values {
      [first, ..] ->
        glua.dereference(ref: first, using: decode.optional(decode.string))
      [] -> glua.success(None)
    }
  })
}

fn render_values(
  values: List(glua.Value),
) -> glua.Action(List(String), glua.Never) {
  case values {
    [] -> glua.success([])
    [first, ..rest] -> {
      use text <- glua.then(render_value(first))
      use rest_texts <- glua.then(render_values(rest))
      glua.success([option.unwrap(text, "nil"), ..rest_texts])
    }
  }
}

// ---------------------------------------------------------------------------
// Lua-side value rendering (installed as globals by the preamble)
// ---------------------------------------------------------------------------

/// Pure-Lua JSON encoder + renderer, evaluated before the user script.
/// Encoding happens inside the VM so hostile strings pass through as data
/// and Gleam never has to walk Luerl heap terms (a cyclic table would
/// crash a dereference; here it just raises a normal Lua error). Written
/// without backslash literals (`string.char(92)`) so it embeds cleanly in
/// a Gleam string. Keys are sorted for deterministic output.
const preamble_lua =
  "local bs = string.char(92)"
  <> "\nlocal esc = {}"
  <> "\nesc[string.char(34)] = bs .. string.char(34)"
  <> "\nesc[bs] = bs .. bs"
  <> "\nesc[string.char(8)] = bs .. 'b'"
  <> "\nesc[string.char(12)] = bs .. 'f'"
  <> "\nesc[string.char(10)] = bs .. 'n'"
  <> "\nesc[string.char(13)] = bs .. 'r'"
  <> "\nesc[string.char(9)] = bs .. 't'"
  <> "\nlocal pattern = '[%c' .. string.char(34) .. bs .. ']'"
  <> "\n-- Forward-declared locals: Luerl 1.5's `local function f` sugar does"
  <> "\n-- not bind the name inside its own body, so recursive encoders must"
  <> "\n-- use the explicit `local f; f = function ...` form."
  <> "\nlocal q"
  <> "\nq = function(s)"
  <> "\n  local out = string.gsub(s, pattern, function(c)"
  <> "\n    local m = esc[c]"
  <> "\n    if m then return m end"
  <> "\n    return string.format(bs .. 'u%04x', string.byte(c))"
  <> "\n  end)"
  <> "\n  return string.char(34) .. out .. string.char(34)"
  <> "\nend"
  <> "\nlocal enc"
  <> "\nenc = function(v, depth)"
  <> "\n  if depth > 24 then error('cannot encode: table nesting too deep') end"
  <> "\n  local t = type(v)"
  <> "\n  if t == 'string' then return q(v) end"
  <> "\n  if t == 'number' then return tostring(v) end"
  <> "\n  if t == 'boolean' then"
  <> "\n    if v then return 'true' end"
  <> "\n    return 'false'"
  <> "\n  end"
  <> "\n  if t == 'function' then return q('<function>') end"
  <> "\n  if t ~= 'table' then return q(tostring(v)) end"
  <> "\n  local n = #v"
  <> "\n  local arr = n > 0"
  <> "\n  if arr then"
  <> "\n    for i = 1, n do"
  <> "\n      if v[i] == nil then"
  <> "\n        arr = false"
  <> "\n        break"
  <> "\n      end"
  <> "\n    end"
  <> "\n  end"
  <> "\n  if arr then"
  <> "\n    -- Dense 1..n; still an array only if no key falls outside it:"
  <> "\n    -- a mixed table like {'a', status = 'b'} must encode as an"
  <> "\n    -- object, not silently drop its named fields."
  <> "\n    for k in pairs(v) do"
  <> "\n      if type(k) ~= 'number' or k < 1 or k > n or k % 1 ~= 0 then"
  <> "\n        arr = false"
  <> "\n        break"
  <> "\n      end"
  <> "\n    end"
  <> "\n  end"
  <> "\n  if arr then"
  <> "\n    local parts = {}"
  <> "\n    for i = 1, n do"
  <> "\n      parts[i] = enc(v[i], depth + 1)"
  <> "\n    end"
  <> "\n    return '[' .. table.concat(parts, ',') .. ']'"
  <> "\n  end"
  <> "\n  local keys = {}"
  <> "\n  for k in pairs(v) do"
  <> "\n    keys[#keys + 1] = k"
  <> "\n  end"
  <> "\n  table.sort(keys, function(a, b)"
  <> "\n    return tostring(a) < tostring(b)"
  <> "\n  end)"
  <> "\n  local parts = {}"
  <> "\n  for i, k in ipairs(keys) do"
  <> "\n    parts[i] = q(tostring(k)) .. ':' .. enc(v[k], depth + 1)"
  <> "\n  end"
  <> "\n  return '{' .. table.concat(parts, ',') .. '}'"
  <> "\nend"
  <> "\nfunction __nexus_encode_args(v)"
  <> "\n  if v == nil then return '{}' end"
  <> "\n  return enc(v, 0)"
  <> "\nend"
  <> "\nfunction __nexus_render(v)"
  <> "\n  if v == nil then return nil end"
  <> "\n  if type(v) == 'string' then return v end"
  <> "\n  -- rawget, not a plain lookup: indexing with '__nexus_task' must"
  <> "\n  -- bypass metamethods, or rendering a table with a raising"
  <> "\n  -- __index (the tools table itself) errors 'unknown tool:"
  <> "\n  -- __nexus_task' instead of rendering (review on #105)."
  <> "\n  if type(v) == 'table' and rawget(v, '__nexus_task') ~= nil then"
  <> "\n    -- An unawaited handle rendered as data would be useless JSON;"
  <> "\n    -- say what it is so the classic missing-await bug self-describes"
  <> "\n    -- (rendering is the ONLY thing a handle is good for besides await)."
  <> "\n    local nm = rawget(v, 'name')"
  <> "\n    if type(nm) == 'string' then"
  <> "\n      return 'unawaited ' .. nm .. ' result - wrap in await(...)'"
  <> "\n    end"
  <> "\n    return 'unawaited tool result - wrap in await(...)'"
  <> "\n  end"
  <> "\n  return enc(v, 0)"
  <> "\nend"
  <> "\nfunction __nexus_task_id(h)"
  <> "\n  if type(h) == 'table' and type(rawget(h, '__nexus_task')) == 'string' then"
  <> "\n    return rawget(h, '__nexus_task')"
  <> "\n  end"
  <> "\n  return nil"
  <> "\nend"
  <> "\n-- The tools table's __index raises Lua-side so the message stays"
  <> "\n-- clean under pcall (same reason as await): a missing name must"
  <> "\n-- fail at the ACCESS site -- plain nil would surface later as"
  <> "\n-- Luerl's cryptic 'Undefined function: nil' -- and tools.codemode"
  <> "\n-- names itself the same way (the recursion guard: codemode is"
  <> "\n-- structurally absent from its own host list)."
  <> "\nsetmetatable(tools, {__index = function(_, k)"
  <> "\n  error('unknown tool: ' .. tostring(k), 2)"
  <> "\nend})"
  <> "\n-- await = value-or-throw over the host's never-raising raw form."
  <> "\n-- error() is raised LUA-SIDE on purpose: it surfaces to pcall as a"
  <> "\n-- clean {error_call} message, where a host-side glua.error would"
  <> "\n-- arrive wrapped in glua's action-error term and pcall would hand"
  <> "\n-- back an unformattable tuple. Level 2 blames the await CALLER."
  <> "\nawait = function(h)"
  <> "\n  local ok, v = __nexus_await_raw(h)"
  <> "\n  if ok then return v end"
  <> "\n  error(v, 2)"
  <> "\nend"
  <> "\n-- all_settled({h, ...}) is the Promise.allSettled of handles: each"
  <> "\n-- entry settles as a VALUE (the calls already run in their own"
  <> "\n-- processes, so awaiting in input order is still parallel). Handle"
  <> "\n-- extraction happens in __nexus_task_id/await, so a non-handle entry"
  <> "\n-- settles {ok = false, error = ...} instead of failing the script —"
  <> "\n-- but a non-array argument is a script error, like a malformed call."
  <> "\nall_settled = function(handles)"
  <> "\n  if type(handles) ~= 'table' then"
  <> "\n    error('all_settled wants a table of handles')"
  <> "\n  end"
  <> "\n  local n = #handles"
  <> "\n  local count = 0"
  <> "\n  for k in pairs(handles) do"
  <> "\n    count = count + 1"
  <> "\n    if type(k) ~= 'number' or k % 1 ~= 0 or k < 1 or k > n then"
  <> "\n      error('all_settled wants a dense 1-based array')"
  <> "\n    end"
  <> "\n  end"
  <> "\n  if count ~= n then"
  <> "\n    error('all_settled wants a dense 1-based array')"
  <> "\n  end"
  <> "\n  local out = {}"
  <> "\n  for i = 1, n do"
  <> "\n    local ok, v = pcall(await, handles[i])"
  <> "\n    if ok then"
  <> "\n      out[i] = {ok = true, result = v}"
  <> "\n    else"
  <> "\n      out[i] = {ok = false, error = v}"
  <> "\n    end"
  <> "\n  end"
  <> "\n  return out"
  <> "\nend"
  <> "\n-- string.gmatch: Luerl 1.5 ships only a stub that raises badarg on"
  <> "\n-- every call (upstream rvirding/luerl#150), so build it here on top of"
  <> "\n-- find+match, which the VM does implement. Semantics follow Lua 5.3"
  <> "\n-- lstrlib.c gmatch_aux: resume just past the previous match, advance one"
  <> "\n-- position on an empty match, and skip an empty match landing exactly at"
  <> "\n-- the previous match's end (the e != lastmatch guard) -- without it,"
  <> "\n-- zero-or-more patterns would re-yield the empty match sitting at the"
  <> "\n-- previous match's end. Yields keep captures"
  <> "\n-- as multiple loop values, or the whole match when there are none."
  <> "\nstring.gmatch = function(s, p)"
  <> "\n  if type(s) ~= 'string' then"
  <> "\n    error('bad argument #1 to gmatch (string expected)')"
  <> "\n  end"
  <> "\n  if type(p) ~= 'string' then"
  <> "\n    error('bad argument #2 to gmatch (string expected)')"
  <> "\n  end"
  <> "\n  -- gmatch never strips a leading anchor: Lua's gmatch_aux hands the"
  <> "\n  -- pattern to match() untouched, where '^' has no case and falls"
  <> "\n  -- through to a literal '^' comparison (str_find_aux is what strips"
  <> "\n  -- '^' for find/match, and gmatch does not call it). Escaping it here"
  <> "\n  -- keeps find faithful: its engine would otherwise anchor '^' at"
  <> "\n  -- every init, since find searches from a freshly sliced substring."
  <> "\n  if p:sub(1, 1) == '^' then"
  <> "\n    p = '%^' .. p:sub(2)"
  <> "\n  end"
  <> "\n  local n = #s"
  <> "\n  local init = 1"
  <> "\n  local lastmatch = nil"
  <> "\n  return function()"
  <> "\n    while init <= n + 1 do"
  <> "\n      local vals = {string.find(s, p, init)}"
  <> "\n      local a = vals[1]"
  <> "\n      if a == nil then return nil end"
  <> "\n      local b = vals[2]"
  <> "\n      if lastmatch ~= nil and b + 1 == lastmatch then"
  <> "\n        init = init + 1"
  <> "\n      else"
  <> "\n        lastmatch = b + 1"
  <> "\n        if b < a then init = a + 1 else init = b + 1 end"
  <> "\n        -- find carries the captures after its two positions. The yield"
  <> "\n        -- cannot go through string.match: Luerl's match rejects init >"
  <> "\n        -- len, while real Lua still allows the final empty match at"
  <> "\n        -- len+1 (and position captures like () there)."
  <> "\n        local ncaps = #vals - 2"
  <> "\n        if ncaps <= 0 then"
  <> "\n          return string.sub(s, a, b)"
  <> "\n        end"
  <> "\n        return table.unpack(vals, 3, ncaps + 2)"
  <> "\n      end"
  <> "\n    end"
  <> "\n    return nil"
  <> "\n  end"
  <> "\nend"

// ---------------------------------------------------------------------------
// Erlang FFI (src/nexus_codemode_ffi.erl)
// ---------------------------------------------------------------------------

@external(erlang, "nexus_codemode_ffi", "set_max_heap_size_words")
fn set_max_heap_size(words: Int) -> Int

@external(erlang, "nexus_codemode_ffi", "set_trap_exit")
fn set_trap_exit(trap: Bool) -> Bool

@external(erlang, "nexus_codemode_ffi", "counter_next")
fn counter_next(key: String) -> Int

/// glua's error formatter crashes on Lua runtime type errors (see the
/// FFI); this wrapper keeps a script type error a script FAILURE —
/// formatted reason line, partial output — instead of an engine crash.
@external(erlang, "nexus_codemode_ffi", "safe_format_error")
fn safe_format_error(error: e) -> String

/// One task's registry entry, held in the engine's process dictionary
/// (the same per-process mutable-cell pattern as the budget counter):
/// pending — its private subject and child — until settled, then the
/// cached outcome, which is what makes double-await instant.
type TaskEntry {
  TaskPending(subject: Subject(TaskMsg), pid: process.Pid)
  TaskSettled(outcome: TaskOutcome)
}

@external(erlang, "nexus_codemode_ffi", "task_put_pending")
fn task_put_pending(
  id: String,
  subject: Subject(TaskMsg),
  pid: process.Pid,
) -> Nil

@external(erlang, "nexus_codemode_ffi", "task_put_settled")
fn task_put_settled(id: String, outcome: TaskOutcome) -> Nil

@external(erlang, "nexus_codemode_ffi", "task_get")
fn task_get(id: String) -> Result(TaskEntry, Nil)

/// Kill every still-pending task child at engine exit — the explicit
/// straggler reap (see engine_main).
@external(erlang, "nexus_codemode_ffi", "kill_pending_tasks")
fn kill_pending_tasks() -> Nil

/// Run a host closure, turning a crash into `Error("host crashed: …")`
/// so a task child always reports a value instead of dying (and taking
/// the engine down through the link).
@external(erlang, "nexus_codemode_ffi", "safe_call")
fn safe_call(
  thunk: fn() -> Result(String, String),
) -> Result(Result(String, String), String)
