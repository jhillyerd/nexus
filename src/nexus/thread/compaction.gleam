//// Pure context compaction logic and `/compact` slash-command parsing
//// (`docs/plans/completed/context-compaction.md` §5.2, §5.3, §7.1).
////
//// Mirrors `nexus/thread/utility`: zero actor imports, fully offline-testable, and
//// rides the single `nexus/thread/transcript` encode path with the thread's frozen
//// envelope (`loop.frozen_options`) so cache-capable backends reuse the
//// already-cached prompt prefix up to `cutoff_index`.
////
//// Strict role alternation guarantee:
//// - `pick_cutoff` enforces BOTH sides of the cut boundary:
////   - left (`messages[cutoff_index - 1]`): plain `AssistantMessage` or
////     `ToolMessage` (never `UserMessage`, including env roster lines and
////     retained failed-turn user messages, and never an unfulfilled tool-call
////     assistant message), so appending the `user`-role compaction instruction
////     always alternates cleanly;
////   - right (`cutoff_index == total_len` or `messages[cutoff_index]` is a
////     non-system `UserMessage`), so the kept tail never splits a tool round
////     or strands a system roster line at the head of the active window.

import gleam/erlang/process.{type Subject}
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import glopenai/chat
import nexus/llm/openai
import nexus/thread/transcript.{type Options, type Transcript}

/// Slash command parsed from the composer input.
pub type Command {
  Compact(focus: Option(String))
}

/// Why `pick_cutoff` refused compaction.
pub type PickError {
  NothingToCompact
}

/// Maximum character length accepted for `/compact <focus>` instructions
/// (~250 tokens, fitting comfortably inside the 512-token instruction headroom).
pub const max_focus_chars = 1000

/// Minimum `max_completion_tokens` granted to the summarization call.
pub const min_summary_max_tokens = 512

/// Default kept-tail token budget for manual `/compact` when `context_window`
/// is unconfigured (`None`).
pub const default_keep_tail_tokens = 4000

/// Lower bound for kept-tail token budget when `context_window` is configured
/// and `keep_tail_pct > 0`.
pub const min_keep_tail_tokens = 2000

/// Upper bound for kept-tail token budget when `context_window` is configured.
pub const max_keep_tail_tokens = 16_000

/// Defensive global character ceiling on stored summary size when
/// `context_window` is `None`.
pub const max_summary_chars_unbounded = 32_000

/// Minimum trimmed character length for a usable compaction summary.
pub const min_summary_chars = 8

const min_bytes_per_token = 2.0

const max_bytes_per_token = 6.0

// ---------------------------------------------------------------------------
// Phase 3: auto-compaction trigger math (§5.2)
// ---------------------------------------------------------------------------

/// Token headroom reserved for the compaction instruction itself, the
/// checkpoint framing pair, and a capped `/compact` focus note — subtracted
/// (beside `summary_max_tokens`) from `context_window` so the piggybacked
/// summarization call always fits inside the budget.
pub const instruction_headroom_tokens = 512

/// The token count at which post-turn auto-compaction fires, or `None` when
/// no auto-compaction can ever fit (`context_window` unset, or the reserve
/// consumes the whole budget — impossible under the `4096`-token floor,
/// defensive guard).
///
/// `trigger_at = min(limit * threshold_pct / 100, limit - reserve)` where
/// `reserve = summary_max_tokens + 512`, and auto-compaction stays disabled
/// (not negative-triggered) when that would be `<= 0`.
pub fn trigger_at(
  threshold_pct: Int,
  cfg_max_tokens: Int,
  context_window: Option(Int),
) -> Option(Int) {
  case context_window {
    None -> None
    Some(limit) if limit > 0 -> {
      let reserve =
        summary_max_tokens(cfg_max_tokens, Some(limit))
        + instruction_headroom_tokens
      case reserve < limit {
        False -> None
        True -> {
          let at = int.min({ limit * threshold_pct } / 100, limit - reserve)
          case at > 0 {
            True -> Some(at)
            False -> None
          }
        }
      }
    }
    _ -> None
  }
}

