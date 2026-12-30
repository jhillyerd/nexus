//// Runtime wiring for the Lustre server component: app construction,
//// per-connection runtime startup, WebSocket upgrade glue, and the
//// client-runtime asset route.
////
//// Each WebSocket connection gets its **own** component runtime and model
//// (the per-client break): `init_socket` starts one via
//// `lustre.start_server_component` and registers the socket's subject with
//// it — closing a socket deregisters only that subject because the runtime
//// itself is going away. gleam_otp's `actor.start` spawns the runtime
//// linked to the calling process — the socket handler — and the runtime
//// does not trap exits, so the pair die together: a closed or crashed
//// socket takes its runtime (and thread subscription) down, and a crashed
//// runtime takes the socket down so the browser reconnects into a fresh
//// runtime. Nothing is shared between browsers, so tabs no longer mirror
//// each other's selected thread or panels; threads themselves are
//// server-global, so every client still sees the same sidebar.
////
//// A reload therefore boots a fresh model: the page shell (`nexus/ui/page`)
//// persists the client's last-selected thread and re-supplies it as the
//// `/ws` route's `thread` query parameter, which lands in
//// `ui.Flags.thread` so `init` re-opens that thread (Hello + replay
//// re-render the transcript).

import gleam/erlang/application
import gleam/erlang/process.{type Subject}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import lustre
import lustre/component
import lustre/server_component.{type ClientMessage}
import mist
import nexus/auth
import nexus/bot_registry
import nexus/llm/provider_registry
import nexus/project_registry
import nexus/schedule_registry
import nexus/skill_registry
import nexus/store
import nexus/support/timing
import nexus/thread/thread_registry
import nexus/tools/mcp_registry
import nexus/tools/plugin_registry
import nexus/ui
import nexus/ui/settings as ui_settings

pub type Flags =
  ui.Flags

/// The chat UI as a Lustre server component, started once per WebSocket
/// connection. There are deliberately no on_connect/on_disconnect hooks:
/// one runtime serves exactly one client for its whole life, so connect is
/// `init` and disconnect is the runtime dying with its socket.
pub fn app() -> lustre.App(Flags, ui.Model, ui.Msg) {
  lustre.component(init: ui.init, update: ui.update, view: ui.view, options: [
    // Lustre server components always render into a shadow root; an *open*
    // root keeps the rendered tree pierceable (integration tests, browser
    // devtools) while `adopt_styles` (on by default) clones the page's
    // stylesheet in so the M3 markup stays styled exactly like M2.
    component.open_shadow_root(True),
  ])
}

// ---------------------------------------------------------------------------
// WebSocket glue
// ---------------------------------------------------------------------------

/// Periodic session re-validation interval in milliseconds (30 seconds) so
/// revoked sessions (password reset, disable, sign-out-others) close active
/// WebSockets promptly even when idle.
const session_check_interval_ms = 30_000

/// Minimum interval (seconds) between store re-checks on active client frames.
const session_recheck_throttle_s = 5

type SocketMsg {
  LustreClient(ClientMessage(ui.Msg))
  SessionTick
}

type SocketState {
  SocketState(
    runtime: lustre.Runtime(ui.Msg),
    client: Subject(ClientMessage(ui.Msg)),
    tick: Subject(Nil),
    principal: auth.Principal,
    session_token_hash: Option(String),
    session_expires_at: Option(Int),
    store: store.Store,
    last_checked_s: Int,
  )
}

/// Upgrade a request to the component's WebSocket transport, starting a
/// dedicated runtime for this connection. The browser-side runtime (served
/// from `/lustre/runtime.mjs`) connects here.
pub fn websocket(
  req: Request(mist.Connection),
  principal: auth.Principal,
  session_token_hash: Option(String),
  registry: Subject(thread_registry.Msg),
  providers: Subject(provider_registry.Msg),
  bots: Subject(bot_registry.Msg),
  plugins: Subject(plugin_registry.Msg),
  mcp: Subject(mcp_registry.Msg),
  projects: Subject(project_registry.Msg),
  skills: Subject(skill_registry.Msg),
  schedules: Option(Subject(schedule_registry.Msg)),
  default_timezone: String,
  models_timeout_ms: Int,
  store: store.Store,
  pair_base: String,
) -> Response(mist.ResponseData) {
  mist.websocket(
    request: req,
    on_init: fn(_conn) {
      init_socket(
        runtime_flags(
          req,
          principal,
          registry,
          providers,
          bots,
          plugins,
          mcp,
          projects,
          skills,
          schedules,
          default_timezone,
          models_timeout_ms,
          store,
          pair_base,
        ),
        session_token_hash,
      )
    },
    handler: loop_socket,
    on_close: close_socket,
  )
}

