import gleam/dict
import gleam/dynamic/decode
import gleam/http.{Get, Post}
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/uri
import gleeunit/should
import nexus/tools/mcp_oauth

const nexus_origin = "https://nexus.example.com"

const ha_mcp_url = "https://ha.example.com/api/mcp/assist"

fn no_manual() -> mcp_oauth.ManualClientConfig {
  mcp_oauth.ManualClientConfig(client_id: None, client_secret: None, scopes: "")
}

// ---------------------------------------------------------------------------
// PKCE & state generation
// ---------------------------------------------------------------------------

pub fn pkce_s256_matches_rfc7636_appendix_b_vector_test() {
  // RFC 7636 Appendix B test vector.
  let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
  let expected = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
  mcp_oauth.pkce_s256_challenge(verifier)
  |> should.equal(expected)
}

pub fn generate_pkce_and_state_are_url_safe_and_consistent_test() {
  let p1 = mcp_oauth.generate_pkce()
  let p2 = mcp_oauth.generate_pkce()
  should.equal(string.length(p1.code_verifier), 43)
  should.equal(
    mcp_oauth.pkce_s256_challenge(p1.code_verifier),
    p1.code_challenge,
  )
  should.be_false(p1.code_verifier == p2.code_verifier)
  should.be_false(string.contains(p1.code_verifier, "="))
  should.be_false(string.contains(p1.code_challenge, "="))

  let s1 = mcp_oauth.generate_state()
  let s2 = mcp_oauth.generate_state()
  should.equal(string.length(s1), 43)
  should.be_false(s1 == s2)

  let is_base64url = fn(s: String) {
    s
    |> string.to_utf_codepoints
    |> list.all(fn(cp) {
      let n = string.utf_codepoint_to_int(cp)
      { n >= 48 && n <= 57 }
      || { n >= 65 && n <= 90 }
      || { n >= 97 && n <= 122 }
      || n == 45
      || n == 95
    })
  }
  should.be_true(is_base64url(p1.code_verifier))
  should.be_true(is_base64url(p1.code_challenge))
  should.be_true(is_base64url(s1))
}

// ---------------------------------------------------------------------------
// URL validation & SSRF guards
// ---------------------------------------------------------------------------

pub fn validate_oauth_url_accepts_https_and_loopback_ip_literals_test() {
  let valid = [
    "https://ha.example.com/api/mcp/assist",
    "https://homeassistant.local:8123/auth/authorize",
    "http://127.0.0.1:8123/auth/token",
    "http://127.255.0.1/oauth",
    "http://[::1]:8123/auth/token",
  ]
  list.each(valid, fn(u) {
    mcp_oauth.validate_oauth_url(u)
    |> should.equal(Ok(u))
  })
}

pub fn validate_oauth_url_rejects_ssrf_and_unsafe_urls_test() {
  let invalid = [
    // Plaintext HTTP to non-loopback or hostnames (including localhost).
    "http://localhost:8123/auth/token",
    "http://example.com/auth/token",
    "http://192.168.1.50:8123/auth/token",
    "http://10.0.0.1/auth/token",
    "http://169.254.169.254/latest/meta-data",
    "http://0.0.0.0:8080/auth/token",
    "http://127.999.0.1/auth/token",
    // Embedded credentials / userinfo.
    "https://user:pass@ha.example.com/auth/token",
    "http://user@127.0.0.1:8123/auth/token",
    // Fragments, non-HTTP schemes, control chars, empty.
    "https://ha.example.com/auth/authorize#frag",
    "javascript:alert(1)",
    "file:///etc/passwd",
    "ftp://example.com/oauth",
    "https://ha.example.com/auth\r\nX-Inject: 1",
    "",
  ]
  list.each(invalid, fn(u) {
    case mcp_oauth.validate_oauth_url(u) {
      Error(mcp_oauth.InvalidUrl(_, _)) -> Nil
      other ->
        panic as {
          "expected InvalidUrl for " <> u <> ", got: " <> string.inspect(other)
        }
    }
  })
}

// ---------------------------------------------------------------------------
// CIMD document & origin normalization
// ---------------------------------------------------------------------------

