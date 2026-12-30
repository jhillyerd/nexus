//// Phase 2 durable persistence: the swappable store seam.
////
//// Mirrors the seam pattern of `nexus/tools/net`: policy and pure mapping live
//// here, the byte-moving implementation lives behind it
//// (`nexus/store/persist` — a pog-backed actor over the queries generated
//// by squirrel from `src/nexus/store/sql`). The seam is a record of
//// functions so offline tests can substitute a fully in-memory store and
//// `gleam test` never touches a database.
////
//// KV-cache contract (the hard constraint): the store persists *rows*,
//// never request bodies. Hydration rebuilds a transcript exclusively
//// through `nexus/thread/transcript.new(model, system_prompt)` + the existing
//// `append_*` functions — there is no second encoding or construction
//// path anywhere — so a hydrated thread re-encodes byte-identically
//// (guarded by the golden restart tests).
////
//// Row model (messages table, `sql/migrations/`):
//// - `role` is one of the transcript roles 'user' | 'assistant' | 'tool'.
//// - A plain user or assistant message is one row.
//// - An assistant message carrying N tool calls is N consecutive
////   `ToolCallRow`s (one per call); the FIRST row of the run carries the
////   message text in `content` ('' when the message had no text). A
////   maximal run of consecutive tool-call rows is exactly one assistant
////   message — the OpenAI protocol never places two assistant messages
////   back-to-back without a tool result between them.
//// - A tool result is one row; `name` is resolved from the preceding
////   assistant call (display metadata, like the SSE replay does) and
////   `ok` is persisted as the replay value (the transcript itself does
////   not carry an ok flag). Each row's `at` carries the display-only
////   wall-clock stamp (`thread_message.created_at`) so the chat log's
////   per-message ages survive a reload; on a call run it follows the
////   same first-row-only rule as `content`.
//// - The system prompt is NOT a row: it lives in `thread.system_prompt`
////   and hydration refreezes it via `transcript.new`.
//// - `seq` is the 0-based index of the row within the thread
////   (transcript message index minus one, skipping the system message).
////   `message_count` on the thread row counts messages INCLUDING the
////   system prompt, matching Phase 1's `ThreadSummary.message_count`.

import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import glopenai/chat.{type ChatMessage}
import nexus/auth
import nexus/bot
import nexus/node
import nexus/project
import nexus/schedule
import nexus/skill
import nexus/thread
import nexus/thread/transcript.{type Transcript}
import nexus/tools.{type ToolsetEntry, ToolsetEntry}

/// Managed workspace kind (`workspace.kind`, workspace-sandbox plan Phase 1;
/// extended with `ProjectWorkspace` in `docs/plans/projects.md`, Phase 1, and
/// `SkillWorkspace` in `docs/plans/skills.md`, Phase 3).
pub type WorkspaceKind {
  ThreadWorkspace
  BotWorkspace
  ProjectWorkspace
  TmpWorkspace
  SkillWorkspace
}

/// Encode a `WorkspaceKind` to its SQL `workspace.kind` value.
pub fn workspace_kind_to_string(kind: WorkspaceKind) -> String {
  case kind {
    ThreadWorkspace -> "thread"
    BotWorkspace -> "bot"
    ProjectWorkspace -> "project"
    TmpWorkspace -> "tmp"
    SkillWorkspace -> "skill"
  }
}

/// Decode a SQL `workspace.kind` value into a `WorkspaceKind`.
pub fn workspace_kind_from_string(raw: String) -> Result(WorkspaceKind, Nil) {
  case raw {
    "thread" -> Ok(ThreadWorkspace)
    "bot" -> Ok(BotWorkspace)
    "project" -> Ok(ProjectWorkspace)
    "tmp" -> Ok(TmpWorkspace)
    "skill" -> Ok(SkillWorkspace)
    _ -> Error(Nil)
  }
}

/// A managed workspace directory tracked in `workspace`
/// (`docs/plans/completed/workspace-sandbox.md`, Phase 1). `deleted_at` is `None` while
/// live and `Some(epoch_s)` once tombstoned awaiting disk removal.
pub type StoredWorkspace {
  StoredWorkspace(
    id: String,
    kind: WorkspaceKind,
    root: String,
    rel_path: String,
    thread_id: Option(String),
    bot_id: Option(String),
    project_slug: Option(String),
    created_at: Int,
    last_used_at: Option(Int),
    deleted_at: Option(Int),
  )
}

/// Minimal identity of a tombstoned workspace awaiting guarded disk GC.
pub type TombstonedWorkspace {
  TombstonedWorkspace(id: String, root: String, rel_path: String)
}

/// Resolved live workspace row returned by `ensure_bot_workspace`
/// (workspace-sandbox plan Phase 3, Option B).
pub type BotWorkspaceRef {
  BotWorkspaceRef(id: String, root: String, rel_path: String)
}

/// Resolved live workspace row returned by `ensure_project_workspace`
/// (`docs/plans/projects.md`, Phase 1).
pub type ProjectWorkspaceRef {
  ProjectWorkspaceRef(id: String, root: String, rel_path: String)
}

/// Resolved live workspace row returned by `ensure_skill_workspace`
/// (`docs/plans/skills.md`, Phase 3).
pub type SkillWorkspaceRef {
  SkillWorkspaceRef(id: String, root: String, rel_path: String)
}

/// Outcome of a persistence-first project soft-delete transaction
/// (`docs/plans/projects.md`, Phase 1): the affected thread IDs (archived and
/// marked `read_only = true`) and any tombstoned `projects/<slug>` workspace
/// rows awaiting guarded disk GC.
pub type DeletedProject {
  DeletedProject(
    archived_thread_ids: List(String),
    tombstoned_workspaces: List(TombstonedWorkspace),
  )
}

/// Outcome of `store.delete_project` (`docs/plans/scheduled-tasks.md`, Phase 1):
/// serializes with concurrent schedule writes on the project row lock so a
/// project referenced by any schedule is refused atomically.
pub type DeleteProjectResult {
  ProjectDeleted(DeletedProject)
  ProjectNotFound
  ProjectReferencedBySchedules(List(String))
}

/// Managed workspace links attached to a stored thread (workspace-sandbox
/// plan Phase 1). `workspace_id` + `rel_path` identify the main workspace
/// (`threads/<id>`, `bots/<id>`, or legacy `<id>`); `tmp_id` + `tmp_rel_path`
/// identify its per-thread scratch temp dir (`tmp/<id>`, `None` on legacy
/// backfilled threads).
pub type ThreadWorkspaces {
  ThreadWorkspaces(
    workspace_id: String,
    rel_path: String,
    tmp_id: Option(String),
    tmp_rel_path: Option(String),
  )
}