/// Whether a committed turn's active token count should arm the post-turn
/// auto-compaction debounce (Phase 3). Threads without a context budget
/// never auto-arm — they rely on manual `/compact` and overflow recovery.
pub fn should_auto_compact(
  threshold_pct: Int,
  cfg_max_tokens: Int,
  tokens: Int,
  context_window: Option(Int),
) -> Bool {
  case trigger_at(threshold_pct, cfg_max_tokens, context_window) {
    Some(at) -> tokens >= at
    None -> False
  }
}

// ---------------------------------------------------------------------------
// Phase 3: reactive overflow detection (§6.4)
// ---------------------------------------------------------------------------

/// Substrings (lowercased match) of HTTP 400 bodies that mean the request
/// exceeded the model's context length. Deliberately conservative: recovery
/// is destructive (it compacts), so a wrong match costs a user's context.
const overflow_markers = [
  "context_length_exceeded",
  "maximum context length",
  "exceeds the available context size",
  "too many tokens",
  "exceeds the context window",
  "prompt is too long",
  "input length exceeds context",
]

/// True when a turn's `StreamErrored` reason is an HTTP 400 whose body says
/// the request exceeded the model's context length (the Phase 3 reactive
/// recovery trigger). Matches ONLY the 400-with-keyword shape — never a
/// decode, timeout, or transport failure, and never a 4xx with other
/// wording (those are surfaced unchanged and logged unmatched at 400 for
/// operator coverage). The reason string is `loop.error_string`'s truncated
/// form ("non-200 response: 400: <first 200 body chars>").
pub fn is_overflow_error(reason: String) -> Bool {
  case string.starts_with(reason, "non-200 response: 400:") {
    False -> False
    True -> {
      let lowered = string.lowercase(reason)
      list.any(overflow_markers, fn(marker) { string.contains(lowered, marker) })
    }
  }
}

/// True when the reason is an HTTP 400 that did NOT match any overflow
/// marker — the operator-coverage signal for `log.warn` (§6.4 matching
/// discipline).
pub fn is_unmatched_400(reason: String) -> Bool {
  string.starts_with(reason, "non-200 response: 400:")
  && !is_overflow_error(reason)
}

// ---------------------------------------------------------------------------
// Slash command parser (§7.1)
// ---------------------------------------------------------------------------

/// Parse composer input for `/compact [focus]`.
///
/// Strict matching rule so ordinary messages starting with `/` (such as
/// `/etc/hosts` or `/compact-notes`) are never swallowed:
/// - `"/compact"` (after trim) → `Some(Compact(None))`
/// - `"/compact"` followed by ASCII whitespace (` `, `\t`, `\n`, `\r`) →
///   `Some(Compact(non_empty_trim(rest)))`
/// - anything else → `None`
pub fn parse_command(input: String) -> Option(Command) {
  let trimmed = string.trim(input)
  case trimmed {
    "/compact" -> Some(Compact(None))
    "/compact " <> rest
    | "/compact\t" <> rest
    | "/compact\n" <> rest
    | "/compact\r" <> rest ->
      case string.trim(rest) {
        "" -> Some(Compact(None))
        focus -> Some(Compact(Some(focus)))
      }
    _ -> None
  }
}

/// Validate and normalize optional `/compact` focus instructions before
/// starting compaction. Whitespace-only strings normalize to `Ok(None)`;
/// inputs exceeding `max_focus_chars` fail with `Error(max_focus_chars)`.
pub fn validate_focus(focus: Option(String)) -> Result(Option(String), Int) {
  case focus {
    None -> Ok(None)
    Some(raw) ->
      case string.trim(raw) {
        "" -> Ok(None)
        trimmed ->
          case string.length(trimmed) > max_focus_chars {
            True -> Error(max_focus_chars)
            False -> Ok(Some(trimmed))
          }
      }
  }
}

