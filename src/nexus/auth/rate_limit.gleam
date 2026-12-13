//// In-memory sliding-window login rate limiter (docs/plans/completed/auth.md §1.3).
////
//// Pure logic (`Limiter`, `check_and_record`, `reset`) is unit-tested directly
//// without clocks or actors; `start` wraps it in a tiny OTP actor for the HTTP
//// handler.

import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/otp/actor

/// Default maximum failed/attempted logins per key within `default_window_s`.
pub const default_max_attempts = 10

/// Default sliding window duration in seconds (15 minutes).
pub const default_window_s = 900

/// Pure sliding-window rate limiter state.
pub opaque type Limiter {
  Limiter(
    buckets: Dict(String, List(Int)),
    max_attempts: Int,
    window_s: Int,
    last_pruned_s: Int,
  )
}

/// Create a new empty rate limiter.
pub fn new(max_attempts: Int, window_s: Int) -> Limiter {
  Limiter(
    buckets: dict.new(),
    max_attempts: max_attempts,
    window_s: window_s,
    last_pruned_s: 0,
  )
}

/// Check whether `key` is allowed at `now_s` and, if allowed, record the
/// attempt. Returns `#(True, next)` when permitted or `#(False, next)` when
/// rate-limited.
pub fn check_and_record(
  limiter: Limiter,
  key: String,
  now_s: Int,
) -> #(Bool, Limiter) {
  let cutoff = now_s - limiter.window_s
  let #(buckets, last_pruned_s) =
    maybe_prune_all(limiter.buckets, cutoff, now_s, limiter.last_pruned_s)
  let recent =
    dict.get(buckets, key)
    |> fn(res) {
      case res {
        Ok(stamps) -> list.filter(stamps, fn(t) { t > cutoff })
        Error(_) -> []
      }
    }
  case list.length(recent) >= limiter.max_attempts {
    True -> #(
      False,
      Limiter(
        ..limiter,
        buckets: dict.insert(buckets, key, recent),
        last_pruned_s: last_pruned_s,
      ),
    )
    False -> #(
      True,
      Limiter(
        ..limiter,
        buckets: dict.insert(buckets, key, [now_s, ..recent]),
        last_pruned_s: last_pruned_s,
      ),
    )
  }
}

/// Clear recorded attempts for `key` (called after a successful login).
pub fn reset(limiter: Limiter, key: String) -> Limiter {
  Limiter(..limiter, buckets: dict.delete(limiter.buckets, key))
}

fn maybe_prune_all(
  buckets: Dict(String, List(Int)),
  cutoff: Int,
  now_s: Int,
  last_pruned_s: Int,
) -> #(Dict(String, List(Int)), Int) {
  case dict.size(buckets) > 256 && now_s - last_pruned_s >= 60 {
    False -> #(buckets, last_pruned_s)
    True -> {
      let pruned =
        dict.fold(buckets, dict.new(), fn(acc, key, stamps) {
          case list.filter(stamps, fn(t) { t > cutoff }) {
            [] -> acc
            kept -> dict.insert(acc, key, kept)
          }
        })
      #(pruned, now_s)
    }
  }
}

// ---------------------------------------------------------------------------
// Actor wrapper for HTTP handlers
// ---------------------------------------------------------------------------

pub type Msg {
  Check(key: String, now_s: Int, reply: Subject(Bool))
  Reset(key: String)
}

/// Start a rate limiter actor with the given limit and window (seconds).
pub fn start(max_attempts: Int, window_s: Int) -> Subject(Msg) {
  let assert Ok(started) =
    actor.new(new(max_attempts, window_s))
    |> actor.on_message(fn(state, msg) {
      case msg {
        Check(key, now_s, reply) -> {
          let #(ok, next) = check_and_record(state, key, now_s)
          process.send(reply, ok)
          actor.continue(next)
        }
        Reset(key) -> actor.continue(reset(state, key))
      }
    })
    |> actor.start
  started.data
}

/// Call timeout for limiter round-trips. On timeout `actor.call` exits and
/// the login request fails closed (500) — intentional for a login limiter.
const call_timeout_ms = 2000

/// Check and record an attempt through the actor.
pub fn allow(subject: Subject(Msg), key: String, now_s: Int) -> Bool {
  actor.call(subject, call_timeout_ms, fn(reply) { Check(key, now_s, reply) })
}

/// Clear a key's bucket through the actor (fire-and-forget).
pub fn clear(subject: Subject(Msg), key: String) -> Nil {
  process.send(subject, Reset(key))
}
