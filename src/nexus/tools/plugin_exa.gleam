//// The `exa` plugin: Exa-backed web search (`exa__search`).
////
//// Compiled into the release and configured in Postgres / Settings → Plugins
//// (required encrypted `token` and optional `base_url`). The base URL and
//// the API key come from admin config (not model-controlled), so no SSRF
//// guard relaxation beyond loopback-for-tests is needed — but the token is
//// only ever placed in the `x-api-key` header: it must never appear in
//// result content or error strings.
////
//// Exa is a POST API (`POST <base_url>/search` with a JSON body), so this
//// rides `net.request` directly; the request body is the fixed argument
//// object built below, never model bytes.

import gleam/dict
import gleam/dynamic/decode
import gleam/http
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import nexus/tools/net
import nexus/tools/tool_provider

/// Concise human-facing title for the bot-configuration UI (issue #162).
/// Never sent in the LLM request envelope.
pub const title = "Search the web via Exa"

const description =
  "Search the web through Exa and return the top results (title, "
  <> "url, snippet). Use for current information instead of guessing."

const parameters =
  "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":"
  <> "\"string\",\"description\":\"The search query\"}},\"required\":"
  <> "[\"query\"]}"

/// Results kept per call, and the byte cap on the Exa response body
/// (defensive; the JSON API returns small payloads).
const max_results = 5

const exa_max_bytes = 200_000

// Per-result snippet budget: highlights are LLM-picked excerpts of one
// page and can be long; the tool result stays display-oriented.
const max_snippet_bytes = 2000

/// The fixed base URL: api.exa.ai, overridable in config so the offline
/// test double (loopback) and self-hosted gateways can point at it.
const default_base_url = "https://api.exa.ai"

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
    name: "exa",
    title: "Exa",
    description: "Web search via the Exa API (exa.ai).",
    config_schema: [
      tool_provider.ConfigField(
        key: "base_url",
        label: "Base URL",
        description: "Base URL of the Exa API (e.g. https://api.exa.ai).",
        kind: tool_provider.UrlField,
        required: False,
        default: Some(default_base_url),
      ),
      tool_provider.ConfigField(
        key: "token",
        label: "API Key",
        description: "Exa API key sent in the x-api-key header (dashboard.exa.ai).",
        kind: tool_provider.SecretField,
        required: True,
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
  let base_url = case base_url {
    "" -> default_base_url
    url -> url
  }
  use _ <- result.try(
    net.validate_url(base_url, True)
    |> result.map_error(fn(reason) { "invalid base_url: " <> reason }),
  )
  use token <- result.try(case dict.get(cfg.secrets, "token") {
    Ok(raw) ->
      case string.trim(raw) {
        "" -> Error("token is required")
        trimmed -> Ok(trimmed)
      }
    Error(Nil) -> Error("token is required")
  })
  Ok(plugin(base_url, token, ctx.http_fetch_timeout_ms))
}

pub fn plugin(
  base_url: String,
  token: String,
  timeout_ms: Int,
) -> tool_provider.Plugin {
  let execute = run(base_url, token, timeout_ms)
  tool_provider.Plugin(
    name: "exa",
    tools: tool_defs(),
    call: fn(_ctx, tool, arguments) {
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
  token: String,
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
  token: String,
  query: String,
  timeout_ms: Int,
) -> Result(net.FetchResponse, String) {
  let url = trim_slashes(base_url) <> "/search"
  // The body is a fixed-shape object built from the parsed query — never
  // model-supplied JSON text pasted in, so no injection surface.
  let body =
    json.object([
      #("query", json.string(query)),
      #("type", json.string("auto")),
      #("numResults", json.int(max_results)),
      #("contents", json.object([#("highlights", json.bool(True))])),
    ])
    |> json.to_string
  // The token rides only in this header; error strings below carry the
  // status/transport reason, never headers or credentials. The content-type
  // is required: Exa's API rejects a bodied POST without it with a 400
  // (its docs list Content-Type: application/json on every endpoint).
  let headers = [#("x-api-key", token), #("content-type", "application/json")]
  // No SSRF guard: the base URL is admin configuration, and tests point it
  // at loopback services by design.
  case
    net.request(
      http.Post,
      url,
      headers,
      body,
      exa_max_bytes,
      timeout_ms,
      True,
      2,
    )
  {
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
  // Per the Exa OpenAPI spec (SearchResultOutput): `title`, `url`, and
  // `highlights` — an ARRAY of strings (when contents.highlights is set),
  // else `text` with the full page content. Snippet = the first
  // highlight, falling back to a bounded slice of `text`.
  let hit = {
    use title <- decode.optional_field("title", "", decode.string)
    use url <- decode.optional_field("url", "", decode.string)
    // A missing field yields the plain default; a WRONG-typed field
    // (e.g. `highlights` as an object) accumulates a decode error and
    // surfaces as an unparseable-results tool error.
    use highlights <- decode.optional_field(
      "highlights",
      [],
      decode.list(decode.string),
    )
    use text <- decode.optional_field("text", "", decode.string)
    decode.success(SearchHit(title, url, snippet(highlights, text)))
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

/// First highlight if present, else a bounded prefix of `text`.
fn snippet(highlights: List(String), text: String) -> String {
  case highlights {
    [first, ..] -> string.slice(first, 0, max_snippet_bytes)
    [] ->
      case string.length(text) {
        n if n > max_snippet_bytes ->
          string.slice(text, 0, max_snippet_bytes) <> "…"
        _ -> text
      }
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

fn trim_slashes(text: String) -> String {
  case string.ends_with(text, "/") {
    True -> trim_slashes(string.drop_end(text, 1))
    False -> text
  }
}
