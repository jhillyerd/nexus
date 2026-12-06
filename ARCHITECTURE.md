# Architecture — actors, lifetimes, and communication

Nexus is a Gleam-on-BEAM multi-thread chat server: every live thread is an actor
(dormant persisted threads are store rows until first use), browser tabs each
get their own UI runtime, remote node TUIs each get their own node adapter, and
model calls and turn-scoped external tool work run in short-lived worker
processes so a crash can never take more than its own turn down (long-lived
connection and server actors own their transports). This document maps **which
processes exist, what each one is scoped to (VM / connection / thread / turn),
and who talks to whom**.

For configuration and API details see `docs/configuration.md`, `docs/api.md`,
and `docs/node-tui.md`; for the hard invariants (KV-cache contract, UI rules,
schema rules, workspace/sandbox rules) see `AGENTS.md`. This file tracks the
code at `HEAD` — if it disagrees with `src/nexus`, the code wins; fix the doc.

Diagrams are [Mermaid](https://mermaid.js.org/) — rendered natively by
GitHub/GitLab and kept as reviewable text.

---

## 1. The big picture

Three long-lived layers, plus per-thread and per-turn ephemera:

```mermaid
flowchart TB
    subgraph browser["Browser (per tab)"]
        js["Lustre client runtime.mjs<br/>+ page-shell scripts"]
    end
    subgraph tui["Remote node TUI (per client)"]
        ntui["nexus-tui<br/>(env or viewer role)"]
    end
    subgraph vm["BEAM VM (one nexus instance)"]
        subgraph conn["per WebSocket connection"]
            rt["UI component runtime<br/>(nexus/ui)"]
            na["node adapter actor<br/>(nexus/node/adapter)"]
        end
        subgraph shared["shared — one per VM"]
            reg["thread registry"]
            prov["provider registry"]
            bots["bot registry"]
            store["store actor"]
            wfc["web_fetch cache<br/>(optional, isolated)"]
        end
        subgraph perthread["per live thread"]
            sa["thread actor"]
        end
    end
    pg[("Postgres")]
    llm["OpenAI-compatible<br/>provider(s)"]

    js <-- "WebSocket /ws" --> rt
    ntui <-- "WebSocket /node/ws" --> na
    rt --> reg
    rt --> prov
    rt --> bots
    rt --> store
    na --> sa
    reg --> sa
    sa --> store
    prov --> store
    bots --> store
    store --> pg
    sa --> llm
    sa --> wfc
```

The rest of this document names every process, its lifetime, and its edges.

---

## 2. The supervision tree

`nexus/boot` builds one `OneForAll` root preceded by up to three standalone
`OneForOne` supervisors. Start order matters and is commented in the code: the
registries hydrate from the store, threads resolve providers through the
provider registry, and HTTP traffic must find live registries.

```mermaid
flowchart TB
    PSUP["plugin_sup (OneForOne, linked to boot)<br/>nexus/tools/plugin — only when NEXUS_PLUGINS is set"]
    MSUP["mcp_sup (OneForOne, linked to boot)<br/>nexus/tools/mcp_adapter — only when NEXUS_MCP_SERVERS_JSON is set"]
    WSUP["web_fetch_cache sup (OneForOne, UNLINKED from boot)<br/>nexus/tools/web_fetch_cache — when NEXUS_WEB_FETCH_CACHE_TTL_MS > 0"]
    ROOT["root supervisor (OneForAll)<br/>nexus/boot"]
    PSUP -.->|"boot runs plugin.boot: starts the tree, then<br/>bounded ListTools snapshot -> provider table<br/>(fail-loud: bad plugin halts boot)"| ROOT
    MSUP -.->|"boot runs mcp_adapter.boot: starts the tree, then<br/>concurrent ListTools probes -> foreign map<br/>(degrades: failed probe logs loudly, server stays<br/>mounted for hydration while creates re-ask live)"| ROOT
    WSUP -.->|"boot runs web_fetch_cache.boot: unlinked tree -> optional<br/>rescued Seam (crash-loop degrades to uncached fetches)"| ROOT
    ROOT -->|"1 — persistence is mandatory;<br/>unreachable DB fails boot"| STORE["store actor<br/>nexus/store/persist"]
    ROOT -->|"2 — loads + decrypt-validates<br/>every provider row"| PROV["provider registry<br/>nexus/llm/provider_registry"]
    ROOT -->|"3 — loads every bot row"| BOT["bot registry<br/>nexus/bot_registry"]
    ROOT -->|"4"| FACT["thread factory supervisor<br/>(temporary children)"]
    ROOT -->|"5 — prunes never-used threads,<br/>hydrates dormant set, then serves"| REG["thread registry<br/>nexus/thread/thread_registry"]
    ROOT -->|"6 — no shared UI child:<br/>UI runtimes and node adapters are per-connection"| MIST["mist HTTP + WS server<br/>nexus/web"]
    FACT -.->|"starts on demand"| SA["thread actors<br/>nexus/thread"]
    REG -.->|"monitors; restarts a dead<br/>actor via the factory,<br/>rehydrating from the store"| SA
```

Three standalone trees sit beside the `OneForAll` root, started before it in
`nexus/boot`:

1. **`plugin_sup`** (`nexus/tools/plugin`, when `NEXUS_PLUGINS` is set): a
   `OneForOne` supervisor over compiled-in tool-provider actors, **linked to
   boot** — a crash-looping plugin exhausts its tolerance and takes boot down
   (fail loudly), while a single crashing plugin restarts alone instead of
   restarting every thread actor. Boot calls `plugin.boot`, which starts the
   tree and runs each provider's bounded `ListTools` ask, returning the
   provider table as one value handed to both the bot registry's validation
   closure and the thread registry's resolution.
2. **`mcp_sup`** (`nexus/tools/mcp_adapter`, when `NEXUS_MCP_SERVERS_JSON` is
   set): a `OneForOne` supervisor over configured MCP stdio server adapters,
   **linked to boot** — with the opposite failure posture, because an MCP
   server is an external dependency. The adapter actors never crash: at boot,
   concurrent bounded `ListTools` probes check readiness, and a server that
   fails to spawn, answer, or produce a valid catalog logs loudly while
   **staying mounted in the foreign map** so hydration of previously frozen
   threads still works from the persisted manifest (`thread_toolset`) without
   contacting the server. Creates re-ask `ListTools` live and refuse with an
   honest 400 if the server is unavailable; a server that dies mid-life moves
   its adapter into a `Down` phase and renders tool errors until the next
   nexus restart re-spawns it. Only a server absent from config is absent from
   the foreign map.
3. **`web_fetch_cache` supervisor** (`nexus/tools/web_fetch_cache`, when
   `NEXUS_WEB_FETCH_CACHE_TTL_MS > 0`): a `OneForOne` supervisor over the
   single named cache actor, **unlinked from boot** after startup. If startup
   fails or the cache actor crash-loops and exhausts its supervisor, caching
   silently degrades to uncached fetches via a `rescue`-wrapped bounded seam
   (`250 ms`) and never restarts threads or halts boot.

After the root supervisor starts, `nexus/boot` runs `persist.boot_sweeps` to
clean up expired pairing grants, idle node credentials (`NEXUS_NODE_IDLE_DAYS`),
and any tombstoned workspace directories left behind by `prune_never_used` or a
prior crash (`nexus/workspace/gc.sweep`).

Crash policy: the root tree is deliberately aggressive. A crash loop at the
root halts the VM and the *outer* supervisor (systemd / Nomad / run script)
restarts it into a clean state; **persisted** history is rehydrated from the
store — with the caveat that turn commits, compaction writes, and context-token
watermarks travel the write-behind lane, so anything still queued at the moment
of a crash is lost. Everything below is designed so that the only things that
can kill a supervised actor are its own bugs — network, LLM, sandbox, and tool
failures are contained in unlinked workers (§5).

---

## 3. Process inventory by scope

This is the table the rest of the doc expands on: **what is shared, and what is
tied to what**.

| Process | Actor? | Count | Lifetime | Scope / tied to |
|---|---|---|---|---|
| store actor (`nexus/store/persist`) | y | 1 per VM | boot → shutdown | shared by everything; owns the Postgres pool |
| `plugin_sup` (`nexus/tools/plugin`) | y (supervisor) | 0..1 per VM (`NEXUS_PLUGINS` set) | boot → shutdown | separate `OneForOne` tree **linked to boot main**: a crash-looping plugin exhausts it and halts boot |
| plugin provider actor (`nexus/tools/plugin` SDK) | y | 1 per configured plugin | boot → shutdown (supervised) | one plugin's tools; registered under `nexus_plugin_<name>`, addressed by name; restart re-registers |
| plugin tool worker (`nexus/tools/plugin`) | n | 0..N per provider | one tool call | one tool call; **unlinked** + monitored by the provider actor (crash answers `plugin tool crashed`) |
| `mcp_sup` (`nexus/tools/mcp_adapter`) | y (supervisor) | 0..1 per VM (`NEXUS_MCP_SERVERS_JSON` set) | boot → shutdown | separate `OneForOne` tree **linked to boot main**; adapters never crash — failed servers log loudly, stay mounted for hydration, and fail live asks honestly |
| MCP adapter actor (`nexus/tools/mcp_adapter`) | y | 1 per configured server | boot → shutdown (supervised) | one stdio server's tools; registered under `nexus_plugin_<name>`, addressed by name; owns the server's BEAM port; `Down` phase on child exit, retry = nexus restart |
| `web_fetch_cache` sup + actor (`nexus/tools/web_fetch_cache`) | y | 0..1 per VM (`NEXUS_WEB_FETCH_CACHE_TTL_MS > 0`) | boot → shutdown | separate `OneForOne` tree **unlinked from boot**; named `nexus_web_fetch_cache`; bounded TTL+LRU cache of converted `web_fetch` docs (64 entries / 16 MiB default) |
| provider registry (`nexus/llm/provider_registry`) | y | 1 per VM | boot → shutdown | shared; owns provider rows + plaintext key decrypt memo |
| bot registry (`nexus/bot_registry`) | y | 1 per VM | boot → shutdown | shared; owns bot rows (no secrets — the stored row is the public shape) |
| thread registry (`nexus/thread/thread_registry`) | y | 1 per VM | boot → shutdown | shared; owns thread IDs, dormant summaries, live subjects, and the `(parent_thread_id, target_bot_id)` channel map |
| mist server (`nexus/web`) | y (listener) | 1 listener per VM | boot → shutdown | shared; spawns one bare handler process per HTTP request / WS connection |
| UI component runtime (`nexus/ui/runtime` → `nexus/ui`) | y | 1 per `/ws` WebSocket | **linked to the socket handler** — the pair die together | browser connection |
| UI off-loop workers (`nexus/ui`, `nexus/ui/settings`) | n | 0..N per UI runtime | one create / model-list / catalog / node-store op | unlinked + `rescue`-wrapped so blocking asks never stall the Lustre component loop |
| node adapter actor (`nexus/node/adapter`) | y | 1 per `/node/ws` WebSocket | **linked to + monitored by the socket handler**; monitors its thread actor | remote node TUI connection (`env` or `viewer` role); in `env` role also monitored by the thread actor so disconnect detaches its target |
| thread actor (`nexus/thread`) | y | 0..N | created on demand; replaced by the registry on crash | one thread (server-global, not per client) |
| turn worker (runs `nexus/thread/loop`) | n | ≤ 1 per thread at a time | one turn | one turn; unlinked + monitored by its thread actor |
| codemode engine child (`nexus/tools/codemode`) | n | 0..1 per turn worker | one codemode tool call | one tool call; **linked to the turn worker** (wall-clock kill, ~64 MiB heap ceiling) |
| codemode task children (`nexus/tools/codemode`) | n | 1 per started tool call | ≤ script deadline (killed at engine exit if unawaited) | one tool call; **linked to the codemode engine** |
| local `bash` kill-watchdog (`nexus/workspace`) | n | 0..1 per local `bash` call | one `bash` command | unlinked; monitors the turn worker to reap the process group / cgroup on unexpected worker death |
| workspace egress proxy acceptor + handlers (`nexus/workspace/egress_proxy`) | n | 0..1 acceptor + ≤ 64 handlers per proxied `bash` call | one proxied `bash` command | unlinked Erlang acceptor monitoring the calling turn worker for zero-leak teardown (Unix socket for `bwrap`, loopback TCP + Basic auth for `nono`/`none`) |
| utility worker (runs `nexus/thread/utility`) | n | ≤ 1 per thread | one title/tags attempt | one ordinary thread, background; unlinked + monitored |
| compaction worker (runs `nexus/thread/compaction`) | n | ≤ 1 per thread | one manual, auto, or overflow compaction call | one thread; unlinked + monitored by its thread actor |
| workspace disk GC worker (`nexus/workspace/gc`) | n | 0..N | one thread/bot delete cleanup | unlinked; on thread delete monitors/awaits cancelled turn workers (up to 5 s) before removing tombstoned directories and rows |
| provider `ListModels` / `ListModelInfos` fetch | n | 1 per request | one HTTP call | one-off inside the provider registry; unlinked, unmonitored |
| bot `Catalog` worker + per-server askers (`nexus/bot_registry` / `nexus/tools`) | n | 1 + 1 per MCP server per `Catalog` ask | one live catalog refresh | unlinked; fans out concurrent bounded `ListTools` asks off the bot registry loop |

**What "Actor?" means:** a `gleam_otp` actor — a mailbox-driven state
machine with its own message type, addressed through `Subject`s. This
includes the UI component runtime (`lustre.start_server_component` over
`actor.start`) and the node adapter actor. The `n` rows are **bare BEAM
processes running one function to completion**: nobody sends them messages —
their owner only holds a cancel subject *for* them (turn, utility, compaction)
or monitors their exit, and the link/monitor edges are what contain their
failures (§5).

Notes on the "ties":

- **No actor is tied to an LLM *connection*, because there are none.** Every
  model call is a fresh HTTP + SSE exchange. What is frozen per *thread*
  is the resolved `openai.Endpoint` (provider base URL + key + timeouts,
  pinned at create/hydration), the creation-time `thread_toolset` manifest
  (plain names or frozen foreign MCP schemas, resolved into runner bundles
  cached by manifest tuple), the workspace binding & network policy
  (`workspace_root`, `workspace_mode`, `workspace_net`, `workspace_domains`),
  and the `context_window` budget. The endpoint, system prompt, and toolset
  freezes serve the KV-cache contract.
- **Per-connection actors**: exactly one UI runtime per `/ws` socket and one
  node adapter per `/node/ws` socket. Nothing UI-side is shared between
  browser tabs; threads themselves are server-global, so every connected
  client sees the same thread events.
- **Postgres** is mandatory: there is no ephemeral fallback — if the store
  actor cannot start, boot fails.

---

## 4. Communication map

Among the nexus-process edges: solid = synchronous request/response
(`actor.call` / bounded subject ask); dashed = fire-and-forget message sends.
External transports are labeled on their own edges — WebSockets, stdio, and
`store → Postgres` pool connections — and are neither.

```mermaid
flowchart TB
    js["Browser tab<br/>(runtime.mjs)"]
    ws["mist /ws handler<br/>(1 per connection)"]
    rt["UI runtime<br/>(1 per connection)"]
    ntui["Remote node TUI<br/>(nexus-tui)"]
    nws["mist /node/ws handler<br/>(1 per connection)"]
    na["node adapter actor<br/>(1 per connection)"]
    reg["thread registry"]
    prov["provider registry"]
    bots["bot registry"]
    api["HTTP JSON API<br/>(bearer / pairing / healthz)"]
    sa["thread actor(s)"]
    tw["turn worker"]
    uw["utility worker"]
    cw["compaction worker"]
    eng["codemode engine<br/>+ task children"]
    plug["plugin provider actor(s)<br/>(1 per configured plugin)"]
    mcp["MCP adapter actor(s)<br/>(1 per configured server)"]
    wfc["web_fetch_cache actor<br/>(isolated OneForOne)"]
    store["store actor"]
    pg[("Postgres")]
    llm["OpenAI-compatible provider"]
    searx["SearxNG"]
    web["any web host (SSRF-guarded)"]
    wsfs[("local workspace /<br/>sandboxed bash + proxy")]
    mcpio[("MCP stdio server<br/>(child process)")]

    js <-- "WebSocket /ws" --> ws
    ws --- rt
    ntui <-- "WebSocket /node/ws" --> nws
    nws --- na
    nws -->|"node auth + touch"| store
    nws -->|"Get / EnvCapable"| reg
    rt -->|"List / Get / Create / Compact /<br/>meta / Channels / BotDeleted"| reg
    rt -->|"Join / Leave / Send / Stop / Describe"| sa
    rt -->|"provider CRUD, ListModels<br/>(Settings view)"| prov
    rt -->|"bot CRUD, Catalog, resolve<br/>(Settings, compose picker)"| bots
    rt -->|"nodes / grants (off-loop)<br/>(Environments info pane)"| store
    na -->|"Join / AttachTarget / Send"| sa
    sa -.->|"ThreadEvent fan-out<br/>(id + visit filtered)"| rt
    sa -.->|"ThreadEvent fan-out"| na
    reg -->|"resolve, hydrate, Describe, Inspect,<br/>RouteEnv, SetArchived, CancelTurn"| sa
    reg -->|"create-time ListTools freeze"| mcp
    bots -->|"Catalog live ListTools (off-loop)"| mcp
    sa -->|"spawn unlinked + monitor"| tw
    sa -->|"spawn unlinked + monitor"| uw
    sa -->|"spawn unlinked + monitor"| cw
    uw -->|"TagCorpus / UpgradeAutoTitle asks"| reg
    uw -->|"SSE stream (piggybacked prefix)"| llm
    cw -->|"SSE stream (piggybacked prefix)"| llm
    tw -->|"bot_message: Deliver ask<br/>env remote: RouteEnv ask"| reg
    tw -->|"bot_message: Get / list_bots: List<br/>(by name)"| bots
    tw -->|"SSE stream<br/>(nexus/llm/openai over net)"| llm
    tw -->|"tool exec"| eng
    tw -->|"tool exec (web_fetch / http_fetch)"| web
    tw -->|"web_fetch cache get/put<br/>(rescued)"| wfc
    tw -->|"tool exec (web_search)"| searx
    tw -->|"tool exec (local env)"| wsfs
    tw -->|"tool exec (remote env,<br/>provider protocol)"| na
    tw -->|"tool exec (provider protocol,<br/>by name)"| plug
    tw -->|"tool exec (provider protocol,<br/>by name)"| mcp
    mcp -->|"JSON-RPC over stdio<br/>(newline-delimited)"| mcpio
    sa -.->|"commit_hook / compaction_hook /<br/>usage_hook (write-behind)"| store
    reg -->|"sync reads + metadata + GC"| store
    prov -->|"boot load + CRUD"| store
    bots -->|"boot load + CRUD + GC"| store
    api --> reg
    api --> prov
    api --> bots
    api --> store
    store --> pg
```

### Message vocabulary (what actually flows)

- **UI runtime → thread registry & thread actor**: calls `thread_registry` for
  `List`, `Get` (resolve/lazy-start), `Create`, `Compact`, metadata mutations
  (`SetTitle`, `AutoTitle`, `SetPinned`, `SetTags`, `SetArchived`), `Delete`,
  `BotDeleted`, and channel views (`Channels`, `ChannelOf`). Once `Get`
  returns the live thread subject, the UI runtime sends `Join` (subscribe +
  replay), `Leave`, `Send`, `Stop`, and `Describe` directly to the thread actor
  (resolving fresh from the registry per action so traffic follows restarts).
  Blocking operations (create-from-bot, live model lists, bot tool catalog,
  and the Environments info pane's direct `store` reads/mints/revokes for
  `node` / `node_grant` rows) run in unlinked, `rescue`-wrapped workers off the
  Lustre loop.
- **Node adapter (`/node/ws`) → thread actor**: `/node/ws` authenticates the
  node token against the `node` table in `store`, resolves the thread via
  `thread_registry.Get`, and checks `EnvCapable` for `env`-role joins. Once
  upgraded, the per-connection `nexus/node/adapter` actor monitors the thread
  actor, sends `Join` (and `AttachTarget` with its `EnvExec(provider_sub, pid)`
  in `env` role), forwards client `Send` frames into the thread actor, bridges
  inbound `tool_provider.Call` / `Cancelled` messages from turn workers onto
  WebSocket frames, and forwards `ThreadEvent` fan-out back through the
  socket-owner process (mist requires only the socket owner to send frames).
- **Thread actor → subscribers (UI runtimes + node adapters)**:
  `ThreadEvent(thread_id, visit, kind)` fan-out — `Hello`, `UserEcho`,
  `AssistantFull`, `ReasoningFull`, `Token`, `Reasoning`,
  `TurnDone`/`TurnStopped`/`TurnFailed`, tool-call lifecycle (`ToolCallDelta`,
  `ToolCallAssembled`, `ToolResult`, `LoopStatus`), `MetaUpdated`,
  `UsageUpdated`, and compaction events (`CompactionStarted`, `Compacted`,
  `CompactionFinished`). The `thread_id` + `visit` generation pair are
  **filter keys**: a UI runtime shares one event subject across every thread it
  visits and drops deliveries from any other thread or stale earlier visit.
- **Registry → thread** is the primary direction — a thread actor's own
  message loop never calls back into the registry. The thread sees the
  outside world through closures injected at start: its turn / utility /
  compaction runners, its write-behind store hooks (`commit_hook`,
  `compaction_hook`, `usage_hook`), and its frozen endpoint. The asks that
  cross registry boundaries all originate in **unlinked workers**, never a
  thread actor (§8 rule 1's exception class):
  - the **utility worker** asks `thread_registry` for the tag corpus
    (`TagCorpus`, by registered name) and to land the parsed title/tags
    (`UpgradeAutoTitle`);
  - the **turn worker** asks `bot_registry` by name for `bot_message`'s sender
    display name (`Get`) and `list_bots` (`List`), and asks `thread_registry`
    for `Deliver` (bot-to-bot routing, guards, channel find-or-create, and send
    into target) and `RouteEnv` (forwarded to the live thread actor's pure
    `EnvExec` map lookup so the worker can dispatch remote workspace calls
    directly to the attached node adapter).
  All are deadlock-safe because they originate in workers nothing waits on
  synchronously and their answer paths never call into a waiting worker (§8
  rule 1).
- **HTTP surface → registries & store**: the same registry subjects and store
  seam the UI uses, over mist routes:
  - bearer-token-authed (`NEXUS_UI_TOKEN`) JSON routes: `/threads` CRUD
    (`POST /threads` accepts only `{"bot": id}` — threads are bot-only),
    `/threads/<id>/send`, `/threads/<id>/stop`, `/threads/<id>/state`
    (read-only `Inspect` debug dump), `/providers` CRUD +
    `/providers/<id>/models`, `/bots` CRUD, `/nodes` list/create/revoke;
  - bearer-token-authed HTML/asset/WS routes: `/`, `/threads/<id>`,
    `/lustre/runtime.mjs`, `/css/pico.min.css`, `/ws`;
  - non-UI-token routes: `/healthz` (open), `POST /nodes/pair` (authenticated
    by the one-time pairing code itself), and `/node/ws` (authenticated by
    per-thread node token).
- **No registry-to-registry edges.** The bot registry, provider registry,
  and thread registry are mutually ignorant; orchestration lives with the
  callers (web and the UI runtime, through `nexus/thread/thread_create` — the
  one creation path both surfaces share):
  - `POST`/`PATCH /bots` validate `provider_id` against the provider-registry
    subject the web/UI layer already holds (friendly 400; the
    `ON DELETE RESTRICT` FK is the backstop);
  - `DELETE /bots/<id>` tells `thread_registry.bot_deleted` to scrub in-memory
    `bot_id` provenance pointers after the bot registry deletes the row;
  - the provider registry's delete guard counts bots through the **store**
    (`count_bots_for_provider`, alongside `count_threads_for_provider`) — never
    a call into the bot registry;
  - create-from-bot resolves the bot and its provider in `thread_create`,
    copies the bot's frozen fields (provider, model, system prompt, toolset,
    context window, workspace policy) into `NewThread`, and pins the model
    alias as-is (aliases are not validated at create — a stale alias fails its
    first turn at stream time);
  - `thread_registry` holds the bot registry's *process name* only to build
    worker-side closures (`sender_name`, `list_bots`) resolved via
    `try_send_named` inside the unlinked turn worker — no message ever flows
    registry → registry. The delivery path's bot lookups (`find_bot_by_name`,
    `allow_inbound`) are store reads.