pub fn cimd_document_builds_valid_metadata_json_test() {
  let assert Ok(id) = mcp_oauth.cimd_client_id("https://nexus.example.com/")
  should.equal(id, "https://nexus.example.com/oauth/client.json")

  let assert Ok(cb) = mcp_oauth.redirect_uri("https://nexus.example.com/")
  should.equal(cb, "https://nexus.example.com/mcp/oauth/callback")

  let assert Ok(doc) = mcp_oauth.cimd_document("https://nexus.example.com/")
  let decoder = {
    use client_id <- decode.field("client_id", decode.string)
    use client_name <- decode.field("client_name", decode.string)
    use redirect_uris <- decode.field(
      "redirect_uris",
      decode.list(decode.string),
    )
    use auth_method <- decode.field("token_endpoint_auth_method", decode.string)
    decode.success(#(client_id, client_name, redirect_uris, auth_method))
  }
  json.parse(doc, decoder)
  |> should.equal(
    Ok(#(
      "https://nexus.example.com/oauth/client.json",
      "nexus",
      ["https://nexus.example.com/mcp/oauth/callback"],
      "none",
    )),
  )
}

// ---------------------------------------------------------------------------
// WWW-Authenticate parsing & well-known URLs
// ---------------------------------------------------------------------------

pub fn parse_www_authenticate_extracts_resource_metadata_and_scope_test() {
  let headers = [
    #("Content-Type", "application/json"),
    #(
      "WWW-Authenticate",
      "Basic realm=\"a, b\", BEARER error=\"invalid_token\", Resource_Metadata=\"https://ha.example.com/.well-known/oauth-protected-resource/api/mcp\", scope=\"mcp:tools mcp:read\"",
    ),
  ]
  mcp_oauth.parse_www_authenticate_resource_metadata(headers)
  |> should.equal(Some(
    "https://ha.example.com/.well-known/oauth-protected-resource/api/mcp",
  ))
  mcp_oauth.parse_www_authenticate_scope(headers)
  |> should.equal(Some("mcp:tools mcp:read"))

  // Quoted `, Bearer ...` inside a preceding challenge must not spoof a
  // Bearer challenge boundary.
  let spoofed_headers = [
    #(
      "WWW-Authenticate",
      "Basic realm=\"a, Bearer scope=fake\", Bearer resource_metadata=\"https://ha.example.com/prm\", scope=\"real\"",
    ),
  ]
  mcp_oauth.parse_www_authenticate_resource_metadata(spoofed_headers)
  |> should.equal(Some("https://ha.example.com/prm"))
  mcp_oauth.parse_www_authenticate_scope(spoofed_headers)
  |> should.equal(Some("real"))
}

pub fn well_known_urls_include_path_inserted_then_root_test() {
  mcp_oauth.protected_resource_well_known_urls(ha_mcp_url)
  |> should.equal(
    Ok([
      "https://ha.example.com/.well-known/oauth-protected-resource/api/mcp/assist",
      "https://ha.example.com/.well-known/oauth-protected-resource",
    ]),
  )

  mcp_oauth.protected_resource_well_known_urls("https://ha.example.com/")
  |> should.equal(
    Ok(["https://ha.example.com/.well-known/oauth-protected-resource"]),
  )

  mcp_oauth.auth_server_well_known_urls("http://[::1]:8123/tenant")
  |> should.equal(
    Ok([
      "http://[::1]:8123/.well-known/oauth-authorization-server/tenant",
      "http://[::1]:8123/.well-known/oauth-authorization-server",
    ]),
  )
}

// ---------------------------------------------------------------------------
// Discovery: Home Assistant IndieAuth-style metadata (CIMD)
// ---------------------------------------------------------------------------

