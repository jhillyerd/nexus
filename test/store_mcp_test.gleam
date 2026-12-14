//// Offline MCP server store tests — Phase 4 of docs/plans/completed/plugin-config.md
//// and Phase 1 of MCP HTTP transport (#258).
////
//// Pins the `mcp_server` table's seam contract against `store_mock`:
//// stdio and HTTP transport rows, ciphertext round-trips for both
//// `env_encrypted` and `headers_encrypted` (AAD = "mcp_server:" <> name),
//// None secrets, optional timeout_ms, upsert conflict semantics (preserving
//// created_at, updating fields, switching transports, clearing secrets),
//// name-ordered listing, and delete.

import gleam/bit_array
import gleam/list
import gleam/option.{None, Some}
import gleeunit/should
import nexus/store
import nexus/support/crypto
import store_mock

const test_key = "0123456789abcdef0123456789abcdef"

fn key() -> BitArray {
  bit_array.from_string(test_key)
}

pub fn mcp_store_ciphertext_upsert_and_delete_round_trip_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)

  seam.list_mcp_servers() |> should.equal(Ok([]))

  let assert Ok(envelope) =
    crypto.encrypt(key(), "mcp_server:github", "{\"GITHUB_TOKEN\":\"ghp_123\"}")

  let github =
    store.StoredMcpServer(
      name: "github",
      enabled: True,
      transport: "stdio",
      auth_mode: "headers",
      command: Some("npx"),
      args_json: "[\"-y\",\"@modelcontextprotocol/server-github\"]",
      env_encrypted: Some(envelope),
      url: None,
      headers_encrypted: None,
      timeout_ms: Some(15_000),
      key_version: 1,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    )
  let assert Ok(Nil) = seam.upsert_mcp_server(github)

  let fs =
    store.StoredMcpServer(
      name: "fs",
      enabled: False,
      transport: "stdio",
      auth_mode: "headers",
      command: Some("./mcp-fs"),
      args_json: "[]",
      env_encrypted: None,
      url: None,
      headers_encrypted: None,
      timeout_ms: None,
      key_version: 1,
      created_at: 1_700_000_010,
      updated_at: 1_700_000_010,
    )
  let assert Ok(Nil) = seam.upsert_mcp_server(fs)

  // Name-ordered listing with ciphertext intact.
  let assert Ok(rows) = seam.list_mcp_servers()
  list.map(rows, fn(r) { r.name }) |> should.equal(["fs", "github"])

  let assert [fs_row, gh_row] = rows
  fs_row.transport |> should.equal("stdio")
  fs_row.command |> should.equal(Some("./mcp-fs"))
  fs_row.url |> should.equal(None)
  fs_row.env_encrypted |> should.equal(None)
  fs_row.headers_encrypted |> should.equal(None)
  fs_row.timeout_ms |> should.equal(None)
  gh_row.transport |> should.equal("stdio")
  gh_row.command |> should.equal(Some("npx"))
  gh_row.url |> should.equal(None)
  gh_row.env_encrypted |> should.equal(Some(envelope))
  gh_row.headers_encrypted |> should.equal(None)
  gh_row.timeout_ms |> should.equal(Some(15_000))
  let assert Some(stored_env) = gh_row.env_encrypted
  crypto.decrypt(key(), "mcp_server:github", stored_env)
  |> should.equal(Ok("{\"GITHUB_TOKEN\":\"ghp_123\"}"))

  // Upsert preserves created_at, updates fields, and can clear env_encrypted.
  let updated =
    store.StoredMcpServer(
      name: "github",
      enabled: False,
      transport: "stdio",
      auth_mode: "headers",
      command: Some("/usr/bin/npx"),
      args_json: "[\"--version\"]",
      env_encrypted: None,
      url: None,
      headers_encrypted: None,
      timeout_ms: None,
      key_version: 2,
      created_at: 1_700_999_999,
      updated_at: 1_700_999_999,
    )
  let assert Ok(Nil) = seam.upsert_mcp_server(updated)

  let assert Ok([_, gh2]) = seam.list_mcp_servers()
  gh2.enabled |> should.equal(False)
  gh2.transport |> should.equal("stdio")
  gh2.command |> should.equal(Some("/usr/bin/npx"))
  gh2.args_json |> should.equal("[\"--version\"]")
  gh2.env_encrypted |> should.equal(None)
  gh2.url |> should.equal(None)
  gh2.headers_encrypted |> should.equal(None)
  gh2.timeout_ms |> should.equal(None)
  gh2.key_version |> should.equal(2)
  gh2.created_at |> should.equal(1_700_000_000)
  should.be_true(gh2.updated_at > gh2.created_at)

  // Delete removes the row.
  let assert Ok(Nil) = seam.delete_mcp_server("fs")
  let assert Ok(after_delete) = seam.list_mcp_servers()
  list.map(after_delete, fn(r) { r.name }) |> should.equal(["github"])

  store_mock.mcp_servers(mock)
  |> list.map(fn(r) { r.name })
  |> should.equal(["github"])
  let events = store_mock.events(mock)
  should.be_true(list.contains(events, store_mock.EvUpsertMcpServer("github")))
  should.be_true(list.contains(events, store_mock.EvDeleteMcpServer("fs")))
}

