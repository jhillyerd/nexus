//// End-to-end offline loopback test for MCP OAuth 2.1 authorization
//// (`docs/plans/completed/mcp-oauth.md`, Phase 6).
////
//// Spins up two real Mist servers on `127.0.0.1:0` (zero external network):
//// 1. A mock remote OAuth 2.1 + Streamable HTTP MCP server (modeled on Home
////    Assistant's `/api/mcp/assist`) enforcing RFC 9728 / RFC 8414 discovery,
////    CIMD `client_id`, PKCE `S256`, rotating refresh tokens, and Bearer auth.
//// 2. Nexus's real Mist HTTP handler (`web.handler_with_oauth_options`) wired
////    to a real `mcp_registry` + `mcp_sup` (`mcp_http` transport) +
////    `mcp_oauth.default_http_client()` + deterministic clock.
////
//// Exercises the full lifecycle:
////   401 discovery -> CIMD/PKCE browser callback -> tool call ->
////   short-lived token expiry + automatic proactive refresh ->
////   revoked refresh token -> NeedsAuth -> reconnect -> tool call.

import gleam/bit_array
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/erlang/reference
import gleam/http.{Get, Post}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/factory_supervisor
import gleam/result
import gleam/string
import gleam/uri
import gleeunit/should
import mist
import nexus/auth
import nexus/bot_registry
import nexus/config
import nexus/llm/hackney
import nexus/llm/provider_registry
import nexus/project_registry
import nexus/skill_registry
import nexus/store
import nexus/support/log
import nexus/support/timing
import nexus/thread/thread_registry
import nexus/tools
import nexus/tools/mcp_oauth
import nexus/tools/mcp_oauth_state
import nexus/tools/mcp_registry
import nexus/tools/tool_provider
import nexus/web
import store_mock

const test_encryption_key = "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY="

const nexus_public_url = "https://nexus.example.test"

const nexus_cimd_url = "https://nexus.example.test/oauth/client.json"

const nexus_callback_url = "https://nexus.example.test/mcp/oauth/callback"

// ---------------------------------------------------------------------------
// Deterministic test clock
// ---------------------------------------------------------------------------

type ClockMsg {
  GetNow(reply: Subject(Int))
  SetNow(now_s: Int)
}

fn start_test_clock(initial_s: Int) -> #(Subject(ClockMsg), fn() -> Int) {
  let assert Ok(started) =
    actor.new(initial_s)
    |> actor.on_message(fn(state, msg) {
      case msg {
        GetNow(reply) -> {
          process.send(reply, state)
          actor.continue(state)
        }
        SetNow(next) -> actor.continue(next)
      }
    })
    |> actor.start
  let clock = started.data
  #(clock, fn() { actor.call(clock, 2000, GetNow) })
}

// ---------------------------------------------------------------------------
// Stateful loopback mock OAuth 2.1 + Streamable HTTP MCP server
// ---------------------------------------------------------------------------

type PendingCode {
  PendingCode(
    code: String,
    client_id: String,
    redirect_uri: String,
    code_challenge: String,
    resource: String,
  )
}

type MockOAuthState {
  MockOAuthState(
    origin: String,
    version: Int,
    pending_code: Option(PendingCode),
    active_client_id: Option(String),
    active_access_token: Option(String),
    active_refresh_token: Option(String),
    access_expired: Bool,
    refresh_revoked: Bool,
    refresh_count: Int,
  )
}