---

## 5. Ephemeral workers (crash containment)

Network-, LLM-, and OS-facing work runs **outside the actor that owns it**,
spawned unlinked so a crash or timeout kills at most the task that was running.
The turn, utility, and compaction workers are additionally **monitored** by
their thread actor; the provider registry's `ListModels` / `ListModelInfos`
fetch, the bot registry's `Catalog` worker, workspace disk GC, and UI off-loop
workers are unlinked and unmonitored (with caller timeouts or `rescue` wraps);
and the store's Postgres queries run **inside** the supervised store actor.

```mermaid
sequenceDiagram
    participant B as Client (UI runtime / node adapter)
    participant S as Thread actor
    participant W as Turn worker (unlinked)
    participant L as Provider (SSE)
    participant St as Store actor

    B->>S: Send(text)
    S->>S: append + commit user turn immediately<br/>(a failed turn keeps it)
    S->>St: commit_hook — write-behind (user turn)
    S->>W: spawn + monitor (working transcript, cancel subject)
    loop bounded iterations (NEXUS_MAX_TOOL_ITERATIONS, default 32)
        W->>L: stream (full active-window re-encode)
        L-->>W: SSE deltas, reasoning, native tool calls, usage
        W-->>S: WorkerEvent → fan-out to every subscriber
        W->>W: execute tools (web_fetch / web_search / codemode /<br/>workspace local or remote / bot_message / plugins / MCP)
    end
    W->>S: WorkerDone(outcome)
    S->>S: done/stopped/guard outcomes install the worker's<br/>extended transcript (a commit) — a transport<br/>error (StreamErrored) commits none<br/>(context-length 400 arms overflow compaction + retry)
    S->>St: commit_hook(tr) + usage_hook(tokens) — write-behind
    S-->>B: UsageUpdated + TurnDone / TurnStopped / TurnFailed
```

