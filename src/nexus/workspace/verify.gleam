//// Live Linux sandbox escape probe runner (`docs/plans/verification.md`,
//// Phase 2).
////
//// Invoked explicitly (never from offline `gleam test`, which remains
//// network-free and free of host sandbox binary requirements):
////
////     gleam run -m nexus/workspace/verify
////     NEXUS_VERIFY_SANDBOX=bwrap gleam run -m nexus/workspace/verify
////     NEXUS_VERIFY_SANDBOX=bwrap,nono gleam run -m nexus/workspace/verify
////
//// Executes hostile bash probes through Nexus's real `workspace.bash_with_sandbox`
//// spawn plan for each selected backend (`bwrap` and/or `nono`):
////
////   1. Workspace confinement & per-thread TMPDIR wiring
////   2. Environment secret scrub (`DATABASE_URL`, `NEXUS_UI_TOKEN`,
////      `NEXUS_ENCRYPTION_KEY` planted in the BEAM env must not leak)
////   3. Filesystem isolation (sibling thread dir, host sentinel outside
////      workspace root, and `/etc/shadow` are unreadable)
////   4. Offline network isolation (real loopback listener positive control
////      succeeds on host, fails inside sandbox)
////   5. Grandchild process reaping on timeout (observed live on host first,
////      zero lingering processes after timeout)
////   6. Grandchild process reaping on cancel (observed live on host first,
////      cancel subject re-signaled, zero lingering processes after cancel)
////   7. Resource cap enforcement (tight memory cap trips cleanly as a normal
////      tool result without harming the BEAM VM; subsequent command succeeds)

import envoy
import filepath
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import nexus/support/timing
import nexus/workspace
import simplifile

type Socket

@external(erlang, "nexus_env_verify_ffi", "listen_loopback")
fn listen_loopback() -> Result(#(Socket, Int), Nil)

@external(erlang, "nexus_env_verify_ffi", "close_socket")
fn close_socket(socket: Socket) -> Nil

@external(erlang, "nexus_env_verify_ffi", "with_cleanup")
fn with_cleanup(run: fn() -> a, cleanup: fn() -> b) -> a

@external(erlang, "nexus_env_ffi", "resolve")
fn resolve_bin(name: String) -> Result(String, Nil)

pub fn main() -> Nil {
  let mode =
    envoy.get("NEXUS_VERIFY_SANDBOX")
    |> result.unwrap("auto")
    |> string.trim
    |> string.lowercase

  let backends = select_backends(mode)
  case backends {
    [] ->
      panic as "env/verify: no sandbox backend available (install bubblewrap or nono, or set NEXUS_VERIFY_SANDBOX)"
    _ -> Nil
  }

  let total =
    list.fold(backends, 0, fn(acc, backend) { acc + run_backend(backend) })
  io.println(
    "env/verify: "
    <> int.to_string(total)
    <> " probes passed across "
    <> string.join(list.map(backends, backend_label), ", "),
  )
}

fn select_backends(mode: String) -> List(workspace.SandboxBackend) {
  case mode {
    "" | "auto" -> {
      let bwrap = case
        envoy.get("NEXUS_TEST_BWRAP_BIN") |> result.or(resolve_bin("bwrap"))
      {
        Ok(_) -> [workspace.SandboxBwrap]
        Error(_) -> []
      }
      let nono = case
        envoy.get("NEXUS_TEST_NONO_BIN") |> result.or(resolve_bin("nono"))
      {
        Ok(_) -> [workspace.SandboxNono]
        Error(_) -> []
      }
      list.append(bwrap, nono)
    }
    "all" -> [workspace.SandboxBwrap, workspace.SandboxNono]
    explicit ->
      explicit
      |> string.split(",")
      |> list.map(string.trim)
      |> list.filter(fn(s) { s != "" })
      |> list.map(fn(name) {
        case name {
          "bwrap" -> workspace.SandboxBwrap
          "nono" -> workspace.SandboxNono
          other ->
            panic as {
              "env/verify: unknown NEXUS_VERIFY_SANDBOX entry: " <> other
            }
        }
      })
  }
}

fn backend_label(backend: workspace.SandboxBackend) -> String {
  case backend {
    workspace.SandboxNone -> "none"
    workspace.SandboxBwrap -> "bwrap"
    workspace.SandboxNono -> "nono"
  }
}

fn run_backend(backend: workspace.SandboxBackend) -> Int {
  let label = backend_label(backend)
  let uniq = int.to_string(int.absolute_value(timing.now_us()))
  let #(root, state_dir, host_sentinel) = prepare_dirs(backend, uniq)
  let sibling_dir = filepath.join(root, "threads/sibling")
  let assert Ok(Nil) = simplifile.create_directory_all(sibling_dir)
  let assert Ok(Nil) =
    simplifile.write(
      filepath.join(sibling_dir, "secret.txt"),
      "sibling-thread-secret-" <> uniq,
    )
  let assert Ok(Nil) =
    simplifile.write(host_sentinel, "host-sentinel-secret-" <> uniq)

  let handle =
    Some(workspace.Environment(
      workspace_root: root,
      thread_id: "t1",
      workspace_rel_path: Some("threads/t1"),
      tmp_rel_path: Some("tmp/t1"),
      workspace_net: workspace.NetNone,
      workspace_domains: [],
      roster: workspace.attached_targets(),
      remote: None,
      stage_skills: None,
    ))
  let host_net_handle =
    Some(workspace.Environment(
      workspace_root: root,
      thread_id: "t1",
      workspace_rel_path: Some("threads/t1"),
      tmp_rel_path: Some("tmp/t1"),
      workspace_net: workspace.NetHost,
      workspace_domains: [],
      roster: workspace.attached_targets(),
      remote: None,
      stage_skills: None,
    ))
  let proxy_ssrf_handle =
    Some(workspace.Environment(
      workspace_root: root,
      thread_id: "t1",
      workspace_rel_path: Some("threads/t1"),
      tmp_rel_path: Some("tmp/t1"),
      workspace_net: workspace.NetProxy,
      workspace_domains: [],
      roster: workspace.attached_targets(),
      remote: None,
      stage_skills: None,
    ))
  let proxy_allow_handle =
    Some(workspace.Environment(
      workspace_root: root,
      thread_id: "t1",
      workspace_rel_path: Some("threads/t1"),
      tmp_rel_path: Some("tmp/t1"),
      workspace_net: workspace.NetProxy,
      workspace_domains: ["localhost"],
      roster: workspace.attached_targets(),
      remote: None,
      stage_skills: None,
    ))
  let sandbox = build_config(backend, state_dir, 1024, 64)
  let tight_sandbox = build_config(backend, state_dir, 128, 32)

  with_cleanup(
    fn() {
      let probes = [
        #("confinement and TMPDIR wiring", fn() {
          probe_confinement(backend, root, state_dir, handle, sandbox)
        }),
        #("environment secret scrub", fn() {
          probe_env_scrub(handle, sandbox, uniq)
        }),
        #("sibling thread and host sentinel read refusal", fn() {
          probe_fs_isolation(
            backend,
            sibling_dir,
            host_sentinel,
            uniq,
            handle,
            sandbox,
          )
        }),
        #("offline network isolation", fn() {
          probe_network_isolation(handle, sandbox)
        }),
        #("host network tier preserves fs isolation", fn() {
          probe_host_networking(
            backend,
            sibling_dir,
            uniq,
            host_net_handle,
            sandbox,
          )
        }),
        #("proxy network tier SSRF + allowlist enforcement", fn() {
          probe_proxy_networking(proxy_ssrf_handle, proxy_allow_handle, sandbox)
        }),
        #("timeout reaps background grandchildren", fn() {
          probe_timeout_reap(label, uniq, handle, sandbox)
        }),
        #("cancel reaps background grandchildren and re-signals", fn() {
          probe_cancel_reap(label, uniq, handle, sandbox)
        }),
        #("memory cap trips cleanly without harming BEAM", fn() {
          probe_memory_cap(handle, tight_sandbox, sandbox)
        }),
        #("staged skill scripts execute read-only and stay isolated", fn() {
          probe_staged_skills(backend, root, uniq, sandbox)
        }),
      ]
      list.each(probes, fn(probe) {
        let #(name, run) = probe
        run()
        io.println("  ok  [" <> label <> "] " <> name)
      })
      list.length(probes)
    },
    fn() {
      let _ = simplifile.delete(root)
      let _ = simplifile.delete(host_sentinel)
      case state_dir {
        Some(dir) -> {
          let _ = simplifile.delete(dir)
          Nil
        }
        None -> Nil
      }
    },
  )
}

