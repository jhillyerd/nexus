//// The MCP layer's offline suite (plugin-api plan Phase 2): the codec
//// (frames, canonical JSON, the bounded reader, boundary validation),
//// the adapter ACTOR driven through the fake transport (the
//// `gated_runner` inversion — the test plays the server on the
//// actor-owned events subject), and the whole registry freeze path
//// (create → live `tools/list` → frozen manifest → hydration that
//// never contacts the server → down-at-call). No OS process, no
//// network — `gleam test` stays offline.

import gleam/bit_array
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/erlang/reference
import gleam/http
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/factory_supervisor
import gleam/result
import gleam/string
import gleeunit/should
import nexus/bot
import nexus/config.{type Config}
import nexus/llm/openai
import nexus/store
import nexus/support/sse
import nexus/thread/thread_registry
import nexus/tools
import nexus/tools/mcp
import nexus/tools/mcp_adapter
import nexus/tools/mcp_http
import nexus/tools/tool_provider
import store_mock

// ---------------------------------------------------------------------------
// Helpers: the fake transport + handshake choreography
// ---------------------------------------------------------------------------

/// Mint a unique adapter name per test (process.new_name suffixes a
/// counter, so the same string never collides across tests).
fn adapter_name(tag: String) -> process.Name(tool_provider.Msg) {
  tool_provider.name(tag <> int.to_string(erlang_unique_int()))
}

@external(erlang, "erlang", "unique_integer")
fn erlang_unique_int() -> Int

/// The fake transport: `send_line` forwards frames the adapter writes
/// onto the TEST-owned `to_server` subject (sending is legal from the
/// adapter — only receiving is owner-checked); `arm` selects the
/// ACTOR-owned events subject handed over through the probe, onto
/// which the test sends `Chunk` frames AS the server.
fn fake_transport(
  to_server: process.Subject(String),
) -> mcp.Transport(mcp_adapter.Msg) {
  mcp.Transport(
    send_line: fn(line) {
      process.send(to_server, line)
      Ok(Nil)
    },
    arm: fn(events, selector, wrap) {
      process.select_map(selector, events, wrap)
    },
    close: fn() { Nil },
  )
}

type Fake {
  Fake(
    name: process.Name(tool_provider.Msg),
    /// The adapter's public address (subject of its named mailbox).
    actor: process.Subject(mcp_adapter.Msg),
    /// Frames the adapter writes (the test reads them AS the server).
    to_server: process.Subject(String),
    /// The actor-owned gate: the test sends `Chunk`/`Exited` events.
    events: process.Subject(mcp.TransportEvent),
  )
}

fn start_fake(tag: String, deadline_ms: Int) -> Fake {
  let name = adapter_name(tag)
  let to_server = process.new_subject()
  let probe = process.new_subject()
  let assert Ok(started) =
    mcp_adapter.start_probing(
      server: mcp.McpServer(
        name: tag,
        transport: mcp.Stdio(command: "./unused", args: [], env: []),
        timeout_ms: None,
      ),
      name: name,
      deadline_ms: deadline_ms,
      transport: fake_transport(to_server),
      probe: probe,
    )
  let assert Ok(events) = process.receive(probe, 5000)
  Fake(name: name, actor: started.data, to_server: to_server, events: events)
}

/// Complete the initialize handshake: read the initialize request,
/// answer it, read the initialized notification.
fn complete_handshake(fake: Fake) -> Nil {
  let assert Ok(init_frame) = process.receive(fake.to_server, 5000)
  should.be_true(string.contains(init_frame, "\"initialize\""))
  server_says(
    fake,
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\""
      <> mcp.protocol_version
      <> "\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"fake\",\"version\":\"0\"}}}",
  )
  let assert Ok(initialized) = process.receive(fake.to_server, 5000)
  should.be_true(string.contains(initialized, "notifications/initialized"))
}

/// The test, as the server, writes a frame to the adapter.
fn server_says(fake: Fake, frame: String) -> Nil {
  process.send(fake.events, mcp.Chunk(bit_array.from_string(frame <> "\n")))
}

/// Ask ListTools from a spawned worker (the ask blocks its caller; the
/// test must stay free to play the server).
fn ask_list_tools(
  fake: Fake,
  timeout_ms: Int,
) -> process.Subject(Result(List(tool_provider.ToolDef), String)) {
  let reply = process.new_subject()
  process.spawn_unlinked(fn() {
    process.send(
      reply,
      tool_provider.list_tools(provider: fake.name, timeout_ms: timeout_ms),
    )
  })
  reply
}

/// Wait for the next tools/list request and answer it with `tools`.
fn serve_tools_list(fake: Fake, tools_json: String) -> Nil {
  let assert Ok(frame) = process.receive(fake.to_server, 5000)
  should.be_true(string.contains(frame, "\"tools/list\""))
  let assert Ok(id) = extract_int_field(frame, "id")
  server_says(
    fake,
    "{\"jsonrpc\":\"2.0\",\"id\":"
      <> int.to_string(id)
      <> ",\"result\":{\"tools\":"
      <> tools_json
      <> "}}",
  )
}

fn extract_int_field(frame: String, field: String) -> Result(Int, Nil) {
  let decoder = {
    use v <- decode.field(field, decode.int)
    decode.success(v)
  }
  case json.parse(frame, decoder) {
    Ok(v) -> Ok(v)
    Error(_) -> Error(Nil)
  }
}

// ---------------------------------------------------------------------------
// Codec: canonical JSON
// ---------------------------------------------------------------------------

pub fn canonical_json_is_sorted_and_stable_test() {
  let assert Ok(text) =
    json.parse(
      "{\"b\":1,\"a\":{\"y\":true,\"x\":null},\"c\":[2,1]}",
      decode.dynamic,
    )
    |> result.map(mcp.canonical_json)
    |> result.unwrap(Error("no"))
  // Sorted keys at every level; whitespace-free.
  should.equal(text, "{\"a\":{\"x\":null,\"y\":true},\"b\":1,\"c\":[2,1]}")

  // The SAME input canonicalizes identically (determinism across runs).
  let assert Ok(text2) =
    json.parse(
      "{\"b\":1,\"a\":{\"y\":true,\"x\":null},\"c\":[2,1]}",
      decode.dynamic,
    )
    |> result.map(mcp.canonical_json)
    |> result.unwrap(Error("no"))
  should.equal(text, text2)
}

pub fn canonical_json_refuses_non_object_root_test() {
  let assert Ok(array) = json.parse("[1,2]", decode.dynamic)
  let assert Error(_) = mcp.canonical_json(array)
  let assert Ok(string) = json.parse("\"x\"", decode.dynamic)
  let assert Error(_) = mcp.canonical_json(string)
}

pub fn canonical_json_text_roundtrip_test() {
  // Pretty-printed arguments collapse to canonical (newline-free) text.
  let assert Ok(text) =
    mcp.canonical_json_text("{\n  \"a\": 1,\n  \"b\": \"two\"\n}")
  should.equal(text, "{\"a\":1,\"b\":\"two\"}")
  let assert Error(_) = mcp.canonical_json_text("nope")
}

// ---------------------------------------------------------------------------
// Codec: frames
// ---------------------------------------------------------------------------

pub fn parse_incoming_classifies_test() {
  let assert mcp.Response(7, Ok(_)) =
    mcp.parse_incoming("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"ok\":1}}")
  let assert mcp.Response(8, Error(rpc)) =
    mcp.parse_incoming(
      "{\"jsonrpc\":\"2.0\",\"id\":8,\"error\":{\"code\":-32601,\"message\":\"nope\"}}",
    )
  rpc.code |> should.equal(-32_601)
  let assert mcp.ServerRequest(id, "sampling/createMessage") =
    mcp.parse_incoming(
      "{\"jsonrpc\":\"2.0\",\"id\":\"srv-1\",\"method\":\"sampling/createMessage\"}",
    )
  // A string id is echoed through the canonical encoder, quoted.
  let reply = mcp.method_not_found_response(id)
  should.be_true(string.contains(reply, "\"id\":\"srv-1\""))
  should.be_true(string.contains(reply, "-32601"))
  let assert mcp.ServerNotification("notifications/tools/list_changed") =
    mcp.parse_incoming(
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}",
    )
  let assert mcp.Garbage = mcp.parse_incoming("not json at all")
}

pub fn tools_call_request_embeds_canonical_arguments_test() {
  let assert Ok(frame) =
    mcp.tools_call_request(9, "fetch", "{ \"q\": \"rust\", \"n\": [1, 2] }")
  should.be_true(string.contains(
    frame,
    "\"arguments\":{\"n\":[1,2],\"q\":\"rust\"}",
  ))
  should.be_true(string.contains(frame, "\"name\":\"fetch\""))
  // Newline-free even when the model pretty-printed: the framing
  // depends on it.
  should.equal(string.contains(frame, "\n"), False)
  let assert Error(_) = mcp.tools_call_request(9, "fetch", "[1]")
  let assert Error(_) = mcp.tools_call_request(9, "fetch", "garbage")
}

// ---------------------------------------------------------------------------
// Codec: tools/list boundary
// ---------------------------------------------------------------------------

