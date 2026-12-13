//// Offline unit tests for `nexus/auth` and the account/session store seam
//// (docs/plans/completed/auth.md, Phase 1a).

import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import nexus/auth
import nexus/auth/rate_limit
import nexus/ui/auth_page
import store_mock

// ---------------------------------------------------------------------------
// Password hashing & verification
// ---------------------------------------------------------------------------

pub fn pbkdf2_default_iterations_roundtrip_test() {
  let assert Ok(hash) = auth.hash_password("correct-horse-battery")
  string.starts_with(hash, "pbkdf2-sha256$600000$") |> should.be_true
  auth.verify_password("correct-horse-battery", hash) |> should.be_true
  auth.verify_password("wrong-horse-battery!!", hash) |> should.be_false
}

pub fn pbkdf2_unique_salt_per_hash_test() {
  let assert Ok(h1) =
    auth.hash_password_with_iterations("same-password-123", 1000)
  let assert Ok(h2) =
    auth.hash_password_with_iterations("same-password-123", 1000)
  should.not_equal(h1, h2)
  auth.verify_password("same-password-123", h1) |> should.be_true
  auth.verify_password("same-password-123", h2) |> should.be_true
}

pub fn pbkdf2_rejects_malformed_hashes_test() {
  auth.verify_password("correct-horse-battery", "") |> should.be_false
  auth.verify_password("correct-horse-battery", "bcrypt$10$abc$def")
  |> should.be_false
  auth.verify_password("correct-horse-battery", "pbkdf2-sha256$0$aaaa$bbbb")
  |> should.be_false
  auth.verify_password(
    "correct-horse-battery",
    "pbkdf2-sha256$99999999$AAAAAAAAAAAAAAAAAAAAAA==$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
  )
  |> should.be_false
  auth.verify_password("correct-horse-battery", "pbkdf2-sha256$100$not-b64!$x")
  |> should.be_false
}

pub fn password_policy_test() {
  auth.valid_password("short") |> should.be_error
  auth.valid_password("123456789") |> should.be_error
  auth.valid_password("1234567890") |> should.be_ok
  auth.valid_password(string.repeat("a", 1024)) |> should.be_ok
  auth.valid_password(string.repeat("a", 1025)) |> should.be_error
  auth.hash_password_with_iterations("too-short", 1000) |> should.be_error
}

// ---------------------------------------------------------------------------
// Username validation
// ---------------------------------------------------------------------------

pub fn username_validation_test() {
  auth.valid_username("  alice_01.test-user  ")
  |> should.equal(Ok("alice_01.test-user"))
  auth.valid_username("") |> should.be_error
  auth.valid_username("   ") |> should.be_error
  auth.valid_username("has space") |> should.be_error
  auth.valid_username("alice@example.com") |> should.be_error
  auth.valid_username(string.repeat("x", 64)) |> should.be_ok
  auth.valid_username(string.repeat("x", 65)) |> should.be_error
}

// ---------------------------------------------------------------------------
// Roles & permissions
// ---------------------------------------------------------------------------

pub fn role_encoding_and_permissions_test() {
  auth.role_to_string(auth.Admin) |> should.equal("admin")
  auth.role_to_string(auth.Member) |> should.equal("member")
  auth.role_to_string(auth.ReadOnly) |> should.equal("readonly")

  auth.role_from_string("ADMIN") |> should.equal(Ok(auth.Admin))
  auth.role_from_string(" member ") |> should.equal(Ok(auth.Member))
  auth.role_from_string("readonly") |> should.equal(Ok(auth.ReadOnly))
  auth.role_from_string("superuser") |> should.be_error

  auth.can_read(auth.ReadOnly) |> should.be_true
  auth.can_mutate_threads(auth.ReadOnly) |> should.be_false
  auth.can_manage_nodes(auth.ReadOnly) |> should.be_false
  auth.can_admin(auth.ReadOnly) |> should.be_false

  auth.can_read(auth.Member) |> should.be_true
  auth.can_mutate_threads(auth.Member) |> should.be_true
  auth.can_manage_nodes(auth.Member) |> should.be_true
  auth.can_admin(auth.Member) |> should.be_false

  auth.can_read(auth.Admin) |> should.be_true
  auth.can_mutate_threads(auth.Admin) |> should.be_true
  auth.can_manage_nodes(auth.Admin) |> should.be_true
  auth.can_admin(auth.Admin) |> should.be_true
}