pub fn discover_home_assistant_indieauth_uses_cimd_test() {
  let client = fn(req: mcp_oauth.HttpRequest) {
    case req.method, req.url {
      Get, "https://ha.example.com/api/mcp/assist" ->
        // 401 without resource_metadata header -> falls back to .well-known
        Ok(mcp_oauth.HttpResponse(
          status: 401,
          headers: [#("www-authenticate", "Bearer")],
          body: "",
        ))
      Get,
        "https://ha.example.com/.well-known/oauth-protected-resource/api/mcp/assist"
      -> Ok(mcp_oauth.HttpResponse(status: 404, headers: [], body: ""))
      Get, "https://ha.example.com/.well-known/oauth-protected-resource" ->
        Ok(mcp_oauth.HttpResponse(
          status: 200,
          headers: [],
          body: "{\"resource\":\"https://ha.example.com/api/mcp/assist\",\"authorization_servers\":[\"https://ha.example.com\"]}",
        ))
      Get, "https://ha.example.com/.well-known/oauth-authorization-server" ->
        // Minimal HA-style metadata: no registration_endpoint, no code_challenge_methods_supported.
        Ok(mcp_oauth.HttpResponse(
          status: 200,
          headers: [],
          body: "{\"issuer\":\"https://ha.example.com\",\"authorization_endpoint\":\"https://ha.example.com/auth/authorize\",\"token_endpoint\":\"https://ha.example.com/auth/token\"}",
        ))
      _, other -> Error("unexpected request: " <> other)
    }
  }

  let assert Ok(res) =
    mcp_oauth.discover(client, ha_mcp_url, nexus_origin, no_manual())
  should.equal(res.resource, ha_mcp_url)
  should.equal(
    res.authorization_endpoint,
    "https://ha.example.com/auth/authorize",
  )
  should.equal(res.token_endpoint, "https://ha.example.com/auth/token")
  should.equal(res.registration_endpoint, None)
  should.equal(
    res.client,
    mcp_oauth.ResolvedClient(
      client_id: "https://nexus.example.com/oauth/client.json",
      client_secret: None,
      source: mcp_oauth.CimdClient,
    ),
  )
  should.equal(res.scopes, "")
}

// ---------------------------------------------------------------------------
// Discovery: Standard RFC 9728 + RFC 8414 + RFC 7591 DCR
// ---------------------------------------------------------------------------

pub fn discover_standard_rfc9728_rfc8414_dcr_flow_test() {
  let mcp_url = "https://mcp.vendor.example/v1/mcp"
  let prm_url = "https://mcp.vendor.example/custom-prm.json"
  let client = fn(req: mcp_oauth.HttpRequest) {
    case req.method, req.url {
      Get, "https://mcp.vendor.example/v1/mcp" ->
        Ok(mcp_oauth.HttpResponse(
          status: 401,
          headers: [
            #(
              "WWW-Authenticate",
              "Bearer resource_metadata=\""
                <> prm_url
                <> "\", scope=\"mcp:tools\"",
            ),
          ],
          body: "",
        ))
      Get, "https://mcp.vendor.example/custom-prm.json" ->
        Ok(mcp_oauth.HttpResponse(
          status: 200,
          headers: [],
          body: "{\"resource\":\"https://mcp.vendor.example/v1/mcp\",\"authorization_servers\":[\"https://auth.vendor.example/tenant1\"],\"scopes_supported\":[\"fallback:scope\"]}",
        ))
      Get,
        "https://auth.vendor.example/.well-known/oauth-authorization-server/tenant1"
      ->
        Ok(mcp_oauth.HttpResponse(
          status: 200,
          headers: [],
          body: "{\"issuer\":\"https://auth.vendor.example/tenant1\",\"authorization_endpoint\":\"https://auth.vendor.example/tenant1/authorize\",\"token_endpoint\":\"https://auth.vendor.example/tenant1/token\",\"registration_endpoint\":\"https://auth.vendor.example/tenant1/register\",\"code_challenge_methods_supported\":[\"S256\"]}",
        ))
      Post, "https://auth.vendor.example/tenant1/register" -> {
        // Verify DCR payload includes redirect_uris and token_endpoint_auth_method.
        should.be_true(string.contains(
          req.body,
          "https://nexus.example.com/mcp/oauth/callback",
        ))
        should.be_true(string.contains(req.body, "\"none\""))
        Ok(mcp_oauth.HttpResponse(
          status: 201,
          headers: [],
          body: "{\"client_id\":\"dcr-client-123\",\"client_secret\":\"dcr-sec-456\"}",
        ))
      }
      _, other -> Error("unexpected request: " <> other)
    }
  }

  let assert Ok(res) =
    mcp_oauth.discover(client, mcp_url, nexus_origin, no_manual())
  should.equal(res.resource, mcp_url)
  should.equal(
    res.authorization_endpoint,
    "https://auth.vendor.example/tenant1/authorize",
  )
  should.equal(res.token_endpoint, "https://auth.vendor.example/tenant1/token")
  should.equal(
    res.registration_endpoint,
    Some("https://auth.vendor.example/tenant1/register"),
  )
  should.equal(
    res.client,
    mcp_oauth.ResolvedClient(
      client_id: "dcr-client-123",
      client_secret: Some("dcr-sec-456"),
      source: mcp_oauth.DcrClient,
    ),
  )
  // WWW-Authenticate scope takes precedence over PRM scopes_supported.
  should.equal(res.scopes, "mcp:tools")
}

