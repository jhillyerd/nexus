//// MCP Streamable HTTP client transport (MCP 2025-06-18, GitHub #258).
////
//// Implements `mcp.Transport(msg)` over HTTP POST/DELETE so `mcp_adapter`
//// preserves its entire actor state machine (handshake, `tools/list`,
//// `tools/call`, cancellation, per-call deadlines, `Down` degradation)
//// unchanged across stdio and HTTP servers.
////
//// Wire contract (MCP 2025-06-18 §2.1):
//// - Every outbound JSON-RPC frame is `POST`ed to the configured URL with
////   `Content-Type: application/json`, `Accept: application/json, text/event-stream`,
////   `MCP-Protocol-Version: 2025-06-18`, any configured custom headers, and
////   `Mcp-Session-Id` once negotiated.
//// - `202 Accepted` / `204 No Content` is accepted for notifications
////   (`notifications/initialized`, `notifications/cancelled`).
//// - `200 OK` with `application/json` reads a bounded body (`<= max_frame_bytes`),
////   compacts JSON whitespace newlines, and emits a newline-terminated frame.
//// - `200 OK` with `text/event-stream` streams chunks through `nexus/support/sse`
////   (`max_frame_bytes` cap), emitting each `data:` payload immediately as a
////   newline-terminated frame.
//// - `Mcp-Session-Id` is captured from the `initialize` response headers and
////   installed synchronously BEFORE forwarding the response frame to the
////   adapter, so `notifications/initialized` and all subsequent requests carry it.
//// - `404 Not Found` when a session ID was sent degrades the adapter cleanly
////   via `mcp.Closed("HTTP 404: MCP session expired")`.
//// - Graceful adapter stop (`transport.close()`) sends a best-effort `DELETE`
////   with `Mcp-Session-Id` when a session is active.

import gleam/bit_array
import gleam/bytes_tree.{type BytesTree}
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/http.{type Method, Delete, Post}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import nexus/llm/hackney
import nexus/support/rescue
import nexus/support/sse
import nexus/tools/mcp

/// Short budget for best-effort `DELETE` teardown on adapter stop.
const delete_timeout_ms = 1500

/// Maximum error body bytes retained for non-2xx diagnostic snippets.
const max_error_body_bytes = 512

/// Defensive byte cap when draining an unexpected body on 202/204 responses.
const max_no_body_bytes = 4096

/// Maximum concurrent in-flight HTTP POST workers per MCP session.
const max_in_flight_posts = 32