type MockMsg {
  SetOrigin(origin: String)
  ApproveAuthCode(
    code: String,
    client_id: String,
    redirect_uri: String,
    code_challenge: String,
    resource: String,
    reply: Subject(Nil),
  )
  RevokeAllTokens(reply: Subject(Nil))
  GetRefreshCount(reply: Subject(Int))
  ExchangeCode(
    code: String,
    client_id: String,
    redirect_uri: String,
    code_verifier: String,
    resource: String,
    reply: Subject(Result(#(String, String, Int), String)),
  )
  ExchangeRefresh(
    refresh_token: String,
    client_id: String,
    reply: Subject(Result(#(String, String, Int), String)),
  )
  CheckBearer(token: String, reply: Subject(Result(String, Nil)))
  GetOrigin(reply: Subject(String))
}

fn start_mock_state() -> Subject(MockMsg) {
  let initial =
    MockOAuthState(
      origin: "",
      version: 0,
      pending_code: None,
      active_client_id: None,
      active_access_token: None,
      active_refresh_token: None,
      access_expired: False,
      refresh_revoked: False,
      refresh_count: 0,
    )
  let assert Ok(started) =
    actor.new(initial)
    |> actor.on_message(fn(state, msg) {
      case msg {
        SetOrigin(origin) -> actor.continue(MockOAuthState(..state, origin:))
        GetOrigin(reply) -> {
          process.send(reply, state.origin)
          actor.continue(state)
        }
        ApproveAuthCode(
          code,
          client_id,
          redirect_uri,
          code_challenge,
          resource,
          reply,
        ) -> {
          process.send(reply, Nil)
          actor.continue(
            MockOAuthState(
              ..state,
              pending_code: Some(PendingCode(
                code:,
                client_id:,
                redirect_uri:,
                code_challenge:,
                resource:,
              )),
            ),
          )
        }
        RevokeAllTokens(reply) -> {
          process.send(reply, Nil)
          actor.continue(
            MockOAuthState(..state, access_expired: True, refresh_revoked: True),
          )
        }
        GetRefreshCount(reply) -> {
          process.send(reply, state.refresh_count)
          actor.continue(state)
        }
        ExchangeCode(
          code,
          client_id,
          redirect_uri,
          code_verifier,
          resource,
          reply,
        ) ->
          case state.pending_code {
            Some(pending)
              if pending.code == code
              && pending.client_id == client_id
              && pending.redirect_uri == redirect_uri
              && pending.resource == resource
            ->
              case
                mcp_oauth.pkce_s256_challenge(code_verifier)
                == pending.code_challenge
              {
                False -> {
                  process.send(reply, Error("pkce_mismatch"))
                  actor.continue(MockOAuthState(..state, pending_code: None))
                }
                True -> {
                  let next_v = state.version + 1
                  let access = "tok_v" <> int.to_string(next_v)
                  let refresh = "ref_v" <> int.to_string(next_v)
                  process.send(reply, Ok(#(access, refresh, 120)))
                  actor.continue(
                    MockOAuthState(
                      ..state,
                      version: next_v,
                      pending_code: None,
                      active_client_id: Some(client_id),
                      active_access_token: Some(access),
                      active_refresh_token: Some(refresh),
                      access_expired: False,
                      refresh_revoked: False,
                    ),
                  )
                }
              }
            _ -> {
              process.send(reply, Error("invalid_grant"))
              actor.continue(state)
            }
          }
        ExchangeRefresh(refresh_token, client_id, reply) ->
          case
            state.refresh_revoked,
            state.active_refresh_token,
            state.active_client_id
          {
            False, Some(active), Some(owner)
              if active == refresh_token && owner == client_id
            -> {
              let next_v = state.version + 1
              let access = "tok_v" <> int.to_string(next_v)
              let refresh = "ref_v" <> int.to_string(next_v)
              process.send(reply, Ok(#(access, refresh, 120)))
              actor.continue(
                MockOAuthState(
                  ..state,
                  version: next_v,
                  active_access_token: Some(access),
                  active_refresh_token: Some(refresh),
                  access_expired: False,
                  refresh_count: state.refresh_count + 1,
                ),
              )
            }
            _, _, _ -> {
              process.send(reply, Error("invalid_grant"))
              actor.continue(state)
            }
          }
        CheckBearer(token, reply) -> {
          case state.access_expired, state.active_access_token {
            False, Some(active) if active == token ->
              process.send(reply, Ok(token))
            _, _ -> process.send(reply, Error(Nil))
          }
          actor.continue(state)
        }
      }
    })
    |> actor.start
  started.data
}

fn json_res(status: Int, body: json.Json) -> Response(mist.ResponseData) {
  response.new(status)
  |> response.set_header("content-type", "application/json")
  |> response.set_body(mist.Bytes(bytes_tree.from_string(json.to_string(body))))
}

fn mock_server_handler(
  mock: Subject(MockMsg),
) -> fn(Request(mist.Connection)) -> Response(mist.ResponseData) {
  fn(req: Request(mist.Connection)) {
    let origin = actor.call(mock, 2000, GetOrigin)
    let mcp_url = origin <> "/api/mcp/assist"
    let prm_url =
      origin <> "/.well-known/oauth-protected-resource/api/mcp/assist"
    case req.method, request.path_segments(req) {
      Get, [".well-known", "oauth-protected-resource", "api", "mcp", "assist"]
      ->
        json_res(
          200,
          json.object([
            #("resource", json.string(mcp_url)),
            #("authorization_servers", json.array([origin], json.string)),
          ]),
        )

      Get, [".well-known", "oauth-authorization-server"] ->
        json_res(
          200,
          json.object([
            #("issuer", json.string(origin)),
            #(
              "authorization_endpoint",
              json.string(origin <> "/oauth/authorize"),
            ),
            #("token_endpoint", json.string(origin <> "/oauth/token")),
            #("response_types_supported", json.array(["code"], json.string)),
            #(
              "grant_types_supported",
              json.array(["authorization_code", "refresh_token"], json.string),
            ),
            #(
              "code_challenge_methods_supported",
              json.array(["S256"], json.string),
            ),
          ]),
        )

      Post, ["oauth", "token"] -> {
        let body_str = case mist.read_body(req, 65_536) {
          Ok(r) -> bit_array.to_string(r.body) |> result.unwrap("")
          Error(_) -> ""
        }
        let params = uri.parse_query(body_str) |> result.unwrap([])
        let grant_type =
          list.key_find(params, "grant_type") |> result.unwrap("")
        let client_id = list.key_find(params, "client_id") |> result.unwrap("")
        case grant_type {
          "authorization_code" -> {
            let code = list.key_find(params, "code") |> result.unwrap("")
            let redirect_uri =
              list.key_find(params, "redirect_uri") |> result.unwrap("")
            let code_verifier =
              list.key_find(params, "code_verifier") |> result.unwrap("")
            let resource =
              list.key_find(params, "resource") |> result.unwrap("")
            case
              actor.call(mock, 2000, ExchangeCode(
                code,
                client_id,
                redirect_uri,
                code_verifier,
                resource,
                _,
              ))
            {
              Ok(#(access, refresh, expires_in)) ->
                json_res(
                  200,
                  json.object([
                    #("access_token", json.string(access)),
                    #("token_type", json.string("Bearer")),
                    #("expires_in", json.int(expires_in)),
                    #("refresh_token", json.string(refresh)),
                  ]),
                )
              Error(err) ->
                json_res(
                  400,
                  json.object([
                    #("error", json.string(err)),
                    #(
                      "error_description",
                      json.string("token exchange rejected"),
                    ),
                  ]),
                )
            }
          }
          "refresh_token" -> {
            let refresh_token =
              list.key_find(params, "refresh_token") |> result.unwrap("")
            case
              actor.call(mock, 2000, ExchangeRefresh(
                refresh_token,
                client_id,
                _,
              ))
            {
              Ok(#(access, refresh, expires_in)) ->
                json_res(
                  200,
                  json.object([
                    #("access_token", json.string(access)),
                    #("token_type", json.string("Bearer")),
                    #("expires_in", json.int(expires_in)),
                    #("refresh_token", json.string(refresh)),
                  ]),
                )
              Error(err) ->
                json_res(
                  400,
                  json.object([
                    #("error", json.string(err)),
                    #("error_description", json.string("refresh token revoked")),
                  ]),
                )
            }
          }
          _ ->
            json_res(
              400,
              json.object([#("error", json.string("unsupported_grant_type"))]),
            )
        }
      }

      Post, ["api", "mcp", "assist"] -> {
        let bearer = case request.get_header(req, "authorization") {
          Ok("Bearer " <> tok) -> Some(tok)
          _ -> None
        }
        case bearer {
          None ->
            response.new(401)
            |> response.set_header(
              "www-authenticate",
              "Bearer resource_metadata=\"" <> prm_url <> "\"",
            )
            |> response.set_body(mist.Bytes(bytes_tree.new()))
          Some(tok) ->
            case actor.call(mock, 2000, CheckBearer(tok, _)) {
              Error(Nil) ->
                response.new(401)
                |> response.set_header(
                  "www-authenticate",
                  "Bearer resource_metadata=\"" <> prm_url <> "\"",
                )
                |> response.set_body(mist.Bytes(bytes_tree.new()))
              Ok(valid_tok) -> handle_mcp_rpc(req, valid_tok)
            }
        }
      }

      _, _ ->
        response.new(404)
        |> response.set_body(mist.Bytes(bytes_tree.new()))
    }
  }
}

fn handle_mcp_rpc(
  req: Request(mist.Connection),
  valid_tok: String,
) -> Response(mist.ResponseData) {
  let body_str = case mist.read_body(req, 65_536) {
    Ok(r) -> bit_array.to_string(r.body) |> result.unwrap("")
    Error(_) -> ""
  }
  let rpc_decoder = {
    use method <- decode.field("method", decode.string)
    use id <- decode.optional_field("id", 0, decode.int)
    decode.success(#(method, id))
  }
  case json.parse(body_str, rpc_decoder) {
    Error(_) ->
      json_res(400, json.object([#("error", json.string("invalid json-rpc"))]))
    Ok(#("initialize", id)) ->
      json_res(
        200,
        json.object([
          #("jsonrpc", json.string("2.0")),
          #("id", json.int(id)),
          #(
            "result",
            json.object([
              #("protocolVersion", json.string("2025-06-18")),
              #("capabilities", json.object([#("tools", json.object([]))])),
              #(
                "serverInfo",
                json.object([
                  #("name", json.string("mock-ha")),
                  #("version", json.string("1.0")),
                ]),
              ),
            ]),
          ),
        ]),
      )
      |> response.set_header("mcp-session-id", "mock-ha-session-1")

    Ok(#("notifications/initialized", _id)) ->
      response.new(202)
      |> response.set_body(mist.Bytes(bytes_tree.new()))

    Ok(#("tools/list", id)) ->
      json_res(
        200,
        json.object([
          #("jsonrpc", json.string("2.0")),
          #("id", json.int(id)),
          #(
            "result",
            json.object([
              #(
                "tools",
                json.array(
                  [
                    json.object([
                      #("name", json.string("turn_on_light")),
                      #(
                        "description",
                        json.string("Turn on a Home Assistant light"),
                      ),
                      #(
                        "inputSchema",
                        json.object([
                          #("type", json.string("object")),
                          #(
                            "properties",
                            json.object([
                              #(
                                "entity_id",
                                json.object([#("type", json.string("string"))]),
                              ),
                            ]),
                          ),
                          #("required", json.array(["entity_id"], json.string)),
                        ]),
                      ),
                    ]),
                  ],
                  fn(x) { x },
                ),
              ),
            ]),
          ),
        ]),
      )

    Ok(#("tools/call", id)) ->
      json_res(
        200,
        json.object([
          #("jsonrpc", json.string("2.0")),
          #("id", json.int(id)),
          #(
            "result",
            json.object([
              #(
                "content",
                json.array(
                  [
                    json.object([
                      #("type", json.string("text")),
                      #(
                        "text",
                        json.string("turned on light.kitchen via " <> valid_tok),
                      ),
                    ]),
                  ],
                  fn(x) { x },
                ),
              ),
              #("isError", json.bool(False)),
            ]),
          ),
        ]),
      )

    Ok(#(other, id)) ->
      json_res(
        200,
        json.object([
          #("jsonrpc", json.string("2.0")),
          #("id", json.int(id)),
          #(
            "error",
            json.object([
              #("code", json.int(-32_601)),
              #("message", json.string("unknown method: " <> other)),
            ]),
          ),
        ]),
      )
  }
}

fn start_mock_remote_server() -> #(String, Subject(MockMsg)) {
  let mock = start_mock_state()
  let bound = process.new_subject()
  let assert Ok(_) =
    mist.new(mock_server_handler(mock))
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _scheme, _ip) { process.send(bound, port) })
    |> mist.start
  let assert Ok(port) = process.receive(bound, 2000)
  let origin = "http://127.0.0.1:" <> int.to_string(port)
  process.send(mock, SetOrigin(origin))
  #(origin, mock)
}

// ---------------------------------------------------------------------------
// Real Nexus loopback server rig (real mcp_registry + mcp_http + default http)
// ---------------------------------------------------------------------------

fn test_config() -> config.Config {
  config.Config(
    encryption_key: test_encryption_key,
    sse_first_response_timeout_ms: 1000,
    stream_idle_timeout_ms: 1000,
    http_bind: "127.0.0.1",
    http_port: 0,
    ui_token: Some("static-test-token"),
    system_prompt: "test system prompt",
    max_tool_iterations: 8,
    http_fetch_max_bytes: 20_000,
    http_fetch_timeout_ms: 2000,
    http_fetch_allow_private: False,
    web_fetch_max_raw_bytes: 1_048_576,
    web_fetch_default_chars: 12_000,
    web_fetch_max_chars: 32_000,
    web_fetch_max_decompressed_bytes: 8_388_608,
    web_fetch_cache_ttl_ms: 600_000,
    pg_host: "127.0.0.1",
    pg_port: 5433,
    pg_database: "nexus",
    pg_user: "nexus",
    pg_password: None,
    utility_enabled: False,
    utility_delay_ms: 1500,
    codemode: False,
    codemode_timeout_ms: 30_000,
    codemode_max_output_chars: 32_768,
    plugin_timeout_ms: 30_000,
    plugin_max_output_chars: 32_768,
    workspace_root: None,
    workspace_sandbox: config.SandboxNone,
    workspace_sandbox_bin: None,
    workspace_toolchain: None,
    workspace_state_dir: None,
    workspace_max_memory_mb: 1024,
    workspace_max_pids: 64,
    env_timeout_ms: 60_000,
    env_max_output_bytes: 100_000,
    node_idle_days: 7,
    log_level: log.Info,
    max_bot_hops: 4,
    default_context_window: None,
    compaction_keep_tail_pct: 20,
    compaction_max_tokens: 4096,
    compaction_enabled: False,
    compaction_threshold_pct: 80,
    compaction_delay_ms: 1500,
    session_ttl_days: 30,
    secure_cookies: False,
    public_url: Some(nexus_public_url),
    skill_max_bytes: 65_536,
    schedule_max_concurrent: 2,
    schedule_failure_limit: 5,
    schedule_once_grace_seconds: 3600,
    schedule_default_timezone: "UTC",
  )
}

fn start_nexus_e2e_rig(
  now_s: fn() -> Int,
) -> #(Int, store.Store, Subject(mcp_registry.Msg)) {
  let cfg = test_config()
  let factory_name = process.new_name("nexus_oauth_e2e_factory")
  let registry_name = process.new_name("nexus_oauth_e2e_registry")
  let providers_name = process.new_name("nexus_oauth_e2e_providers")
  let bots_name = process.new_name("nexus_oauth_e2e_bots")
  let plugins_name = process.new_name("nexus_oauth_e2e_plugins")
  let mcp_sup_name = process.new_name("nexus_oauth_e2e_mcp_sup")
  let mcp_name = process.new_name("nexus_oauth_e2e_mcp")
  let persistence = store_mock.seam(store_mock.start())
  store_mock.ensure_fixture_provider(persistence)
  store_mock.ensure_fixture_bot(persistence)

  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(_providers) =
    provider_registry.start_with_model_fetcher(
      cfg,
      persistence,
      providers_name,
      fn(_) { Ok(["default-alias"]) },
    )
  let providers = process.named_subject(providers_name)
  let assert Ok(_bots) =
    bot_registry.start(
      persistence,
      bots_name,
      fn(names) { tools.by_names(cfg, names) |> result.replace(names) },
      fn(servers) { Ok(servers) },
      fn() { bot_registry.ToolCatalog([]) },
    )
  let assert Ok(mcp_sup) =
    mcp_registry.factory_builder(mcp_sup_name)
    |> factory_supervisor.start
  let oauth_http = mcp_oauth.default_http_client()
  let assert Ok(mcp_started) =
    mcp_registry.start_with_options(
      cfg,
      mcp_sup.data,
      persistence,
      mcp_name,
      5000,
      oauth_http,
      now_s,
      fn(_) { Nil },
    )
  let projects_name = process.new_name("nexus_oauth_e2e_projects")
  let assert Ok(_) =
    project_registry.start(persistence, projects_name, fn(_, _) { Ok([]) })
  let assert Ok(_threads) =
    thread_registry.start(
      cfg,
      factory_supervisor.get_by_name(factory_name),
      registry_name,
      persistence,
      fn(id) {
        provider_registry.resolve(providers, id)
        |> result.map(fn(resolved) { resolved.endpoint })
        |> result.replace_error(thread_registry.ProviderUnknown)
      },
      bots_name,
      Some(projects_name),
      dict.new(),
      dict.new(),
      None,
    )
  let skills_name = process.new_name("nexus_oauth_e2e_skills")
  let assert Ok(_) = skill_registry.start(persistence, skills_name, [], 65_536)
  let oauth_state = mcp_oauth_state.start_default()
  let bound = process.new_subject()
  let assert Ok(_) =
    mist.new(web.handler_with_oauth_options(
      cfg,
      registry_name,
      providers_name,
      bots_name,
      plugins_name,
      mcp_name,
      projects_name,
      skills_name,
      store: persistence,
      oauth_http_client: oauth_http,
      oauth_state: oauth_state,
      now_s: now_s,
    ))
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _scheme, _ip) { process.send(bound, port) })
    |> mist.start
  let assert Ok(port) = process.receive(bound, 2000)
  #(port, persistence, mcp_started.data)
}

fn seed_admin_cookie(db: store.Store) -> String {
  let assert Ok(pw_hash) =
    auth.hash_password_with_iterations("correct-horse-battery-staple", 1000)
  let now = timing.wall_now_s()
  let account =
    auth.Account(
      id: "acct_e2e_admin",
      username: "e2e_admin",
      password_hash: pw_hash,
      role: auth.Admin,
      disabled_at: None,
      created_at: now,
      updated_at: now,
    )
  let assert Ok(Nil) = db.insert_account(account)
  let #(tok, session) = auth.mint_session("acct_e2e_admin", now, 3600)
  let assert Ok(Nil) = db.insert_account_session(session)
  "nexus_session=" <> tok
}

fn nexus_get(
  port: Int,
  path_and_query: String,
  cookie: Option(String),
) -> Response(String) {
  let base =
    request.new()
    |> request.set_scheme(http.Http)
    |> request.set_method(Get)
    |> request.set_host("127.0.0.1")
    |> request.set_port(port)
    |> request.set_path(path_and_query)
  let req = case cookie {
    Some(c) -> request.set_header(base, "cookie", c)
    None -> base
  }
  let assert Ok(res) = hackney.send(req)
  res
}

fn parse_redirect_query(
  res: Response(String),
) -> #(uri.Uri, List(#(String, String))) {
  let assert Ok(loc) = response.get_header(res, "location")
  let assert Ok(parsed) = uri.parse(loc)
  let params =
    parsed.query
    |> option.map(fn(q) { uri.parse_query(q) |> result.unwrap([]) })
    |> option.unwrap([])
  #(parsed, params)
}