pub fn discover_prefers_cimd_when_advertised_even_with_dcr_endpoint_test() {
  let client = fn(req: mcp_oauth.HttpRequest) {
    case req.method, req.url {
      Get, "https://ha.example.com/api/mcp/assist" ->
        Ok(mcp_oauth.HttpResponse(status: 405, headers: [], body: ""))
      Get,
        "https://ha.example.com/.well-known/oauth-protected-resource/api/mcp/assist"
      -> Ok(mcp_oauth.HttpResponse(status: 404, headers: [], body: ""))
      Get, "https://ha.example.com/.well-known/oauth-protected-resource" ->
        Ok(mcp_oauth.HttpResponse(status: 404, headers: [], body: ""))
      Get, "https://ha.example.com/.well-known/oauth-authorization-server" ->
        Ok(mcp_oauth.HttpResponse(
          status: 200,
          headers: [],
          body: "{\"authorization_endpoint\":\"https://ha.example.com/authorize\",\"token_endpoint\":\"https://ha.example.com/token\",\"registration_endpoint\":\"https://ha.example.com/register\",\"client_id_metadata_document_supported\":true,\"code_challenge_methods_supported\":[\"S256\"]}",
        ))
      Post, "https://ha.example.com/register" ->
        Error("DCR should not have been called when CIMD is supported")
      _, other -> Error("unexpected request: " <> other)
    }
  }

  let assert Ok(res) =
    mcp_oauth.discover(client, ha_mcp_url, nexus_origin, no_manual())
  should.equal(res.client.source, mcp_oauth.CimdClient)
  should.equal(
    res.client.client_id,
    "https://nexus.example.com/oauth/client.json",
  )
}

pub fn discover_manual_override_takes_precedence_over_cimd_and_dcr_test() {
  let client = fn(req: mcp_oauth.HttpRequest) {
    case req.method, req.url {
      Get, "https://ha.example.com/api/mcp/assist" ->
        Ok(mcp_oauth.HttpResponse(status: 401, headers: [], body: ""))
      Get,
        "https://ha.example.com/.well-known/oauth-protected-resource/api/mcp/assist"
      -> Ok(mcp_oauth.HttpResponse(status: 404, headers: [], body: ""))
      Get, "https://ha.example.com/.well-known/oauth-protected-resource" ->
        Ok(mcp_oauth.HttpResponse(status: 404, headers: [], body: ""))
      Get, "https://ha.example.com/.well-known/oauth-authorization-server" ->
        Ok(mcp_oauth.HttpResponse(
          status: 200,
          headers: [],
          body: "{\"authorization_endpoint\":\"https://ha.example.com/authorize\",\"token_endpoint\":\"https://ha.example.com/token\",\"registration_endpoint\":\"https://ha.example.com/register\"}",
        ))
      _, other -> Error("unexpected request: " <> other)
    }
  }
  let manual =
    mcp_oauth.ManualClientConfig(
      client_id: Some("my-manual-id"),
      client_secret: Some("my-manual-secret"),
      scopes: "custom:scope",
    )

  let assert Ok(res) =
    mcp_oauth.discover(client, ha_mcp_url, nexus_origin, manual)
  should.equal(
    res.client,
    mcp_oauth.ResolvedClient(
      client_id: "my-manual-id",
      client_secret: Some("my-manual-secret"),
      source: mcp_oauth.ManualClient,
    ),
  )
  should.equal(res.scopes, "custom:scope")
}

// ---------------------------------------------------------------------------
// Discovery: SSRF, unsupported PKCE, and size-cap errors
// ---------------------------------------------------------------------------

