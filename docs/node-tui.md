# Node TUI

The nexus terminal client lives in its own repository:
**<https://github.com/jhillyerd/nexus-tui>**.

It connects outbound to nexus over `/node/ws`, renders thread events,
sends typed input, and—in `env` role—exposes the remote host as a
workspace environment for `bash`, `read_file`, `write_file`, and
`list_dir` calls.

## Pairing from the web UI

1. Open a thread with workspace tools enabled, then open its info pane
   → **Environments → Pair a TUI…** to mint a 1-hour multi-use pairing
   URL (`http://<host>/pair/<code>`).
2. Pass the pairing URL to [nexus-tui](https://github.com/jhillyerd/nexus-tui)
   on the target machine (see its README for installation and usage).

One pairing URL can pair multiple hosts (node names are unique per
thread). Active pairing links and paired nodes can be revoked from the
same **Environments** section; unattended node credentials are swept at
boot after `NEXUS_NODE_IDLE_DAYS` days (default `7`, `0` disables).

## Manual API pairing

For scripted setups using `NEXUS_UI_TOKEN` instead of a pairing URL:

```sh
UI="Authorization: Bearer $NEXUS_UI_TOKEN"
THREAD="<thread id>"

# Remove an existing node row with the same name in this thread first (re-pairing over it returns 409)
NODE_ID=$(curl -s -H "$UI" http://127.0.0.1:8080/nodes \
  | jq -r --arg t "$THREAD" '.nodes[] | select(.name == "laptop" and .thread_id == $t) | .id')
[ -n "$NODE_ID" ] && curl -s -X DELETE -H "$UI" "http://127.0.0.1:8080/nodes/$NODE_ID"

TOKEN=$(curl -s -X POST -H "$UI" -H 'content-type: application/json' \
  -d "{\"name\":\"laptop\",\"thread\":\"$THREAD\"}" \
  http://127.0.0.1:8080/nodes | jq -r .token)
```

Use `$TOKEN` as the node credential when connecting a `/node/ws` client
(via the `token` query parameter or `Authorization: Bearer` header) or
when configuring [nexus-tui](https://github.com/jhillyerd/nexus-tui).

See [docs/api.md](api.md#remote-nodes--pairing) for the full `/nodes`,
`/nodes/pair`, and `/node/ws` protocol reference.