// ---------------------------------------------------------------------------
// Session minting & expiry
// ---------------------------------------------------------------------------

pub fn session_mint_and_liveness_test() {
  let #(token, session) = auth.mint_session("acct_1", 1000, 3600)
  string.starts_with(session.id, "sess_") |> should.be_true
  session.token_hash |> should.equal(auth.hash_token(token))
  should.not_equal(token, session.token_hash)
  session.expires_at |> should.equal(4600)

  auth.session_live(session, 1000) |> should.be_true
  auth.session_live(session, 4599) |> should.be_true
  auth.session_live(session, 4600) |> should.be_false
  auth.session_live(session, 5000) |> should.be_false
}

// ---------------------------------------------------------------------------
// Redirect & Origin safety helpers
// ---------------------------------------------------------------------------

pub fn sanitize_next_path_test() {
  auth.sanitize_next_path(None) |> should.equal("/")
  auth.sanitize_next_path(Some("/")) |> should.equal("/")
  auth.sanitize_next_path(Some("/threads/t-123"))
  |> should.equal("/threads/t-123")
  auth.sanitize_next_path(Some("/threads/t-123?foo=bar"))
  |> should.equal("/threads/t-123?foo=bar")
  auth.sanitize_next_path(Some("//evil.example/phish")) |> should.equal("/")
  auth.sanitize_next_path(Some("https://evil.example/phish"))
  |> should.equal("/")
  auth.sanitize_next_path(Some("/\\evil.example")) |> should.equal("/")
  auth.sanitize_next_path(Some("/bad\r\nHeader: 1")) |> should.equal("/")
  auth.sanitize_next_path(Some("relative")) |> should.equal("/")
}

pub fn origin_matches_test() {
  auth.origin_matches("http://127.0.0.1:8080", "127.0.0.1:8080", None)
  |> should.be_true
  auth.origin_matches("https://nexus.example.com", "nexus.example.com", None)
  |> should.be_true
  auth.origin_matches(
    "https://NEXUS.EXAMPLE.COM:443",
    "nexus.example.com",
    None,
  )
  |> should.be_true
  auth.origin_matches("http://nexus.example.com:80", "nexus.example.com", None)
  |> should.be_true
  auth.origin_matches("http://evil.example.com", "nexus.example.com", None)
  |> should.be_false
  auth.origin_matches(
    "https://nexus.example.com:8443",
    "nexus.example.com",
    None,
  )
  |> should.be_false
  // Configured NEXUS_PUBLIC_URL matches behind a reverse proxy with different Host
  auth.origin_matches(
    "https://chat.example.com",
    "127.0.0.1:8080",
    Some("https://chat.example.com/"),
  )
  |> should.be_true
  auth.origin_matches(
    "http://chat.example.com",
    "127.0.0.1:8080",
    Some("https://chat.example.com"),
  )
  |> should.be_false
  // Even when Host matches, an http Origin is rejected if NEXUS_PUBLIC_URL is https
  auth.origin_matches(
    "http://chat.example.com",
    "chat.example.com",
    Some("https://chat.example.com"),
  )
  |> should.be_false
  // Rejects origins with paths or bogus schemes
  auth.origin_matches(
    "https://nexus.example.com/path",
    "nexus.example.com",
    None,
  )
  |> should.be_false
  auth.origin_matches("null", "nexus.example.com", None) |> should.be_false
}

// ---------------------------------------------------------------------------
// Store seam account & session semantics (mock)
// ---------------------------------------------------------------------------