pub fn discover_rejects_ssrf_resource_metadata_header_without_fetching_test() {
  let client = fn(req: mcp_oauth.HttpRequest) {
    case req.url {
      "https://ha.example.com/api/mcp/assist" ->
        Ok(mcp_oauth.HttpResponse(
          status: 401,
          headers: [
            #(
              "www-authenticate",
              "Bearer resource_metadata=\"http://169.254.169.254/latest/meta-data\"",
            ),
          ],
          body: "",
        ))
      other -> panic as { "SSRF URL must never be fetched: " <> other }
    }
  }

  case mcp_oauth.discover(client, ha_mcp_url, nexus_origin, no_manual()) {
    Error(mcp_oauth.InvalidUrl(url, _)) ->
      should.equal(url, "http://169.254.169.254/latest/meta-data")
    other -> panic as { "expected InvalidUrl, got: " <> string.inspect(other) }
  }
}

pub fn discover_rejects_unsafe_token_endpoint_and_missing_s256_test() {
  let unsafe_as =
    "{\"authorization_endpoint\":\"https://ha.example.com/auth\",\"token_endpoint\":\"http://localhost:8123/token\"}"
  case mcp_oauth.decode_authorization_server_metadata(unsafe_as) {
    Error(mcp_oauth.InvalidUrl("http://localhost:8123/token", _)) -> Nil
    other -> panic as { "expected InvalidUrl, got: " <> string.inspect(other) }
  }

  let no_s256_as =
    "{\"authorization_endpoint\":\"https://ha.example.com/auth\",\"token_endpoint\":\"https://ha.example.com/token\",\"code_challenge_methods_supported\":[\"plain\"]}"
  case mcp_oauth.decode_authorization_server_metadata(no_s256_as) {
    Error(mcp_oauth.UnsupportedServer(_)) -> Nil
    other ->
      panic as { "expected UnsupportedServer, got: " <> string.inspect(other) }
  }
}

pub fn discover_rejects_oversized_metadata_response_test() {
  // Pin the mandated 64 KiB cap itself, not only self-consistency with the const.
  mcp_oauth.max_response_bytes
  |> should.equal(65_536)

  let huge = string.repeat("a", mcp_oauth.max_response_bytes + 1)
  let client = fn(_req: mcp_oauth.HttpRequest) {
    Ok(mcp_oauth.HttpResponse(status: 200, headers: [], body: huge))
  }
  mcp_oauth.discover_authorization_server(client, "https://ha.example.com")
  |> should.equal(
    Error(mcp_oauth.ResponseTooLarge(mcp_oauth.max_response_bytes)),
  )
}

pub fn discover_authorization_server_falls_back_on_non_200_path_candidate_test() {
  let client = fn(req: mcp_oauth.HttpRequest) {
    case req.url {
      "https://auth.example.com/.well-known/oauth-authorization-server/tenant" ->
        Ok(mcp_oauth.HttpResponse(status: 503, headers: [], body: "unavailable"))
      "https://auth.example.com/.well-known/oauth-authorization-server" ->
        Ok(mcp_oauth.HttpResponse(
          status: 200,
          headers: [],
          body: "{\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://auth.example.com/token\"}",
        ))
      other -> Error("unexpected request: " <> other)
    }
  }
  let assert Ok(meta) =
    mcp_oauth.discover_authorization_server(
      client,
      "https://auth.example.com/tenant",
    )
  should.equal(
    meta.authorization_endpoint,
    "https://auth.example.com/authorize",
  )
  should.equal(meta.token_endpoint, "https://auth.example.com/token")
}

// ---------------------------------------------------------------------------
// Authorization URL builder
// ---------------------------------------------------------------------------

