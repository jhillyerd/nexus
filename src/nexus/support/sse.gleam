//// Pure byte-level Server-Sent Events (SSE) framer.
////
//// Shared by the OpenAI streaming client (`nexus/llm/openai`) and the MCP
//// Streamable HTTP transport (`nexus/tools/mcp_http`).
////
//// Handles:
//// - Single-pass O(n) scanning over incoming chunks (no O(n^2) rescanning of
////   the unfinished event buffer)
//// - Incomplete multi-byte UTF-8 sequences split across TCP/HTTP chunk boundaries
//// - Leading UTF-8 BOM (`U+FEFF`) stripping on the first chunk
//// - `\r\n` and bare `\r` line-ending normalization (including `\r` / `\n` split
////   across chunk boundaries)
//// - Bounded buffering: both the running unfinished event buffer (including any
////   carried UTF-8 prefix bytes) and every completed event frame are capped at
////   `max_event_bytes` without charging leading blank lines or event-terminating
////   `\n\n` delimiter bytes against the event cap
//// - Extracting `data:` payloads per WHATWG SSE framing (bare `data` -> `""`,
////   literal `"data:"` prefix without grapheme dropping, stripping at most one
////   leading ASCII space, joining multi-line `data:` fields with `\n`)

import gleam/bit_array
import gleam/list
import gleam/result
import gleam/string

pub type Error {
  /// The stream contained invalid UTF-8 bytes or ended mid-codepoint.
  InvalidUtf8
  /// A single SSE event frame exceeded `max_event_bytes`.
  EventTooLarge
}

pub opaque type Feeder {
  Feeder(
    max_event_bytes: Int,
    started: Bool,
    pending_utf8: BitArray,
    pending_cr: Bool,
    /// Accumulated slices of the current unfinished event (in reverse order),
    /// excluding any trailing `\n` that may be the first byte of `\n\n`.
    chunks: List(String),
    /// Exact UTF-8 byte size of `chunks`.
    buf_bytes: Int,
    /// True when the current non-empty event ended with a single `\n` (held
    /// outside `buf_bytes` until we see whether the next byte completes `\n\n`
    /// or starts another line within the same event).
    pending_lf: Bool,
  )
}

/// Create a fresh byte-level SSE feeder with the given per-event byte cap.
pub fn new(max_event_bytes: Int) -> Feeder {
  Feeder(
    max_event_bytes: max_event_bytes,
    started: False,
    pending_utf8: <<>>,
    pending_cr: False,
    chunks: [],
    buf_bytes: 0,
    pending_lf: False,
  )
}

/// Feed one raw byte chunk into `feeder`, returning all complete SSE event
/// `data` payloads extracted from this chunk (in wire order) and the updated
/// feeder state.
pub fn feed(
  feeder: Feeder,
  bits: BitArray,
) -> Result(#(List(String), Feeder), Error) {
  let combined = case bit_array.byte_size(feeder.pending_utf8) {
    0 -> bits
    _ -> bit_array.append(feeder.pending_utf8, bits)
  }
  case decode_utf8_prefix(combined) {
    Error(Nil) -> Error(InvalidUtf8)
    Ok(#(decoded, next_pending_utf8)) -> {
      let #(incoming, next_started) = strip_leading_bom(feeder.started, decoded)
      let #(normalized, next_pending_cr) =
        normalize_line_endings(feeder.pending_cr, incoming)
      let pending_utf8_len = bit_array.byte_size(next_pending_utf8)
      let state0 =
        ScanState(
          chunks: feeder.chunks,
          buf_bytes: feeder.buf_bytes,
          pending_lf: feeder.pending_lf,
          events: [],
        )
      use state1 <- result.try(scan_normalized(
        state0,
        normalized,
        feeder.max_event_bytes,
      ))
      case state1.buf_bytes + pending_utf8_len > feeder.max_event_bytes {
        True -> Error(EventTooLarge)
        False ->
          Ok(#(
            list.reverse(state1.events),
            Feeder(
              max_event_bytes: feeder.max_event_bytes,
              started: next_started,
              pending_utf8: next_pending_utf8,
              pending_cr: next_pending_cr,
              chunks: state1.chunks,
              buf_bytes: state1.buf_bytes,
              pending_lf: state1.pending_lf,
            ),
          ))
      }
    }
  }
}