pub fn store_initial_admin_race_and_last_admin_guard_test() {
  let mock = store_mock.start()
  let db = store_mock.seam(mock)

  db.count_accounts() |> should.equal(Ok(0))

  let assert Ok(pw_hash) =
    auth.hash_password_with_iterations("admin-password-1", 1000)
  let admin1 =
    auth.Account(
      id: "acct_1",
      username: "Admin",
      password_hash: pw_hash,
      role: auth.Admin,
      disabled_at: None,
      created_at: 100,
      updated_at: 100,
    )
  let admin2 =
    auth.Account(
      id: "acct_2",
      username: "admin2",
      password_hash: pw_hash,
      role: auth.Admin,
      disabled_at: None,
      created_at: 101,
      updated_at: 101,
    )

  // First /setup succeeds; second concurrent /setup returns Ok(False).
  db.insert_initial_admin(admin1) |> should.equal(Ok(True))
  db.insert_initial_admin(admin2) |> should.equal(Ok(False))
  db.count_accounts() |> should.equal(Ok(1))

  // Case-insensitive username lookup and uniqueness.
  let assert Ok(Some(found)) = db.get_account_by_username("admin")
  found.id |> should.equal("acct_1")
  db.insert_account(auth.Account(..admin2, username: "ADMIN"))
  |> should.be_error

  // Last-active-admin guard blocks demote, disable, and delete.
  db.update_account_role("acct_1", auth.Member, 200) |> should.equal(Ok(False))
  db.disable_account("acct_1", 200) |> should.equal(Ok(False))
  db.delete_account("acct_1") |> should.equal(Ok(False))

  // Adding a second active admin unlocks modifying the first.
  db.insert_account(admin2) |> should.equal(Ok(Nil))
  db.update_account_role("acct_1", auth.Member, 210) |> should.equal(Ok(True))

  // Now admin2 is the sole active admin and is protected.
  db.disable_account("acct_2", 220) |> should.equal(Ok(False))
  db.delete_account("acct_2") |> should.equal(Ok(False))
}

pub fn store_sessions_and_revocation_test() {
  let mock = store_mock.start()
  let db = store_mock.seam(mock)

  let assert Ok(pw_hash) =
    auth.hash_password_with_iterations("member-password-1", 1000)
  let admin =
    auth.Account(
      id: "acct_admin",
      username: "admin",
      password_hash: pw_hash,
      role: auth.Admin,
      disabled_at: None,
      created_at: 100,
      updated_at: 100,
    )
  let member =
    auth.Account(
      id: "acct_member",
      username: "member",
      password_hash: pw_hash,
      role: auth.Member,
      disabled_at: None,
      created_at: 101,
      updated_at: 101,
    )
  let assert Ok(True) = db.insert_initial_admin(admin)
  let assert Ok(Nil) = db.insert_account(member)

  let #(tok1, s1) = auth.mint_session(member.id, 1000, 100)
  let #(tok2, s2) = auth.mint_session(member.id, 1000, 500)
  let assert Ok(Nil) = db.insert_account_session(s1)
  let assert Ok(Nil) = db.insert_account_session(s2)

  // Lookup by token hash joins session + account.
  let assert Ok(Some(resolved)) =
    db.get_account_session_by_token_hash(auth.hash_token(tok1))
  resolved.session.id |> should.equal(s1.id)
  resolved.account.username |> should.equal("member")

  // Delete other sessions keeps s2 and drops s1.
  let assert Ok(Nil) = db.delete_other_account_sessions(member.id, s2.id)
  db.get_account_session_by_token_hash(auth.hash_token(tok1))
  |> should.equal(Ok(None))
  let assert Ok(Some(_)) =
    db.get_account_session_by_token_hash(auth.hash_token(tok2))

  // Disabling the member immediately deletes remaining sessions.
  db.disable_account(member.id, 1200) |> should.equal(Ok(True))
  db.get_account_session_by_token_hash(auth.hash_token(tok2))
  |> should.equal(Ok(None))

  // Expired session sweep.
  let assert Ok(True) = db.enable_account(member.id, 1300)
  let #(_tok3, s3) = auth.mint_session(member.id, 1300, 100)
  let #(tok4, s4) = auth.mint_session(member.id, 1300, 1000)
  let assert Ok(Nil) = db.insert_account_session(s3)
  let assert Ok(Nil) = db.insert_account_session(s4)
  let assert Ok(Nil) = db.delete_expired_account_sessions(1500)
  db.get_account_session_by_token_hash(s3.token_hash) |> should.equal(Ok(None))
  let assert Ok(Some(_)) =
    db.get_account_session_by_token_hash(auth.hash_token(tok4))
}