/// A stored thread's organizational metadata — exactly the Phase 1
/// `ThreadSummary` field set minus live state (streaming, metrics).
pub type StoredSummary {
  StoredSummary(
    id: String,
    /// The pinned provider (frozen at creation with the model, contract
    /// rule 2; `thread.provider_id` → `provider.id`).
    provider_id: String,
    model: String,
    /// The organizational block (title/tags/pin/archive), shared
    /// verbatim with the registry's live `Record` (`thread.ThreadMeta`,
    /// issue #75) so a new metadata column is one field in one place.
    meta: thread.ThreadMeta,
    /// The frozen toolset manifest persisted at creation (plugin-api
    /// plan Phase 2; it replaced the bots-plan-P2 plain name list) —
    /// the ordered entries a dormant thread rehydrates its runner
    /// bundle from. Foreign (MCP) entries carry their frozen canonical
    /// schema + description; plain entries are bare names. Never
    /// NULL-for-default: plain threads carry the default set, bot
    /// threads the bot-resolved list.
    toolset: List(ToolsetEntry),
    /// Frozen per-thread skill bindings persisted at creation
    /// (`docs/plans/skills.md`, Phase 1): maps each frozen name placed into
    /// `thread.system_prompt` to its `source` and optional DB `skill_id`.
    skills: List(skill.ThreadSkill),
    /// The RESOLVED workspace root frozen at creation (environments
    /// plan Phase 1): `Some` only on env-carrying threads — hydration
    /// rebuilds the environment handle from it, so a later
    /// `NEXUS_WORKSPACE_ROOT` change can never re-aim an existing
    /// thread's files.
    workspace_root: Option(String),
    /// Managed workspace rows linked to this thread (workspace-sandbox
    /// plan Phase 1): `None` on plain threads or legacy test fixtures.
    workspaces: Option(ThreadWorkspaces),
    /// Frozen workspace outbound network tier copied from the bot at thread
    /// creation (workspace-sandbox plan Phase 3). Execution metadata only —
    /// never enters request bytes.
    workspace_net: bot.WorkspaceNet,
    /// Frozen proxy domain allowlist copied from the bot at thread creation
    /// (workspace-sandbox plan Phase 3). Empty = public internet via
    /// SSRF-checked proxy.
    workspace_domains: List(String),
    /// The creation-time roster row (environments plan Phase 1):
    /// `Some(#(text, stamp))` on env threads — persisted ATOMICALLY
    /// with the thread row (insert_thread's roster CTE) so the
    /// write-behind watermark (seeded from `message_count`, which
    /// counts the roster row) matches the stored rows from the very
    /// first insert. Without it, the first commit would start past
    /// the roster and it would never persist (CodeRabbit review).
    roster: Option(#(String, Int)),
    /// Epoch seconds; bumped on turn commit.
    last_active_at: Int,
    /// Includes the system prompt (Phase 1 semantics).
    message_count: Int,
    /// Frozen context-window budget in tokens (`None` = unconfigured).
    /// Display/budget metadata only — never enters request bytes.
    context_window: Option(Int),
    /// Latest known active context token count persisted at turn commit,
    /// used to seed the UI usage pill on hydration before the next turn.
    last_context_tokens: Option(Int),
  )
}

/// A stored thread including the frozen system prompt — everything needed
/// to rebuild its transcript. `system_prompt` is contract rule 2: frozen at
/// creation, stored so hydration refreezes the identical prefix even if
/// `NEXUS_SYSTEM_PROMPT` changed between runs.
pub type StoredThread {
  StoredThread(summary: StoredSummary, system_prompt: String)
}

/// A stored provider row — **ciphertext only**. `api_key_encrypted` is
/// the `nexus/support/crypto` envelope; the store never sees plaintext keys
/// (encryption lives in the provider registry, so this seam and its
/// mocks stay secret-free). `None` = a keyless provider (local
/// endpoints).
pub type StoredProvider {
  StoredProvider(
    id: String,
    /// Display + lookup key (unique).
    name: String,
    /// OpenAI-compatible base URL, ends `/v1`.
    base_url: String,
    /// AES-256-GCM envelope (`0x01 || nonce(12) || tag(16) ||
    /// ciphertext`, AAD = provider id); `None` = keyless.
    api_key_encrypted: Option(BitArray),
    /// Envelope key version — 1 today; exists so rotation is additive.
    key_version: Int,
    /// Always `'openai'` today; exists so future dialects need no
    /// schema change.
    dialect: String,
    enabled: Bool,
    /// Epoch seconds.
    created_at: Int,
    /// Epoch seconds; bumped on update.
    updated_at: Int,
  )
}

/// One append-only message row. The write shape and the read shape are the
/// same type; `seq` is assigned by the store, not carried here. `at` is
/// the row's display-only wall-clock epoch stamp (the transcript's
/// timestamp sidecar round-tripped through `thread_message.created_at`);
/// `None` for rows persisted before the column existed. On ToolCallRow —
/// like `content` and `reasoning` — it is set on the FIRST row of a run
/// only: a call run is one assistant message, so it carries one stamp.
pub type MessageRow {
  UserRow(
    content: String,
    /// Display-only provenance (bots P3b): the sending bot's display name
    /// frozen at send time; `None` = a human sent it. The transcript
    /// origin sidecar round-tripped through `thread_message.author` —
    /// never a request byte.
    author: Option(String),
    /// The bot-to-bot hop count at delivery (0 = human). `NOT NULL
    /// DEFAULT 0` in the schema, so it always reads back.
    hop_depth: Int,
    at: Option(Int),
  )
  AssistantRow(
    content: String,
    /// The model's chain-of-thought for this message, when it emitted
    /// any. Display-only — never sent back to the model. Plain text for
    /// the same byte-stability rationale as `tool_args` (never jsonb).
    reasoning: Option(String),
    at: Option(Int),
  )
  ToolCallRow(
    /// The assistant message's text — set on the FIRST row of a run, ''
    /// on continuation rows.
    content: String,
    call_id: String,
    name: String,
    /// Raw model-emitted argument JSON, byte-stable (a `text` column on
    /// purpose: jsonb would normalize it — see the `tool_args` invariant
    /// in AGENTS.md).
    arguments: String,
    /// The message's reasoning — set on the FIRST row of a run only,
    /// exactly like `content`.
    reasoning: Option(String),
    at: Option(Int),
  )
  ToolResultRow(
    call_id: String,
    name: String,
    ok: Bool,
    content: String,
    at: Option(Int),
  )
}

/// A stored bot row — the whole bot entity, secret-free by nature (see
/// `nexus/bot`: the stored row IS the public shape, one type shared
/// verbatim like `thread.ThreadMeta`). `system_prompt: None` = the
/// global default, resolved at thread CREATION, never at request time.
pub type StoredBot =
  bot.Bot

/// A stored project row — the whole project entity, secret-free by nature
/// (`docs/plans/projects.md`, Phase 1).
pub type StoredProject =
  project.Project

/// A stored schedule row (`docs/plans/scheduled-tasks.md`, Phase 1).
pub type StoredSchedule =
  schedule.Schedule

/// A stored schedule_run audit row (`docs/plans/scheduled-tasks.md`, Phase 1).
pub type StoredScheduleRun =
  schedule.ScheduleRun

/// Atomic schedule tick update paired with a `schedule_run` insert.
pub type ScheduleTickUpdate {
  ScheduleTickUpdate(
    schedule_id: String,
    next_run_at: Option(Int),
    enabled: Bool,
    disabled_reason: Option(String),
    updated_at: Int,
  )
}

/// Atomic schedule state update paired with finishing a `schedule_run`.
pub type ScheduleRunOutcomeUpdate {
  ScheduleRunOutcomeUpdate(
    schedule_id: String,
    consecutive_failures: Int,
    last_run_at: Option(Int),
    enabled: Bool,
    disabled_reason: Option(String),
    next_run_at: Option(Int),
    updated_at: Int,
  )
}

/// A stored Postgres-backed skill row (`docs/plans/skills.md`, Phase 1).
pub type StoredSkill =
  skill.StoredSkill

pub type StoredSkillFile =
  skill.StoredSkillFile

/// Referencing bot count for one static (non-DB) skill in `bot_static_skill`.
pub type StaticSkillBotCount {
  StaticSkillBotCount(
    source: skill.SkillSourceKind,
    name: String,
    bot_count: Int,
  )
}

/// A stored node row — the whole node entity plus its token HASH (no
/// plaintext secret at rest; plaintext never reaches the store). Shared
/// verbatim like `StoredBot`.
pub type StoredNode =
  node.Node

/// A stored pairing grant row (docs/plans/tui-pairing.md) — the whole
/// entity plus the code HASH, never the plaintext code. Shared
/// verbatim like `StoredNode`.
pub type StoredGrant =
  node.Grant

/// A stored user account row (docs/plans/completed/auth.md, Phase 1) — password hash
/// only, never plaintext. Shared verbatim like `StoredNode`.
pub type StoredAccount =
  auth.Account

/// A stored browser cookie session row (docs/plans/completed/auth.md, Phase 1) —
/// SHA-256 token hash only, never plaintext.
pub type StoredAccountSession =
  auth.AccountSession

/// Joined session + account lookup result for cookie authentication.
pub type StoredResolvedSession =
  auth.ResolvedSession

/// A stored scoped API key row (docs/plans/completed/auth.md, Phase 2) — SHA-256 token
/// hash only, never plaintext.
pub type StoredApiKey =
  auth.ApiKeyRecord

/// Joined API key + account lookup result for bearer authentication.
pub type StoredResolvedApiKey =
  auth.ResolvedApiKey

/// A stored compiled-in plugin row — **ciphertext only**
/// (`docs/plans/completed/plugin-config.md`, Phase 1). `secrets_encrypted` is the
/// `nexus/support/crypto` envelope (AAD = `"plugin:" <> name`); the store
/// never sees plaintext secrets (encryption lives in `plugin_registry`, so
/// this seam and its mocks stay secret-free). `None` = no secrets set.
pub type StoredPlugin {
  StoredPlugin(
    name: String,
    enabled: Bool,
    /// Non-secret config fields serialized as a JSON object (`"{}"` when empty).
    settings_json: String,
    /// AES-256-GCM envelope of the JSON secrets object; `None` = no secrets.
    secrets_encrypted: Option(BitArray),
    /// Envelope key version — 1 today; exists so rotation is additive.
    key_version: Int,
    /// Epoch seconds.
    created_at: Int,
    /// Epoch seconds; bumped on update.
    updated_at: Int,
  )
}

/// A stored MCP server row (stdio or Streamable HTTP) — **ciphertext only**
/// for secrets (`docs/plans/completed/plugin-config.md` Phase 4; GitHub #258).
/// Both `env_encrypted` (stdio) and `headers_encrypted` (http) are
/// `nexus/support/crypto` envelopes (AAD = `"mcp_server:" <> name`); the store
/// never sees plaintext values (encryption lives in `mcp_registry`, so this
/// seam and its mocks stay secret-free). `None` = no configured env/headers.
pub type StoredMcpServer {
  StoredMcpServer(
    name: String,
    enabled: Bool,
    /// Transport kind: `"stdio"` or `"http"`.
    transport: String,
    /// Auth mode: `"headers"` (static encrypted headers, default) or `"oauth"`
    /// (OAuth 2.1 browser authorization; HTTP transport only).
    auth_mode: String,
    /// Stdio executable path (`Some` for `"stdio"`, `None` for `"http"`).
    command: Option(String),
    /// CLI arguments serialized as a JSON string array (`"[]"` when empty).
    args_json: String,
    /// AES-256-GCM envelope of the JSON env object; `None` = no env overrides.
    env_encrypted: Option(BitArray),
    /// Streamable HTTP endpoint URL (`Some` for `"http"`, `None` for `"stdio"`).
    url: Option(String),
    /// AES-256-GCM envelope of the JSON HTTP headers object; `None` = no custom headers.
    headers_encrypted: Option(BitArray),
    /// Optional per-call timeout override in ms (`None` = config default).
    timeout_ms: Option(Int),
    /// Envelope key version — 1 today; exists so rotation is additive.
    key_version: Int,
    /// Epoch seconds.
    created_at: Int,
    /// Epoch seconds; bumped on update.
    updated_at: Int,
  )
}

/// Stored OAuth 2.1 metadata and encrypted token/client credentials for one
/// HTTP MCP server (`docs/plans/mcp-oauth.md`, Phase 1).
/// `secrets_encrypted` is a `nexus/support/crypto` AES-256-GCM envelope
/// (AAD = `"mcp_server_oauth:" <> mcp_server_name`) packing
/// `{"access_token", "refresh_token", "client_secret"}`; the store never sees
/// plaintext secrets. `None` = no tokens or client secret persisted yet.
pub type StoredMcpServerOAuth {
  StoredMcpServerOAuth(
    /// Foreign key to `mcp_server.name` (ON DELETE CASCADE).
    mcp_server_name: String,
    /// OAuth client identifier (manual, CIMD URL, or DCR-issued); `None` before discovery/config.
    client_id: Option(String),
    /// Discovered authorization endpoint URL; `None` before discovery.
    authorization_endpoint: Option(String),
    /// Discovered token endpoint URL; `None` before discovery.
    token_endpoint: Option(String),
    /// Space-delimited OAuth scopes (empty string when default/unset).
    scopes: String,
    /// AES-256-GCM envelope of `{access_token, refresh_token, client_secret}`; `None` if unset.
    secrets_encrypted: Option(BitArray),
    /// Access token expiry as epoch seconds; `None` if no token or no expiry reported.
    token_expires_at: Option(Int),
    /// Envelope key version — 1 today; exists so rotation is additive.
    key_version: Int,
    /// Epoch seconds.
    updated_at: Int,
  )
}

/// Sanitized store error (already safe to log; never contains secrets).
pub type StoreError =
  String

/// The swappable seam. Every function is synchronous except `commit`,
/// `record_compaction`, and `set_last_context_tokens`, which must never block
/// the caller (they ride the thread actor's commit/compaction path):
/// implementations enqueue and persist write-behind, in order.
pub type Store {
  Store(
    // All stored summaries plus the IDS of rows skipped as corrupt (a
    // manifest that will not decode). The skipped ids let the registry
    // seed its minting counter PAST them — a corrupt row's id must
    // never be reminted (its insert would collide) — while the row
    // itself stays skipped (loud log at the store; the thread is
    // unreachable until the row is repaired).
    /// Every stored thread (boot hydration of the dormant set).
    list_summaries: fn() ->
      Result(#(List(StoredSummary), List(String)), StoreError),
    /// One stored thread incl. system prompt. `Error` for unknown ids.
    get_thread: fn(String) -> Result(StoredThread, StoreError),
    /// All rows of one thread in seq order (lazy start / restart
    /// hydration). Also teaches the store the thread's persisted length.
    load_messages: fn(String) -> Result(List(MessageRow), StoreError),
    /// All compaction checkpoints of one thread in chronological order
    /// (oldest first, by insertion id) for lazy start / restart hydration.
    load_compactions: fn(String) ->
      Result(List(transcript.Compaction), StoreError),
    /// Persist a new thread row (write-through at create).
    insert_thread: fn(StoredSummary, String) -> Result(Nil, StoreError),
    /// The channel re-derivation lookup (bot-channels plan, #123): the
    /// existing channel row for one (parent thread, target bot) pair, if
    /// any. `Ok(None)` = no row, the caller may create; `Ok(Some(id))` =
    /// a channel already exists — repoint the map and deliver; `Error` =
    /// a store outage, which the caller NEVER treats as a miss (a
    /// transient outage must not duplicate a channel that may well
    /// exist) — it refuses with the retryable vocabulary instead.
    find_channel: fn(String, String) -> Result(Option(String), StoreError),
    /// Write-behind turn commit: enqueue the (full, immutable) committed
    /// transcript. The store appends the delta past what it already
    /// persisted, in seq order, then bumps recency + count. Replay of an
    /// unchanged or shorter transcript is a no-op; duplicate seqs are
    /// skipped (idempotent crash recovery).
    commit: fn(String, Transcript) -> Nil,
    /// Write-behind atomic compaction persistence (context-compaction §6.3):
    /// inside ONE transaction, idempotently flushes any uncommitted message
    /// delta rows of `transcript`, inserts the `thread_compaction` row, and
    /// updates `thread.last_context_tokens` when `checkpoint.after_tokens`
    /// is present. Ordered in the same mailbox as `commit`.
    record_compaction: fn(String, Transcript, transcript.Compaction) -> Nil,
    /// Write-behind context-token watermark: persist the latest active
    /// context token count (`>= 0`) for hydration seeding. Fire-and-forget
    /// so thread actors never block on database writes.
    set_last_context_tokens: fn(String, Int) -> Nil,
    /// Metadata write-through (mirrors the registry's setters).
    set_title: fn(String, String) -> Result(Nil, StoreError),
    /// Guarded like the registry: applies only while the stored title is
    /// the untouched auto default. `Ok(True)` when it applied.
    auto_title: fn(String, String) -> Result(Bool, StoreError),
    /// Guarded by provenance ONLY on BOTH sides (utility-tags plan §3.6):
    /// replaces the stored title AND display tags in one statement while
    /// `title_source = 'auto'` and `tags_source = 'auto'` — the model title
    /// may upgrade the heuristic placeholder; a manual rename or a manual
    /// tag edit each close their side forever, atomically. Twin of the
    /// registry's UpgradeAutoTitle in-memory guard. `Ok(True)` when it
    /// applied.
    auto_meta_upgrade: fn(String, String, List(String)) ->
      Result(Bool, StoreError),
    /// The manual tags save: one atomic triple-write of the display set,
    /// the manual set, and `tags_source = 'manual'` (utility-tags plan
    /// §3.5) — the freeze closes the row's auto-tag path forever.
    set_tags: fn(String, List(String)) -> Result(Nil, StoreError),
    set_pinned: fn(String, Bool) -> Result(Nil, StoreError),
    /// Archiving clears the pin (Phase 1 invariant, enforced in SQL too).
    archive: fn(String) -> Result(Nil, StoreError),
    unarchive: fn(String) -> Result(Nil, StoreError),
    /// Hard delete; cascades to the thread's channels and message rows, and
    /// tombstones owned workspaces in the same statement. Returns the
    /// tombstoned workspaces awaiting guarded disk removal.
    delete_thread: fn(String) -> Result(List(TombstonedWorkspace), StoreError),
    /// Boot sweep: delete every never-used stored thread older than the
    /// grace window — one statement, so the work is bounded wherever it
    /// runs (the registry calls it inside its actor-initialiser
    /// deadline). Also tombstones pruned threads' workspaces atomically.
    /// Returns the deleted ids; an error leaves the store untouched.
    prune_never_used: fn() -> Result(List(String), StoreError),
    // ---- workspace rows (docs/plans/completed/workspace-sandbox.md, Phase 1) ----
    /// Every tombstoned workspace (`deleted_at IS NOT NULL`), oldest
    /// tombstone first — read by the boot GC sweep.
    list_deleted_workspaces: fn() ->
      Result(List(TombstonedWorkspace), StoreError),
    /// Hard-delete one tombstoned workspace row after its directory has
    /// been removed on disk (or confirmed absent). Scoped to tombstoned
    /// rows so GC can never drop a live workspace.
    delete_workspace: fn(String) -> Result(Nil, StoreError),
    /// Insert a standalone workspace row (crash-recovery tests and
    /// Phase 3 shared bot workspaces).
    insert_workspace: fn(StoredWorkspace) -> Result(Nil, StoreError),
    /// Find or create the single live shared workspace row for a bot
    /// (workspace-sandbox plan Phase 3, Option B): `(bot_id, root, rel_path,
    /// created_at)`. Idempotent under concurrent thread creates.
    ensure_bot_workspace: fn(String, String, String, Int) ->
      Result(BotWorkspaceRef, StoreError),
    /// Find or create the single live shared workspace row for a project
    /// (`docs/plans/projects.md`, Phase 1): `(project_slug, root, rel_path,
    /// created_at)`. Idempotent under concurrent thread creates.
    ensure_project_workspace: fn(String, String, String, Int) ->
      Result(ProjectWorkspaceRef, StoreError),
    /// Find or create the single live read-only skill staging workspace row
    /// for a thread (`docs/plans/skills.md`, Phase 3): `(thread_id, root,
    /// rel_path, created_at)`. Idempotent under concurrent first env calls;
    /// fails closed if the thread is missing or the row is tombstoned.
    ensure_skill_workspace: fn(String, String, String, Int) ->
      Result(SkillWorkspaceRef, StoreError),
    // ---- project rows (docs/plans/projects.md, Phase 1) ----
    /// Every non-deleted project, ordered by `lower(name), slug`.
    list_projects: fn() -> Result(List(StoredProject), StoreError),
    /// One non-deleted project by slug (`Ok(None)` if unknown or deleted).
    get_project: fn(String) -> Result(Option(StoredProject), StoreError),
    /// Persist a new project row. Returns `Ok(True)` if inserted, `Ok(False)`
    /// on slug collision (live or previously soft-deleted).
    insert_project: fn(StoredProject) -> Result(Bool, StoreError),
    /// Update a non-deleted project's mutable `name` and `brief` at
    /// `updated_at`. Returns `Ok(False)` if missing or deleted.
    update_project: fn(String, String, String, Int) -> Result(Bool, StoreError),
    /// Soft-hide a non-deleted project at `now`. Returns `Ok(False)` if
    /// missing or deleted.
    archive_project: fn(String, Int) -> Result(Bool, StoreError),
    /// Restore an archived non-deleted project at `now`. Returns `Ok(False)`
    /// if missing or deleted.
    unarchive_project: fn(String, Int) -> Result(Bool, StoreError),
    /// Permanently soft-delete a project at `now` inside one transaction:
    /// locks the live project row `FOR UPDATE`, refuses if any schedule
    /// references it, otherwise archives + locks its threads
    /// (`read_only = true`, `workspace_id = null`) and tombstones its live
    /// project workspace.
    delete_project: fn(String, Int) -> Result(DeleteProjectResult, StoreError),
    // ---- provider rows (docs/plans/multi-provider.md §5.3) ----
    /// Every stored provider, ordered by id (registry boot load). The
    /// ciphertext rides along: decryption lives in the registry.
    list_providers: fn() -> Result(List(StoredProvider), StoreError),
    /// One stored provider incl. envelope. `Error` for unknown ids.
    get_provider: fn(String) -> Result(StoredProvider, StoreError),
    /// Persist a new provider row (write-through at create). Errors on
    /// duplicate id or name, like the schema's constraints.
    insert_provider: fn(StoredProvider) -> Result(Nil, StoreError),
    /// Full-metadata update. `replace_key = False` keeps the stored
    /// envelope and `key_version` — a PATCH without an api_key must not
    /// null the key; `True` writes `api_key_encrypted` from the record,
    /// where `None` means become keyless.
    update_provider: fn(StoredProvider, Bool) -> Result(Nil, StoreError),
    /// Threads pinning this provider — the registry's delete guard.
    count_threads_for_provider: fn(String) -> Result(Int, StoreError),
    /// Hard delete; refused (`Error`) while any thread or bot pins the
    /// provider (the FKs are the enforcement). Disabling is the
    /// reversible path.
    delete_provider: fn(String) -> Result(Nil, StoreError),
    // ---- bot rows (docs/plans/completed/bots.md, Phase 1) ----
    /// Every stored bot, ordered by id (registry boot load). No
    /// secrets: the row is the public shape.
    list_bots: fn() -> Result(List(StoredBot), StoreError),
    /// One stored bot. `Error` for unknown ids.
    get_bot: fn(String) -> Result(StoredBot, StoreError),
    /// Persist a new bot row (write-through at create). Errors on
    /// duplicate id or name, like the schema's constraints.
    insert_bot: fn(StoredBot) -> Result(Nil, StoreError),
    /// Full-metadata update (the registry merges the PATCH first; the
    /// statement is a plain replace).
    update_bot: fn(StoredBot) -> Result(Nil, StoreError),
    /// Hard delete. Tombstones any unreferenced shared bot workspace in the
    /// same transaction and returns those tombstones; workspaces still
    /// referenced by live threads stay live with `bot_id = NULL`.
    delete_bot: fn(String) -> Result(List(TombstonedWorkspace), StoreError),
    /// Bots pointing at this provider — the provider registry's delete
    /// guard's bot half (a store COUNT, never a bot-registry call).
    count_bots_for_provider: fn(String) -> Result(Int, StoreError),
    // ---- node rows (docs/plans/completed/environments.md, Phase 2b) ----
    /// Every stored node, ordered by id. Rows carry their thread_id —
    /// consumers scope by it (the info pane renders one thread's rows).
    list_nodes: fn() -> Result(List(StoredNode), StoreError),
    /// One stored node by (THREAD, NAME) — the stateless
    /// token-verification lookup key: the /node/ws upgrade
    /// authenticates the pair, so a row answers only for its own
    /// thread (per-thread node names, environments 2b-2). `Error` for
    /// unknown (thread, name) pairs.
    get_thread_node: fn(String, String) -> Result(StoredNode, StoreError),
    /// Persist a new node row (write-through at pair). Errors on
    /// duplicate id or name, like the schema's constraints.
    insert_node: fn(StoredNode) -> Result(Nil, StoreError),
    /// Bump the node's last-seen stamp on an authenticated connect.
    touch_node: fn(String) -> Result(Nil, StoreError),
    /// Hard delete (token revoke): removes the node's authority.
    delete_node: fn(String) -> Result(Nil, StoreError),
    // ---- node pairing grants (docs/plans/tui-pairing.md, Phase A) ----
    /// Every stored grant, ordered by id. The exchange scans these
    /// against a presented code (constant-time verify; grants are few —
    /// one-hour rows) and the info pane / e2e read the same list.
    list_node_grants: fn() -> Result(List(StoredGrant), StoreError),
    /// Persist a new grant row (write-through at mint). Errors on
    /// duplicate id, like the schema's constraint.
    insert_node_grant: fn(StoredGrant) -> Result(Nil, StoreError),
    /// Record a successful exchange: use_count + 1, last_used_at now
    /// (best-effort at the route, like `touch_node`).
    touch_node_grant: fn(String) -> Result(Nil, StoreError),
    /// Revoke a grant (row delete — future exchanges answer the merged
    /// unknown/expired 404). Idempotent like `delete_node`.
    delete_node_grant: fn(String) -> Result(Nil, StoreError),
    /// Boot sweep (Phase D wires the call): expired grants are pure
    /// garbage — the plaintext died at mint.
    delete_expired_node_grants: fn() -> Result(Nil, StoreError),
    /// Boot sweep (the hygiene half): delete nodes whose credential has
    /// gone idle past `idle_days` (since last seen; created_at for
    /// never-connected). Returns the swept NAMES (logged at boot); `0`
    /// idle days never reaches this call (the caller checks the config).
    delete_idle_nodes: fn(Int) -> Result(List(String), StoreError),
    // ---- plugin rows (docs/plans/completed/plugin-config.md, Phase 1) ----
    /// Every stored plugin row, ordered by name (registry boot load). The
    /// ciphertext rides along: decryption lives in `plugin_registry`.
    list_plugins: fn() -> Result(List(StoredPlugin), StoreError),
    /// Insert or update a plugin's configuration row (write-through).
    upsert_plugin: fn(StoredPlugin) -> Result(Nil, StoreError),
    // ---- mcp_server rows (docs/plans/completed/plugin-config.md, Phase 4) ----
    /// Every stored MCP server row, ordered by name (registry boot load).
    /// Ciphertext rides along: decryption lives in `mcp_registry`.
    list_mcp_servers: fn() -> Result(List(StoredMcpServer), StoreError),
    /// Insert or update an MCP server row (write-through).
    upsert_mcp_server: fn(StoredMcpServer) -> Result(Nil, StoreError),
    /// Hard delete one MCP server row by name (write-through).
    delete_mcp_server: fn(String) -> Result(Nil, StoreError),
    // ---- mcp_server_oauth rows (docs/plans/mcp-oauth.md, Phase 1) ----
    /// One stored OAuth metadata/credentials row by MCP server name
    /// (`Ok(None)` if not yet persisted).
    get_mcp_server_oauth: fn(String) ->
      Result(Option(StoredMcpServerOAuth), StoreError),
    /// Insert or update an MCP server's OAuth row (write-through).
    upsert_mcp_server_oauth: fn(StoredMcpServerOAuth) -> Result(Nil, StoreError),
    /// Hard delete one MCP server's OAuth row by server name (write-through).
    delete_mcp_server_oauth: fn(String) -> Result(Nil, StoreError),
    // ---- account & session rows (docs/plans/completed/auth.md, Phase 1) ----
    /// Total number of user accounts (`0` means first-run `/setup` is open).
    count_accounts: fn() -> Result(Int, StoreError),
    /// Every stored account, oldest first.
    list_accounts: fn() -> Result(List(StoredAccount), StoreError),
    /// One stored account by id (`Ok(None)` if not found).
    get_account: fn(String) -> Result(Option(StoredAccount), StoreError),
    /// One stored account by case-insensitive username (`Ok(None)` if not found).
    get_account_by_username: fn(String) ->
      Result(Option(StoredAccount), StoreError),
    /// Atomically insert the first `admin` account during `/setup`.
    /// Returns `Ok(True)` if inserted, `Ok(False)` if an account already existed.
    insert_initial_admin: fn(StoredAccount) -> Result(Bool, StoreError),
    /// Insert a new user account (errors on duplicate id or username).
    insert_account: fn(StoredAccount) -> Result(Nil, StoreError),
    /// Update an account's role at `updated_at`. Returns `Ok(True)` if updated,
    /// `Ok(False)` if missing or refused by the last-active-admin guard.
    update_account_role: fn(String, auth.Role, Int) -> Result(Bool, StoreError),
    /// Disable an account at `disabled_at` and delete all its active sessions.
    /// Returns `Ok(True)` if disabled, `Ok(False)` if missing or refused by the
    /// last-active-admin guard.
    disable_account: fn(String, Int) -> Result(Bool, StoreError),
    /// Re-enable a disabled account at `updated_at`.
    enable_account: fn(String, Int) -> Result(Bool, StoreError),
    /// Update an account's password hash at `updated_at`.
    update_account_password: fn(String, String, Int) -> Result(Bool, StoreError),
    /// Hard-delete an account (cascades to sessions). Returns `Ok(True)` if
    /// deleted, `Ok(False)` if missing or refused by the last-active-admin guard.
    delete_account: fn(String) -> Result(Bool, StoreError),
    /// Insert a new browser cookie session (SHA-256 token hash only).
    insert_account_session: fn(StoredAccountSession) -> Result(Nil, StoreError),
    /// Resolve a session and its owning account by SHA-256 token hash.
    get_account_session_by_token_hash: fn(String) ->
      Result(Option(StoredResolvedSession), StoreError),
    /// Update a session's `last_seen_at` timestamp (epoch seconds).
    touch_account_session: fn(String, Int) -> Result(Nil, StoreError),
    /// Delete one session by id.
    delete_account_session: fn(String) -> Result(Nil, StoreError),
    /// Delete one session by its SHA-256 token hash.
    delete_account_session_by_token_hash: fn(String) -> Result(Nil, StoreError),
    /// Delete all sessions for an account.
    delete_account_sessions_for_account: fn(String) -> Result(Nil, StoreError),
    /// Delete all sessions for an account except `keep_session_id`.
    delete_other_account_sessions: fn(String, String) -> Result(Nil, StoreError),
    /// Sweep all sessions with `expires_at <= now_s`.
    delete_expired_account_sessions: fn(Int) -> Result(Nil, StoreError),
    // ---- api_key rows (docs/plans/completed/auth.md, Phase 2) ----
    /// All API keys belonging to one account, newest first.
    list_api_keys_for_account: fn(String) ->
      Result(List(StoredApiKey), StoreError),
    /// All API keys across all accounts (admin Settings → Users), newest first.
    list_all_api_keys: fn() -> Result(List(StoredApiKey), StoreError),
    /// Insert a new scoped API key (SHA-256 token hash only).
    insert_api_key: fn(StoredApiKey) -> Result(Nil, StoreError),
    /// Resolve an API key and its owning account by SHA-256 token hash.
    get_api_key_by_token_hash: fn(String) ->
      Result(Option(StoredResolvedApiKey), StoreError),
    /// Update an API key's `last_used_at` timestamp (epoch seconds).
    touch_api_key: fn(String, Int) -> Result(Nil, StoreError),
    /// Revoke (delete) one API key by id (admin action). Returns `Ok(True)` if
    /// deleted, `Ok(False)` if missing.
    delete_api_key: fn(String) -> Result(Bool, StoreError),
    /// Revoke (delete) one API key belonging to a specific account. Returns
    /// `Ok(True)` if deleted, `Ok(False)` if missing or owned by another user.
    delete_api_key_for_account: fn(String, String) -> Result(Bool, StoreError),
    // ---- skill rows (`docs/plans/skills.md`, Phase 1) ----
    /// Every Postgres-backed skill row, ordered by name then id.
    list_skills: fn() -> Result(List(StoredSkill), StoreError),
    /// One Postgres-backed skill row by id (`Error` for unknown ids).
    get_skill: fn(String) -> Result(StoredSkill, StoreError),
    /// Persist a new Postgres-backed skill row.
    insert_skill: fn(StoredSkill) -> Result(Nil, StoreError),
    /// Atomically persist a new Postgres-backed skill row and all its bundled
    /// resource files in one statement (used by `skill_registry.import_skill`).
    insert_skill_with_files: fn(StoredSkill, List(StoredSkillFile)) ->
      Result(Nil, StoreError),
    /// Full-metadata update of a Postgres-backed skill row. Returns
    /// `Ok(True)` if updated, `Ok(False)` if missing.
    update_skill: fn(StoredSkill) -> Result(Bool, StoreError),
    /// Hard-delete one Postgres-backed skill row (cascades `bot_skill`,
    /// nulls `thread_skill.skill_id`). Returns `Ok(True)` if deleted,
    /// `Ok(False)` if missing.
    delete_skill: fn(String) -> Result(Bool, StoreError),
    /// Referencing bot counts for static (non-DB) skills in `bot_static_skill`.
    list_static_skill_bot_counts: fn() ->
      Result(List(StaticSkillBotCount), StoreError),
    /// All frozen skill bindings for one thread, ordered by frozen name.
    list_thread_skills: fn(String) ->
      Result(List(skill.ThreadSkill), StoreError),
    // ---- skill_file rows (`docs/plans/skills.md`, Phase 2) ----
    /// All bundled resource files for one Postgres-backed skill, ordered by path.
    list_skill_files: fn(String) -> Result(List(StoredSkillFile), StoreError),
    /// Bundled resource file paths for one Postgres-backed skill, ordered by path.
    list_skill_file_paths: fn(String) -> Result(List(String), StoreError),
    /// One bundled resource file by `(skill_id, path)` (`Error` if missing).
    get_skill_file: fn(String, String) -> Result(StoredSkillFile, StoreError),
    /// Insert or replace one bundled resource file for a Postgres-backed skill.
    upsert_skill_file: fn(StoredSkillFile) -> Result(Nil, StoreError),
    /// Delete one bundled resource file by `(skill_id, path)`. Returns
    /// `Ok(True)` if deleted, `Ok(False)` if missing.
    delete_skill_file: fn(String, String) -> Result(Bool, StoreError),
    // ---- schedule & schedule_run rows (`docs/plans/scheduled-tasks.md`) ----
    /// Every stored schedule, ordered by `lower(name), id`.
    list_schedules: fn() -> Result(List(StoredSchedule), StoreError),
    /// One stored schedule by id (`Ok(None)` if missing).
    get_schedule: fn(String) -> Result(Option(StoredSchedule), StoreError),
    /// Persist a new schedule row (locks live project `FOR SHARE` when scoped).
    /// Returns `Ok(False)` if the referenced project is missing or soft-deleted.
    insert_schedule: fn(StoredSchedule) -> Result(Bool, StoreError),
    /// Update a stored schedule row (locks live project `FOR SHARE` when scoped).
    /// Returns `Ok(False)` if the schedule is missing or the project is missing/deleted.
    update_schedule: fn(StoredSchedule) -> Result(Bool, StoreError),
    /// Hard-delete a schedule (cascades `schedule_run`, nulls `thread.schedule_id`).
    delete_schedule: fn(String) -> Result(Bool, StoreError),
    /// Names of all schedules referencing `bot_id` (enabled or disabled).
    list_schedule_names_for_bot: fn(String) -> Result(List(String), StoreError),
    /// Names of all schedules referencing `project_slug` (enabled or disabled).
    list_schedule_names_for_project: fn(String) ->
      Result(List(String), StoreError),
    /// Recent runs for one schedule, newest first (capped by `limit`).
    list_schedule_runs: fn(String, Int) ->
      Result(List(StoredScheduleRun), StoreError),
    /// Atomically persist an optional schedule tick update and insert a
    /// `schedule_run` row in one transaction.
    claim_schedule_run: fn(Option(ScheduleTickUpdate), StoredScheduleRun) ->
      Result(Nil, StoreError),
    /// Attach the created/resolved `thread_id` to an active `schedule_run`.
    update_schedule_run_thread: fn(String, String) -> Result(Nil, StoreError),
    /// Atomically mark a `schedule_run` finished and optionally update the
    /// parent schedule's failure counter / `last_run_at` / auto-pause state.
    finish_schedule_run: fn(
      String,
      schedule.RunStatus,
      Int,
      Option(String),
      Option(ScheduleRunOutcomeUpdate),
    ) -> Result(Nil, StoreError),
    /// Rebind a persistent schedule's `persistent_thread_id`.
    update_schedule_persistent_thread: fn(String, Option(String), Int) ->
      Result(Nil, StoreError),
    /// Update a schedule's `next_run_at` / `enabled` / `disabled_reason` (e.g.,
    /// boot reconciliation cron skip).
    update_schedule_after_tick: fn(ScheduleTickUpdate) ->
      Result(Nil, StoreError),
    /// Boot reconciliation step 1: atomically mark all stale `'running'` rows
    /// failed, increment affected schedules' `consecutive_failures`, and
    /// auto-pause any enabled schedule reaching `failure_limit`.
    reconcile_stale_schedule_runs: fn(Int, Int) -> Result(Int, StoreError),
    /// Non-archived threads created by `schedule_id` past the newest `keep`
    /// runs (bounded batch of 100, for `per_run` auto-archive retention).
    list_schedule_threads_for_archive: fn(String, Int) ->
      Result(List(String), StoreError),
    /// Valid IANA timezone names from Postgres `pg_timezone_names`.
    list_timezone_names: fn() -> Result(List(String), StoreError),
    /// Decompose a UTC epoch second into local date/time parts in `tz`.
    tz_local_parts: fn(Int, String) ->
      Result(schedule.LocalDateTime, StoreError),
    /// Resolve a local `(y, m, d, h, min)` in `tz` into UTC epoch second(s).
    tz_resolve_local: fn(Int, Int, Int, Int, Int, String) ->
      Result(schedule.LocalResolution, StoreError),
  )
}

// ---------------------------------------------------------------------------
// Pure mappers: transcript ⇄ rows (the ONLY translation code there is)
// ---------------------------------------------------------------------------

/// The write-behind delta for `tr` past the first `already_persisted`
/// chronological messages (`already_persisted` counts the system prompt,
/// which is never a row): returns `#(base_seq, rows)`, where `base_seq` is
/// the 0-based `thread_message.seq` of the first new row.
///
/// Computing `base_seq` from the transcript's own prefix row count (rather
/// than `already_persisted - 1`) is load-bearing whenever an earlier turn
/// carried a multi-call assistant message (1 message → N rows): using
/// `already_persisted - 1` under-counts `seq` and causes `ON CONFLICT
/// (thread_id, seq) DO NOTHING` to silently drop subsequent turn rows.
pub fn transcript_delta(
  tr: Transcript,
  already_persisted: Int,
) -> #(Int, List(MessageRow)) {
  let base = int_max(already_persisted, 0)
  let #(all_rows, prefix_rows, _) =
    tr
    |> transcript.messages
    |> messages_to_rows_with(
      base,
      fn(index) { transcript.reasoning_at(tr, index) },
      fn(index) { transcript.tool_result_at(tr, index) },
      fn(index) { transcript.stamped_at(tr, index) },
      fn(index) { transcript.origin_at(tr, index) },
    )
  #(prefix_rows, list.drop(all_rows, prefix_rows))
}

/// The rows for the messages of `tr` past the first `already_persisted`
/// chronological messages (`already_persisted` counts the system prompt,
/// which is never a row). This is the write-behind delta.
pub fn transcript_rows(
  tr: Transcript,
  already_persisted: Int,
) -> List(MessageRow) {
  transcript_delta(tr, already_persisted).1
}

/// Translate chronological transcript messages into rows. Messages this
/// module's constructors never produce (developer messages, non-text user
/// content) are skipped — see the module docs for the row model. This is
/// the metadata-free shape; the write-behind lane uses
/// `messages_to_rows_with` against the transcript's sidecars.
pub fn messages_to_rows(messages: List(ChatMessage)) -> List(MessageRow) {
  let #(rows, _, _) =
    messages_to_rows_with(
      messages,
      0,
      fn(_) { None },
      fn(_) { None },
      fn(_) { None },
      fn(_) { None },
    )
  rows
}

/// The reasoning-aware row mapping: walks all chronological `messages` from
/// index 0 so `names` (tool_call_id → tool_name) stays complete across split
/// boundaries, and records how many rows were emitted by the first `split_at`
/// messages (`prefix_rows`).
fn messages_to_rows_with(
  messages: List(ChatMessage),
  split_at: Int,
  reasoning_at: fn(Int) -> Option(String),
  tool_ok_at: fn(Int) -> Option(Bool),
  stamped_at: fn(Int) -> Option(Int),
  origin_at: fn(Int) -> Option(transcript.Origin),
) -> #(List(MessageRow), Int, dict.Dict(String, String)) {
  let #(rows, prefix_rows, names) =
    list.index_fold(messages, #([], 0, dict.new()), fn(acc, message, index) {
      let #(rows, prefix_rows, names) = acc
      let reasoning = reasoning_at(index)
      let at = stamped_at(index)
      let #(next_rows, added, next_names) = case message {
        chat.UserMessage(content: chat.UserTextContent(text), ..) -> {
          // The origin sidecar flattens into the row's author/hop_depth
          // pair; no entry = a human row (None / 0).
          let #(author, hop_depth) = case origin_at(index) {
            Some(transcript.Origin(author, depth)) -> #(Some(author), depth)
            None -> #(None, 0)
          }
          #([UserRow(text, author, hop_depth, at), ..rows], 1, names)
        }
        chat.AssistantMessage(content: text, tool_calls: calls, ..) ->
          case calls {
            Some(calls) -> {
              let text = case text {
                Some(chat.AssistantTextContent(content)) -> content
                _ -> ""
              }
              // The outer accumulator is newest-first; within this
              // message the calls are already chronological because
              // index_fold prepends, so `new_rows` is newest-first too
              // (last call first) — exactly how it must splice in.
              let #(new_rows, names) =
                list.index_fold(calls, #([], names), fn(acc, call, call_idx) {
                  let #(call_rows, names) = acc
                  let chat.FunctionToolCall(id: id, function: f) = call
                  #(
                    [
                      ToolCallRow(
                        content: case call_idx {
                          0 -> text
                          _ -> ""
                        },
                        call_id: id,
                        name: f.name,
                        arguments: f.arguments,
                        reasoning: case call_idx {
                          0 -> reasoning
                          _ -> None
                        },
                        at: case call_idx {
                          0 -> at
                          _ -> None
                        },
                      ),
                      ..call_rows
                    ],
                    dict.insert(names, id, f.name),
                  )
                })
              #(list.append(new_rows, rows), list.length(calls), names)
            }
            None ->
              case text {
                Some(chat.AssistantTextContent(content)) -> #(
                  [AssistantRow(content, reasoning, at), ..rows],
                  1,
                  names,
                )
                _ -> #(rows, 0, names)
              }
          }
        chat.ToolMessage(
          content: chat.ToolTextContent(content),
          tool_call_id: id,
        ) -> #(
          [
            ToolResultRow(
              call_id: id,
              name: result.unwrap(dict.get(names, id), "tool"),
              ok: option.unwrap(tool_ok_at(index), True),
              content: content,
              at: at,
            ),
            ..rows
          ],
          1,
          names,
        )
        // System prompts are not rows (thread.system_prompt); the other
        // shapes have no constructor in nexus — skipping is losing nothing
        // that can exist.
        _ -> #(rows, 0, names)
      }
      let next_prefix = case index < split_at {
        True -> prefix_rows + added
        False -> prefix_rows
      }
      #(next_rows, next_prefix, next_names)
    })
  #(list.reverse(rows), prefix_rows, names)
}

