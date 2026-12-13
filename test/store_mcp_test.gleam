//// Offline MCP server store tests — Phase 4 of docs/plans/completed/plugin-config.md.
////
//// Pins the `mcp_server` table's seam contract against `store_mock`:
//// ciphertext round-trips (AAD = "mcp_server:" <> name), None env,
//// optional timeout_ms, upsert conflict semantics (preserving created_at,
//// updating fields, clearing env_encrypted), name-ordered listing, and delete.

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
      command: "npx",
      args_json: "[\"-y\",\"@modelcontextprotocol/server-github\"]",
      env_encrypted: Some(envelope),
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
      command: "./mcp-fs",
      args_json: "[]",
      env_encrypted: None,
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
  fs_row.env_encrypted |> should.equal(None)
  fs_row.timeout_ms |> should.equal(None)
  gh_row.env_encrypted |> should.equal(Some(envelope))
  gh_row.timeout_ms |> should.equal(Some(15_000))
  let assert Some(stored_env) = gh_row.env_encrypted
  crypto.decrypt(key(), "mcp_server:github", stored_env)
  |> should.equal(Ok("{\"GITHUB_TOKEN\":\"ghp_123\"}"))

  // Upsert preserves created_at, updates fields, and can clear env_encrypted.
  let updated =
    store.StoredMcpServer(
      name: "github",
      enabled: False,
      command: "/usr/bin/npx",
      args_json: "[\"--version\"]",
      env_encrypted: None,
      timeout_ms: None,
      key_version: 2,
      created_at: 1_700_999_999,
      updated_at: 1_700_999_999,
    )
  let assert Ok(Nil) = seam.upsert_mcp_server(updated)

  let assert Ok([_, gh2]) = seam.list_mcp_servers()
  gh2.enabled |> should.equal(False)
  gh2.command |> should.equal("/usr/bin/npx")
  gh2.args_json |> should.equal("[\"--version\"]")
  gh2.env_encrypted |> should.equal(None)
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