fn call_mcp_tool(
  mcp: Subject(mcp_registry.Msg),
  server_name: String,
  tool_name: String,
  arguments: String,
) -> Result(String, String) {
  let foreign = mcp_registry.foreign_servers(mcp)
  let assert Ok(mount) = dict.get(foreign, server_name)
  let reply = process.new_subject()
  process.send(
    process.named_subject(mount.name),
    tool_provider.Call(
      ref: reference.new(),
      tool: tool_name,
      arguments: arguments,
      ctx: tool_provider.empty_call_context(),
      reply: reply,
    ),
  )
  let assert Ok(res) = process.receive(reply, 5000)
  case res {
    tool_provider.ToolOk(content) -> Ok(content)
    tool_provider.ToolErr(message) -> Error(message)
  }
}

fn complete_browser_oauth_roundtrip(
  nexus_port: Int,
  admin_cookie: String,
  mock: Subject(MockMsg),
  expected_mcp_url: String,
  auth_code: String,
) -> Nil {
  // 1. Start OAuth flow: Nexus probes 401 -> RFC 9728 -> RFC 8414 -> CIMD + PKCE.
  let start_res =
    nexus_get(nexus_port, "/mcp/ha/oauth/start", Some(admin_cookie))
  start_res.status |> should.equal(303)
  let #(auth_uri, params) = parse_redirect_query(start_res)
  auth_uri.path |> should.equal("/oauth/authorize")
  list.key_find(params, "response_type") |> should.equal(Ok("code"))
  list.key_find(params, "client_id") |> should.equal(Ok(nexus_cimd_url))
  list.key_find(params, "redirect_uri") |> should.equal(Ok(nexus_callback_url))
  list.key_find(params, "code_challenge_method") |> should.equal(Ok("S256"))
  list.key_find(params, "resource") |> should.equal(Ok(expected_mcp_url))
  let assert Ok(state_token) = list.key_find(params, "state")
  let assert Ok(code_challenge) = list.key_find(params, "code_challenge")

  // 2. User approves on Mock Authorization Server -> mints code bound to PKCE.
  let Nil =
    actor.call(mock, 2000, ApproveAuthCode(
      auth_code,
      nexus_cimd_url,
      nexus_callback_url,
      code_challenge,
      expected_mcp_url,
      _,
    ))

  // 3. Browser returns to Nexus /mcp/oauth/callback -> exchanges code + verifier,
  //    persists encrypted tokens, probes tools/list, redirects to /?settings=mcp.
  let cb_res =
    nexus_get(
      nexus_port,
      "/mcp/oauth/callback?code="
        <> uri.percent_encode(auth_code)
        <> "&state="
        <> uri.percent_encode(state_token),
      Some(admin_cookie),
    )
  cb_res.status |> should.equal(303)
  response.get_header(cb_res, "location")
  |> should.equal(Ok(web.mcp_oauth_settings_redirect))
}

