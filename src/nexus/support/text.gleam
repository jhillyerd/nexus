//// Shared pure text-shaping helpers (leaf module — imports `gleam_stdlib`
//// only so both `nexus/tools/tool_provider` and `nexus/thread/utility` can
//// share one whitespace-collapsing rule without cycles).

import gleam/list
import gleam/string

/// Collapse runs of inline/control whitespace (`\r\n`, `\r`, `\n`, `\t`,
/// `\u{000B}`, `\u{000C}`, and spaces) into single spaces and trim both
/// ends (which also trims leading/trailing Unicode whitespace).
///
/// The CRLF pair must go first: Erlang's Unicode `string:replace` treats
/// `\r\n` as a single grapheme cluster and does not match a lone `\r`
/// inside it.
pub fn collapse_whitespace(text: String) -> String {
  text
  |> string.replace("\r\n", " ")
  |> string.replace("\r", " ")
  |> string.replace("\n", " ")
  |> string.replace("\t", " ")
  |> string.replace("\u{000B}", " ")
  |> string.replace("\u{000C}", " ")
  |> string.trim
  |> string.split(" ")
  |> list.filter(fn(part) { part != "" })
  |> string.join(" ")
}
