//// The `searxng` plugin: SearxNG-backed web search (`searxng__search`).
////
//// Compiled into the release and enabled by `NEXUS_PLUGINS=searxng` alongside
//// `NEXUS_SEARXNG_BASE_URL` (and optional `NEXUS_SEARXNG_TOKEN`). The base
//// URL and bearer token come from admin config (not model-controlled), so no
//// SSRF guard is needed here — but the token is only ever placed in the
//// Authorization header: it must never appear in result content or error
//// strings.

import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri
import nexus/tools/net
import nexus/tools/tool_provider

/// Concise human-facing title for the bot-configuration UI (issue #162).
/// Never sent in the LLM request envelope.
pub const title = "Search the web via SearxNG"

const description =
  "Search the web and return the top results (title, "
  <> "url, snippet). Use for current information instead of guessing."

const parameters =
  "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":"
  <> "\"string\",\"description\":\"The search query\"}},\"required\":"
  <> "[\"query\"]}"

/// Results kept per call, and the byte cap on the SearxNG response body
/// (defensive; the JSON API returns small payloads).
const max_results = 5

const searxng_max_bytes = 200_000

fn tool_defs() -> List(tool_provider.ToolDef) {
  [
    tool_provider.ToolDef(
      name: "search",
      title: Some(title),
      description: description,
      parameters_json: parameters,
    ),
  ]
}

/// Static declaration for DB-backed plugin configuration and Settings UI.
pub fn definition() -> tool_provider.PluginDefinition {
  tool_provider.PluginDefinition(
    name: "searxng",
    title: "SearxNG",
    description: "Web search via a self-hosted SearxNG instance.",
    config_schema: [
      tool_provider.ConfigField(
        key: "base_url",
        label: "Base URL",
        description: "Base URL of your SearxNG instance (e.g. http://localhost:8080).",
        kind: tool_provider.UrlField,
        required: True,
        default: None,
      ),
      tool_provider.ConfigField(
        key: "token",
        label: "Bearer Token",
        description: "Optional bearer token sent in the Authorization header.",
        kind: tool_provider.SecretField,
        required: False,
        default: None,
      ),
    ],
    tools: tool_defs(),
    build: build_from_config,
  )
}

fn build_from_config(
  ctx: tool_provider.BuildContext,
  cfg: tool_provider.ResolvedConfig,
) -> Result(tool_provider.Plugin, String) {
  let base_url =
    dict.get(cfg.settings, "base_url")
    |> result.unwrap("")
    |> string.trim
  case base_url {
    "" -> Error("base_url is required")
    url -> {
      use _ <- result.try(
        net.validate_url(url, True)
        |> result.map_error(fn(reason) { "invalid base_url: " <> reason }),
      )
      let token = case dict.get(cfg.secrets, "token") {
        Ok(raw) ->
          case string.trim(raw) {
            "" -> None
            trimmed -> Some(trimmed)
          }
        Error(Nil) -> None
      }
      Ok(plugin(url, token, ctx.http_fetch_timeout_ms))
    }
  }
}

pub fn plugin(
  base_url: String,
  token: Option(String),
  timeout_ms: Int,
) -> tool_provider.Plugin {
  let execute = run(base_url, token, timeout_ms)
  tool_provider.Plugin(
    name: "searxng",
    tools: tool_defs(),
    call: fn(tool, arguments) {
      case tool {
        "search" -> execute(arguments)
        // Unreachable through the catalog (the spec executor is bound to a
        // validated ToolDef); honest refusal if a caller bypasses it.
        other -> Error("unknown plugin tool: " <> other)
      }
    },
    // No override: the config default (`plugin_timeout_ms`) governs.
    timeout_ms: None,
  )
}

pub fn run(
  base_url: String,
  token: Option(String),
  timeout_ms: Int,
) -> fn(String) -> Result(String, String) {
  fn(arguments: String) {
    use query <- result.try(parse_query(arguments))
    use response <- result.try(request(base_url, token, query, timeout_ms))
    use results <- result.try(parse_results(response.body))
    Ok(render(results))
  }
}

fn request(
  base_url: String,
  token: Option(String),
  query: String,
  timeout_ms: Int,
) -> Result(net.FetchResponse, String) {
  let url =
    trim_slashes(base_url) <> "/search?format=json&q=" <> percent_encode(query)
  // The token rides only in this header; error strings below carry the
  // status/transport reason, never headers or credentials.
  let headers = case token {
    Some(value) -> [#("authorization", "Bearer " <> value)]
    None -> []
  }
  // No SSRF guard: the base URL is admin configuration, and tests point it
  // at loopback services by design.
  case net.fetch(url, headers, searxng_max_bytes, timeout_ms, True, 2) {
    Ok(response) ->
      case response.status {
        200 -> Ok(response)
        status ->
          Error("search backend returned status " <> int.to_string(status))
      }
    // Only the failure reason, which cannot contain the header value.
    Error(reason) -> Error("search failed: " <> reason)
  }
}

type SearchHit {
  SearchHit(title: String, url: String, snippet: String)
}

fn parse_results(body: String) -> Result(List(SearchHit), String) {
  let hit = {
    use title <- decode.optional_field("title", "", decode.string)
    use url <- decode.optional_field("url", "", decode.string)
    use content <- decode.optional_field("content", "", decode.string)
    decode.success(SearchHit(title, url, content))
  }
  let decoder = {
    use results <- decode.field("results", decode.list(hit))
    decode.success(results)
  }
  case json.parse(body, decoder) {
    Ok(results) -> Ok(results |> list.take(max_results))
    Error(_) -> Error("search backend returned unparseable results")
  }
}

fn render(results: List(SearchHit)) -> String {
  json.array(results, fn(hit: SearchHit) {
    json.object([
      #("title", json.string(hit.title)),
      #("url", json.string(hit.url)),
      #("snippet", json.string(hit.snippet)),
    ])
  })
  |> json.to_string
}

fn parse_query(arguments: String) -> Result(String, String) {
  let decoder = {
    use query <- decode.field("query", decode.string)
    decode.success(query)
  }
  case json.parse(arguments, decoder) {
    Ok(query) -> Ok(query)
    Error(_) -> Error("arguments must be JSON with a string \"query\" field")
  }
}

fn percent_encode(text: String) -> String {
  text
  |> uri.percent_encode
}

fn trim_slashes(text: String) -> String {
  case string.ends_with(text, "/") {
    True -> trim_slashes(string.drop_end(text, 1))
    False -> text
  }
}
