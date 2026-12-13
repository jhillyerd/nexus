//// Pure authentication domain (docs/plans/completed/auth.md, Phases 1 & 2):
//// - Roles (`Admin`, `Member`, `ReadOnly`), `AuthMethod`, `Principal`
//// - Stored `Account`, `AccountSession`, and `ApiKeyRecord` entities (no plaintext secrets)
//// - PBKDF2-HMAC-SHA256 password hashing and constant-time verification
//// - Session token and scoped API key (`nxk_<prefix>_<random>`) generation and SHA-256 hashing
//// - Username/password/key-name validation, permission & role-ceiling helpers,
////   `next` redirect sanitization, and `Origin` header validation
////
//// Like `nexus/node` and `nexus/bot`, this module never touches the network,
//// the store, or an actor.

import gleam/bit_array
import gleam/crypto
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

/// Default PBKDF2-HMAC-SHA256 iteration count (OWASP 2023+ recommendation).
pub const default_pbkdf2_iterations = 600_000

/// Random salt length in bytes for password hashing.
pub const pbkdf2_salt_bytes = 16

/// Derived key length in bytes for PBKDF2-HMAC-SHA256.
pub const pbkdf2_key_bytes = 32

/// Minimum password length (characters).
pub const min_password_length = 10

/// Maximum password length in UTF-8 bytes (bounds PBKDF2 CPU cost).
pub const max_password_bytes = 1024

/// Maximum username length (characters).
pub const max_username_length = 64

/// Maximum API key label length (characters).
pub const max_api_key_name_length = 64

/// Wire prefix for scoped API key bearer tokens (`nxk_<8-char-prefix>_<random>`).
pub const api_key_prefix = "nxk_"

/// Maximum accepted PBKDF2 iteration count when parsing a stored hash.
const max_pbkdf2_iterations = 5_000_000

/// Fixed dummy password hash used on unknown-username logins so timing matches
/// real verification (`default_pbkdf2_iterations` iterations of PBKDF2-SHA256).
fn dummy_password_hash() -> String {
  "pbkdf2-sha256$"
  <> int.to_string(default_pbkdf2_iterations)
  <> "$AAAAAAAAAAAAAAAAAAAAAA==$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
}

/// User role governing access across HTTP routes and the Lustre UI.
pub type Role {
  Admin
  Member
  ReadOnly
}

/// How the request authenticated.
pub type AuthMethod {
  SessionCookie(session_id: String)
  StaticToken
  ApiKey(key_id: String)
}

/// Authenticated caller identity attached to HTTP and WebSocket sessions.
pub type Principal {
  Principal(
    account_id: Option(String),
    username: String,
    role: Role,
    method: AuthMethod,
  )
}

/// A stored user account row (hash only — never plaintext passwords).
pub type Account {
  Account(
    id: String,
    username: String,
    password_hash: String,
    role: Role,
    disabled_at: Option(Int),
    created_at: Int,
    updated_at: Int,
  )
}

/// A stored browser cookie session row (token SHA-256 hash only).
pub type AccountSession {
  AccountSession(
    id: String,
    account_id: String,
    token_hash: String,
    created_at: Int,
    expires_at: Int,
    last_seen_at: Int,
  )
}

/// A joined session + account lookup result.
pub type ResolvedSession {
  ResolvedSession(session: AccountSession, account: Account)
}

/// A stored scoped API key row (SHA-256 token hash only — never plaintext).
pub type ApiKeyRecord {
  ApiKeyRecord(
    id: String,
    account_id: String,
    name: String,
    key_prefix: String,
    token_hash: String,
    role: Role,
    created_at: Int,
    expires_at: Option(Int),
    last_used_at: Option(Int),
  )
}

/// A joined API key + owning account lookup result.
pub type ResolvedApiKey {
  ResolvedApiKey(key: ApiKeyRecord, account: Account)
}

@external(erlang, "nexus_crypto_ffi", "strong_rand_bytes")
fn strong_rand_bytes(n: Int) -> Result(BitArray, Nil)