pub fn mcp_store_http_transport_and_headers_round_trip_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)

  let assert Ok(headers_ct) =
    crypto.encrypt(
      key(),
      "mcp_server:linear",
      "{\"Authorization\":\"Bearer lin_api_secret\"}",
    )

  let linear =
    store.StoredMcpServer(
      name: "linear",
      enabled: True,
      transport: "http",
      auth_mode: "headers",
      command: None,
      args_json: "[]",
      env_encrypted: None,
      url: Some("https://mcp.linear.app/mcp"),
      headers_encrypted: Some(headers_ct),
      timeout_ms: Some(30_000),
      key_version: 1,
      created_at: 1_700_000_100,
      updated_at: 1_700_000_100,
    )
  let assert Ok(Nil) = seam.upsert_mcp_server(linear)

  let local_http =
    store.StoredMcpServer(
      name: "alpha",
      enabled: True,
      transport: "http",
      auth_mode: "headers",
      command: None,
      args_json: "[]",
      env_encrypted: None,
      url: Some("http://127.0.0.1:8080/mcp"),
      headers_encrypted: None,
      timeout_ms: None,
      key_version: 1,
      created_at: 1_700_000_110,
      updated_at: 1_700_000_110,
    )
  let assert Ok(Nil) = seam.upsert_mcp_server(local_http)

  let assert Ok([alpha_row, linear_row]) = seam.list_mcp_servers()
  alpha_row.name |> should.equal("alpha")
  alpha_row.transport |> should.equal("http")
  alpha_row.command |> should.equal(None)
  alpha_row.env_encrypted |> should.equal(None)
  alpha_row.url |> should.equal(Some("http://127.0.0.1:8080/mcp"))
  alpha_row.headers_encrypted |> should.equal(None)

  linear_row.name |> should.equal("linear")
  linear_row.transport |> should.equal("http")
  linear_row.command |> should.equal(None)
  linear_row.env_encrypted |> should.equal(None)
  linear_row.url |> should.equal(Some("https://mcp.linear.app/mcp"))
  linear_row.headers_encrypted |> should.equal(Some(headers_ct))
  linear_row.timeout_ms |> should.equal(Some(30_000))
  let assert Some(stored_headers) = linear_row.headers_encrypted
  crypto.decrypt(key(), "mcp_server:linear", stored_headers)
  |> should.equal(Ok("{\"Authorization\":\"Bearer lin_api_secret\"}"))

  // Upsert updates HTTP fields, preserves created_at, and clears headers_encrypted.
  let linear_updated =
    store.StoredMcpServer(
      ..linear_row,
      url: Some("https://mcp.linear.app/v2/mcp"),
      headers_encrypted: None,
      created_at: 1_700_999_999,
      updated_at: 1_700_999_999,
    )
  let assert Ok(Nil) = seam.upsert_mcp_server(linear_updated)

  let assert Ok([_, linear2]) = seam.list_mcp_servers()
  linear2.url |> should.equal(Some("https://mcp.linear.app/v2/mcp"))
  linear2.headers_encrypted |> should.equal(None)
  linear2.created_at |> should.equal(1_700_000_100)
  should.be_true(linear2.updated_at > linear2.created_at)

  // Switching transport from http to stdio clears url/headers and sets command.
  let switched =
    store.StoredMcpServer(
      name: "linear",
      enabled: True,
      transport: "stdio",
      auth_mode: "headers",
      command: Some("linear-mcp"),
      args_json: "[\"--stdio\"]",
      env_encrypted: None,
      url: None,
      headers_encrypted: None,
      timeout_ms: None,
      key_version: 1,
      created_at: 1_700_999_999,
      updated_at: 1_700_999_999,
    )
  let assert Ok(Nil) = seam.upsert_mcp_server(switched)

  let assert Ok([_, linear3]) = seam.list_mcp_servers()
  linear3.transport |> should.equal("stdio")
  linear3.command |> should.equal(Some("linear-mcp"))
  linear3.args_json |> should.equal("[\"--stdio\"]")
  linear3.url |> should.equal(None)
  linear3.headers_encrypted |> should.equal(None)
  linear3.created_at |> should.equal(1_700_000_100)

  // Switching transport back from stdio to http clears command/env_encrypted
  // and sets url/headers_encrypted.
  let switched_back =
    store.StoredMcpServer(
      ..linear3,
      transport: "http",
      auth_mode: "headers",
      command: None,
      args_json: "[]",
      env_encrypted: None,
      url: Some("https://mcp.linear.app/mcp"),
      headers_encrypted: Some(headers_ct),
    )
  let assert Ok(Nil) = seam.upsert_mcp_server(switched_back)
  let assert Ok([_, linear4]) = seam.list_mcp_servers()
  linear4.transport |> should.equal("http")
  linear4.command |> should.equal(None)
  linear4.env_encrypted |> should.equal(None)
  linear4.url |> should.equal(Some("https://mcp.linear.app/mcp"))
  linear4.headers_encrypted |> should.equal(Some(headers_ct))
  linear4.created_at |> should.equal(1_700_000_100)

  // Transport/column CHECK constraint violations are rejected by store_mock
  // (mirroring Postgres's mcp_server_transport_columns_check).
  let bad_http_with_env =
    store.StoredMcpServer(..switched_back, env_encrypted: Some(headers_ct))
  let assert Error(_) = seam.upsert_mcp_server(bad_http_with_env)

  let bad_stdio_without_cmd = store.StoredMcpServer(..linear3, command: None)
  let assert Error(_) = seam.upsert_mcp_server(bad_stdio_without_cmd)
}