/// Rebuild a transcript from stored rows through the one construction
/// path: `transcript.new` (refreezing model + system prompt) then the
/// existing `append_*` functions, in seq order. This is what lazy start,
/// restart recovery, and the byte-identical golden tests all use.
pub fn transcript_from_rows(
  model: String,
  system_prompt: String,
  rows: List(MessageRow),
) -> Transcript {
  append_rows(transcript.new(model, system_prompt), rows)
}

fn append_rows(tr: Transcript, rows: List(MessageRow)) -> Transcript {
  case rows {
    [] -> tr
    // Stamps and origins restore through the same construction path as
    // the sidecars they mirror: append, then mark/stamp the newest
    // message. `mark_origin` is the no-op for human rows (author None);
    // `stamp_opt` is the no-op for unstamped rows.
    [UserRow(content, author, hop_depth, at), ..rest] ->
      append_rows(
        tr
          |> transcript.append_user(content)
          |> transcript.mark_origin(author, hop_depth)
          |> transcript.stamp_opt(at),
        rest,
      )
    [AssistantRow(content, reasoning, at), ..rest] ->
      append_rows(
        tr
          |> transcript.append_assistant_with_reasoning(content, reasoning)
          |> transcript.stamp_opt(at),
        rest,
      )
    [
      ToolResultRow(call_id: id, name: _, ok: ok, content: content, at: at),
      ..rest
    ] ->
      append_rows(
        transcript.append_tool_result(
          tr,
          tool_call_id: id,
          content: content,
          ok: ok,
        )
          |> transcript.stamp_opt(at),
        rest,
      )
    [ToolCallRow(..), ..] -> {
      // A maximal run of consecutive tool-call rows is one assistant
      // message: the first row's content is the message text, the run's
      // calls are the message's tool calls, and the first row's
      // reasoning (and stamp — see MessageRow) is the message's.
      let #(group, rest) = split_call_run(rows, [])
      let assert [
        ToolCallRow(content: text, reasoning: reasoning, at: at, ..),
        ..
      ] = group
      let calls =
        list.filter_map(group, fn(row) {
          case row {
            ToolCallRow(_, id, name, arguments, _, _) ->
              Ok(#(id, name, arguments))
            _ -> Error(Nil)
          }
        })
      append_rows(
        transcript.append_assistant_tool_calls(
          tr,
          text: case text {
            "" -> None
            text -> Some(text)
          },
          calls: calls,
          reasoning: reasoning,
        )
          |> transcript.stamp_opt(at),
        rest,
      )
    }
  }
}

fn split_call_run(
  rows: List(MessageRow),
  acc: List(MessageRow),
) -> #(List(MessageRow), List(MessageRow)) {
  case rows {
    [ToolCallRow(..) as row, ..rest] -> split_call_run(rest, [row, ..acc])
    _ -> #(list.reverse(acc), rows)
  }
}