// ---------------------------------------------------------------------------
// Token budget helpers (§5.2, §5.3)
// ---------------------------------------------------------------------------

/// Compute `summary_max_tokens` for the summarization call:
/// - `Some(limit)`: `min(cfg_max_tokens, max(512, limit / 4))`
/// - `None`: `max(512, cfg_max_tokens)`
pub fn summary_max_tokens(
  cfg_max_tokens: Int,
  context_window: Option(Int),
) -> Int {
  let max_tok = int.max(min_summary_max_tokens, cfg_max_tokens)
  case context_window {
    Some(limit) if limit > 0 ->
      int.min(max_tok, int.max(min_summary_max_tokens, limit / 4))
    _ -> max_tok
  }
}

/// Compute the kept-tail token budget from `NEXUS_COMPACTION_KEEP_TAIL_PCT`
/// and the thread's optional frozen `context_window`:
/// - `keep_tail_pct <= 0`: `0` (keep no tail, compact up to `total_len`)
/// - `Some(limit)`: `min(16_000, max(2_000, limit * keep_tail_pct / 100))`
/// - `None`: `4_000`
pub fn keep_tail_tokens(
  keep_tail_pct: Int,
  context_window: Option(Int),
) -> Int {
  case keep_tail_pct <= 0 {
    True -> 0
    False ->
      case context_window {
        Some(limit) if limit > 0 ->
          int.min(
            max_keep_tail_tokens,
            int.max(min_keep_tail_tokens, { limit * keep_tail_pct } / 100),
          )
        _ -> default_keep_tail_tokens
      }
  }
}

/// The kept-tail budget for an ACTIVE compaction attempt (CodeRabbit PR
/// review, request-fit): `keep_tail_tokens` BUMPED so the summarized prefix
/// (≈ `active_tokens` − keep-tail) plus the summarization reserve fits
/// `context_window`. Without the bump, a turn that overshoots the trigger
/// far in one jump can hand the summarization call a prefix that already
/// fills the budget — the provider 400s, the attempt fails, and backoff
/// blocks every retry at that length. Bumping the kept tail SHRINKS the
/// summarized prefix back under the budget instead. No effect while the
/// thread sits near the trigger (the bump is negative there) — it is an
/// overshoot correction, not a new policy. Unbudgeted threads keep the
/// base value.
pub fn active_keep_tail_tokens(
  keep_tail_pct: Int,
  cfg_max_tokens: Int,
  context_window: Option(Int),
  active_tokens: Int,
) -> Int {
  let base = keep_tail_tokens(keep_tail_pct, context_window)
  case context_window {
    Some(limit) if limit > 0 -> {
      let reserve =
        summary_max_tokens(cfg_max_tokens, Some(limit))
        + instruction_headroom_tokens
      case reserve < limit {
        True -> int.max(base, active_tokens - { limit - reserve })
        False -> base
      }
    }
    _ -> base
  }
}

/// Upper bound in characters for the stored summary text, derived from
/// `summary_max_tokens` and the thread's calibrated `bytes_per_token` (with
/// a `32_000`-char ceiling when `context_window` is `None`).
pub fn max_summary_chars(
  cfg_max_tokens: Int,
  context_window: Option(Int),
  bytes_per_token: Float,
) -> Int {
  let max_tok = summary_max_tokens(cfg_max_tokens, context_window)
  let bpt = clamp_bpt(bytes_per_token)
  let by_budget = float.truncate(int.to_float(max_tok) *. bpt)
  let floored = int.max(min_summary_max_tokens, by_budget)
  case context_window {
    Some(_) -> floored
    None -> int.min(max_summary_chars_unbounded, floored)
  }
}

// ---------------------------------------------------------------------------
// Safe cut-point picker (§5.2)
// ---------------------------------------------------------------------------