// ---------------------------------------------------------------------------
// Rate limiter & auth page rendering
// ---------------------------------------------------------------------------

pub fn rate_limiter_window_and_reset_test() {
  let lim = rate_limit.new(2, 60)
  let #(ok1, lim) = rate_limit.check_and_record(lim, "1.2.3.4:alice", 100)
  let #(ok2, lim) = rate_limit.check_and_record(lim, "1.2.3.4:alice", 110)
  let #(ok3, lim) = rate_limit.check_and_record(lim, "1.2.3.4:alice", 120)
  ok1 |> should.be_true
  ok2 |> should.be_true
  ok3 |> should.be_false

  // Different key is unaffected.
  let #(ok_bob, lim) = rate_limit.check_and_record(lim, "1.2.3.4:bob", 120)
  ok_bob |> should.be_true

  // After window elapses past the first attempt (100 + 60 = 160), allowed again.
  let #(ok4, lim) = rate_limit.check_and_record(lim, "1.2.3.4:alice", 160)
  ok4 |> should.be_true

  // Reset clears the bucket immediately.
  let lim = rate_limit.reset(lim, "1.2.3.4:alice")
  let #(ok5, _lim) = rate_limit.check_and_record(lim, "1.2.3.4:alice", 161)
  ok5 |> should.be_true
}

pub fn auth_pages_escape_html_and_have_no_cdns_test() {
  let setup = auth_page.setup_html("<script>x</script>", Some("bad \"err\""))
  string.contains(setup, "/css/pico.min.css") |> should.be_true
  string.contains(setup, "&lt;script&gt;x&lt;/script&gt;") |> should.be_true
  string.contains(setup, "bad &quot;err&quot;") |> should.be_true
  string.contains(setup, "<script>") |> should.be_false
  string.contains(setup, "https://") |> should.be_false

  let login = auth_page.login_html("alice", "/threads/t-1", None)
  string.contains(login, "/css/pico.min.css") |> should.be_true
  string.contains(login, "value=\"/threads/t-1\"") |> should.be_true
  string.contains(login, "https://") |> should.be_false
}

// ---------------------------------------------------------------------------
// Scoped API keys (Phase 2)
// ---------------------------------------------------------------------------

pub fn api_key_role_ceiling_and_clamping_test() {
  auth.clamp_role(auth.Admin, auth.Admin) |> should.equal(auth.Admin)
  auth.clamp_role(auth.Admin, auth.Member) |> should.equal(auth.Member)
  auth.clamp_role(auth.Admin, auth.ReadOnly) |> should.equal(auth.ReadOnly)
  auth.clamp_role(auth.Member, auth.Admin) |> should.equal(auth.Member)
  auth.clamp_role(auth.Member, auth.ReadOnly) |> should.equal(auth.ReadOnly)
  auth.clamp_role(auth.ReadOnly, auth.Admin) |> should.equal(auth.ReadOnly)

  auth.role_allowed_for(auth.Admin, auth.Admin) |> should.be_true
  auth.role_allowed_for(auth.Member, auth.Admin) |> should.be_true
  auth.role_allowed_for(auth.ReadOnly, auth.Admin) |> should.be_true
  auth.role_allowed_for(auth.Admin, auth.Member) |> should.be_false
  auth.role_allowed_for(auth.Member, auth.Member) |> should.be_true
  auth.role_allowed_for(auth.ReadOnly, auth.Member) |> should.be_true
  auth.role_allowed_for(auth.Admin, auth.ReadOnly) |> should.be_false
  auth.role_allowed_for(auth.Member, auth.ReadOnly) |> should.be_false
  auth.role_allowed_for(auth.ReadOnly, auth.ReadOnly) |> should.be_true

  auth.mintable_roles(auth.Admin)
  |> should.equal([auth.Admin, auth.Member, auth.ReadOnly])
  auth.mintable_roles(auth.Member)
  |> should.equal([auth.Member, auth.ReadOnly])
  auth.mintable_roles(auth.ReadOnly) |> should.equal([auth.ReadOnly])
}