/// True when the store's `message_count` bookkeeping (which counts the
/// system prompt) has nothing new for `transcript_rows`.
pub fn has_delta(transcript: Transcript, already_persisted: Int) -> Bool {
  transcript.length(transcript) > already_persisted
}

// ---------------------------------------------------------------------------
// The toolset manifest's transport codec (plugin-api plan Phase 2)
// ---------------------------------------------------------------------------

/// Encode a toolset manifest as the JSON array `insert_thread` expects
/// ($12): [{seq, name, description, schema_json|null}] in envelope
/// order. A TRANSPORT encoding only — the stored columns stay TEXT
/// (jsonb normalizes; the manifest must round-trip byte-identically,
/// and a JSON string value does exactly that).
pub fn encode_toolset(entries: List(ToolsetEntry)) -> json.Json {
  entries
  |> list.index_map(fn(entry, i) {
    json.object([
      #("seq", json.int(i)),
      #("name", json.string(entry.name)),
      #("description", json.string(entry.description)),
      #("schema_json", json.nullable(entry.schema_json, json.string)),
    ])
  })
  |> json.preprocessed_array
}

/// Decode a stored manifest's aggregate json text (get_thread /
/// list_summaries) into entries. `seq` is carried by the list order;
/// a malformed manifest is an error the caller refuses loudly (a
/// corrupt row must never silently narrow a thread's toolset).
pub fn decode_toolset(text: String) -> Result(List(ToolsetEntry), String) {
  let decoder =
    decode.list({
      use name <- decode.field("name", decode.string)
      use description <- decode.optional_field("description", "", decode.string)
      use schema_json <- decode.optional_field(
        "schema_json",
        None,
        decode.optional(decode.string),
      )
      decode.success(ToolsetEntry(
        name: name,
        description: description,
        schema_json: schema_json,
      ))
    })
  case json.parse(text, decoder) {
    Ok(entries) -> Ok(entries)
    Error(_) -> Error("stored toolset manifest is not valid JSON")
  }
}

