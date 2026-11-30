//// Offline tests for workspace-sandbox Phase 3:
//// - Egress proxy domain validation, allowlist matching, and private-IP SSRF
////   classification
//// - Live offline TCP loopback and Unix-socket HTTP + CONNECT egress proxy
////   enforcement (auth, SSRF, domain allowlist, header stripping, cleanup)
//// - Pure `env.build_spawn_plan_with_network` across `bwrap`, `nono`, and
////   `none` × `Offline`, `Host`, and `Proxy` network postures

import gleam/bit_array
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import nexus/workspace
import nexus/workspace/egress_proxy
import simplifile

@external(erlang, "egress_proxy_test_ffi", "start_http_target")
fn start_http_target() -> Result(#(Pid, Int), String)

@external(erlang, "egress_proxy_test_ffi", "start_inspect_http_target")
fn start_inspect_http_target() -> Result(#(Pid, Int), String)

@external(erlang, "egress_proxy_test_ffi", "start_echo_target")
fn start_echo_target() -> Result(#(Pid, Int), String)

@external(erlang, "egress_proxy_test_ffi", "stop_target")
fn stop_target(pid: Pid) -> Nil

@external(erlang, "egress_proxy_test_ffi", "tcp_exchange")
fn tcp_exchange(
  host: String,
  port: Int,
  payload: String,
) -> Result(String, String)

@external(erlang, "egress_proxy_test_ffi", "unix_exchange")
fn unix_exchange(sock_path: String, payload: String) -> Result(String, String)

@external(erlang, "egress_proxy_test_ffi", "connect_exchange")
fn connect_exchange(
  host: String,
  port: Int,
  connect_req: String,
  tunnel_payload: String,
) -> Result(#(String, String), String)

@external(erlang, "egress_proxy_test_ffi", "unix_connect_exchange")
fn unix_connect_exchange(
  sock_path: String,
  connect_req: String,
  tunnel_payload: String,
) -> Result(#(String, String), String)

fn basic_auth_header(token: String) -> String {
  let encoded = bit_array.base64_encode(<<"nexus:":utf8, token:utf8>>, True)
  "Proxy-Authorization: Basic " <> encoded <> "\r\n"
}

// ---------------------------------------------------------------------------
// Domain validation & matching
// ---------------------------------------------------------------------------

pub fn validate_domains_accepts_and_normalizes_test() {
  egress_proxy.validate_domains([
    "  API.GitHub.COM  ",
    "*.PyPI.org",
    "api.github.com",
    "sub-1.example.co.uk",
  ])
  |> should.equal(Ok(["api.github.com", "*.pypi.org", "sub-1.example.co.uk"]))

  egress_proxy.validate_domains([])
  |> should.equal(Ok([]))
}

pub fn validate_domains_rejects_malformed_entries_test() {
  let bad = [
    "",
    "   ",
    "https://example.com",
    "http://example.com",
    "example.com/path",
    "example.com:443",
    "user@example.com",
    "example.com?q=1",
    "*",
    "*.",
    "*.com",
    "a.*.example.com",
    ".example.com",
    "example.com.",
    "-bad.example.com",
    "bad-.example.com",
    "a..b.com",
    "localhost",
    "127.0.0.1",
    "1.1.1.1",
    "bad host.com",
    "bad_underscore.com",
  ]
  list.each(bad, fn(entry) {
    let assert Error(_) = egress_proxy.validate_domain(entry)
  })
}

pub fn domain_allowed_semantics_test() {
  // Empty allowlist = public internet (SSRF still enforces IP rules).
  egress_proxy.domain_allowed("anything.example.org", []) |> should.be_true

  let list_ = ["api.github.com", "*.pypi.org"]
  egress_proxy.domain_allowed("api.github.com", list_) |> should.be_true
  egress_proxy.domain_allowed("API.GITHUB.COM.", list_) |> should.be_true
  egress_proxy.domain_allowed("sub.api.github.com", list_) |> should.be_false
  egress_proxy.domain_allowed("files.pypi.org", list_) |> should.be_true
  egress_proxy.domain_allowed("a.b.pypi.org", list_) |> should.be_true
  egress_proxy.domain_allowed("pypi.org", list_) |> should.be_false
  egress_proxy.domain_allowed("evilpypi.org", list_) |> should.be_false
  egress_proxy.domain_allowed("127.0.0.1", list_) |> should.be_false
}

pub fn is_private_ip_classification_test() {
  let private_ips = [
    "127.0.0.1",
    "127.255.255.254",
    "0.0.0.0",
    "10.0.0.1",
    "172.16.0.1",
    "172.31.255.254",
    "192.168.1.1",
    "192.0.0.1",
    "192.0.2.1",
    "198.18.0.1",
    "198.19.255.254",
    "198.51.100.1",
    "203.0.113.1",
    "169.254.169.254",
    "100.64.0.1",
    "100.100.100.100",
    "100.127.255.254",
    "224.0.0.1",
    "255.255.255.255",
    "::",
    "::1",
    "fe80::1",
    "fc00::1",
    "fd12:3456::1",
    "ff02::1",
    "2001:db8::1",
    "::ffff:127.0.0.1",
    "::ffff:10.0.0.1",
    "::ffff:169.254.169.254",
    "64:ff9b::10.0.0.1",
    "not-an-ip",
  ]
  list.each(private_ips, fn(ip) {
    egress_proxy.is_private_ip_string(ip) |> should.be_true
  })

  let public_ips = [
    "1.1.1.1",
    "8.8.8.8",
    "93.184.216.34",
    "172.15.255.255",
    "172.32.0.1",
    "100.63.255.255",
    "100.128.0.1",
    "2606:4700:4700::1111",
    "::ffff:1.1.1.1",
  ]
  list.each(public_ips, fn(ip) {
    egress_proxy.is_private_ip_string(ip) |> should.be_false
  })
}

// ---------------------------------------------------------------------------
// Live offline TCP & Unix egress proxy enforcement
// ---------------------------------------------------------------------------

pub fn tcp_proxy_enforces_auth_ssrf_and_allowlist_test() {
  let assert Ok(#(http_pid, http_port)) = start_http_target()
  let assert Ok(#(echo_pid, echo_port)) = start_echo_target()

  // 1. Production SSRF posture (`start_tcp` unconditionally blocks private
  //    targets): blocks 127.0.0.1 on both HTTP and CONNECT, and requires
  //    valid Proxy-Authorization.
  let assert Ok(egress_proxy.TcpProxy(_, p1, tok1) as h1) =
    egress_proxy.start_tcp(domains: [])

  let http_req =
    "GET http://127.0.0.1:"
    <> int.to_string(http_port)
    <> "/ping HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"

  // Missing auth -> 407.
  let assert Ok(no_auth_resp) = tcp_exchange("127.0.0.1", p1, http_req)
  string.contains(no_auth_resp, "407 Proxy Authentication Required")
  |> should.be_true

  // Wrong auth -> 407.
  let wrong_auth_req =
    "GET http://127.0.0.1:"
    <> int.to_string(http_port)
    <> "/ping HTTP/1.1\r\nHost: 127.0.0.1\r\n"
    <> basic_auth_header("wrong-token")
    <> "\r\n"
  let assert Ok(wrong_resp) = tcp_exchange("127.0.0.1", p1, wrong_auth_req)
  string.contains(wrong_resp, "407 Proxy Authentication Required")
  |> should.be_true

  // Valid auth against loopback target -> 403 SSRF blocked.
  let ssrf_http_req =
    "GET http://127.0.0.1:"
    <> int.to_string(http_port)
    <> "/ping HTTP/1.1\r\nHost: 127.0.0.1\r\n"
    <> basic_auth_header(tok1)
    <> "\r\n"
  let assert Ok(ssrf_http_resp) = tcp_exchange("127.0.0.1", p1, ssrf_http_req)
  string.contains(ssrf_http_resp, "403 Forbidden") |> should.be_true

  let ssrf_connect_req =
    "CONNECT 127.0.0.1:"
    <> int.to_string(echo_port)
    <> " HTTP/1.1\r\nHost: 127.0.0.1:"
    <> int.to_string(echo_port)
    <> "\r\n"
    <> basic_auth_header(tok1)
    <> "\r\n"
  let assert Ok(#(ssrf_c_head, _)) =
    connect_exchange("127.0.0.1", p1, ssrf_connect_req, "hi")
  string.contains(ssrf_c_head, "403 Forbidden") |> should.be_true

  // Non-HTTP scheme & userinfo rejected with 400.
  let file_req =
    "GET file:///etc/passwd HTTP/1.1\r\nHost: localhost\r\n"
    <> basic_auth_header(tok1)
    <> "\r\n"
  let assert Ok(file_resp) = tcp_exchange("127.0.0.1", p1, file_req)
  string.contains(file_resp, "400 Bad Request") |> should.be_true

  let userinfo_req =
    "GET http://user:pass@localhost/ HTTP/1.1\r\nHost: localhost\r\n"
    <> basic_auth_header(tok1)
    <> "\r\n"
  let assert Ok(userinfo_resp) = tcp_exchange("127.0.0.1", p1, userinfo_req)
  string.contains(userinfo_resp, "400 Bad Request") |> should.be_true

  egress_proxy.stop(h1)

  // 2. Allowlist + relay test (`allow_private: True`, `domains: ["localhost"]`).
  let assert Ok(egress_proxy.TcpProxy(_, p2, tok2) as h2) =
    egress_proxy.start_tcp_with_policy(
      domains: ["localhost"],
      allow_private: True,
    )

  // Allowed HTTP GET succeeds and strips Proxy-Authorization before upstream.
  let ok_http_req =
    "GET http://localhost:"
    <> int.to_string(http_port)
    <> "/ping HTTP/1.1\r\nHost: localhost:"
    <> int.to_string(http_port)
    <> "\r\n"
    <> basic_auth_header(tok2)
    <> "\r\n"
  let assert Ok(ok_http_resp) = tcp_exchange("127.0.0.1", p2, ok_http_req)
  string.contains(ok_http_resp, "200 OK") |> should.be_true
  string.contains(ok_http_resp, "pong") |> should.be_true
  string.contains(ok_http_resp, "leaked_proxy_auth") |> should.be_false

  // Allowed CONNECT tunnels bytes bidirectionally.
  let ok_connect_req =
    "CONNECT localhost:"
    <> int.to_string(echo_port)
    <> " HTTP/1.1\r\nHost: localhost:"
    <> int.to_string(echo_port)
    <> "\r\n"
    <> basic_auth_header(tok2)
    <> "\r\n"
  let assert Ok(#(c_head, c_body)) =
    connect_exchange("127.0.0.1", p2, ok_connect_req, "tunnel-data")
  string.contains(c_head, "200 Connection Established") |> should.be_true
  c_body |> should.equal("echo:tunnel-data")

  // Disallowed domain rejected with 403 on both HTTP and CONNECT.
  let denied_http_req =
    "GET http://blocked.example/ HTTP/1.1\r\nHost: blocked.example\r\n"
    <> basic_auth_header(tok2)
    <> "\r\n"
  let assert Ok(denied_http_resp) =
    tcp_exchange("127.0.0.1", p2, denied_http_req)
  string.contains(denied_http_resp, "403 Forbidden") |> should.be_true

  let denied_connect_req =
    "CONNECT blocked.example:443 HTTP/1.1\r\nHost: blocked.example:443\r\n"
    <> basic_auth_header(tok2)
    <> "\r\n"
  let assert Ok(#(denied_c_head, _)) =
    connect_exchange("127.0.0.1", p2, denied_connect_req, "hi")
  string.contains(denied_c_head, "403 Forbidden") |> should.be_true

  egress_proxy.stop(h2)
  stop_target(http_pid)
  stop_target(echo_pid)
}

pub fn unix_proxy_enforces_ssrf_relays_and_cleans_up_socket_test() {
  let assert Ok(#(http_pid, http_port)) = start_http_target()
  let assert Ok(#(echo_pid, echo_port)) = start_echo_target()

  // 1. SSRF refusal over Unix socket (no HTTP auth required; UID-confined).
  let assert Ok(egress_proxy.UnixProxy(_, sock1) as h1) =
    egress_proxy.start_unix(domains: [])
  let ssrf_req =
    "GET http://127.0.0.1:"
    <> int.to_string(http_port)
    <> "/ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
  let assert Ok(ssrf_resp) = unix_exchange(sock1, ssrf_req)
  string.contains(ssrf_resp, "403 Forbidden") |> should.be_true
  egress_proxy.stop(h1)
  // Socket file cleaned up synchronously by stop().
  simplifile.file_info(sock1) |> should.be_error

  // 2. Allowed HTTP + CONNECT relay over Unix socket.
  let assert Ok(egress_proxy.UnixProxy(_, sock2) as h2) =
    egress_proxy.start_unix_with_policy(
      domains: ["localhost"],
      allow_private: True,
    )
  let ok_req =
    "GET http://localhost:"
    <> int.to_string(http_port)
    <> "/ping HTTP/1.1\r\nHost: localhost\r\n\r\n"
  let assert Ok(ok_resp) = unix_exchange(sock2, ok_req)
  string.contains(ok_resp, "200 OK") |> should.be_true
  string.contains(ok_resp, "pong") |> should.be_true

  let ok_connect =
    "CONNECT localhost:"
    <> int.to_string(echo_port)
    <> " HTTP/1.1\r\nHost: localhost\r\n\r\n"
  let assert Ok(#(c_head, c_body)) =
    unix_connect_exchange(sock2, ok_connect, "uds-tunnel")
  string.contains(c_head, "200 Connection Established") |> should.be_true
  c_body |> should.equal("echo:uds-tunnel")

  egress_proxy.stop(h2)
  simplifile.file_info(sock2) |> should.be_error
  stop_target(http_pid)
  stop_target(echo_pid)
}

pub fn unix_proxy_cleans_up_socket_on_caller_crash_test() {
  let reply = process.new_subject()
  let worker =
    process.spawn_unlinked(fn() {
      let assert Ok(egress_proxy.UnixProxy(_, sock_path)) =
        egress_proxy.start_unix(domains: [])
      process.send(reply, sock_path)
      process.sleep(60_000)
    })
  let assert Ok(sock_path) = process.receive(reply, 5000)
  simplifile.file_info(sock_path) |> should.be_ok
  process.kill(worker)
  // Wait briefly for the proxy manager's `'DOWN'` monitor to remove the socket.
  wait_socket_gone(sock_path, 40)
}

fn wait_socket_gone(path: String, attempts: Int) -> Nil {
  case simplifile.file_info(path), attempts {
    Error(_), _ -> Nil
    Ok(_), 0 ->
      panic as { "unix proxy socket leaked after caller crash: " <> path }
    Ok(_), n -> {
      process.sleep(25)
      wait_socket_gone(path, n - 1)
    }
  }
}

pub fn tcp_proxy_returns_502_on_unreachable_target_test() {
  // Bind and synchronously stop a target to get an unused loopback port.
  let assert Ok(#(tmp_pid, dead_port)) = start_echo_target()
  stop_target(tmp_pid)

  let assert Ok(egress_proxy.TcpProxy(_, proxy_port, tok) as handle) =
    egress_proxy.start_tcp_with_policy(
      domains: ["localhost"],
      allow_private: True,
    )
  let req =
    "GET http://localhost:"
    <> int.to_string(dead_port)
    <> "/ HTTP/1.1\r\nHost: localhost\r\n"
    <> basic_auth_header(tok)
    <> "\r\n"
  let assert Ok(resp) = tcp_exchange("127.0.0.1", proxy_port, req)
  string.contains(resp, "502 Bad Gateway") |> should.be_true
  egress_proxy.stop(handle)
}

pub fn tcp_proxy_rejects_oversized_headers_with_431_test() {
  let assert Ok(egress_proxy.TcpProxy(_, proxy_port, _tok) as handle) =
    egress_proxy.start_tcp(domains: [])
  // Exceed ?MAX_HEADER_BYTES (64 KiB) without terminating header block.
  let oversized =
    "GET http://example.com/ HTTP/1.1\r\nX-Pad: "
    <> string.repeat("a", 70_000)
    <> "\r\n\r\n"
  let assert Ok(resp) = tcp_exchange("127.0.0.1", proxy_port, oversized)
  string.contains(resp, "431 Request Header Fields Too Large") |> should.be_true
  egress_proxy.stop(handle)
}

pub fn http_proxy_regenerates_host_and_enforces_request_framing_test() {
  let assert Ok(#(inspect_pid, inspect_port)) = start_inspect_http_target()
  let assert Ok(egress_proxy.TcpProxy(_, proxy_port, tok) as handle) =
    egress_proxy.start_tcp_with_policy(
      domains: ["localhost"],
      allow_private: True,
    )
  let expected_host = "Host: localhost:" <> int.to_string(inspect_port)

  // 1. Mismatched client Host header is replaced by the authorized URI's
  //    authority, and pipelined trailing bytes after a bodyless GET are never
  //    forwarded to upstream.
  let spoof_and_pipeline =
    "GET http://localhost:"
    <> int.to_string(inspect_port)
    <> "/check HTTP/1.1\r\nHost: evil.example\r\n"
    <> basic_auth_header(tok)
    <> "\r\nGET /smuggled HTTP/1.1\r\nHost: evil.example\r\n\r\n"
  let assert Ok(resp1) =
    tcp_exchange("127.0.0.1", proxy_port, spoof_and_pipeline)
  string.contains(resp1, "200 OK") |> should.be_true
  string.contains(resp1, expected_host) |> should.be_true
  string.contains(resp1, "evil.example") |> should.be_false
  string.contains(resp1, "/smuggled") |> should.be_false

  // 2. Content-Length POST forwards exact body bytes and drops trailing bytes.
  let fixed_post =
    "POST http://localhost:"
    <> int.to_string(inspect_port)
    <> "/submit HTTP/1.1\r\nHost: spoofed.example\r\nContent-Length: 5\r\n"
    <> basic_auth_header(tok)
    <> "\r\nhelloEXTRA_SMUGGLED"
  let assert Ok(resp2) = tcp_exchange("127.0.0.1", proxy_port, fixed_post)
  string.contains(resp2, "200 OK") |> should.be_true
  string.contains(resp2, expected_host) |> should.be_true
  string.contains(resp2, "hello") |> should.be_true
  string.contains(resp2, "EXTRA_SMUGGLED") |> should.be_false

  // 3. Chunked POST forwards the exact chunked body and stops at 0\r\n\r\n.
  let chunked_post =
    "POST http://localhost:"
    <> int.to_string(inspect_port)
    <> "/chunked HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n"
    <> basic_auth_header(tok)
    <> "\r\n5\r\nhello\r\n0\r\n\r\nGET /after-chunk HTTP/1.1\r\n\r\n"
  let assert Ok(resp3) = tcp_exchange("127.0.0.1", proxy_port, chunked_post)
  string.contains(resp3, "200 OK") |> should.be_true
  string.contains(resp3, "5\r\nhello\r\n0\r\n\r\n") |> should.be_true
  string.contains(resp3, "/after-chunk") |> should.be_false

  // 4. Ambiguous TE + CL and conflicting Content-Length headers are rejected
  //    with 400 Bad Request before dialing upstream.
  let ambiguous_req =
    "POST http://localhost:"
    <> int.to_string(inspect_port)
    <> "/ambig HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n"
    <> basic_auth_header(tok)
    <> "\r\n0\r\n\r\n"
  let assert Ok(resp4) = tcp_exchange("127.0.0.1", proxy_port, ambiguous_req)
  string.contains(resp4, "400 Bad Request") |> should.be_true

  let conflicting_cl =
    "POST http://localhost:"
    <> int.to_string(inspect_port)
    <> "/cl HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\nContent-Length: 9\r\n"
    <> basic_auth_header(tok)
    <> "\r\nhello"
  let assert Ok(resp5) = tcp_exchange("127.0.0.1", proxy_port, conflicting_cl)
  string.contains(resp5, "400 Bad Request") |> should.be_true

  // 5. Chunked line containing a bare LF inside a chunk extension is rejected
  //    with 400 Bad Request instead of forwarding smuggled bytes.
  let bare_lf_chunk =
    "POST http://localhost:"
    <> int.to_string(inspect_port)
    <> "/bare-lf HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n"
    <> basic_auth_header(tok)
    <> "\r\n0;x\n\r\nGET /smuggled HTTP/1.1\r\n\r\n"
  let assert Ok(resp6) = tcp_exchange("127.0.0.1", proxy_port, bare_lf_chunk)
  string.contains(resp6, "400 Bad Request") |> should.be_true

  egress_proxy.stop(handle)
  stop_target(inspect_pid)
}

// ---------------------------------------------------------------------------
// Pure `env.build_spawn_plan_with_network` tests across backends
// ---------------------------------------------------------------------------

fn fhs_host_probe(with_python3: Bool) -> workspace.HostProbe {
  workspace.HostProbe(
    resolve: fn(bin) {
      case bin {
        "bwrap" -> Ok("/usr/bin/bwrap")
        "nono" -> Ok("/usr/bin/nono")
        "bash" -> Ok("/usr/bin/bash")
        "setsid" -> Ok("/usr/bin/setsid")
        "prlimit" -> Ok("/usr/bin/prlimit")
        "python3" ->
          case with_python3 {
            True -> Ok("/usr/bin/python3")
            False -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    },
    is_executable: fn(_) { True },
    path_exists: fn(p) {
      list.contains(
        [
          "/usr",
          "/bin",
          "/lib",
          "/lib64",
          "/etc/ssl",
          "/etc/resolv.conf",
          "/etc/hosts",
          "/etc/nsswitch.conf",
        ],
        p,
      )
    },
    is_dir: fn(p) { p != "/nix/store" },
    inherited_path: "/usr/bin:/bin",
    cgroup_dir: None,
  )
}

pub fn bwrap_spawn_plan_network_tiers_test() {
  let bwrap_cfg =
    workspace.SandboxConfig(
      backend: workspace.SandboxBwrap,
      sandbox_bin: None,
      toolchain: None,
      state_dir: None,
      max_memory_mb: 512,
      max_pids: 32,
    )
  let host = fhs_host_probe(True)

  // Offline: --unshare-net, no /etc/resolv.conf, no HTTP_PROXY.
  let assert Ok(offline) =
    workspace.build_spawn_plan_with_network(
      sandbox: bwrap_cfg,
      host: host,
      workspace_dir: "/srv/ws/threads/s1",
      tmp_dir: Some("/srv/ws/tmp/s1"),
      network: workspace.NetworkOffline,
      command: "echo ok",
    )
  list.contains(offline.argv, "--unshare-net") |> should.be_true
  list.contains(offline.argv, "/etc/resolv.conf") |> should.be_false
  list.any(offline.allow_env, fn(p) { p.0 == "HTTP_PROXY" }) |> should.be_false

  // Host: omits --unshare-net, mounts /etc/resolv.conf & /etc/hosts ro, keeps
  // --unshare-pid & --tmpfs /.
  let assert Ok(host_net) =
    workspace.build_spawn_plan_with_network(
      sandbox: bwrap_cfg,
      host: host,
      workspace_dir: "/srv/ws/threads/s1",
      tmp_dir: Some("/srv/ws/tmp/s1"),
      network: workspace.NetworkHost,
      command: "echo ok",
    )
  list.contains(host_net.argv, "--unshare-net") |> should.be_false
  list.contains(host_net.argv, "--unshare-pid") |> should.be_true
  list.contains(host_net.argv, "/etc/resolv.conf") |> should.be_true
  list.contains(host_net.argv, "/etc/hosts") |> should.be_true
  list.contains(host_net.argv, "/etc/nsswitch.conf") |> should.be_true

  // Proxy (Unix socket): keeps --unshare-net, bind-mounts socket at
  // /run/nexus-proxy.sock, sets HTTP_PROXY/HTTPS_PROXY to 127.0.0.1:3128.
  let assert Ok(proxy_net) =
    workspace.build_spawn_plan_with_network(
      sandbox: bwrap_cfg,
      host: host,
      workspace_dir: "/srv/ws/threads/s1",
      tmp_dir: Some("/srv/ws/tmp/s1"),
      network: workspace.NetworkProxyUnix("/tmp/nxp-1/p.sock"),
      command: "echo ok",
    )
  list.contains(proxy_net.argv, "--unshare-net") |> should.be_true
  list.contains(proxy_net.argv, "/tmp/nxp-1/p.sock") |> should.be_true
  list.contains(proxy_net.argv, "/run/nexus-proxy.sock") |> should.be_true
  list.contains(proxy_net.argv, "/etc/resolv.conf") |> should.be_false
  list.contains(proxy_net.allow_env, #("HTTP_PROXY", "http://127.0.0.1:3128"))
  |> should.be_true
  list.contains(proxy_net.allow_env, #("HTTPS_PROXY", "http://127.0.0.1:3128"))
  |> should.be_true

  // Missing python3 in bwrap proxy mode fails closed with honest error.
  let assert Error(no_py_err) =
    workspace.build_spawn_plan_with_network(
      sandbox: bwrap_cfg,
      host: fhs_host_probe(False),
      workspace_dir: "/srv/ws/threads/s1",
      tmp_dir: Some("/srv/ws/tmp/s1"),
      network: workspace.NetworkProxyUnix("/tmp/nxp-1/p.sock"),
      command: "echo ok",
    )
  string.contains(no_py_err, "python3") |> should.be_true
}

pub fn nono_spawn_plan_network_tiers_test() {
  let nono_cfg =
    workspace.SandboxConfig(
      backend: workspace.SandboxNono,
      sandbox_bin: None,
      toolchain: None,
      state_dir: Some("/var/lib/nexus/nono"),
      max_memory_mb: 512,
      max_pids: 32,
    )
  let host = fhs_host_probe(True)

  // Offline: --block-net, no --allow-connect-port.
  let assert Ok(offline) =
    workspace.build_spawn_plan_with_network(
      sandbox: nono_cfg,
      host: host,
      workspace_dir: "/srv/ws/threads/s1",
      tmp_dir: Some("/srv/ws/tmp/s1"),
      network: workspace.NetworkOffline,
      command: "echo ok",
    )
  list.contains(offline.argv, "--block-net") |> should.be_true
  list.contains(offline.argv, "--allow-connect-port") |> should.be_false

  // Host: omits --block-net.
  let assert Ok(host_net) =
    workspace.build_spawn_plan_with_network(
      sandbox: nono_cfg,
      host: host,
      workspace_dir: "/srv/ws/threads/s1",
      tmp_dir: Some("/srv/ws/tmp/s1"),
      network: workspace.NetworkHost,
      command: "echo ok",
    )
  list.contains(host_net.argv, "--block-net") |> should.be_false

  // Proxy (TCP loopback): --block-net + --allow-connect-port + auth HTTP_PROXY.
  let assert Ok(proxy_net) =
    workspace.build_spawn_plan_with_network(
      sandbox: nono_cfg,
      host: host,
      workspace_dir: "/srv/ws/threads/s1",
      tmp_dir: Some("/srv/ws/tmp/s1"),
      network: workspace.NetworkProxyTcp(43_210, "tok123"),
      command: "echo ok",
    )
  list.contains(proxy_net.argv, "--block-net") |> should.be_true
  list.contains(proxy_net.argv, "--allow-connect-port") |> should.be_true
  list.contains(proxy_net.argv, "43210") |> should.be_true
  list.contains(proxy_net.allow_env, #(
    "HTTP_PROXY",
    "http://nexus:tok123@127.0.0.1:43210",
  ))
  |> should.be_true
}

pub fn none_spawn_plan_network_tiers_test() {
  let none_cfg =
    workspace.SandboxConfig(
      backend: workspace.SandboxNone,
      sandbox_bin: None,
      toolchain: None,
      state_dir: None,
      max_memory_mb: 512,
      max_pids: 32,
    )
  let host = fhs_host_probe(True)

  // Offline and Host plans succeed without proxy env vars.
  let assert Ok(offline) =
    workspace.build_spawn_plan_with_network(
      sandbox: none_cfg,
      host: host,
      workspace_dir: "/srv/ws/threads/s1",
      tmp_dir: Some("/srv/ws/tmp/s1"),
      network: workspace.NetworkOffline,
      command: "echo ok",
    )
  list.any(offline.allow_env, fn(kv) { kv.0 == "HTTP_PROXY" })
  |> should.be_false

  let assert Ok(host_net) =
    workspace.build_spawn_plan_with_network(
      sandbox: none_cfg,
      host: host,
      workspace_dir: "/srv/ws/threads/s1",
      tmp_dir: Some("/srv/ws/tmp/s1"),
      network: workspace.NetworkHost,
      command: "echo ok",
    )
  list.any(host_net.allow_env, fn(kv) { kv.0 == "HTTP_PROXY" })
  |> should.be_false

  // TCP proxy exports authenticated HTTP_PROXY/HTTPS_PROXY env vars.
  let assert Ok(proxy_net) =
    workspace.build_spawn_plan_with_network(
      sandbox: none_cfg,
      host: host,
      workspace_dir: "/srv/ws/threads/s1",
      tmp_dir: Some("/srv/ws/tmp/s1"),
      network: workspace.NetworkProxyTcp(43_210, "tok123"),
      command: "echo ok",
    )
  list.contains(proxy_net.allow_env, #(
    "HTTP_PROXY",
    "http://nexus:tok123@127.0.0.1:43210",
  ))
  |> should.be_true
  list.contains(proxy_net.allow_env, #(
    "HTTPS_PROXY",
    "http://nexus:tok123@127.0.0.1:43210",
  ))
  |> should.be_true

  // Unix-socket proxy is rejected on SandboxNone.
  let assert Error(_) =
    workspace.build_spawn_plan_with_network(
      sandbox: none_cfg,
      host: host,
      workspace_dir: "/srv/ws/threads/s1",
      tmp_dir: Some("/srv/ws/tmp/s1"),
      network: workspace.NetworkProxyUnix("/tmp/nxp-1/p.sock"),
      command: "echo ok",
    )
}