@external(erlang, "nexus_crypto_ffi", "pbkdf2_hmac_sha256")
fn pbkdf2_hmac_sha256(
  password: BitArray,
  salt: BitArray,
  iterations: Int,
  key_len: Int,
) -> Result(BitArray, Nil)

// ---------------------------------------------------------------------------
// Roles & permissions
// ---------------------------------------------------------------------------

/// Encode a `Role` to its SQL / JSON string representation.
pub fn role_to_string(role: Role) -> String {
  case role {
    Admin -> "admin"
    Member -> "member"
    ReadOnly -> "readonly"
  }
}

/// Parse a `Role` from its string representation (case-insensitive, trimmed).
pub fn role_from_string(raw: String) -> Result(Role, String) {
  case string.lowercase(string.trim(raw)) {
    "admin" -> Ok(Admin)
    "member" -> Ok(Member)
    "readonly" -> Ok(ReadOnly)
    _ -> Error("role must be admin, member, or readonly")
  }
}

/// Every authenticated role can read threads, messages, bots, and providers.
pub fn can_read(_role: Role) -> Bool {
  True
}

/// `Admin` and `Member` can create, send, stop, archive, delete, and compact
/// threads.
pub fn can_mutate_threads(role: Role) -> Bool {
  case role {
    Admin | Member -> True
    ReadOnly -> False
  }
}

/// `Admin` and `Member` can pair, list, and revoke TUI nodes.
pub fn can_manage_nodes(role: Role) -> Bool {
  case role {
    Admin | Member -> True
    ReadOnly -> False
  }
}

/// Only `Admin` can manage global Settings (Providers, Bots, Plugins, MCP,
/// Users) and write `/providers` or `/bots`.
pub fn can_admin(role: Role) -> Bool {
  case role {
    Admin -> True
    Member | ReadOnly -> False
  }
}

fn role_rank(role: Role) -> Int {
  case role {
    ReadOnly -> 0
    Member -> 1
    Admin -> 2
  }
}

/// Effective role of a scoped API key owned by an account: `min(key_role, account_role)`.
/// If an account is demoted after minting a key, the key's authority clamps
/// automatically without requiring key re-issuance.
pub fn clamp_role(key_role: Role, account_role: Role) -> Role {
  case role_rank(key_role) <= role_rank(account_role) {
    True -> key_role
    False -> account_role
  }
}

/// Can an account with `account_role` mint an API key with `requested_role`?
/// True iff `requested_role <= account_role`.
pub fn role_allowed_for(requested_role: Role, account_role: Role) -> Bool {
  role_rank(requested_role) <= role_rank(account_role)
}

/// Roles an account with `account_role` is allowed to mint, highest first.
pub fn mintable_roles(account_role: Role) -> List(Role) {
  case account_role {
    Admin -> [Admin, Member, ReadOnly]
    Member -> [Member, ReadOnly]
    ReadOnly -> [ReadOnly]
  }
}

// ---------------------------------------------------------------------------
// Validation
// ---------------------------------------------------------------------------

/// Validate and normalize a username: trimmed, 1..64 characters, ASCII
/// letters, digits, `.`, `_`, or `-`.
pub fn valid_username(raw: String) -> Result(String, String) {
  let trimmed = string.trim(raw)
  let len = string.length(trimmed)
  case len == 0 {
    True -> Error("username must not be empty")
    False ->
      case len > max_username_length {
        True ->
          Error(
            "username must be at most "
            <> int.to_string(max_username_length)
            <> " characters",
          )
        False ->
          case is_valid_username_chars(trimmed) {
            True -> Ok(trimmed)
            False ->
              Error(
                "username may only contain ASCII letters, digits, '.', '_', and '-'",
              )
          }
      }
  }
}

fn is_valid_username_chars(s: String) -> Bool {
  s
  |> string.to_utf_codepoints
  |> list.all(fn(cp) {
    let n = string.utf_codepoint_to_int(cp)
    { n >= 0x30 && n <= 0x39 }
    || { n >= 0x41 && n <= 0x5A }
    || { n >= 0x61 && n <= 0x7A }
    || n == 0x2E
    || n == 0x5F
    || n == 0x2D
  })
}

