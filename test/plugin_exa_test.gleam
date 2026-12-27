//// `exa` plugin tests against a controlled fake Exa API (mist on
//// loopback). The base URL is admin config, so the loopback target is by
//// design; the API key must never leak into results or error strings.

import gleam/bytes_tree
import gleam/dict
import gleam/erlang/process
import gleam/http
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/option.{None, Some}
import gleam/otp/factory_supervisor
import gleam/string
import gleeunit/should
import mist
import nexus/config.{type Config}
import nexus/tools
import nexus/tools/plugin_exa
import nexus/tools/plugin_registry
import nexus/tools/tool_provider
import store_mock

const port = 18_061

const token = "super-secret-exa-key"

/// The controlled Exa stand-in: POST /search serves results JSON in the
/// real Exa shape (`title`, `url`, `highlights` array), /boom/search fails
/// with 500, /echo-auth echoes whether the x-api-key header arrived.
fn handler(req: Request(mist.Connection)) -> Response(mist.ResponseData) {
  let authorized = case request.get_header(req, "x-api-key") {
    Ok(t) if t == token -> True
    _ -> False
  }
  // Exa requires `Content-Type: application/json` on the bodied POST; a
  // missing header is a 400 there, so the fake enforces it too.
  let json_content_type = case request.get_header(req, "content-type") {
    Ok(ct) -> string.starts_with(string.lowercase(ct), "application/json")
    Error(Nil) -> False
  }
  case req.method, req.path {
    http.Post, "/search" ->
      case authorized, json_content_type {
        True, True ->
          respond(
            200,
            "{\"results\":[{\"title\":\"Gleam\",\"url\":\"https://gleam.run\","
              <> "\"highlights\":[\"A language on the BEAM\"]},"
              <> "{\"title\":\"Extra\",\"url\":\"https://example.invalid/x\","
              <> "\"text\":\"tail\"}]}",
          )
        True, False -> respond(400, "{\"error\":\"content-type required\"}")
        False, _ -> respond(401, "{\"error\":\"unauthorized\"}")
      }
    http.Post, "/boom/search" -> respond(500, "internal error")
    _, "/echo-auth" ->
      case request.get_header(req, "x-api-key") {
        Ok(_) -> respond(200, "{\"authorized\":true}")
        Error(Nil) -> respond(200, "{\"authorized\":false}")
      }
    _, _ -> respond(404, "not found")
  }
}

fn respond(status: Int, body: String) -> Response(mist.ResponseData) {
  response.new(status)
  |> response.set_header("content-type", "application/json")
  |> response.set_body(mist.Bytes(bytes_tree.from_string(body)))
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

fn start_plugin_registry() -> process.Subject(plugin_registry.Msg) {
  let mock = store_mock.start()
  let factory_name = process.new_name("exa_test_factory")
  let assert Ok(_) =
    factory_supervisor.start(plugin_registry.factory_builder(factory_name))
  let assert Ok(started) =
    plugin_registry.start(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      store_mock.seam(mock),
      process.new_name("exa_test_registry"),
      fn(_) { Nil },
    )
  started.data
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
  let run = plugin_exa.run(base(port), token, 2000)
  let assert Ok(content) = run("{\"query\":\"gleam\"}")
  should.be_true(string.contains(content, "\"title\":\"Gleam\""))
  should.be_true(string.contains(content, "gleam.run"))
  should.be_true(string.contains(
    content,
    "\"snippet\":\"A language on the BEAM\"",
  ))

  // Missing/absent token: the fake refuses, and the error carries only the
  // status — never the key or the URL with credentials.
  let run_no_auth = plugin_exa.run(base(port), "", 2000)
  let assert Error(reason) = run_no_auth("{\"query\":\"gleam\"}")
  should.be_true(string.contains(reason, "401"))
  should.be_false(string.contains(reason, token))

  // Backend failures surface as tool errors without the key. The plugin
  // always appends `/search`, so the fake serves the 500 at /boom/search.
  let run_boom = plugin_exa.run(base(port) <> "/boom", token, 2000)
  let assert Error(boom) = run_boom("{\"query\":\"gleam\"}")
  should.be_false(string.contains(boom, token))

  // A query with spaces and an ampersand rides the JSON body untouched.
  let assert Ok(encoded_query) =
    run("{\"query\":\"gleam & elixir on the beam\"}")
  should.be_true(string.contains(encoded_query, "\"title\""))

  // Multiple trailing slashes on the base URL are all stripped.
  let run_slashes = plugin_exa.run(base(port) <> "///", token, 2000)
  let assert Ok(slash_content) = run_slashes("{\"query\":\"gleam\"}")
  should.be_true(string.contains(slash_content, "\"title\":\"Gleam\""))

  // Malformed arguments are a tool error.
  let assert Error(bad) = run("not json")
  should.be_true(string.contains(bad, "query"))
}

pub fn boot_mounts_exa_search_and_executes_test() {
  let boot_port = port + 1
  start_service(boot_port)

  let reg = start_plugin_registry()
  let assert Ok(info) =
    plugin_registry.configure(
      reg,
      "exa",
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
    dict.get(table, "exa__search")
  should.equal(title, Some(plugin_exa.title))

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

pub fn boot_refuses_exa_without_token_test() {
  let reg = start_plugin_registry()
  let assert Error(plugin_registry.ValidationError(reason)) =
    plugin_registry.configure(
      reg,
      "exa",
      plugin_registry.ConfigureParams(
        enabled: True,
        settings: dict.new(),
        secret_updates: dict.new(),
        clear_secrets: [],
      ),
    )
  should.be_true(string.contains(reason, "API Key"))
}