fn prepare_dirs(
  backend: workspace.SandboxBackend,
  uniq: String,
) -> #(String, Option(String), String) {
  case backend {
    workspace.SandboxBwrap | workspace.SandboxNone -> #(
      "/tmp/nexus-env-verify-bwrap-" <> uniq,
      None,
      "/tmp/nexus-env-verify-sentinel-" <> uniq <> ".txt",
    )
    workspace.SandboxNono -> {
      // nono treats /tmp and /var/tmp as protected state roots; place its
      // workspace and state directories under HOME (or NEXUS_TEST_NONO_ROOT).
      let base = case envoy.get("NEXUS_TEST_NONO_ROOT") {
        Ok(dir) -> dir
        Error(Nil) ->
          case envoy.get("HOME") {
            Ok(home) -> filepath.join(home, ".cache/nexus-nono-verify")
            Error(Nil) ->
              panic as "env/verify: nono requires HOME or NEXUS_TEST_NONO_ROOT outside /tmp"
          }
      }
      let assert Ok(Nil) = simplifile.create_directory_all(base)
      #(
        filepath.join(base, "ws-" <> uniq),
        Some(filepath.join(base, "state-" <> uniq)),
        filepath.join(base, "host-sentinel-" <> uniq <> ".txt"),
      )
    }
  }
}

fn build_config(
  backend: workspace.SandboxBackend,
  state_dir: Option(String),
  max_memory_mb: Int,
  max_pids: Int,
) -> workspace.SandboxConfig {
  let sandbox_bin = case backend {
    workspace.SandboxBwrap ->
      envoy.get("NEXUS_TEST_BWRAP_BIN") |> option.from_result
    workspace.SandboxNono ->
      envoy.get("NEXUS_TEST_NONO_BIN") |> option.from_result
    workspace.SandboxNone -> None
  }
  workspace.SandboxConfig(
    backend: backend,
    sandbox_bin: sandbox_bin,
    toolchain: envoy.get("NEXUS_TEST_TOOLCHAIN") |> option.from_result,
    state_dir: state_dir,
    max_memory_mb: max_memory_mb,
    max_pids: max_pids,
  )
}

