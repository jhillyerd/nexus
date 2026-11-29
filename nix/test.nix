{
  pkgs,
  self,
}:

pkgs.testers.runNixOSTest {
  name = "nexus-service";

  nodes.machine =
    { pkgs, ... }:
    let
      mockLlm = pkgs.writeScript "mock-llm" ''
        #!${pkgs.python3}/bin/python3
        import json
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

        def sse_chunk(delta, finish_reason=None):
            payload = {
                "id": "chatcmpl-nixos-test",
                "object": "chat.completion.chunk",
                "created": 1,
                "model": "mock-model",
                "choices": [{"index": 0, "delta": delta, "finish_reason": finish_reason}],
            }
            return f"data: {json.dumps(payload)}\n\n"

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format, *args):
                pass

            def do_GET(self):
                if self.path == "/v1/models":
                    body = json.dumps({"data": [{"id": "mock-model"}]}).encode()
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(body)
                    return
                self.send_response(404)
                self.send_header("Content-Length", "0")
                self.send_header("Connection", "close")
                self.end_headers()

            def do_POST(self):
                if self.path != "/v1/chat/completions":
                    self.send_response(404)
                    self.send_header("Content-Length", "0")
                    self.send_header("Connection", "close")
                    self.end_headers()
                    return
                length = int(self.headers.get("Content-Length", "0"))
                req = json.loads(self.rfile.read(length))
                messages = req.get("messages", [])
                is_utility = req.get("max_completion_tokens") == 512
                has_tool = any(m.get("role") == "tool" for m in messages)

                parts = []
                if is_utility:
                    parts.append(sse_chunk({"role": "assistant", "content": "Sandbox check\nsandbox"}))
                    parts.append(sse_chunk({}, "stop"))
                elif not has_tool:
                    args = json.dumps({
                        "target": "workspace",
                        "command": "test -r /proc/self/comm && echo bwrap-proc-ok",
                    })
                    parts.append(sse_chunk({
                        "role": "assistant",
                        "content": "",
                        "tool_calls": [{
                            "index": 0,
                            "id": "call_bwrap_1",
                            "type": "function",
                            "function": {"name": "bash", "arguments": ""},
                        }],
                    }))
                    parts.append(sse_chunk({
                        "tool_calls": [{
                            "index": 0,
                            "function": {"arguments": args},
                        }],
                    }))
                    parts.append(sse_chunk({}, "tool_calls"))
                else:
                    parts.append(sse_chunk({"role": "assistant", "content": "sandbox bash ok"}))
                    parts.append(sse_chunk({}, "stop"))
                parts.append("data: [DONE]\n\n")
                body = "".join(parts).encode()

                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(body)

        ThreadingHTTPServer(("127.0.0.1", 18089), Handler).serve_forever()
      '';
    in
    {
      imports = [ self.nixosModules.default ];

      systemd.services.mock-llm = {
        description = "Mock OpenAI-compatible SSE server for nexus VM test";
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          ExecStart = "${mockLlm}";
        };
      };

      # Provision test-only secrets outside /nix/store at activation time.
      system.activationScripts.nexusTestSecrets = ''
        install -d -m 0755 /run/nexus-secrets
        cat > /run/nexus-secrets/nexus.env <<'EOF'
