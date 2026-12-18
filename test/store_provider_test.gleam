//// Offline provider-store tests — P1 of docs/plans/multi-provider.md.
////
//// The shared differential `store/contract.gleam` suite pins CRUD,
//// ciphertext round-trips, keep-vs-replace PATCH key semantics, rename
//// collisions, server-controlled fields, and delete guards against both
//// `store_mock` and live Postgres; this module keeps the mock-specific
//// no-op edge case.

import gleam/option.{type Option, None}
import gleeunit/should
import nexus/store
import store_mock

fn provider(
  id: String,
  name: String,
  envelope: Option(BitArray),
  key_version: Int,
) -> store.StoredProvider {
  store.StoredProvider(
    id: id,
    name: name,
    base_url: "http://" <> id <> ".test/v1",
    api_key_encrypted: envelope,
    key_version: key_version,
    dialect: "openai",
    enabled: True,
    created_at: 1_700_000_000,
    updated_at: 1_700_000_000,
  )
}

pub fn update_unknown_provider_is_noop_test() {
  let seam = store_mock.seam(store_mock.start())
  // Mirrors `update ... where id = $1` on a missing row: 0 rows, Ok.
  seam.update_provider(provider("ghost", "g", None, 1), True)
  |> should.equal(Ok(Nil))
  seam.list_providers() |> should.equal(Ok([]))
}
