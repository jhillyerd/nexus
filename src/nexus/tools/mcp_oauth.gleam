//// OAuth 2.1 discovery, PKCE, client resolution, and token exchange for
//// remote Streamable HTTP MCP servers (`docs/plans/mcp-oauth.md`, Phase 2).
////
//// Pure sans-I/O codecs + bounded HTTP discovery over an injectable
//// `HttpClient` seam so every discovery, PKCE, client-resolution, token
//// exchange, and SSRF/URL-validation path is 100% offline-testable in
//// `gleam test`.
////
//// Implemented directly on `gleam_crypto`, `gleam_http`, `gleam_json`, and
//// `gleam/uri` (evaluated `flwr_oauth2` 4.0.0: it pulls in `gleam_time` and
//// does not cover MCP-specific RFC 9728 PRM, RFC 8707 `resource`, RFC 7591
//// DCR, or CIMD client resolution).
////
//// Security invariants:
//// - Every discovered or caller-supplied OAuth URL must pass
////   `validate_oauth_url`: `https://`, or `http://` ONLY with loopback IP
////   literals (`127.0.0.0/8` or `::1`), no embedded userinfo, no fragment,
////   no control characters.
//// - Every HTTP response body is capped at `max_response_bytes` (64 KiB),
////   both while streaming in `default_http_client` and when validating
////   responses from an injected `HttpClient`.
//// - Production HTTP calls never auto-follow redirects.
//// - PKCE `S256` is mandatory; servers that advertise
////   `code_challenge_methods_supported` without `"S256"` are rejected.
//// - When a manual or DCR-issued `client_secret` is present, token exchanges
////   authenticate via `client_secret_post`; public CIMD clients use
////   `token_endpoint_auth_method: "none"` + PKCE.

import gleam/bit_array
import gleam/bytes_tree.{type BytesTree}
import gleam/crypto
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http.{type Method, Get, Post}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri
import nexus/llm/hackney
import nexus/support/timing
import nexus/tools/net

/// Maximum response body size accepted from discovery, DCR, and token
/// endpoints (64 KiB).
pub const max_response_bytes = 65_536

/// Default per-request HTTP timeout for discovery and token exchanges (15 s).
pub const default_timeout_ms = 15_000

/// Public Client ID Metadata Document path served by nexus (P4).
pub const cimd_path = "/oauth/client.json"

/// OAuth browser callback path served by nexus (P4).
pub const callback_path = "/mcp/oauth/callback"

/// Default client name advertised in CIMD and Dynamic Client Registration.
pub const default_client_name = "nexus"

// ---------------------------------------------------------------------------
// Injectable HTTP client seam
// ---------------------------------------------------------------------------