/// Validate password length policy (`>= 10` characters, `<= 1024` UTF-8 bytes).
pub fn valid_password(password: String) -> Result(Nil, String) {
  let chars = string.length(password)
  let bytes = bit_array.byte_size(<<password:utf8>>)
  case chars < min_password_length {
    True ->
      Error(
        "password must be at least "
        <> int.to_string(min_password_length)
        <> " characters",
      )
    False ->
      case bytes > max_password_bytes {
        True ->
          Error(
            "password must be at most "
            <> int.to_string(max_password_bytes)
            <> " bytes",
          )
        False -> Ok(Nil)
      }
  }
}

/// Validate and normalize an API key label: trimmed, 1..64 characters, no
/// ASCII control characters.
pub fn valid_api_key_name(raw: String) -> Result(String, String) {
  let trimmed = string.trim(raw)
  let len = string.length(trimmed)
  case len == 0 {
    True -> Error("key name must not be empty")
    False ->
      case len > max_api_key_name_length {
        True ->
          Error(
            "key name must be at most "
            <> int.to_string(max_api_key_name_length)
            <> " characters",
          )
        False ->
          case has_control_chars(trimmed) {
            True -> Error("key name must not contain control characters")
            False -> Ok(trimmed)
          }
      }
  }
}

// ---------------------------------------------------------------------------
// Password hashing (PBKDF2-HMAC-SHA256)
// ---------------------------------------------------------------------------

/// Hash a plaintext password using PBKDF2-HMAC-SHA256 with the default
/// iteration count (`default_pbkdf2_iterations`).
///
/// Format: `pbkdf2-sha256$<iterations>$<base64-salt>$<base64-dk>`.
pub fn hash_password(password: String) -> Result(String, String) {
  hash_password_with_iterations(password, default_pbkdf2_iterations)
}

/// Hash a plaintext password with an explicit PBKDF2 iteration count.
/// Useful for tests that want fast deterministic iteration counts while
/// exercising the exact same format and verifier.
pub fn hash_password_with_iterations(
  password: String,
  iterations: Int,
) -> Result(String, String) {
  use Nil <- result.try(valid_password(password))
  case iterations < 1 || iterations > max_pbkdf2_iterations {
    True -> Error("invalid PBKDF2 iteration count")
    False -> {
      use salt <- result.try(
        strong_rand_bytes(pbkdf2_salt_bytes)
        |> result.replace_error("random number generator failed"),
      )
      use dk <- result.try(
        pbkdf2_hmac_sha256(
          <<password:utf8>>,
          salt,
          iterations,
          pbkdf2_key_bytes,
        )
        |> result.replace_error("password hashing failed"),
      )
      Ok(
        "pbkdf2-sha256$"
        <> int.to_string(iterations)
        <> "$"
        <> bit_array.base64_encode(salt, True)
        <> "$"
        <> bit_array.base64_encode(dk, True),
      )
    }
  }
}

/// Verify a plaintext password against a stored `pbkdf2-sha256$...` hash in
/// constant time.
pub fn verify_password(password: String, stored_hash: String) -> Bool {
  let bytes = bit_array.byte_size(<<password:utf8>>)
  case bytes > max_password_bytes {
    True -> False
    False ->
      case string.split(stored_hash, "$") {
        ["pbkdf2-sha256", iters_s, salt_b64, dk_b64] -> {
          case
            int.parse(iters_s),
            bit_array.base64_decode(salt_b64),
            bit_array.base64_decode(dk_b64)
          {
            Ok(iters), Ok(salt), Ok(expected_dk) -> {
              let dk_len = bit_array.byte_size(expected_dk)
              case
                iters >= 1
                && iters <= max_pbkdf2_iterations
                && dk_len >= 16
                && dk_len <= 128
                && bit_array.byte_size(salt) >= 8
              {
                False -> False
                True ->
                  case
                    pbkdf2_hmac_sha256(<<password:utf8>>, salt, iters, dk_len)
                  {
                    Ok(derived) -> crypto.secure_compare(derived, expected_dk)
                    Error(Nil) -> False
                  }
              }
            }
            _, _, _ -> False
          }
        }
        _ -> False
      }
  }
}