// ---------------------------------------------------------------------------
// Skill transport codecs (`docs/plans/skills.md`, Phase 1)
// ---------------------------------------------------------------------------

/// Encode frozen `ThreadSkill` bindings as the JSON array `insert_thread`
/// expects ($26): `[{"name":"...","source":"db"|"builtin"|"disk","skill_id":"sk1"|null}]`.
pub fn encode_thread_skills(skills: List(skill.ThreadSkill)) -> json.Json {
  skills
  |> list.map(fn(s) {
    let #(source, skill_id) = skill.binding_to_columns(s.binding)
    json.object([
      #("name", json.string(s.name)),
      #("source", json.string(source)),
      #("skill_id", json.nullable(skill_id, json.string)),
    ])
  })
  |> json.preprocessed_array
}

/// Decode a stored `thread_skill` aggregate json text (`get_thread` /
/// `list_summaries`) into `ThreadSkill` entries.
pub fn decode_thread_skills(
  text: String,
) -> Result(List(skill.ThreadSkill), String) {
  let decoder =
    decode.list({
      use name <- decode.field("name", decode.string)
      use source <- decode.field("source", decode.string)
      use skill_id <- decode.optional_field(
        "skill_id",
        None,
        decode.optional(decode.string),
      )
      decode.success(#(name, source, skill_id))
    })
  case json.parse(text, decoder) {
    Error(_) -> Error("stored thread_skill list is not valid JSON")
    Ok(rows) ->
      list.try_map(rows, fn(row) {
        let #(name, source, skill_id) = row
        skill.thread_skill_from_columns(name, source, skill_id)
      })
  }
}

/// Partition canonical bot `skill_ids` into `(db_skill_ids, static_skills_json)`
/// for `insert_bot` / `update_bot`.
pub fn partition_bot_skills(
  skill_ids: List(String),
) -> #(List(String), json.Json) {
  let #(db_ids, static_entries) =
    list.fold(skill_ids, #([], []), fn(acc, raw) {
      let #(dbs, statics) = acc
      case skill.parse_ref(raw) {
        Ok(skill.DbRef(id)) -> #([id, ..dbs], statics)
        Ok(skill.StaticRef(source, name)) -> #(dbs, [#(source, name), ..statics])
        Error(_) -> acc
      }
    })
  let static_json =
    static_entries
    |> list.reverse
    |> list.map(fn(entry) {
      let #(source, name) = entry
      json.object([
        #("source", json.string(skill.source_kind_to_string(source))),
        #("name", json.string(name)),
      ])
    })
    |> json.preprocessed_array
  #(list.reverse(db_ids), static_json)
}

/// Decode `bot_static_skill` JSON aggregate and combine with `bot_skill` DB IDs
/// into a canonical sorted `bot.skill_ids` list.
pub fn merge_bot_skills(
  db_skill_ids: List(String),
  static_skills_json: String,
) -> List(String) {
  let decoder =
    decode.list({
      use source <- decode.field("source", decode.string)
      use name <- decode.field("name", decode.string)
      decode.success(#(source, name))
    })
  let static_refs = case json.parse(static_skills_json, decoder) {
    Error(_) -> []
    Ok(rows) ->
      list.filter_map(rows, fn(row) {
        let #(src_str, name) = row
        case skill.source_kind_from_string(src_str) {
          Ok(src) -> Ok(skill.format_ref(skill.StaticRef(src, name)))
          Error(_) -> Error(Nil)
        }
      })
  }
  list.append(db_skill_ids, static_refs)
  |> list.unique
  |> list.sort(string.compare)
}

fn int_max(a: Int, b: Int) -> Int {
  case a > b {
    True -> a
    False -> b
  }
}