/// Pick a safe chronological `cutoff_index` strictly inside `(start_index, total_len]`.
///
/// Enforces strict role alternation on BOTH sides:
/// - Left (`messages[i - 1]`): plain `AssistantMessage` (no tool calls) or
///   `ToolMessage` — never `UserMessage` (including env roster lines and
///   retained failed-turn user messages).
/// - Right (`i == total_len` or `messages[i]` is a non-system `UserMessage`).
/// - Summarized slice `[start_index .. i)` contains at least one non-system
///   user message (so at least one complete exchange is compacted).
///
/// Walks candidate boundaries and picks the earliest valid boundary whose
/// kept tail `[i .. total_len)` fits within `keep_tail_tokens`. If the only
/// valid boundary is `total_len` (e.g. a single turn in the active window),
/// allows `total_len` only when compacting makes meaningful progress
/// (`keep_tail_tokens <= 0`, active turn exceeds `keep_tail_tokens`, or active
/// turn exceeds 50% of `context_window`); otherwise returns `Error(NothingToCompact)`.
pub fn pick_cutoff(
  tr: Transcript,
  keep_tail_tokens: Int,
  context_window: Option(Int),
  bytes_per_token: Float,
) -> Result(Int, PickError) {
  let msgs = transcript.messages(tr)
  let total_len = list.length(msgs)
  let start_index = transcript.active_start(tr)
  case total_len <= start_index {
    True -> Error(NothingToCompact)
    False -> {
      // Precompute per-message estimated tokens and suffix sums for [0..total_len].
      let token_list =
        list.map(msgs, fn(msg) {
          estimate_tokens(message_bytes(msg), bytes_per_token)
        })
      let suffix_tokens = compute_suffix_sums(token_list)
      let active_suffix = list.drop(suffix_tokens, start_index)
      let #(active_tokens, boundary_suffix) = case active_suffix {
        [head, ..tail] -> #(head, tail)
        [] -> #(0, [])
      }

      // Collect all valid boundaries strictly inside (start_index, total_len]
      // paired with their kept-tail token counts in a single O(n) pass.
      let candidates =
        collect_valid_boundaries(
          tr,
          list.drop(msgs, start_index),
          boundary_suffix,
          start_index,
          False,
          [],
        )
      case candidates {
        [] -> Error(NothingToCompact)
        _ -> {
          let before_end =
            list.filter(candidates, fn(pair) { pair.0 < total_len })
          let has_end = list.any(candidates, fn(pair) { pair.0 == total_len })
          let end_allowed =
            has_end
            && {
              before_end != []
              || keep_tail_tokens <= 0
              || active_tokens > keep_tail_tokens
              || exceeds_half_window(active_tokens, context_window)
            }
          let eligible = case end_allowed {
            True -> candidates
            False -> before_end
          }
          case eligible {
            [] -> Error(NothingToCompact)
            _ ->
              case
                list.find(eligible, fn(pair) { pair.1 <= keep_tail_tokens })
              {
                Ok(#(cutoff, _tail)) -> Ok(cutoff)
                Error(Nil) ->
                  // Every eligible boundary has a tail exceeding keep_tail_tokens;
                  // if the single newest turn alone exceeds 50% of limit and
                  // total_len is valid, pick total_len, else pick the highest
                  // eligible boundary.
                  case list.last(eligible) {
                    Ok(#(highest, _tail)) -> Ok(highest)
                    Error(Nil) -> Error(NothingToCompact)
                  }
              }
          }
        }
      }
    }
  }
}

fn exceeds_half_window(tokens: Int, context_window: Option(Int)) -> Bool {
  case context_window {
    Some(limit) if limit > 0 -> tokens * 2 > limit
    _ -> False
  }
}

/// Single O(n) pass over `msgs[start_index..]` and `suffix_tokens[start_index + 1..]`:
/// at each message `msg` at chronological `index`, updates the monotone
/// `seen_user` flag and tests whether the boundary `index + 1` (right after
/// `msg`) is valid on both sides, pairing each valid boundary with its
/// kept-tail token total.
fn collect_valid_boundaries(
  tr: Transcript,
  remaining: List(chat.ChatMessage),
  remaining_suffix: List(Int),
  index: Int,
  seen_user: Bool,
  acc: List(#(Int, Int)),
) -> List(#(Int, Int)) {
  case remaining {
    [] -> list.reverse(acc)
    [msg, ..rest] -> {
      let #(tail_tokens, next_suffix) = case remaining_suffix {
        [t, ..ts] -> #(t, ts)
        [] -> #(0, [])
      }
      let next_seen_user =
        seen_user
        || case msg {
          chat.UserMessage(..) -> !is_system_origin(tr, index)
          _ -> False
        }
      let next_index = index + 1
      let right_ok = case rest {
        [] -> True
        [chat.UserMessage(..), ..] -> !is_system_origin(tr, next_index)
        _ -> False
      }
      let valid = next_seen_user && is_valid_left_msg(msg) && right_ok
      let next_acc = case valid {
        True -> [#(next_index, tail_tokens), ..acc]
        False -> acc
      }
      collect_valid_boundaries(
        tr,
        rest,
        next_suffix,
        next_index,
        next_seen_user,
        next_acc,
      )
    }
  }
}

/// Left side of a valid boundary (`messages[index]`): must be a plain
/// `AssistantMessage` (no pending tool calls) or a `ToolMessage` — never a
/// `UserMessage` (including roster lines and retained failed-turn user lines).
fn is_valid_left_msg(msg: chat.ChatMessage) -> Bool {
  case msg {
    chat.AssistantMessage(tool_calls: None, ..) -> True
    chat.AssistantMessage(tool_calls: Some([]), ..) -> True
    chat.ToolMessage(..) -> True
    _ -> False
  }
}

fn is_system_origin(tr: Transcript, index: Int) -> Bool {
  case transcript.origin_at(tr, index) {
    Some(transcript.Origin("system", _)) -> True
    _ -> False
  }
}

/// Suffix sums: element `i` is the sum of `tokens[i..n)`, with trailing `0` at
/// index `n`.
fn compute_suffix_sums(tokens: List(Int)) -> List(Int) {
  let #(_sum, sums) =
    tokens
    |> list.reverse
    |> list.fold(#(0, [0]), fn(acc, tok) {
      let #(running, out) = acc
      let next = running + tok
      #(next, [next, ..out])
    })
  sums
}

fn message_bytes(msg: chat.ChatMessage) -> Int {
  case msg {
    chat.SystemMessage(content: chat.SystemTextContent(text), ..) ->
      string.byte_size(text) + 32
    chat.UserMessage(content: chat.UserTextContent(text), ..) ->
      string.byte_size(text) + 32
    chat.AssistantMessage(content: content, tool_calls: calls, ..) -> {
      let text_bytes = case content {
        Some(chat.AssistantTextContent(text)) -> string.byte_size(text)
        _ -> 0
      }
      let calls_bytes = case calls {
        None -> 0
        Some(cs) ->
          list.fold(cs, 0, fn(acc, call) {
            let chat.FunctionToolCall(id: id, function: f) = call
            acc
            + string.byte_size(id)
            + string.byte_size(f.name)
            + string.byte_size(f.arguments)
            + 48
          })
      }
      text_bytes + calls_bytes + 32
    }
    chat.ToolMessage(content: chat.ToolTextContent(text), tool_call_id: id) ->
      string.byte_size(text) + string.byte_size(id) + 40
    _ -> 32
  }
}

fn clamp_bpt(ratio: Float) -> Float {
  ratio
  |> float.max(min_bytes_per_token)
  |> float.min(max_bytes_per_token)
}

fn estimate_tokens(bytes: Int, bytes_per_token: Float) -> Int {
  case bytes <= 0 {
    True -> 0
    False ->
      int.to_float(bytes) /. clamp_bpt(bytes_per_token)
      |> float.ceiling
      |> float.truncate
  }
}

// ---------------------------------------------------------------------------
// Summarization prompt, envelope & single-stream runner (§5.3)
// ---------------------------------------------------------------------------

/// Build the compaction instruction appended as the final `user` message of
/// the cache-piggybacked summarization request.
pub fn instruction(has_prior: Bool, focus: Option(String)) -> String {
  let lead = case has_prior {
    True ->
      "Compact the conversation above into a single updated handoff summary so "
      <> "the conversation can continue seamlessly without the earlier turns. "
      <> "An earlier compacted summary already appears at the start of the "
      <> "conversation — merge and update it with all new developments into "
      <> "one unified summary instead of nesting summaries."
    False ->
      "Compact the conversation above into a concise, factual handoff summary "
      <> "so the conversation can continue seamlessly without the earlier turns."
  }
  let structure =
    "\n\nUse these exact headings:\n"
    <> "## Goal & Constraints\n"
    <> "## Decisions & Completed Work\n"
    <> "## Current State & Key Details\n"
    <> "## Open Questions & Next Steps\n\n"
    <> "Keep concrete details that remain relevant (file paths, commands, "
    <> "symbols, identifiers, URLs, and key error outputs). Omit pleasantries "
    <> "and superseded dead ends. Do not call any tools. Reply with the "
    <> "summary only."
  let focus_note = case focus {
    Some(note) ->
      case string.trim(note) {
        "" -> ""
        trimmed -> "\n\nPreserve detail especially regarding: " <> trimmed
      }
    None -> ""
  }
  lead <> structure <> focus_note
}

/// Build the throwaway summarization transcript: the active prefix up to
/// `cutoff_index` (`transcript.slice_active`) plus the compaction instruction
/// as one `user` message. Never committed back into the thread.
pub fn prepare(
  tr: Transcript,
  cutoff_index: Int,
  focus: Option(String),
) -> Transcript {
  let prefix = transcript.slice_active(tr, cutoff_index)
  let has_prior = option.is_some(transcript.latest_compaction(prefix))
  transcript.append_user(prefix, instruction(has_prior, focus))
}

/// The thread's frozen envelope (`loop.frozen_options`) with one generation-
/// side delta: `max_completion_tokens` bounded by `summary_max_tokens`.
pub fn options(
  base: Options,
  cfg_max_tokens: Int,
  context_window: Option(Int),
) -> Options {
  transcript.Options(
    ..base,
    max_completion_tokens: Some(summary_max_tokens(
      cfg_max_tokens,
      context_window,
    )),
  )
}

/// Clean and bound a raw model summary reply:
/// - Strips a single outer wrapping markdown fence if present (preserving
///   internal fenced code blocks).
/// - Trims whitespace and rejects blank / too-short replies.
/// - Caps length to `max_chars` (derived from `summary_max_tokens` and the
///   thread's calibrated `bytes_per_token`, or `32_000` when unconfigured).
pub fn shape_summary(raw: String, max_chars: Int) -> Result(String, String) {
  let cleaned = strip_outer_fences(raw)
  case string.length(cleaned) < min_summary_chars {
    True -> Error("compaction summary was empty or too short")
    False -> {
      let bound = int.max(min_summary_chars, max_chars)
      case string.length(cleaned) > bound {
        True -> Ok(string.trim_end(string.slice(cleaned, 0, bound)))
        False -> Ok(cleaned)
      }
    }
  }
}

/// Strip one outer wrapping markdown code fence (` ```lang ... ``` `) only
/// when the opening fence genuinely wraps the entire reply (never stripping
/// two separate code blocks that happen to sit at the start and end).
pub fn strip_outer_fences(text: String) -> String {
  let normalized =
    text
    |> string.replace("\r\n", "\n")
    |> string.replace("\r", "\n")
    |> string.trim
  case string.starts_with(normalized, "```") {
    False -> normalized
    True ->
      case string.split_once(normalized, "\n") {
        Error(Nil) ->
          case
            string.ends_with(normalized, "```")
            && string.length(normalized) >= 6
          {
            True -> {
              let inner =
                normalized
                |> string.drop_start(3)
                |> string.drop_end(3)
              case string.contains(inner, "```") {
                True -> normalized
                False -> string.trim(inner)
              }
            }
            False -> normalized
          }
        Ok(#(opening, rest)) -> {
          let after_ticks = string.drop_start(opening, 3)
          let lines = string.split(rest, "\n")
          case list.reverse(lines) {
            [last, ..rev_middle] ->
              case
                !string.contains(after_ticks, "```")
                && string.trim(last) == "```"
                && outer_fence_stays_open(list.reverse(rev_middle), 1)
              {
                True ->
                  rev_middle
                  |> list.reverse
                  |> string.join("\n")
                  |> string.trim
                False -> normalized
              }
            [] -> normalized
          }
        }
      }
  }
}

fn outer_fence_stays_open(lines: List(String), depth: Int) -> Bool {
  case lines {
    [] -> depth > 0
    [line, ..rest] -> {
      let trimmed = string.trim(line)
      let next_depth = case string.starts_with(trimmed, "```") {
        False -> depth
        True ->
          case string.trim(string.drop_start(trimmed, 3)) {
            // Bare ``` closes an open fence.
            "" -> depth - 1
            // ```lang opens a nested fence.
            _ -> depth + 1
          }
      }
      case next_depth <= 0 {
        True -> False
        False -> outer_fence_stays_open(rest, next_depth)
      }
    }
  }
}

type Fragment {
  Text(String)
  ToolCallSeen
}

/// One blocking, single-stream cache-piggybacked compaction call.
/// Accumulates `TokenDelta`s (explicitly ignoring `ReasoningDelta` so chain of
/// thought never leaks into stored summaries), fails on any `ToolCallDelta`,
/// cancellation, transport error, or blank/too-short reply, and bounds the
/// stored summary to `max_summary_chars`. `cancel` must be owned by the
/// calling process.
pub fn run(
  endpoint: openai.Endpoint,
  tr: Transcript,
  cutoff_index: Int,
  focus: Option(String),
  base_opts: Options,
  cfg_max_tokens: Int,
  context_window: Option(Int),
  bytes_per_token: Float,
  cancel: Subject(Nil),
) -> Result(String, String) {
  let acc = process.new_subject()
  let outcome =
    openai.stream_with_cancel(
      endpoint,
      prepare(tr, cutoff_index, focus),
      options(base_opts, cfg_max_tokens, context_window),
      fn(event) {
        case event {
          openai.TokenDelta(text) -> process.send(acc, Text(text))
          openai.ToolCallDelta(_, _, _, _) -> process.send(acc, ToolCallSeen)
          // Deliberately ignore ReasoningDelta and Usage so CoT never
          // leaks into the stored compaction summary.
          openai.ReasoningDelta(_) | openai.Usage(_) -> Nil
        }
      },
      cancel,
    )
  let fragments = drain(acc, [])
  case outcome {
    openai.Cancelled -> Error("cancelled")
    openai.Failed(error) ->
      Error("compaction stream failed: " <> describe(error))
    openai.Completed(_) ->
      case list.contains(fragments, ToolCallSeen) {
        True -> Error("model answered compaction with a tool call")
        False ->
          fragments
          |> list.filter_map(fn(fragment) {
            case fragment {
              Text(text) -> Ok(text)
              ToolCallSeen -> Error(Nil)
            }
          })
          |> string.concat
          |> shape_summary(max_summary_chars(
            cfg_max_tokens,
            context_window,
            bytes_per_token,
          ))
      }
  }
}

fn drain(acc: Subject(Fragment), fragments: List(Fragment)) -> List(Fragment) {
  case process.receive(acc, 0) {
    Ok(fragment) -> drain(acc, [fragment, ..fragments])
    Error(Nil) -> list.reverse(fragments)
  }
}

fn describe(error: openai.StreamError) -> String {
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
