//// Pure byte-level Server-Sent Events (SSE) framer.
////
//// Shared by the OpenAI streaming client (`nexus/llm/openai`) and the MCP
//// Streamable HTTP transport (`nexus/tools/mcp_http`).
////
//// Handles:
//// - Incomplete multi-byte UTF-8 sequences split across TCP/HTTP chunk boundaries
//// - Leading UTF-8 BOM (`U+FEFF`) stripping on the first chunk
//// - `\r\n` and bare `\r` line-ending normalization (including `\r` / `\n` split
////   across chunk boundaries)
//// - Bounded buffering: both the running unfinished event buffer (including any
////   carried UTF-8 prefix bytes) and every completed event frame are capped at
////   `max_event_bytes` so a hostile server cannot trigger unbounded allocation
//// - Extracting `data:` payloads per WHATWG SSE framing (joining multi-line
////   `data:` fields with `\n`, stripping one optional leading space after `data:`)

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
    buffer: String,
  )
}

/// Create a fresh byte-level SSE feeder with the given per-event byte cap.
pub fn new(max_event_bytes: Int) -> Feeder {
  Feeder(
    max_event_bytes: max_event_bytes,
    started: False,
    pending_utf8: <<>>,
    pending_cr: False,
    buffer: "",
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
      use #(events, next_buffer) <- result.try(parse_bounded(
        feeder.buffer,
        normalized,
        pending_utf8_len,
        feeder.max_event_bytes,
      ))
      Ok(#(
        events,
        Feeder(
          max_event_bytes: feeder.max_event_bytes,
          started: next_started,
          pending_utf8: next_pending_utf8,
          pending_cr: next_pending_cr,
          buffer: next_buffer,
        ),
      ))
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

fn parse_bounded(
  buffer: String,
  normalized: String,
  pending_utf8_len: Int,
  max_event_bytes: Int,
) -> Result(#(List(String), String), Error) {
  case normalized {
    "" ->
      case string.byte_size(buffer) + pending_utf8_len > max_event_bytes {
        True -> Error(EventTooLarge)
        False -> Ok(#([], buffer))
      }
    _ -> {
      let full = buffer <> normalized
      let parts = string.split(full, "\n\n")
      case list.reverse(parts) {
        [next_buffer, ..rev_frames] -> {
          use events <- result.try(
            collect_bounded_frames(
              list.reverse(rev_frames),
              max_event_bytes,
              [],
            ),
          )
          case
            string.byte_size(next_buffer) + pending_utf8_len > max_event_bytes
          {
            True -> Error(EventTooLarge)
            False -> Ok(#(events, next_buffer))
          }
        }
        [] -> Ok(#([], ""))
      }
    }
  }
}

fn collect_bounded_frames(
  frames: List(String),
  max_event_bytes: Int,
  acc: List(String),
) -> Result(List(String), Error) {
  case frames {
    [] -> Ok(list.reverse(acc))
    [frame, ..rest] ->
      case string.byte_size(frame) > max_event_bytes {
        True -> Error(EventTooLarge)
        False -> {
          let next_acc = case frame_data(frame) {
            Ok(data) -> [data, ..acc]
            Error(Nil) -> acc
          }
          collect_bounded_frames(rest, max_event_bytes, next_acc)
        }
      }
  }
}

fn frame_data(frame: String) -> Result(String, Nil) {
  frame
  |> string.split("\n")
  |> list.filter_map(fn(line) {
    case string.starts_with(line, "data:") {
      True ->
        case string.drop_start(line, 5) {
          " " <> value -> Ok(value)
          value -> Ok(value)
        }
      False -> Error(Nil)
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
