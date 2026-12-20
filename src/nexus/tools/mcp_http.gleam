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
import nexus/support/timing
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

/// Dynamic OAuth bearer token provider (`force_refresh -> Result(token, reason)`).
pub type AuthProvider =
  mcp.AuthProvider

/// Open a live Streamable HTTP transport backed by hackney.
pub fn open(
  url url: String,
  headers headers: List(#(String, String)),
  auth_provider auth_provider: Option(AuthProvider),
  deadline_ms deadline_ms: Int,
  events events: Subject(mcp.TransportEvent),
) -> Result(mcp.Transport(msg), String) {
  open_with_client(
    url: url,
    headers: headers,
    auth_provider: auth_provider,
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
  auth_provider auth_provider: Option(AuthProvider),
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
      auth_provider,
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
  RecordProtocolVersion(version: String, reply: Subject(Nil))
  ClearSessionId
  InitNotifDone(result: Result(Nil, String))
  PostDone
  Close
  OwnerDown
}

type SessionState {
  SessionState(
    self: Subject(SessionMsg),
    url: String,
    headers: List(#(String, String)),
    auth_provider: Option(AuthProvider),
    deadline_ms: Int,
    max_frame_bytes: Int,
    events: Subject(mcp.TransportEvent),
    client: HttpClient,
    session_id: Option(String),
    protocol_version: String,
    init_notif_in_flight: Bool,
    pending_after_init: List(String),
    in_flight: Int,
  )
}

fn start_session_actor(
  owner_pid: Pid,
  url: String,
  headers: List(#(String, String)),
  auth_provider: Option(AuthProvider),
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
        auth_provider: auth_provider,
        deadline_ms: deadline_ms,
        max_frame_bytes: max_frame_bytes,
        events: events,
        client: client,
        session_id: None,
        protocol_version: mcp.protocol_version,
        init_notif_in_flight: False,
        pending_after_init: [],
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

    RecordProtocolVersion(version, reply) -> {
      process.send(reply, Nil)
      actor.continue(SessionState(..state, protocol_version: version))
    }

    ClearSessionId -> actor.continue(SessionState(..state, session_id: None))

    InitNotifDone(outcome) ->
      case outcome {
        Ok(Nil) -> {
          let queued = list.reverse(state.pending_after_init)
          let base =
            SessionState(
              ..state,
              init_notif_in_flight: False,
              pending_after_init: [],
            )
          let next = list.fold(queued, base, dispatch_post_frame)
          actor.continue(next)
        }
        Error(reason) -> {
          process.send(
            state.events,
            mcp.Closed("notifications/initialized failed: " <> reason),
          )
          actor.continue(
            SessionState(
              ..state,
              init_notif_in_flight: False,
              pending_after_init: [],
            ),
          )
        }
      }

    PostDone ->
      actor.continue(
        SessionState(..state, in_flight: int.max(0, state.in_flight - 1)),
      )

    SendFrame(line) ->
      case state.init_notif_in_flight {
        True ->
          actor.continue(
            SessionState(..state, pending_after_init: [
              line,
              ..state.pending_after_init
            ]),
          )
        False -> actor.continue(dispatch_post_frame(state, line))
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

fn dispatch_post_frame(state: SessionState, line: String) -> SessionState {
  let is_init_notif = is_initialized_notification(line)
  case state.in_flight >= max_in_flight_posts {
    True -> {
      case is_init_notif {
        True ->
          process.send(
            state.self,
            InitNotifDone(Error("too many concurrent HTTP MCP requests")),
          )
        False ->
          emit_request_error(
            state.events,
            extract_request_id(line),
            "too many concurrent HTTP MCP requests",
          )
      }
      state
    }
    False -> {
      let sid = state.session_id
      let version = state.protocol_version
      let _ =
        process.spawn_unlinked(fn() {
          case
            rescue.rescue(fn() {
              execute_post(state, sid, version, line, is_init_notif)
            })
          {
            Ok(outcome) ->
              case is_init_notif {
                True -> process.send(state.self, InitNotifDone(outcome))
                False -> Nil
              }
            Error(_) ->
              case is_init_notif {
                True ->
                  process.send(
                    state.self,
                    InitNotifDone(Error("HTTP worker crashed")),
                  )
                False -> Nil
              }
          }
          process.send(state.self, PostDone)
        })
      SessionState(
        ..state,
        init_notif_in_flight: state.init_notif_in_flight || is_init_notif,
        in_flight: state.in_flight + 1,
      )
    }
  }
}

fn send_delete(state: SessionState, sid: String) -> Nil {
  case resolve_bearer(state.auth_provider, None) {
    Error(_) -> Nil
    Ok(bearer) -> {
      let req =
        HttpRequest(
          method: Delete,
          url: state.url,
          headers: build_delete_headers_with_auth(
            state.headers,
            sid,
            state.protocol_version,
            bearer,
          ),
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

fn resolve_bearer(
  provider: Option(AuthProvider),
  rejected_token: Option(String),
) -> Result(Option(String), String) {
  case provider {
    None -> Ok(None)
    Some(mcp.AuthProvider(get_token:, ..)) ->
      case rescue.rescue(fn() { get_token(rejected_token) }) {
        Error(crash) -> Error("OAuth token provider crashed: " <> crash)
        Ok(Error(reason)) -> Error(reason)
        Ok(Ok(token)) ->
          case is_valid_bearer_token(token) {
            True -> Ok(Some(token))
            False -> Error("OAuth provider returned an invalid bearer token")
          }
      }
  }
}

fn report_unauthorized(
  provider: Option(AuthProvider),
  rejected_bearer: Option(String),
) -> Nil {
  case provider, rejected_bearer {
    Some(mcp.AuthProvider(on_unauthorized:, ..)), Some(tok) -> {
      let _ = rescue.rescue(fn() { on_unauthorized(tok) })
      Nil
    }
    _, _ -> Nil
  }
}

fn is_valid_bearer_token(token: String) -> Bool {
  case token {
    "" -> False
    _ ->
      token
      |> string.to_utf_codepoints
      |> list.all(fn(cp) {
        let n = string.utf_codepoint_to_int(cp)
        n >= 0x21 && n <= 0x7E
      })
  }
}

fn execute_post(
  state: SessionState,
  sent_session_id: Option(String),
  protocol_version: String,
  line: String,
  is_init_notif: Bool,
) -> Result(Nil, String) {
  let request_id = extract_request_id(line)
  let is_initialize = is_initialize_request(line)
  case resolve_bearer(state.auth_provider, None) {
    Error(reason) -> {
      emit_request_error(state.events, request_id, reason)
      Error(reason)
    }
    Ok(bearer) -> {
      let can_retry_401 = option.is_some(state.auth_provider)
      case
        run_post_attempt(
          state,
          sent_session_id,
          protocol_version,
          line,
          request_id,
          is_initialize,
          is_init_notif,
          bearer,
          can_retry_401,
        )
      {
        PostFinished(outcome) -> outcome
        PostTerminal401(outcome) -> {
          report_unauthorized(state.auth_provider, bearer)
          outcome
        }
        PostRetry401 ->
          case resolve_bearer(state.auth_provider, bearer) {
            Error(reason) -> {
              emit_request_error(state.events, request_id, reason)
              Error(reason)
            }
            Ok(fresh_bearer) ->
              case
                run_post_attempt(
                  state,
                  sent_session_id,
                  protocol_version,
                  line,
                  request_id,
                  is_initialize,
                  is_init_notif,
                  fresh_bearer,
                  False,
                )
              {
                PostFinished(outcome) -> outcome
                PostTerminal401(outcome) -> {
                  report_unauthorized(state.auth_provider, fresh_bearer)
                  outcome
                }
                PostRetry401 -> {
                  report_unauthorized(state.auth_provider, fresh_bearer)
                  let reason = "HTTP 401"
                  emit_request_error(state.events, request_id, reason)
                  Error(reason)
                }
              }
          }
      }
    }
  }
}

fn run_post_attempt(
  state: SessionState,
  sent_session_id: Option(String),
  protocol_version: String,
  line: String,
  request_id: Option(Int),
  is_initialize: Bool,
  is_init_notif: Bool,
  bearer: Option(String),
  can_retry_401: Bool,
) -> PostOutcome {
  let req =
    HttpRequest(
      method: Post,
      url: state.url,
      headers: build_post_headers_with_auth(
        state.headers,
        sent_session_id,
        protocol_version,
        bearer,
      ),
      body: line,
      timeout_ms: state.deadline_ms,
    )
  case state.client(req) {
    Error(reason) -> {
      emit_request_error(state.events, request_id, reason)
      PostFinished(Error(reason))
    }
    Ok(stream) -> {
      let ctx =
        PostCtx(
          session: state.self,
          events: state.events,
          max_frame_bytes: state.max_frame_bytes,
          request_id: request_id,
          sent_session_id: sent_session_id,
          is_initialize: is_initialize,
          is_init_notif: is_init_notif,
          can_retry_401: can_retry_401,
        )
      drive_stream(stream, ctx, AwaitingStatus)
    }
  }
}

type PostOutcome {
  PostFinished(Result(Nil, String))
  PostTerminal401(Result(Nil, String))
  PostRetry401
}

type PostCtx {
  PostCtx(
    session: Subject(SessionMsg),
    events: Subject(mcp.TransportEvent),
    max_frame_bytes: Int,
    request_id: Option(Int),
    sent_session_id: Option(String),
    is_initialize: Bool,
    is_init_notif: Bool,
    can_retry_401: Bool,
  )
}

type StreamPhase {
  AwaitingStatus
  AwaitingHeaders(status: Int)
  AcceptedNoBody(status: Int, seen_bytes: Int)
  JsonBody(buf: BitArray)
  SseBody(feeder: sse.Feeder, replied: Bool)
  ErrorBody(status: Int, buf: BitArray)
}

fn drive_stream(
  stream: HttpStream,
  ctx: PostCtx,
  phase: StreamPhase,
) -> PostOutcome {
  case stream.next() {
    Status(code) ->
      case phase {
        AwaitingStatus -> drive_stream(stream, ctx, AwaitingHeaders(code))
        _ -> {
          stream.close()
          let reason = "unexpected duplicate HTTP status frame"
          emit_request_error(ctx.events, ctx.request_id, reason)
          PostFinished(Error(reason))
        }
      }

    Headers(resp_headers) ->
      case phase {
        AwaitingHeaders(status) -> on_headers(stream, ctx, status, resp_headers)
        _ -> {
          stream.close()
          let reason = "unexpected out-of-order HTTP headers frame"
          emit_request_error(ctx.events, ctx.request_id, reason)
          PostFinished(Error(reason))
        }
      }

    BodyChunk(bits) ->
      case phase {
        AwaitingStatus -> {
          stream.close()
          let reason = "HTTP response body arrived before status"
          emit_request_error(ctx.events, ctx.request_id, reason)
          PostFinished(Error(reason))
        }
        AwaitingHeaders(status) ->
          // Treat missing headers as empty header list.
          case classify_response(ctx, status, []) {
            StopWithClose(outcome) -> {
              stream.close()
              outcome
            }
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
      PostFinished(Error(reason))
    }
  }
}

type HeaderDecision {
  StopWithClose(PostOutcome)
  ContinueWith(StreamPhase)
}

fn on_headers(
  stream: HttpStream,
  ctx: PostCtx,
  status: Int,
  resp_headers: List(#(String, String)),
) -> PostOutcome {
  case classify_response(ctx, status, resp_headers) {
    StopWithClose(outcome) -> {
      stream.close()
      outcome
    }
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
    401 if ctx.can_retry_401 -> StopWithClose(PostRetry401)
    404 ->
      case ctx.sent_session_id {
        Some(_) -> {
          process.send(ctx.session, ClearSessionId)
          let reason = "HTTP 404: MCP session expired"
          case ctx.is_init_notif {
            True -> Nil
            False -> process.send(ctx.events, mcp.Closed(reason))
          }
          StopWithClose(PostFinished(Error(reason)))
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
              let reason = "unexpected Content-Type: " <> other
              emit_request_error(ctx.events, ctx.request_id, reason)
              StopWithClose(PostFinished(Error(reason)))
            }
          }
        None -> {
          let reason =
            "missing Content-Type header on HTTP " <> int.to_string(code)
          emit_request_error(ctx.events, ctx.request_id, reason)
          StopWithClose(PostFinished(Error(reason)))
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
) -> PostOutcome {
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
          let reason = "HTTP response exceeded max_frame_bytes"
          emit_request_error(ctx.events, ctx.request_id, reason)
          PostFinished(Error(reason))
        }
        False ->
          drive_stream(stream, ctx, JsonBody(bit_array.append(buf, bits)))
      }

    SseBody(feeder, replied) ->
      case sse.feed(feeder, bits) {
        Error(sse.InvalidUtf8) -> {
          stream.close()
          let reason = "SSE stream contained non-UTF-8 bytes"
          emit_request_error(ctx.events, ctx.request_id, reason)
          PostFinished(Error(reason))
        }
        Error(sse.EventTooLarge) -> {
          stream.close()
          let reason = "SSE event exceeded max_frame_bytes"
          emit_request_error(ctx.events, ctx.request_id, reason)
          PostFinished(Error(reason))
        }
        Ok(#(payloads, next_feeder)) -> {
          let next_replied =
            list.fold(payloads, replied, fn(did_reply, payload) {
              case compact_json_frame(payload) {
                "" -> did_reply
                line -> {
                  record_negotiated_version(ctx, line)
                  emit_frame(ctx.events, line)
                  did_reply || is_response_for_id(line, ctx.request_id)
                }
              }
            })
          // Once the matching JSON-RPC reply for this POST has been forwarded,
          // close the SSE stream immediately to release the POST slot even if
          // the server keeps sending keepalives.
          case next_replied {
            True -> {
              stream.close()
              PostFinished(Ok(Nil))
            }
            False ->
              drive_stream(stream, ctx, SseBody(next_feeder, next_replied))
          }
        }
      }

    ErrorBody(status, buf) -> {
      let next_buf = append_bounded_bytes(buf, bits, max_error_body_bytes)
      case bit_array.byte_size(next_buf) >= max_error_body_bytes {
        True -> {
          stream.close()
          finish_status_error(ctx, status, next_buf)
        }
        False -> drive_stream(stream, ctx, ErrorBody(status, next_buf))
      }
    }

    AwaitingStatus | AwaitingHeaders(_) -> {
      stream.close()
      PostFinished(Ok(Nil))
    }
  }
}

fn on_done(ctx: PostCtx, phase: StreamPhase) -> PostOutcome {
  case phase {
    AwaitingStatus -> {
      let reason = "HTTP connection closed before status"
      emit_request_error(ctx.events, ctx.request_id, reason)
      PostFinished(Error(reason))
    }

    AwaitingHeaders(status) ->
      case status {
        202 | 204 -> on_done(ctx, AcceptedNoBody(status, 0))
        401 if ctx.can_retry_401 -> PostRetry401
        404 ->
          case ctx.sent_session_id {
            Some(_) -> {
              process.send(ctx.session, ClearSessionId)
              let reason = "HTTP 404: MCP session expired"
              case ctx.is_init_notif {
                True -> Nil
                False -> process.send(ctx.events, mcp.Closed(reason))
              }
              PostFinished(Error(reason))
            }
            None -> PostFinished(emit_http_status_error(ctx, 404, <<>>))
          }
        code -> finish_status_error(ctx, code, <<>>)
      }

    AcceptedNoBody(status, _) ->
      case ctx.request_id {
        None -> PostFinished(Ok(Nil))
        Some(_) -> {
          let reason =
            "unexpected HTTP "
            <> int.to_string(status)
            <> " for JSON-RPC request"
          emit_request_error(ctx.events, ctx.request_id, reason)
          PostFinished(Error(reason))
        }
      }

    JsonBody(buf) ->
      case bit_array.to_string(buf) {
        Error(Nil) -> {
          let reason = "HTTP response contained non-UTF-8 bytes"
          emit_request_error(ctx.events, ctx.request_id, reason)
          PostFinished(Error(reason))
        }
        Ok(text) ->
          case compact_json_frame(text) {
            "" ->
              case ctx.request_id {
                None -> PostFinished(Ok(Nil))
                Some(_) -> {
                  let reason = "HTTP 200 response body was empty"
                  emit_request_error(ctx.events, ctx.request_id, reason)
                  PostFinished(Error(reason))
                }
              }
            line -> {
              record_negotiated_version(ctx, line)
              emit_frame(ctx.events, line)
              PostFinished(Ok(Nil))
            }
          }
      }

    SseBody(feeder, replied) ->
      case sse.finish(feeder) {
        Error(sse.InvalidUtf8) -> {
          let reason = "SSE stream contained non-UTF-8 bytes"
          emit_request_error(ctx.events, ctx.request_id, reason)
          PostFinished(Error(reason))
        }
        Error(sse.EventTooLarge) -> {
          let reason = "SSE event exceeded max_frame_bytes"
          emit_request_error(ctx.events, ctx.request_id, reason)
          PostFinished(Error(reason))
        }
        Ok(Nil) ->
          case replied, ctx.request_id {
            False, Some(_) -> {
              let reason = "SSE stream ended without a JSON-RPC reply"
              emit_request_error(ctx.events, ctx.request_id, reason)
              PostFinished(Error(reason))
            }
            _, _ -> PostFinished(Ok(Nil))
          }
      }

    ErrorBody(status, buf) -> finish_status_error(ctx, status, buf)
  }
}

fn finish_status_error(
  ctx: PostCtx,
  status: Int,
  buf: BitArray,
) -> PostOutcome {
  let outcome = emit_http_status_error(ctx, status, buf)
  case status {
    401 -> PostTerminal401(outcome)
    _ -> PostFinished(outcome)
  }
}

fn record_negotiated_version(ctx: PostCtx, line: String) -> Nil {
  case ctx.is_initialize {
    False -> Nil
    True ->
      case extract_negotiated_protocol_version(line) {
        None -> Nil
        Some(version) -> {
          let _ =
            rescue.rescue(fn() {
              actor.call(ctx.session, 5000, fn(reply) {
                RecordProtocolVersion(version, reply)
              })
            })
          Nil
        }
      }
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

fn emit_http_status_error(
  ctx: PostCtx,
  status: Int,
  body: BitArray,
) -> Result(Nil, String) {
  let snippet = error_snippet(body)
  let reason = case snippet {
    "" -> "HTTP " <> int.to_string(status)
    text -> "HTTP " <> int.to_string(status) <> ": " <> text
  }
  emit_request_error(ctx.events, ctx.request_id, reason)
  Error(reason)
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
  protocol_version: String,
) -> List(#(String, String)) {
  build_post_headers_with_auth(
    custom_headers,
    session_id,
    protocol_version,
    None,
  )
}

/// Build headers for an MCP Streamable HTTP `POST` request with an optional
/// dynamic OAuth bearer token. When `bearer` is `Some`, any static
/// `Authorization` header in `custom_headers` is stripped and replaced with
/// `authorization: Bearer <token>`.
pub fn build_post_headers_with_auth(
  custom_headers: List(#(String, String)),
  session_id: Option(String),
  protocol_version: String,
  bearer: Option(String),
) -> List(#(String, String)) {
  let base = [
    #("content-type", "application/json"),
    #("accept", "application/json, text/event-stream"),
    #("mcp-protocol-version", protocol_version),
  ]
  let with_session = case session_id {
    Some(sid) -> list.append(base, [#("mcp-session-id", sid)])
    None -> base
  }
  let safe_custom =
    filter_custom_headers(custom_headers, option.is_some(bearer))
  let with_custom = list.append(with_session, safe_custom)
  case bearer {
    Some(token) ->
      list.append(with_custom, [#("authorization", "Bearer " <> token)])
    None -> with_custom
  }
}

/// Build headers for an MCP Streamable HTTP `DELETE` session teardown request.
pub fn build_delete_headers(
  custom_headers: List(#(String, String)),
  session_id: String,
  protocol_version: String,
) -> List(#(String, String)) {
  build_delete_headers_with_auth(
    custom_headers,
    session_id,
    protocol_version,
    None,
  )
}

/// Build headers for an MCP Streamable HTTP `DELETE` session teardown request
/// with an optional dynamic OAuth bearer token.
pub fn build_delete_headers_with_auth(
  custom_headers: List(#(String, String)),
  session_id: String,
  protocol_version: String,
  bearer: Option(String),
) -> List(#(String, String)) {
  let base = [
    #("mcp-protocol-version", protocol_version),
    #("mcp-session-id", session_id),
  ]
  let safe_custom =
    filter_custom_headers(custom_headers, option.is_some(bearer))
  let with_custom = list.append(base, safe_custom)
  case bearer {
    Some(token) ->
      list.append(with_custom, [#("authorization", "Bearer " <> token)])
    None -> with_custom
  }
}

fn filter_custom_headers(
  custom_headers: List(#(String, String)),
  strip_authorization: Bool,
) -> List(#(String, String)) {
  list.filter(custom_headers, fn(pair) {
    !is_reserved_header(pair.0)
    && {
      !strip_authorization
      || string.lowercase(string.trim(pair.0)) != "authorization"
    }
  })
}

/// True when `name` is a transport-managed header that custom HTTP MCP headers
/// must not override (case-insensitive).
pub fn is_reserved_header(name: String) -> Bool {
  case string.lowercase(string.trim(name)) {
    "content-type"
    | "accept"
    | "content-length"
    | "host"
    | "mcp-session-id"
    | "mcp-protocol-version"
    | "transfer-encoding"
    | "connection" -> True
    _ -> False
  }
}

/// Extract the integer JSON-RPC `id` from an outbound client REQUEST frame
/// (requires a string `"method"` field so notifications and replies to
/// server-initiated requests like `ping` return `None`).
pub fn extract_request_id(frame: String) -> Option(Int) {
  let decoder = {
    use _method <- decode.field("method", decode.string)
    use id <- decode.optional_field("id", None, decode.optional(decode.int))
    decode.success(id)
  }
  case json.parse(frame, decoder) {
    Ok(Some(id)) -> Some(id)
    _ -> None
  }
}

fn is_initialize_request(frame: String) -> Bool {
  let decoder = {
    use method <- decode.field("method", decode.string)
    decode.success(method == "initialize")
  }
  case json.parse(frame, decoder) {
    Ok(True) -> True
    _ -> False
  }
}

fn is_initialized_notification(frame: String) -> Bool {
  let decoder = {
    use method <- decode.field("method", decode.string)
    use id <- decode.optional_field("id", None, decode.optional(decode.dynamic))
    decode.success(method == "notifications/initialized" && id == None)
  }
  case json.parse(frame, decoder) {
    Ok(True) -> True
    _ -> False
  }
}

fn extract_negotiated_protocol_version(frame: String) -> Option(String) {
  let result_decoder = {
    use version <- decode.optional_field(
      "protocolVersion",
      None,
      decode.optional(decode.string),
    )
    decode.success(version)
  }
  let decoder = {
    use version <- decode.optional_field(
      "result",
      None,
      decode.optional(result_decoder),
    )
    decode.success(option.flatten(version))
  }
  case json.parse(frame, decoder) {
    Ok(Some(v)) ->
      case string.trim(v) {
        "" -> None
        trimmed -> Some(trimmed)
      }
    _ -> None
  }
}

fn is_response_for_id(frame: String, expected_id: Option(Int)) -> Bool {
  case expected_id {
    None -> False
    Some(target) -> {
      let decoder = {
        use method <- decode.optional_field(
          "method",
          None,
          decode.optional(decode.string),
        )
        use id <- decode.optional_field("id", None, decode.optional(decode.int))
        decode.success(method == None && id == Some(target))
      }
      case json.parse(frame, decoder) {
        Ok(True) -> True
        _ -> False
      }
    }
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

@external(erlang, "nexus_boot_ffi", "hackney_stream_start_once")
fn hackney_stream_start_once(
  method: Method,
  url: String,
  headers: List(#(String, String)),
  body: BytesTree,
  recv_timeout: Int,
) -> Result(hackney.HackneyResponse, hackney.Error)

@external(erlang, "nexus_boot_ffi", "hackney_stream_next")
fn hackney_stream_next(ref: hackney.ClientRef) -> Nil

fn hackney_client(req: HttpRequest) -> Result(HttpStream, String) {
  use Nil <- result.try(
    ensure_hackney_started()
    |> result.map_error(fn(r) { "failed to start hackney: " <> r }),
  )
  let recv_timeout = int.max(req.timeout_ms, 1000)
  case
    hackney_stream_start_once(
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
  let deadline_us = timing.now_us() + timeout_ms * 1000
  receive_for_ref_until(selector, expected_ref, timeout_ms, deadline_us)
}

fn receive_for_ref_until(
  selector: process.Selector(#(hackney.ClientRef, hackney.HackneyMessage)),
  expected_ref: hackney.ClientRef,
  timeout_ms: Int,
  deadline_us: Int,
) -> StreamChunk {
  let left_ms = { deadline_us - timing.now_us() } / 1000
  case left_ms <= 0 {
    True ->
      Failed(
        "HTTP response timed out after " <> int.to_string(timeout_ms) <> " ms",
      )
    False ->
      case process.selector_receive(selector, left_ms) {
        Error(Nil) ->
          Failed(
            "HTTP response timed out after "
            <> int.to_string(timeout_ms)
            <> " ms",
          )
        Ok(#(ref, msg)) if ref == expected_ref ->
          case msg {
            hackney.Informational(..) ->
              receive_for_ref_until(
                selector,
                expected_ref,
                timeout_ms,
                deadline_us,
              )
            hackney.Status(code) -> Status(code)
            hackney.Headers(headers) -> {
              hackney_stream_next(expected_ref)
              Headers(headers)
            }
            hackney.Binary(bits) -> {
              hackney_stream_next(expected_ref)
              BodyChunk(bits)
            }
            hackney.DoneStreaming -> Done
            hackney.Redirect(..) | hackney.SeeOther(..) ->
              Failed("unexpected HTTP redirect from MCP server")
            hackney.NotDecoded(reason) ->
              Failed("HTTP stream error: " <> string.inspect(reason))
          }
        Ok(_) ->
          receive_for_ref_until(selector, expected_ref, timeout_ms, deadline_us)
      }
  }
}

fn hackney_error(err: hackney.Error) -> String {
  case err {
    hackney.ConnectionClosed(_) -> "connection closed"
    hackney.InvalidUtf8Response -> "invalid UTF-8 response"
    hackney.Other(reason) -> string.inspect(reason)
  }
}
