//// Offline plugin-config store & definition tests — P1 of
//// docs/plans/completed/plugin-config.md.
////
//// Pins:
//// - The `plugin` table's seam contract against `store_mock`: ciphertext
////   round-trips (AAD = "plugin:" <> name), None secrets, upsert conflict
////   semantics (preserving created_at, updating fields, clearing secrets),
////   and name-ordered listing.
//// - Compiled-in `PluginDefinition` schemas and builders for `plugin_example`
////   and `plugin_searxng`.

import gleam/bit_array
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import nexus/store
import nexus/support/crypto
import nexus/tools/plugin_example
import nexus/tools/plugin_searxng
import nexus/tools/tool_provider
import store_mock

const test_key = "0123456789abcdef0123456789abcdef"

fn key() -> BitArray {
  bit_array.from_string(test_key)
}

pub fn plugin_store_ciphertext_and_upsert_round_trip_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)

  // Fresh store has no plugin rows (row absence = disabled with defaults).
  seam.list_plugins() |> should.equal(Ok([]))

  let assert Ok(envelope) =
    crypto.encrypt(key(), "plugin:searxng", "{\"token\":\"s3cr3t\"}")

  let initial =
    store.StoredPlugin(
      name: "searxng",
      enabled: True,
      settings_json: "{\"base_url\":\"http://localhost:8080\"}",
      secrets_encrypted: Some(envelope),
      key_version: 1,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    )
  let assert Ok(Nil) = seam.upsert_plugin(initial)

  // Second plugin without secrets (None in, None out) and alphabetically earlier.
  let example_row =
    store.StoredPlugin(
      name: "example",
      enabled: False,
      settings_json: "{}",
      secrets_encrypted: None,
      key_version: 1,
      created_at: 1_700_000_010,
      updated_at: 1_700_000_010,
    )
  let assert Ok(Nil) = seam.upsert_plugin(example_row)

  // list_plugins returns rows ordered by name with ciphertext intact.
  let assert Ok(rows) = seam.list_plugins()
  list.map(rows, fn(r) { r.name }) |> should.equal(["example", "searxng"])

  let assert [ex, sx] = rows
  ex.secrets_encrypted |> should.equal(None)
  sx.secrets_encrypted |> should.equal(Some(envelope))
  let assert Some(stored_env) = sx.secrets_encrypted
  crypto.decrypt(key(), "plugin:searxng", stored_env)
  |> should.equal(Ok("{\"token\":\"s3cr3t\"}"))

  // Upsert on conflict preserves created_at, updates fields (including
  // key_version and updated_at), and can clear secrets_encrypted back to None.
  let updated =
    store.StoredPlugin(
      name: "searxng",
      enabled: False,
      settings_json: "{\"base_url\":\"http://searxng.local:8888\"}",
      secrets_encrypted: None,
      key_version: 2,
      created_at: 1_700_999_999,
      updated_at: 1_700_999_999,
    )
  let assert Ok(Nil) = seam.upsert_plugin(updated)

  let assert Ok([_, sx2]) = seam.list_plugins()
  sx2.enabled |> should.equal(False)
  sx2.settings_json
  |> should.equal("{\"base_url\":\"http://searxng.local:8888\"}")
  sx2.secrets_encrypted |> should.equal(None)
  sx2.key_version |> should.equal(2)
  // created_at preserved from the original insert; updated_at bumped.
  sx2.created_at |> should.equal(1_700_000_000)
  should.be_true(sx2.updated_at > sx2.created_at)

  // Introspection helper + event log record upserts.
  store_mock.plugins(mock)
  |> list.map(fn(r) { r.name })
  |> should.equal(["example", "searxng"])
  let events = store_mock.events(mock)
  should.be_true(list.contains(events, store_mock.EvUpsertPlugin("searxng")))
  should.be_true(list.contains(events, store_mock.EvUpsertPlugin("example")))
}

pub fn plugin_example_definition_test() {
  let def = plugin_example.definition()
  def.name |> should.equal("example")
  def.config_schema |> should.equal([])
  list.map(def.tools, fn(t) { t.name }) |> should.equal(["echo"])

  let ctx = tool_provider.BuildContext(http_fetch_timeout_ms: 5000)
  let cfg =
    tool_provider.ResolvedConfig(settings: dict.new(), secrets: dict.new())
  let assert Ok(built) = def.build(ctx, cfg)
  built.name |> should.equal("example")
  built.tools |> should.equal(def.tools)
  built.call(tool_provider.empty_call_context(), "echo", "{\"text\":\"hi\"}")
  |> should.equal(Ok("hi"))
}

pub fn plugin_searxng_definition_test() {
  let def = plugin_searxng.definition()
  def.name |> should.equal("searxng")
  list.map(def.tools, fn(t) { t.name }) |> should.equal(["search"])
  list.map(def.config_schema, fn(f) { #(f.key, f.kind, f.required) })
  |> should.equal([
    #("base_url", tool_provider.UrlField, True),
    #("token", tool_provider.SecretField, False),
  ])

  let ctx = tool_provider.BuildContext(http_fetch_timeout_ms: 5000)

  // Missing base_url fails loudly.
  let empty =
    tool_provider.ResolvedConfig(settings: dict.new(), secrets: dict.new())
  let assert Error(missing_err) = def.build(ctx, empty)
  should.be_true(string.contains(missing_err, "base_url"))

  // Invalid base_url fails loudly.
  let bad_url =
    tool_provider.ResolvedConfig(
      settings: dict.from_list([#("base_url", "not-a-url")]),
      secrets: dict.new(),
    )
  let assert Error(url_err) = def.build(ctx, bad_url)
  should.be_true(string.contains(url_err, "base_url"))

  // Valid base_url without token builds cleanly.
  let valid_no_token =
    tool_provider.ResolvedConfig(
      settings: dict.from_list([#("base_url", "http://127.0.0.1:8080")]),
      secrets: dict.new(),
    )
  let assert Ok(built) = def.build(ctx, valid_no_token)
  built.name |> should.equal("searxng")
  built.tools |> should.equal(def.tools)

  // Valid base_url with token builds cleanly.
  let valid_with_token =
    tool_provider.ResolvedConfig(
      settings: dict.from_list([#("base_url", "https://search.example.com")]),
      secrets: dict.from_list([#("token", "my-token")]),
    )
  let assert Ok(built2) = def.build(ctx, valid_with_token)
  built2.name |> should.equal("searxng")
}