/// The per-connection flags: the authenticated principal, the
/// registry/provider/bot subjects, the shared live-model budget (the ONE
/// `list_models` timeout rule — the UI's picker and its create path both
/// use it), plus the client-supplied last-selected thread from the route's
/// query string (the page shell persists it; see `nexus/ui/page`). The
/// store seam and the mint URL's base ride along for the info pane's
/// Environments section (tui-pairing plan Phase C) and Account/Users
/// Settings (auth plan Phase 1).
fn runtime_flags(
  req: Request(mist.Connection),
  principal: auth.Principal,
  registry: Subject(thread_registry.Msg),
  providers: Subject(provider_registry.Msg),
  bots: Subject(bot_registry.Msg),
  plugins: Subject(plugin_registry.Msg),
  mcp: Subject(mcp_registry.Msg),
  projects: Subject(project_registry.Msg),
  skills: Subject(skill_registry.Msg),
  schedules: Option(Subject(schedule_registry.Msg)),
  default_timezone: String,
  models_timeout_ms: Int,
  store: store.Store,
  pair_base: String,
) -> Flags {
  ui.Flags(
    principal: principal,
    registry: registry,
    providers: providers,
    bots: bots,
    plugins: plugins,
    mcp: mcp,
    projects: projects,
    skills: skills,
    schedules: schedules,
    default_timezone: option.unwrap(query_param(req, "tz"), default_timezone),
    models_timeout_ms: models_timeout_ms,
    thread: query_param(req, "thread"),
    settings_tab: query_param(req, "settings")
      |> option.then(ui_settings.parse_tab),
    store: store,
    pair_base: pair_base,
  )
}

fn query_param(req: Request(mist.Connection), key: String) -> Option(String) {
  case request.get_query(req) {
    Ok(pairs) ->
      case list.key_find(pairs, key) {
        Ok(value) -> Some(value)
        Error(_) -> None
      }
    Error(_) -> None
  }
}

fn init_socket(
  flags: Flags,
  session_token_hash: Option(String),
) -> #(SocketState, option.Option(process.Selector(SocketMsg))) {
  // One runtime per connection, linked to this socket process (see the
  // module doc). `start_server_component` only fails if the actor cannot
  // start at all; crashing here drops the socket and the client runtime
  // reconnects to try again.
  let assert Ok(runtime) = lustre.start_server_component(app(), flags)
  let client = process.new_subject()
  let tick = process.new_subject()
  case flags.principal.method, session_token_hash {
    auth.SessionCookie(_), Some(_) | auth.ApiKey(_), Some(_) -> {
      let _ = process.send_after(tick, session_check_interval_ms, Nil)
      Nil
    }
    _, _ -> Nil
  }
  let selector =
    process.new_selector()
    |> process.select_map(client, LustreClient)
    |> process.select_map(tick, fn(_) { SessionTick })
  server_component.register_subject(client)
  |> lustre.send(to: runtime)
  let initial_expires_at = case flags.principal.method, session_token_hash {
    auth.SessionCookie(_), Some(hash) ->
      case flags.store.get_account_session_by_token_hash(hash) {
        Ok(Some(resolved)) -> Some(resolved.session.expires_at)
        _ -> None
      }
    auth.ApiKey(_), Some(hash) ->
      case flags.store.get_api_key_by_token_hash(hash) {
        Ok(Some(resolved)) -> resolved.key.expires_at
        _ -> None
      }
    _, _ -> None
  }
  #(
    SocketState(
      runtime:,
      client:,
      tick:,
      principal: flags.principal,
      session_token_hash:,
      session_expires_at: initial_expires_at,
      store: flags.store,
      last_checked_s: timing.wall_now_s(),
    ),
    Some(selector),
  )
}