- **Turn worker** — runs the bounded agent loop (`nexus/thread/loop`): stream →
  assemble tool calls → execute → append → stream again, until done, guard,
  user `Stop`, or transport failure. It holds its *own* working transcript;
  the thread actor's committed transcript advances at two points: at `Send`
  (the user message is appended and committed immediately, `commit_hook` fired
  before the worker starts) and at `WorkerDone` (done/stopped/guard outcomes
  install the worker's extended transcript and fire `commit_hook`; only a
  transport error, `StreamErrored`, commits nothing). The cancel subject is
  threaded through every stream call and interruptible tool run (`codemode`,
  `bash`, remote env/plugin/MCP calls), so `Stop` aborts in-flight work and
  answers not-yet-started sibling calls with synthetic cancelled results.
  `ToolCtx` carries the per-thread `Delivery` closures (`bot_message`,
  `list_bots`) and, when the frozen toolset includes workspace tools, the
  frozen `Environment` handle (local workspace root/sandbox/network policy plus
  the `RouteEnv` remote-dispatch closure).
- **Codemode engine** — for a `codemode` tool call, the turn worker spawns a
  **linked** engine child running the sandboxed Lua VM (wall-clock deadline
  kill, ~64 MiB heap ceiling). The engine in turn spawns **linked** task
  children — one per started tool call (`tools.<name>` spawns eagerly and hands
  the script a handle to `await`), reaped at engine exit whether awaited or
  not. The links cascade teardown inward while the turn worker stays unlinked
  from its thread actor.
