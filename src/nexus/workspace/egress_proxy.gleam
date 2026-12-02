//// SSRF-guarded HTTP/HTTPS egress proxy for sandboxed local workspaces
//// (docs/plans/completed/workspace-sandbox.md, Phase 3).
////
//// Leaf module (imports only stdlib + FFI) so both `nexus/bot` (domain
//// validation) and `nexus/workspace` (sandboxed `bash` execution) can depend on it
//// without introducing cycles.
////
//// Security invariants:
//// - Unconditional SSRF protection on all public entrypoints (`start_tcp`,
////   `start_unix`; the `@internal` `*_with_policy` helpers exist solely for
////   offline tests and `nexus/workspace/verify`): every target hostname resolves ALL
////   A + AAAA records, refuses if ANY resolved address is loopback, RFC1918,
////   link-local / metadata, CGNAT/Tailscale, ULA, multicast, reserved,
////   IANA special-use, or IPv4-mapped private IPv6, and connects directly to
////   the validated IP tuple (immune to DNS rebinding).
//// - Optional domain allowlist: empty = public internet (still SSRF-checked);
////   non-empty = exact (`example.com`) or subdomain wildcard (`*.example.com`,
////   matching `a.example.com` and `a.b.example.com`, not `example.com` itself).
////   Validation is structural DNS syntax only (no Public Suffix List check):
////   operators should avoid overly broad multi-tenant suffixes such as
////   `*.github.io`, `*.amazonaws.com`, or `*.co.uk`.
//// - Transport isolation:
////   - `bwrap`: ephemeral Unix domain socket inside a `0700` temp dir (`0600`
////     socket) bind-mounted into `--unshare-net` at `/run/nexus-proxy.sock`,
////     bridged to private in-namespace `127.0.0.1:3128`.
////   - `nono` / unsandboxed: ephemeral `127.0.0.1:<port>` loopback listener
////     protected by a random per-command Basic `Proxy-Authorization` token
////     (constant-time verified).
//// - Zero-leak lifecycle: the acceptor monitors the calling turn-worker PID
////   and tears down the listener, active handlers, and Unix socket path even
////   if the worker crashes or is killed.

import gleam/erlang/process.{type Pid}
import gleam/list
import gleam/result
import gleam/string

/// An active per-command egress proxy listener.
pub type ProxyHandle {
  TcpProxy(pid: Pid, port: Int, token: String)
  UnixProxy(pid: Pid, socket_path: String)
}