/// Finalize `feeder` at EOF, rejecting any trailing incomplete UTF-8 sequence.
pub fn finish(feeder: Feeder) -> Result(Nil, Error) {
  case bit_array.byte_size(feeder.pending_utf8) > 0 {
    True -> Error(InvalidUtf8)
    False -> Ok(Nil)
  }
}

/// Decode the valid UTF-8 prefix of `bytes`, returning any trailing incomplete
/// 1..3-byte UTF-8 sequence to be carried into the next chunk. Returns `Error`
/// on genuinely invalid UTF-8.
pub fn decode_utf8_prefix(bytes: BitArray) -> Result(#(String, BitArray), Nil) {
  case bit_array.to_string(bytes) {
    Ok(text) -> Ok(#(text, <<>>))
    Error(Nil) -> {
      let total = bit_array.byte_size(bytes)
      try_utf8_split(bytes, total, 1)
      |> result.lazy_or(fn() { try_utf8_split(bytes, total, 2) })
      |> result.lazy_or(fn() { try_utf8_split(bytes, total, 3) })
    }
  }
}

fn try_utf8_split(
  bytes: BitArray,
  total: Int,
  tail_len: Int,
) -> Result(#(String, BitArray), Nil) {
  case tail_len <= total {
    False -> Error(Nil)
    True -> {
      let head_len = total - tail_len
      use tail <- result.try(bit_array.slice(bytes, head_len, tail_len))
      case is_incomplete_utf8_prefix(tail) {
        False -> Error(Nil)
        True -> {
          use head <- result.try(bit_array.slice(bytes, 0, head_len))
          use text <- result.try(bit_array.to_string(head))
          Ok(#(text, tail))
        }
      }
    }
  }
}

fn is_incomplete_utf8_prefix(tail: BitArray) -> Bool {
  case tail {
    <<b0:8>> -> b0 >= 0xC2 && b0 <= 0xF4
    <<b0:8, b1:8>> -> is_valid_utf8_2_of_3_or_4(b0, b1)
    <<b0:8, b1:8, b2:8>> -> is_valid_utf8_2_of_4(b0, b1) && is_utf8_cont(b2)
    _ -> False
  }
}

fn is_utf8_cont(byte: Int) -> Bool {
  byte >= 0x80 && byte <= 0xBF
}

fn is_valid_utf8_2_of_4(b0: Int, b1: Int) -> Bool {
  case b0 {
    0xF0 -> b1 >= 0x90 && b1 <= 0xBF
    0xF1 | 0xF2 | 0xF3 -> is_utf8_cont(b1)
    0xF4 -> b1 >= 0x80 && b1 <= 0x8F
    _ -> False
  }
}

fn is_valid_utf8_2_of_3_or_4(b0: Int, b1: Int) -> Bool {
  case b0 {
    0xE0 -> b1 >= 0xA0 && b1 <= 0xBF
    0xED -> b1 >= 0x80 && b1 <= 0x9F
    0xE1
    | 0xE2
    | 0xE3
    | 0xE4
    | 0xE5
    | 0xE6
    | 0xE7
    | 0xE8
    | 0xE9
    | 0xEA
    | 0xEB
    | 0xEC
    | 0xEE
    | 0xEF -> is_utf8_cont(b1)
    _ -> is_valid_utf8_2_of_4(b0, b1)
  }
}

fn strip_leading_bom(started: Bool, incoming: String) -> #(String, Bool) {
  case started, incoming {
    True, _ -> #(incoming, True)
    False, "" -> #("", False)
    False, "\u{FEFF}" <> rest -> #(rest, True)
    False, _ -> #(incoming, True)
  }
}

fn normalize_line_endings(
  pending_cr: Bool,
  incoming: String,
) -> #(String, Bool) {
  case incoming {
    "" -> #("", pending_cr)
    _ -> {
      let rest = case pending_cr, incoming {
        True, "\n" <> tail -> tail
        _, _ -> incoming
      }
      let next_pending_cr = string.ends_with(rest, "\r")
      let normalized =
        rest
        |> string.replace("\r\n", "\n")
        |> string.replace("\r", "\n")
      #(normalized, next_pending_cr)
    }
  }
}