/// One outbound HTTP request issued by OAuth discovery or token exchange.
pub type HttpRequest {
  HttpRequest(
    method: Method,
    url: String,
    headers: List(#(String, String)),
    body: String,
    timeout_ms: Int,
  )
}

/// One buffered HTTP response returned by `HttpClient`.
pub type HttpResponse {
  HttpResponse(status: Int, headers: List(#(String, String)), body: String)
}

/// Swappable HTTP client seam. Production uses `default_http_client()`
/// (hackney pull-paced streaming with a 64 KiB cap and no redirects);
/// offline tests inject a scripted closure with zero network I/O.
pub type HttpClient =
  fn(HttpRequest) -> Result(HttpResponse, String)

// ---------------------------------------------------------------------------
// Domain types
// ---------------------------------------------------------------------------

/// PKCE `S256` verifier + challenge pair (RFC 7636).
pub type Pkce {
  Pkce(code_verifier: String, code_challenge: String)
}

/// RFC 9728 Protected Resource Metadata.
pub type ProtectedResourceMetadata {
  ProtectedResourceMetadata(
    resource: Option(String),
    authorization_servers: List(String),
    scopes_supported: List(String),
  )
}

/// RFC 8414 Authorization Server Metadata.
pub type AuthorizationServerMetadata {
  AuthorizationServerMetadata(
    issuer: Option(String),
    authorization_endpoint: String,
    token_endpoint: String,
    registration_endpoint: Option(String),
    code_challenge_methods_supported: Option(List(String)),
    client_id_metadata_document_supported: Option(Bool),
    scopes_supported: List(String),
  )
}

/// How the OAuth client identity was obtained.
pub type ClientSource {
  /// Operator-supplied `client_id` (and optional `client_secret`).
  ManualClient
  /// Nexus's public Client ID Metadata Document URL (`<origin>/oauth/client.json`).
  CimdClient
  /// Dynamically registered via RFC 7591 `registration_endpoint`.
  DcrClient
}

/// Resolved OAuth client credentials.
pub type ResolvedClient {
  ResolvedClient(
    client_id: String,
    client_secret: Option(String),
    source: ClientSource,
  )
}

/// Optional manual client overrides configured on an MCP server.
pub type ManualClientConfig {
  ManualClientConfig(
    client_id: Option(String),
    client_secret: Option(String),
    scopes: String,
  )
}

/// Full result of MCP OAuth discovery + client resolution.
pub type DiscoveryResult {
  DiscoveryResult(
    resource: String,
    authorization_endpoint: String,
    token_endpoint: String,
    registration_endpoint: Option(String),
    client: ResolvedClient,
    scopes: String,
  )
}

/// Decoded OAuth 2.1 token endpoint response (authorization_code or refresh_token).
pub type TokenResponse {
  TokenResponse(
    access_token: String,
    token_type: String,
    expires_in: Option(Int),
    refresh_token: Option(String),
    scope: Option(String),
  )
}

/// Structured OAuth 2.1 error so callers (e.g. `mcp_registry` refresh) can
/// distinguish `invalid_grant` (`NeedsAuth`) from transient transport errors.
pub type OAuthError {
  InvalidUrl(url: String, reason: String)
  TransportError(reason: String)
  ResponseTooLarge(max_bytes: Int)
  HttpError(status: Int, body_snippet: String)
  InvalidGrant(description: String)
  OAuthServerError(error: String, description: Option(String), status: Int)
  InvalidMetadata(reason: String)
  InvalidResponse(reason: String)
  UnsupportedServer(reason: String)
}

/// Format an `OAuthError` into a concise human-readable message.
pub fn error_to_string(err: OAuthError) -> String {
  case err {
    InvalidUrl(url, reason) -> "invalid OAuth URL (" <> url <> "): " <> reason
    TransportError(reason) -> "OAuth HTTP error: " <> reason
    ResponseTooLarge(max_bytes) ->
      "OAuth response exceeded " <> int.to_string(max_bytes) <> " byte limit"
    HttpError(status, snippet) ->
      case snippet {
        "" -> "OAuth HTTP " <> int.to_string(status)
        _ -> "OAuth HTTP " <> int.to_string(status) <> ": " <> snippet
      }
    InvalidGrant(description) ->
      case description {
        "" -> "OAuth grant rejected (invalid_grant)"
        _ -> "OAuth grant rejected (invalid_grant): " <> description
      }
    OAuthServerError(code, description, status) ->
      case description {
        Some(desc) if desc != "" ->
          "OAuth error "
          <> code
          <> " (HTTP "
          <> int.to_string(status)
          <> "): "
          <> desc
        _ -> "OAuth error " <> code <> " (HTTP " <> int.to_string(status) <> ")"
      }
    InvalidMetadata(reason) -> "invalid OAuth metadata: " <> reason
    InvalidResponse(reason) -> "invalid OAuth response: " <> reason
    UnsupportedServer(reason) -> "unsupported OAuth server: " <> reason
  }
}

// ---------------------------------------------------------------------------
// URL validation & origin helpers
// ---------------------------------------------------------------------------

/// Validate an OAuth URL (MCP endpoint, discovered `resource_metadata`,
/// `authorization_endpoint`, `token_endpoint`, `registration_endpoint`, or
/// nexus public origin).
///
/// Extends `net.validate_url`:
/// - Rejects control characters / raw whitespace and URL fragments.
/// - Rejects embedded userinfo (`user:pass@host`) and non-HTTP(S) schemes.
/// - Allows `https://` for any valid host.
/// - Allows `http://` ONLY for loopback IP literals (`127.0.0.0/8` or `::1`)
///   — never hostnames (including `localhost`) or non-loopback private/link-local
///   addresses.
pub fn validate_oauth_url(url: String) -> Result(String, OAuthError) {
  case has_forbidden_url_chars(url) {
    True -> Error(InvalidUrl(url, "URL contains whitespace or control chars"))
    False ->
      case net.validate_url(url, True) {
        Error(reason) -> Error(InvalidUrl(url, reason))
        Ok(_) ->
          case uri.parse(url) {
            Error(Nil) -> Error(InvalidUrl(url, "invalid URL"))
            Ok(parsed) ->
              case parsed.fragment {
                Some(_) -> Error(InvalidUrl(url, "URL fragment is not allowed"))
                None ->
                  case parsed.scheme, parsed.host {
                    Some("https"), Some(_) -> Ok(url)
                    Some("http"), Some(host) ->
                      case is_loopback_ip_literal(host) {
                        True -> Ok(url)
                        False ->
                          Error(InvalidUrl(
                            url,
                            "http:// is only allowed for loopback IP literals (127.0.0.0/8 or ::1)",
                          ))
                      }
                    _, _ -> Error(InvalidUrl(url, "invalid scheme or host"))
                  }
              }
          }
      }
  }
}

/// True when `host` is a strict IPv4 loopback literal (`127.0.0.0/8`) or IPv6
/// loopback literal (`::1` / `[::1]`).
pub fn is_loopback_ip_literal(host: String) -> Bool {
  let clean = string.lowercase(host)
  case clean {
    "::1" | "[::1]" -> True
    _ -> is_ipv4_loopback_literal(clean)
  }
}

fn is_ipv4_loopback_literal(host: String) -> Bool {
  case string.split(host, ".") {
    [a, b, c, d] ->
      case parse_octet(a), parse_octet(b), parse_octet(c), parse_octet(d) {
        Ok(127), Ok(_), Ok(_), Ok(_) -> True
        _, _, _, _ -> False
      }
    _ -> False
  }
}

fn parse_octet(part: String) -> Result(Int, Nil) {
  case string.is_empty(part) || !is_all_ascii_digits(part) {
    True -> Error(Nil)
    False ->
      case int.parse(part) {
        Ok(n) if n >= 0 && n <= 255 -> Ok(n)
        _ -> Error(Nil)
      }
  }
}

fn is_all_ascii_digits(s: String) -> Bool {
  string.to_utf_codepoints(s)
  |> list.all(fn(cp) {
    let n = string.utf_codepoint_to_int(cp)
    n >= 48 && n <= 57
  })
}

fn has_forbidden_url_chars(s: String) -> Bool {
  string.is_empty(s)
  || string.to_utf_codepoints(s)
  |> list.any(fn(cp) {
    let n = string.utf_codepoint_to_int(cp)
    n <= 32 || n == 127
  })
}

/// Normalize a nexus public origin (validate + reject query + strip trailing `/`).
pub fn normalize_origin(origin: String) -> Result(String, OAuthError) {
  let trimmed = strip_trailing_slashes(string.trim(origin))
  use _ <- result.try(validate_oauth_url(trimmed))
  use parsed <- result.try(
    uri.parse(trimmed)
    |> result.replace_error(InvalidUrl(origin, "invalid URL")),
  )
  case parsed.query {
    Some(_) ->
      Error(InvalidUrl(origin, "origin must not include a query string"))
    None -> Ok(trimmed)
  }
}

/// Nexus's public Client ID Metadata Document URL (`<origin>/oauth/client.json`).
pub fn cimd_client_id(nexus_origin: String) -> Result(String, OAuthError) {
  use base <- result.try(normalize_origin(nexus_origin))
  Ok(base <> cimd_path)
}

/// Nexus's OAuth callback redirect URI (`<origin>/mcp/oauth/callback`).
pub fn redirect_uri(nexus_origin: String) -> Result(String, OAuthError) {
  use base <- result.try(normalize_origin(nexus_origin))
  Ok(base <> callback_path)
}

/// Build the public Client ID Metadata Document JSON served at
/// `GET /oauth/client.json` (MCP 2025-11-25 / Home Assistant IndieAuth).
pub fn cimd_document(nexus_origin: String) -> Result(String, OAuthError) {
  use client_id <- result.try(cimd_client_id(nexus_origin))
  use callback <- result.try(redirect_uri(nexus_origin))
  Ok(
    json.object([
      #("client_id", json.string(client_id)),
      #("client_name", json.string(default_client_name)),
      #("redirect_uris", json.array([callback], json.string)),
      #(
        "grant_types",
        json.array(["authorization_code", "refresh_token"], json.string),
      ),
      #("response_types", json.array(["code"], json.string)),
      #("token_endpoint_auth_method", json.string("none")),
    ])
    |> json.to_string,
  )
}

// ---------------------------------------------------------------------------
// PKCE (RFC 7636) & state generation
// ---------------------------------------------------------------------------

/// Generate a fresh PKCE `S256` verifier (32 random bytes, base64url no-pad)
/// and its corresponding SHA-256 challenge.
pub fn generate_pkce() -> Pkce {
  let verifier =
    crypto.strong_random_bytes(32)
    |> bit_array.base64_url_encode(False)
  Pkce(code_verifier: verifier, code_challenge: pkce_s256_challenge(verifier))
}

/// Compute the RFC 7636 `S256` code challenge (`BASE64URL(SHA256(verifier))`,
/// unpadded) for a given `code_verifier`.
pub fn pkce_s256_challenge(code_verifier: String) -> String {
  crypto.hash(crypto.Sha256, <<code_verifier:utf8>>)
  |> bit_array.base64_url_encode(False)
}

/// Generate a cryptographically random URL-safe OAuth `state` parameter
/// (32 random bytes, base64url unpadded).
pub fn generate_state() -> String {
  crypto.strong_random_bytes(32)
  |> bit_array.base64_url_encode(False)
}

// ---------------------------------------------------------------------------
// Authorization URL builder
// ---------------------------------------------------------------------------

/// Build the OAuth 2.1 authorization redirect URL with PKCE `S256` and
/// RFC 8707 `resource` indicator.
pub fn build_authorization_url(
  authorization_endpoint authorization_endpoint: String,
  client_id client_id: String,
  redirect_uri redirect_uri: String,
  state state: String,
  code_challenge code_challenge: String,
  resource resource: String,
  scopes scopes: String,
) -> Result(String, OAuthError) {
  use _ <- result.try(validate_oauth_url(authorization_endpoint))
  use _ <- result.try(validate_oauth_url(redirect_uri))
  use parsed <- result.try(
    uri.parse(authorization_endpoint)
    |> result.replace_error(InvalidUrl(authorization_endpoint, "invalid URL")),
  )
  use existing <- result.try(case parsed.query {
    Some(q) ->
      uri.parse_query(q)
      |> result.replace_error(InvalidUrl(
        authorization_endpoint,
        "unparsable query string",
      ))
      |> result.map(fn(params) {
        let owned = [
          "response_type", "client_id", "redirect_uri", "state",
          "code_challenge", "code_challenge_method", "resource", "scope",
        ]
        list.filter(params, fn(kv) { !list.contains(owned, kv.0) })
      })
    None -> Ok([])
  })
  let base_params = [
    #("response_type", "code"),
    #("client_id", client_id),
    #("redirect_uri", redirect_uri),
    #("state", state),
    #("code_challenge", code_challenge),
    #("code_challenge_method", "S256"),
  ]
  let with_resource = case string.trim(resource) {
    "" -> base_params
    r -> list.append(base_params, [#("resource", r)])
  }
  let with_scopes = case string.trim(scopes) {
    "" -> with_resource
    s -> list.append(with_resource, [#("scope", s)])
  }
  let all_params = list.append(existing, with_scopes)
  let updated = uri.Uri(..parsed, query: Some(uri.query_to_string(all_params)))
  Ok(uri.to_string(updated))
}

// ---------------------------------------------------------------------------
// WWW-Authenticate header parsing (RFC 7235 / RFC 9728)
// ---------------------------------------------------------------------------

/// Extract the `resource_metadata` URL from one or more `WWW-Authenticate`
/// response headers (case-insensitive `Bearer` challenge).
pub fn parse_www_authenticate_resource_metadata(
  headers: List(#(String, String)),
) -> Option(String) {
  parse_bearer_param_from_headers(headers, "resource_metadata")
}

/// Extract the `scope` parameter from one or more `WWW-Authenticate` response
/// headers (case-insensitive `Bearer` challenge).
pub fn parse_www_authenticate_scope(
  headers: List(#(String, String)),
) -> Option(String) {
  parse_bearer_param_from_headers(headers, "scope")
}

fn parse_bearer_param_from_headers(
  headers: List(#(String, String)),
  param_name: String,
) -> Option(String) {
  headers
  |> list.filter(fn(pair) { string.lowercase(pair.0) == "www-authenticate" })
  |> list.find_map(fn(pair) {
    case parse_bearer_params(pair.1) {
      params ->
        list.find_map(params, fn(kv) {
          case kv.0 == param_name && kv.1 != "" {
            True -> Ok(kv.1)
            False -> Error(Nil)
          }
        })
    }
  })
  |> option.from_result
}

/// Parse `key=value` / `key="quoted"` auth-params belonging to any `Bearer`
/// challenge within a `WWW-Authenticate` header value.
pub fn parse_bearer_params(header_value: String) -> List(#(String, String)) {
  collect_bearer_params(header_value, [])
}

fn collect_bearer_params(
  input: String,
  acc: List(#(String, String)),
) -> List(#(String, String)) {
  case find_bearer_challenge_tail(input) {
    None -> list.reverse(acc)
    Some(tail) -> {
      let #(next_acc, rest) = parse_auth_params(tail, acc)
      case rest {
        "" -> list.reverse(next_acc)
        _ -> collect_bearer_params(rest, next_acc)
      }
    }
  }
}

fn find_bearer_challenge_tail(input: String) -> Option(String) {
  let trimmed = string.trim_start(input)
  let lower = string.lowercase(string.slice(trimmed, 0, 8))
  case
    string.starts_with(lower, "bearer ")
    || string.starts_with(lower, "bearer\t")
  {
    True -> Some(string.drop_start(trimmed, 7))
    False ->
      // Skip ahead past any preceding challenge, honouring RFC 7235
      // quoted-string syntax so `, Bearer ...` inside `realm="..."` cannot
      // spoof a Bearer challenge boundary.
      case split_after_unquoted_comma(trimmed, False) {
        Some(rest) -> find_bearer_challenge_tail(rest)
        None -> None
      }
  }
}

fn split_after_unquoted_comma(s: String, in_quotes: Bool) -> Option(String) {
  case string.pop_grapheme(s) {
    Error(Nil) -> None
    Ok(#("\\", rest)) if in_quotes ->
      case string.pop_grapheme(rest) {
        Ok(#(_, after)) -> split_after_unquoted_comma(after, True)
        Error(Nil) -> None
      }
    Ok(#("\"", rest)) -> split_after_unquoted_comma(rest, !in_quotes)
    Ok(#(",", rest)) if !in_quotes -> Some(rest)
    Ok(#(_, rest)) -> split_after_unquoted_comma(rest, in_quotes)
  }
}

fn parse_auth_params(
  input: String,
  acc: List(#(String, String)),
) -> #(List(#(String, String)), String) {
  let trimmed = trim_ws_and_commas(input)
  case trimmed {
    "" -> #(acc, "")
    _ ->
      case take_token(trimmed, "") {
        #("", _) -> #(acc, "")
        #(key, rest) -> {
          let after_key = string.trim_start(rest)
          case string.starts_with(after_key, "=") {
            // No `=` means a new auth scheme challenge started (e.g. `, Basic ...`);
            // hand the remainder back so any subsequent `Bearer` challenge is still scanned.
            False -> #(acc, trimmed)
            True -> {
              let val_start = string.trim_start(string.drop_start(after_key, 1))
              let #(val, remaining) = case string.starts_with(val_start, "\"") {
                True -> take_quoted_string(string.drop_start(val_start, 1), "")
                False -> take_unquoted_value(val_start, "")
              }
              parse_auth_params(remaining, [
                #(string.lowercase(key), val),
                ..acc
              ])
            }
          }
        }
      }
  }
}

fn trim_ws_and_commas(s: String) -> String {
  case string.pop_grapheme(s) {
    Ok(#(" ", rest)) | Ok(#("\t", rest)) | Ok(#(",", rest)) ->
      trim_ws_and_commas(rest)
    _ -> s
  }
}

fn take_token(s: String, acc: String) -> #(String, String) {
  case string.pop_grapheme(s) {
    Ok(#(ch, rest)) ->
      case ch {
        "=" | " " | "\t" | "," | "\"" -> #(acc, s)
        _ -> take_token(rest, acc <> ch)
      }
    Error(Nil) -> #(acc, "")
  }
}

fn take_quoted_string(s: String, acc: String) -> #(String, String) {
  case string.pop_grapheme(s) {
    Ok(#("\\", rest)) ->
      case string.pop_grapheme(rest) {
        Ok(#(escaped, after)) -> take_quoted_string(after, acc <> escaped)
        Error(Nil) -> #(acc, "")
      }
    Ok(#("\"", rest)) -> #(acc, rest)
    Ok(#(ch, rest)) -> take_quoted_string(rest, acc <> ch)
    Error(Nil) -> #(acc, "")
  }
}

fn take_unquoted_value(s: String, acc: String) -> #(String, String) {
  case string.pop_grapheme(s) {
    Ok(#(",", rest)) -> #(acc, rest)
    Ok(#(" ", rest)) | Ok(#("\t", rest)) -> #(acc, rest)
    Ok(#(ch, rest)) -> take_unquoted_value(rest, acc <> ch)
    Error(Nil) -> #(acc, "")
  }
}

// ---------------------------------------------------------------------------
// RFC 9728 & RFC 8414 discovery
// ---------------------------------------------------------------------------

/// Build candidate RFC 9728 Protected Resource Metadata `.well-known` URLs
/// for `mcp_url`: path-inserted first (when `mcp_url` has a non-root path),
/// then root.
pub fn protected_resource_well_known_urls(
  mcp_url: String,
) -> Result(List(String), OAuthError) {
  well_known_urls(mcp_url, "oauth-protected-resource")
}

/// Build candidate RFC 8414 Authorization Server Metadata `.well-known` URLs
/// for `auth_server_url`: path-inserted first (when `auth_server_url` has a
/// non-root path), then root.
pub fn auth_server_well_known_urls(
  auth_server_url: String,
) -> Result(List(String), OAuthError) {
  well_known_urls(auth_server_url, "oauth-authorization-server")
}

fn well_known_urls(
  target_url: String,
  suffix: String,
) -> Result(List(String), OAuthError) {
  use _ <- result.try(validate_oauth_url(target_url))
  use parsed <- result.try(
    uri.parse(target_url)
    |> result.replace_error(InvalidUrl(target_url, "invalid URL")),
  )
  use origin <- result.try(origin_from_parsed(target_url, parsed))
  let root = origin <> "/.well-known/" <> suffix
  let clean_path = strip_trailing_slashes(parsed.path)
  let query_suffix = case suffix == "oauth-protected-resource", parsed.query {
    True, Some(q) if q != "" -> "?" <> q
    _, _ -> ""
  }
  case clean_path, query_suffix {
    "", "" | "/", "" -> Ok([root])
    "", q | "/", q -> Ok([root <> q, root])
    path, q -> {
      let path_with_slash = case string.starts_with(path, "/") {
        True -> path
        False -> "/" <> path
      }
      Ok([root <> path_with_slash <> q, root])
    }
  }
}

/// Extract the `<scheme>://<host>[:<port>]` origin of a validated OAuth URL.
pub fn url_origin(url: String) -> Result(String, OAuthError) {
  use _ <- result.try(validate_oauth_url(url))
  use parsed <- result.try(
    uri.parse(url) |> result.replace_error(InvalidUrl(url, "invalid URL")),
  )
  origin_from_parsed(url, parsed)
}

fn origin_from_parsed(
  raw_url: String,
  parsed: uri.Uri,
) -> Result(String, OAuthError) {
  case parsed.scheme, parsed.host {
    Some(scheme), Some(host) -> {
      let formatted_host = case
        string.contains(host, ":") && !string.starts_with(host, "[")
      {
        True -> "[" <> host <> "]"
        False -> host
      }
      let port_part = case parsed.port {
        Some(port) -> ":" <> int.to_string(port)
        None -> ""
      }
      Ok(scheme <> "://" <> formatted_host <> port_part)
    }
    _, _ -> Error(InvalidUrl(raw_url, "missing scheme or host"))
  }
}

/// Discover RFC 9728 Protected Resource Metadata for `mcp_url`.
///
/// 1. Probes `mcp_url` with an unauthenticated `GET`; if the response carries
///    `WWW-Authenticate: Bearer resource_metadata="..."`, validates and fetches
///    that metadata URL.
/// 2. Otherwise falls back to path-inserted and root
///    `/.well-known/oauth-protected-resource` URLs.
/// 3. If no PRM document is served (`404` / non-200 on well-known fallbacks),
///    returns `Ok(None)` so the caller can default to the MCP URL's origin as
///    the authorization server.
pub fn discover_protected_resource(
  client: HttpClient,
  mcp_url: String,
) -> Result(#(Option(ProtectedResourceMetadata), Option(String)), OAuthError) {
  use _ <- result.try(validate_oauth_url(mcp_url))
  let probe_req =
    HttpRequest(
      method: Get,
      url: mcp_url,
      headers: [#("accept", "application/json, text/event-stream")],
      body: "",
      timeout_ms: default_timeout_ms,
    )
  use #(hint_url, hint_scope) <- result.try(
    case send_bounded(client, probe_req) {
      Ok(resp) if resp.status == 401 ->
        Ok(#(
          parse_www_authenticate_resource_metadata(resp.headers),
          parse_www_authenticate_scope(resp.headers),
        ))
      Error(ResponseTooLarge(_) as err) -> Error(err)
      // A non-401 (e.g. 405 Method Not Allowed on GET) or probe error still
      // allows falling back to `.well-known/oauth-protected-resource`.
      _ -> Ok(#(None, None))
    },
  )

  case hint_url {
    Some(prm_url) -> {
      use _ <- result.try(validate_oauth_url(prm_url))
      use prm <- result.try(fetch_protected_resource_metadata(
        client,
        prm_url,
        mcp_url,
      ))
      Ok(#(Some(prm), hint_scope))
    }
    None -> {
      use candidates <- result.try(protected_resource_well_known_urls(mcp_url))
      use prm_opt <- result.try(fetch_first_prm(client, candidates, mcp_url))
      Ok(#(prm_opt, hint_scope))
    }
  }
}

fn fetch_first_prm(
  client: HttpClient,
  candidates: List(String),
  expected_resource: String,
) -> Result(Option(ProtectedResourceMetadata), OAuthError) {
  case candidates {
    [] -> Ok(None)
    [url, ..rest] -> {
      let req =
        HttpRequest(
          method: Get,
          url: url,
          headers: [#("accept", "application/json")],
          body: "",
          timeout_ms: default_timeout_ms,
        )
      case send_bounded(client, req) {
        Ok(resp) if resp.status == 200 -> {
          use prm <- result.try(decode_protected_resource_metadata(resp.body))
          use _ <- result.try(verify_prm_resource(prm, expected_resource))
          Ok(Some(prm))
        }
        Ok(_) -> fetch_first_prm(client, rest, expected_resource)
        Error(ResponseTooLarge(_) as err) -> Error(err)
        Error(InvalidUrl(_, _) as err) -> Error(err)
        Error(_) -> fetch_first_prm(client, rest, expected_resource)
      }
    }
  }
}

fn fetch_protected_resource_metadata(
  client: HttpClient,
  url: String,
  expected_resource: String,
) -> Result(ProtectedResourceMetadata, OAuthError) {
  use _ <- result.try(validate_oauth_url(url))
  let req =
    HttpRequest(
      method: Get,
      url: url,
      headers: [#("accept", "application/json")],
      body: "",
      timeout_ms: default_timeout_ms,
    )
  use resp <- result.try(send_bounded(client, req))
  case resp.status {
    200 -> {
      use prm <- result.try(decode_protected_resource_metadata(resp.body))
      use _ <- result.try(verify_prm_resource(prm, expected_resource))
      Ok(prm)
    }
    status -> Error(HttpError(status, body_snippet(resp.body)))
  }
}

/// RFC 9728 §3.3: when the PRM document declares a `resource`, it must match
/// the protected resource identifier the client requested.
fn verify_prm_resource(
  prm: ProtectedResourceMetadata,
  expected_resource: String,
) -> Result(Nil, OAuthError) {
  case prm.resource {
    None -> Ok(Nil)
    Some(r) if r == expected_resource -> Ok(Nil)
    Some(other) ->
      Error(InvalidMetadata(
        "RFC 9728 resource mismatch: expected "
        <> expected_resource
        <> ", got "
        <> other,
      ))
  }
}

/// Decode an RFC 9728 Protected Resource Metadata JSON body and validate every
/// advertised `authorization_servers` URL.
pub fn decode_protected_resource_metadata(
  body: String,
) -> Result(ProtectedResourceMetadata, OAuthError) {
  let decoder = {
    use resource <- decode.optional_field(
      "resource",
      None,
      decode.optional(decode.string),
    )
    use auth_servers <- decode.optional_field(
      "authorization_servers",
      [],
      decode.list(decode.string),
    )
    use scopes <- decode.optional_field(
      "scopes_supported",
      [],
      decode.list(decode.string),
    )
    decode.success(ProtectedResourceMetadata(
      resource: non_empty_option(resource),
      authorization_servers: auth_servers,
      scopes_supported: scopes,
    ))
  }
  use prm <- result.try(
    json.parse(body, decoder)
    |> result.map_error(fn(_) {
      InvalidMetadata("invalid RFC 9728 protected resource metadata JSON")
    }),
  )
  use _ <- result.try(validate_all_urls(prm.authorization_servers))
  Ok(prm)
}

/// Discover RFC 8414 Authorization Server Metadata for `auth_server_url`.
pub fn discover_authorization_server(
  client: HttpClient,
  auth_server_url: String,
) -> Result(AuthorizationServerMetadata, OAuthError) {
  use candidates <- result.try(auth_server_well_known_urls(auth_server_url))
  fetch_first_as_metadata(client, candidates, auth_server_url, None)
}

fn fetch_first_as_metadata(
  client: HttpClient,
  candidates: List(String),
  expected_issuer: String,
  last_err: Option(OAuthError),
) -> Result(AuthorizationServerMetadata, OAuthError) {
  case candidates {
    [] ->
      Error(option.unwrap(
        last_err,
        InvalidMetadata("authorization server metadata not found"),
      ))
    [url, ..rest] -> {
      let req =
        HttpRequest(
          method: Get,
          url: url,
          headers: [#("accept", "application/json")],
          body: "",
          timeout_ms: default_timeout_ms,
        )
      case send_bounded(client, req) {
        Ok(resp) if resp.status == 200 -> {
          use meta <- result.try(decode_authorization_server_metadata(resp.body))
          use _ <- result.try(verify_as_issuer(meta, expected_issuer))
          Ok(meta)
        }
        Ok(resp) ->
          fetch_first_as_metadata(
            client,
            rest,
            expected_issuer,
            Some(HttpError(resp.status, body_snippet(resp.body))),
          )
        Error(ResponseTooLarge(_) as err) -> Error(err)
        Error(InvalidUrl(_, _) as err) -> Error(err)
        Error(err) ->
          fetch_first_as_metadata(client, rest, expected_issuer, Some(err))
      }
    }
  }
}

/// RFC 8414 §3.3: when `issuer` is declared in AS metadata, it must match the
/// selected authorization server identifier exactly.
fn verify_as_issuer(
  meta: AuthorizationServerMetadata,
  expected_issuer: String,
) -> Result(Nil, OAuthError) {
  case meta.issuer {
    None -> Ok(Nil)
    Some(iss) if iss == expected_issuer -> Ok(Nil)
    Some(other) ->
      Error(InvalidMetadata(
        "RFC 8414 issuer mismatch: expected "
        <> expected_issuer
        <> ", got "
        <> other,
      ))
  }
}

/// Decode an RFC 8414 Authorization Server Metadata JSON body, validating all
/// endpoint URLs and ensuring PKCE `S256` is not explicitly unsupported.
pub fn decode_authorization_server_metadata(
  body: String,
) -> Result(AuthorizationServerMetadata, OAuthError) {
  let decoder = {
    use issuer <- decode.optional_field(
      "issuer",
      None,
      decode.optional(decode.string),
    )
    use auth_endpoint <- decode.field("authorization_endpoint", decode.string)
    use token_endpoint <- decode.field("token_endpoint", decode.string)
    use reg_endpoint <- decode.optional_field(
      "registration_endpoint",
      None,
      decode.optional(decode.string),
    )
    use code_challenge_methods <- decode.optional_field(
      "code_challenge_methods_supported",
      None,
      decode.optional(decode.list(decode.string)),
    )
    use cimd_supported <- decode.optional_field(
      "client_id_metadata_document_supported",
      None,
      decode.optional(decode.bool),
    )
    use scopes <- decode.optional_field(
      "scopes_supported",
      [],
      decode.list(decode.string),
    )
    decode.success(AuthorizationServerMetadata(
      issuer: non_empty_option(issuer),
      authorization_endpoint: auth_endpoint,
      token_endpoint: token_endpoint,
      registration_endpoint: non_empty_option(reg_endpoint),
      code_challenge_methods_supported: code_challenge_methods,
      client_id_metadata_document_supported: cimd_supported,
      scopes_supported: scopes,
    ))
  }
  use meta <- result.try(
    json.parse(body, decoder)
    |> result.map_error(fn(_) {
      InvalidMetadata(
        "invalid RFC 8414 authorization server metadata JSON (missing authorization_endpoint or token_endpoint)",
      )
    }),
  )
  use _ <- result.try(validate_oauth_url(meta.authorization_endpoint))
  use _ <- result.try(validate_oauth_url(meta.token_endpoint))
  use _ <- result.try(case meta.registration_endpoint {
    Some(reg) -> validate_oauth_url(reg) |> result.replace(Nil)
    None -> Ok(Nil)
  })
  // OAuth 2.1 requires PKCE S256. If the server advertises supported methods
  // (including an explicit empty list), S256 must be among them. If omitted
  // (e.g. minimal IndieAuth metadata), proceed with S256.
  case meta.code_challenge_methods_supported {
    None -> Ok(meta)
    Some(methods) ->
      case list.contains(methods, "S256") {
        True -> Ok(meta)
        False ->
          Error(UnsupportedServer(
            "authorization server does not advertise PKCE S256 support",
          ))
      }
  }
}

// ---------------------------------------------------------------------------
// Client ID resolution & RFC 7591 Dynamic Client Registration
// ---------------------------------------------------------------------------

/// Register nexus as an OAuth client via RFC 7591 Dynamic Client Registration.
pub fn register_client(
  client: HttpClient,
  registration_endpoint: String,
  callback_uri: String,
  client_name: String,
) -> Result(ResolvedClient, OAuthError) {
  use _ <- result.try(validate_oauth_url(registration_endpoint))
  use _ <- result.try(validate_oauth_url(callback_uri))
  let payload =
    json.object([
      #("client_name", json.string(client_name)),
      #("redirect_uris", json.array([callback_uri], json.string)),
      #(
        "grant_types",
        json.array(["authorization_code", "refresh_token"], json.string),
      ),
      #("response_types", json.array(["code"], json.string)),
      #("token_endpoint_auth_method", json.string("none")),
    ])
    |> json.to_string
  let req =
    HttpRequest(
      method: Post,
      url: registration_endpoint,
      headers: [
        #("content-type", "application/json"),
        #("accept", "application/json"),
      ],
      body: payload,
      timeout_ms: default_timeout_ms,
    )
  use resp <- result.try(send_bounded(client, req))
  case resp.status {
    200 | 201 -> decode_dcr_response(resp.body)
    status -> Error(decode_oauth_http_error(status, resp.body))
  }
}

fn decode_dcr_response(body: String) -> Result(ResolvedClient, OAuthError) {
  let decoder = {
    use client_id <- decode.field("client_id", decode.string)
    use client_secret <- decode.optional_field(
      "client_secret",
      None,
      decode.optional(decode.string),
    )
    use auth_method <- decode.optional_field(
      "token_endpoint_auth_method",
      None,
      decode.optional(decode.string),
    )
    decode.success(#(
      client_id,
      non_empty_option(client_secret),
      non_empty_option(auth_method),
    ))
  }
  use #(client_id, client_secret, auth_method) <- result.try(
    json.parse(body, decoder)
    |> result.map_error(fn(_) {
      InvalidResponse("invalid RFC 7591 registration response JSON")
    }),
  )
  use _ <- result.try(case auth_method {
    None | Some("none") | Some("client_secret_post") -> Ok(Nil)
    Some(other) ->
      Error(UnsupportedServer(
        "RFC 7591 server assigned unsupported token_endpoint_auth_method: "
        <> other,
      ))
  })
  case string.trim(client_id) {
    "" -> Error(InvalidResponse("RFC 7591 response contained empty client_id"))
    _ ->
      Ok(ResolvedClient(
        client_id: client_id,
        client_secret: client_secret,
        source: DcrClient,
      ))
  }
}

/// Resolve client identity in priority order:
/// 1. Manual `client_id` (+ optional `client_secret`) if configured.
/// 2. CIMD (`<nexus_origin>/oauth/client.json`) when the server advertises
///    `client_id_metadata_document_supported: true` OR omits both that flag
///    and `registration_endpoint` (e.g. Home Assistant IndieAuth).
/// 3. RFC 7591 Dynamic Client Registration when `registration_endpoint` is
///    advertised and CIMD is unsupported or not advertised.
pub fn resolve_client(
  client: HttpClient,
  as_meta: AuthorizationServerMetadata,
  nexus_origin: String,
  manual: ManualClientConfig,
) -> Result(ResolvedClient, OAuthError) {
  case non_empty_option(manual.client_id) {
    Some(id) ->
      Ok(ResolvedClient(
        client_id: id,
        client_secret: non_empty_option(manual.client_secret),
        source: ManualClient,
      ))
    None ->
      case as_meta.client_id_metadata_document_supported {
        Some(True) -> resolve_cimd_client(nexus_origin)
        Some(False) ->
          case as_meta.registration_endpoint {
            Some(reg_url) -> {
              use callback <- result.try(redirect_uri(nexus_origin))
              register_client(client, reg_url, callback, default_client_name)
            }
            None ->
              Error(UnsupportedServer(
                "authorization server disables CIMD and advertises no registration_endpoint; configure a manual client_id",
              ))
          }
        None ->
          case as_meta.registration_endpoint {
            None -> resolve_cimd_client(nexus_origin)
            Some(reg_url) -> {
              use callback <- result.try(redirect_uri(nexus_origin))
              register_client(client, reg_url, callback, default_client_name)
            }
          }
      }
  }
}

fn resolve_cimd_client(
  nexus_origin: String,
) -> Result(ResolvedClient, OAuthError) {
  use id <- result.try(cimd_client_id(nexus_origin))
  Ok(ResolvedClient(client_id: id, client_secret: None, source: CimdClient))
}

/// Run the full MCP OAuth 2.1 discovery pipeline for `mcp_url`:
/// RFC 9728 PRM -> RFC 8414 AS metadata -> client resolution (Manual/CIMD/DCR)
/// -> scope selection (manual override > `WWW-Authenticate` scope > PRM
/// `scopes_supported` > empty).
pub fn discover(
  client: HttpClient,
  mcp_url: String,
  nexus_origin: String,
  manual: ManualClientConfig,
) -> Result(DiscoveryResult, OAuthError) {
  use _ <- result.try(validate_oauth_url(mcp_url))
  use _ <- result.try(normalize_origin(nexus_origin))
  use #(prm_opt, www_scope) <- result.try(discover_protected_resource(
    client,
    mcp_url,
  ))
  use default_as <- result.try(url_origin(mcp_url))
  let auth_server_url = case prm_opt {
    Some(ProtectedResourceMetadata(authorization_servers: [first, ..], ..)) ->
      first
    _ -> default_as
  }
  use as_meta <- result.try(discover_authorization_server(
    client,
    auth_server_url,
  ))
  use resolved <- result.try(resolve_client(
    client,
    as_meta,
    nexus_origin,
    manual,
  ))
  let resource = case prm_opt {
    Some(ProtectedResourceMetadata(resource: Some(r), ..)) -> r
    _ -> mcp_url
  }
  let scopes = select_scopes(manual.scopes, www_scope, prm_opt)
  Ok(DiscoveryResult(
    resource: resource,
    authorization_endpoint: as_meta.authorization_endpoint,
    token_endpoint: as_meta.token_endpoint,
    registration_endpoint: as_meta.registration_endpoint,
    client: resolved,
    scopes: scopes,
  ))
}

fn select_scopes(
  manual_scopes: String,
  www_scope: Option(String),
  prm_opt: Option(ProtectedResourceMetadata),
) -> String {
  case string.trim(manual_scopes) {
    "" ->
      case non_empty_option(www_scope) {
        Some(s) -> s
        None ->
          case prm_opt {
            Some(ProtectedResourceMetadata(scopes_supported: scopes, ..)) ->
              scopes
              |> list.map(string.trim)
              |> list.filter(fn(s) { s != "" })
              |> string.join(" ")
            None -> ""
          }
      }
    explicit -> explicit
  }
}

// ---------------------------------------------------------------------------
// Token exchanges (authorization_code & refresh_token)
// ---------------------------------------------------------------------------

/// Exchange an authorization `code` + PKCE `code_verifier` at `token_endpoint`.
/// Authenticates with `client_secret_post` when `client_secret` is `Some`.
pub fn exchange_code(
  client client: HttpClient,
  token_endpoint token_endpoint: String,
  code code: String,
  redirect_uri redirect_uri: String,
  client_id client_id: String,
  client_secret client_secret: Option(String),
  code_verifier code_verifier: String,
  resource resource: String,
) -> Result(TokenResponse, OAuthError) {
  use _ <- result.try(validate_oauth_url(token_endpoint))
  use _ <- result.try(validate_oauth_url(redirect_uri))
  let base_fields = [
    #("grant_type", "authorization_code"),
    #("code", code),
    #("redirect_uri", redirect_uri),
    #("client_id", client_id),
    #("code_verifier", code_verifier),
  ]
  let with_resource = append_if_non_empty(base_fields, "resource", resource)
  let fields = append_client_secret(with_resource, client_secret)
  post_token_form(client, token_endpoint, fields)
}

/// Exchange a `refresh_token` for a fresh access token (and optional rotated
/// refresh token) at `token_endpoint`. Authenticates with `client_secret_post`
/// when `client_secret` is `Some`.
pub fn refresh_token(
  client client: HttpClient,
  token_endpoint token_endpoint: String,
  refresh_token refresh_token: String,
  client_id client_id: String,
  client_secret client_secret: Option(String),
  resource resource: String,
  scopes scopes: String,
) -> Result(TokenResponse, OAuthError) {
  use _ <- result.try(validate_oauth_url(token_endpoint))
  let base_fields = [
    #("grant_type", "refresh_token"),
    #("refresh_token", refresh_token),
    #("client_id", client_id),
  ]
  let with_resource = append_if_non_empty(base_fields, "resource", resource)
  let with_scopes = append_if_non_empty(with_resource, "scope", scopes)
  let fields = append_client_secret(with_scopes, client_secret)
  post_token_form(client, token_endpoint, fields)
}

fn post_token_form(
  client: HttpClient,
  token_endpoint: String,
  fields: List(#(String, String)),
) -> Result(TokenResponse, OAuthError) {
  let req =
    HttpRequest(
      method: Post,
      url: token_endpoint,
      headers: [
        #("content-type", "application/x-www-form-urlencoded"),
        #("accept", "application/json"),
      ],
      body: uri.query_to_string(fields),
      timeout_ms: default_timeout_ms,
    )
  use resp <- result.try(send_bounded(client, req))
  case resp.status {
    200 -> decode_token_response(resp.body)
    status -> Error(decode_oauth_http_error(status, resp.body))
  }
}

/// Decode an OAuth 2.1 JSON token response.
pub fn decode_token_response(
  body: String,
) -> Result(TokenResponse, OAuthError) {
  let decoder = {
    use access_token <- decode.field("access_token", decode.string)
    use token_type <- decode.optional_field(
      "token_type",
      "Bearer",
      decode.string,
    )
    use expires_in <- decode.optional_field(
      "expires_in",
      None,
      decode.optional(decode.int),
    )
    use refresh_token <- decode.optional_field(
      "refresh_token",
      None,
      decode.optional(decode.string),
    )
    use scope <- decode.optional_field(
      "scope",
      None,
      decode.optional(decode.string),
    )
    decode.success(TokenResponse(
      access_token: access_token,
      token_type: token_type,
      expires_in: case expires_in {
        Some(n) if n > 0 -> Some(n)
        _ -> None
      },
      refresh_token: non_empty_option(refresh_token),
      scope: non_empty_option(scope),
    ))
  }
  use tok <- result.try(
    json.parse(body, decoder)
    |> result.map_error(fn(_) {
      InvalidResponse("invalid OAuth token response JSON")
    }),
  )
  case string.trim(tok.access_token) {
    "" -> Error(InvalidResponse("token response contained empty access_token"))
    _ ->
      case string.lowercase(string.trim(tok.token_type)) {
        "bearer" -> Ok(tok)
        other ->
          Error(InvalidResponse(
            "unsupported OAuth token_type: " <> other <> " (expected Bearer)",
          ))
      }
  }
}

fn decode_oauth_http_error(status: Int, body: String) -> OAuthError {
  let decoder = {
    use err_code <- decode.field("error", decode.string)
    use desc <- decode.optional_field(
      "error_description",
      None,
      decode.optional(decode.string),
    )
    decode.success(#(err_code, non_empty_option(desc)))
  }
  case json.parse(body, decoder) {
    Ok(#("invalid_grant", desc)) -> InvalidGrant(option.unwrap(desc, ""))
    Ok(#(code, desc)) if code != "" -> OAuthServerError(code, desc, status)
    _ -> HttpError(status, body_snippet(body))
  }
}

// ---------------------------------------------------------------------------
// Bounded HTTP execution & production hackney client
// ---------------------------------------------------------------------------

/// Internal sentinel used by `default_http_client()` so `send_bounded`
/// preserves `ResponseTooLarge` identically across production and injected
/// `HttpClient` implementations.
const response_too_large_sentinel = "__nexus_oauth_response_too_large__"

fn send_bounded(
  client: HttpClient,
  req: HttpRequest,
) -> Result(HttpResponse, OAuthError) {
  case client(req) {
    Error(reason) if reason == response_too_large_sentinel ->
      Error(ResponseTooLarge(max_response_bytes))
    Error(reason) -> Error(TransportError(reason))
    Ok(resp) -> {
      let bytes = bit_array.byte_size(<<resp.body:utf8>>)
      case bytes > max_response_bytes {
        True -> Error(ResponseTooLarge(max_response_bytes))
        False -> Ok(resp)
      }
    }
  }
}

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

/// Production `HttpClient` backed by hackney pull-paced streaming
/// (`{async, once}`), enforcing `max_response_bytes` (64 KiB) while reading,
/// bounding TCP/TLS setup + body read under one overall deadline via an
/// isolated worker process, and never auto-following redirects.
pub fn default_http_client() -> HttpClient {
  fn(req: HttpRequest) { hackney_request(req, max_response_bytes) }
}

fn hackney_request(
  req: HttpRequest,
  max_bytes: Int,
) -> Result(HttpResponse, String) {
  use Nil <- result.try(
    ensure_hackney_started()
    |> result.map_error(fn(r) { "failed to start hackney: " <> r }),
  )
  let total_timeout_ms = int.max(req.timeout_ms, 1000)
  let deadline_us = timing.now_us() + total_timeout_ms * 1000
  let reply_subject = process.new_subject()
  // Run connect + TLS handshake + streaming in a dedicated worker so the
  // entire hop (including slow-dribbling bodies) stays bounded by
  // `total_timeout_ms`; killing the worker closes its socket.
  let worker_pid =
    process.spawn_unlinked(fn() {
      let outcome =
        hackney_request_worker(req, total_timeout_ms, deadline_us, max_bytes)
      process.send(reply_subject, outcome)
    })
  let monitor = process.monitor(worker_pid)
  let selector =
    process.new_selector()
    |> process.select_map(reply_subject, Ok)
    |> process.select_specific_monitor(monitor, fn(down) { Error(down) })
  let res = case process.selector_receive(selector, total_timeout_ms) {
    Ok(Ok(outcome)) -> outcome
    Ok(Error(down)) ->
      Error("HTTP request worker crashed: " <> string.inspect(down.reason))
    Error(Nil) -> {
      process.kill(worker_pid)
      Error(
        "HTTP response timed out after "
        <> int.to_string(total_timeout_ms)
        <> " ms",
      )
    }
  }
  process.demonitor_process(monitor)
  res
}

fn hackney_request_worker(
  req: HttpRequest,
  total_timeout_ms: Int,
  deadline_us: Int,
  max_bytes: Int,
) -> Result(HttpResponse, String) {
  case
    hackney_stream_start_once(
      req.method,
      req.url,
      req.headers,
      bytes_tree.from_string(req.body),
      total_timeout_ms,
    )
  {
    Error(err) -> Error("HTTP request failed: " <> hackney_error(err))
    Ok(hackney.AsyncResponse(client_ref)) -> {
      let selector =
        process.new_selector()
        |> hackney.selecting_http_message(fn(ref, msg) { #(ref, msg) })
      collect_hackney_response(
        selector,
        client_ref,
        total_timeout_ms,
        deadline_us,
        max_bytes,
        0,
        [],
        <<>>,
      )
    }
    Ok(_) -> Error("HTTP request returned unexpected response shape")
  }
}

fn collect_hackney_response(
  selector: process.Selector(#(hackney.ClientRef, hackney.HackneyMessage)),
  expected_ref: hackney.ClientRef,
  total_timeout_ms: Int,
  deadline_us: Int,
  max_bytes: Int,
  status: Int,
  headers: List(#(String, String)),
  body_acc: BitArray,
) -> Result(HttpResponse, String) {
  let left_ms = { deadline_us - timing.now_us() } / 1000
  case left_ms <= 0 {
    True -> {
      hackney.close(expected_ref)
      Error(
        "HTTP response timed out after "
        <> int.to_string(total_timeout_ms)
        <> " ms",
      )
    }
    False ->
      case process.selector_receive(selector, left_ms) {
        Error(Nil) -> {
          hackney.close(expected_ref)
          Error(
            "HTTP response timed out after "
            <> int.to_string(total_timeout_ms)
            <> " ms",
          )
        }
        Ok(#(ref, msg)) if ref == expected_ref ->
          case msg {
            hackney.Informational(..) ->
              collect_hackney_response(
                selector,
                expected_ref,
                total_timeout_ms,
                deadline_us,
                max_bytes,
                status,
                headers,
                body_acc,
              )
            hackney.Status(code) ->
              collect_hackney_response(
                selector,
                expected_ref,
                total_timeout_ms,
                deadline_us,
                max_bytes,
                code,
                headers,
                body_acc,
              )
            hackney.Headers(hdrs) -> {
              hackney_stream_next(expected_ref)
              collect_hackney_response(
                selector,
                expected_ref,
                total_timeout_ms,
                deadline_us,
                max_bytes,
                status,
                hdrs,
                body_acc,
              )
            }
            hackney.Binary(chunk) -> {
              let next_size =
                bit_array.byte_size(body_acc) + bit_array.byte_size(chunk)
              case next_size > max_bytes {
                True -> {
                  hackney.close(expected_ref)
                  Error(response_too_large_sentinel)
                }
                False -> {
                  hackney_stream_next(expected_ref)
                  collect_hackney_response(
                    selector,
                    expected_ref,
                    total_timeout_ms,
                    deadline_us,
                    max_bytes,
                    status,
                    headers,
                    bit_array.append(body_acc, chunk),
                  )
                }
              }
            }
            hackney.DoneStreaming ->
              case bit_array.to_string(body_acc) {
                Ok(body_str) ->
                  Ok(HttpResponse(
                    status: status,
                    headers: headers,
                    body: body_str,
                  ))
                // Preserve headers (e.g. `WWW-Authenticate` on a 401 probe) even
                // when an error response carries a non-UTF-8 body; keep strict
                // UTF-8 validation for 2xx metadata/token responses.
                Error(Nil) if status < 200 || status >= 300 ->
                  Ok(HttpResponse(status: status, headers: headers, body: ""))
                Error(Nil) -> Error("HTTP response body was not valid UTF-8")
              }
            hackney.Redirect(..) | hackney.SeeOther(..) -> {
              hackney.close(expected_ref)
              Error("unexpected HTTP redirect from OAuth server")
            }
            hackney.NotDecoded(reason) -> {
              hackney.close(expected_ref)
              Error("HTTP stream error: " <> string.inspect(reason))
            }
          }
        Ok(_) ->
          collect_hackney_response(
            selector,
            expected_ref,
            total_timeout_ms,
            deadline_us,
            max_bytes,
            status,
            headers,
            body_acc,
          )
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

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------

fn validate_all_urls(urls: List(String)) -> Result(Nil, OAuthError) {
  case urls {
    [] -> Ok(Nil)
    [url, ..rest] -> {
      use _ <- result.try(validate_oauth_url(url))
      validate_all_urls(rest)
    }
  }
}

fn append_if_non_empty(
  fields: List(#(String, String)),
  key: String,
  value: String,
) -> List(#(String, String)) {
  case string.trim(value) {
    "" -> fields
    v -> list.append(fields, [#(key, v)])
  }
}

fn append_client_secret(
  fields: List(#(String, String)),
  secret: Option(String),
) -> List(#(String, String)) {
  case non_empty_option(secret) {
    Some(s) -> list.append(fields, [#("client_secret", s)])
    None -> fields
  }
}

fn non_empty_option(opt: Option(String)) -> Option(String) {
  case opt {
    Some(s) ->
      case string.trim(s) {
        "" -> None
        _ -> Some(s)
      }
    None -> None
  }
}

fn strip_trailing_slashes(s: String) -> String {
  case string.ends_with(s, "/") && string.length(s) > 1 {
    True -> strip_trailing_slashes(string.drop_end(s, 1))
    False ->
      case s {
        "/" -> ""
        _ -> s
      }
  }
}

fn body_snippet(body: String) -> String {
  body
  |> string.replace("\r", " ")
  |> string.replace("\n", " ")
  |> string.trim
  |> string.slice(0, 200)
}