pub fn build_authorization_url_encodes_pkce_resource_and_preserves_query_test() {
  let assert Ok(url) =
    mcp_oauth.build_authorization_url(
      authorization_endpoint: "https://ha.example.com/auth/authorize?prompt=consent&client_id=stale",
      client_id: "https://nexus.example.com/oauth/client.json",
      redirect_uri: "https://nexus.example.com/mcp/oauth/callback",
      state: "state-xyz",
      code_challenge: "challenge-abc",
      resource: ha_mcp_url,
      scopes: "mcp:tools mcp:read",
    )
  let assert Ok(parsed) = uri.parse(url)
  let assert Some(q) = parsed.query
  let assert Ok(params) = uri.parse_query(q)
  let client_id_entries = list.filter(params, fn(kv) { kv.0 == "client_id" })
  should.equal(client_id_entries, [
    #("client_id", "https://nexus.example.com/oauth/client.json"),
  ])
  let map = dict.from_list(params)

  dict.get(map, "prompt") |> should.equal(Ok("consent"))
  dict.get(map, "response_type") |> should.equal(Ok("code"))
  dict.get(map, "client_id")
  |> should.equal(Ok("https://nexus.example.com/oauth/client.json"))
  dict.get(map, "redirect_uri")
  |> should.equal(Ok("https://nexus.example.com/mcp/oauth/callback"))
  dict.get(map, "state") |> should.equal(Ok("state-xyz"))
  dict.get(map, "code_challenge") |> should.equal(Ok("challenge-abc"))
  dict.get(map, "code_challenge_method") |> should.equal(Ok("S256"))
  dict.get(map, "resource") |> should.equal(Ok(ha_mcp_url))
  dict.get(map, "scope") |> should.equal(Ok("mcp:tools mcp:read"))
}

// ---------------------------------------------------------------------------
// Token exchanges (authorization_code & refresh_token)
// ---------------------------------------------------------------------------

pub fn exchange_code_public_and_confidential_clients_test() {
  // Public CIMD client: no client_secret sent.
  let public_client = fn(req: mcp_oauth.HttpRequest) {
    should.equal(req.method, Post)
    let assert Ok(params) = uri.parse_query(req.body)
    let map = dict.from_list(params)
    dict.get(map, "grant_type") |> should.equal(Ok("authorization_code"))
    dict.get(map, "code") |> should.equal(Ok("auth-code-1"))
    dict.get(map, "code_verifier") |> should.equal(Ok("verifier-1"))
    dict.get(map, "resource") |> should.equal(Ok(ha_mcp_url))
    dict.get(map, "client_secret") |> should.equal(Error(Nil))
    Ok(mcp_oauth.HttpResponse(
      status: 200,
      headers: [],
      body: "{\"access_token\":\"tok-1\",\"token_type\":\"Bearer\",\"expires_in\":1800,\"refresh_token\":\"ref-1\"}",
    ))
  }
  let assert Ok(tok) =
    mcp_oauth.exchange_code(
      client: public_client,
      token_endpoint: "https://ha.example.com/auth/token",
      code: "auth-code-1",
      redirect_uri: "https://nexus.example.com/mcp/oauth/callback",
      client_id: "https://nexus.example.com/oauth/client.json",
      client_secret: None,
      code_verifier: "verifier-1",
      resource: ha_mcp_url,
    )
  should.equal(tok.access_token, "tok-1")
  should.equal(tok.expires_in, Some(1800))
  should.equal(tok.refresh_token, Some("ref-1"))

  // Confidential client: client_secret sent via client_secret_post.
  let confidential_client = fn(req: mcp_oauth.HttpRequest) {
    let assert Ok(params) = uri.parse_query(req.body)
    let map = dict.from_list(params)
    dict.get(map, "client_secret") |> should.equal(Ok("sec-xyz"))
    Ok(mcp_oauth.HttpResponse(
      status: 200,
      headers: [],
      body: "{\"access_token\":\"tok-2\",\"token_type\":\"bearer\"}",
    ))
  }
  let assert Ok(tok2) =
    mcp_oauth.exchange_code(
      client: confidential_client,
      token_endpoint: "https://ha.example.com/auth/token",
      code: "auth-code-2",
      redirect_uri: "https://nexus.example.com/mcp/oauth/callback",
      client_id: "manual-id",
      client_secret: Some("sec-xyz"),
      code_verifier: "verifier-2",
      resource: ha_mcp_url,
    )
  should.equal(tok2.access_token, "tok-2")
  should.equal(tok2.expires_in, None)
  should.equal(tok2.refresh_token, None)
}