fn revalidate_session(state: SocketState, now_s: Int) -> #(Bool, SocketState) {
  case state.principal.method, state.session_token_hash {
    auth.SessionCookie(_), Some(hash) ->
      case state.store.get_account_session_by_token_hash(hash) {
        Ok(Some(resolved)) -> {
          let ok =
            auth.session_live(resolved.session, now_s)
            && auth.account_active(resolved.account)
            && resolved.account.role == state.principal.role
          #(
            ok,
            SocketState(
              ..state,
              session_expires_at: Some(resolved.session.expires_at),
              last_checked_s: now_s,
            ),
          )
        }
        Ok(None) -> #(False, SocketState(..state, last_checked_s: now_s))
        // Keep the socket alive across a brief transient store hiccup, while
        // still enforcing the last-known session expiry deadline locally.
        Error(_) -> {
          let ok = case state.session_expires_at {
            Some(exp) -> now_s < exp
            None -> False
          }
          #(ok, SocketState(..state, last_checked_s: now_s))
        }
      }
    auth.ApiKey(_), Some(hash) ->
      case state.store.get_api_key_by_token_hash(hash) {
        Ok(Some(resolved)) -> {
          let ok = case auth.resolve_api_key_principal(resolved, now_s) {
            Ok(p) -> p.role == state.principal.role
            Error(Nil) -> False
          }
          #(
            ok,
            SocketState(
              ..state,
              session_expires_at: resolved.key.expires_at,
              last_checked_s: now_s,
            ),
          )
        }
        Ok(None) -> #(False, SocketState(..state, last_checked_s: now_s))
        // Keep the socket alive across a brief transient store hiccup, while
        // still enforcing any known expiry deadline locally.
        Error(_) -> {
          let ok = case state.session_expires_at {
            Some(exp) -> now_s < exp
            None -> True
          }
          #(ok, SocketState(..state, last_checked_s: now_s))
        }
      }
    _, _ -> #(True, state)
  }
}

fn loop_socket(
  state: SocketState,
  message: mist.WebsocketMessage(SocketMsg),
  connection: mist.WebsocketConnection,
) -> mist.Next(SocketState, SocketMsg) {
  case message {
    mist.Text(text) -> {
      let now_s = timing.wall_now_s()
      let #(ok, next_state) = case
        now_s - state.last_checked_s >= session_recheck_throttle_s
      {
        False -> #(True, state)
        True -> revalidate_session(state, now_s)
      }
      case ok {
        False -> mist.stop()
        True -> {
          case json.parse(text, server_component.runtime_message_decoder()) {
            Ok(runtime_message) ->
              lustre.send(next_state.runtime, runtime_message)
            Error(_) -> Nil
          }
          mist.continue(next_state)
        }
      }
    }

    mist.Custom(LustreClient(client_message)) -> {
      let payload = server_component.client_message_to_json(client_message)
      let _ = mist.send_text_frame(connection, json.to_string(payload))
      mist.continue(state)
    }

    mist.Custom(SessionTick) -> {
      let now_s = timing.wall_now_s()
      let #(ok, next_state) = revalidate_session(state, now_s)
      case ok {
        False -> mist.stop()
        True -> {
          let _ =
            process.send_after(next_state.tick, session_check_interval_ms, Nil)
          mist.continue(next_state)
        }
      }
    }

    mist.Binary(_) -> mist.continue(state)
    mist.Closed | mist.Shutdown -> mist.stop()
  }
}

fn close_socket(state: SocketState) -> Nil {
  // The link already ties the runtime to this socket process; shutdown is
  // the clean stop for the normal close path. No deregistration is needed:
  // the runtime served exactly this client and is going away with it.
  lustre.shutdown()
  |> lustre.send(to: state.runtime)
}

// ---------------------------------------------------------------------------
// Client runtime asset
// ---------------------------------------------------------------------------

/// Serve Lustre's pre-built server-component client runtime from the
/// package's private static directory.
pub fn runtime_asset_response() -> Result(Response(mist.ResponseData), Nil) {
  case application.priv_directory("lustre") {
    Error(_) -> Error(Nil)
    Ok(priv) -> {
      let file = priv <> "/static/lustre-server-component.mjs"
      case mist.send_file(file, offset: 0, limit: None) {
        Ok(sent) ->
          response.new(200)
          |> response.prepend_header("content-type", "application/javascript")
          |> response.set_body(sent)
          |> Ok
        Error(_) -> Error(Nil)
      }
    }
  }
}

/// The vendored Pico stylesheet (`priv/pico.min.css`), the UI's default
/// styling baseline. Served as a public route from this package's own priv
/// directory so unauthenticated `/setup` and `/login` pages render offline
/// with the same styling — never a public CDN.
pub fn pico_asset_response() -> Result(Response(mist.ResponseData), Nil) {
  case application.priv_directory("nexus") {
    Error(_) -> Error(Nil)
    Ok(priv) -> {
      let file = priv <> "/pico.min.css"
      case mist.send_file(file, offset: 0, limit: None) {
        Ok(sent) ->
          response.new(200)
          |> response.prepend_header("content-type", "text/css; charset=utf-8")
          // The file changes only when the vendored copy is replaced, so a
          // day of client caching is safe.
          |> response.prepend_header("cache-control", "private, max-age=86400")
          |> response.set_body(sent)
          |> Ok
        Error(_) -> Error(Nil)
      }
    }
  }
}