- **Local `bash` watchdog & egress proxy** — local `bash` runs in the turn
  worker over a BEAM port (`none`, `bwrap`, or `nono` sandbox; optional Linux
  cgroup v2 memory/pids caps and `prlimit`). Each command spawns an unlinked
  owner-death watchdog (`nexus/workspace`) that monitors the turn worker to
  reap the process group / host port OS PID and transient cgroup if the worker
  dies abruptly. When the thread's frozen `workspace_net` policy is `proxy`
  (optionally scoped by `workspace_domains`), the command also spawns an
  ephemeral SSRF-guarded HTTP/HTTPS egress proxy (`nexus/workspace/egress_proxy`
  — Unix socket bind-mounted into `bwrap`, or authenticated loopback TCP for
  `nono`/`none`) whose acceptor monitors the turn worker and spawns up to 64
  per-connection handler processes, tearing down listeners and sockets on stop
  or worker death.
- **Utility worker** — background title/tags branch (`nexus/thread/utility`),
  spawned once per eligible ordinary thread (never on bot channels) after a
  committed exchange (debounced, once-per-thread, `PASS` re-arms up to its
  cap). It piggybacks on the committed transcript's cached prefix with the
  thread's frozen envelope plus a `max_completion_tokens` delta. It is
  invisible to callers: a `Send` or manual `Compact` arriving mid-attempt
  **cancels** it instead of reporting `Busy`, and its reply becomes thread
  metadata (title/tags), never transcript content. The worker asks
  `thread_registry` for the tag corpus (`TagCorpus`) and to apply the parsed
  title and tags behind the `UpgradeAutoTitle` provenance guard.