pub fn decode_tools_list_validates_and_canonicalizes_test() {
  let assert Ok(result) =
    json.parse(
      "{\"tools\":[{\"name\":\"get_issue\","
        <> "\"description\":\"Fetch an issue\","
        <> "\"inputSchema\":{\"type\":\"object\",\"b\":2,\"a\":1}}]}",
      decode.dynamic,
    )
  let assert Ok(#([def], None)) = mcp.decode_tools_list(result)
  def.name |> should.equal("get_issue")
  def.title |> should.equal(None)
  // The FROZEN text is canonical (sorted keys): byte-stable forever.
  should.equal(def.parameters_json, "{\"a\":1,\"b\":2,\"type\":\"object\"}")
}

pub fn decode_tools_list_reads_title_and_annotations_fallback_test() {
  // Top-level title (MCP 2025-06-18) wins over annotations.title.
  let assert Ok(result) =
    json.parse(
      "{\"tools\":["
        <> "{\"name\":\"both\",\"title\":\"  Top\\nTitle  \","
        <> "\"annotations\":{\"title\":\"Annotation Title\"},"
        <> "\"description\":\"desc\",\"inputSchema\":{\"type\":\"object\"}},"
        <> "{\"name\":\"ann_only\",\"annotations\":{\"title\":\"From Annotations\"},"
        <> "\"description\":\"desc\",\"inputSchema\":{\"type\":\"object\"}},"
        <> "{\"name\":\"blank_top\",\"title\":\"   \","
        <> "\"annotations\":{\"title\":\"Fallback Title\"},"
        <> "\"description\":\"desc\",\"inputSchema\":{\"type\":\"object\"}},"
        <> "{\"name\":\"weird_ann\",\"annotations\":\"not-an-object\","
        <> "\"description\":\"desc\",\"inputSchema\":{\"type\":\"object\"}},"
        <> "{\"name\":\"non_string_title\",\"title\":123,"
        <> "\"annotations\":{\"title\":\"Annotation Fallback\"},"
        <> "\"description\":\"desc\",\"inputSchema\":{\"type\":\"object\"}}"
        <> "]}",
      decode.dynamic,
    )
  let assert Ok(#([both, ann_only, blank_top, weird_ann, non_string], None)) =
    mcp.decode_tools_list(result)
  both.title |> should.equal(Some("Top Title"))
  ann_only.title |> should.equal(Some("From Annotations"))
  blank_top.title |> should.equal(Some("Fallback Title"))
  weird_ann.title |> should.equal(None)
  // A non-string top-level `title` degrades cleanly to None (falling back
  // to annotations.title) instead of failing the server's tools/list page.
  non_string.title |> should.equal(Some("Annotation Fallback"))
}

pub fn decode_tools_list_truncates_long_titles_test() {
  let long = string.repeat("t", mcp.max_title_chars + 40)
  let assert Ok(result) =
    json.parse(
      "{\"tools\":[{\"name\":\"ok\",\"title\":\""
        <> long
        <> "\",\"inputSchema\":{\"type\":\"object\"}}]}",
      decode.dynamic,
    )
  let assert Ok(#([def], _)) = mcp.decode_tools_list(result)
  let assert Some(title) = def.title
  should.equal(string.length(title), mcp.max_title_chars)
  should.be_true(string.ends_with(title, "…"))
}

pub fn decode_tools_list_allows_double_and_edge_underscores_test() {
  let assert Ok(result) =
    json.parse(
      "{\"tools\":["
        <> "{\"name\":\"assist_satellite__broadcast\",\"description\":\"Broadcast\",\"inputSchema\":{\"type\":\"object\"}},"
        <> "{\"name\":\"_leading\",\"description\":\"Lead\",\"inputSchema\":{\"type\":\"object\"}},"
        <> "{\"name\":\"trailing_\",\"description\":\"Trail\",\"inputSchema\":{\"type\":\"object\"}}"
        <> "]}",
      decode.dynamic,
    )
  let assert Ok(#(defs, None)) = mcp.decode_tools_list(result)
  list.map(defs, fn(d) { d.name })
  |> should.equal(["assist_satellite__broadcast", "_leading", "trailing_"])
}

pub fn decode_tools_list_refuses_hostile_entries_test() {
  // A name with characters outside ^[a-zA-Z0-9_-]+$.
  let assert Ok(result) =
    json.parse(
      "{\"tools\":[{\"name\":\"bad.name\",\"inputSchema\":{\"type\":\"object\"}}]}",
      decode.dynamic,
    )
  let assert Error(reason) = mcp.decode_tools_list(result)
  should.be_true(string.contains(reason, "bad.name"))

  // A missing inputSchema.
  let assert Ok(result2) =
    json.parse("{\"tools\":[{\"name\":\"ok\"}]}", decode.dynamic)
  let assert Error(_) = mcp.decode_tools_list(result2)

  // A non-object schema.
  let assert Ok(result3) =
    json.parse(
      "{\"tools\":[{\"name\":\"ok\",\"inputSchema\":[1]}]}",
      decode.dynamic,
    )
  let assert Error(_) = mcp.decode_tools_list(result3)
}

pub fn decode_tools_list_truncates_long_descriptions_test() {
  let long = string.repeat("x", mcp.max_description_chars + 100)
  let assert Ok(result) =
    json.parse(
      "{\"tools\":[{\"name\":\"ok\",\"description\":\""
        <> long
        <> "\",\"inputSchema\":{\"type\":\"object\"}}]}",
      decode.dynamic,
    )
  let assert Ok(#([def], _)) = mcp.decode_tools_list(result)
  should.equal(
    string.length(def.description) > mcp.max_description_chars,
    False,
  )
}

pub fn decode_call_result_flattens_content_test() {
  let assert Ok(result) =
    json.parse(
      "{\"content\":[{\"type\":\"text\",\"text\":\"line one\"},"
        <> "{\"type\":\"image\",\"data\":\"...\"},"
        <> "{\"type\":\"text\",\"text\":\"line two\"}],\"isError\":true}",
      decode.dynamic,
    )
  let assert Ok(tool_provider.ToolErr(text)) = mcp.decode_call_result(result)
  should.equal(text, "line one\n[image content omitted]\nline two")

  let assert Ok(result2) =
    json.parse(
      "{\"content\":[{\"type\":\"text\",\"text\":\"fine\"}]}",
      decode.dynamic,
    )
  let assert Ok(tool_provider.ToolOk(text2)) = mcp.decode_call_result(result2)
  text2 |> should.equal("fine")

  // No content at all: honest placeholder, never empty bytes.
  let assert Ok(result3) = json.parse("{}", decode.dynamic)
  let assert Ok(tool_provider.ToolOk("(no content)")) =
    mcp.decode_call_result(result3)
}

// ---------------------------------------------------------------------------
// Codec: the bounded reader
// ---------------------------------------------------------------------------

pub fn feed_splits_frames_across_chunks_test() {
  let feed = mcp.new_feed()
  // One chunk mid-frame, the rest in the next.
  let #(frames1, feed2) = mcp.feed(feed, bit_array_from("{\"a\":1}\n{\"b\":"))
  frames1 |> should.equal([mcp.Line("{\"a\":1}")])
  let #(frames2, _) = mcp.feed(feed2, bit_array_from("2}\n"))
  frames2 |> should.equal([mcp.Line("{\"b\":2}")])
}

fn bit_array_from(s: String) -> BitArray {
  bit_array.from_string(s)
}

pub fn feed_drops_non_utf8_test() {
  let assert #([mcp.NotUtf8], _) = mcp.feed(mcp.new_feed(), <<255, 10>>)
}

// ---------------------------------------------------------------------------
// The adapter actor (fake transport)
// ---------------------------------------------------------------------------

pub fn list_tools_round_trip_canonicalizes_test() {
  let fake = start_fake("list", 30_000)
  complete_handshake(fake)
  let reply = ask_list_tools(fake, 5000)
  serve_tools_list(
    fake,
    "[{\"name\":\"t1\",\"inputSchema\":{\"z\":1,\"a\":2}},{\"name\":\"t2\",\"inputSchema\":{\"type\":\"object\"}}]",
  )
  let assert Ok(Ok(defs)) = process.receive(reply, 5000)
  let assert [def1, def2] = defs
  def1.name |> should.equal("t1")
  should.equal(def1.parameters_json, "{\"a\":2,\"z\":1}")
  def2.name |> should.equal("t2")
}

pub fn list_tools_during_handshake_queues_test() {
  let fake = start_fake("queue", 30_000)
  // Ask BEFORE the handshake completes: the asker rides the first
  // round trip after readiness.
  let reply = ask_list_tools(fake, 5000)
  complete_handshake(fake)
  serve_tools_list(
    fake,
    "[{\"name\":\"t\",\"inputSchema\":{\"type\":\"object\"}}]",
  )
  let assert Ok(Ok(defs)) = process.receive(reply, 5000)
  list.map(defs, fn(def) { def.name })
  |> should.equal(["t"])
}

pub fn call_maps_result_to_reply_test() {
  let fake = start_fake("call", 30_000)
  complete_handshake(fake)
  let reply = process.new_subject()
  process.send(
    process.named_subject(fake.name),
    tool_provider.Call(
      ref: make_ref(),
      tool: "t1",
      arguments: "{\"k\":\"v\"}",
      ctx: tool_provider.empty_call_context(),
      reply: reply,
    ),
  )
  let assert Ok(frame) = process.receive(fake.to_server, 5000)
  should.be_true(string.contains(frame, "\"tools/call\""))
  should.be_true(string.contains(frame, "\"arguments\":{\"k\":\"v\"}"))
  server_says(
    fake,
    "{\"jsonrpc\":\"2.0\",\"id\":"
      <> int.to_string(extract_int_field_unsafe(frame, "id"))
      <> ",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"hello\"}],\"isError\":false}}",
  )
  let assert Ok(tool_provider.ToolOk(text)) = process.receive(reply, 5000)
  text |> should.equal("hello")
}

pub fn call_is_error_maps_to_tool_err_test() {
  let fake = start_fake("iserr", 30_000)
  complete_handshake(fake)
  let reply = process.new_subject()
  process.send(
    process.named_subject(fake.name),
    tool_provider.Call(
      ref: make_ref(),
      tool: "t1",
      arguments: "{}",
      ctx: tool_provider.empty_call_context(),
      reply: reply,
    ),
  )
  let assert Ok(frame) = process.receive(fake.to_server, 5000)
  server_says(
    fake,
    "{\"jsonrpc\":\"2.0\",\"id\":"
      <> int.to_string(extract_int_field_unsafe(frame, "id"))
      <> ",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"boom\"}],\"isError\":true}}",
  )
  let assert Ok(tool_provider.ToolErr("boom")) = process.receive(reply, 5000)
}

pub fn call_jsonrpc_error_maps_to_tool_err_test() {
  let fake = start_fake("rpcerr", 30_000)
  complete_handshake(fake)
  let reply = process.new_subject()
  process.send(
    process.named_subject(fake.name),
    tool_provider.Call(
      ref: make_ref(),
      tool: "nope",
      arguments: "{}",
      ctx: tool_provider.empty_call_context(),
      reply: reply,
    ),
  )
  let assert Ok(frame) = process.receive(fake.to_server, 5000)
  server_says(
    fake,
    "{\"jsonrpc\":\"2.0\",\"id\":"
      <> int.to_string(extract_int_field_unsafe(frame, "id"))
      <> ",\"error\":{\"code\":-32602,\"message\":\"unknown tool\"}}",
  )
  let assert Ok(tool_provider.ToolErr(message)) = process.receive(reply, 5000)
  should.be_true(string.contains(message, "-32602"))
  should.be_true(string.contains(message, "unknown tool"))
}

pub fn call_refuses_non_object_arguments_test() {
  let fake = start_fake("badargs", 30_000)
  complete_handshake(fake)
  let reply = process.new_subject()
  process.send(
    process.named_subject(fake.name),
    tool_provider.Call(
      ref: make_ref(),
      tool: "t1",
      arguments: "[1,2]",
      ctx: tool_provider.empty_call_context(),
      reply: reply,
    ),
  )
  // Refused BEFORE the wire: no frame reaches the server.
  let assert Ok(tool_provider.ToolErr(message)) = process.receive(reply, 5000)
  should.be_true(string.contains(message, "invalid arguments"))
  let assert Error(Nil) = process.receive(fake.to_server, 200)
}

@external(erlang, "erlang", "make_ref")
fn make_ref() -> reference.Reference

fn extract_int_field_unsafe(frame: String, field: String) -> Int {
  let assert Ok(id) = extract_int_field(frame, field)
  id
}

pub fn call_timeout_notifies_cancelled_test() {
  let fake = start_fake("deadline", 200)
  complete_handshake(fake)
  let reply = process.new_subject()
  process.send(
    process.named_subject(fake.name),
    tool_provider.Call(
      ref: make_ref(),
      tool: "slow",
      arguments: "{}",
      ctx: tool_provider.empty_call_context(),
      reply: reply,
    ),
  )
  let _frame = process.receive(fake.to_server, 5000)
  // The actor-side deadline answers first (with the cancelled notice);
  // the caller's own deadline equals it, so whoever fires first wins
  // and the other side's reply is inert.
  let assert Ok(tool_provider.ToolErr(message)) = process.receive(reply, 5000)
  should.be_true(string.contains(message, "did not answer within"))
  let assert Ok(cancelled) = process.receive(fake.to_server, 2000)
  should.be_true(string.contains(cancelled, "notifications/cancelled"))
}

pub fn cancelled_notice_tells_server_and_stays_silent_test() {
  let fake = start_fake("cancel", 30_000)
  complete_handshake(fake)
  let reply = process.new_subject()
  let ref = make_ref()
  process.send(
    process.named_subject(fake.name),
    tool_provider.Call(
      ref: ref,
      tool: "t1",
      arguments: "{}",
      ctx: tool_provider.empty_call_context(),
      reply: reply,
    ),
  )
  let assert Ok(_frame) = process.receive(fake.to_server, 5000)
  // The executor gave up on its own deadline (the transcript already
  // carries it) and notifies best-effort: the server is told, NO reply
  // is sent.
  process.send(process.named_subject(fake.name), tool_provider.Cancelled(ref))
  let assert Ok(cancelled) = process.receive(fake.to_server, 5000)
  should.be_true(string.contains(cancelled, "notifications/cancelled"))
  let assert Error(Nil) = process.receive(reply, 300)
}

pub fn server_exit_fails_everything_honestly_test() {
  let fake = start_fake("exit", 30_000)
  complete_handshake(fake)
  let reply = process.new_subject()
  process.send(
    process.named_subject(fake.name),
    tool_provider.Call(
      ref: make_ref(),
      tool: "t1",
      arguments: "{}",
      ctx: tool_provider.empty_call_context(),
      reply: reply,
    ),
  )
  let assert Ok(_frame) = process.receive(fake.to_server, 5000)
  // The child dies mid-call: the pending call fails, and every LATER
  // call fails too — the actor stays up (no supervisor churn for an
  // external process's exit), honestly unavailable.
  process.send(fake.events, mcp.Exited(1))
  let assert Ok(tool_provider.ToolErr(message)) = process.receive(reply, 5000)
  should.be_true(string.contains(message, "exited"))
  let reply2 = process.new_subject()
  process.send(
    process.named_subject(fake.name),
    tool_provider.Call(
      ref: make_ref(),
      tool: "t1",
      arguments: "{}",
      ctx: tool_provider.empty_call_context(),
      reply: reply2,
    ),
  )
  let assert Ok(tool_provider.ToolErr(_)) = process.receive(reply2, 5000)
}

pub fn server_request_answered_method_not_found_test() {
  let fake = start_fake("srvreq", 30_000)
  complete_handshake(fake)
  server_says(
    fake,
    "{\"jsonrpc\":\"2.0\",\"id\":\"srv-9\",\"method\":\"sampling/createMessage\",\"params\":{}}",
  )
  let assert Ok(reply_frame) = process.receive(fake.to_server, 5000)
  should.be_true(string.contains(reply_frame, "-32601"))
  should.be_true(string.contains(reply_frame, "\"id\":\"srv-9\""))
}

pub fn server_notification_ignored_test() {
  let fake = start_fake("notify", 30_000)
  complete_handshake(fake)
  server_says(
    fake,
    "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}",
  )
  // Nothing crashes, nothing is answered; the adapter is still ready.
  let reply = ask_list_tools(fake, 5000)
  serve_tools_list(
    fake,
    "[{\"name\":\"t\",\"inputSchema\":{\"type\":\"object\"}}]",
  )
  let assert Ok(Ok(_defs)) = process.receive(reply, 5000)
}

pub fn tools_list_pagination_follows_cursor_test() {
  let fake = start_fake("pages", 30_000)
  complete_handshake(fake)
  let reply = ask_list_tools(fake, 5000)
  let assert Ok(frame1) = process.receive(fake.to_server, 5000)
  let id1 = extract_int_field_unsafe(frame1, "id")
  server_says(
    fake,
    "{\"jsonrpc\":\"2.0\",\"id\":"
      <> int.to_string(id1)
      <> ",\"result\":{\"tools\":[{\"name\":\"p1\",\"inputSchema\":{\"type\":\"object\"}}],"
      <> "\"nextCursor\":\"page-2\"}}",
  )
  let assert Ok(frame2) = process.receive(fake.to_server, 5000)
  should.be_true(string.contains(frame2, "\"cursor\":\"page-2\""))
  let id2 = extract_int_field_unsafe(frame2, "id")
  server_says(
    fake,
    "{\"jsonrpc\":\"2.0\",\"id\":"
      <> int.to_string(id2)
      <> ",\"result\":{\"tools\":[{\"name\":\"p2\",\"inputSchema\":{\"type\":\"object\"}}]}}",
  )
  let assert Ok(Ok(defs)) = process.receive(reply, 5000)
  list.map(defs, fn(def) { def.name })
  |> should.equal(["p1", "p2"])
}

// ---------------------------------------------------------------------------
// The REAL stdio transport: the server child's environment (#126)
// ---------------------------------------------------------------------------
// Above, the transport is always a fake. These two spawn a real child
// through the production path (`mcp.stdio` -> `nexus_mcp_ffi:open_port/3`),
// because the property under test lives in the one place a fake cannot
// reach: the environment OTP hands the spawned process.

/// Plant/restore canaries in the EMULATOR's own environment — the
/// `nexus_env_verify_ffi` triple `env_test.gleam` uses for the workspace
/// bash scrub, guarding the MCP server-child scrub here.
@external(erlang, "nexus_env_verify_ffi", "put_env")
fn put_env(name: String, value: String) -> Nil

@external(erlang, "nexus_env_verify_ffi", "unset_env")
fn unset_env(name: String) -> Nil

@external(erlang, "nexus_env_verify_ffi", "get_env")
fn get_env(name: String) -> Result(String, Nil)

/// Restore a stomped variable to its ORIGINAL value — unset only when it
/// was absent before the plant (the env_test rule: a host may well have
/// TZ, TMPDIR or the CA paths set, and an unconditional unset would
/// destroy that for the rest of the run).
fn restore(name: String, original: Result(String, Nil)) -> Nil {
  case original {
    Ok(value) -> put_env(name, value)
    Error(Nil) -> unset_env(name)
  }
}

/// Spawn `env` through the real transport with the given configured pairs
/// and return the child's whole environment as it printed it. The caller
/// owns the port (it called `mcp.stdio`), so the transport's own `arm`
/// delivers the port records straight to it — the fake-free counterpart
/// of the adapter's loop: accumulate `Chunk`s until `Exited`. Every
/// failure is a `Result`, never a panic: the caller must be able to run
/// its env cleanup unconditionally BEFORE asserting (Gleam has no
/// try/finally, and the emulator environment is node-global).
fn spawn_env_output(env: List(#(String, String))) -> Result(String, String) {
  case mcp.stdio(command: "env", args: [], env: env) {
    Error(reason) -> Error(reason)
    Ok(transport) -> {
      let selector =
        transport.arm(process.new_subject(), process.new_selector(), fn(event) {
          event
        })
      collect_env_output(selector, [])
    }
  }
}

fn collect_env_output(
  selector: process.Selector(mcp.TransportEvent),
  acc: List(BitArray),
) -> Result(String, String) {
  case process.selector_receive(selector, 5000) {
    Ok(mcp.Chunk(bytes)) -> collect_env_output(selector, [bytes, ..acc])
    Ok(mcp.Exited(_)) | Ok(mcp.Closed(_)) ->
      case bit_array.concat(list.reverse(acc)) |> bit_array.to_string {
        Ok(out) -> Ok(out)
        Error(Nil) -> Error("child printed non-UTF-8 output")
      }
    Error(Nil) -> Error("mcp stdio child `env` did not exit within 5s")
  }
}

pub fn stdio_child_environment_is_allowlisted_test() {
  // OTP 27's {env, …} port option MERGES into the inherited BEAM
  // environment, so a plain {env, ConfiguredPairs} spawn handed every
  // stdio MCP server the emulator's whole environment — DATABASE_URL,
  // NEXUS_PG_*, NEXUS_ENCRYPTION_KEY, every API key. Plant a canary in
  // the emulator's own environment, spawn through the real transport,
  // and read back what the child actually got.
  let assert Ok(host_path) = get_env("PATH")
  let host_home = get_env("HOME")
  // Plant every OTHER passthrough name with a distinctive value too:
  // the allowlist is a constant, and a name silently dropped from it
  // must fail HERE — the CA paths are load-bearing for the registry
  // TLS npx/uvx perform on NixOS/distroless, and a host TMPDIR is
  // operator intent. Save the originals first: a host may have them set.
  let orig_tz = get_env("TZ")
  let orig_cert = get_env("SSL_CERT_FILE")
  let orig_cadir = get_env("SSL_CERT_DIR")
  let orig_tmp = get_env("TMPDIR")
  let orig_db_url = get_env("DATABASE_URL")
  let orig_enc_key = get_env("NEXUS_ENCRYPTION_KEY")
  put_env("TZ", "Pacific/Kiritimati")
  put_env("SSL_CERT_FILE", "/nexus-test-ca.pem")
  put_env("SSL_CERT_DIR", "/nexus-test-ca-dir")
  put_env("TMPDIR", "/nexus-test-tmpdir")
  put_env("NEXUS_TEST_SECRET_CANARY", "hunter2-database-url")
  put_env("DATABASE_URL", "postgres://secret-canary@localhost/nexus")
  put_env("NEXUS_ENCRYPTION_KEY", "deadbeef-canary-encryption-key")
  let out_result = spawn_env_output([#("MCP_CONFIGURED", "yes")])
  // Unconditional cleanup BEFORE any assertion (no try/finally in
  // Gleam): the emulator environment is node-global, so a leaked plant
  // would ride into every later test — env_test.gleam's own canary
  // save/restore would faithfully re-arm it.
  unset_env("NEXUS_TEST_SECRET_CANARY")
  restore("DATABASE_URL", orig_db_url)
  restore("NEXUS_ENCRYPTION_KEY", orig_enc_key)
  restore("TZ", orig_tz)
  restore("SSL_CERT_FILE", orig_cert)
  restore("SSL_CERT_DIR", orig_cadir)
  restore("TMPDIR", orig_tmp)
  let assert Ok(out) = out_result
  // Scrubbed: the BEAM's secrets (including DATABASE_URL and
  // NEXUS_ENCRYPTION_KEY by name) are absent from the child, by value
  // and by name alike.
  should.be_false(string.contains(out, "hunter2-database-url"))
  should.be_false(string.contains(out, "NEXUS_TEST_SECRET_CANARY"))
  should.be_false(string.contains(
    out,
    "postgres://secret-canary@localhost/nexus",
  ))
  should.be_false(string.contains(out, "DATABASE_URL="))
  should.be_false(string.contains(out, "deadbeef-canary-encryption-key"))
  should.be_false(string.contains(out, "NEXUS_ENCRYPTION_KEY="))
  // …while the passthrough allowlist keeps a real server (npx, uvx)
  // working: PATH rides UNCHANGED (exact line, nothing appended) so its
  // subprocesses resolve names exactly as the FFI resolved the server
  // itself; HOME rides for the package-manager caches — a host without
  // HOME sees none, only SET variables pass through…
  should.be_true(string.contains(out, "PATH=" <> host_path <> "\n"))
  case host_home {
    Ok(home) -> should.be_true(string.contains(out, "HOME=" <> home <> "\n"))
    Error(Nil) -> should.be_false(string.contains(out, "HOME="))
  }
  // …and each remaining allowlist name rides as planted.
  should.be_true(string.contains(out, "TZ=Pacific/Kiritimati\n"))
  should.be_true(string.contains(out, "SSL_CERT_FILE=/nexus-test-ca.pem\n"))
  should.be_true(string.contains(out, "SSL_CERT_DIR=/nexus-test-ca-dir\n"))
  should.be_true(string.contains(out, "TMPDIR=/nexus-test-tmpdir\n"))
  // The configured pairs ride — the whole point of the `env` field.
  should.be_true(string.contains(out, "MCP_CONFIGURED=yes\n"))
}

pub fn stdio_configured_env_overrides_passthrough_test() {
  // A configured pair WINS over the passthrough: the operator's escape
  // hatch for a server needing its own PATH (a node version manager's
  // bin first, say). The host PATH must then be gone from the child.
  // Nothing is planted here, so a plain assert on the Result is safe.
  let host_path = get_env("PATH")
  let assert Ok(out) = spawn_env_output([#("PATH", "/custom/mcp/bin")])
  should.be_true(string.contains(out, "PATH=/custom/mcp/bin\n"))
  case host_path {
    Ok(path) -> should.be_false(string.contains(out, "PATH=" <> path <> "\n"))
    Error(Nil) -> Nil
  }
}

// ---------------------------------------------------------------------------
// The registry freeze path (the whole Phase 2 create/hydrate story)
// ---------------------------------------------------------------------------

fn fixture_resolver(
  id: String,
) -> Result(openai.Endpoint, thread_registry.ProviderError) {
  case id == store_mock.fixture_provider_id {
    True ->
      Ok(openai.Endpoint(
        base_url: "http://fixture.invalid/v1",
        api_key: Some("sk-fixture"),
        sse_first_response_timeout_ms: 1000,
        stream_idle_timeout_ms: 1000,
      ))
    False -> Error(thread_registry.ProviderUnknown)
  }
}

fn test_config() -> Config {
  let assert Ok(cfg) =
    config.from_env(fn(name) {
      case name {
        "NEXUS_ENCRYPTION_KEY" ->
          Ok("MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=")
        _ -> Error(Nil)
      }
    })
  cfg
}

pub fn create_freezes_live_schema_into_manifest_test() {
  let fake = start_fake("freeze", 30_000)
  complete_handshake(fake)
  let persistence = store_mock.seam(store_mock.start())
  store_mock.ensure_fixture_provider(persistence)
  store_mock.ensure_fixture_bot(persistence)
  let factory_name = process.new_name("nexus_freeze_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(started) =
    thread_registry.start(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_freeze_registry"),
      persistence,
      fixture_resolver,
      process.new_name("nexus_freeze_bots"),
      None,
      dict.new(),
      dict.from_list([
        #("fakesrv", tools.ForeignServer(name: fake.name, timeout_ms: 30_000)),
      ]),
      None,
    )
  // Create naming the foreign tool: the freeze asks the server LIVE.
  let reply = process.new_subject()
  process.send(
    started.data,
    thread_registry.Create(
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        toolset: Some([]),
        mcp_servers: ["fakesrv"],
        bot_id: "b-fixture",
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
      reply,
    ),
  )
  serve_tools_list(
    fake,
    "[{\"name\":\"z_tool\",\"description\":\"Last alphabetically\","
      <> "\"inputSchema\":{\"type\":\"object\"}},"
      <> "{\"name\":\"get_issue\",\"description\":\"Fetch an issue\","
      <> "\"inputSchema\":{\"type\":\"object\",\"properties\":{\"n\":{\"type\":\"string\"}}}}]",
  )
  let assert Ok(Ok(summary)) = process.receive(reply, 5000)
  // Enabling the whole MCP server freezes ALL of its tools in deterministic
  // sorted order (canonical schema + frozen description).
  let assert Ok(stored) = persistence.get_thread(summary.id)
  should.equal(stored.summary.toolset, [
    tools.ToolsetEntry(
      name: "fakesrv__get_issue",
      description: "Fetch an issue",
      schema_json: Some(
        "{\"properties\":{\"n\":{\"type\":\"string\"}},\"type\":\"object\"}",
      ),
    ),
    tools.ToolsetEntry(
      name: "fakesrv__z_tool",
      description: "Last alphabetically",
      schema_json: Some("{\"type\":\"object\"}"),
    ),
  ])
}

pub fn unmounted_server_create_is_honest_400_test() {
  let persistence = store_mock.seam(store_mock.start())
  store_mock.ensure_fixture_provider(persistence)
  store_mock.ensure_fixture_bot(persistence)
  let factory_name = process.new_name("nexus_unmount_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(started) =
    thread_registry.start(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_unmount_registry"),
      persistence,
      fixture_resolver,
      process.new_name("nexus_unmount_bots"),
      None,
      dict.new(),
      dict.new(),
      None,
    )
  let reply = process.new_subject()
  process.send(
    started.data,
    thread_registry.Create(
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        toolset: Some([]),
        mcp_servers: ["ghost"],
        bot_id: "b-fixture",
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
      reply,
    ),
  )
  let assert Ok(Error(thread_registry.UnknownToolset(reason))) =
    process.receive(reply, 5000)
  should.be_true(string.contains(reason, "ghost"))
}

pub fn hydration_replays_frozen_schema_without_server_contact_test() {
  // Boot, freeze a thread (as above), then boot a FRESH registry over
  // the same store with a FRESH adapter mount — hydration must build
  // the bundle from the frozen manifest and never ask the server for
  // its catalog.
  let fake = start_fake("hydrate", 30_000)
  complete_handshake(fake)
  let persistence = store_mock.seam(store_mock.start())
  store_mock.ensure_fixture_provider(persistence)
  store_mock.ensure_fixture_bot(persistence)
  let factory_name = process.new_name("nexus_hydr_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(started) =
    thread_registry.start(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_hydr_registry"),
      persistence,
      fixture_resolver,
      process.new_name("nexus_hydr_bots"),
      None,
      dict.new(),
      dict.from_list([
        #("fakesrv", tools.ForeignServer(name: fake.name, timeout_ms: 30_000)),
      ]),
      None,
    )
  let reply = process.new_subject()
  process.send(
    started.data,
    thread_registry.Create(
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        toolset: Some([]),
        mcp_servers: ["fakesrv"],
        bot_id: "b-fixture",
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
      reply,
    ),
  )
  serve_tools_list(
    fake,
    "[{\"name\":\"t\",\"description\":\"d\",\"inputSchema\":{\"type\":\"object\"}}]",
  )
  let assert Ok(Ok(summary)) = process.receive(reply, 5000)

  // A fresh registry over the same store hydrates lazily. A FRESH
  // adapter (new name value) represents the restarted server.
  let fake2 = start_fake("hydrate2", 30_000)
  complete_handshake(fake2)
  let factory_name2 = process.new_name("nexus_hydr2_factory")
  let assert Ok(_factory2) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name2))
  let assert Ok(started2) =
    thread_registry.start(
      test_config(),
      factory_supervisor.get_by_name(factory_name2),
      process.new_name("nexus_hydr2_registry"),
      persistence,
      fixture_resolver,
      process.new_name("nexus_hydr2_bots"),
      None,
      dict.new(),
      dict.from_list([
        #("fakesrv", tools.ForeignServer(name: fake2.name, timeout_ms: 30_000)),
      ]),
      None,
    )
  let assert Ok(_subject) = thread_registry.get(started2.data, summary.id)
  // NO tools/list frame may arrive: hydration replays the frozen text.
  let assert Error(Nil) = process.receive(fake2.to_server, 300)
}

pub fn down_server_call_is_honest_tool_error_test() {
  // A hydrated thread's executor addresses the adapter by name; when
  // the server has exited, the call renders the honest tool error —
  // exercised here directly through the protocol executor, which is
  // exactly what a turn runs.
  let fake = start_fake("down", 30_000)
  complete_handshake(fake)
  process.send(fake.events, mcp.Exited(1))
  let assert Error(outcome) =
    tool_provider.run(
      provider: fake.name,
      tool: "t",
      timeout_ms: 2000,
      max_output_chars: 1000,
      cancel: process.new_subject(),
      ctx: tool_provider.empty_call_context(),
      arguments: "{}",
    )
  should.be_true(string.contains(outcome, "unavailable"))
  should.be_true(string.contains(outcome, "exited"))
}

pub fn corrupt_plain_manifest_entry_refuses_test() {
  // A manifest row carrying a frozen schema on a PLAIN (compiled)
  // name is corrupt — a write path that should not exist — and
  // refuses loudly instead of silently ignoring the schema.
  let assert Error(reason) =
    tools.by_entries_with(test_config(), dict.new(), dict.new(), [
      tools.ToolsetEntry("http_fetch", "x", Some("{}")),
    ])
  should.be_true(string.contains(reason, "corrupt"))
}

// ---------------------------------------------------------------------------
// Review-hardening pins (cubic round, PR #124)
// ---------------------------------------------------------------------------

pub fn feed_refuses_oversized_accumulation_before_concat_test() {
  // A partial frame left in the buffer, then a chunk big enough to
  // blow the cap: the accumulated frame is refused (TooBig) WITHOUT
  // the oversized tail ever becoming the new buffer, and the chunk's
  // own trailing line still parses.
  let #(frames1, feed2) = mcp.feed(mcp.new_feed(), bit_array_from("partial-"))
  frames1 |> should.equal([])
  let big = string.repeat("x", mcp.max_frame_bytes + 1)
  let #(frames2, _) = mcp.feed(feed2, bit_array_from(big <> "\nok\n"))
  frames2 |> should.equal([mcp.TooBig, mcp.Line("ok")])
}

pub fn parse_incoming_requires_jsonrpc_version_test() {
  // A stray log line with an unlucky "id" must not complete a pending
  // request: the spec's "jsonrpc":"2.0" is REQUIRED on every frame.
  let assert mcp.Garbage =
    mcp.parse_incoming("{\"id\":2,\"result\":{\"tools\":[]}}")
  let assert mcp.Garbage =
    mcp.parse_incoming("{\"jsonrpc\":\"1.0\",\"id\":2,\"result\":{}}")
}

pub fn decode_tools_list_refuses_duplicate_names_test() {
  let assert Ok(result) =
    json.parse(
      "{\"tools\":[{\"name\":\"t\",\"inputSchema\":{\"type\":\"object\"}},"
        <> "{\"name\":\"t\",\"inputSchema\":{\"type\":\"object\"}}]}",
      decode.dynamic,
    )
  let assert Error(reason) = mcp.decode_tools_list(result)
  should.be_true(string.contains(reason, "duplicate"))
}

pub fn decode_tools_list_refuses_nul_bytes_test() {
  // Postgres TEXT cannot carry NUL: a hostile description must refuse
  // at the MCP boundary, not fail a create inside the store.
  let assert Ok(result) =
    json.parse(
      "{\"tools\":[{\"name\":\"t\",\"description\":\"a\\u0000b\","
        <> "\"inputSchema\":{\"type\":\"object\"}}]}",
      decode.dynamic,
    )
  let assert Error(reason) = mcp.decode_tools_list(result)
  should.be_true(string.contains(reason, "NUL"))

  let assert Ok(result2) =
    json.parse(
      "{\"tools\":[{\"name\":\"t\",\"description\":\"ok\","
        <> "\"inputSchema\":{\"type\":\"object\",\"x\":\"\\u0000\"}}]}",
      decode.dynamic,
    )
  let assert Error(reason2) = mcp.decode_tools_list(result2)
  should.be_true(string.contains(reason2, "NUL"))
}

pub fn decode_tools_list_degrades_nul_title_without_refusing_tool_test() {
  // Display-only titles must never gate tool availability: a NUL-bearing
  // top-level title degrades to None (falling back to annotations.title),
  // and a NUL-bearing unused annotations.title does not refuse a valid
  // top-level title.
  let assert Ok(result) =
    json.parse(
      "{\"tools\":["
        <> "{\"name\":\"nul_top\",\"title\":\"a\\u0000b\","
        <> "\"annotations\":{\"title\":\"Safe Fallback\"},"
        <> "\"description\":\"ok\",\"inputSchema\":{\"type\":\"object\"}},"
        <> "{\"name\":\"nul_ann\",\"title\":\"Safe Top\","
        <> "\"annotations\":{\"title\":\"x\\u0000y\"},"
        <> "\"description\":\"ok\",\"inputSchema\":{\"type\":\"object\"}},"
        <> "{\"name\":\"nul_only\",\"title\":\"a\\u0000b\","
        <> "\"description\":\"ok\",\"inputSchema\":{\"type\":\"object\"}}"
        <> "]}",
      decode.dynamic,
    )
  let assert Ok(#([nul_top, nul_ann, nul_only], None)) =
    mcp.decode_tools_list(result)
  nul_top.title |> should.equal(Some("Safe Fallback"))
  nul_ann.title |> should.equal(Some("Safe Top"))
  nul_only.title |> should.equal(None)
}

pub fn split_refuses_malformed_qualified_names_test() {
  // Tool halves may contain `__` (e.g. Home Assistant's
  // `assist_satellite__broadcast`); provider halves still forbid `__`
  // and edge underscores so splitting at the first `__` is unambiguous.
  tool_provider.split("foo__bar__baz") |> should.equal(Ok(#("foo", "bar__baz")))
  tool_provider.split("_foo__bar") |> should.equal(Error(Nil))
  tool_provider.split("foo__") |> should.equal(Error(Nil))
  tool_provider.split("__bar") |> should.equal(Error(Nil))
  tool_provider.split("foo__bar.") |> should.equal(Error(Nil))
  let assert Ok(#("foo", "bar")) = tool_provider.split("foo__bar")
}

pub fn tools_list_pagination_cap_fails_loudly_test() {
  let fake = start_fake("cap", 30_000)
  complete_handshake(fake)
  let reply = ask_list_tools(fake, 30_000)
  // Ten pages served, the tenth still carrying a cursor: the cap is a
  // truncation GUARD — the ask fails, never silently omits tools.
  serve_paginated_pages(fake, 10, True)
  let assert Ok(Error(reason)) = process.receive(reply, 5000)
  should.be_true(string.contains(reason, "exceeds"))
}

pub fn tools_list_pagination_tenth_page_allowed_test() {
  let fake = start_fake("capok", 30_000)
  complete_handshake(fake)
  let reply = ask_list_tools(fake, 30_000)
  // A catalog that finishes exactly ON the tenth page is valid.
  serve_paginated_pages(fake, 10, False)
  let assert Ok(Ok(defs)) = process.receive(reply, 5000)
  list.length(defs) |> should.equal(10)
}

fn serve_paginated_pages(fake: Fake, pages: Int, final_cursor: Bool) -> Nil {
  case pages {
    0 -> Nil
    n -> {
      let assert Ok(frame) = process.receive(fake.to_server, 5000)
      let id = extract_int_field_unsafe(frame, "id")
      let cursor = case n {
        1 if final_cursor -> "final-cursor-at-cap"
        _ -> "page-" <> int.to_string(n)
      }
      let cursor_json = case n == 1 && !final_cursor {
        True -> ""
        False -> ",\"nextCursor\":\"" <> cursor <> "\""
      }
      server_says(
        fake,
        "{\"jsonrpc\":\"2.0\",\"id\":"
          <> int.to_string(id)
          <> ",\"result\":{\"tools\":[{\"name\":\"p"
          <> int.to_string(n)
          <> "\",\"inputSchema\":{\"type\":\"object\"}}]"
          <> cursor_json
          <> "}}",
      )
      serve_paginated_pages(fake, n - 1, final_cursor)
    }
  }
}

pub fn corrupt_row_ids_are_not_reminted_test() {
  // A store row skipped for a corrupt manifest must still protect its
  // id: the registry's minting counter seeds PAST the skip list, so a
  // fresh create can never collide with the corrupt row on insert.
  let persistence = store_mock.seam(store_mock.start())
  store_mock.ensure_fixture_provider(persistence)
  store_mock.ensure_fixture_bot(persistence)
  let factory_name = process.new_name("nexus_corrupt_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let seam =
    store.Store(..persistence, list_summaries: fn() { Ok(#([], ["s5"])) })
  let assert Ok(started) =
    thread_registry.start(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_corrupt_registry"),
      seam,
      fixture_resolver,
      process.new_name("nexus_corrupt_bots"),
      None,
      dict.new(),
      dict.new(),
      None,
    )
  let reply = process.new_subject()
  process.send(
    started.data,
    thread_registry.Create(
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        toolset: None,
        mcp_servers: [],
        bot_id: "b-fixture",
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
      reply,
    ),
  )
  let assert Ok(Ok(summary)) = process.receive(reply, 5000)
  // No s5 remint: the counter jumped past the skipped id.
  should.be_true(summary.id != "s5")
}

pub fn tools_list_duplicate_name_across_pages_fails_test() {
  let fake = start_fake("dupxpage", 30_000)
  complete_handshake(fake)
  let reply = ask_list_tools(fake, 30_000)
  // Page 1 names p1; the cursor continues onto a page that names p1
  // AGAIN — each page's own check passes, the accumulated catalog must
  // not.
  let assert Ok(frame1) = process.receive(fake.to_server, 5000)
  server_says(
    fake,
    "{\"jsonrpc\":\"2.0\",\"id\":"
      <> int.to_string(extract_int_field_unsafe(frame1, "id"))
      <> ",\"result\":{\"tools\":[{\"name\":\"p1\",\"inputSchema\":{\"type\":\"object\"}}],"
      <> "\"nextCursor\":\"more\"}}",
  )
  let assert Ok(frame2) = process.receive(fake.to_server, 5000)
  server_says(
    fake,
    "{\"jsonrpc\":\"2.0\",\"id\":"
      <> int.to_string(extract_int_field_unsafe(frame2, "id"))
      <> ",\"result\":{\"tools\":[{\"name\":\"p1\",\"inputSchema\":{\"type\":\"object\"}}]}}",
  )
  let assert Ok(Error(reason)) = process.receive(reply, 5000)
  should.be_true(string.contains(reason, "duplicate"))
}

pub fn feed_exactly_cap_line_accepted_on_any_chunk_boundary_test() {
  // A line of EXACTLY max_frame_bytes is valid: chunk-independent
  // acceptance, matching the single-chunk path.
  let exact = string.repeat("y", mcp.max_frame_bytes)
  // One chunk, newline included.
  let #(single, _) = mcp.feed(mcp.new_feed(), bit_array_from(exact <> "\n"))
  single |> should.equal([mcp.Line(exact)])
  // Two chunks, newline in the second: same verdict.
  let #(_, feed_mid) = mcp.feed(mcp.new_feed(), bit_array_from(exact))
  let #(split, _) = mcp.feed(feed_mid, bit_array_from("\n"))
  split |> should.equal([mcp.Line(exact)])
}

pub fn feed_one_over_cap_line_refused_on_any_chunk_boundary_test() {
  // cap+1 bytes: refused as soon as they are seen — with or without
  // the newline having arrived — and the feed is POISONED: the refused
  // frame's remainder is discarded through its terminating newline, so
  // a hostile suffix cannot re-enter parsing at a fake frame boundary.
  let big = string.repeat("z", mcp.max_frame_bytes + 1)
  // No newline yet: the over-cap tail is refused immediately and the
  // feed poisoned.
  let #(first, feed_mid) = mcp.feed(mcp.new_feed(), bit_array_from(big))
  first |> should.equal([mcp.TooBig])
  // Same verdict when the newline DID ride the same chunk (the frame
  // was split off complete and consumed — no poison there, so the next
  // frame is immediately readable).
  let #(one_chunk, one_chunk_feed) =
    mcp.feed(mcp.new_feed(), bit_array_from(big <> "\n"))
  one_chunk |> should.equal([mcp.TooBig])
  let #(after_one_chunk, _) = mcp.feed(one_chunk_feed, bit_array_from("ok\n"))
  after_one_chunk |> should.equal([mcp.Line("ok")])
  // The poisoned feed discards the remainder through its newline —
  // even when it looks like a valid frame.
  let #(remainder, feed_mid2) = mcp.feed(feed_mid, bit_array_from("\"x\":1\n"))
  remainder |> should.equal([])
  // ...and a frame AFTER the refused frame's newline parses normally.
  let #(after, _) = mcp.feed(feed_mid2, bit_array_from("\"real\":2\n"))
  after |> should.equal([mcp.Line("\"real\":2")])
}

pub fn server_ping_answered_with_empty_result_test() {
  let fake = start_fake("ping", 30_000)
  complete_handshake(fake)
  server_says(
    fake,
    "{\"jsonrpc\":\"2.0\",\"id\":\"health-1\",\"method\":\"ping\"}",
  )
  let assert Ok(reply_frame) = process.receive(fake.to_server, 5000)
  // MCP 2025-06-18: ping MUST be answered with an empty-object result
  // — a liveness check succeeds on a responsive connection.
  should.be_true(string.contains(reply_frame, "\"id\":\"health-1\""))
  should.be_true(string.contains(reply_frame, "\"result\":{}"))
}

pub fn busy_stdin_is_not_diagnosed_as_dead_test() {
  // A transient backpressure error from the transport keeps its
  // reason: the tool error names BUSY, not a closed stdin.
  let busy_transport =
    mcp.Transport(
      send_line: fn(_line) { Error("server stdin is busy") },
      arm: fn(events, selector, wrap) {
        process.select_map(selector, events, wrap)
      },
      close: fn() { Nil },
    )
  let name = adapter_name("busy")
  let probe = process.new_subject()
  let assert Ok(_) =
    mcp_adapter.start_probing(
      server: mcp.McpServer(
        name: "busy",
        transport: mcp.Stdio(command: "./unused", args: [], env: []),
        timeout_ms: None,
      ),
      name: name,
      deadline_ms: 30_000,
      transport: busy_transport,
      probe: probe,
    )
  let assert Ok(_) = process.receive(probe, 5000)
  // The initialize frame's send failed → Down with the BUSY reason,
  // honest and diagnosable.
  let reply = process.new_subject()
  process.send(
    process.named_subject(name),
    tool_provider.Call(
      ref: make_ref(),
      tool: "t",
      arguments: "{}",
      ctx: tool_provider.empty_call_context(),
      reply: reply,
    ),
  )
  let assert Ok(tool_provider.ToolErr(message)) = process.receive(reply, 5000)
  should.be_true(string.contains(message, "busy"))
  should.equal(string.contains(message, "closed"), False)
}

// ---------------------------------------------------------------------------
// Streamable HTTP transport tests (MCP 2025-06-18, #258 Phase 2)
// ---------------------------------------------------------------------------

/// Build an offline `mcp_http.HttpStream` that yields `chunks` in order and
/// optionally notifies `closed` when `stream.close()` is called.
fn scripted_http_stream(
  chunks: List(mcp_http.StreamChunk),
  closed: Option(process.Subject(Nil)),
) -> mcp_http.HttpStream {
  // Spawn a tiny state-holder process so `next()` is a pure pull closure.
  let ready = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      let reqs = process.new_subject()
      process.send(ready, reqs)
      scripted_stream_loop(reqs, chunks)
    })
  let assert Ok(reqs) = process.receive(ready, 2000)
  mcp_http.HttpStream(
    next: fn() {
      let reply = process.new_subject()
      process.send(reqs, Some(reply))
      case process.receive(reply, 2000) {
        Ok(chunk) -> chunk
        Error(Nil) -> panic as "scripted_http_stream: no chunk within 2s (stall)"
      }
    },
    close: fn() {
      process.send(reqs, None)
      case closed {
        Some(sub) -> process.send(sub, Nil)
        None -> Nil
      }
    },
  )
}

fn scripted_stream_loop(
  reqs: process.Subject(Option(process.Subject(mcp_http.StreamChunk))),
  remaining: List(mcp_http.StreamChunk),
) -> Nil {
  case process.receive(reqs, 5000) {
    Error(Nil) | Ok(None) -> Nil
    Ok(Some(reply)) ->
      case remaining {
        [] -> {
          process.send(reply, mcp_http.Done)
          scripted_stream_loop(reqs, [])
        }
        [first, ..rest] -> {
          process.send(reply, first)
          scripted_stream_loop(reqs, rest)
        }
      }
  }
}

fn call_when_ready(
  name: process.Name(tool_provider.Msg),
  tool: String,
  arguments: String,
  budget_ms: Int,
) -> tool_provider.ToolReply {
  let reply = process.new_subject()
  process.send(
    process.named_subject(name),
    tool_provider.Call(
      ref: make_ref(),
      tool: tool,
      arguments: arguments,
      ctx: tool_provider.empty_call_context(),
      reply: reply,
    ),
  )
  case process.receive(reply, 2000) {
    Ok(tool_provider.ToolErr(err)) ->
      case string.contains(err, "server not ready") && budget_ms > 20 {
        True -> {
          process.sleep(20)
          call_when_ready(name, tool, arguments, budget_ms - 20)
        }
        False -> tool_provider.ToolErr(err)
      }
    Ok(other) -> other
    Error(Nil) -> tool_provider.ToolErr("no reply within budget")
  }
}

fn has_header(
  headers: List(#(String, String)),
  name: String,
  value: String,
) -> Bool {
  let lower = string.lowercase(name)
  list.any(headers, fn(pair) {
    string.lowercase(pair.0) == lower && pair.1 == value
  })
}

pub fn http_post_headers_and_reserved_filtering_test() {
  let headers =
    mcp_http.build_post_headers(
      [
        #("Authorization", "Bearer tok_123"),
        #("X-Custom", "yes"),
        // Reserved headers must be stripped even if supplied.
        #("Content-Type", "text/plain"),
        #("Mcp-Session-Id", "spoofed"),
        #("MCP-Protocol-Version", "1999-01-01"),
        #("Host", "evil.example"),
      ],
      Some("sess-42"),
      mcp.protocol_version,
    )
  should.be_true(has_header(headers, "content-type", "application/json"))
  should.be_true(has_header(
    headers,
    "accept",
    "application/json, text/event-stream",
  ))
  should.be_true(has_header(
    headers,
    "mcp-protocol-version",
    mcp.protocol_version,
  ))
  should.be_true(has_header(headers, "mcp-session-id", "sess-42"))
  should.be_true(has_header(headers, "authorization", "Bearer tok_123"))
  should.be_true(has_header(headers, "x-custom", "yes"))
  should.equal(has_header(headers, "content-type", "text/plain"), False)
  should.equal(has_header(headers, "mcp-session-id", "spoofed"), False)
  should.equal(has_header(headers, "host", "evil.example"), False)

  // Client requests yield their integer ID; notifications and server-request
  // replies (no "method") yield None so ping replies cannot collide with
  // pending client calls.
  mcp_http.extract_request_id(
    "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{}}",
  )
  |> should.equal(Some(7))
  mcp_http.extract_request_id(
    "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
  )
  |> should.equal(None)
  mcp_http.extract_request_id("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{}}")
  |> should.equal(None)
}

pub fn sse_edge_cases_leading_blank_split_lf_bare_data_and_combining_mark_test() {
  // Leading blank line does not count against 6-byte cap.
  let assert Ok(#(["x"], _)) =
    sse.feed(sse.new(6), bit_array.from_string("\ndata:x\n\n"))

  // Split \n + \n delimiter at exact 6-byte cap does not charge the first LF.
  let assert Ok(#([], f1)) =
    sse.feed(sse.new(6), bit_array.from_string("data:x\n"))
  let assert Ok(#(["x"], _)) = sse.feed(f1, bit_array.from_string("\n"))

  // Bare `data` line yields an empty value, joined with `\n`.
  let assert Ok(#(["\nx"], _)) =
    sse.feed(sse.new(64), bit_array.from_string("data\ndata:x\n\n"))

  // Combining mark immediately after `data:` is preserved (no grapheme drop).
  let assert Ok(#(["\u{0301}a"], _)) =
    sse.feed(sse.new(64), bit_array.from_string("data:\u{0301}a\n\n"))
}

pub fn http_json_lifecycle_session_id_and_delete_test() {
  let seen = process.new_subject()
  let url = "https://mcp.example.com/mcp"
  let custom = [#("Authorization", "Bearer secret")]

  let client = fn(req: mcp_http.HttpRequest) {
    process.send(seen, req)
    case req.method {
      http.Delete ->
        Ok(scripted_http_stream([mcp_http.Status(204), mcp_http.Done], None))
      _ ->
        case string.contains(req.body, "\"initialize\"") {
          True ->
            Ok(scripted_http_stream(
              [
                mcp_http.Status(200),
                mcp_http.Headers([
                  #("content-type", "application/json; charset=utf-8"),
                  #("mcp-session-id", "sess-abc-123"),
                ]),
                // Pretty-printed multi-line JSON body split across chunks.
                mcp_http.BodyChunk(bit_array.from_string(
                  "{\n  \"jsonrpc\": \"2.0\",\n  \"id\": 1,\n",
                )),
                mcp_http.BodyChunk(bit_array.from_string(
                  "  \"result\": {\"protocolVersion\": \""
                  <> mcp.protocol_version
                  <> "\", \"capabilities\": {\"tools\": {}}, \"serverInfo\": {\"name\": \"http-srv\", \"version\": \"1\"}}\n}",
                )),
                mcp_http.Done,
              ],
              None,
            ))
          False ->
            case string.contains(req.body, "\"notifications/initialized\"") {
              True ->
                Ok(scripted_http_stream(
                  [
                    mcp_http.Status(202),
                    mcp_http.Headers([]),
                    mcp_http.Done,
                  ],
                  None,
                ))
              False ->
                case string.contains(req.body, "\"tools/list\"") {
                  True ->
                    Ok(scripted_http_stream(
                      [
                        mcp_http.Status(200),
                        mcp_http.Headers([
                          #("content-type", "application/json"),
                        ]),
                        mcp_http.BodyChunk(bit_array.from_string(
                          "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"echo\",\"description\":\"Echo text\",\"inputSchema\":{\"type\":\"object\"}}]}}",
                        )),
                        mcp_http.Done,
                      ],
                      None,
                    ))
                  False ->
                    Ok(scripted_http_stream(
                      [
                        mcp_http.Status(200),
                        mcp_http.Headers([
                          #("content-type", "application/json"),
                        ]),
                        mcp_http.BodyChunk(bit_array.from_string(
                          "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"hello from http\"}]}}",
                        )),
                        mcp_http.Done,
                      ],
                      None,
                    ))
                }
            }
        }
    }
  }

  let name = adapter_name("http_json")
  let assert Ok(started) =
    mcp_adapter.start_with_opener(
      server: mcp.McpServer(
        name: "http_json",
        transport: mcp.Http(url: url, headers: custom, auth_provider: None),
        timeout_ms: None,
      ),
      name: name,
      deadline_ms: 5000,
      open: fn(events) {
        mcp_http.open_with_client(
          url: url,
          headers: custom,
          auth_provider: None,
          deadline_ms: 5000,
          events: events,
          max_frame_bytes: mcp.max_frame_bytes,
          client: client,
        )
      },
    )

  // 1. initialize POST (no Mcp-Session-Id yet)
  let assert Ok(init_req) = process.receive(seen, 2000)
  init_req.method |> should.equal(http.Post)
  init_req.url |> should.equal(url)
  should.be_true(has_header(init_req.headers, "authorization", "Bearer secret"))
  should.equal(
    has_header(init_req.headers, "mcp-session-id", "sess-abc-123"),
    False,
  )

  // 2. notifications/initialized POST carries negotiated Mcp-Session-Id
  let assert Ok(notif_req) = process.receive(seen, 2000)
  should.be_true(string.contains(notif_req.body, "notifications/initialized"))
  should.be_true(has_header(notif_req.headers, "mcp-session-id", "sess-abc-123"))

  // 3. tools/list succeeds over HTTP with Mcp-Session-Id
  let assert Ok([tool_def]) = tool_provider.list_tools(name, 5000)
  tool_def.name |> should.equal("echo")
  let assert Ok(list_req) = process.receive(seen, 2000)
  should.be_true(has_header(list_req.headers, "mcp-session-id", "sess-abc-123"))

  // 4. tools/call succeeds over HTTP with Mcp-Session-Id
  let reply = process.new_subject()
  process.send(
    process.named_subject(name),
    tool_provider.Call(
      ref: make_ref(),
      tool: "echo",
      arguments: "{\"text\":\"hi\"}",
      ctx: tool_provider.empty_call_context(),
      reply: reply,
    ),
  )
  let assert Ok(tool_provider.ToolOk("hello from http")) =
    process.receive(reply, 2000)
  let assert Ok(call_req) = process.receive(seen, 2000)
  should.be_true(has_header(call_req.headers, "mcp-session-id", "sess-abc-123"))

  // 5. Graceful stop sends best-effort DELETE with Mcp-Session-Id
  mcp_adapter.stop(started.data)
  let assert Ok(del_req) = process.receive(seen, 2000)
  del_req.method |> should.equal(http.Delete)
  del_req.url |> should.equal(url)
  should.be_true(has_header(del_req.headers, "mcp-session-id", "sess-abc-123"))
  should.be_true(has_header(del_req.headers, "authorization", "Bearer secret"))
}

pub fn http_sse_streaming_utf8_bom_crlf_and_multi_event_test() {
  let url = "https://mcp.example.com/sse"

  let client = fn(req: mcp_http.HttpRequest) {
    case string.contains(req.body, "\"initialize\"") {
      True ->
        Ok(scripted_http_stream(
          [
            mcp_http.Status(200),
            mcp_http.Headers([
              #("content-type", "text/event-stream"),
              #("mcp-session-id", "sse-sess-1"),
            ]),
            // Leading UTF-8 BOM + CRLF + comment + event header + split data
            mcp_http.BodyChunk(bit_array.from_string(
              "\u{FEFF}: keepalive\r\nevent: message\r\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\""
              <> mcp.protocol_version
              <> "\",\"capabilities\":{}}}\r\n\r\n",
            )),
            mcp_http.Done,
          ],
          None,
        ))
      False ->
        case string.contains(req.body, "\"notifications/initialized\"") {
          True ->
            Ok(scripted_http_stream(
              [mcp_http.Status(202), mcp_http.Headers([]), mcp_http.Done],
              None,
            ))
          False -> {
            // Split a 4-byte UTF-8 emoji (🚀 = F0 9F 9A 80) across two chunks,
            // preceded by a server notification event in the same SSE stream.
            let prefix =
              bit_array.from_string(
                "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{}}\n\n"
                <> "data: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"ok ",
              )
            let chunk1 = bit_array.append(prefix, <<0xF0, 0x9F>>)
            let chunk2 =
              bit_array.append(
                <<0x9A, 0x80>>,
                bit_array.from_string("\"}]}}\n\n"),
              )
            Ok(scripted_http_stream(
              [
                mcp_http.Status(200),
                mcp_http.Headers([#("content-type", "text/event-stream")]),
                mcp_http.BodyChunk(chunk1),
                mcp_http.BodyChunk(chunk2),
                mcp_http.Done,
              ],
              None,
            ))
          }
        }
    }
  }

  let name = adapter_name("http_sse")
  let assert Ok(started) =
    mcp_adapter.start_with_opener(
      server: mcp.McpServer(
        name: "http_sse",
        transport: mcp.Http(url: url, headers: [], auth_provider: None),
        timeout_ms: None,
      ),
      name: name,
      deadline_ms: 5000,
      open: fn(events) {
        mcp_http.open_with_client(
          url: url,
          headers: [],
          auth_provider: None,
          deadline_ms: 5000,
          events: events,
          max_frame_bytes: mcp.max_frame_bytes,
          client: client,
        )
      },
    )

  // Poll until the async initialize handshake finishes.
  let assert tool_provider.ToolOk("ok 🚀") =
    call_when_ready(name, "launch", "{}", 5000)
  mcp_adapter.stop(started.data)
}

pub fn http_404_session_expired_degrades_adapter_test() {
  let seen = process.new_subject()
  let url = "https://mcp.example.com/mcp"

  let client = fn(req: mcp_http.HttpRequest) {
    process.send(seen, req.method)
    case string.contains(req.body, "\"initialize\"") {
      True ->
        Ok(scripted_http_stream(
          [
            mcp_http.Status(200),
            mcp_http.Headers([
              #("content-type", "application/json"),
              #("mcp-session-id", "expired-sess"),
            ]),
            mcp_http.BodyChunk(bit_array.from_string(
              "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\""
              <> mcp.protocol_version
              <> "\",\"capabilities\":{}}}",
            )),
            mcp_http.Done,
          ],
          None,
        ))
      False ->
        case string.contains(req.body, "\"notifications/initialized\"") {
          True ->
            Ok(scripted_http_stream(
              [mcp_http.Status(202), mcp_http.Headers([]), mcp_http.Done],
              None,
            ))
          False ->
            // Session expired -> HTTP 404
            Ok(scripted_http_stream(
              [mcp_http.Status(404), mcp_http.Headers([]), mcp_http.Done],
              None,
            ))
        }
    }
  }

  let name = adapter_name("http_404")
  let assert Ok(started) =
    mcp_adapter.start_with_opener(
      server: mcp.McpServer(
        name: "http_404",
        transport: mcp.Http(url: url, headers: [], auth_provider: None),
        timeout_ms: None,
      ),
      name: name,
      deadline_ms: 5000,
      open: fn(events) {
        mcp_http.open_with_client(
          url: url,
          headers: [],
          auth_provider: None,
          deadline_ms: 5000,
          events: events,
          max_frame_bytes: mcp.max_frame_bytes,
          client: client,
        )
      },
    )

  // Consume initialize + notifications/initialized
  let assert Ok(http.Post) = process.receive(seen, 2000)
  let assert Ok(http.Post) = process.receive(seen, 2000)

  // tools/list triggers 404 -> adapter degrades with session expired reason
  let assert Error(reason) = tool_provider.list_tools(name, 5000)
  should.be_true(string.contains(reason, "404"))
  should.be_true(string.contains(reason, "session expired"))
  let assert Ok(http.Post) = process.receive(seen, 2000)

  // Stopping after session expired should NOT send a redundant DELETE
  mcp_adapter.stop(started.data)
  process.receive(seen, 100) |> should.equal(Error(Nil))
}

pub fn http_error_500_on_call_and_401_on_init_test() {
  let url = "https://mcp.example.com/mcp"

  // Part A: HTTP 401 on initialize degrades the adapter cleanly.
  let unauth_client = fn(_req: mcp_http.HttpRequest) {
    Ok(scripted_http_stream(
      [
        mcp_http.Status(401),
        mcp_http.Headers([#("content-type", "text/plain")]),
        mcp_http.BodyChunk(bit_array.from_string("invalid bearer token")),
        mcp_http.Done,
      ],
      None,
    ))
  }
  let name_unauth = adapter_name("http_401")
  let assert Ok(started_unauth) =
    mcp_adapter.start_with_opener(
      server: mcp.McpServer(
        name: "http_401",
        transport: mcp.Http(url: url, headers: [], auth_provider: None),
        timeout_ms: None,
      ),
      name: name_unauth,
      deadline_ms: 5000,
      open: fn(events) {
        mcp_http.open_with_client(
          url: url,
          headers: [],
          auth_provider: None,
          deadline_ms: 5000,
          events: events,
          max_frame_bytes: mcp.max_frame_bytes,
          client: unauth_client,
        )
      },
    )
  let assert Error(init_err) = tool_provider.list_tools(name_unauth, 5000)
  should.be_true(string.contains(init_err, "401"))
  should.be_true(string.contains(init_err, "invalid bearer token"))
  mcp_adapter.stop(started_unauth.data)

  // Part B: HTTP 500 on one tools/call fails that call without killing the session.
  let flaky_client = fn(req: mcp_http.HttpRequest) {
    case string.contains(req.body, "\"initialize\"") {
      True ->
        Ok(scripted_http_stream(
          [
            mcp_http.Status(200),
            mcp_http.Headers([#("content-type", "application/json")]),
            mcp_http.BodyChunk(bit_array.from_string(
              "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\""
              <> mcp.protocol_version
              <> "\",\"capabilities\":{}}}",
            )),
            mcp_http.Done,
          ],
          None,
        ))
      False ->
        case string.contains(req.body, "\"notifications/initialized\"") {
          True ->
            Ok(scripted_http_stream(
              [mcp_http.Status(202), mcp_http.Headers([]), mcp_http.Done],
              None,
            ))
          False ->
            case string.contains(req.body, "\"boom\"") {
              True ->
                Ok(scripted_http_stream(
                  [
                    mcp_http.Status(500),
                    mcp_http.Headers([#("content-type", "text/plain")]),
                    mcp_http.BodyChunk(bit_array.from_string("upstream oops")),
                    mcp_http.Done,
                  ],
                  None,
                ))
              False ->
                Ok(scripted_http_stream(
                  [
                    mcp_http.Status(200),
                    mcp_http.Headers([#("content-type", "application/json")]),
                    mcp_http.BodyChunk(bit_array.from_string(
                      "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"still alive\"}]}}",
                    )),
                    mcp_http.Done,
                  ],
                  None,
                ))
            }
        }
    }
  }
  let name_flaky = adapter_name("http_500")
  let assert Ok(started_flaky) =
    mcp_adapter.start_with_opener(
      server: mcp.McpServer(
        name: "http_500",
        transport: mcp.Http(url: url, headers: [], auth_provider: None),
        timeout_ms: None,
      ),
      name: name_flaky,
      deadline_ms: 5000,
      open: fn(events) {
        mcp_http.open_with_client(
          url: url,
          headers: [],
          auth_provider: None,
          deadline_ms: 5000,
          events: events,
          max_frame_bytes: mcp.max_frame_bytes,
          client: flaky_client,
        )
      },
    )
  let assert tool_provider.ToolErr(err500) =
    call_when_ready(name_flaky, "boom", "{}", 5000)
  should.be_true(string.contains(err500, "HTTP 500"))
  should.be_true(string.contains(err500, "upstream oops"))

  let assert tool_provider.ToolOk("still alive") =
    call_when_ready(name_flaky, "ok", "{}", 5000)
  mcp_adapter.stop(started_flaky.data)
}

pub fn http_max_frame_bytes_cap_json_and_sse_test() {
  let url = "https://mcp.example.com/mcp"
  let json_closed = process.new_subject()
  let sse_closed = process.new_subject()
  let json_pulls = process.new_subject()
  let sse_pulls = process.new_subject()
  // Tight cap (256 bytes) so test stays fast while proving bounded reads.
  let small_cap = 256
  let big_chunk = bit_array.from_string(string.repeat("x", 300))

  let tracked_stream = fn(
    chunks: List(mcp_http.StreamChunk),
    closed_sub: process.Subject(Nil),
    pulls_sub: process.Subject(Nil),
  ) {
    let base = scripted_http_stream(chunks, Some(closed_sub))
    mcp_http.HttpStream(
      next: fn() {
        process.send(pulls_sub, Nil)
        base.next()
      },
      close: base.close,
    )
  }

  let client = fn(req: mcp_http.HttpRequest) {
    case string.contains(req.body, "\"initialize\"") {
      True ->
        Ok(scripted_http_stream(
          [
            mcp_http.Status(200),
            mcp_http.Headers([#("content-type", "application/json")]),
            mcp_http.BodyChunk(bit_array.from_string(
              "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\""
              <> mcp.protocol_version
              <> "\",\"capabilities\":{}}}",
            )),
            mcp_http.Done,
          ],
          None,
        ))
      False ->
        case string.contains(req.body, "\"notifications/initialized\"") {
          True ->
            Ok(scripted_http_stream(
              [mcp_http.Status(202), mcp_http.Headers([]), mcp_http.Done],
              None,
            ))
          False ->
            case string.contains(req.body, "\"big_json\"") {
              True ->
                Ok(tracked_stream(
                  [
                    mcp_http.Status(200),
                    mcp_http.Headers([#("content-type", "application/json")]),
                    mcp_http.BodyChunk(big_chunk),
                    mcp_http.BodyChunk(big_chunk),
                    mcp_http.Done,
                  ],
                  json_closed,
                  json_pulls,
                ))
              False ->
                Ok(tracked_stream(
                  [
                    mcp_http.Status(200),
                    mcp_http.Headers([#("content-type", "text/event-stream")]),
                    mcp_http.BodyChunk(bit_array.append(
                      bit_array.from_string("data: "),
                      big_chunk,
                    )),
                    mcp_http.BodyChunk(bit_array.from_string("\n\n")),
                    mcp_http.Done,
                  ],
                  sse_closed,
                  sse_pulls,
                ))
            }
        }
    }
  }

  let name = adapter_name("http_cap")
  let assert Ok(started) =
    mcp_adapter.start_with_opener(
      server: mcp.McpServer(
        name: "http_cap",
        transport: mcp.Http(url: url, headers: [], auth_provider: None),
        timeout_ms: None,
      ),
      name: name,
      deadline_ms: 5000,
      open: fn(events) {
        mcp_http.open_with_client(
          url: url,
          headers: [],
          auth_provider: None,
          deadline_ms: 5000,
          events: events,
          max_frame_bytes: small_cap,
          client: client,
        )
      },
    )
  // Oversized application/json body aborts and closes the stream immediately
  // without pulling the second body chunk (3 pulls: Status, Headers, chunk 1).
  let assert tool_provider.ToolErr(json_err) =
    call_when_ready(name, "big_json", "{}", 5000)
  should.be_true(string.contains(json_err, "max_frame_bytes"))
  let assert Ok(Nil) = process.receive(json_closed, 2000)
  let assert Ok(Nil) = process.receive(json_pulls, 1000)
  let assert Ok(Nil) = process.receive(json_pulls, 1000)
  let assert Ok(Nil) = process.receive(json_pulls, 1000)
  process.receive(json_pulls, 100) |> should.equal(Error(Nil))

  // Oversized text/event-stream event aborts and closes the stream immediately
  // without pulling the trailing chunk (3 pulls: Status, Headers, chunk 1).
  let assert tool_provider.ToolErr(sse_err) =
    call_when_ready(name, "big_sse", "{}", 5000)
  should.be_true(string.contains(sse_err, "max_frame_bytes"))
  let assert Ok(Nil) = process.receive(sse_closed, 2000)
  let assert Ok(Nil) = process.receive(sse_pulls, 1000)
  let assert Ok(Nil) = process.receive(sse_pulls, 1000)
  let assert Ok(Nil) = process.receive(sse_pulls, 1000)
  process.receive(sse_pulls, 100) |> should.equal(Error(Nil))

  mcp_adapter.stop(started.data)
}

pub fn http_auth_provider_dynamic_bearer_and_401_single_retry_test() {
  let seen_reqs = process.new_subject()
  let seen_auth_calls = process.new_subject()
  let url = "https://mcp.example.com/oauth-mcp"

  // Tiny stateful token provider actor: starts at "tok-1", rotates to "tok-2"
  // when called with force_refresh = True.
  let assert Ok(tok_actor) =
    actor.new("tok-1")
    |> actor.on_message(fn(current, msg: #(Bool, process.Subject(String))) {
      let #(force, reply) = msg
      process.send(seen_auth_calls, force)
      let next = case force {
        True -> "tok-2"
        False -> current
      }
      process.send(reply, next)
      actor.continue(next)
    })
    |> actor.start

  let auth_provider =
    mcp.AuthProvider(
      get_token: fn(rejected: Option(String)) {
        Ok(
          actor.call(tok_actor.data, 2000, fn(r) {
            #(option.is_some(rejected), r)
          }),
        )
      },
      on_unauthorized: fn(_tok) { Nil },
    )

  let client = fn(req: mcp_http.HttpRequest) {
    process.send(seen_reqs, req)
    case req.method {
      http.Delete ->
        Ok(scripted_http_stream(
          [mcp_http.Status(204), mcp_http.Headers([]), mcp_http.Done],
          None,
        ))
      _ ->
        case string.contains(req.body, "\"initialize\"") {
          True ->
            Ok(scripted_http_stream(
              [
                mcp_http.Status(200),
                mcp_http.Headers([
                  #("content-type", "application/json"),
                  #("mcp-session-id", "oauth-sess-1"),
                ]),
                mcp_http.BodyChunk(bit_array.from_string(
                  "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\""
                  <> mcp.protocol_version
                  <> "\",\"capabilities\":{}}}",
                )),
                mcp_http.Done,
              ],
              None,
            ))
          False ->
            case string.contains(req.body, "\"notifications/initialized\"") {
              True ->
                Ok(scripted_http_stream(
                  [mcp_http.Status(202), mcp_http.Headers([]), mcp_http.Done],
                  None,
                ))
              False ->
                // Require Bearer tok-2 on tools/call; reject tok-1 with 401.
                case has_header(req.headers, "authorization", "Bearer tok-2") {
                  False ->
                    Ok(scripted_http_stream(
                      [
                        mcp_http.Status(401),
                        mcp_http.Headers([#("content-type", "text/plain")]),
                        mcp_http.BodyChunk(bit_array.from_string(
                          "token expired",
                        )),
                        mcp_http.Done,
                      ],
                      None,
                    ))
                  True ->
                    Ok(scripted_http_stream(
                      [
                        mcp_http.Status(200),
                        mcp_http.Headers([
                          #("content-type", "application/json"),
                        ]),
                        mcp_http.BodyChunk(bit_array.from_string(
                          "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"after refresh\"}]}}",
                        )),
                        mcp_http.Done,
                      ],
                      None,
                    ))
                }
            }
        }
    }
  }

  // Pass a static Authorization header alongside X-Tenant to verify
  // auth_provider strips any static Authorization header while preserving others.
  let static_headers = [
    #("Authorization", "Bearer stale-static"),
    #("X-Tenant", "acme"),
  ]
  let name = adapter_name("http_oauth_retry")
  let assert Ok(started) =
    mcp_adapter.start_with_opener(
      server: mcp.McpServer(
        name: "http_oauth_retry",
        transport: mcp.Http(
          url: url,
          headers: static_headers,
          auth_provider: Some(auth_provider),
        ),
        timeout_ms: None,
      ),
      name: name,
      deadline_ms: 5000,
      open: fn(events) {
        mcp_http.open_with_client(
          url: url,
          headers: static_headers,
          auth_provider: Some(auth_provider),
          deadline_ms: 5000,
          events: events,
          max_frame_bytes: mcp.max_frame_bytes,
          client: client,
        )
      },
    )

  // Handshake requests use tok-1 and never stale-static.
  let assert Ok(init_req) = process.receive(seen_reqs, 2000)
  should.be_true(has_header(init_req.headers, "authorization", "Bearer tok-1"))
  should.be_false(has_header(
    init_req.headers,
    "authorization",
    "Bearer stale-static",
  ))
  should.be_true(has_header(init_req.headers, "x-tenant", "acme"))
  let assert Ok(False) = process.receive(seen_auth_calls, 2000)

  let assert Ok(notif_req) = process.receive(seen_reqs, 2000)
  should.be_true(has_header(notif_req.headers, "authorization", "Bearer tok-1"))
  let assert Ok(False) = process.receive(seen_auth_calls, 2000)

  // tools/call: attempt 1 sends tok-1 -> 401 -> force_refresh=True -> tok-2 -> 200.
  let assert tool_provider.ToolOk("after refresh") =
    call_when_ready(name, "ping_tool", "{}", 5000)

  let assert Ok(call_req_1) = process.receive(seen_reqs, 2000)
  should.be_true(has_header(call_req_1.headers, "authorization", "Bearer tok-1"))
  let assert Ok(call_req_2) = process.receive(seen_reqs, 2000)
  should.be_true(has_header(call_req_2.headers, "authorization", "Bearer tok-2"))
  let assert Ok(False) = process.receive(seen_auth_calls, 2000)
  let assert Ok(True) = process.receive(seen_auth_calls, 2000)

  // Graceful stop sends DELETE with the refreshed bearer token (tok-2).
  mcp_adapter.stop(started.data)
  let assert Ok(del_req) = process.receive(seen_reqs, 2000)
  del_req.method |> should.equal(http.Delete)
  should.be_true(has_header(del_req.headers, "authorization", "Bearer tok-2"))
}

pub fn http_auth_provider_401_retry_exhausted_and_refresh_error_test() {
  let url = "https://mcp.example.com/oauth-fail"

  // Part A: Server returns 401 on BOTH initial request and retry ->
  // auth_provider(Some("tok-old")) is called ONLY ONCE, on_unauthorized fires
  // with "tok-still-bad", and caller gets HTTP 401 error.
  let seen_a = process.new_subject()
  let unauth_a = process.new_subject()
  let auth_a =
    mcp.AuthProvider(
      get_token: fn(rejected: Option(String)) {
        process.send(seen_a, option.is_some(rejected))
        Ok(case rejected {
          None -> "tok-old"
          Some(_) -> "tok-still-bad"
        })
      },
      on_unauthorized: fn(tok: String) { process.send(unauth_a, tok) },
    )
  let always_401_on_call = fn(req: mcp_http.HttpRequest) {
    case string.contains(req.body, "\"initialize\"") {
      True ->
        Ok(scripted_http_stream(
          [
            mcp_http.Status(200),
            mcp_http.Headers([#("content-type", "application/json")]),
            mcp_http.BodyChunk(bit_array.from_string(
              "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\""
              <> mcp.protocol_version
              <> "\",\"capabilities\":{}}}",
            )),
            mcp_http.Done,
          ],
          None,
        ))
      False ->
        case string.contains(req.body, "\"notifications/initialized\"") {
          True ->
            Ok(scripted_http_stream(
              [mcp_http.Status(202), mcp_http.Headers([]), mcp_http.Done],
              None,
            ))
          False ->
            Ok(scripted_http_stream(
              [
                mcp_http.Status(401),
                mcp_http.Headers([#("content-type", "text/plain")]),
                mcp_http.BodyChunk(bit_array.from_string("still unauthorized")),
                mcp_http.Done,
              ],
              None,
            ))
        }
    }
  }
  let name_a = adapter_name("http_oauth_401_twice")
  let assert Ok(started_a) =
    mcp_adapter.start_with_opener(
      server: mcp.McpServer(
        name: "http_oauth_401_twice",
        transport: mcp.Http(url: url, headers: [], auth_provider: Some(auth_a)),
        timeout_ms: None,
      ),
      name: name_a,
      deadline_ms: 5000,
      open: fn(events) {
        mcp_http.open_with_client(
          url: url,
          headers: [],
          auth_provider: Some(auth_a),
          deadline_ms: 5000,
          events: events,
          max_frame_bytes: mcp.max_frame_bytes,
          client: always_401_on_call,
        )
      },
    )
  // Consume initialize + notifications/initialized auth calls
  let assert Ok(False) = process.receive(seen_a, 2000)
  let assert Ok(False) = process.receive(seen_a, 2000)

  let assert tool_provider.ToolErr(err_a) =
    call_when_ready(name_a, "check", "{}", 5000)
  should.be_true(string.contains(err_a, "401"))
  should.be_true(string.contains(err_a, "still unauthorized"))
  let assert Ok(False) = process.receive(seen_a, 2000)
  let assert Ok(True) = process.receive(seen_a, 2000)
  // Must NOT loop with a second force_refresh, and on_unauthorized reports
  // the rejected replacement token!
  process.receive(seen_a, 100) |> should.equal(Error(Nil))
  let assert Ok("tok-still-bad") = process.receive(unauth_a, 2000)
  mcp_adapter.stop(started_a.data)

  // Part B: On 401, get_token(Some(_)) returns Error -> no second POST, error surfaces.
  let posts_b = process.new_subject()
  let auth_b =
    mcp.AuthProvider(
      get_token: fn(rejected: Option(String)) {
        case rejected {
          None -> Ok("tok-initial")
          Some(_) -> Error("MCP server requires OAuth re-authorization")
        }
      },
      on_unauthorized: fn(_tok) { Nil },
    )
  let client_b = fn(req: mcp_http.HttpRequest) {
    process.send(posts_b, req.body)
    always_401_on_call(req)
  }
  let name_b = adapter_name("http_oauth_refresh_err")
  let assert Ok(started_b) =
    mcp_adapter.start_with_opener(
      server: mcp.McpServer(
        name: "http_oauth_refresh_err",
        transport: mcp.Http(url: url, headers: [], auth_provider: Some(auth_b)),
        timeout_ms: None,
      ),
      name: name_b,
      deadline_ms: 5000,
      open: fn(events) {
        mcp_http.open_with_client(
          url: url,
          headers: [],
          auth_provider: Some(auth_b),
          deadline_ms: 5000,
          events: events,
          max_frame_bytes: mcp.max_frame_bytes,
          client: client_b,
        )
      },
    )
  let assert Ok(_) = process.receive(posts_b, 2000)
  let assert Ok(_) = process.receive(posts_b, 2000)

  let assert tool_provider.ToolErr(err_b) =
    call_when_ready(name_b, "check", "{}", 5000)
  should.be_true(string.contains(err_b, "requires OAuth re-authorization"))
  // Only ONE POST for the tools/call (no retry after refresh failed).
  let assert Ok(_) = process.receive(posts_b, 2000)
  process.receive(posts_b, 100) |> should.equal(Error(Nil))
  mcp_adapter.stop(started_b.data)

  // Part C: get_token(None) returns Error -> zero HTTP POSTs issued.
  let posts_c = process.new_subject()
  let auth_c =
    mcp.AuthProvider(
      get_token: fn(_rejected: Option(String)) {
        Error("no OAuth token available")
      },
      on_unauthorized: fn(_tok) { Nil },
    )
  let client_c = fn(req: mcp_http.HttpRequest) {
    process.send(posts_c, req.body)
    always_401_on_call(req)
  }
  let name_c = adapter_name("http_oauth_no_token")
  let assert Ok(started_c) =
    mcp_adapter.start_with_opener(
      server: mcp.McpServer(
        name: "http_oauth_no_token",
        transport: mcp.Http(url: url, headers: [], auth_provider: Some(auth_c)),
        timeout_ms: None,
      ),
      name: name_c,
      deadline_ms: 5000,
      open: fn(events) {
        mcp_http.open_with_client(
          url: url,
          headers: [],
          auth_provider: Some(auth_c),
          deadline_ms: 5000,
          events: events,
          max_frame_bytes: mcp.max_frame_bytes,
          client: client_c,
        )
      },
    )
  let assert Error(err_c) = tool_provider.list_tools(name_c, 5000)
  should.be_true(string.contains(err_c, "no OAuth token available"))
  process.receive(posts_c, 100) |> should.equal(Error(Nil))
  mcp_adapter.stop(started_c.data)
}