NEXUS_ENCRYPTION_KEY=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
NEXUS_UI_TOKEN=test-ui-token-1234
EOF
        chmod 0600 /run/nexus-secrets/nexus.env

        # Include single-quote and dollar-sign characters to exercise SQL escaping.
        printf "pg-pass'\$test-42\n" > /run/nexus-secrets/pg-password
        chmod 0600 /run/nexus-secrets/pg-password
      '';

      services.nexus-agent = {
        enable = true;
        environmentFile = "/run/nexus-secrets/nexus.env";
        database = {
          createLocally = true;
          passwordFile = "/run/nexus-secrets/pg-password";
          runMigrations = true;
        };
        workspace = {
          enable = true;
          sandbox = "bwrap";
        };
      };
    };

  testScript = ''
    import json
    import shlex
    import time

    machine.wait_for_unit("postgresql.service")
    machine.wait_for_unit("mock-llm.service")
    machine.wait_for_open_port(18089)
    machine.wait_for_unit("nexus-agent.service")
    machine.wait_for_open_port(8080)

    # Health check answers 200 without auth.
    machine.succeed("curl -fsS http://127.0.0.1:8080/healthz")

    # Protected API rejects missing token and accepts the configured bearer token.
    unauth = machine.succeed(
        "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/threads"
    ).strip()
    assert unauth == "401", f"expected 401 without token, got {unauth}"

    machine.succeed(
        "curl -fsS -H 'Authorization: Bearer test-ui-token-1234' http://127.0.0.1:8080/threads"
    )

    # Bundled priv/ assets load via application.priv_directory from the shipment.
    pico = machine.succeed(
        "curl -fsS 'http://127.0.0.1:8080/css/pico.min.css?token=test-ui-token-1234'"
    )
    assert "pico" in pico, "expected pico.min.css content"
    runtime_js = machine.succeed(
        "curl -fsS 'http://127.0.0.1:8080/lustre/runtime.mjs?token=test-ui-token-1234'"
    )
    assert len(runtime_js) > 0, "expected non-empty lustre runtime.mjs"

    # Migrations ran automatically via ExecStartPre using NEXUS_PG_* + passwordFile.
    mig_count = int(
        machine.succeed(
            "runuser -u postgres -- psql -d nexus -tAc 'SELECT count(*) FROM schema_migration'"
        ).strip()
    )
    assert mig_count >= 2, f"expected >= 2 applied migrations, got {mig_count}"

    # Verify cgroup v2 delegation is active for nexus-agent.service:
    # `cgroup.controllers` exposes memory/pids, and systemd chowns the
    # service's `cgroup.subtree_control` to `nexus` only when Delegate= is
    # active (nexus_env_ffi enables +memory +pids lazily on first bash call).
    controllers = machine.succeed(
        "cat /sys/fs/cgroup/system.slice/nexus-agent.service/cgroup.controllers"
    )
    assert "memory" in controllers and "pids" in controllers, (
        f"expected memory and pids in nexus-agent.service cgroup.controllers, got: {controllers!r}"
    )
    machine.succeed(
        "stat -c %U /sys/fs/cgroup/system.slice/nexus-agent.service/cgroup.subtree_control | grep -qx nexus"
    )

    # Verify workspace directories exist with nexus ownership.
    machine.succeed("test -d /var/lib/nexus/workspaces")
    machine.succeed("stat -c %U /var/lib/nexus/workspaces | grep -qx nexus")
    machine.succeed("test -d /var/lib/nexus/sandbox-state")
    machine.succeed("stat -c %U /var/lib/nexus/sandbox-state | grep -qx nexus")

    # Verify sandbox toolchain env vars and bwrap-compatible systemd hardening.
    env_out = machine.succeed("systemctl show -p Environment --value nexus-agent.service")
    env_map = dict(
        entry.split("=", 1) for entry in env_out.split() if "=" in entry
    )
    assert env_map.get("NEXUS_WORKSPACE_SANDBOX") == "bwrap", env_out
    toolchain = env_map["NEXUS_WORKSPACE_TOOLCHAIN"]
    assert toolchain.startswith("/nix/store/"), toolchain

    hardening_props = [
        "ProtectKernelTunables",
        "ProtectKernelLogs",
        "ProtectHostname",
        "RestrictNamespaces",
        "ProtectControlGroups",
        "ProtectSystem",
        "ProtectHome",
        "PrivateTmp",
        "NoNewPrivileges",
        "ProtectKernelModules",
        "ProtectClock",
        "LockPersonality",
        "RestrictRealtime",
        "RestrictSUIDSGID",
    ]
    props_out = machine.succeed(
        "systemctl show "
        + " ".join(f"-p {p}" for p in hardening_props)
        + " nexus-agent.service"
    )
    props = dict(
        line.split("=", 1) for line in props_out.splitlines() if "=" in line
    )
    for disabled in (
        "ProtectKernelTunables",
        "ProtectKernelLogs",
        "ProtectHostname",
        "RestrictNamespaces",
        "ProtectControlGroups",
    ):
        assert props.get(disabled) == "no", f"expected {disabled}=no, got {props}"
    assert props.get("ProtectSystem") == "strict", props
    for enabled in (
        "ProtectHome",
        "PrivateTmp",
        "NoNewPrivileges",
        "ProtectKernelModules",
        "ProtectClock",
        "LockPersonality",
        "RestrictRealtime",
        "RestrictSUIDSGID",
    ):
        assert props.get(enabled) == "yes", f"expected {enabled}=yes, got {props}"

    # Drive a real `bash` tool call through the hardened nexus-agent.service
    # unit (regression test for #201: running bwrap outside the unit missed
    # ProtectKernelTunables/ProtectKernelLogs/ProtectHostname blocking
    # `bwrap --proc /proc` with EPERM).
    def api(method, path, payload=None):
        cmd = [
            "curl", "-fsS", "-X", method,
            "-H", "Authorization: Bearer test-ui-token-1234",
            "-H", "Content-Type: application/json",
        ]
        if payload is not None:
            cmd += ["-d", json.dumps(payload)]
        cmd.append(f"http://127.0.0.1:8080{path}")
        out = machine.succeed(" ".join(shlex.quote(c) for c in cmd))
        return json.loads(out)

    provider = api("POST", "/providers", {
        "name": "mock",
        "base_url": "http://127.0.0.1:18089/v1",
    })
    bot = api("POST", "/bots", {
        "name": "sandbox-bot",
        "provider": provider["id"],
        "model": "mock-model",
    })
    thread = api("POST", "/threads", {"bot": bot["id"]})
    api("POST", f"/threads/{thread['id']}/send", {"text": "run bwrap check"})

    state = None
    deadline = time.time() + 30
    while time.time() < deadline:
        state = api("GET", f"/threads/{thread['id']}/state")
        tool_msgs = [m for m in state["messages"] if m.get("role") == "tool"]
        if not state["status"]["streaming"] and tool_msgs:
            break
        time.sleep(0.25)

    assert state is not None, "no thread state returned"
    assert not state["status"]["streaming"], f"turn did not finish: {state}"
    tool_msgs = [m for m in state["messages"] if m.get("role") == "tool"]
    assert len(tool_msgs) == 1, f"expected 1 tool result, got: {state['messages']}"
    assert tool_msgs[0]["is_error"] is False, f"bash tool failed: {tool_msgs[0]}"
    assert tool_msgs[0]["content"].strip() == "bwrap-proc-ok", (
        f"unexpected bash output: {tool_msgs[0]}"
    )
  '';
}