- **Compaction worker** — context-summarization branch
  (`nexus/thread/compaction`), spawned unlinked and monitored by the thread
  actor for three triggers:
  - **Manual** (`/compact [focus]`): foreground — cancels any utility worker,
    blocks `Send` (`Busy`), and is cancellable via `Stop`;
  - **Auto**: post-turn debounced when active tokens cross the configured
    threshold (`NEXUS_COMPACTION_THRESHOLD_PCT` against the thread's frozen
    `context_window`), invisible to callers (`Send` cancels it);
  - **Overflow**: reactive recovery when a turn fails with a matched
    context-length HTTP 400 — compacts up to a safe boundary keeping the
    already-committed failing user message in the tail, installs the
    checkpoint, and retries the turn once without duplicating the user row.
  It piggybacks on the cached prefix up to `cutoff_index` using the thread's
  frozen envelope; on success the thread actor appends the checkpoint to its
  transcript sidecar and fires `compaction_hook` (`RecordCompaction`).
- **Workspace disk GC worker** (`nexus/workspace/gc`) — unlinked process
  spawned after thread or bot deletion removes rows and tombstones
  `workspace` rows. On thread delete (`cleanup_async_after`), it monitors and
  waits up to 5 s for any cancelled turn workers to exit before removing
  directories and hard-deleting tombstones (deferring to the next boot sweep
  if any worker outlives the drain window).
