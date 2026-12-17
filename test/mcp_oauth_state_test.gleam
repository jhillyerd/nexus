//// Offline unit tests for the bounded TTL MCP OAuth pending-auth state store
//// (`src/nexus/tools/mcp_oauth_state.gleam`).

import gleam/option.{None, Some}
import gleeunit/should
import nexus/tools/mcp_oauth_state

fn sample_entry(
  owner: String,
  redirect_uri: String,
) -> mcp_oauth_state.PendingAuth {
  mcp_oauth_state.PendingAuth(
    server_name: "home-assistant",
    server_url: "https://ha.example.com/api/mcp/assist",
    owner_key: owner,
    code_verifier: "verifier-secret-123",
    redirect_uri: redirect_uri,
    resource_url: "https://ha.example.com/api/mcp/assist",
    authorization_endpoint: "https://ha.example.com/auth/authorize",
    token_endpoint: "https://ha.example.com/auth/token",
    client_id: "https://nexus.example.com/oauth/client.json",
    client_secret: None,
    scopes: "mcp:read",
    expires_at: 0,
  )
}

pub fn put_and_consume_single_use_test() {
  let store = mcp_oauth_state.new(4, 600)
  let entry =
    sample_entry(
      "account:admin-1",
      "https://nexus.example.com/mcp/oauth/callback",
    )
  let assert Ok(store) = mcp_oauth_state.put(store, "st-1", entry, 1000)
  mcp_oauth_state.size(store) |> should.equal(1)

  let #(res, store) =
    mcp_oauth_state.consume(
      store,
      "st-1",
      "account:admin-1",
      "https://nexus.example.com/mcp/oauth/callback",
      1599,
    )
  let assert Ok(got) = res
  got.server_name |> should.equal("home-assistant")
  got.code_verifier |> should.equal("verifier-secret-123")
  got.expires_at |> should.equal(1600)
  mcp_oauth_state.size(store) |> should.equal(0)

  // Replay is rejected with NotFound.
  let #(replay, _store) =
    mcp_oauth_state.consume(
      store,
      "st-1",
      "account:admin-1",
      "https://nexus.example.com/mcp/oauth/callback",
      1599,
    )
  replay |> should.equal(Error(mcp_oauth_state.NotFound))
}

pub fn consume_rejects_expired_state_test() {
  let store = mcp_oauth_state.new(4, 600)
  let entry =
    sample_entry(
      "account:admin-1",
      "https://nexus.example.com/mcp/oauth/callback",
    )
  let assert Ok(store) = mcp_oauth_state.put(store, "st-exp", entry, 1000)

  let #(res, store) =
    mcp_oauth_state.consume(
      store,
      "st-exp",
      "account:admin-1",
      "https://nexus.example.com/mcp/oauth/callback",
      1600,
    )
  res |> should.equal(Error(mcp_oauth_state.Expired))
  mcp_oauth_state.size(store) |> should.equal(0)
}

pub fn consume_rejects_wrong_user_and_burns_state_test() {
  let store = mcp_oauth_state.new(4, 600)
  let entry =
    sample_entry(
      "account:admin-1",
      "https://nexus.example.com/mcp/oauth/callback",
    )
  let assert Ok(store) = mcp_oauth_state.put(store, "st-user", entry, 1000)

  let #(res, store) =
    mcp_oauth_state.consume(
      store,
      "st-user",
      "account:admin-2",
      "https://nexus.example.com/mcp/oauth/callback",
      1100,
    )
  res |> should.equal(Error(mcp_oauth_state.UserMismatch))
  // Compromised state is burned so it cannot be replayed.
  mcp_oauth_state.size(store) |> should.equal(0)
}

pub fn consume_rejects_redirect_uri_mismatch_and_burns_state_test() {
  let store = mcp_oauth_state.new(4, 600)
  let entry =
    sample_entry(
      "account:admin-1",
      "https://nexus.example.com/mcp/oauth/callback",
    )
  let assert Ok(store) = mcp_oauth_state.put(store, "st-origin", entry, 1000)

  let #(res, store) =
    mcp_oauth_state.consume(
      store,
      "st-origin",
      "account:admin-1",
      "https://other.example.com/mcp/oauth/callback",
      1100,
    )
  res |> should.equal(Error(mcp_oauth_state.RedirectUriMismatch))
  mcp_oauth_state.size(store) |> should.equal(0)
}

pub fn bounded_capacity_prunes_expired_before_rejecting_test() {
  let store = mcp_oauth_state.new(2, 600)
  let entry =
    sample_entry(
      "account:admin-1",
      "https://nexus.example.com/mcp/oauth/callback",
    )
  let assert Ok(store) = mcp_oauth_state.put(store, "st-1", entry, 1000)
  let assert Ok(store) = mcp_oauth_state.put(store, "st-2", entry, 1200)

  // At capacity while both are live -> fails closed with TableFull.
  mcp_oauth_state.put(store, "st-3", entry, 1300)
  |> should.equal(Error(mcp_oauth_state.TableFull))

  // Duplicate state rejected while live.
  mcp_oauth_state.put(store, "st-2", entry, 1300)
  |> should.equal(Error(mcp_oauth_state.DuplicateState))

  // Once st-1 expires at t=1600, pruning frees a slot for st-3.
  let assert Ok(store) = mcp_oauth_state.put(store, "st-3", entry, 1600)
  mcp_oauth_state.size(store) |> should.equal(2)
}

pub fn actor_save_and_take_roundtrip_test() {
  let subject = mcp_oauth_state.start(8, 600)
  let entry =
    mcp_oauth_state.PendingAuth(
      ..sample_entry(
        "account:admin-1",
        "https://nexus.example.com/mcp/oauth/callback",
      ),
      client_secret: Some("sec-1"),
    )
  mcp_oauth_state.save(subject, "st-actor", entry, 2000)
  |> should.equal(Ok(Nil))

  let assert Ok(got) =
    mcp_oauth_state.take(
      subject,
      "st-actor",
      "account:admin-1",
      "https://nexus.example.com/mcp/oauth/callback",
      2100,
    )
  got.client_secret |> should.equal(Some("sec-1"))
  got.expires_at |> should.equal(2600)

  mcp_oauth_state.take(
    subject,
    "st-actor",
    "account:admin-1",
    "https://nexus.example.com/mcp/oauth/callback",
    2100,
  )
  |> should.equal(Error(mcp_oauth_state.NotFound))
}