/// One outbound HTTP request issued by the transport.
pub type HttpRequest {
  HttpRequest(
    method: Method,
    url: String,
    headers: List(#(String, String)),
    body: String,
    timeout_ms: Int,
  )
}

/// One incremental event from an HTTP response stream.
pub type StreamChunk {
  Status(Int)
  Headers(List(#(String, String)))
  BodyChunk(BitArray)
  Done
  Failed(String)
}

/// Pull-based HTTP response stream handle. Calling `close()` aborts and
/// releases the underlying connection immediately (used when a hostile server
/// exceeds `max_frame_bytes` or returns an unexpected status/content-type).
pub type HttpStream {
  HttpStream(next: fn() -> StreamChunk, close: fn() -> Nil)
}

/// Swappable HTTP client seam. Production uses hackney async streaming;
/// offline tests inject a scripted `HttpClient` with zero network I/O.
pub type HttpClient =
  fn(HttpRequest) -> Result(HttpStream, String)

/// Open a live Streamable HTTP transport backed by hackney.
pub fn open(
  url url: String,
  headers headers: List(#(String, String)),
  deadline_ms deadline_ms: Int,
  events events: Subject(mcp.TransportEvent),
) -> Result(mcp.Transport(msg), String) {
  open_with_client(
    url: url,
    headers: headers,
    deadline_ms: deadline_ms,
    events: events,
    max_frame_bytes: mcp.max_frame_bytes,
    client: hackney_client,
  )
}

/// Testable entry point: open a Streamable HTTP transport over an injected
/// `HttpClient` and configurable `max_frame_bytes` cap.
pub fn open_with_client(
  url url: String,
  headers headers: List(#(String, String)),
  deadline_ms deadline_ms: Int,
  events events: Subject(mcp.TransportEvent),
  max_frame_bytes max_frame_bytes: Int,
  client client: HttpClient,
) -> Result(mcp.Transport(msg), String) {
  let owner_pid = process.self()
  case
    start_session_actor(
      owner_pid,
      url,
      headers,
      deadline_ms,
      max_frame_bytes,
      events,
      client,
    )
  {
    Error(err) ->
      Error("failed to start HTTP MCP session actor: " <> string.inspect(err))
    Ok(started) -> {
      let session = started.data
      let send = fn(line: String) {
        case process.is_alive(started.pid) {
          False -> Error("HTTP MCP transport is closed")
          True -> {
            process.send(session, SendFrame(line))
            Ok(Nil)
          }
        }
      }
      let close = fn() {
        process.send(session, Close)
        Nil
      }
      Ok(mcp.Transport(
        send_line: send,
        arm: fn(ev, selector, wrap) { process.select_map(selector, ev, wrap) },
        close: close,
      ))
    }
  }
}

// ---------------------------------------------------------------------------
// Session coordinator actor
// ---------------------------------------------------------------------------

type SessionMsg {
  SendFrame(line: String)
  RecordSessionId(sid: String, reply: Subject(Nil))
  ClearSessionId
  PostDone
  Close
  OwnerDown
}

type SessionState {
  SessionState(
    self: Subject(SessionMsg),
    url: String,
    headers: List(#(String, String)),
    deadline_ms: Int,
    max_frame_bytes: Int,
    events: Subject(mcp.TransportEvent),
    client: HttpClient,
    session_id: Option(String),
    in_flight: Int,
  )
}

fn start_session_actor(
  owner_pid: Pid,
  url: String,
  headers: List(#(String, String)),
  deadline_ms: Int,
  max_frame_bytes: Int,
  events: Subject(mcp.TransportEvent),
  client: HttpClient,
) -> actor.StartResult(Subject(SessionMsg)) {
  actor.new_with_initialiser(5000, fn(self) {
    let monitor = process.monitor(owner_pid)
    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_specific_monitor(monitor, fn(_) { OwnerDown })
    let state =
      SessionState(
        self: self,
        url: url,
        headers: headers,
        deadline_ms: deadline_ms,
        max_frame_bytes: max_frame_bytes,
        events: events,
        client: client,
        session_id: None,
        in_flight: 0,
      )
    Ok(
      actor.initialised(state)
      |> actor.returning(self)
      |> actor.selecting(selector),
    )
  })
  |> actor.on_message(handle_session)
  |> actor.start
}

fn handle_session(
  state: SessionState,
  msg: SessionMsg,
) -> actor.Next(SessionState, SessionMsg) {
  case msg {
    OwnerDown -> actor.stop()

    RecordSessionId(sid, reply) -> {
      process.send(reply, Nil)
      actor.continue(SessionState(..state, session_id: Some(sid)))
    }

    ClearSessionId -> actor.continue(SessionState(..state, session_id: None))

    PostDone ->
      actor.continue(
        SessionState(..state, in_flight: int.max(0, state.in_flight - 1)),
      )

    SendFrame(line) ->
      case state.in_flight >= max_in_flight_posts {
        True -> {
          emit_request_error(
            state.events,
            extract_request_id(line),
            "too many concurrent HTTP MCP requests",
          )
          actor.continue(state)
        }
        False -> {
          let sid = state.session_id
          let _ =
            process.spawn_unlinked(fn() {
              let _ = rescue.rescue(fn() { execute_post(state, sid, line) })
              process.send(state.self, PostDone)
            })
          actor.continue(SessionState(..state, in_flight: state.in_flight + 1))
        }
      }

    Close -> {
      case state.session_id {
        None -> Nil
        Some(sid) -> {
          // Run best-effort DELETE outside the session actor so a slow or hung
          // server can never block or panic mcp_adapter's Stop handler.
          let _ = process.spawn_unlinked(fn() { send_delete(state, sid) })
          Nil
        }
      }
      actor.stop()
    }
  }
}

fn send_delete(state: SessionState, sid: String) -> Nil {
  let req =
    HttpRequest(
      method: Delete,
      url: state.url,
      headers: build_delete_headers(state.headers, sid),
      body: "",
      timeout_ms: delete_timeout_ms,
    )
  case state.client(req) {
    Error(_) -> Nil
    Ok(stream) -> {
      // Best-effort: read until headers/done or abort on first body/failure,
      // then close. Servers may legitimately reply 200, 204, or 405.
      let _ = drain_delete(stream, 4)
      stream.close()
    }
  }
}

fn drain_delete(stream: HttpStream, steps: Int) -> Nil {
  case steps <= 0 {
    True -> Nil
    False ->
      case stream.next() {
        Status(_) | Headers(_) -> drain_delete(stream, steps - 1)
        BodyChunk(_) | Done | Failed(_) -> Nil
      }
  }
}

// ---------------------------------------------------------------------------
// Per-request POST execution & bounded response decoding
// ---------------------------------------------------------------------------

fn execute_post(
  state: SessionState,
  sent_session_id: Option(String),
  line: String,
) -> Nil {
  let request_id = extract_request_id(line)
  let req =
    HttpRequest(
      method: Post,
      url: state.url,
      headers: build_post_headers(state.headers, sent_session_id),
      body: line,
      timeout_ms: state.deadline_ms,
    )
  case state.client(req) {
    Error(reason) -> emit_request_error(state.events, request_id, reason)
    Ok(stream) -> {
      let ctx =
        PostCtx(
          session: state.self,
          events: state.events,
          max_frame_bytes: state.max_frame_bytes,
          request_id: request_id,
          sent_session_id: sent_session_id,
        )
      drive_stream(stream, ctx, AwaitingStatus)
    }
  }
}

type PostCtx {
  PostCtx(
    session: Subject(SessionMsg),
    events: Subject(mcp.TransportEvent),
    max_frame_bytes: Int,
    request_id: Option(Int),
    sent_session_id: Option(String),
  )
}

type StreamPhase {
  AwaitingStatus
  AwaitingHeaders(status: Int)
  AcceptedNoBody(status: Int, seen_bytes: Int)
  JsonBody(buf: BitArray)
  SseBody(feeder: sse.Feeder, emitted: Bool)
  ErrorBody(status: Int, buf: BitArray)
}

fn drive_stream(stream: HttpStream, ctx: PostCtx, phase: StreamPhase) -> Nil {
  case stream.next() {
    Status(code) ->
      case phase {
        AwaitingStatus -> drive_stream(stream, ctx, AwaitingHeaders(code))
        _ -> {
          stream.close()
          emit_request_error(
            ctx.events,
            ctx.request_id,
            "unexpected duplicate HTTP status frame",
          )
        }
      }

    Headers(resp_headers) ->
      case phase {
        AwaitingHeaders(status) -> on_headers(stream, ctx, status, resp_headers)
        _ -> {
          stream.close()
          emit_request_error(
            ctx.events,
            ctx.request_id,
            "unexpected out-of-order HTTP headers frame",
          )
        }
      }

    BodyChunk(bits) ->
      case phase {
        AwaitingStatus -> {
          stream.close()
          emit_request_error(
            ctx.events,
            ctx.request_id,
            "HTTP response body arrived before status",
          )
        }
        AwaitingHeaders(status) ->
          // Treat missing headers as empty header list.
          case classify_response(ctx, status, []) {
            StopWithClose -> stream.close()
            ContinueWith(next_phase) ->
              on_body_chunk(stream, ctx, next_phase, bits)
          }
        _ -> on_body_chunk(stream, ctx, phase, bits)
      }

    Done -> {
      stream.close()
      on_done(ctx, phase)
    }

    Failed(reason) -> {
      stream.close()
      emit_request_error(ctx.events, ctx.request_id, reason)
    }
  }
}

type HeaderDecision {
  StopWithClose
  ContinueWith(StreamPhase)
}

fn on_headers(
  stream: HttpStream,
  ctx: PostCtx,
  status: Int,
  resp_headers: List(#(String, String)),
) -> Nil {
  case classify_response(ctx, status, resp_headers) {
    StopWithClose -> stream.close()
    ContinueWith(next_phase) -> drive_stream(stream, ctx, next_phase)
  }
}

fn classify_response(
  ctx: PostCtx,
  status: Int,
  resp_headers: List(#(String, String)),
) -> HeaderDecision {
  // Capture Mcp-Session-Id synchronously on any 2xx response BEFORE any
  // response frame can be emitted to the adapter.
  case status >= 200 && status < 300 {
    True ->
      case find_header(resp_headers, "mcp-session-id") {
        Some(sid) -> {
          let trimmed = string.trim(sid)
          case trimmed {
            "" -> Nil
            _ -> {
              let _ =
                rescue.rescue(fn() {
                  actor.call(ctx.session, 5000, fn(reply) {
                    RecordSessionId(trimmed, reply)
                  })
                })
              Nil
            }
          }
        }
        None -> Nil
      }
    False -> Nil
  }

  case status {
    202 | 204 -> ContinueWith(AcceptedNoBody(status, 0))
    404 ->
      case ctx.sent_session_id {
        Some(_) -> {
          process.send(ctx.session, ClearSessionId)
          process.send(ctx.events, mcp.Closed("HTTP 404: MCP session expired"))
          StopWithClose
        }
        None -> ContinueWith(ErrorBody(404, <<>>))
      }
    code if code >= 200 && code < 300 ->
      case find_header(resp_headers, "content-type") {
        Some(ct) ->
          case media_type(ct) {
            "application/json" -> ContinueWith(JsonBody(<<>>))
            "text/event-stream" ->
              ContinueWith(SseBody(sse.new(ctx.max_frame_bytes), False))
            other -> {
              emit_request_error(
                ctx.events,
                ctx.request_id,
                "unexpected Content-Type: " <> other,
              )
              StopWithClose
            }
          }
        None -> {
          emit_request_error(
            ctx.events,
            ctx.request_id,
            "missing Content-Type header on HTTP " <> int.to_string(code),
          )
          StopWithClose
        }
      }
    code -> ContinueWith(ErrorBody(code, <<>>))
  }
}

fn on_body_chunk(
  stream: HttpStream,
  ctx: PostCtx,
  phase: StreamPhase,
  bits: BitArray,
) -> Nil {
  case phase {
    AcceptedNoBody(status, seen) -> {
      let next_seen = seen + bit_array.byte_size(bits)
      case next_seen > max_no_body_bytes {
        True -> {
          stream.close()
          on_done(ctx, AcceptedNoBody(status, next_seen))
        }
        False -> drive_stream(stream, ctx, AcceptedNoBody(status, next_seen))
      }
    }

    JsonBody(buf) ->
      case
        bit_array.byte_size(buf) + bit_array.byte_size(bits)
        > ctx.max_frame_bytes
      {
        True -> {
          stream.close()
          emit_request_error(
            ctx.events,
            ctx.request_id,
            "HTTP response exceeded max_frame_bytes",
          )
        }
        False ->
          drive_stream(stream, ctx, JsonBody(bit_array.append(buf, bits)))
      }

    SseBody(feeder, emitted) ->
      case sse.feed(feeder, bits) {
        Error(sse.InvalidUtf8) -> {
          stream.close()
          emit_request_error(
            ctx.events,
            ctx.request_id,
            "SSE stream contained non-UTF-8 bytes",
          )
        }
        Error(sse.EventTooLarge) -> {
          stream.close()
          emit_request_error(
            ctx.events,
            ctx.request_id,
            "SSE event exceeded max_frame_bytes",
          )
        }
        Ok(#(payloads, next_feeder)) -> {
          let next_emitted =
            list.fold(payloads, emitted, fn(did_emit, payload) {
              case compact_json_frame(payload) {
                "" -> did_emit
                line -> {
                  emit_frame(ctx.events, line)
                  True
                }
              }
            })
          drive_stream(stream, ctx, SseBody(next_feeder, next_emitted))
        }
      }

    ErrorBody(status, buf) -> {
      let next_buf = append_bounded_bytes(buf, bits, max_error_body_bytes)
      case bit_array.byte_size(next_buf) >= max_error_body_bytes {
        True -> {
          stream.close()
          emit_http_status_error(ctx, status, next_buf)
        }
        False -> drive_stream(stream, ctx, ErrorBody(status, next_buf))
      }
    }

    AwaitingStatus | AwaitingHeaders(_) -> stream.close()
  }
}

fn on_done(ctx: PostCtx, phase: StreamPhase) -> Nil {
  case phase {
    AwaitingStatus ->
      emit_request_error(
        ctx.events,
        ctx.request_id,
        "HTTP connection closed before status",
      )

    AwaitingHeaders(status) ->
      case status {
        202 | 204 -> on_done(ctx, AcceptedNoBody(status, 0))
        404 ->
          case ctx.sent_session_id {
            Some(_) -> {
              process.send(ctx.session, ClearSessionId)
              process.send(
                ctx.events,
                mcp.Closed("HTTP 404: MCP session expired"),
              )
            }
            None -> emit_http_status_error(ctx, 404, <<>>)
          }
        code -> emit_http_status_error(ctx, code, <<>>)
      }

    AcceptedNoBody(status, _) ->
      case ctx.request_id {
        None -> Nil
        Some(_) ->
          emit_request_error(
            ctx.events,
            ctx.request_id,
            "unexpected HTTP "
              <> int.to_string(status)
              <> " for JSON-RPC request",
          )
      }

    JsonBody(buf) ->
      case bit_array.to_string(buf) {
        Error(Nil) ->
          emit_request_error(
            ctx.events,
            ctx.request_id,
            "HTTP response contained non-UTF-8 bytes",
          )
        Ok(text) ->
          case compact_json_frame(text) {
            "" ->
              case ctx.request_id {
                None -> Nil
                Some(_) ->
                  emit_request_error(
                    ctx.events,
                    ctx.request_id,
                    "HTTP 200 response body was empty",
                  )
              }
            line -> emit_frame(ctx.events, line)
          }
      }

    SseBody(feeder, emitted) ->
      case sse.finish(feeder) {
        Error(sse.InvalidUtf8) ->
          emit_request_error(
            ctx.events,
            ctx.request_id,
            "SSE stream contained non-UTF-8 bytes",
          )
        Error(sse.EventTooLarge) ->
          emit_request_error(
            ctx.events,
            ctx.request_id,
            "SSE event exceeded max_frame_bytes",
          )
        Ok(Nil) ->
          case emitted, ctx.request_id {
            False, Some(_) ->
              emit_request_error(
                ctx.events,
                ctx.request_id,
                "SSE stream ended without a JSON-RPC reply",
              )
            _, _ -> Nil
          }
      }

    ErrorBody(status, buf) -> emit_http_status_error(ctx, status, buf)
  }
}

fn emit_frame(events: Subject(mcp.TransportEvent), line: String) -> Nil {
  process.send(events, mcp.Chunk(bit_array.from_string(line <> "\n")))
}

fn emit_request_error(
  events: Subject(mcp.TransportEvent),
  request_id: Option(Int),
  reason: String,
) -> Nil {
  case request_id {
    None -> Nil
    Some(id) -> emit_frame(events, synthetic_rpc_error(id, reason))
  }
}

fn emit_http_status_error(ctx: PostCtx, status: Int, body: BitArray) -> Nil {
  let snippet = error_snippet(body)
  let reason = case snippet {
    "" -> "HTTP " <> int.to_string(status)
    text -> "HTTP " <> int.to_string(status) <> ": " <> text
  }
  emit_request_error(ctx.events, ctx.request_id, reason)
}

// ---------------------------------------------------------------------------
// Pure wire helpers (exported for unit tests)
// ---------------------------------------------------------------------------

/// Build headers for an MCP Streamable HTTP `POST` request.
/// Reserved/transport-managed headers in `custom_headers` are stripped as
/// defense-in-depth so protocol framing cannot be overridden.
pub fn build_post_headers(
  custom_headers: List(#(String, String)),
  session_id: Option(String),
) -> List(#(String, String)) {
  let base = [
    #("content-type", "application/json"),
    #("accept", "application/json, text/event-stream"),
    #("mcp-protocol-version", mcp.protocol_version),
  ]
  let with_session = case session_id {
    Some(sid) -> list.append(base, [#("mcp-session-id", sid)])
    None -> base
  }
  let safe_custom =
    list.filter(custom_headers, fn(pair) { !is_reserved_header(pair.0) })
  list.append(with_session, safe_custom)
}

/// Build headers for an MCP Streamable HTTP `DELETE` session teardown request.
pub fn build_delete_headers(
  custom_headers: List(#(String, String)),
  session_id: String,
) -> List(#(String, String)) {
  let base = [
    #("mcp-protocol-version", mcp.protocol_version),
    #("mcp-session-id", session_id),
  ]
  let safe_custom =
    list.filter(custom_headers, fn(pair) { !is_reserved_header(pair.0) })
  list.append(base, safe_custom)
}

fn is_reserved_header(name: String) -> Bool {
  case string.lowercase(string.trim(name)) {
    "content-type"
    | "accept"
    | "content-length"
    | "host"
    | "mcp-session-id"
    | "mcp-protocol-version" -> True
    _ -> False
  }
}

/// Extract the integer JSON-RPC `id` from an outbound frame, if it is a
/// request (`None` for notifications such as `notifications/initialized`).
pub fn extract_request_id(frame: String) -> Option(Int) {
  let decoder = {
    use id <- decode.optional_field("id", None, decode.optional(decode.int))
    decode.success(id)
  }
  case json.parse(frame, decoder) {
    Ok(Some(id)) -> Some(id)
    _ -> None
  }
}

/// Compact a JSON document into a single newline-free line suitable for
/// `mcp.feed`. In RFC 8259, raw `\r` and `\n` are illegal inside JSON string
/// literals and may only appear as insignificant whitespace between tokens.
pub fn compact_json_frame(text: String) -> String {
  text
  |> string.replace("\r", " ")
  |> string.replace("\n", " ")
  |> string.trim
}

fn synthetic_rpc_error(id: Int, message: String) -> String {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("id", json.int(id)),
    #(
      "error",
      json.object([
        #("code", json.int(-32_000)),
        #("message", json.string(message)),
      ]),
    ),
  ])
  |> json.to_string
}

fn find_header(
  headers: List(#(String, String)),
  target_lower: String,
) -> Option(String) {
  list.find_map(headers, fn(pair) {
    case string.lowercase(pair.0) == target_lower {
      True -> Ok(pair.1)
      False -> Error(Nil)
    }
  })
  |> option.from_result
}

fn media_type(content_type: String) -> String {
  content_type
  |> string.split(";")
  |> list.first
  |> result.unwrap("")
  |> string.trim
  |> string.lowercase
}

fn append_bounded_bytes(
  acc: BitArray,
  chunk: BitArray,
  max_bytes: Int,
) -> BitArray {
  let have = bit_array.byte_size(acc)
  case have >= max_bytes {
    True -> acc
    False -> {
      let room = max_bytes - have
      case bit_array.byte_size(chunk) <= room {
        True -> bit_array.append(acc, chunk)
        False ->
          case bit_array.slice(chunk, 0, room) {
            Ok(prefix) -> bit_array.append(acc, prefix)
            Error(Nil) -> acc
          }
      }
    }
  }
}

fn error_snippet(body: BitArray) -> String {
  case sse.decode_utf8_prefix(body) {
    Ok(#(text, _)) ->
      text
      |> string.replace("\r", " ")
      |> string.replace("\n", " ")
      |> string.trim
      |> string.slice(0, 200)
    Error(Nil) -> ""
  }
}

// ---------------------------------------------------------------------------
// Production hackney async-streaming client
// ---------------------------------------------------------------------------

@external(erlang, "nexus_boot_ffi", "ensure_hackney_started")
fn ensure_hackney_started() -> Result(Nil, String)

@external(erlang, "nexus_boot_ffi", "hackney_stream_start")
fn hackney_stream_start(
  method: Method,
  url: String,
  headers: List(#(String, String)),
  body: BytesTree,
  recv_timeout: Int,
) -> Result(hackney.HackneyResponse, hackney.Error)

fn hackney_client(req: HttpRequest) -> Result(HttpStream, String) {
  use Nil <- result.try(
    ensure_hackney_started()
    |> result.map_error(fn(r) { "failed to start hackney: " <> r }),
  )
  let recv_timeout = int.max(req.timeout_ms, 1000)
  case
    hackney_stream_start(
      req.method,
      req.url,
      req.headers,
      bytes_tree.from_string(req.body),
      recv_timeout,
    )
  {
    Error(err) -> Error("HTTP request failed: " <> hackney_error(err))
    Ok(hackney.AsyncResponse(client_ref)) -> {
      let selector =
        process.new_selector()
        |> hackney.selecting_http_message(fn(ref, msg) { #(ref, msg) })
      let next = fn() { receive_for_ref(selector, client_ref, recv_timeout) }
      let close = fn() { hackney.close(client_ref) }
      Ok(HttpStream(next: next, close: close))
    }
    Ok(_) -> Error("HTTP request returned unexpected response shape")
  }
}

fn receive_for_ref(
  selector: process.Selector(#(hackney.ClientRef, hackney.HackneyMessage)),
  expected_ref: hackney.ClientRef,
  timeout_ms: Int,
) -> StreamChunk {
  case process.selector_receive(selector, timeout_ms) {
    Error(Nil) ->
      Failed(
        "HTTP response timed out after " <> int.to_string(timeout_ms) <> " ms",
      )
    Ok(#(ref, msg)) if ref == expected_ref ->
      case msg {
        hackney.Status(code) -> Status(code)
        hackney.Headers(headers) -> Headers(headers)
        hackney.Binary(bits) -> BodyChunk(bits)
        hackney.DoneStreaming -> Done
        hackney.Redirect(..) | hackney.SeeOther(..) ->
          Failed("unexpected HTTP redirect from MCP server")
        hackney.NotDecoded(reason) ->
          Failed("HTTP stream error: " <> string.inspect(reason))
      }
    Ok(_) -> receive_for_ref(selector, expected_ref, timeout_ms)
  }
}

fn hackney_error(err: hackney.Error) -> String {
  case err {
    hackney.ConnectionClosed(_) -> "connection closed"
    hackney.InvalidUtf8Response -> "invalid UTF-8 response"
    hackney.Other(reason) -> string.inspect(reason)
  }
}