/// Run a full-cost PBKDF2 verification against a dummy hash so unknown-username
/// login attempts consume the same CPU time as known accounts.
pub fn dummy_verify(password: String) -> Nil {
  let _ = verify_password(password, dummy_password_hash())
  Nil
}

// ---------------------------------------------------------------------------
// Account & session minting / token hashing
// ---------------------------------------------------------------------------

/// Mint a random account ID (`acct_<16 hex chars>`).
pub fn mint_account_id() -> String {
  crypto.strong_random_bytes(8)
  |> bit_array.base16_encode
  |> string.lowercase
  |> fn(hex) { "acct_" <> hex }
}

/// Hash a session token to its stored SHA-256 hex digest.
pub fn hash_token(token: String) -> String {
  crypto.hash(crypto.Sha256, <<token:utf8>>) |> bit_array.base16_encode
}

/// Mint a fresh cookie session: returns `#(plaintext_token, AccountSession)`.
/// Only `token_hash` is persisted; `plaintext_token` goes into the `Set-Cookie`
/// header once.
pub fn mint_session(
  account_id: String,
  now_s: Int,
  ttl_s: Int,
) -> #(String, AccountSession) {
  let token =
    crypto.strong_random_bytes(32) |> bit_array.base64_url_encode(False)
  let id =
    crypto.strong_random_bytes(8)
    |> bit_array.base16_encode
    |> string.lowercase
    |> fn(hex) { "sess_" <> hex }
  #(
    token,
    AccountSession(
      id: id,
      account_id: account_id,
      token_hash: hash_token(token),
      created_at: now_s,
      expires_at: now_s + ttl_s,
      last_seen_at: now_s,
    ),
  )
}

/// Is this session still valid at `now_s`?
pub fn session_live(session: AccountSession, now_s: Int) -> Bool {
  now_s < session.expires_at
}

/// Is this account enabled (not disabled)?
pub fn account_active(account: Account) -> Bool {
  option.is_none(account.disabled_at)
}

/// Does a bearer token carry the scoped API key prefix (`nxk_`)?
pub fn is_api_key_token(token: String) -> Bool {
  string.starts_with(token, api_key_prefix)
}

/// Mint a fresh scoped API key: returns `#(plaintext_token, ApiKeyRecord)`.
/// Format: `nxk_<8-char-prefix>_<random>` (32 bytes of entropy).
/// Only `token_hash` (SHA-256 hex) is persisted; `plaintext_token` is shown
/// once at creation.
pub fn mint_api_key(
  account_id: String,
  name: String,
  role: Role,
  now_s: Int,
  expires_at: Option(Int),
) -> #(String, ApiKeyRecord) {
  let id =
    crypto.strong_random_bytes(8)
    |> bit_array.base16_encode
    |> string.lowercase
    |> fn(hex) { "key_" <> hex }
  let prefix =
    crypto.strong_random_bytes(4)
    |> bit_array.base16_encode
    |> string.lowercase
  let secret =
    crypto.strong_random_bytes(32) |> bit_array.base64_url_encode(False)
  let plaintext = api_key_prefix <> prefix <> "_" <> secret
  #(
    plaintext,
    ApiKeyRecord(
      id: id,
      account_id: account_id,
      name: name,
      key_prefix: prefix,
      token_hash: hash_token(plaintext),
      role: role,
      created_at: now_s,
      expires_at: expires_at,
      last_used_at: None,
    ),
  )
}

/// Is this API key still valid at `now_s`? Keys without an expiry never expire.
pub fn api_key_live(key: ApiKeyRecord, now_s: Int) -> Bool {
  case key.expires_at {
    None -> True
    Some(exp) -> now_s < exp
  }
}

/// Resolve a joined API key + account lookup into a `Principal` at `now_s`.
/// Rejects expired keys and disabled owning accounts, and clamps the effective
/// role to `min(key.role, account.role)`.
pub fn resolve_api_key_principal(
  resolved: ResolvedApiKey,
  now_s: Int,
) -> Result(Principal, Nil) {
  case api_key_live(resolved.key, now_s) && account_active(resolved.account) {
    False -> Error(Nil)
    True ->
      Ok(Principal(
        account_id: Some(resolved.account.id),
        username: resolved.account.username,
        role: clamp_role(resolved.key.role, resolved.account.role),
        method: ApiKey(resolved.key.id),
      ))
  }
}

