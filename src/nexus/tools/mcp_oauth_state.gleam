//// Bounded, single-use TTL store for in-flight MCP OAuth 2.1 browser
//// authorization states (`docs/plans/mcp-oauth.md` §3, Phase 4).
////
//// Pure logic (`Store`, `put`, `consume`) is unit-tested directly without
//// clocks or actors; `start` / `start_default` wraps it in a tiny OTP actor
//// for the Mist HTTP handler (`nexus/web`).

import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/option.{type Option}
import gleam/otp/actor

/// Default pending-auth state lifetime in seconds (10 minutes).
pub const default_ttl_s = 600

/// Default maximum number of concurrent pending OAuth authorizations.
pub const default_max_entries = 256

/// One in-flight OAuth 2.1 browser authorization bound to a random `state`
/// token, the initiating admin principal, PKCE `code_verifier`, and expected
/// callback `redirect_uri`.
pub type PendingAuth {
  PendingAuth(
    server_name: String,
    server_url: String,
    owner_key: String,
    code_verifier: String,
    redirect_uri: String,
    resource_url: String,
    authorization_endpoint: String,
    token_endpoint: String,
    client_id: String,
    client_secret: Option(String),
    scopes: String,
    expires_at: Int,
  )
}

/// Errors returned when inserting a new pending-auth entry.
pub type PutError {
  TableFull
  DuplicateState
}

/// Errors returned when validating and consuming a callback `state`.
pub type ConsumeError {
  NotFound
  Expired
  UserMismatch
  RedirectUriMismatch
}

/// Pure bounded TTL store of pending OAuth states.
pub opaque type Store {
  Store(entries: Dict(String, PendingAuth), max_entries: Int, ttl_s: Int)
}

/// Create an empty store with the given capacity and TTL (seconds).
pub fn new(max_entries: Int, ttl_s: Int) -> Store {
  Store(entries: dict.new(), max_entries: max_entries, ttl_s: ttl_s)
}

/// Number of currently stored entries (including not-yet-pruned expired ones).
pub fn size(store: Store) -> Int {
  dict.size(store.entries)
}

/// Prune expired entries and insert a new pending-auth state whose expiry is
/// set to `now_s + store.ttl_s`. Fails closed with `TableFull` if the table is
/// still at capacity after pruning.
pub fn put(
  store: Store,
  state: String,
  entry: PendingAuth,
  now_s: Int,
) -> Result(Store, PutError) {
  let pruned = prune_expired(store.entries, now_s)
  case dict.has_key(pruned, state) {
    True -> Error(DuplicateState)
    False ->
      case dict.size(pruned) >= store.max_entries {
        True -> Error(TableFull)
        False -> {
          let stamped = PendingAuth(..entry, expires_at: now_s + store.ttl_s)
          Ok(Store(..store, entries: dict.insert(pruned, state, stamped)))
        }
      }
  }
}

/// Validate and consume `state` single-use.
///
/// Any matched entry is removed on first attempt (including expired,
/// wrong-user, or wrong-origin attempts) so a leaked or expired state can
/// never be replayed.
pub fn consume(
  store: Store,
  state: String,
  owner_key: String,
  expected_redirect_uri: String,
  now_s: Int,
) -> #(Result(PendingAuth, ConsumeError), Store) {
  case dict.get(store.entries, state) {
    Error(Nil) -> #(Error(NotFound), store)
    Ok(entry) -> {
      let next = Store(..store, entries: dict.delete(store.entries, state))
      case entry.expires_at <= now_s {
        True -> #(Error(Expired), next)
        False ->
          case entry.owner_key == owner_key {
            False -> #(Error(UserMismatch), next)
            True ->
              case entry.redirect_uri == expected_redirect_uri {
                False -> #(Error(RedirectUriMismatch), next)
                True -> #(Ok(entry), next)
              }
          }
      }
    }
  }
}

fn prune_expired(
  entries: Dict(String, PendingAuth),
  now_s: Int,
) -> Dict(String, PendingAuth) {
  dict.filter(entries, fn(_k, entry) { entry.expires_at > now_s })
}

// ---------------------------------------------------------------------------
// Actor wrapper for HTTP handlers
// ---------------------------------------------------------------------------

pub type Msg {
  Put(
    state: String,
    entry: PendingAuth,
    now_s: Int,
    reply: Subject(Result(Nil, PutError)),
  )
  Consume(
    state: String,
    owner_key: String,
    expected_redirect_uri: String,
    now_s: Int,
    reply: Subject(Result(PendingAuth, ConsumeError)),
  )
}

/// Start a pending-auth state actor with the given capacity and TTL (seconds).
pub fn start(max_entries: Int, ttl_s: Int) -> Subject(Msg) {
  let assert Ok(started) =
    actor.new(new(max_entries, ttl_s))
    |> actor.on_message(handle_message)
    |> actor.start
  started.data
}

/// Start a named pending-auth state actor for OTP supervision (`boot.gleam`).
pub fn start_named(
  name: process.Name(Msg),
  max_entries: Int,
  ttl_s: Int,
) -> actor.StartResult(Subject(Msg)) {
  actor.new(new(max_entries, ttl_s))
  |> actor.named(name)
  |> actor.on_message(handle_message)
  |> actor.start
}

/// Start a named pending-auth state actor with `default_max_entries` and
/// `default_ttl_s`.
pub fn start_default_named(
  name: process.Name(Msg),
) -> actor.StartResult(Subject(Msg)) {
  start_named(name, default_max_entries, default_ttl_s)
}

fn handle_message(store: Store, msg: Msg) -> actor.Next(Store, Msg) {
  case msg {
    Put(state, entry, now_s, reply) ->
      case put(store, state, entry, now_s) {
        Ok(next) -> {
          process.send(reply, Ok(Nil))
          actor.continue(next)
        }
        Error(err) -> {
          process.send(reply, Error(err))
          actor.continue(store)
        }
      }
    Consume(state, owner_key, expected_redirect_uri, now_s, reply) -> {
      let #(res, next) =
        consume(store, state, owner_key, expected_redirect_uri, now_s)
      process.send(reply, res)
      actor.continue(next)
    }
  }
}

/// Start a pending-auth state actor with `default_max_entries` and
/// `default_ttl_s`.
pub fn start_default() -> Subject(Msg) {
  start(default_max_entries, default_ttl_s)
}

const call_timeout_ms = 2000

/// Save a pending-auth entry through the actor.
pub fn save(
  subject: Subject(Msg),
  state: String,
  entry: PendingAuth,
  now_s: Int,
) -> Result(Nil, PutError) {
  actor.call(subject, call_timeout_ms, fn(reply) {
    Put(state, entry, now_s, reply)
  })
}

/// Validate and consume a pending-auth entry through the actor.
pub fn take(
  subject: Subject(Msg),
  state: String,
  owner_key: String,
  expected_redirect_uri: String,
  now_s: Int,
) -> Result(PendingAuth, ConsumeError) {
  actor.call(subject, call_timeout_ms, fn(reply) {
    Consume(state, owner_key, expected_redirect_uri, now_s, reply)
  })
}