- **`ListModels` / `ListModelInfos` fetch** — the provider registry resolves
  an endpoint from state synchronously, then runs the live HTTP fetch in an
  unlinked, unmonitored process (dropped if the caller's budget expired), so a
  slow provider never stalls `Resolve`.
- **Bot `Catalog` worker** — `bot_registry` handles `Catalog` off-loop in an
  unlinked worker that calls `tools.catalog`, which fans out one unlinked
  bounded `ListTools` asker per mounted MCP server concurrently so slow
  servers never stall bot CRUD.
- **UI off-loop workers** — `nexus/ui` and `nexus/ui/settings` spawn unlinked,
  `rescue`-wrapped workers for blocking asks (create-from-bot, provider model
  lists, bot tool catalog, and Environments pane node/grant store operations)
  and dispatch results back into the connection's Lustre runtime.

---

## 6. Shared actors in detail

### Store actor (`nexus/store/persist`)

One pog-backed actor owning the single Postgres pool. Two lanes:

- **Write-behind**: fire-and-forget messages sent from thread actors' injected
  hooks and applied strictly in arrival order:
  - `Commit` (turn commits; message inserts carry
    `on conflict (thread_id, seq) do nothing` for idempotent replay),
  - `RecordCompaction` (atomic `pog.transaction` inserting the
    `thread_compaction` checkpoint alongside message/watermark sync),
  - `SetLastContextTokens` (context-occupancy watermark for hydration).
- **Write-through (synchronous)**: reads and metadata mutations called by the
  registries (`thread_registry`, `provider_registry`, `bot_registry`), plus
  direct `node` / `node_grant` / `workspace` calls from `web`, `node/adapter`,
  UI off-loop workers, and `workspace/gc`.

`persist.boot_sweeps` runs once after the supervision tree boots (expired
pairing grants, idle node credentials, and tombstoned workspace disk GC). The
`nexus/store` module above it is the mockable seam (record of functions) plus
pure transcript⇄row mappers — `gleam test` never touches a database.

### Provider registry

Loads and decrypt-validates the whole provider table at boot (bad envelope
or unreachable store fails boot loudly). Plaintext keys exist only inside
`ResolvedProvider` handed to callers; reads reply with masked metadata.
`Resolve` decrypts lazily into a memo invalidated by update/delete. CRUD
pre-checks existence/name-uniqueness in state; deletes are refused while
threads or bots pin the provider (`ON DELETE RESTRICT` — both halves of the
guard are store counts; see the no-cross-edges rule in §4).

### Bot registry

Owns the `bot` rows (named creation-time thread templates: provider, model,
optional system prompt, optional toolset, `allow_inbound`, optional
`context_window`, and workspace policy — `workspace_mode`, `workspace_net`,
`workspace_domains`; no secrets, so the stored row is the public shape). Loads
the whole table at boot (unreachable store fails boot); write-through CRUD
with in-state duplicate-name pre-check and toolset validation via boot's
injected closure; deletes are unguarded (`thread.bot_id` is `ON DELETE SET NULL`)
and trigger `workspace_gc.cleanup_async` for any tombstoned unreferenced
bot-shared workspaces. Serves `Catalog` off-loop via an unlinked worker. Never
resolves providers (§4's no-edges rule) and never touches the LLM network.

### Thread registry

Owns user-visible thread IDs, dormant summaries, live actor subjects/monitors,
and the per-toolset runner bundle cache. At boot it runs `prune_never_used`
(skipping any parent that has child channels), hydrates the dormant set from
the store, lazily starts hydrated actors on first `Get`, and replaces crashed
thread actors through the factory by rehydrating from the store (subject to
the write-behind loss window in §2).

Key responsibilities:

- **Bot-only creation & toolset freeze**: every thread is created from a bot
  (`NewThread.bot_id` is required). With the default sentinel (`toolset: None`),
  creation resolves `tools.default_names(cfg)` (every usable compiled tool —
  `web_fetch`, plus `codemode` if enabled, and the four workspace tools if
  `NEXUS_WORKSPACE_ROOT` is set; `http_fetch` and plugins like `searxng__search`
  are opt-in) PLUS `bot_message` and `list_bots`. An explicit bot
  toolset is resolved verbatim. `freeze_entries` makes one bounded live
  `ListTools` ask per distinct referenced MCP server and persists the canonical
  manifest in `thread_toolset`; hydration replays frozen entries without
  contacting MCP servers.
- **Per-thread runner wrappers**: at create/hydrate, the registry wraps the
  cached bundle's turn runner per thread with:
  - the `Delivery` context (closing over `thread_id`, `bot_id`, hop depth
    derived from the initiating user message's persisted origin sidecar + 1,
    and worker-side asks for `Deliver`, `sender_name`, and `list_bots`);
  - the `Environment` handle (when env tools are present), closing over the
    thread's frozen workspace root/policy and the worker-side `RouteEnv` ask.
- **Bot channels & `Deliver`**:
  - `Deliver` guards, in order: unknown sender (`sender thread is gone`),
    archived sender (`sender thread is archived`), target resolution
    (thread ID first, then exact/case-insensitive bot name via store read;
    store error refuses retryably), self-addressing, `allow_inbound` gate,
    hop depth (`NEXUS_MAX_BOT_HOPS`), archived target, and busy target.
  - Name-addressed deliveries route through the in-memory `dm` map keyed by
    **`(from_thread_id, target_bot_id)`** — one channel per parent thread. On a
    map miss (including after restart) or stale entry, the registry re-derives
    from the store via `find_channel` (backed by the partial unique index
    `thread_channel` on `(parent_thread_id, bot_id)`) before creating; a store
    error refuses retryably and never falls through to creation, and a channel
    whose DB insert fails is refused (`ChannelPersistFailed`), never started
    unpersisted.
  - Channels carry `parent_thread_id`, are titled directly with the target
    bot's name (no utility runs), and are filtered out of `List` registry-side
    (exposed instead via `Channels` / `ChannelOf` and still directly
    addressable by `Get` / `/threads/<id>/state`).
- **Persistence-first archive & delete cascades**:
  - `SetArchived` updates the full `parent_thread_id` subtree in one recursive
    SQL CTE first, then syncs memory and notifies live actors via bounded
    `SetArchived` asks without stopping in-flight turns.
  - `Delete` hard-deletes in the store first (FK `ON DELETE CASCADE` removes
    the channel subtree and tombstones workspaces), walks the live subtree to
    ask `CancelTurn` (collecting active turn worker PIDs), kills the actors,
    drops records/`dm` entries, and hands tombstones + worker PIDs to
    `workspace_gc.cleanup_async_after` (or defers to boot sweep if any actor
    failed to answer `CancelTurn`).
- **Environment routing**: `EnvCapable` gates `/node/ws` `env`-role joins, and
  `RouteEnv` forwards a turn worker's remote-target lookup to the live thread
  actor.

### Thread actor

Owns, per live thread:
- the committed transcript (in-memory authority, with display-only sidecars for
  reasoning, tool outcomes, timestamps, bot origins, and append-only
  compaction checkpoints);
- the fan-out subscriber map (UI runtimes and node adapters, each monitored —
  dying connections are pruned automatically);
- the turn lifecycle (one turn at a time; `Send` while streaming or during
  foreground manual compaction is rejected `Busy`; archived threads refuse
  human `Send` and manual `Compact`);
- the display-only `turn_view` mirror (lets mid-turn joins replay the
  in-flight turn);
- bounded metric history and context usage tracking (`ContextUsage`, measured
  from provider `usage` or calibrated byte estimate);
- utility-attempt and compaction bookkeeping (manual `/compact`, post-turn
  auto-compaction debounce, reactive overflow recovery with single retry);
- the live environment roster and `target → EnvExec(sub, pid)` execution map
  (monitoring attached node adapter PIDs; execution map mutates immediately,
  while system-authored roster status lines queue behind in-flight turns).

---

## 7. Endpoints, connections, and threads — what is frozen where

| Frozen thing | Scope | Why |
|---|---|---|
| Tool schemas + `tool_choice` envelope | per thread (creation-time `thread_toolset` manifest — plain names or frozen foreign MCP schemas — resolved into bundles cached by manifest tuple) | the envelope never varies mid-thread, so prefixes stay cacheable; threads of one toolset share their tools head |
| `openai.Endpoint` (base URL, key, timeouts) + model | per thread, pinned at create/hydration | a thread only ever exists with its `(provider, model)` pin in place |
| System prompt | per thread (refrozen from `thread.system_prompt` on hydration) | part of the immutable prefix |
| Workspace binding & network policy | per thread (`workspace_root`, `workspace_mode`, `workspace_net`, `workspace_domains`, frozen at create) | later config or bot edits never re-aim a thread's files or widen its network tier |
| `context_window` budget | per thread (copied from bot or `NEXUS_DEFAULT_CONTEXT_WINDOW` at create) | stable context-occupancy bar and auto-compaction threshold (display/budget only, never request bytes) |
| Compaction checkpoints (`summary` + `roster_snapshot` + `cutoff_index`) | per checkpoint in the thread's append-only sidecar | deterministic active-window projection (`request_messages`) with constant framing so hydration re-encodes byte-identically |
| Request bytes | per prefix — immutable forever (`nexus/thread/transcript.to_request` is the only encode path) | the KV-cache contract |
| UI runtime + per-client model | per `/ws` browser connection | tabs never mirror each other; a UI crash costs one socket |
| Node adapter actor | per `/node/ws` client connection | one node session per socket; disconnect detaches only that node |

---

## 8. Dependency rules (structural, do not add edges)

1. **registry → thread is the primary direction; unlinked workers may ask
   the registries — the exception class.** A thread actor's own message loop
   never calls any registry. The thread sees the outside world through closures
   injected at start. The asks that cross registry boundaries all originate in
   **unlinked workers** (never a thread actor):
   - the utility worker's `TagCorpus` + guarded `UpgradeAutoTitle` asks against
     `thread_registry`;
   - the turn worker's `bot_message` / `list_bots` asks (`Get` and `List`
     against `bot_registry` resolved by name via `try_send_named`, and
     `Deliver` against `thread_registry`);
   - the turn worker's remote-env `RouteEnv` ask against `thread_registry`
     (forwarded to the live thread actor's pure `EnvExec` map lookup; the
     worker then calls the node adapter directly without blocking either
     registry or thread actor).
   Deadlock-safe by construction: each ask originates in a worker nothing waits
   on synchronously (the thread actor monitors, never blocks on, its workers);
   each answer path is bounded — registry state, a few synchronous store reads,
   and at most one bounded ask into an immediately-answering actor — and no
   path leads from a registry back into a waiting worker, so no cycle can
   close. Cross-actor asks use manual send + bounded receive on an asker-owned
   subject (or `try_send_named` / `rescue`), so timeouts or dead callees
   degrade to refusals or retryable tool errors, never crashes.
2. **thread → store only via injected fire-and-forget hooks** (`commit_hook`,
   `compaction_hook`, `usage_hook`); synchronous store access lives in the
   registries, in the node/pairing surfaces (`web`, `node/adapter`, and UI
   off-loop workers for `node`/`node_grant` rows), and in `workspace/gc` for
   tombstone cleanup — never inside a thread actor's loop.
3. **threads never call the provider registry, and registries never call each
   other.** Boot injects a provider resolver into `thread_registry`, and
   endpoints are frozen into the thread spec before the actor exists.
   `bot_registry`, `provider_registry`, and `thread_registry` have no
   registry-to-registry edges: caller-side validation and cross-entity
   orchestration go through the store or the calling layer (`thread_create`,
   `web`, `ui`).
4. **Leaf domain modules stay acyclic.** `nexus/tools/codemode` must not import
   `nexus/tools` (so codemode cannot invoke itself); `nexus/workspace`,
   `nexus/workspace/egress_proxy`, `nexus/thread/delivery`, and
   `nexus/thread/compaction` similarly remain actor-free leaf modules.
5. **`nexus/thread/transcript` is the single request-encoding path.** No
   volatile metadata (thread IDs, metrics, timestamps, reasoning, bot origins)
   may enter `messages`; sidecars live beside `messages`, and compaction
   checkpoints project the active request window deterministically from frozen
   text with constant framing strings.
6. **One UI runtime per socket, no shared UI state.** Static assets are
   vendored and served by nexus itself — no public CDNs.

---

## 9. External systems

| System | Used by | Notes |
|---|---|---|
| Postgres | store actor | mandatory; sequential migrations in `sql/migrations/` applied by `nexus/store/migrate` |
| OpenAI-compatible provider(s) | turn, utility, and compaction workers; provider registry (`ListModels` / `ListModelInfos`) | N rows in `provider`; streaming SSE with cancel + timeouts (`nexus/llm/openai`) |
| SearxNG | `searxng` plugin (`searxng__search`, turn worker via `plugin_sup`) | optional opt-in plugin (`NEXUS_PLUGINS=searxng` + `NEXUS_SEARXNG_BASE_URL`); never in the default toolset |
| Any web host | `web_fetch` (default, cached via `web_fetch_cache`) & `http_fetch` (opt-in raw HTTP) tools (turn worker) | SSRF-guarded, size- and time-bounded (`nexus/tools/net`) |
| Local workspace / OS sandbox | `bash`, `read_file`, `write_file`, `list_dir` tools (turn worker) | enabled by `NEXUS_WORKSPACE_ROOT`; optional `bwrap` / `nono` sandbox (`NEXUS_WORKSPACE_SANDBOX`), cgroup v2 / `prlimit` caps, and per-command SSRF-guarded egress proxy |
| MCP stdio servers | MCP adapter actors (`mcp_sup`) | optional (`NEXUS_MCP_SERVERS_JSON`); newline-delimited JSON-RPC over stdio; schemas freeze per thread at create |
| Browser | UI runtime via `/ws`; scripting API via JSON | client scripts and Pico CSS served self-hosted from `priv/` |
| Remote node TUI ([nexus-tui](https://github.com/jhillyerd/nexus-tui)) | node adapter via `/node/ws`; pairing via `/nodes/pair` and `/nodes` | outbound WebSocket client; `env` role serves remote workspace calls, `viewer` role joins read/send only |

---

## 10. Out-of-VM entry points

Separate OS processes from the same codebase — none of them are long-lived
server actors:

- `nexus` / `nexus/boot` (`gleam run`) — the server described above.
- `nexus/store/migrate` (`gleam run -m nexus/store/migrate`) — applies pending
  `sql/migrations/*.sql` inside transactions, tracked in `schema_migration`;
  the only schema-apply path.
- `nexus/dev_seed` (`gleam run -m nexus/dev_seed`) — out-of-band first-provider
  seeding (CI / compose bootstrap, before the server exists).
- `audit/ttft` (`gleam run -m audit/ttft`) — standalone warm/cold TTFT audit
  harness, deliberately decoupled from the server's config module.
- `nexus/store/verify` (`gleam run -m nexus/store/verify`) — live-Postgres
  differential contract runner executing `nexus/store/contract` against the
  real `nexus/store/persist` actor in an isolated temporary schema.
- `nexus/workspace/verify` (`gleam run -m nexus/workspace/verify`) — live Linux
  sandbox escape probe runner (`bwrap` and/or `nono`) verifying confinement,
  secret scrub, network isolation, grandchild reaping, and resource caps.
- `gleam test` — fully offline; persistence goes through the in-memory store
  seam, and the golden prefix test replays an archived real thread.