// ---------------------------------------------------------------------------
// Redirect & Origin safety helpers
// ---------------------------------------------------------------------------

/// Sanitize a login `next` redirect target so it can only point to a
/// same-origin relative path starting with `/` (never `//`, never `\`, never
/// control characters). Falls back to `"/"`.
pub fn sanitize_next_path(raw: Option(String)) -> String {
  case raw {
    None -> "/"
    Some(path) -> {
      let trimmed = string.trim(path)
      case
        string.starts_with(trimmed, "/")
        && !string.starts_with(trimmed, "//")
        && !string.contains(trimmed, "\\")
        && !has_control_chars(trimmed)
      {
        True -> trimmed
        False -> "/"
      }
    }
  }
}

fn has_control_chars(s: String) -> Bool {
  s
  |> string.to_utf_codepoints
  |> list.any(fn(cp) {
    let n = string.utf_codepoint_to_int(cp)
    n < 0x20 || n == 0x7F
  })
}

/// Validate an HTTP `Origin` header against the request's `Host` header and
/// optional configured `NEXUS_PUBLIC_URL`.
///
/// Accepts when:
/// - `Origin` parses as `http(s)://<authority>` with no path/query/fragment
///   and `<authority>` matches `Host` (case-insensitive, default port
///   normalized), OR
/// - `public_url` is `Some(url)` and `Origin` matches `url`'s normalized
///   `scheme://authority`.
pub fn origin_matches(
  origin: String,
  host: String,
  public_url: Option(String),
) -> Bool {
  case parse_origin(origin) {
    Error(Nil) -> False
    Ok(#(origin_scheme, origin_auth)) -> {
      let host_norm = normalize_authority(origin_scheme, string.trim(host))
      let host_ok = host_norm != "" && origin_auth == host_norm
      case public_url {
        None -> host_ok
        Some(pub_raw) ->
          case parse_url_origin(pub_raw) {
            Ok(#(pub_scheme, pub_auth)) ->
              origin_scheme == pub_scheme
              && { origin_auth == pub_auth || host_ok }
            Error(Nil) -> host_ok
          }
      }
    }
  }
}

fn parse_origin(raw: String) -> Result(#(String, String), Nil) {
  use u <- result.try(uri.parse(string.trim(raw)))
  case u.scheme, u.host, u.path, u.query, u.fragment {
    Some(scheme), Some(h), "", None, None if h != "" -> {
      let s = string.lowercase(scheme)
      case s == "http" || s == "https" {
        True -> Ok(#(s, format_authority(s, h, u.port)))
        False -> Error(Nil)
      }
    }
    _, _, _, _, _ -> Error(Nil)
  }
}

fn parse_url_origin(raw: String) -> Result(#(String, String), Nil) {
  use u <- result.try(uri.parse(string.trim(raw)))
  case u.scheme, u.host {
    Some(scheme), Some(h) if h != "" -> {
      let s = string.lowercase(scheme)
      case s == "http" || s == "https" {
        True -> Ok(#(s, format_authority(s, h, u.port)))
        False -> Error(Nil)
      }
    }
    _, _ -> Error(Nil)
  }
}

fn format_authority(scheme: String, host: String, port: Option(Int)) -> String {
  let h = string.lowercase(host)
  case scheme, port {
    "http", Some(80) -> h
    "https", Some(443) -> h
    _, None -> h
    _, Some(p) -> h <> ":" <> int.to_string(p)
  }
}

fn normalize_authority(scheme: String, raw_host: String) -> String {
  case raw_host {
    "" -> ""
    _ ->
      case uri.parse(scheme <> "://" <> raw_host) {
        Ok(u) ->
          case u.host, u.path, u.query, u.fragment {
            Some(h), "", None, None if h != "" ->
              format_authority(scheme, h, u.port)
            _, _, _, _ -> ""
          }
        Error(Nil) -> ""
      }
  }
}