type ScanState {
  ScanState(
    chunks: List(String),
    buf_bytes: Int,
    pending_lf: Bool,
    events: List(String),
  )
}

fn scan_normalized(
  state: ScanState,
  normalized: String,
  max_event_bytes: Int,
) -> Result(ScanState, Error) {
  case normalized {
    "" -> Ok(state)
    _ -> scan_parts(state, string.split(normalized, "\n"), max_event_bytes)
  }
}

fn scan_parts(
  state: ScanState,
  parts: List(String),
  max_event_bytes: Int,
) -> Result(ScanState, Error) {
  case parts {
    [] -> Ok(state)
    // Last element has no trailing '\n': append any non-empty tail to the
    // running event without changing `pending_lf` when empty.
    [tail] -> append_piece(state, tail, False, max_event_bytes)
    // Non-last element is followed by '\n'.
    [part, ..rest] ->
      case part, state.chunks, state.pending_lf {
        // Leading blank line outside any event: ignore as separator.
        "", [], _ -> scan_parts(state, rest, max_event_bytes)
        // Second consecutive '\n' after a non-empty event: dispatch event
        // without charging either delimiter byte against `max_event_bytes`.
        "", _, True -> {
          let frame = string.concat(list.reverse(state.chunks))
          let next_events = case frame_data(frame) {
            Ok(data) -> [data, ..state.events]
            Error(Nil) -> state.events
          }
          scan_parts(
            ScanState(
              chunks: [],
              buf_bytes: 0,
              pending_lf: False,
              events: next_events,
            ),
            rest,
            max_event_bytes,
          )
        }
        // First '\n' at the end of a line in the current event: hold the LF.
        "", _, False ->
          scan_parts(
            ScanState(..state, pending_lf: True),
            rest,
            max_event_bytes,
          )
        // Non-empty line followed by '\n'.
        _, _, _ -> {
          use next <- result.try(append_piece(
            state,
            part,
            True,
            max_event_bytes,
          ))
          scan_parts(next, rest, max_event_bytes)
        }
      }
  }
}

fn append_piece(
  state: ScanState,
  piece: String,
  followed_by_lf: Bool,
  max_event_bytes: Int,
) -> Result(ScanState, Error) {
  case piece {
    "" -> Ok(state)
    _ -> {
      let piece_bytes = string.byte_size(piece)
      let #(next_chunks, next_bytes) = case state.pending_lf {
        True -> #(
          [piece, "\n", ..state.chunks],
          state.buf_bytes + 1 + piece_bytes,
        )
        False -> #([piece, ..state.chunks], state.buf_bytes + piece_bytes)
      }
      case next_bytes > max_event_bytes {
        True -> Error(EventTooLarge)
        False ->
          Ok(
            ScanState(
              ..state,
              chunks: next_chunks,
              buf_bytes: next_bytes,
              pending_lf: followed_by_lf,
            ),
          )
      }
    }
  }
}

fn frame_data(frame: String) -> Result(String, Nil) {
  frame
  |> string.split("\n")
  |> list.filter_map(fn(line) {
    case line {
      "data" -> Ok("")
      "data: " <> value -> Ok(value)
      "data:" <> value -> Ok(value)
      _ -> Error(Nil)
    }
  })
  |> data_lines_value
}

fn data_lines_value(data_lines: List(String)) -> Result(String, Nil) {
  case data_lines {
    [] -> Error(Nil)
    _ -> Ok(string.join(data_lines, "\n"))
  }
}
