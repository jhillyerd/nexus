//// `searxng` plugin tests against a controlled fake SearxNG (mist on
//// loopback). The base URL is admin config, so the loopback target is by
//// design; the token must never leak into results or error strings.

import gleam/bytes_tree
import gleam/dict
import gleam/erlang/process
import gleam/http.{Get}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/otp/factory_supervisor
import gleam/string
import gleeunit/should
import glopenai/chat
import mist
import nexus/config.{type Config}
import nexus/tools
import nexus/tools/plugin_registry
import nexus/tools/plugin_searxng
import nexus/tools/tool_provider
import store_mock

const port = 18_051

const token = "super-secret-searxng-token"

/// The controlled SearxNG stand-in: /search serves results JSON, /boom
/// fails with 500, and /echo-auth echoes whether the bearer token arrived.
fn handler(req: Request(mist.Connection)) -> Response(mist.ResponseData) {
  let #(path, query) = split(req)
  let authorized = case request.get_header(req, "authorization") {
    Ok("Bearer " <> t) if t == token -> True
    _ -> False
  }
  let q_gleam = case query {
    Some(q) -> string.contains(q, "q=gleam")
    None -> False
  }
  case path, req.method {
    "/search", Get ->
      case authorized, q_gleam {
        True, True ->
          respond(
            200,
            "{\"results\":[{\"title\":\"Gleam\",\"url\":\"https://gleam.run\","
              <> "\"content\":\"A language on the BEAM\"},{\"title\":\"Extra\","
              <> "\"url\":\"https://example.invalid/x\",\"content\":\"tail\"}]}",
          )
        True, _ ->
          respond(
            200,
            "{\"results\":[{\"title\":\"Other\",\"url\":\"u\",\"content\":\"c\"}]}",
          )
        False, _ -> respond(401, "{\"error\":\"unauthorized\"}")
      }
    "/boom", Get -> respond(500, "internal error")
    _, _ -> respond(404, "not found")
  }
}

fn respond(status: Int, body: String) -> Response(mist.ResponseData) {
  response.new(status)
  |> response.set_header("content-type", "application/json")
  |> response.set_body(mist.Bytes(bytes_tree.from_string(body)))
}

fn split(req: Request(mist.Connection)) -> #(String, Option(String)) {
  let parsed = request.to_uri(req)
  #(parsed.path, parsed.query)
}

fn start_service(listen_port: Int) -> Nil {
  let assert Ok(_) =
    mist.new(handler)
    |> mist.bind("127.0.0.1")
    |> mist.port(listen_port)
    |> mist.start
  process.sleep(100)
}

fn base(listen_port: Int) -> String {
  "http://127.0.0.1:" <> int.to_string(listen_port)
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

pub fn adapter_roundtrips_test() {
  start_service(port)

  // Authenticated happy path: top results parsed and re-rendered.
  let run = plugin_searxng.run(base(port), Some(token), 2000)
  let assert Ok(content) = run("{\"query\":\"gleam\"}")
  should.be_true(string.contains(content, "\"title\":\"Gleam\""))
  should.be_true(string.contains(content, "gleam.run"))
  should.be_true(string.contains(content, "\"snippet\""))

  // Missing/absent token: the fake refuses, and the error carries only the
  // status — never the token or the URL with credentials.
  let run_no_auth = plugin_searxng.run(base(port), None, 2000)
  let assert Error(reason) = run_no_auth("{\"query\":\"gleam\"}")
  should.be_true(string.contains(reason, "401"))
  should.be_false(string.contains(reason, token))

  // Backend failures surface as tool errors without the token.
  let run_boom = plugin_searxng.run(base(port) <> "/boom", Some(token), 2000)
  let assert Error(boom) = run_boom("{\"query\":\"gleam\"}")
  should.be_false(string.contains(boom, token))

  // A query with spaces and an ampersand is percent-encoded whole.
  let assert Ok(encoded_query) =
    run("{\"query\":\"gleam & elixir on the beam\"}")
  should.be_true(string.contains(encoded_query, "\"title\""))

  // Multiple trailing slashes on the base URL are all stripped.
  let run_slashes = plugin_searxng.run(base(port) <> "///", Some(token), 2000)
  let assert Ok(slash_content) = run_slashes("{\"query\":\"gleam\"}")
  should.be_true(string.contains(slash_content, "\"title\":\"Gleam\""))

  // Malformed arguments are a tool error.
  let assert Error(bad) = run("not json")
  should.be_true(string.contains(bad, "query"))
}

fn start_plugin_registry() -> process.Subject(plugin_registry.Msg) {
  let mock = store_mock.start()
  let factory_name = process.new_name("searxng_test_factory")
  let assert Ok(_) =
    factory_supervisor.start(plugin_registry.factory_builder(factory_name))
  let assert Ok(started) =
    plugin_registry.start(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      store_mock.seam(mock),
      process.new_name("searxng_test_registry"),
      fn(_) { Nil },
    )
  started.data
}

pub fn boot_mounts_searxng_search_and_executes_test() {
  let boot_port = port + 1
  start_service(boot_port)

  let reg = start_plugin_registry()
  let assert Ok(info) =
    plugin_registry.configure(
      reg,
      "searxng",
      plugin_registry.ConfigureParams(
        enabled: True,
        settings: dict.from_list([#("base_url", base(boot_port))]),
        secret_updates: dict.from_list([#("token", token)]),
        clear_secrets: [],
      ),
    )
  info.status |> should.equal(plugin_registry.Running)

  let table = plugin_registry.provider_table(reg)
  let assert Ok(tools.ProviderTool(title: title, spec: spec)) =
    dict.get(table, "searxng__search")
  should.equal(title, Some(plugin_searxng.title))

  let encoded = chat.chat_completion_tool_to_json(spec.tool) |> json.to_string
  should.be_true(string.contains(encoded, "\"name\":\"searxng__search\""))
  should.be_true(string.contains(encoded, "\"query\""))

  let ctx =
    tools.ToolCtx(
      cancel: process.new_subject(),
      delivery: None,
      environment: None,
      call_context: tool_provider.empty_call_context(),
      skills: option.None,
    )
  let assert Ok(content) = spec.run(ctx, "{\"query\":\"gleam\"}")
  should.be_true(string.contains(content, "\"title\":\"Gleam\""))
  should.be_true(string.contains(content, "gleam.run"))
}

pub fn boot_refuses_searxng_without_base_url_test() {
  let reg = start_plugin_registry()
  let assert Error(plugin_registry.ValidationError(reason)) =
    plugin_registry.configure(
      reg,
      "searxng",
      plugin_registry.ConfigureParams(
        enabled: True,
        settings: dict.new(),
        secret_updates: dict.new(),
        clear_secrets: [],
      ),
    )
  should.be_true(string.contains(reason, "Base URL"))
}

pub fn boot_refuses_searxng_with_invalid_base_url_test() {
  let reg = start_plugin_registry()
  let assert Error(plugin_registry.ValidationError(reason)) =
    plugin_registry.configure(
      reg,
      "searxng",
      plugin_registry.ConfigureParams(
        enabled: True,
        settings: dict.from_list([#("base_url", "searx.example")]),
        secret_updates: dict.new(),
        clear_secrets: [],
      ),
    )
  should.be_true(string.contains(reason, "Base URL"))
  should.be_true(string.contains(reason, "scheme"))
}
