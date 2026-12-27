# Remote Nodes (`nexus-tui`)

`nexus-tui` (separate repo: `github.com/jhillyerd/nexus-tui`) is a terminal client that dials outbound to nexus over `/node/ws`. The route authenticates with the per-node token from the `node` table (`?node=<name>&token=<token>` or `Authorization: Bearer <token>` with `?node=<name>`), not `NEXUS_UI_TOKEN`.

## Roles

- **`env` (default):** streams thread events, sends user input, AND attaches the remote host as a workspace target for `bash`, `read_file`, `write_file`, and `list_dir`. Requires the thread to have workspace tools enabled (otherwise `/node/ws` returns `403`).
- **`viewer`:** streams thread events and sends user input only; works on any thread.

## Pairing

### From the Web UI

1. Open a thread and open its info pane → **Environments → Pair a TUI…** to mint a 1-hour multi-use pairing URL (`<origin>/pair/<code>`).
2. Run `nexus-tui` on the remote host with that pairing URL.
3. One pairing URL can pair multiple hosts; node names must be unique per thread.

### Via API

- `POST /nodes` with `{"name": "<node>", "thread": "<thread_id>"}` (requires `member` or `admin` role) returns the plaintext node `token` once (only its SHA-256 hash is stored).
- `DELETE /nodes/<id>` revokes a node token (blocks future connections without killing an active one).

## Target Routing & Roster

- On a fresh `env` attach or a disconnect-triggered detach, nexus appends a muted `[system] attached targets: ...` status line to the thread transcript (reconnect replacement does not; the system prompt and tool schemas are never mutated, keeping KV caches intact).
- Pass `target="<node_name>"` to `bash`, `read_file`, `write_file`, or `list_dir` to execute on that remote host (`target="workspace"` runs locally).
- Calling an unknown or disconnected target returns a normal tool error listing the currently attached targets.
- Unattended node credentials are swept at server boot after `NEXUS_NODE_IDLE_DAYS` days (default `7`; `0` disables).