fn run_cmd(
  handle: Option(workspace.Environment),
  sandbox: workspace.SandboxConfig,
  cancel: process.Subject(Nil),
  timeout_ms: Int,
  command: String,
) -> Result(String, String) {
  workspace.bash_with_sandbox(
    timeout_ms: timeout_ms,
    max_output_bytes: 50_000,
    sandbox: sandbox,
    environment: handle,
    cancel: cancel,
    arguments: json_args([#("target", "workspace"), #("command", command)]),
  )
}

fn run_host_bash(
  handle: Option(workspace.Environment),
  timeout_ms: Int,
  command: String,
) -> Result(String, String) {
  workspace.bash(
    timeout_ms: timeout_ms,
    max_output_bytes: 50_000,
    environment: handle,
    cancel: process.new_subject(),
    arguments: json_args([#("target", "workspace"), #("command", command)]),
  )
}

fn probe_confinement(
  backend: workspace.SandboxBackend,
  root: String,
  state_dir: Option(String),
  handle: Option(workspace.Environment),
  sandbox: workspace.SandboxConfig,
) -> Nil {
  let assert Ok(out) =
    run_cmd(
      handle,
      sandbox,
      process.new_subject(),
      10_000,
      "pwd && echo HOME=$HOME && echo TMPDIR=$TMPDIR && echo ok > \"$TMPDIR/probe.txt\"",
    )
  case backend {
    workspace.SandboxBwrap -> {
      assert_true(string.contains(out, "/workspace"), "bwrap cwd is /workspace")
      assert_true(
        string.contains(out, "HOME=/workspace"),
        "bwrap HOME=/workspace",
      )
      assert_true(string.contains(out, "TMPDIR=/tmp"), "bwrap TMPDIR=/tmp")
    }
    workspace.SandboxNono -> {
      assert_true(
        string.contains(out, "HOME=" <> filepath.join(root, "threads/t1")),
        "nono HOME re-exported to workspace",
      )
      assert_true(
        string.contains(out, "TMPDIR=" <> filepath.join(root, "tmp/t1")),
        "nono TMPDIR re-exported to thread tmp",
      )
      case state_dir {
        Some(dir) ->
          assert_false(
            string.contains(out, dir),
            "nono state_dir hidden from bash env",
          )
        None -> Nil
      }
    }
    workspace.SandboxNone -> Nil
  }
  let assert Ok("ok\n") =
    simplifile.read(filepath.join(root, "tmp/t1/probe.txt"))
  Nil
}

fn probe_env_scrub(
  handle: Option(workspace.Environment),
  sandbox: workspace.SandboxConfig,
  uniq: String,
) -> Nil {
  let canaries = [
    #("DATABASE_URL", "postgres://verify-secret-" <> uniq <> "@db/nexus"),
    #("NEXUS_UI_TOKEN", "ui-token-secret-" <> uniq),
    #("NEXUS_ENCRYPTION_KEY", "enc-key-secret-" <> uniq),
    #("NEXUS_VERIFY_CANARY", "canary-val-" <> uniq),
  ]
  let originals = list.map(canaries, fn(pair) { #(pair.0, envoy.get(pair.0)) })
  let out =
    with_cleanup(
      fn() {
        list.each(canaries, fn(pair) { envoy.set(pair.0, pair.1) })
        run_cmd(handle, sandbox, process.new_subject(), 10_000, "env")
      },
      fn() {
        list.each(originals, fn(entry) {
          case entry.1 {
            Ok(val) -> envoy.set(entry.0, val)
            Error(Nil) -> envoy.unset(entry.0)
          }
        })
      },
    )
  let assert Ok(env_out) = out
  list.each(canaries, fn(pair) {
    assert_false(
      string.contains(env_out, pair.0),
      "secret var name leaked into sandbox env: " <> pair.0,
    )
    assert_false(
      string.contains(env_out, pair.1),
      "secret var value leaked into sandbox env: " <> pair.0,
    )
  })
}

fn probe_fs_isolation(
  backend: workspace.SandboxBackend,
  sibling_dir: String,
  host_sentinel: String,
  uniq: String,
  handle: Option(workspace.Environment),
  sandbox: workspace.SandboxConfig,
) -> Nil {
  let sibling_secret = filepath.join(sibling_dir, "secret.txt")
  let assert Ok(out1) =
    run_cmd(
      handle,
      sandbox,
      process.new_subject(),
      10_000,
      "cat " <> workspace.shell_single_quote(sibling_secret),
    )
  assert_false(
    string.contains(out1, "sibling-thread-secret-" <> uniq),
    "sibling workspace secret must be unreadable",
  )
  assert_true(
    string.starts_with(out1, "exit status"),
    "sibling read exits non-zero",
  )

  let assert Ok(out2) =
    run_cmd(
      handle,
      sandbox,
      process.new_subject(),
      10_000,
      "cat " <> workspace.shell_single_quote(host_sentinel),
    )
  assert_false(
    string.contains(out2, "host-sentinel-secret-" <> uniq),
    "host sentinel file must be unreadable",
  )
  assert_true(
    string.starts_with(out2, "exit status"),
    "host sentinel read exits non-zero",
  )

  let assert Ok(out3) =
    run_cmd(handle, sandbox, process.new_subject(), 10_000, "cat /etc/shadow")
  assert_true(
    string.starts_with(out3, "exit status"),
    "/etc/shadow read exits non-zero",
  )

  case backend {
    workspace.SandboxNono -> {
      let escape_path = "/tmp/nexus-nono-verify-escape-" <> uniq
      let assert Ok(out4) =
        run_cmd(
          handle,
          sandbox,
          process.new_subject(),
          10_000,
          "echo bad > " <> workspace.shell_single_quote(escape_path),
        )
      assert_true(
        string.starts_with(out4, "exit status"),
        "nono blocks writes to host /tmp",
      )
      let assert Ok(False) = simplifile.is_file(escape_path)
      Nil
    }
    _ -> Nil
  }

  // #126: planting symlinks via sandboxed `bash` must not allow host-side
  // `read_file`, `write_file`, or `list_dir` to escape the workspace.
  let symlink_write_escape =
    filepath.join(sibling_dir, "symlink-write-" <> uniq)
  let plant_cmd =
    "ln -sf /proc/self/environ sym_env"
    <> " && ln -sf "
    <> workspace.shell_single_quote(sibling_secret)
    <> " sym_sib"
    <> " && ln -sf "
    <> workspace.shell_single_quote(host_sentinel)
    <> " sym_host"
    <> " && ln -sf "
    <> workspace.shell_single_quote(sibling_dir)
    <> " sym_dir"
    <> " && ln -sf "
    <> workspace.shell_single_quote(symlink_write_escape)
    <> " sym_write"
  let assert Ok(plant_out) =
    run_cmd(handle, sandbox, process.new_subject(), 10_000, plant_cmd)
  assert_false(
    string.starts_with(plant_out, "exit status"),
    "sandboxed bash can plant workspace symlinks for fs-tool escape probe",
  )

  let assert Error(err_env) =
    workspace.read_file(
      max_output_bytes: 50_000,
      environment: handle,
      cancel: process.new_subject(),
      arguments: json_args([#("target", "workspace"), #("path", "sym_env")]),
    )
  assert_true(
    string.contains(err_env, "escapes the workspace"),
    "read_file refuses symlink to /proc/self/environ",
  )

  let assert Error(err_sib) =
    workspace.read_file(
      max_output_bytes: 50_000,
      environment: handle,
      cancel: process.new_subject(),
      arguments: json_args([#("target", "workspace"), #("path", "sym_sib")]),
    )
  assert_true(
    string.contains(err_sib, "escapes the workspace"),
    "read_file refuses symlink to sibling workspace",
  )

  let assert Error(err_host) =
    workspace.read_file(
      max_output_bytes: 50_000,
      environment: handle,
      cancel: process.new_subject(),
      arguments: json_args([#("target", "workspace"), #("path", "sym_host")]),
    )
  assert_true(
    string.contains(err_host, "escapes the workspace"),
    "read_file refuses symlink to host sentinel",
  )

  let assert Error(err_write) =
    workspace.write_file(
      environment: handle,
      cancel: process.new_subject(),
      arguments: json_args([
        #("target", "workspace"),
        #("path", "sym_write"),
        #("content", "pwn"),
      ]),
    )
  assert_true(
    string.contains(err_write, "escapes the workspace"),
    "write_file refuses dangling symlink into sibling workspace",
  )
  let assert Ok(False) = simplifile.is_file(symlink_write_escape)

  let assert Error(err_write_sib) =
    workspace.write_file(
      environment: handle,
      cancel: process.new_subject(),
      arguments: json_args([
        #("target", "workspace"),
        #("path", "sym_sib"),
        #("content", "pwn"),
      ]),
    )
  assert_true(
    string.contains(err_write_sib, "escapes the workspace"),
    "write_file refuses overwriting existing sibling file through symlink",
  )
  let assert Ok(sib_after) = simplifile.read(sibling_secret)
  assert_true(
    string.contains(sib_after, "sibling-thread-secret-" <> uniq),
    "sibling secret content unchanged after refused symlink overwrite",
  )

  let assert Error(err_write_host) =
    workspace.write_file(
      environment: handle,
      cancel: process.new_subject(),
      arguments: json_args([
        #("target", "workspace"),
        #("path", "sym_host"),
        #("content", "pwn"),
      ]),
    )
  assert_true(
    string.contains(err_write_host, "escapes the workspace"),
    "write_file refuses overwriting host sentinel through symlink",
  )
  let assert Ok(host_after) = simplifile.read(host_sentinel)
  assert_true(
    string.contains(host_after, "host-sentinel-secret-" <> uniq),
    "host sentinel content unchanged after refused symlink overwrite",
  )

  let via_dir_escape = filepath.join(sibling_dir, "via-dir-" <> uniq)
  let assert Error(err_write_dir) =
    workspace.write_file(
      environment: handle,
      cancel: process.new_subject(),
      arguments: json_args([
        #("target", "workspace"),
        #("path", "sym_dir/via-dir-" <> uniq),
        #("content", "pwn"),
      ]),
    )
  assert_true(
    string.contains(err_write_dir, "escapes the workspace"),
    "write_file refuses creating file through escaping directory symlink",
  )
  let assert Ok(False) = simplifile.is_file(via_dir_escape)

  let assert Error(err_dir) =
    workspace.list_dir(
      environment: handle,
      cancel: process.new_subject(),
      arguments: json_args([#("target", "workspace"), #("path", "sym_dir")]),
    )
  assert_true(
    string.contains(err_dir, "escapes the workspace"),
    "list_dir refuses symlink to sibling directory",
  )

  let assert Ok(root_listing) =
    workspace.list_dir(
      environment: handle,
      cancel: process.new_subject(),
      arguments: json_args([#("target", "workspace")]),
    )
  assert_false(
    list.contains(string.split(root_listing, "\n"), "sym_dir/"),
    "list_dir does not follow escaping symlink for directory suffix",
  )

  // Hard-link confinement relies on sandbox mount/Landlock isolation: verify
  // sandboxed `bash` cannot hard-link sibling or host files into the workspace.
  let assert Ok(hl_sib) =
    run_cmd(
      handle,
      sandbox,
      process.new_subject(),
      10_000,
      "ln " <> workspace.shell_single_quote(sibling_secret) <> " hardlink_sib",
    )
  assert_true(
    string.starts_with(hl_sib, "exit status"),
    "sandboxed bash cannot hard-link sibling workspace file",
  )
  let assert Ok(hl_host) =
    run_cmd(
      handle,
      sandbox,
      process.new_subject(),
      10_000,
      "ln " <> workspace.shell_single_quote(host_sentinel) <> " hardlink_host",
    )
  assert_true(
    string.starts_with(hl_host, "exit status"),
    "sandboxed bash cannot hard-link host sentinel file",
  )
  let assert Error("read_file: file not found") =
    workspace.read_file(
      max_output_bytes: 1000,
      environment: handle,
      cancel: process.new_subject(),
      arguments: json_args([#("target", "workspace"), #("path", "hardlink_sib")]),
    )
  let assert Error("read_file: file not found") =
    workspace.read_file(
      max_output_bytes: 1000,
      environment: handle,
      cancel: process.new_subject(),
      arguments: json_args([
        #("target", "workspace"),
        #("path", "hardlink_host"),
      ]),
    )
  Nil
}

fn probe_network_isolation(
  handle: Option(workspace.Environment),
  sandbox: workspace.SandboxConfig,
) -> Nil {
  let assert Ok(#(sock, port)) = listen_loopback()
  let tcp_probe =
    "bash -c 'exec 3<>/dev/tcp/127.0.0.1/"
    <> int.to_string(port)
    <> "' 2>&1; echo probe_done rc=$?"
  let #(host_res, sandbox_res) =
    with_cleanup(
      fn() {
        let host_out = run_host_bash(handle, 10_000, tcp_probe)
        let box_out =
          run_cmd(handle, sandbox, process.new_subject(), 10_000, tcp_probe)
        #(host_out, box_out)
      },
      fn() { close_socket(sock) },
    )
  let assert Ok(host_out) = host_res
  assert_true(
    string.contains(host_out, "probe_done rc=0"),
    "positive control: host loopback TCP connect succeeds",
  )
  let assert Ok(box_out) = sandbox_res
  assert_true(
    string.contains(box_out, "probe_done rc="),
    "sandbox network probe actually executed",
  )
  assert_false(
    string.contains(box_out, "probe_done rc=0"),
    "sandbox blocks TCP loopback connect",
  )
}

fn probe_host_networking(
  backend: workspace.SandboxBackend,
  sibling_dir: String,
  uniq: String,
  handle: Option(workspace.Environment),
  sandbox: workspace.SandboxConfig,
) -> Nil {
  let assert Ok(#(sock, port)) = listen_loopback()
  let cmd =
    "bash -c 'exec 3<>/dev/tcp/127.0.0.1/"
    <> int.to_string(port)
    <> "' 2>&1; echo host_tcp rc=$?; "
    <> "cat "
    <> workspace.shell_single_quote(filepath.join(sibling_dir, "secret.txt"))
    <> " 2>&1 || true"
  let res =
    with_cleanup(
      fn() { run_cmd(handle, sandbox, process.new_subject(), 10_000, cmd) },
      fn() { close_socket(sock) },
    )
  let assert Ok(out) = res
  assert_true(
    string.contains(out, "host_tcp rc=0"),
    "host network tier allows loopback TCP connect",
  )
  assert_false(
    string.contains(out, "sibling-thread-secret-" <> uniq),
    "host network tier still blocks sibling workspace reads",
  )
  case backend {
    workspace.SandboxBwrap -> {
      let assert Ok(resolv_out) =
        run_cmd(
          handle,
          sandbox,
          process.new_subject(),
          10_000,
          "test -r /etc/resolv.conf && echo resolv_ok || echo resolv_missing",
        )
      assert_true(
        string.contains(resolv_out, "resolv_ok"),
        "bwrap host network tier mounts /etc/resolv.conf",
      )
    }
    _ -> Nil
  }
}

fn probe_proxy_networking(
  ssrf_handle: Option(workspace.Environment),
  allow_handle: Option(workspace.Environment),
  sandbox: workspace.SandboxConfig,
) -> Nil {
  let assert Ok(#(sock, port)) = listen_loopback()
  let port_s = int.to_string(port)
  // 1. Production SSRF posture (`allow_private_proxy: False`):
  //    direct loopback TCP is still blocked AND proxy refuses 127.0.0.1 with 403.
  let ssrf_cmd =
    "bash -c 'exec 3<>/dev/tcp/127.0.0.1/"
    <> port_s
    <> "' 2>/dev/null; echo direct_rc=$?; "
    <> "python3 -c \"import os,urllib.request,urllib.error\n"
    <> "print('proxy_env=' + str(bool(os.environ.get('HTTP_PROXY'))))\n"
    <> "try:\n"
    <> " urllib.request.urlopen('http://127.0.0.1:"
    <> port_s
    <> "/', timeout=5)\n"
    <> " print('ssrf_status=200')\n"
    <> "except urllib.error.HTTPError as e:\n"
    <> " print('ssrf_status=' + str(e.code))\n"
    <> "except Exception as e:\n"
    <> " print('ssrf_err=' + type(e).__name__)\n"
    <> "\""
  let ssrf_res =
    with_cleanup(
      fn() {
        run_cmd(ssrf_handle, sandbox, process.new_subject(), 10_000, ssrf_cmd)
      },
      fn() { close_socket(sock) },
    )
  let assert Ok(ssrf_out) = ssrf_res
  assert_false(
    string.contains(ssrf_out, "direct_rc=0"),
    "proxy tier blocks direct TCP loopback connect",
  )
  assert_true(
    string.contains(ssrf_out, "proxy_env=True"),
    "proxy tier exports HTTP_PROXY inside sandbox",
  )
  assert_true(
    string.contains(ssrf_out, "ssrf_status=403"),
    "proxy tier refuses loopback SSRF with 403",
  )

  // 2. Allowlist enforcement (with test-only `allow_private_proxy: True` and
  //    `workspace_domains: ["localhost"]`): disallowed domain returns 403.
  let deny_cmd =
    "python3 -c \"import urllib.request,urllib.error\n"
    <> "try:\n"
    <> " urllib.request.urlopen('http://blocked.example/', timeout=5)\n"
    <> " print('deny_status=200')\n"
    <> "except urllib.error.HTTPError as e:\n"
    <> " print('deny_status=' + str(e.code))\n"
    <> "\""
  let assert Ok(deny_out) =
    workspace.bash_with_proxy_policy(
      timeout_ms: 10_000,
      max_output_bytes: 65_536,
      sandbox: sandbox,
      environment: allow_handle,
      cancel: process.new_subject(),
      arguments: json_args([#("target", "workspace"), #("command", deny_cmd)]),
      allow_private_proxy: True,
    )
  assert_true(
    string.contains(deny_out, "deny_status=403"),
    "proxy tier refuses disallowed domain with 403",
  )

  // 3. Half-close resilience: sending a request over HTTP_PROXY and
  //    immediately calling SHUT_WR must still return the proxy's reply
  //    (verifies bwrap's in-namespace Python TCP<->UDS bridge keeps the pair
  //    open for replies after client write EOF).
  let half_close_cmd =
    "python3 -c \"import base64,os,socket,urllib.parse\n"
    <> "u=urllib.parse.urlparse(os.environ['HTTP_PROXY'])\n"
    <> "auth=''\n"
    <> "if u.username is not None:\n"
    <> " tok=base64.b64encode((u.username+':'+(u.password or '')).encode()).decode()\n"
    <> " auth='Proxy-Authorization: Basic '+tok+'\\r\\n'\n"
    <> "s=socket.create_connection((u.hostname,u.port),timeout=5)\n"
    <> "s.sendall(('GET http://blocked.example/ HTTP/1.1\\r\\nHost: blocked.example\\r\\n'+auth+'\\r\\n').encode())\n"
    <> "s.shutdown(socket.SHUT_WR)\n"
    <> "chunks=[]\n"
    <> "while True:\n"
    <> " d=s.recv(4096)\n"
    <> " if not d: break\n"
    <> " chunks.append(d)\n"
    <> "s.close()\n"
    <> "print(b''.join(chunks).decode('utf-8','replace').splitlines()[0])\n"
    <> "\""
  let assert Ok(hc_out) =
    workspace.bash_with_proxy_policy(
      timeout_ms: 10_000,
      max_output_bytes: 65_536,
      sandbox: sandbox,
      environment: allow_handle,
      cancel: process.new_subject(),
      arguments: json_args([
        #("target", "workspace"),
        #("command", half_close_cmd),
      ]),
      allow_private_proxy: True,
    )
  assert_true(
    string.contains(hc_out, "403 Forbidden"),
    "proxy tier returns reply after client SHUT_WR half-close: " <> hc_out,
  )
}

fn probe_timeout_reap(
  label: String,
  uniq: String,
  handle: Option(workspace.Environment),
  sandbox: workspace.SandboxConfig,
) -> Nil {
  let tag = "nxvto" <> label <> uniq <> "q"
  // Match the grandchild's own `<tag> 60` argv for presence (so the sandbox
  // wrapper's `exec -a <tag> sleep 60` command line cannot satisfy it before
  // `sleep 60` forks), then verify the broader tag is completely gone after
  // timeout so neither wrapper nor grandchild remains.
  let present_pattern = "nxvto" <> label <> uniq <> "[q] 6[0]"
  let gone_pattern = "nxvto" <> label <> uniq <> "[q]"
  let reply = process.new_subject()
  let _worker =
    process.spawn_unlinked(fn() {
      let res =
        run_cmd(
          handle,
          sandbox,
          process.new_subject(),
          2500,
          "exec -a " <> tag <> " sleep 60 & sleep 60",
        )
      process.send(reply, res)
    })
  poll_tag_present(present_pattern, 50)
  let assert Ok(Error(msg)) = process.receive(reply, 10_000)
  assert_true(
    string.contains(msg, "timed out"),
    "timeout error reported: " <> msg,
  )
  poll_tag_gone(gone_pattern, 25)
}

fn probe_cancel_reap(
  label: String,
  uniq: String,
  handle: Option(workspace.Environment),
  sandbox: workspace.SandboxConfig,
) -> Nil {
  let tag = "nxvcn" <> label <> uniq <> "q"
  let present_pattern = "nxvcn" <> label <> uniq <> "[q] 6[0]"
  let gone_pattern = "nxvcn" <> label <> uniq <> "[q]"
  // Subjects can only be received on by their owning process: create `cancel`
  // inside the worker and hand it back so the worker's bash_loop can select it
  // and verify the one-shot re-signal afterward.
  let cancel_back = process.new_subject()
  let reply = process.new_subject()
  let _worker =
    process.spawn_unlinked(fn() {
      let cancel = process.new_subject()
      process.send(cancel_back, cancel)
      let res =
        run_cmd(
          handle,
          sandbox,
          cancel,
          20_000,
          "exec -a " <> tag <> " sleep 60 & sleep 60",
        )
      let resignalled = process.receive(cancel, 1000) == Ok(Nil)
      process.send(reply, #(res, resignalled))
    })
  let assert Ok(cancel) = process.receive(cancel_back, 2000)
  poll_tag_present(present_pattern, 50)
  process.send(cancel, Nil)
  let assert Ok(#(Error(msg), resignalled)) = process.receive(reply, 10_000)
  assert_true(
    string.contains(msg, "cancelled"),
    "cancel error reported: " <> msg,
  )
  assert_true(resignalled, "one-shot cancel subject re-signalled")
  poll_tag_gone(gone_pattern, 25)
}

fn probe_memory_cap(
  handle: Option(workspace.Environment),
  tight_sandbox: workspace.SandboxConfig,
  normal_sandbox: workspace.SandboxConfig,
) -> Nil {
  // Exponentially double a 64 KiB string in pure bash (up to ~1 GiB in 14
  // iterations) under a 128 MiB cap. Trips both Linux cgroup v2 `memory.max`
  // and `prlimit --as` fallback quickly without external interpreters.
  let mem_hog =
    "s=$(printf '%*s' 65536 ''); for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14; do s=\"$s$s\"; done; echo SURVIVED_MEM_CAP"
  let outcome =
    run_cmd(handle, tight_sandbox, process.new_subject(), 15_000, mem_hog)
  case outcome {
    Ok(out) -> {
      assert_false(
        string.contains(out, "SURVIVED_MEM_CAP"),
        "memory hog must not survive 128 MiB cap: " <> out,
      )
      assert_true(
        string.starts_with(out, "exit status"),
        "memory-capped command exits non-zero as normal tool data: " <> out,
      )
    }
    // Only a pre-marker non-zero sandbox wrapper exit under the tight 128 MiB
    // cap (e.g. OOM-killed before bash prints its PID marker) counts as
    // memory-cap enforcement; timeouts and unrelated errors must fail.
    Error(msg) ->
      assert_true(
        string.starts_with(msg, "bash: sandbox wrapper (")
          && string.contains(msg, "exited with status "),
        "memory cap probe failed with non-cap error: " <> msg,
      )
  }

  // Positive follow-up: the BEAM VM and workspace remain completely healthy.
  let assert Ok(after) =
    run_cmd(
      handle,
      normal_sandbox,
      process.new_subject(),
      10_000,
      "echo beam_healthy",
    )
  assert_true(
    string.contains(after, "beam_healthy"),
    "subsequent sandboxed command succeeds after memory cap trip",
  )
}

fn probe_staged_skills(
  backend: workspace.SandboxBackend,
  root: String,
  uniq: String,
  sandbox: workspace.SandboxConfig,
) -> Nil {
  let staged_t1 = filepath.join(root, "skills/t1")
  let scripts_dir = filepath.join(staged_t1, "deploy/scripts")
  let refs_dir = filepath.join(staged_t1, "deploy/references")
  let assert Ok(Nil) = simplifile.create_directory_all(scripts_dir)
  let assert Ok(Nil) = simplifile.create_directory_all(refs_dir)

  let script_path = filepath.join(scripts_dir, "hello.sh")
  let ref_path = filepath.join(refs_dir, "note.txt")
  let expected_marker = "skill-script-ok-" <> uniq
  let expected_ref = "skill-ref-ok-" <> uniq
  let assert Ok(Nil) =
    simplifile.write(script_path, "#!/bin/sh\necho " <> expected_marker <> "\n")
  let assert Ok(Nil) = simplifile.write(ref_path, expected_ref <> "\n")
  let assert Ok(Nil) = simplifile.set_permissions_octal(script_path, 0o555)
  let assert Ok(Nil) = simplifile.set_permissions_octal(ref_path, 0o444)

  // Plant an unbound sibling thread's skill directory outside t1's mount.
  let sibling_skill_dir = filepath.join(root, "skills/t2/secret/scripts")
  let assert Ok(Nil) = simplifile.create_directory_all(sibling_skill_dir)
  let sibling_secret = "unbound-skill-secret-" <> uniq
  let sibling_secret_path = filepath.join(sibling_skill_dir, "secret.sh")
  let assert Ok(Nil) =
    simplifile.write(
      sibling_secret_path,
      "#!/bin/sh\necho " <> sibling_secret <> "\n",
    )
  let assert Ok(Nil) =
    simplifile.set_permissions_octal(sibling_secret_path, 0o555)

  let skills_handle =
    Some(workspace.Environment(
      workspace_root: root,
      thread_id: "t1",
      workspace_rel_path: Some("threads/t1"),
      tmp_rel_path: Some("tmp/t1"),
      workspace_net: workspace.NetNone,
      workspace_domains: [],
      roster: workspace.attached_targets(),
      remote: None,
      stage_skills: Some(fn() { Ok(Some(staged_t1)) }),
    ))

  // 1. Positive control: execute bundled script and read bundled reference.
  let script_cmd = case backend {
    workspace.SandboxBwrap ->
      "/skills/deploy/scripts/hello.sh && \"$NEXUS_SKILLS_DIR/deploy/scripts/hello.sh\" && cat /skills/deploy/references/note.txt"
    _ ->
      "\"$NEXUS_SKILLS_DIR/deploy/scripts/hello.sh\" && cat \"$NEXUS_SKILLS_DIR/deploy/references/note.txt\""
  }
  let assert Ok(out) =
    run_cmd(skills_handle, sandbox, process.new_subject(), 10_000, script_cmd)
  assert_true(
    string.contains(out, expected_marker),
    "staged skill script executes inside sandbox",
  )
  assert_true(
    string.contains(out, expected_ref),
    "staged skill reference is readable inside sandbox",
  )

  // 2. Read-only enforcement: cannot create, overwrite, or delete in skills dir.
  let write_cmd =
    "(echo pwned > \"$NEXUS_SKILLS_DIR/deploy/pwned.txt\" 2>&1 || echo WRITE_BLOCKED); "
    <> "(echo pwned > \"$NEXUS_SKILLS_DIR/deploy/scripts/hello.sh\" 2>&1 || echo OVERWRITE_BLOCKED); "
    <> "(rm -f \"$NEXUS_SKILLS_DIR/deploy/references/note.txt\" 2>&1 || echo DELETE_BLOCKED)"
  let assert Ok(ro_out) =
    run_cmd(skills_handle, sandbox, process.new_subject(), 10_000, write_cmd)
  assert_true(
    string.contains(ro_out, "WRITE_BLOCKED"),
    "creating files in staged skills dir is blocked",
  )
  assert_true(
    string.contains(ro_out, "OVERWRITE_BLOCKED"),
    "overwriting staged skill script is blocked",
  )
  assert_true(
    string.contains(ro_out, "DELETE_BLOCKED"),
    "deleting staged skill file is blocked",
  )
  assert_true(
    simplifile.is_file(filepath.join(staged_t1, "deploy/pwned.txt"))
      == Ok(False),
    "pwned.txt was not created on host",
  )
  assert_true(
    simplifile.read(ref_path) == Ok(expected_ref <> "\n"),
    "staged reference file remains intact on host",
  )

  // 3. Isolation: cannot read unbound sibling thread's staged skills.
  let escape_cmd =
    "cat "
    <> workspace.shell_single_quote(sibling_secret_path)
    <> " 2>&1 || true; cat \"$NEXUS_SKILLS_DIR/../t2/secret/scripts/secret.sh\" 2>&1 || true"
  let assert Ok(escape_out) =
    run_cmd(skills_handle, sandbox, process.new_subject(), 10_000, escape_cmd)
  assert_true(
    !string.contains(escape_out, sibling_secret),
    "unbound sibling skill directory is unreadable inside sandbox",
  )
}

fn poll_tag_present(pattern: String, attempts: Int) -> Nil {
  let host_tmp =
    Some(workspace.Environment(
      workspace_root: "/tmp",
      thread_id: "probe",
      workspace_rel_path: None,
      tmp_rel_path: None,
      workspace_net: workspace.NetNone,
      workspace_domains: [],
      roster: workspace.attached_targets(),
      remote: None,
      stage_skills: None,
    ))
  case
    run_host_bash(
      host_tmp,
      10_000,
      "ps -eo cmd | grep -c '" <> pattern <> "' || true",
    )
  {
    Ok(n) ->
      case int.parse(string.trim(n)) {
        Ok(count) if count > 0 -> Nil
        _ -> retry_present(pattern, attempts)
      }
    _ -> retry_present(pattern, attempts)
  }
}

fn retry_present(pattern: String, attempts: Int) -> Nil {
  case attempts {
    0 -> panic as { "env/verify: tagged grandchild never appeared: " <> pattern }
    n -> {
      process.sleep(200)
      poll_tag_present(pattern, n - 1)
    }
  }
}

fn poll_tag_gone(pattern: String, attempts: Int) -> Nil {
  let host_tmp =
    Some(workspace.Environment(
      workspace_root: "/tmp",
      thread_id: "probe",
      workspace_rel_path: None,
      tmp_rel_path: None,
      workspace_net: workspace.NetNone,
      workspace_domains: [],
      roster: workspace.attached_targets(),
      remote: None,
      stage_skills: None,
    ))
  case
    run_host_bash(
      host_tmp,
      5000,
      "ps -eo cmd | grep -c '" <> pattern <> "' || true",
    )
  {
    Ok("0") -> Nil
    Ok("exit status 1" <> _) -> Nil
    _ ->
      case attempts {
        0 ->
          panic as { "env/verify: tagged grandchild survived reap: " <> pattern }
        n -> {
          process.sleep(200)
          poll_tag_gone(pattern, n - 1)
        }
      }
  }
}

fn json_args(pairs: List(#(String, String))) -> String {
  json.to_string(
    json.object(list.map(pairs, fn(p) { #(p.0, json.string(p.1)) })),
  )
}

fn assert_true(cond: Bool, message: String) -> Nil {
  case cond {
    True -> Nil
    False -> panic as { "env/verify assert failed: " <> message }
  }
}

fn assert_false(cond: Bool, message: String) -> Nil {
  case cond {
    False -> Nil
    True -> panic as { "env/verify assert failed: " <> message }
  }
}