pub fn refresh_token_rotates_and_classifies_invalid_grant_test() {
  let ok_client = fn(req: mcp_oauth.HttpRequest) {
    let assert Ok(params) = uri.parse_query(req.body)
    let map = dict.from_list(params)
    dict.get(map, "grant_type") |> should.equal(Ok("refresh_token"))
    dict.get(map, "refresh_token") |> should.equal(Ok("ref-old"))
    dict.get(map, "client_secret") |> should.equal(Ok("sec-1"))
    dict.get(map, "scope") |> should.equal(Ok("mcp:tools"))
    Ok(mcp_oauth.HttpResponse(
      status: 200,
      headers: [],
      body: "{\"access_token\":\"tok-new\",\"token_type\":\"Bearer\",\"expires_in\":1800,\"refresh_token\":\"ref-new\"}",
    ))
  }
  let assert Ok(refreshed) =
    mcp_oauth.refresh_token(
      client: ok_client,
      token_endpoint: "https://ha.example.com/auth/token",
      refresh_token: "ref-old",
      client_id: "cid",
      client_secret: Some("sec-1"),
      resource: ha_mcp_url,
      scopes: "mcp:tools",
    )
  should.equal(refreshed.access_token, "tok-new")
  should.equal(refreshed.refresh_token, Some("ref-new"))

  // Revoked refresh token -> structured InvalidGrant.
  let revoked_client = fn(_req: mcp_oauth.HttpRequest) {
    Ok(mcp_oauth.HttpResponse(
      status: 400,
      headers: [],
      body: "{\"error\":\"invalid_grant\",\"error_description\":\"refresh token revoked\"}",
    ))
  }
  mcp_oauth.refresh_token(
    client: revoked_client,
    token_endpoint: "https://ha.example.com/auth/token",
    refresh_token: "ref-revoked",
    client_id: "cid",
    client_secret: None,
    resource: ha_mcp_url,
    scopes: "",
  )
  |> should.equal(Error(mcp_oauth.InvalidGrant("refresh token revoked")))

  // Other OAuth error -> structured OAuthServerError.
  let bad_client = fn(_req: mcp_oauth.HttpRequest) {
    Ok(mcp_oauth.HttpResponse(
      status: 401,
      headers: [],
      body: "{\"error\":\"invalid_client\"}",
    ))
  }
  mcp_oauth.refresh_token(
    client: bad_client,
    token_endpoint: "https://ha.example.com/auth/token",
    refresh_token: "ref-1",
    client_id: "cid",
    client_secret: None,
    resource: ha_mcp_url,
    scopes: "",
  )
  |> should.equal(
    Error(mcp_oauth.OAuthServerError("invalid_client", None, 401)),
  )
}

pub fn decode_token_response_rejects_non_bearer_and_empty_token_test() {
  case
    mcp_oauth.decode_token_response(
      "{\"access_token\":\"abc\",\"token_type\":\"DPoP\"}",
    )
  {
    Error(mcp_oauth.InvalidResponse(_)) -> Nil
    other ->
      panic as { "expected InvalidResponse, got: " <> string.inspect(other) }
  }

  case
    mcp_oauth.decode_token_response(
      "{\"access_token\":\"   \",\"token_type\":\"Bearer\"}",
    )
  {
    Error(mcp_oauth.InvalidResponse(_)) -> Nil
    other ->
      panic as { "expected InvalidResponse, got: " <> string.inspect(other) }
  }
}

// ---------------------------------------------------------------------------
// Additional spec-compliance & review regressions
// ---------------------------------------------------------------------------

pub fn normalize_origin_rejects_query_string_test() {
  case mcp_oauth.normalize_origin("https://nexus.example.com/?tenant=a") {
    Error(mcp_oauth.InvalidUrl(_, _)) -> Nil
    other -> panic as { "expected InvalidUrl, got: " <> string.inspect(other) }
  }
}

pub fn parse_www_authenticate_continues_past_bearer_without_param_test() {
  let headers = [
    #(
      "WWW-Authenticate",
      "Bearer realm=\"first\", Basic realm=\"other\", Bearer resource_metadata=\"https://mcp.example/prm\", scope=\"read\"",
    ),
  ]
  mcp_oauth.parse_www_authenticate_resource_metadata(headers)
  |> should.equal(Some("https://mcp.example/prm"))
  mcp_oauth.parse_www_authenticate_scope(headers)
  |> should.equal(Some("read"))
}

pub fn protected_resource_well_known_urls_preserve_query_test() {
  mcp_oauth.protected_resource_well_known_urls(
    "https://mcp.example/mcp?tenant=a",
  )
  |> should.equal(
    Ok([
      "https://mcp.example/.well-known/oauth-protected-resource/mcp?tenant=a",
      "https://mcp.example/.well-known/oauth-protected-resource",
    ]),
  )
}