pub fn mcp_store_oauth_round_trip_and_cascade_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)

  // Missing OAuth row returns Ok(None).
  seam.get_mcp_server_oauth("ha") |> should.equal(Ok(None))

  // stdio + auth_mode "oauth" violates mcp_server_auth_mode_transport_check.
  let bad_stdio_oauth =
    store.StoredMcpServer(
      name: "bad_stdio",
      enabled: True,
      transport: "stdio",
      auth_mode: "oauth",
      command: Some("./mcp"),
      args_json: "[]",
      env_encrypted: None,
      url: None,
      headers_encrypted: None,
      timeout_ms: None,
      key_version: 1,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    )
  let assert Error(_) = seam.upsert_mcp_server(bad_stdio_oauth)

  // Unknown auth_mode violates CHECK constraint.
  let bad_mode =
    store.StoredMcpServer(
      name: "bad_mode",
      enabled: True,
      transport: "http",
      auth_mode: "mtls",
      command: None,
      args_json: "[]",
      env_encrypted: None,
      url: Some("https://ha.example.com/api/mcp/assist"),
      headers_encrypted: None,
      timeout_ms: None,
      key_version: 1,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    )
  let assert Error(_) = seam.upsert_mcp_server(bad_mode)

  // Upserting OAuth row without parent mcp_server fails FK check.
  let orphan_oauth =
    store.StoredMcpServerOAuth(
      mcp_server_name: "ha",
      client_id: Some("https://nexus.example.com/oauth/client.json"),
      authorization_endpoint: Some("https://ha.example.com/auth/authorize"),
      token_endpoint: Some("https://ha.example.com/auth/token"),
      scopes: "",
      secrets_encrypted: None,
      token_expires_at: None,
      key_version: 1,
      updated_at: 1_700_000_100,
    )
  let assert Error(_) = seam.upsert_mcp_server_oauth(orphan_oauth)

  // Insert HTTP OAuth MCP server.
  let ha =
    store.StoredMcpServer(
      name: "ha",
      enabled: True,
      transport: "http",
      auth_mode: "oauth",
      command: None,
      args_json: "[]",
      env_encrypted: None,
      url: Some("https://ha.example.com/api/mcp/assist"),
      headers_encrypted: None,
      timeout_ms: Some(20_000),
      key_version: 1,
      created_at: 1_700_000_100,
      updated_at: 1_700_000_100,
    )
  let assert Ok(Nil) = seam.upsert_mcp_server(ha)
  let assert Ok([ha_row]) = seam.list_mcp_servers()
  ha_row.auth_mode |> should.equal("oauth")

  // Upsert OAuth row with encrypted secrets and expiry.
  let secrets_json =
    "{\"access_token\":\"at_1\",\"refresh_token\":\"rt_1\",\"client_secret\":null}"
  let assert Ok(secrets_ct) =
    crypto.encrypt(key(), "mcp_server_oauth:ha", secrets_json)
  let oauth1 =
    store.StoredMcpServerOAuth(
      mcp_server_name: "ha",
      client_id: Some("https://nexus.example.com/oauth/client.json"),
      authorization_endpoint: Some("https://ha.example.com/auth/authorize"),
      token_endpoint: Some("https://ha.example.com/auth/token"),
      scopes: "read write",
      secrets_encrypted: Some(secrets_ct),
      token_expires_at: Some(1_700_001_900),
      key_version: 1,
      updated_at: 1_700_000_100,
    )
  let assert Ok(Nil) = seam.upsert_mcp_server_oauth(oauth1)
  let assert Ok(Some(got1)) = seam.get_mcp_server_oauth("ha")
  got1 |> should.equal(oauth1)
  let assert Some(stored_ct) = got1.secrets_encrypted
  crypto.decrypt(key(), "mcp_server_oauth:ha", stored_ct)
  |> should.equal(Ok(secrets_json))

  // Conflict upsert updates tokens, expiry, and can clear optional fields.
  let oauth2 =
    store.StoredMcpServerOAuth(
      mcp_server_name: "ha",
      client_id: None,
      authorization_endpoint: None,
      token_endpoint: Some("https://ha.example.com/auth/token"),
      scopes: "",
      secrets_encrypted: None,
      token_expires_at: None,
      key_version: 2,
      updated_at: 1_700_002_000,
    )
  let assert Ok(Nil) = seam.upsert_mcp_server_oauth(oauth2)
  seam.get_mcp_server_oauth("ha") |> should.equal(Ok(Some(oauth2)))

  // Delete OAuth row leaves parent mcp_server intact and is idempotent.
  let assert Ok(Nil) = seam.delete_mcp_server_oauth("ha")
  seam.get_mcp_server_oauth("ha") |> should.equal(Ok(None))
  let assert Ok(Nil) = seam.delete_mcp_server_oauth("ha")
  let assert Ok([still_ha]) = seam.list_mcp_servers()
  still_ha.name |> should.equal("ha")

  // Re-insert OAuth row and verify deleting parent mcp_server cascades.
  let assert Ok(Nil) = seam.upsert_mcp_server_oauth(oauth1)
  let assert Ok(Some(_)) = seam.get_mcp_server_oauth("ha")
  let assert Ok(Nil) = seam.delete_mcp_server("ha")
  seam.get_mcp_server_oauth("ha") |> should.equal(Ok(None))

  let events = store_mock.events(mock)
  should.be_true(list.contains(events, store_mock.EvUpsertMcpServerOAuth("ha")))
  should.be_true(list.contains(events, store_mock.EvDeleteMcpServerOAuth("ha")))
}