pub fn api_key_name_validation_test() {
  auth.valid_api_key_name("  ci-runner  ") |> should.equal(Ok("ci-runner"))
  auth.valid_api_key_name("") |> should.be_error
  auth.valid_api_key_name("   ") |> should.be_error
  auth.valid_api_key_name("bad\nname") |> should.be_error
  auth.valid_api_key_name("bad\tname") |> should.be_error
  auth.valid_api_key_name("bad\rname") |> should.be_error
  auth.valid_api_key_name(string.repeat("a", 64)) |> should.be_ok
  auth.valid_api_key_name(string.repeat("a", 65)) |> should.be_error
}

pub fn api_key_mint_and_resolve_principal_test() {
  let #(plaintext, key) =
    auth.mint_api_key("acct_1", "deploy", auth.Admin, 1000, Some(2000))
  auth.is_api_key_token(plaintext) |> should.be_true
  auth.is_api_key_token("not-a-scoped-key") |> should.be_false
  auth.is_api_key_token("nx") |> should.be_false
  auth.is_api_key_token("nxk") |> should.be_false
  string.starts_with(plaintext, "nxk_" <> key.key_prefix <> "_")
  |> should.be_true
  string.length(key.key_prefix) |> should.equal(8)
  string.starts_with(key.id, "key_") |> should.be_true
  key.token_hash |> should.equal(auth.hash_token(plaintext))
  { key.token_hash != plaintext } |> should.be_true

  auth.api_key_live(key, 1999) |> should.be_true
  auth.api_key_live(key, 2000) |> should.be_false

  let no_expiry = auth.ApiKeyRecord(..key, expires_at: None)
  auth.api_key_live(no_expiry, 9_999_999) |> should.be_true

  let active_admin =
    auth.Account(
      id: "acct_1",
      username: "alice",
      password_hash: "h",
      role: auth.Admin,
      disabled_at: None,
      created_at: 900,
      updated_at: 900,
    )
  // Active admin with admin key -> Admin principal.
  auth.resolve_api_key_principal(
    auth.ResolvedApiKey(key: key, account: active_admin),
    1500,
  )
  |> should.equal(
    Ok(auth.Principal(
      account_id: Some("acct_1"),
      username: "alice",
      role: auth.Admin,
      method: auth.ApiKey(key.id),
    )),
  )

  // Demoted account clamps admin key to member.
  let demoted = auth.Account(..active_admin, role: auth.Member)
  auth.resolve_api_key_principal(
    auth.ResolvedApiKey(key: key, account: demoted),
    1500,
  )
  |> should.equal(
    Ok(auth.Principal(
      account_id: Some("acct_1"),
      username: "alice",
      role: auth.Member,
      method: auth.ApiKey(key.id),
    )),
  )

  // Disabled account rejected.
  let disabled = auth.Account(..active_admin, disabled_at: Some(1400))
  auth.resolve_api_key_principal(
    auth.ResolvedApiKey(key: key, account: disabled),
    1500,
  )
  |> should.equal(Error(Nil))

  // Expired key rejected.
  auth.resolve_api_key_principal(
    auth.ResolvedApiKey(key: key, account: active_admin),
    2000,
  )
  |> should.equal(Error(Nil))
}