pub fn discover_rejects_mismatched_prm_resource_and_as_issuer_test() {
  // Hinted PRM declaring a different resource must be rejected (RFC 9728 §3.3).
  let bad_prm_client = fn(req: mcp_oauth.HttpRequest) {
    case req.url {
      "https://mcp.example/team-a" ->
        Ok(mcp_oauth.HttpResponse(
          status: 401,
          headers: [
            #(
              "www-authenticate",
              "Bearer resource_metadata=\"https://mcp.example/prm\"",
            ),
          ],
          body: "",
        ))
      "https://mcp.example/prm" ->
        Ok(mcp_oauth.HttpResponse(
          status: 200,
          headers: [],
          body: "{\"resource\":\"https://mcp.example/team-b\",\"authorization_servers\":[\"https://auth.example\"]}",
        ))
      other -> Error("unexpected: " <> other)
    }
  }
  case
    mcp_oauth.discover_protected_resource(
      bad_prm_client,
      "https://mcp.example/team-a",
    )
  {
    Error(mcp_oauth.InvalidMetadata(_)) -> Nil
    other ->
      panic as { "expected InvalidMetadata, got: " <> string.inspect(other) }
  }

  // AS metadata declaring a different issuer must be rejected (RFC 8414 §3.3).
  let bad_issuer_client = fn(_req: mcp_oauth.HttpRequest) {
    Ok(mcp_oauth.HttpResponse(
      status: 200,
      headers: [],
      body: "{\"issuer\":\"https://other.example\",\"authorization_endpoint\":\"https://auth.example/authorize\",\"token_endpoint\":\"https://auth.example/token\"}",
    ))
  }
  case
    mcp_oauth.discover_authorization_server(
      bad_issuer_client,
      "https://auth.example/tenant",
    )
  {
    Error(mcp_oauth.InvalidMetadata(_)) -> Nil
    other ->
      panic as { "expected InvalidMetadata, got: " <> string.inspect(other) }
  }
}

pub fn decode_as_metadata_rejects_explicit_empty_pkce_methods_test() {
  let empty_pkce =
    "{\"authorization_endpoint\":\"https://ha.example.com/auth\",\"token_endpoint\":\"https://ha.example.com/token\",\"code_challenge_methods_supported\":[]}"
  case mcp_oauth.decode_authorization_server_metadata(empty_pkce) {
    Error(mcp_oauth.UnsupportedServer(_)) -> Nil
    other ->
      panic as { "expected UnsupportedServer, got: " <> string.inspect(other) }
  }
}

pub fn register_client_validates_assigned_token_endpoint_auth_method_test() {
  let post_client = fn(_req: mcp_oauth.HttpRequest) {
    Ok(mcp_oauth.HttpResponse(
      status: 201,
      headers: [],
      body: "{\"client_id\":\"cid-post\",\"client_secret\":\"sec-post\",\"token_endpoint_auth_method\":\"client_secret_post\"}",
    ))
  }
  let assert Ok(reg) =
    mcp_oauth.register_client(
      post_client,
      "https://auth.example/register",
      "https://nexus.example.com/mcp/oauth/callback",
      "nexus",
    )
  should.equal(reg.client_id, "cid-post")
  should.equal(reg.client_secret, Some("sec-post"))

  let basic_client = fn(_req: mcp_oauth.HttpRequest) {
    Ok(mcp_oauth.HttpResponse(
      status: 201,
      headers: [],
      body: "{\"client_id\":\"cid-basic\",\"client_secret\":\"sec-basic\",\"token_endpoint_auth_method\":\"client_secret_basic\"}",
    ))
  }
  case
    mcp_oauth.register_client(
      basic_client,
      "https://auth.example/register",
      "https://nexus.example.com/mcp/oauth/callback",
      "nexus",
    )
  {
    Error(mcp_oauth.UnsupportedServer(_)) -> Nil
    other ->
      panic as { "expected UnsupportedServer, got: " <> string.inspect(other) }
  }
}

pub fn opaque_credentials_preserve_exact_bytes_test() {
  let assert Ok(tok) =
    mcp_oauth.decode_token_response(
      "{\"access_token\":\"tok-1\",\"token_type\":\"Bearer\",\"refresh_token\":\"ref-with-space \"}",
    )
  should.equal(tok.refresh_token, Some("ref-with-space "))
}