// ---------------------------------------------------------------------------
// Full offline loopback e2e test
// ---------------------------------------------------------------------------

pub fn mcp_oauth_loopback_full_lifecycle_e2e_test() {
  let base_now = 1_750_000_000
  let #(clock, now_fn) = start_test_clock(base_now)
  let #(mock_origin, mock) = start_mock_remote_server()
  let mcp_url = mock_origin <> "/api/mcp/assist"
  let #(nexus_port, db, mcp) = start_nexus_e2e_rig(now_fn)
  let admin_cookie = seed_admin_cookie(db)

  // Verify public CIMD endpoint serves nexus's client_id and redirect_uri.
  let cimd_res = nexus_get(nexus_port, "/oauth/client.json", None)
  cimd_res.status |> should.equal(200)
  string.contains(cimd_res.body, nexus_cimd_url) |> should.be_true
  string.contains(cimd_res.body, nexus_callback_url) |> should.be_true

  // 1. Add enabled HTTP OAuth MCP server -> starts in NeedsAuth (still mounted).
  let assert Ok(added) =
    mcp_registry.add_server(
      mcp,
      mcp_registry.AddParams(
        name: "ha",
        enabled: True,
        transport: mcp_registry.AddHttp(
          url: mcp_url,
          headers: dict.new(),
          auth_mode: mcp_registry.OAuth,
          oauth: None,
        ),
        timeout_ms: Some(5000),
      ),
    )
  added.status |> should.equal(mcp_registry.NeedsAuth)

  // Calling a tool while NeedsAuth returns an honest re-authorization error.
  let assert Error(needs_auth_err) =
    call_mcp_tool(
      mcp,
      "ha",
      "turn_on_light",
      "{\"entity_id\":\"light.kitchen\"}",
    )
  string.contains(needs_auth_err, "requires OAuth re-authorization")
  |> should.be_true

  // 2. 401 discovery -> CIMD/PKCE browser callback -> Running with tools.
  complete_browser_oauth_roundtrip(
    nexus_port,
    admin_cookie,
    mock,
    mcp_url,
    "auth-code-1",
  )

  let assert Ok(connected_info) = mcp_registry.get_server(mcp, "ha")
  connected_info.status |> should.equal(mcp_registry.Running)
  list.map(connected_info.tools, fn(t) { t.name })
  |> should.equal(["turn_on_light"])

  // 3. Tool call succeeds using initial access token (tok_v1).
  call_mcp_tool(mcp, "ha", "turn_on_light", "{\"entity_id\":\"light.kitchen\"}")
  |> should.equal(Ok("turned on light.kitchen via tok_v1"))

  // 4. Short-lived token expiry + automatic proactive refresh -> rotates to tok_v2.
  //    Keep tok_v1 valid on the mock server so only proactive refresh (not
  //    reactive 401 retry) can produce tok_v2 with refresh_count == 1.
  //    Advance clock into the proactive refresh leeway window (expires_in = 120s, leeway = 60s).
  process.send(clock, SetNow(base_now + 90))

  call_mcp_tool(mcp, "ha", "turn_on_light", "{\"entity_id\":\"light.kitchen\"}")
  |> should.equal(Ok("turned on light.kitchen via tok_v2"))
  actor.call(mock, 2000, GetRefreshCount) |> should.equal(1)

  // 5. Revoked refresh token + rejected access token -> transitions to NeedsAuth.
  let Nil = actor.call(mock, 2000, RevokeAllTokens)
  let assert Error(_revoked_err) =
    call_mcp_tool(
      mcp,
      "ha",
      "turn_on_light",
      "{\"entity_id\":\"light.kitchen\"}",
    )

  // Wait briefly for the async OAuthNeedsAuth notification from oauth_manager.
  let assert Ok(after_revoke) =
    wait_for_status(mcp, "ha", mcp_registry.NeedsAuth, 80)
  after_revoke.status |> should.equal(mcp_registry.NeedsAuth)
  case after_revoke.transport {
    mcp_registry.HttpInfo(oauth: Some(info), ..) ->
      info.connected |> should.equal(False)
    _ -> should.fail()
  }

  // 6. Reconnect via browser OAuth round-trip -> Running again with tok_v3.
  complete_browser_oauth_roundtrip(
    nexus_port,
    admin_cookie,
    mock,
    mcp_url,
    "auth-code-2",
  )

  let assert Ok(reconnected) = mcp_registry.get_server(mcp, "ha")
  reconnected.status |> should.equal(mcp_registry.Running)
  call_mcp_tool(mcp, "ha", "turn_on_light", "{\"entity_id\":\"light.kitchen\"}")
  |> should.equal(Ok("turned on light.kitchen via tok_v3"))
}

fn wait_for_status(
  mcp: Subject(mcp_registry.Msg),
  name: String,
  expected: mcp_registry.ServerStatus,
  attempts: Int,
) -> Result(mcp_registry.McpServerInfo, String) {
  case mcp_registry.get_server(mcp, name) {
    Ok(info) if info.status == expected -> Ok(info)
    Ok(_) if attempts > 0 -> {
      process.sleep(25)
      wait_for_status(mcp, name, expected, attempts - 1)
    }
    Ok(info) -> Error("unexpected status: " <> string.inspect(info.status))
    Error(err) -> Error(mcp_registry.describe(err))
  }
}