@external(erlang, "nexus_egress_proxy_ffi", "start_tcp")
fn ffi_start_tcp(
  domains: List(String),
  allow_private: Bool,
) -> Result(#(Pid, Int, String), String)

@external(erlang, "nexus_egress_proxy_ffi", "start_unix")
fn ffi_start_unix(
  domains: List(String),
  allow_private: Bool,
) -> Result(#(Pid, String), String)

@external(erlang, "nexus_egress_proxy_ffi", "stop")
fn ffi_stop(pid: Pid) -> Nil

@external(erlang, "nexus_egress_proxy_ffi", "stop_unix")
fn ffi_stop_unix(pid: Pid, socket_path: String) -> Nil

/// Exposed for offline unit tests to pin the FFI's exact IP classification
/// (IPv4, IPv6, IPv4-mapped, NAT64, multicast, CGNAT, loopback, RFC1918).
@external(erlang, "nexus_egress_proxy_ffi", "is_private_ip_string")
pub fn is_private_ip_string(address: String) -> Bool

/// Single source of truth for domain allowlist matching (delegates directly
/// to the Erlang FFI enforcement function so validation/tests and runtime
/// proxy enforcement can never drift):
/// - Empty allowlist → `True` (public internet allowed; SSRF still applies).
/// - Exact `"example.com"` matches `"example.com"` (case-insensitive, trailing
///   dot stripped).
/// - Wildcard `"*.example.com"` matches any subdomain (`"a.example.com"`,
///   `"a.b.example.com"`), not `"example.com"` itself.
@external(erlang, "nexus_egress_proxy_ffi", "domain_allowed")
pub fn domain_allowed(host: String, allowlist: List(String)) -> Bool

/// Start a loopback TCP egress proxy with a fresh per-invocation auth token
/// and unconditional SSRF protection.
pub fn start_tcp(domains domains: List(String)) -> Result(ProxyHandle, String) {
  start_tcp_with_policy(domains: domains, allow_private: False)
}

/// Start a Unix domain socket egress proxy for bind-mounting into `bwrap`
/// with unconditional SSRF protection.
pub fn start_unix(
  domains domains: List(String),
) -> Result(ProxyHandle, String) {
  start_unix_with_policy(domains: domains, allow_private: False)
}

/// Internal test/verifier entrypoint allowing private/loopback targets so
/// offline suites can test proxy forwarding without touching the internet.
@internal
pub fn start_tcp_with_policy(
  domains domains: List(String),
  allow_private allow_private: Bool,
) -> Result(ProxyHandle, String) {
  use #(pid, port, token) <- result.try(ffi_start_tcp(domains, allow_private))
  Ok(TcpProxy(pid: pid, port: port, token: token))
}

/// Internal test/verifier entrypoint allowing private/loopback targets on the
/// Unix-socket proxy.
@internal
pub fn start_unix_with_policy(
  domains domains: List(String),
  allow_private allow_private: Bool,
) -> Result(ProxyHandle, String) {
  use #(pid, socket_path) <- result.try(ffi_start_unix(domains, allow_private))
  Ok(UnixProxy(pid: pid, socket_path: socket_path))
}

/// Stop a running proxy and synchronously clean up its listener and socket.
pub fn stop(handle: ProxyHandle) -> Nil {
  case handle {
    TcpProxy(pid: pid, ..) -> ffi_stop(pid)
    UnixProxy(pid: pid, socket_path: path) -> ffi_stop_unix(pid, path)
  }
}

/// Validate and normalize one domain allowlist pattern.
///
/// Accepts exact hostnames (`api.github.com`) and leading subdomain wildcards
/// (`*.pypi.org`). Rejects schemes, paths, ports, userinfo, whitespace, bare
/// wildcards (`*`, `*.`), IP literals, single-label hosts, empty labels, and
/// non-DNS characters.
///
/// Note: validation enforces DNS syntax only and does not consult a Public
/// Suffix List, so operators should avoid broad multi-tenant suffixes like
/// `*.github.io`, `*.amazonaws.com`, or `*.co.uk`.
pub fn validate_domain(raw: String) -> Result(String, String) {
  let trimmed = string.trim(raw) |> string.lowercase
  case trimmed {
    "" -> Error("domain allowlist entries must not be blank")
    _ -> {
      let #(wildcard, host) = case string.starts_with(trimmed, "*.") {
        True -> #(True, string.drop_start(trimmed, 2))
        False -> #(False, trimmed)
      }
      use Nil <- result.try(
        case
          string.contains(host, "://")
          || string.contains(host, "/")
          || string.contains(host, ":")
          || string.contains(host, "@")
          || string.contains(host, "?")
          || string.contains(host, "#")
          || string.contains(host, "*")
          || string.contains(host, " ")
          || string.contains(host, "\t")
          || string.contains(host, "\n")
          || string.contains(host, "\r")
        {
          True ->
            Error(
              "invalid domain pattern '"
              <> trimmed
              <> "' (expected hostname like example.com or *.example.com)",
            )
          False -> Ok(Nil)
        },
      )
      use Nil <- result.try(case string.length(host) > 253 {
        True -> Error("domain pattern too long: " <> trimmed)
        False -> Ok(Nil)
      })
      let labels = string.split(host, ".")
      case labels {
        [_] | [] ->
          Error(
            "invalid domain pattern '"
            <> trimmed
            <> "' (must include at least one dot, e.g. example.com)",
          )
        _ ->
          case list.all(labels, valid_dns_label) {
            False ->
              Error(
                "invalid domain pattern '" <> trimmed <> "' (invalid DNS label)",
              )
            True ->
              // Reject bare numeric IPv4 literals (all labels digits) so the
              // domain allowlist cannot be confused with an IP allowlist.
              case list.all(labels, all_digits) {
                True ->
                  Error(
                    "invalid domain pattern '"
                    <> trimmed
                    <> "' (use hostnames, not IP addresses)",
                  )
                False ->
                  case wildcard {
                    True -> Ok("*." <> host)
                    False -> Ok(host)
                  }
              }
          }
      }
    }
  }
}

/// Validate, normalize, and deduplicate a domain allowlist (preserving
/// first-seen order).
pub fn validate_domains(domains: List(String)) -> Result(List(String), String) {
  use normalized <- result.try(list.try_map(domains, validate_domain))
  Ok(list.unique(normalized))
}

fn valid_dns_label(label: String) -> Bool {
  let len = string.length(label)
  len >= 1
  && len <= 63
  && !string.starts_with(label, "-")
  && !string.ends_with(label, "-")
  && list.all(string.to_utf_codepoints(label), fn(cp) {
    let n = string.utf_codepoint_to_int(cp)
    { n >= 97 && n <= 122 } || { n >= 48 && n <= 57 } || n == 45
  })
}

fn all_digits(label: String) -> Bool {
  label != ""
  && list.all(string.to_utf_codepoints(label), fn(cp) {
    let n = string.utf_codepoint_to_int(cp)
    n >= 48 && n <= 57
  })
}
