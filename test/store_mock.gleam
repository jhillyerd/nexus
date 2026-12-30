//// A fully functional **in-memory** implementation of the `nexus/store`
//// seam for offline tests: no database, no network, but the real
//// semantics — idempotent write-behind commits (an unchanged or older
//// transcript is a no-op), guarded auto-title / auto metadata upgrade,
//// archive-clears-pin, cascade delete, recency bumps. The persistence
//// tests use it as the "external Postgres" that survives a registry
//// teardown, which makes the whole hydrate/restart cycle testable
//// inside plain `gleam test`.

import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/otp/actor
import gleam/result
import gleam/string
import nexus/auth
import nexus/bot
import nexus/node
import nexus/project
import nexus/schedule
import nexus/skill
import nexus/store.{
  type Store, type StoredBot, type StoredProvider, type StoredSummary,
}
import nexus/support/timing
import nexus/thread
import nexus/thread/transcript.{type Transcript}

/// Recorded seam calls, oldest first — for write-behind ordering and
/// metadata write-through assertions.
pub type Event {
  EvInsertThread(id: String)
  EvCommit(id: String, messages: Int)
  EvRecordCompaction(id: String, cutoff_index: Int)
  EvSetLastContextTokens(id: String, tokens: Int)
  EvSetTitle(id: String, title: String)
  EvAutoTitle(id: String, title: String)
  EvAutoMetaUpgrade(id: String, title: String, tags: List(String))
  EvSetTags(id: String, tags: List(String))
  EvSetPinned(id: String, pinned: Bool)
  EvArchive(id: String)
  EvUnarchive(id: String)
  EvDeleteThread(id: String)
  /// One boot sweep: the ids it deleted (sorted).
  EvPruneNeverUsed(ids: List(String))
  EvInsertProvider(id: String)
  EvUpdateProvider(id: String)
  EvDeleteProvider(id: String)
  EvInsertBot(id: String)
  EvUpdateBot(id: String)
  EvDeleteBot(id: String)
  EvInsertNode(id: String)
  EvTouchNode(id: String)
  EvDeleteNode(id: String)
  EvInsertNodeGrant(id: String)
  EvTouchNodeGrant(id: String)
  EvDeleteNodeGrant(id: String)
  EvDeleteIdleNodes(days: Int)
  EvUpsertPlugin(name: String)
  EvUpsertMcpServer(name: String)
  EvDeleteMcpServer(name: String)
  EvUpsertMcpServerOAuth(name: String)
  EvDeleteMcpServerOAuth(name: String)
  EvInsertAccount(id: String)
  EvUpdateAccountRole(id: String, role: auth.Role)
  EvDisableAccount(id: String)
  EvEnableAccount(id: String)
  EvUpdateAccountPassword(id: String)
  EvDeleteAccount(id: String)
  EvInsertAccountSession(id: String)
  EvDeleteAccountSession(id: String)
}

pub type MockMsg {
  // ---- seam operations (synchronous, Result replies) ----
  ListSummaries(
    reply: Subject(Result(#(List(StoredSummary), List(String)), String)),
  )
  GetThread(id: String, reply: Subject(Result(store.StoredThread, String)))
  LoadMessages(
    id: String,
    reply: Subject(Result(List(store.MessageRow), String)),
  )
  LoadCompactions(
    id: String,
    reply: Subject(Result(List(transcript.Compaction), String)),
  )
  InsertThread(
    summary: StoredSummary,
    system_prompt: String,
    reply: Subject(Result(Nil, String)),
  )
  /// The channel re-derivation lookup (bot-channels plan, #123) — the
  /// mock mirrors find_channel.sql: scan the rows for the one whose
  /// (parent, bot) matches. Failure injection rides seam overrides, not
  /// this handler.
  FindChannel(
    parent_thread_id: String,
    bot_id: String,
    reply: Subject(Result(option.Option(String), String)),
  )
  /// The write-behind lane: fire-and-forget, ordered by arrival. Also the
  /// replay path — applying the same (or an older) transcript again is a
  /// no-op apart from the recency bump.
  Commit(id: String, transcript: Transcript)
  /// Write-behind atomic compaction persistence: mirrors `persist`'s single
  /// transaction (flush delta + insert compaction + update last_context_tokens).
  RecordCompaction(
    id: String,
    transcript: Transcript,
    checkpoint: transcript.Compaction,
  )
  /// Write-behind context usage update: fire-and-forget.
  SetLastContextTokens(id: String, tokens: Int)
  SetTitle(id: String, title: String, reply: Subject(Result(Nil, String)))
  AutoTitle(id: String, title: String, reply: Subject(Result(Bool, String)))
  AutoMetaUpgrade(
    id: String,
    title: String,
    tags: List(String),
    reply: Subject(Result(Bool, String)),
  )
  SetTags(id: String, tags: List(String), reply: Subject(Result(Nil, String)))
  SetPinned(id: String, pinned: Bool, reply: Subject(Result(Nil, String)))
  Archive(id: String, reply: Subject(Result(Nil, String)))
  Unarchive(id: String, reply: Subject(Result(Nil, String)))
  DeleteThread(
    id: String,
    reply: Subject(Result(List(store.TombstonedWorkspace), String)),
  )
  /// Mirrors `prune_never_used.sql` (see the seam's docs in
  /// `nexus/store`): bulk boot sweep, replying with the deleted ids.
  PruneNeverUsed(reply: Subject(Result(List(String), String)))
  // ---- workspace rows (docs/plans/completed/workspace-sandbox.md, Phase 1) ----
  ListDeletedWorkspaces(
    reply: Subject(Result(List(store.TombstonedWorkspace), String)),
  )
  DeleteWorkspace(id: String, reply: Subject(Result(Nil, String)))
  InsertWorkspace(
    workspace: store.StoredWorkspace,
    reply: Subject(Result(Nil, String)),
  )
  EnsureBotWorkspace(
    bot_id: String,
    root: String,
    rel_path: String,
    created_at: Int,
    reply: Subject(Result(store.BotWorkspaceRef, String)),
  )
  EnsureProjectWorkspace(
    project_slug: String,
    root: String,
    rel_path: String,
    created_at: Int,
    reply: Subject(Result(store.ProjectWorkspaceRef, String)),
  )
  EnsureSkillWorkspace(
    thread_id: String,
    root: String,
    rel_path: String,
    created_at: Int,
    reply: Subject(Result(store.SkillWorkspaceRef, String)),
  )
  ListProjects(reply: Subject(Result(List(store.StoredProject), String)))
  GetProject(
    slug: String,
    reply: Subject(Result(option.Option(store.StoredProject), String)),
  )
  InsertProject(
    project: store.StoredProject,
    reply: Subject(Result(Bool, String)),
  )
  UpdateProject(
    slug: String,
    name: String,
    brief: String,
    updated_at: Int,
    reply: Subject(Result(Bool, String)),
  )
  ArchiveProject(slug: String, now: Int, reply: Subject(Result(Bool, String)))
  UnarchiveProject(slug: String, now: Int, reply: Subject(Result(Bool, String)))
  DeleteProject(
    slug: String,
    now: Int,
    reply: Subject(Result(store.DeleteProjectResult, String)),
  )
  // ---- provider rows (docs/plans/multi-provider.md §5.3) ----
  ListProviders(reply: Subject(Result(List(StoredProvider), String)))
  GetProvider(id: String, reply: Subject(Result(store.StoredProvider, String)))
  InsertProvider(provider: StoredProvider, reply: Subject(Result(Nil, String)))
  UpdateProvider(
    provider: StoredProvider,
    replace_key: Bool,
    reply: Subject(Result(Nil, String)),
  )
  CountThreadsForProvider(id: String, reply: Subject(Result(Int, String)))
  DeleteProvider(id: String, reply: Subject(Result(Nil, String)))
  // ---- bot rows (docs/plans/completed/bots.md, Phase 1) ----
  ListBots(reply: Subject(Result(List(StoredBot), String)))
  GetBot(id: String, reply: Subject(Result(StoredBot, String)))
  InsertBot(bot: StoredBot, reply: Subject(Result(Nil, String)))
  UpdateBot(bot: StoredBot, reply: Subject(Result(Nil, String)))
  DeleteBot(
    id: String,
    reply: Subject(Result(List(store.TombstonedWorkspace), String)),
  )
  CountBotsForProvider(id: String, reply: Subject(Result(Int, String)))
  // ---- node rows (docs/plans/completed/environments.md, Phase 2b) ----
  ListNodes(reply: Subject(Result(List(store.StoredNode), String)))
  GetThreadNode(
    thread_id: String,
    name: String,
    reply: Subject(Result(store.StoredNode, String)),
  )
  InsertNode(node: store.StoredNode, reply: Subject(Result(Nil, String)))
  TouchNode(id: String, reply: Subject(Result(Nil, String)))
  DeleteNode(id: String, reply: Subject(Result(Nil, String)))
  // ---- node pairing grants (docs/plans/tui-pairing.md, Phase A) ----
  ListNodeGrants(reply: Subject(Result(List(store.StoredGrant), String)))
  InsertNodeGrant(grant: store.StoredGrant, reply: Subject(Result(Nil, String)))
  TouchNodeGrant(id: String, reply: Subject(Result(Nil, String)))
  DeleteNodeGrant(id: String, reply: Subject(Result(Nil, String)))
  DeleteExpiredNodeGrants(reply: Subject(Result(Nil, String)))
  DeleteIdleNodes(days: Int, reply: Subject(Result(List(String), String)))
  // ---- plugin rows (docs/plans/completed/plugin-config.md, Phase 1) ----
  ListPlugins(reply: Subject(Result(List(store.StoredPlugin), String)))
  UpsertPlugin(plugin: store.StoredPlugin, reply: Subject(Result(Nil, String)))
  // ---- mcp_server rows (docs/plans/completed/plugin-config.md, Phase 4) ----
  ListMcpServers(reply: Subject(Result(List(store.StoredMcpServer), String)))
  UpsertMcpServer(
    server: store.StoredMcpServer,
    reply: Subject(Result(Nil, String)),
  )
  DeleteMcpServer(name: String, reply: Subject(Result(Nil, String)))
  // ---- mcp_server_oauth rows (docs/plans/mcp-oauth.md, Phase 1) ----
  GetMcpServerOAuth(
    name: String,
    reply: Subject(Result(option.Option(store.StoredMcpServerOAuth), String)),
  )
  UpsertMcpServerOAuth(
    oauth: store.StoredMcpServerOAuth,
    reply: Subject(Result(Nil, String)),
  )
  DeleteMcpServerOAuth(name: String, reply: Subject(Result(Nil, String)))
  // ---- account & session rows (docs/plans/completed/auth.md, Phase 1) ----
  CountAccounts(reply: Subject(Result(Int, String)))
  ListAccounts(reply: Subject(Result(List(store.StoredAccount), String)))
  GetAccount(
    id: String,
    reply: Subject(Result(option.Option(store.StoredAccount), String)),
  )
  GetAccountByUsername(
    username: String,
    reply: Subject(Result(option.Option(store.StoredAccount), String)),
  )
  InsertInitialAdmin(
    account: store.StoredAccount,
    reply: Subject(Result(Bool, String)),
  )
  InsertAccount(
    account: store.StoredAccount,
    reply: Subject(Result(Nil, String)),
  )
  UpdateAccountRole(
    id: String,
    role: auth.Role,
    updated_at: Int,
    reply: Subject(Result(Bool, String)),
  )
  DisableAccount(
    id: String,
    disabled_at: Int,
    reply: Subject(Result(Bool, String)),
  )
  EnableAccount(
    id: String,
    updated_at: Int,
    reply: Subject(Result(Bool, String)),
  )
  UpdateAccountPassword(
    id: String,
    password_hash: String,
    updated_at: Int,
    reply: Subject(Result(Bool, String)),
  )
  DeleteAccount(id: String, reply: Subject(Result(Bool, String)))
  InsertAccountSession(
    session: store.StoredAccountSession,
    reply: Subject(Result(Nil, String)),
  )
  GetAccountSessionByTokenHash(
    token_hash: String,
    reply: Subject(Result(option.Option(store.StoredResolvedSession), String)),
  )
  TouchAccountSession(
    id: String,
    last_seen_at: Int,
    reply: Subject(Result(Nil, String)),
  )
  DeleteAccountSession(id: String, reply: Subject(Result(Nil, String)))
  DeleteAccountSessionByTokenHash(
    token_hash: String,
    reply: Subject(Result(Nil, String)),
  )
  DeleteAccountSessionsForAccount(
    account_id: String,
    reply: Subject(Result(Nil, String)),
  )
  DeleteOtherAccountSessions(
    account_id: String,
    keep_session_id: String,
    reply: Subject(Result(Nil, String)),
  )
  DeleteExpiredAccountSessions(now_s: Int, reply: Subject(Result(Nil, String)))
  // ---- api_key rows (docs/plans/completed/auth.md, Phase 2) ----
  ListApiKeysForAccount(
    account_id: String,
    reply: Subject(Result(List(store.StoredApiKey), String)),
  )
  ListAllApiKeys(reply: Subject(Result(List(store.StoredApiKey), String)))
  InsertApiKey(key: store.StoredApiKey, reply: Subject(Result(Nil, String)))
  GetApiKeyByTokenHash(
    token_hash: String,
    reply: Subject(Result(option.Option(store.StoredResolvedApiKey), String)),
  )
  TouchApiKey(
    id: String,
    last_used_at: Int,
    reply: Subject(Result(Nil, String)),
  )
  DeleteApiKey(id: String, reply: Subject(Result(Bool, String)))
  DeleteApiKeyForAccount(
    id: String,
    account_id: String,
    reply: Subject(Result(Bool, String)),
  )
  // ---- skill rows (`docs/plans/skills.md`, Phase 1) ----
  ListSkills(reply: Subject(Result(List(store.StoredSkill), String)))
  GetSkill(id: String, reply: Subject(Result(store.StoredSkill, String)))
  InsertSkill(skill: store.StoredSkill, reply: Subject(Result(Nil, String)))
  InsertSkillWithFiles(
    skill: store.StoredSkill,
    files: List(store.StoredSkillFile),
    reply: Subject(Result(Nil, String)),
  )
  UpdateSkill(skill: store.StoredSkill, reply: Subject(Result(Bool, String)))
  DeleteSkill(id: String, reply: Subject(Result(Bool, String)))
  ListStaticSkillBotCounts(
    reply: Subject(Result(List(store.StaticSkillBotCount), String)),
  )
  ListThreadSkills(
    thread_id: String,
    reply: Subject(Result(List(skill.ThreadSkill), String)),
  )
  // ---- skill_file rows (`docs/plans/skills.md`, Phase 2) ----
  ListSkillFiles(
    skill_id: String,
    reply: Subject(Result(List(store.StoredSkillFile), String)),
  )
  ListSkillFilePaths(
    skill_id: String,
    reply: Subject(Result(List(String), String)),
  )
  GetSkillFile(
    skill_id: String,
    path: String,
    reply: Subject(Result(store.StoredSkillFile, String)),
  )
  UpsertSkillFile(
    file: store.StoredSkillFile,
    reply: Subject(Result(Nil, String)),
  )
  DeleteSkillFile(
    skill_id: String,
    path: String,
    reply: Subject(Result(Bool, String)),
  )
  // ---- schedule & schedule_run rows (`docs/plans/scheduled-tasks.md`) ----
  ListSchedules(reply: Subject(Result(List(store.StoredSchedule), String)))
  GetSchedule(
    id: String,
    reply: Subject(Result(option.Option(store.StoredSchedule), String)),
  )
  InsertSchedule(
    schedule: store.StoredSchedule,
    reply: Subject(Result(Bool, String)),
  )
  UpdateSchedule(
    schedule: store.StoredSchedule,
    reply: Subject(Result(Bool, String)),
  )
  DeleteSchedule(id: String, reply: Subject(Result(Bool, String)))
  ListScheduleNamesForBot(
    bot_id: String,
    reply: Subject(Result(List(String), String)),
  )
  ListScheduleNamesForProject(
    project_slug: String,
    reply: Subject(Result(List(String), String)),
  )
  ListScheduleRuns(
    schedule_id: String,
    limit: Int,
    reply: Subject(Result(List(store.StoredScheduleRun), String)),
  )
  ClaimScheduleRun(
    tick_update: option.Option(store.ScheduleTickUpdate),
    run: store.StoredScheduleRun,
    reply: Subject(Result(Nil, String)),
  )
  UpdateScheduleRunThread(
    run_id: String,
    thread_id: String,
    reply: Subject(Result(Nil, String)),
  )
  FinishScheduleRun(
    run_id: String,
    status: schedule.RunStatus,
    finished_at: Int,
    error: option.Option(String),
    schedule_update: option.Option(store.ScheduleRunOutcomeUpdate),
    reply: Subject(Result(Nil, String)),
  )
  UpdateSchedulePersistentThread(
    schedule_id: String,
    thread_id: option.Option(String),
    updated_at: Int,
    reply: Subject(Result(Nil, String)),
  )
  UpdateScheduleAfterTick(
    tick_update: store.ScheduleTickUpdate,
    reply: Subject(Result(Nil, String)),
  )
  ReconcileStaleScheduleRuns(
    now: Int,
    failure_limit: Int,
    reply: Subject(Result(Int, String)),
  )
  ListScheduleThreadsForArchive(
    schedule_id: String,
    keep: Int,
    reply: Subject(Result(List(String), String)),
  )
  ListTimezoneNames(reply: Subject(Result(List(String), String)))
  TzLocalParts(
    epoch_s: Int,
    tz: String,
    reply: Subject(Result(schedule.LocalDateTime, String)),
  )
  TzResolveLocal(
    year: Int,
    month: Int,
    day: Int,
    hour: Int,
    minute: Int,
    tz: String,
    reply: Subject(Result(schedule.LocalResolution, String)),
  )
  // ---- test-only introspection ----
  Events(reply: Subject(List(Event)))
  Rows(reply: Subject(List(#(String, List(store.MessageRow)))))
  /// Every stored provider, id-sorted — for direct row assertions.
  Providers(reply: Subject(List(StoredProvider)))
  /// Every stored bot, id-sorted — for direct row assertions.
  Bots(reply: Subject(List(StoredBot)))
  /// Every stored node, id-sorted — for direct row assertions.
  Nodes(reply: Subject(List(store.StoredNode)))
  /// Every stored grant, id-sorted — for direct row assertions.
  Grants(reply: Subject(List(store.StoredGrant)))
  /// Every stored workspace (live + tombstoned), id-sorted — for direct
  /// row assertions.
  Workspaces(reply: Subject(List(store.StoredWorkspace)))
  /// Every stored plugin, name-sorted — for direct row assertions.
  Plugins(reply: Subject(List(store.StoredPlugin)))
  /// Every stored MCP server, name-sorted — for direct row assertions.
  McpServers(reply: Subject(List(store.StoredMcpServer)))
  /// Every stored account, created_at/id-sorted — for direct row assertions.
  Accounts(reply: Subject(List(store.StoredAccount)))
  /// Every stored session, id-sorted — for direct row assertions.
  AccountSessions(reply: Subject(List(store.StoredAccountSession)))
  /// Test-only: overwrite a stored row's `last_active_at` (epoch
  /// seconds). `Commit` stamps recency with the wall clock, so a test
  /// that lays down message rows through the seam cannot also present
  /// the thread as previously active — this restores the age afterwards.
  SetLastActive(id: String, at: Int, reply: Subject(Nil))
}

type Stored {
  Stored(
    summary: StoredSummary,
    system_prompt: String,
    /// Rows in seq order (seq = index).
    rows: List(store.MessageRow),
    /// Compaction checkpoints in chronological insertion order (oldest first).
    compactions: List(transcript.Compaction),
    /// Persisted chronological transcript length INCLUDING the system
    /// prompt — the write-behind watermark. Message count, not row count:
    /// an assistant message with N tool calls is one message but N rows
    /// (mirrors threads.message_count in the real schema).
    messages: Int,
  )
}

type State {
  State(
    threads: Dict(String, Stored),
    providers: Dict(String, store.StoredProvider),
    bots: Dict(String, StoredBot),
    projects: Dict(String, store.StoredProject),
    deleted_project_slugs: List(String),
    nodes: Dict(String, store.StoredNode),
    grants: Dict(String, store.StoredGrant),
    workspaces: Dict(String, store.StoredWorkspace),
    plugins: Dict(String, store.StoredPlugin),
    mcp_servers: Dict(String, store.StoredMcpServer),
    mcp_server_oauth: Dict(String, store.StoredMcpServerOAuth),
    accounts: Dict(String, store.StoredAccount),
    sessions: Dict(String, store.StoredAccountSession),
    api_keys: Dict(String, store.StoredApiKey),
    skills: Dict(String, store.StoredSkill),
    skill_files: Dict(#(String, String), store.StoredSkillFile),
    schedules: Dict(String, store.StoredSchedule),
    schedule_runs: Dict(String, store.StoredScheduleRun),
    events: List(Event),
  )
}

/// The provider id that test fixtures pin their threads to — the
/// P1 stand-in for a real provider source (`thread.provider_id` is NOT
/// NULL, so every stored thread needs one).
pub const fixture_provider_id = "p-test"

/// A keyless fixture provider row (ciphertext in, ciphertext out: the
/// mock never sees plaintext either).
pub fn fixture_provider() -> StoredProvider {
  let now = timing.wall_now_s()
  store.StoredProvider(
    id: fixture_provider_id,
    name: "fixture",
    base_url: "http://fixture.test/v1",
    api_key_encrypted: None,
    key_version: 1,
    dialect: "openai",
    enabled: True,
    created_at: now,
    updated_at: now,
  )
}

/// Idempotently create the fixture provider through the seam — call
/// before seeding threads or booting a registry over the mock, since
/// `insert_thread` enforces the provider FK like the real store.
pub fn ensure_fixture_provider(seam: Store) -> Nil {
  case seam.get_provider(fixture_provider_id) {
    Ok(_) -> Nil
    Error(_) -> {
      let assert Ok(Nil) = seam.insert_provider(fixture_provider())
      Nil
    }
  }
}

/// The bot id the registry-level create requests name: `bot_id` is
/// REQUIRED now (every thread is bot-sourced), and the mock's insert
/// enforces the bot FK exactly like production Postgres — so tests that
/// mint threads through the registry seed this row first via
/// `ensure_fixture_bot`. Tests that assert EXACT bot lists never call
/// it, and stay in full control of their rows.
pub const fixture_bot_id = "b-fixture"

/// The fixture bot row: a live-template bot over the fixture provider
/// (default toolset sentinel, open inbound gate).
pub fn fixture_bot() -> StoredBot {
  bot.Bot(
    id: fixture_bot_id,
    name: "Fixture",
    description: "",
    provider_id: fixture_provider_id,
    model: "alias-1",
    system_prompt: None,
    tools: None,
    mcp_servers: [],
    allow_inbound: True,
    context_window: None,
    workspace_mode: bot.WorkspaceThread,
    workspace_net: bot.NetNone,
    workspace_domains: [],
    skill_mode: bot.SkillsSelected,
    skill_ids: [],
    created_at: 0,
    updated_at: 0,
  )
}

/// Idempotently create the fixture bot through the seam (and its
/// provider underneath it) — call beside `ensure_fixture_provider` in
/// harnesses whose registry creates carry `fixture_bot_id`.
pub fn ensure_fixture_bot(seam: Store) -> Nil {
  ensure_fixture_provider(seam)
  case seam.get_bot(fixture_bot_id) {
    Ok(_) -> Nil
    Error(_) -> {
      let assert Ok(Nil) = seam.insert_bot(fixture_bot())
      Nil
    }
  }
}

/// Start the mock store actor; returns its subject.
pub fn start() -> Subject(MockMsg) {
  let assert Ok(started) =
    actor.new_with_initialiser(1000, fn(self) {
      actor.initialised(
        State(
          threads: dict.new(),
          providers: dict.new(),
          bots: dict.new(),
          projects: dict.new(),
          deleted_project_slugs: [],
          nodes: dict.new(),
          grants: dict.new(),
          workspaces: dict.new(),
          plugins: dict.new(),
          mcp_servers: dict.new(),
          mcp_server_oauth: dict.new(),
          accounts: dict.new(),
          sessions: dict.new(),
          api_keys: dict.new(),
          skills: dict.new(),
          skill_files: dict.new(),
          schedules: dict.new(),
          schedule_runs: dict.new(),
          events: [],
        ),
      )
      |> actor.returning(self)
      |> Ok
    })
    |> actor.on_message(handle)
    |> actor.start
  started.data
}

/// The seam over a started mock actor.
pub fn seam(mock: Subject(MockMsg)) -> Store {
  store.Store(
    list_summaries: fn() { call(mock, 5000, ListSummaries) },
    get_thread: fn(id) { call(mock, 5000, fn(r) { GetThread(id, r) }) },
    load_messages: fn(id) { call(mock, 5000, fn(r) { LoadMessages(id, r) }) },
    load_compactions: fn(id) {
      call(mock, 5000, fn(r) { LoadCompactions(id, r) })
    },
    insert_thread: fn(summary, system_prompt) {
      call(mock, 5000, fn(r) { InsertThread(summary, system_prompt, r) })
    },
    find_channel: fn(parent_thread_id, bot_id) {
      call(mock, 5000, fn(r) { FindChannel(parent_thread_id, bot_id, r) })
    },
    commit: fn(id, transcript) { process.send(mock, Commit(id, transcript)) },
    record_compaction: fn(id, transcript, checkpoint) {
      process.send(mock, RecordCompaction(id, transcript, checkpoint))
    },
    set_last_context_tokens: fn(id, tokens) {
      process.send(mock, SetLastContextTokens(id, tokens))
    },
    set_title: fn(id, title) {
      call(mock, 5000, fn(r) { SetTitle(id, title, r) })
    },
    auto_title: fn(id, title) {
      call(mock, 5000, fn(r) { AutoTitle(id, title, r) })
    },
    auto_meta_upgrade: fn(id, title, tags) {
      call(mock, 5000, fn(r) { AutoMetaUpgrade(id, title, tags, r) })
    },
    set_tags: fn(id, tags) { call(mock, 5000, fn(r) { SetTags(id, tags, r) }) },
    set_pinned: fn(id, pinned) {
      call(mock, 5000, fn(r) { SetPinned(id, pinned, r) })
    },
    archive: fn(id) { call(mock, 5000, fn(r) { Archive(id, r) }) },
    unarchive: fn(id) { call(mock, 5000, fn(r) { Unarchive(id, r) }) },
    delete_thread: fn(id) { call(mock, 5000, fn(r) { DeleteThread(id, r) }) },
    prune_never_used: fn() { call(mock, 5000, PruneNeverUsed) },
    list_deleted_workspaces: fn() { call(mock, 5000, ListDeletedWorkspaces) },
    delete_workspace: fn(id) {
      call(mock, 5000, fn(r) { DeleteWorkspace(id, r) })
    },
    insert_workspace: fn(ws) {
      call(mock, 5000, fn(r) { InsertWorkspace(ws, r) })
    },
    ensure_bot_workspace: fn(bot_id, root, rel_path, created_at) {
      call(mock, 5000, fn(r) {
        EnsureBotWorkspace(bot_id, root, rel_path, created_at, r)
      })
    },
    ensure_project_workspace: fn(project_slug, root, rel_path, created_at) {
      call(mock, 5000, fn(r) {
        EnsureProjectWorkspace(project_slug, root, rel_path, created_at, r)
      })
    },
    ensure_skill_workspace: fn(thread_id, root, rel_path, created_at) {
      call(mock, 5000, fn(r) {
        EnsureSkillWorkspace(thread_id, root, rel_path, created_at, r)
      })
    },
    list_projects: fn() { call(mock, 5000, ListProjects) },
    get_project: fn(slug) { call(mock, 5000, fn(r) { GetProject(slug, r) }) },
    insert_project: fn(row) {
      call(mock, 5000, fn(r) { InsertProject(row, r) })
    },
    update_project: fn(slug, name, brief, updated_at) {
      call(mock, 5000, fn(r) { UpdateProject(slug, name, brief, updated_at, r) })
    },
    archive_project: fn(slug, now) {
      call(mock, 5000, fn(r) { ArchiveProject(slug, now, r) })
    },
    unarchive_project: fn(slug, now) {
      call(mock, 5000, fn(r) { UnarchiveProject(slug, now, r) })
    },
    delete_project: fn(slug, now) {
      call(mock, 5000, fn(r) { DeleteProject(slug, now, r) })
    },
    list_providers: fn() { call(mock, 5000, ListProviders) },
    get_provider: fn(id) { call(mock, 5000, fn(r) { GetProvider(id, r) }) },
    insert_provider: fn(provider) {
      call(mock, 5000, fn(r) { InsertProvider(provider, r) })
    },
    update_provider: fn(provider, replace_key) {
      call(mock, 5000, fn(r) { UpdateProvider(provider, replace_key, r) })
    },
    count_threads_for_provider: fn(id) {
      call(mock, 5000, fn(r) { CountThreadsForProvider(id, r) })
    },
    delete_provider: fn(id) {
      call(mock, 5000, fn(r) { DeleteProvider(id, r) })
    },
    list_bots: fn() { call(mock, 5000, ListBots) },
    get_bot: fn(id) { call(mock, 5000, fn(r) { GetBot(id, r) }) },
    insert_bot: fn(row) { call(mock, 5000, fn(r) { InsertBot(row, r) }) },
    update_bot: fn(row) { call(mock, 5000, fn(r) { UpdateBot(row, r) }) },
    delete_bot: fn(id) { call(mock, 5000, fn(r) { DeleteBot(id, r) }) },
    count_bots_for_provider: fn(id) {
      call(mock, 5000, fn(r) { CountBotsForProvider(id, r) })
    },
    list_nodes: fn() { call(mock, 5000, ListNodes) },
    get_thread_node: fn(thread_id, name) {
      call(mock, 5000, fn(r) { GetThreadNode(thread_id, name, r) })
    },
    insert_node: fn(row) { call(mock, 5000, fn(r) { InsertNode(row, r) }) },
    touch_node: fn(id) { call(mock, 5000, fn(r) { TouchNode(id, r) }) },
    delete_node: fn(id) { call(mock, 5000, fn(r) { DeleteNode(id, r) }) },
    list_node_grants: fn() { call(mock, 5000, ListNodeGrants) },
    insert_node_grant: fn(row) {
      call(mock, 5000, fn(r) { InsertNodeGrant(row, r) })
    },
    touch_node_grant: fn(id) {
      call(mock, 5000, fn(r) { TouchNodeGrant(id, r) })
    },
    delete_node_grant: fn(id) {
      call(mock, 5000, fn(r) { DeleteNodeGrant(id, r) })
    },
    delete_expired_node_grants: fn() {
      call(mock, 5000, DeleteExpiredNodeGrants)
    },
    delete_idle_nodes: fn(days) {
      call(mock, 5000, fn(r) { DeleteIdleNodes(days, r) })
    },
    list_plugins: fn() { call(mock, 5000, ListPlugins) },
    upsert_plugin: fn(row) { call(mock, 5000, fn(r) { UpsertPlugin(row, r) }) },
    list_mcp_servers: fn() { call(mock, 5000, ListMcpServers) },
    upsert_mcp_server: fn(row) {
      call(mock, 5000, fn(r) { UpsertMcpServer(row, r) })
    },
    delete_mcp_server: fn(name) {
      call(mock, 5000, fn(r) { DeleteMcpServer(name, r) })
    },
    get_mcp_server_oauth: fn(name) {
      call(mock, 5000, fn(r) { GetMcpServerOAuth(name, r) })
    },
    upsert_mcp_server_oauth: fn(oauth) {
      call(mock, 5000, fn(r) { UpsertMcpServerOAuth(oauth, r) })
    },
    delete_mcp_server_oauth: fn(name) {
      call(mock, 5000, fn(r) { DeleteMcpServerOAuth(name, r) })
    },
    count_accounts: fn() { call(mock, 5000, CountAccounts) },
    list_accounts: fn() { call(mock, 5000, ListAccounts) },
    get_account: fn(id) { call(mock, 5000, fn(r) { GetAccount(id, r) }) },
    get_account_by_username: fn(username) {
      call(mock, 5000, fn(r) { GetAccountByUsername(username, r) })
    },
    insert_initial_admin: fn(account) {
      call(mock, 5000, fn(r) { InsertInitialAdmin(account, r) })
    },
    insert_account: fn(account) {
      call(mock, 5000, fn(r) { InsertAccount(account, r) })
    },
    update_account_role: fn(id, role, updated_at) {
      call(mock, 5000, fn(r) { UpdateAccountRole(id, role, updated_at, r) })
    },
    disable_account: fn(id, disabled_at) {
      call(mock, 5000, fn(r) { DisableAccount(id, disabled_at, r) })
    },
    enable_account: fn(id, updated_at) {
      call(mock, 5000, fn(r) { EnableAccount(id, updated_at, r) })
    },
    update_account_password: fn(id, password_hash, updated_at) {
      call(mock, 5000, fn(r) {
        UpdateAccountPassword(id, password_hash, updated_at, r)
      })
    },
    delete_account: fn(id) { call(mock, 5000, fn(r) { DeleteAccount(id, r) }) },
    insert_account_session: fn(session) {
      call(mock, 5000, fn(r) { InsertAccountSession(session, r) })
    },
    get_account_session_by_token_hash: fn(token_hash) {
      call(mock, 5000, fn(r) { GetAccountSessionByTokenHash(token_hash, r) })
    },
    touch_account_session: fn(id, last_seen_at) {
      call(mock, 5000, fn(r) { TouchAccountSession(id, last_seen_at, r) })
    },
    delete_account_session: fn(id) {
      call(mock, 5000, fn(r) { DeleteAccountSession(id, r) })
    },
    delete_account_session_by_token_hash: fn(token_hash) {
      call(mock, 5000, fn(r) { DeleteAccountSessionByTokenHash(token_hash, r) })
    },
    delete_account_sessions_for_account: fn(account_id) {
      call(mock, 5000, fn(r) { DeleteAccountSessionsForAccount(account_id, r) })
    },
    delete_other_account_sessions: fn(account_id, keep_session_id) {
      call(mock, 5000, fn(r) {
        DeleteOtherAccountSessions(account_id, keep_session_id, r)
      })
    },
    delete_expired_account_sessions: fn(now_s) {
      call(mock, 5000, fn(r) { DeleteExpiredAccountSessions(now_s, r) })
    },
    list_api_keys_for_account: fn(account_id) {
      call(mock, 5000, fn(r) { ListApiKeysForAccount(account_id, r) })
    },
    list_all_api_keys: fn() { call(mock, 5000, ListAllApiKeys) },
    insert_api_key: fn(key) { call(mock, 5000, fn(r) { InsertApiKey(key, r) }) },
    get_api_key_by_token_hash: fn(token_hash) {
      call(mock, 5000, fn(r) { GetApiKeyByTokenHash(token_hash, r) })
    },
    touch_api_key: fn(id, last_used_at) {
      call(mock, 5000, fn(r) { TouchApiKey(id, last_used_at, r) })
    },
    delete_api_key: fn(id) { call(mock, 5000, fn(r) { DeleteApiKey(id, r) }) },
    delete_api_key_for_account: fn(id, account_id) {
      call(mock, 5000, fn(r) { DeleteApiKeyForAccount(id, account_id, r) })
    },
    list_skills: fn() { call(mock, 5000, ListSkills) },
    get_skill: fn(id) { call(mock, 5000, fn(r) { GetSkill(id, r) }) },
    insert_skill: fn(s) { call(mock, 5000, fn(r) { InsertSkill(s, r) }) },
    insert_skill_with_files: fn(s, files) {
      call(mock, 5000, fn(r) { InsertSkillWithFiles(s, files, r) })
    },
    update_skill: fn(s) { call(mock, 5000, fn(r) { UpdateSkill(s, r) }) },
    delete_skill: fn(id) { call(mock, 5000, fn(r) { DeleteSkill(id, r) }) },
    list_static_skill_bot_counts: fn() {
      call(mock, 5000, ListStaticSkillBotCounts)
    },
    list_thread_skills: fn(thread_id) {
      call(mock, 5000, fn(r) { ListThreadSkills(thread_id, r) })
    },
    list_skill_files: fn(skill_id) {
      call(mock, 5000, fn(r) { ListSkillFiles(skill_id, r) })
    },
    list_skill_file_paths: fn(skill_id) {
      call(mock, 5000, fn(r) { ListSkillFilePaths(skill_id, r) })
    },
    get_skill_file: fn(skill_id, path) {
      call(mock, 5000, fn(r) { GetSkillFile(skill_id, path, r) })
    },
    upsert_skill_file: fn(file) {
      call(mock, 5000, fn(r) { UpsertSkillFile(file, r) })
    },
    delete_skill_file: fn(skill_id, path) {
      call(mock, 5000, fn(r) { DeleteSkillFile(skill_id, path, r) })
    },
    list_schedules: fn() { call(mock, 5000, ListSchedules) },
    get_schedule: fn(id) { call(mock, 5000, fn(r) { GetSchedule(id, r) }) },
    insert_schedule: fn(sch) {
      call(mock, 5000, fn(r) { InsertSchedule(sch, r) })
    },
    update_schedule: fn(sch) {
      call(mock, 5000, fn(r) { UpdateSchedule(sch, r) })
    },
    delete_schedule: fn(id) {
      call(mock, 5000, fn(r) { DeleteSchedule(id, r) })
    },
    list_schedule_names_for_bot: fn(bot_id) {
      call(mock, 5000, fn(r) { ListScheduleNamesForBot(bot_id, r) })
    },
    list_schedule_names_for_project: fn(project_slug) {
      call(mock, 5000, fn(r) { ListScheduleNamesForProject(project_slug, r) })
    },
    list_schedule_runs: fn(schedule_id, limit) {
      call(mock, 5000, fn(r) { ListScheduleRuns(schedule_id, limit, r) })
    },
    claim_schedule_run: fn(tick_update, run) {
      call(mock, 5000, fn(r) { ClaimScheduleRun(tick_update, run, r) })
    },
    update_schedule_run_thread: fn(run_id, thread_id) {
      call(mock, 5000, fn(r) { UpdateScheduleRunThread(run_id, thread_id, r) })
    },
    finish_schedule_run: fn(run_id, status, finished_at, error, schedule_update) {
      call(mock, 5000, fn(r) {
        FinishScheduleRun(
          run_id,
          status,
          finished_at,
          error,
          schedule_update,
          r,
        )
      })
    },
    update_schedule_persistent_thread: fn(schedule_id, thread_id, updated_at) {
      call(mock, 5000, fn(r) {
        UpdateSchedulePersistentThread(schedule_id, thread_id, updated_at, r)
      })
    },
    update_schedule_after_tick: fn(tick_update) {
      call(mock, 5000, fn(r) { UpdateScheduleAfterTick(tick_update, r) })
    },
    reconcile_stale_schedule_runs: fn(now, failure_limit) {
      call(mock, 5000, fn(r) {
        ReconcileStaleScheduleRuns(now, failure_limit, r)
      })
    },
    list_schedule_threads_for_archive: fn(schedule_id, keep) {
      call(mock, 5000, fn(r) {
        ListScheduleThreadsForArchive(schedule_id, keep, r)
      })
    },
    list_timezone_names: fn() { call(mock, 5000, ListTimezoneNames) },
    tz_local_parts: fn(epoch_s, tz) {
      call(mock, 5000, fn(r) { TzLocalParts(epoch_s, tz, r) })
    },
    tz_resolve_local: fn(year, month, day, hour, minute, tz) {
      call(mock, 5000, fn(r) {
        TzResolveLocal(year, month, day, hour, minute, tz, r)
      })
    },
  )
}

// ---------------------------------------------------------------------------
// Test-side helpers (also through the actor, so ordering stays honest)
// ---------------------------------------------------------------------------

/// The recorded call log, oldest first.
pub fn events(mock: Subject(MockMsg)) -> List(Event) {
  call(mock, 5000, Events)
}

/// Every thread's rows, id-sorted — for direct row assertions.
pub fn rows(mock: Subject(MockMsg)) -> List(#(String, List(store.MessageRow))) {
  call(mock, 5000, Rows)
}

/// Every stored provider, id-sorted — for direct row assertions
/// (envelopes included: the mock holds ciphertext, like the real store).
pub fn providers(mock: Subject(MockMsg)) -> List(store.StoredProvider) {
  call(mock, 5000, Providers)
}

/// Every stored bot, id-sorted — for direct row assertions.
pub fn bots(mock: Subject(MockMsg)) -> List(store.StoredBot) {
  call(mock, 5000, Bots)
}

/// Every stored node, id-sorted — for direct row assertions.
pub fn nodes(mock: Subject(MockMsg)) -> List(store.StoredNode) {
  call(mock, 5000, Nodes)
}

/// Every stored grant, id-sorted — for direct row assertions.
pub fn grants(mock: Subject(MockMsg)) -> List(store.StoredGrant) {
  call(mock, 5000, Grants)
}

/// Every stored workspace (live + tombstoned), id-sorted — for direct
/// row assertions.
pub fn workspaces(mock: Subject(MockMsg)) -> List(store.StoredWorkspace) {
  call(mock, 5000, Workspaces)
}

/// Every stored plugin, name-sorted — for direct row assertions
/// (envelopes included: the mock holds ciphertext, like the real store).
pub fn plugins(mock: Subject(MockMsg)) -> List(store.StoredPlugin) {
  call(mock, 5000, Plugins)
}

/// Every stored MCP server, name-sorted — for direct row assertions
/// (envelopes included: the mock holds ciphertext, like the real store).
pub fn mcp_servers(mock: Subject(MockMsg)) -> List(store.StoredMcpServer) {
  call(mock, 5000, McpServers)
}

/// Every stored account, ordered by created_at then id.
pub fn accounts(mock: Subject(MockMsg)) -> List(store.StoredAccount) {
  call(mock, 5000, Accounts)
}

/// Every stored account session, id-sorted.
pub fn account_sessions(
  mock: Subject(MockMsg),
) -> List(store.StoredAccountSession) {
  call(mock, 5000, AccountSessions)
}

/// Overwrite a stored row's `last_active_at` (epoch seconds) — see
/// `SetLastActive`.
pub fn set_last_active(mock: Subject(MockMsg), id: String, at: Int) -> Nil {
  call(mock, 5000, fn(r) { SetLastActive(id, at, r) })
}

/// Wait until the mock has observed at least `n` commits — commits are
/// fire-and-forget, so tests synchronize on their effect. Gives up (and
/// fails the awaiting assertion) after ~5s.
pub fn await_commits(mock: Subject(MockMsg), n: Int) -> Nil {
  await_commits_loop(mock, n, 500)
}

fn await_commits_loop(mock: Subject(MockMsg), n: Int, patience: Int) -> Nil {
  let commits =
    events(mock)
    |> list.filter(fn(event) {
      case event {
        EvCommit(_, _) -> True
        _ -> False
      }
    })
  case list.length(commits) >= n, patience {
    True, _ -> Nil
    False, 0 -> Nil
    False, _ -> {
      process.sleep(10)
      await_commits_loop(mock, n, patience - 1)
    }
  }
}

fn call(
  mock: Subject(MockMsg),
  timeout: Int,
  make: fn(Subject(a)) -> MockMsg,
) -> a {
  actor.call(mock, timeout, make)
}

// ---------------------------------------------------------------------------
// The actor
// ---------------------------------------------------------------------------

fn handle(state: State, msg: MockMsg) -> actor.Next(State, MockMsg) {
  case msg {
    ListSummaries(reply) -> {
      let summaries =
        state.threads
        |> dict.values
        |> list.map(fn(stored) { stored.summary })
        |> list.sort(fn(a, b) { string.compare(a.id, b.id) })
      process.send(reply, Ok(#(summaries, [])))
      actor.continue(state)
    }

    GetThread(id, reply) ->
      case dict.get(state.threads, id) {
        Ok(stored) -> {
          process.send(
            reply,
            Ok(store.StoredThread(
              summary: stored.summary,
              system_prompt: stored.system_prompt,
            )),
          )
          actor.continue(state)
        }
        Error(_) -> {
          process.send(reply, Error("no stored thread " <> id))
          actor.continue(state)
        }
      }

    LoadMessages(id, reply) ->
      // Mirrors load_messages.sql: a plain SELECT returns [] when no
      // rows match (including an unknown thread id).
      case dict.get(state.threads, id) {
        Ok(stored) -> {
          process.send(reply, Ok(stored.rows))
          actor.continue(state)
        }
        Error(_) -> {
          process.send(reply, Ok([]))
          actor.continue(state)
        }
      }

    LoadCompactions(id, reply) ->
      case dict.get(state.threads, id) {
        Ok(stored) -> {
          process.send(reply, Ok(stored.compactions))
          actor.continue(state)
        }
        Error(_) -> {
          process.send(reply, Ok([]))
          actor.continue(state)
        }
      }

    InsertThread(summary, system_prompt, reply) ->
      // thread_pkey: duplicate thread id is refused like Postgres.
      case dict.has_key(state.threads, summary.id) {
        True -> {
          process.send(reply, Error("thread " <> summary.id <> " exists"))
          actor.continue(state)
        }
        False ->
          // thread_provider_id_fkey: the pinned provider must exist, like
          // the real store's FK refuses unknown ids.
          case dict.get(state.providers, summary.provider_id) {
            Error(_) -> {
              process.send(
                reply,
                Error("unknown provider " <> summary.provider_id),
              )
              actor.continue(state)
            }
            Ok(_) -> {
              // thread_bot_id_fkey: a non-NULL provenance pointer must
              // reference a stored bot (the insert-time half; the delete-time
              // half is SET NULL, so no later guard).
              let bot_ok = case summary.meta.bot_id {
                None -> True
                Some(bot_id) -> dict.has_key(state.bots, bot_id)
              }
              // thread_parent_thread_id_fkey: a non-NULL parent link must
              // reference a stored thread (bot-channels plan, #123). CASCADE
              // is the delete-time half, mirrored by DeleteThread below.
              let parent_ok = case summary.meta.parent_thread_id {
                None -> True
                Some(parent) -> dict.has_key(state.threads, parent)
              }
              // thread_channel unique index: at most one channel per
              // (parent, bot) (bot-channels plan, #123) — the mock mirrors
              // the real store's rejection so tests fail the same way
              // production would.
              let channel_free = case
                summary.meta.parent_thread_id,
                summary.meta.bot_id
              {
                Some(parent), Some(bot_id) ->
                  state.threads
                  |> dict.values
                  |> list.any(fn(stored) {
                    stored.summary.meta.parent_thread_id == option.Some(parent)
                    && stored.summary.meta.bot_id == option.Some(bot_id)
                  })
                  |> fn(taken) { !taken }
                _, _ -> True
              }
              let context_ok = case summary.context_window {
                None -> True
                Some(n) -> n >= bot.min_context_window
              }
              let tokens_ok = case summary.last_context_tokens {
                None -> True
                Some(n) -> n >= 0
              }
              // Mirrors `insert_thread.sql`'s `live_project` CTE: only live
              // (non-deleted) projects may accept new threads.
              let project_ok = case summary.meta.project_slug {
                None -> True
                Some(slug) -> dict.has_key(state.projects, slug)
              }
              case
                bot_ok,
                parent_ok,
                channel_free,
                context_ok,
                tokens_ok,
                project_ok
              {
                False, _, _, _, _, _ -> {
                  let assert Some(bot_id) = summary.meta.bot_id
                  process.send(reply, Error("unknown bot " <> bot_id))
                  actor.continue(state)
                }
                _, False, _, _, _, _ -> {
                  let assert Some(parent) = summary.meta.parent_thread_id
                  process.send(reply, Error("unknown parent thread " <> parent))
                  actor.continue(state)
                }
                _, _, False, _, _, _ -> {
                  process.send(
                    reply,
                    Error("duplicate channel for parent/bot (thread_channel)"),
                  )
                  actor.continue(state)
                }
                _, _, _, False, _, _ -> {
                  process.send(
                    reply,
                    Error("thread.context_window check violation"),
                  )
                  actor.continue(state)
                }
                _, _, _, _, False, _ -> {
                  process.send(
                    reply,
                    Error("thread.last_context_tokens check violation"),
                  )
                  actor.continue(state)
                }
                _, _, _, _, _, False -> {
                  let assert Some(slug) = summary.meta.project_slug
                  process.send(reply, Error("unknown project " <> slug))
                  actor.continue(state)
                }
                True, True, True, True, True, True -> {
                  // Workspace-sandbox plan Phase 1: insert_thread creates the
                  // thread's managed `thread` and `tmp` workspace rows in the
                  // same atomic statement when summary.workspaces is Some.
                  let next_workspaces = case
                    summary.workspace_root,
                    summary.workspaces
                  {
                    Some(root), Some(ws) -> {
                      let after_main = case
                        dict.get(state.workspaces, ws.workspace_id)
                      {
                        Ok(existing)
                          if existing.deleted_at == None
                          && {
                            {
                              existing.kind == store.BotWorkspace
                              && summary.meta.project_slug == None
                            }
                            || {
                              existing.kind == store.ProjectWorkspace
                              && existing.project_slug
                              == summary.meta.project_slug
                              && summary.meta.project_slug != None
                            }
                          }
                        -> Ok(state.workspaces)
                        _ ->
                          insert_workspace_checked(
                            state.workspaces,
                            store.StoredWorkspace(
                              id: ws.workspace_id,
                              kind: store.ThreadWorkspace,
                              root: root,
                              rel_path: ws.rel_path,
                              thread_id: Some(summary.id),
                              bot_id: None,
                              project_slug: None,
                              created_at: summary.meta.created_at,
                              last_used_at: None,
                              deleted_at: None,
                            ),
                          )
                      }
                      case after_main {
                        Error(err) -> Error(err)
                        Ok(after_main) ->
                          case ws.tmp_id, ws.tmp_rel_path {
                            Some(tid), Some(trel) ->
                              insert_workspace_checked(
                                after_main,
                                store.StoredWorkspace(
                                  id: tid,
                                  kind: store.TmpWorkspace,
                                  root: root,
                                  rel_path: trel,
                                  thread_id: Some(summary.id),
                                  bot_id: None,
                                  project_slug: None,
                                  created_at: summary.meta.created_at,
                                  last_used_at: None,
                                  deleted_at: None,
                                ),
                              )
                            _, _ -> Ok(after_main)
                          }
                      }
                    }
                    None, Some(ws) -> {
                      // Both thread.workspace_id and thread.tmp_workspace_id
                      // carry deferred FKs in insert_thread.sql (migration
                      // 0002) — check both, like the statement's commit does.
                      let main_ok =
                        dict.has_key(state.workspaces, ws.workspace_id)
                      let tmp_ok = case ws.tmp_id {
                        None -> True
                        Some(tid) -> dict.has_key(state.workspaces, tid)
                      }
                      case main_ok, tmp_ok {
                        True, True -> Ok(state.workspaces)
                        False, _ ->
                          Error("unknown workspace " <> ws.workspace_id)
                        True, False ->
                          Error(
                            "unknown workspace " <> option.unwrap(ws.tmp_id, ""),
                          )
                      }
                    }
                    _, None -> Ok(state.workspaces)
                  }
                  case
                    next_workspaces,
                    validate_thread_skills_fk(summary.skills, state.skills)
                  {
                    Error(err), _ -> {
                      process.send(reply, Error(err))
                      actor.continue(state)
                    }
                    _, Error(err) -> {
                      process.send(reply, Error(err))
                      actor.continue(state)
                    }
                    Ok(workspaces), Ok(Nil) -> {
                      let sorted_skills =
                        list.sort(summary.skills, fn(a, b) {
                          string.compare(a.name, b.name)
                        })
                      process.send(reply, Ok(Nil))
                      actor.continue(
                        State(
                          ..state,
                          workspaces: workspaces,
                          threads: dict.insert(
                            state.threads,
                            summary.id,
                            // insert_thread.sql: tags_manual '{}' literally,
                            // tags_source DEFAULT 'auto', archived_at NULL,
                            // last_active_at = created_at, and get_thread /
                            // list_summaries always return roster: None.
                            Stored(
                              store.StoredSummary(
                                ..summary,
                                skills: sorted_skills,
                                meta: thread.ThreadMeta(
                                  ..summary.meta,
                                  archived: False,
                                  read_only: False,
                                  tags_manual: [],
                                  tags_source: thread.AutoTags,
                                ),
                                roster: None,
                                last_active_at: summary.meta.created_at,
                              ),
                              system_prompt,
                              // insert_thread's roster CTE: the creation-time
                              // roster row is stored WITH the thread (seq 0,
                              // system-authored) — the watermark (messages)
                              // already counts it.
                              case summary.roster {
                                option.Some(#(text, stamp)) -> [
                                  store.UserRow(
                                    content: text,
                                    author: option.Some("system"),
                                    hop_depth: 0,
                                    at: option.Some(stamp),
                                  ),
                                ]
                                option.None -> []
                              },
                              [],
                              summary.message_count,
                            ),
                          ),
                          events: [EvInsertThread(summary.id), ..state.events],
                        ),
                      )
                    }
                  }
                }
              }
            }
          }
      }

    FindChannel(parent_thread_id, bot_id, reply) -> {
      let found =
        state.threads
        |> dict.values
        |> list.find(fn(stored) {
          stored.summary.meta.parent_thread_id == option.Some(parent_thread_id)
          && stored.summary.meta.bot_id == option.Some(bot_id)
        })
      process.send(
        reply,
        Ok(case found {
          Ok(stored) -> option.Some(stored.summary.id)
          Error(_) -> option.None
        }),
      )
      actor.continue(state)
    }

    Commit(id, transcript) -> {
      let events = [EvCommit(id, transcript.length(transcript)), ..state.events]
      let threads = case dict.get(state.threads, id) {
        Error(_) -> state.threads
        Ok(stored) -> {
          // The delta past what is stored, in seq order; an unchanged or
          // older transcript yields nothing (matching the real store,
          // which does not even bump recency without a delta).
          let already = stored.messages
          case store.has_delta(transcript, already) {
            False -> state.threads
            True -> {
              let delta = store.transcript_rows(transcript, already)
              let total = transcript.length(transcript)
              dict.insert(
                state.threads,
                id,
                Stored(
                  ..stored,
                  rows: list.append(stored.rows, delta),
                  messages: total,
                  summary: store.StoredSummary(
                    ..stored.summary,
                    // Absolute values, like bump_activity: idempotent.
                    message_count: total,
                    last_active_at: timing.wall_now_s(),
                  ),
                ),
              )
            }
          }
        }
      }
      actor.continue(State(..state, threads: threads, events: events))
    }

    RecordCompaction(id, tr, checkpoint) -> {
      let events = [
        EvRecordCompaction(id, checkpoint.cutoff_index),
        ..state.events
      ]
      let threads = case
        dict.get(state.threads, id),
        checkpoint.cutoff_index > 0
      {
        Ok(stored), True -> {
          let already = stored.messages
          let #(next_rows, next_messages, next_active) = case
            store.has_delta(tr, already)
          {
            False -> #(stored.rows, already, stored.summary.last_active_at)
            True -> #(
              list.append(stored.rows, store.transcript_rows(tr, already)),
              transcript.length(tr),
              timing.wall_now_s(),
            )
          }
          // Mirror SQL nullif('', '') and < 0 -> NULL sentinels so mock and
          // Postgres return identical normalized rows.
          let stored_cp =
            transcript.Compaction(
              ..checkpoint,
              roster_snapshot: case checkpoint.roster_snapshot {
                Some("") -> None
                other -> other
              },
              focus: case checkpoint.focus {
                Some("") -> None
                other -> other
              },
              before_tokens: case checkpoint.before_tokens {
                Some(n) if n < 0 -> None
                other -> other
              },
              after_tokens: case checkpoint.after_tokens {
                Some(n) if n < 0 -> None
                other -> other
              },
            )
          let next_tokens = case stored_cp.after_tokens {
            Some(n) -> Some(int.max(0, n))
            None -> stored.summary.last_context_tokens
          }
          dict.insert(
            state.threads,
            id,
            Stored(
              ..stored,
              rows: next_rows,
              compactions: list.append(stored.compactions, [stored_cp]),
              messages: next_messages,
              summary: store.StoredSummary(
                ..stored.summary,
                last_active_at: next_active,
                message_count: next_messages,
                last_context_tokens: next_tokens,
              ),
            ),
          )
        }
        _, _ -> state.threads
      }
      actor.continue(State(..state, threads: threads, events: events))
    }

    SetLastContextTokens(id, tokens) -> {
      // Mirror persist.gleam's defensive clamp so the mock and Postgres agree
      // even on out-of-contract negative inputs.
      let tokens = int.max(0, tokens)
      let events = [EvSetLastContextTokens(id, tokens), ..state.events]
      let threads = case dict.get(state.threads, id) {
        Ok(stored) ->
          dict.insert(
            state.threads,
            id,
            Stored(
              ..stored,
              summary: store.StoredSummary(
                ..stored.summary,
                last_context_tokens: Some(tokens),
              ),
            ),
          )
        Error(_) -> state.threads
      }
      actor.continue(State(..state, threads: threads, events: events))
    }

    SetTitle(id, title, reply) -> {
      process.send(reply, Ok(Nil))
      actor.continue(
        State(
          ..update(state, id, fn(summary) {
            store.StoredSummary(
              ..summary,
              meta: thread.ThreadMeta(
                ..summary.meta,
                title: title,
                title_source: thread.ManualTitle,
              ),
            )
          }),
          events: [EvSetTitle(id, title), ..state.events],
        ),
      )
    }

    AutoTitle(id, title, reply) ->
      // Mirrors auto_title.sql: UPDATE ... WHERE id = $2 returns count > 0,
      // so an unknown thread id answers Ok(False) (0 rows updated).
      case dict.get(state.threads, id) {
        Error(_) -> {
          process.send(reply, Ok(False))
          actor.continue(state)
        }
        Ok(stored) ->
          case stored.summary.meta.title_source, stored.summary.meta.title {
            thread.AutoTitle, "" -> {
              process.send(reply, Ok(True))
              actor.continue(
                State(
                  ..update(state, id, fn(summary) {
                    store.StoredSummary(
                      ..summary,
                      meta: thread.ThreadMeta(..summary.meta, title: title),
                    )
                  }),
                  events: [EvAutoTitle(id, title), ..state.events],
                ),
              )
            }
            _, _ -> {
              process.send(reply, Ok(False))
              actor.continue(state)
            }
          }
      }

    AutoMetaUpgrade(id, title, tags, reply) ->
      // Mirrors `auto_meta_upgrade.sql` (utility-tags plan §3.6): the
      // guard is provenance ONLY, on BOTH columns — an auto title may be
      // replaced and the display tags written while `title_source` AND
      // `tags_source` are 'auto'; a manual rename OR a manual tag save
      // refuses the whole write, atomically. An unknown id updates 0 rows
      // and answers Ok(False), matching Postgres.
      case dict.get(state.threads, id) {
        Error(_) -> {
          process.send(reply, Ok(False))
          actor.continue(state)
        }
        Ok(stored) ->
          case
            stored.summary.meta.title_source,
            stored.summary.meta.tags_source
          {
            thread.AutoTitle, thread.AutoTags -> {
              process.send(reply, Ok(True))
              actor.continue(
                State(
                  ..update(state, id, fn(summary) {
                    store.StoredSummary(
                      ..summary,
                      meta: thread.ThreadMeta(
                        ..summary.meta,
                        title: title,
                        tags: tags,
                      ),
                    )
                  }),
                  events: [EvAutoMetaUpgrade(id, title, tags), ..state.events],
                ),
              )
            }
            _, _ -> {
              process.send(reply, Ok(False))
              actor.continue(state)
            }
          }
      }

    SetTags(id, tags, reply) -> {
      // Mirrors `set_tags.sql` (utility-tags plan §3.5): one atomic
      // triple-write — the display set, the manual set, and
      // `tags_source = 'manual'` (the freeze `auto_meta_upgrade` guards
      // on). All three fields or nothing.
      process.send(reply, Ok(Nil))
      actor.continue(
        State(
          ..update_stored(state, id, fn(stored) {
            Stored(
              ..stored,
              summary: store.StoredSummary(
                ..stored.summary,
                meta: thread.ThreadMeta(
                  ..stored.summary.meta,
                  tags: tags,
                  tags_manual: tags,
                  tags_source: thread.ManualTags,
                ),
              ),
            )
          }),
          events: [EvSetTags(id, tags), ..state.events],
        ),
      )
    }

    SetPinned(id, pinned, reply) -> {
      process.send(reply, Ok(Nil))
      actor.continue(
        State(
          ..update(state, id, fn(summary) {
            store.StoredSummary(
              ..summary,
              meta: thread.ThreadMeta(..summary.meta, pinned: pinned),
            )
          }),
          events: [EvSetPinned(id, pinned), ..state.events],
        ),
      )
    }

    Archive(id, reply) -> {
      // Mirrors archive.sql's recursive CTE (bot-channels plan, #123):
      // the statement is the authority and cascades DOWN the
      // parent_thread_id subtree, clearing pins everywhere it lands —
      // so the mock cascades too, not just the named row.
      let subtree = channel_subtree(state.threads, id)
      let threads =
        list.fold(subtree, state.threads, fn(threads, sid) {
          case dict.get(threads, sid) {
            Ok(stored) ->
              dict.insert(
                threads,
                sid,
                Stored(
                  ..stored,
                  summary: store.StoredSummary(
                    ..stored.summary,
                    meta: thread.ThreadMeta(
                      ..stored.summary.meta,
                      archived: True,
                      pinned: False,
                    ),
                  ),
                ),
              )
            Error(_) -> threads
          }
        })
      process.send(reply, Ok(Nil))
      actor.continue(
        State(..state, threads: threads, events: [EvArchive(id), ..state.events]),
      )
    }

    Unarchive(id, reply) -> {
      // The symmetric twin (bot-channels plan, #123): restoring a
      // parent restores its channel subtree. Mirrors `unarchive.sql`
      // (`and not read_only`): read-only threads from deleted projects
      // stay permanently archived.
      let subtree = channel_subtree(state.threads, id)
      let threads =
        list.fold(subtree, state.threads, fn(threads, sid) {
          case dict.get(threads, sid) {
            Ok(stored) ->
              case stored.summary.meta.read_only {
                True -> threads
                False ->
                  dict.insert(
                    threads,
                    sid,
                    Stored(
                      ..stored,
                      summary: store.StoredSummary(
                        ..stored.summary,
                        meta: thread.ThreadMeta(
                          ..stored.summary.meta,
                          archived: False,
                        ),
                      ),
                    ),
                  )
              }
            Error(_) -> threads
          }
        })
      process.send(reply, Ok(Nil))
      actor.continue(
        State(..state, threads: threads, events: [
          EvUnarchive(id),
          ..state.events
        ]),
      )
    }

    DeleteThread(id, reply) -> {
      // Mirrors delete_thread.sql + the FK's ON DELETE CASCADE
      // (bot-channels plan, #123): deleting a parent removes its whole
      // channel subtree (hop chains make channels of channels). A
      // subtree's pairing grants go with it — node_grant_thread_id_fkey
      // CASCADEs the same way (tui-pairing plan) — and so do its NODE
      // rows: node_thread_id_fkey (per-thread node names, a node
      // credential is bound to its thread). Owned workspaces (and any
      // orphaned bot workspace whose last referencing thread dies here)
      // are tombstoned atomically in the same step (workspace-sandbox
      // plan Phase 1).
      let subtree = channel_subtree(state.threads, id)
      let #(workspaces, tombstoned) =
        tombstone_for_threads(state.workspaces, state.threads, subtree)
      let threads =
        list.fold(subtree, state.threads, fn(threads, sid) {
          dict.delete(threads, sid)
        })
      let grants =
        dict.filter(state.grants, fn(_gid, grant) {
          case grant.thread_id {
            option.Some(tid) -> !list.contains(subtree, tid)
            option.None -> True
          }
        })
      let nodes =
        dict.filter(state.nodes, fn(_nid, node) {
          !list.contains(subtree, node.thread_id)
        })
      process.send(reply, Ok(tombstoned))
      actor.continue(
        State(
          ..state,
          threads: threads,
          grants: grants,
          nodes: nodes,
          workspaces: workspaces,
          events: [EvDeleteThread(id), ..state.events],
        ),
      )
    }

    PruneNeverUsed(reply) -> {
      // Same contract as prune_never_used.sql: never-used (system
      // prompt only, auto-titled, unpinned) AND older than the grace
      // window that protects a concurrent server's fresh empty. A
      // parent with a channel child is NEVER swept — the FK's CASCADE
      // would take the child's committed history with it (mirrors the
      // SQL's not-exists child check).
      let parents_with_children =
        state.threads
        |> dict.values
        |> list.filter_map(fn(stored) {
          case stored.summary.meta.parent_thread_id {
            option.Some(parent) -> Ok(parent)
            option.None -> Error(Nil)
          }
        })
      let cutoff = timing.wall_now_s() - prune_grace_s
      let ids =
        state.threads
        |> dict.values
        |> list.filter(fn(stored) {
          never_used(stored.summary, cutoff)
          && !list.contains(parents_with_children, stored.summary.id)
        })
        |> list.map(fn(stored) { stored.summary.id })
        |> list.sort(string.compare)
      let #(workspaces, _tombstoned) =
        tombstone_for_threads(state.workspaces, state.threads, ids)
      let threads =
        list.fold(ids, state.threads, fn(threads, id) {
          dict.delete(threads, id)
        })
      // The DELETE's FK CASCADEs take a pruned thread's pairing grants
      // and NODE rows with it — the same halves DeleteThread mirrors.
      let grants =
        dict.filter(state.grants, fn(_gid, grant) {
          case grant.thread_id {
            option.Some(tid) -> !list.contains(ids, tid)
            option.None -> True
          }
        })
      let nodes =
        dict.filter(state.nodes, fn(_nid, node) {
          !list.contains(ids, node.thread_id)
        })
      process.send(reply, Ok(ids))
      // An empty sweep is a no-op — not an observable store event (the
      // metadata tests assert the exact event stream).
      let events = case ids {
        [] -> state.events
        _ -> [EvPruneNeverUsed(ids), ..state.events]
      }
      actor.continue(
        State(
          ..state,
          threads: threads,
          grants: grants,
          nodes: nodes,
          workspaces: workspaces,
          events: events,
        ),
      )
    }

    ListDeletedWorkspaces(reply) -> {
      let deleted =
        state.workspaces
        |> dict.values
        |> list.filter_map(fn(ws) {
          case ws.deleted_at {
            Some(at) -> Ok(#(at, ws))
            None -> Error(Nil)
          }
        })
        |> list.sort(fn(a, b) {
          case int.compare(a.0, b.0) {
            order.Eq -> string.compare({ a.1 }.id, { b.1 }.id)
            other -> other
          }
        })
        |> list.map(fn(pair) {
          let ws = pair.1
          store.TombstonedWorkspace(
            id: ws.id,
            root: ws.root,
            rel_path: ws.rel_path,
          )
        })
      process.send(reply, Ok(deleted))
      actor.continue(state)
    }

    DeleteWorkspace(id, reply) -> {
      // Mirrors delete_workspace.sql: only tombstoned rows can be
      // hard-deleted by GC (a live row is untouched).
      let workspaces = case dict.get(state.workspaces, id) {
        Ok(ws) ->
          case ws.deleted_at {
            Some(_) -> dict.delete(state.workspaces, id)
            None -> state.workspaces
          }
        Error(_) -> state.workspaces
      }
      process.send(reply, Ok(Nil))
      actor.continue(State(..state, workspaces: workspaces))
    }

    InsertWorkspace(ws, reply) -> {
      // Mirror workspace.thread_id, workspace.bot_id, and workspace.project_slug FKs.
      let thread_ok = case ws.thread_id {
        None -> True
        Some(tid) -> dict.has_key(state.threads, tid)
      }
      let bot_ok = case ws.bot_id {
        None -> True
        Some(bid) -> dict.has_key(state.bots, bid)
      }
      let project_ok = case ws.project_slug {
        None -> True
        Some(slug) ->
          dict.has_key(state.projects, slug)
          || list.contains(state.deleted_project_slugs, slug)
      }
      case thread_ok, bot_ok, project_ok {
        False, _, _ -> {
          let assert Some(tid) = ws.thread_id
          process.send(reply, Error("unknown thread " <> tid))
          actor.continue(state)
        }
        _, False, _ -> {
          let assert Some(bid) = ws.bot_id
          process.send(reply, Error("unknown bot " <> bid))
          actor.continue(state)
        }
        _, _, False -> {
          let assert Some(slug) = ws.project_slug
          process.send(reply, Error("unknown project " <> slug))
          actor.continue(state)
        }
        True, True, True ->
          case insert_workspace_checked(state.workspaces, ws) {
            Error(err) -> {
              process.send(reply, Error(err))
              actor.continue(state)
            }
            Ok(workspaces) -> {
              process.send(reply, Ok(Nil))
              actor.continue(State(..state, workspaces: workspaces))
            }
          }
      }
    }

    EnsureBotWorkspace(bot_id, root, rel_path, created_at, reply) -> {
      case dict.has_key(state.bots, bot_id) {
        False -> {
          process.send(reply, Error("unknown bot " <> bot_id))
          actor.continue(state)
        }
        True -> {
          // Mirror `insert_bot_workspace.sql` + `get_bot_workspace.sql`:
          // attempt the checked insert first (suppressing unique conflicts via
          // ON CONFLICT DO NOTHING semantics), then re-select the live row.
          let id = "ws-bot-" <> bot_id
          let ws =
            store.StoredWorkspace(
              id: id,
              kind: store.BotWorkspace,
              root: root,
              rel_path: rel_path,
              thread_id: None,
              bot_id: Some(bot_id),
              project_slug: None,
              created_at: created_at,
              last_used_at: None,
              deleted_at: None,
            )
          let workspaces = case insert_workspace_checked(state.workspaces, ws) {
            Ok(updated) -> updated
            Error(_) -> state.workspaces
          }
          let live =
            workspaces
            |> dict.values
            |> list.find(fn(row) {
              row.kind == store.BotWorkspace
              && row.bot_id == Some(bot_id)
              && row.deleted_at == None
            })
          case live {
            Ok(row) -> {
              process.send(
                reply,
                Ok(store.BotWorkspaceRef(
                  id: row.id,
                  root: row.root,
                  rel_path: row.rel_path,
                )),
              )
              actor.continue(State(..state, workspaces: workspaces))
            }
            Error(_) -> {
              process.send(
                reply,
                Error("bot workspace missing after insert for " <> bot_id),
              )
              actor.continue(State(..state, workspaces: workspaces))
            }
          }
        }
      }
    }

    EnsureProjectWorkspace(project_slug, root, rel_path, created_at, reply) -> {
      case dict.has_key(state.projects, project_slug) {
        False -> {
          process.send(reply, Error("unknown project " <> project_slug))
          actor.continue(state)
        }
        True -> {
          let id = "ws-project-" <> project_slug
          let ws =
            store.StoredWorkspace(
              id: id,
              kind: store.ProjectWorkspace,
              root: root,
              rel_path: rel_path,
              thread_id: None,
              bot_id: None,
              project_slug: Some(project_slug),
              created_at: created_at,
              last_used_at: None,
              deleted_at: None,
            )
          let workspaces = case insert_workspace_checked(state.workspaces, ws) {
            Ok(updated) -> updated
            Error(_) -> state.workspaces
          }
          let live =
            workspaces
            |> dict.values
            |> list.find(fn(row) {
              row.kind == store.ProjectWorkspace
              && row.project_slug == Some(project_slug)
              && row.deleted_at == None
            })
          case live {
            Ok(row) -> {
              process.send(
                reply,
                Ok(store.ProjectWorkspaceRef(
                  id: row.id,
                  root: row.root,
                  rel_path: row.rel_path,
                )),
              )
              actor.continue(State(..state, workspaces: workspaces))
            }
            Error(_) -> {
              process.send(
                reply,
                Error(
                  "project workspace missing after insert for " <> project_slug,
                ),
              )
              actor.continue(State(..state, workspaces: workspaces))
            }
          }
        }
      }
    }

    EnsureSkillWorkspace(thread_id, root, rel_path, created_at, reply) -> {
      case dict.has_key(state.threads, thread_id) {
        False -> {
          process.send(reply, Error("unknown thread " <> thread_id))
          actor.continue(state)
        }
        True -> {
          let id = "ws-skill-" <> thread_id
          let ws =
            store.StoredWorkspace(
              id: id,
              kind: store.SkillWorkspace,
              root: root,
              rel_path: rel_path,
              thread_id: Some(thread_id),
              bot_id: None,
              project_slug: None,
              created_at: created_at,
              last_used_at: None,
              deleted_at: None,
            )
          let workspaces = case insert_workspace_checked(state.workspaces, ws) {
            Ok(updated) -> updated
            Error(_) -> state.workspaces
          }
          let live =
            workspaces
            |> dict.values
            |> list.find(fn(row) {
              row.kind == store.SkillWorkspace
              && row.thread_id == Some(thread_id)
              && row.deleted_at == None
            })
          case live {
            Ok(row) -> {
              process.send(
                reply,
                Ok(store.SkillWorkspaceRef(
                  id: row.id,
                  root: row.root,
                  rel_path: row.rel_path,
                )),
              )
              actor.continue(State(..state, workspaces: workspaces))
            }
            Error(_) -> {
              process.send(
                reply,
                Error("skill workspace missing after insert for " <> thread_id),
              )
              actor.continue(State(..state, workspaces: workspaces))
            }
          }
        }
      }
    }

    ListProjects(reply) -> {
      let rows =
        state.projects
        |> dict.values
        |> list.sort(fn(a, b) {
          case
            string.compare(string.lowercase(a.name), string.lowercase(b.name))
          {
            order.Eq -> string.compare(a.slug, b.slug)
            other -> other
          }
        })
      process.send(reply, Ok(rows))
      actor.continue(state)
    }

    GetProject(slug, reply) -> {
      process.send(
        reply,
        Ok(option.from_result(dict.get(state.projects, slug))),
      )
      actor.continue(state)
    }

    InsertProject(row, reply) -> {
      let taken =
        dict.has_key(state.projects, row.slug)
        || list.contains(state.deleted_project_slugs, row.slug)
      case taken {
        True -> {
          process.send(reply, Ok(False))
          actor.continue(state)
        }
        False -> {
          process.send(reply, Ok(True))
          actor.continue(
            State(..state, projects: dict.insert(state.projects, row.slug, row)),
          )
        }
      }
    }

    UpdateProject(slug, name, brief, updated_at, reply) -> {
      case dict.get(state.projects, slug) {
        Error(_) -> {
          process.send(reply, Ok(False))
          actor.continue(state)
        }
        Ok(row) -> {
          let updated =
            project.Project(
              ..row,
              name: name,
              brief: brief,
              updated_at: updated_at,
            )
          process.send(reply, Ok(True))
          actor.continue(
            State(..state, projects: dict.insert(state.projects, slug, updated)),
          )
        }
      }
    }

    ArchiveProject(slug, now, reply) -> {
      case dict.get(state.projects, slug) {
        Error(_) -> {
          process.send(reply, Ok(False))
          actor.continue(state)
        }
        Ok(row) -> {
          let updated =
            project.Project(
              ..row,
              archived_at: case row.archived_at {
                Some(ts) -> Some(ts)
                None -> Some(now)
              },
              updated_at: now,
            )
          process.send(reply, Ok(True))
          actor.continue(
            State(..state, projects: dict.insert(state.projects, slug, updated)),
          )
        }
      }
    }

    UnarchiveProject(slug, now, reply) -> {
      case dict.get(state.projects, slug) {
        Error(_) -> {
          process.send(reply, Ok(False))
          actor.continue(state)
        }
        Ok(row) -> {
          let updated =
            project.Project(..row, archived_at: None, updated_at: now)
          process.send(reply, Ok(True))
          actor.continue(
            State(..state, projects: dict.insert(state.projects, slug, updated)),
          )
        }
      }
    }

    DeleteProject(slug, now, reply) -> {
      case dict.get(state.projects, slug) {
        Error(_) -> {
          process.send(reply, Ok(store.ProjectNotFound))
          actor.continue(state)
        }
        Ok(_) -> {
          let ref_names =
            state.schedules
            |> dict.values
            |> list.filter(fn(s) { s.project_slug == Some(slug) })
            |> list.sort(fn(a, b) {
              case
                string.compare(
                  string.lowercase(a.name),
                  string.lowercase(b.name),
                )
              {
                order.Eq -> string.compare(a.id, b.id)
                other -> other
              }
            })
            |> list.map(fn(s) { s.name })
          case ref_names {
            [_, ..] -> {
              process.send(
                reply,
                Ok(store.ProjectReferencedBySchedules(ref_names)),
              )
              actor.continue(state)
            }
            [] -> {
              // Archive + lock every thread belonging to this project (and any
              // channel subtree beneath them), detaching their workspace_id
              // (mirrors `archive_project_threads.sql`).
              let root_ids =
                state.threads
                |> dict.values
                |> list.filter_map(fn(stored) {
                  case stored.summary.meta.project_slug == Some(slug) {
                    True -> Ok(stored.summary.id)
                    False -> Error(Nil)
                  }
                })
              let affected_ids =
                root_ids
                |> list.flat_map(fn(tid) { channel_subtree(state.threads, tid) })
                |> list.unique
                |> list.sort(string.compare)
              let next_threads =
                list.fold(affected_ids, state.threads, fn(threads, sid) {
                  case dict.get(threads, sid) {
                    Ok(stored) ->
                      dict.insert(
                        threads,
                        sid,
                        Stored(
                          ..stored,
                          summary: store.StoredSummary(
                            ..stored.summary,
                            meta: thread.ThreadMeta(
                              ..stored.summary.meta,
                              archived: True,
                              pinned: False,
                              read_only: True,
                            ),
                            workspaces: None,
                          ),
                        ),
                      )
                    Error(_) -> threads
                  }
                })
              // Tombstone any live project workspace row for this slug.
              let #(next_workspaces, tombstoned) =
                dict.fold(state.workspaces, #(dict.new(), []), fn(acc, wid, ws) {
                  let #(map, list_acc) = acc
                  case
                    ws.kind == store.ProjectWorkspace
                    && ws.project_slug == Some(slug)
                    && ws.deleted_at == None
                  {
                    True -> {
                      let marked =
                        store.StoredWorkspace(
                          ..ws,
                          deleted_at: Some(now),
                          project_slug: None,
                        )
                      #(dict.insert(map, wid, marked), [
                        store.TombstonedWorkspace(
                          id: ws.id,
                          root: ws.root,
                          rel_path: ws.rel_path,
                        ),
                        ..list_acc
                      ])
                    }
                    False -> #(dict.insert(map, wid, ws), list_acc)
                  }
                })
              let sorted_tomb =
                list.sort(tombstoned, fn(a, b) { string.compare(a.id, b.id) })
              process.send(
                reply,
                Ok(
                  store.ProjectDeleted(store.DeletedProject(
                    archived_thread_ids: affected_ids,
                    tombstoned_workspaces: sorted_tomb,
                  )),
                ),
              )
              actor.continue(
                State(
                  ..state,
                  threads: next_threads,
                  projects: dict.delete(state.projects, slug),
                  deleted_project_slugs: [slug, ..state.deleted_project_slugs],
                  workspaces: next_workspaces,
                ),
              )
            }
          }
        }
      }
    }

    Events(reply) -> {
      process.send(reply, list.reverse(state.events))
      actor.continue(state)
    }

    Rows(reply) -> {
      let rows =
        state.threads
        |> dict.to_list
        |> list.map(fn(pair) { #(pair.0, pair.1.rows) })
        |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
      process.send(reply, rows)
      actor.continue(state)
    }

    Providers(reply) -> {
      let providers =
        state.providers
        |> dict.values
        |> list.sort(fn(a, b) { string.compare(a.id, b.id) })
      process.send(reply, providers)
      actor.continue(state)
    }

    ListProviders(reply) -> {
      let providers =
        state.providers
        |> dict.values
        |> list.sort(fn(a, b) { string.compare(a.id, b.id) })
      process.send(reply, Ok(providers))
      actor.continue(state)
    }

    GetProvider(id, reply) ->
      case dict.get(state.providers, id) {
        Ok(provider) -> {
          process.send(reply, Ok(provider))
          actor.continue(state)
        }
        Error(_) -> {
          process.send(reply, Error("no stored provider " <> id))
          actor.continue(state)
        }
      }

    InsertProvider(provider, reply) ->
      // provider_pkey + provider_name_key, like the schema's constraints.
      case
        dict.has_key(state.providers, provider.id),
        list.any(dict.values(state.providers), fn(existing) {
          existing.name == provider.name
        })
      {
        True, _ -> {
          process.send(reply, Error("provider " <> provider.id <> " exists"))
          actor.continue(state)
        }
        False, True -> {
          process.send(
            reply,
            Error("provider name " <> provider.name <> " exists"),
          )
          actor.continue(state)
        }
        False, False -> {
          // insert_provider.sql writes created_at and updated_at from the
          // same $8 timestamp.
          let stored =
            store.StoredProvider(..provider, updated_at: provider.created_at)
          process.send(reply, Ok(Nil))
          actor.continue(
            State(
              ..state,
              providers: dict.insert(state.providers, provider.id, stored),
              events: [EvInsertProvider(provider.id), ..state.events],
            ),
          )
        }
      }

    UpdateProvider(provider, replace_key, reply) ->
      case dict.get(state.providers, provider.id) {
        // Like the SQL `update ... where id = $1`: a missing row is a
        // silent no-op, not an error.
        Error(_) -> {
          process.send(reply, Ok(Nil))
          actor.continue(state)
        }
        Ok(stored) -> {
          // provider_name_key: renaming onto another provider's name is
          // refused, like the schema's UNIQUE constraint — no state
          // change, no event.
          case
            list.any(dict.values(state.providers), fn(existing) {
              existing.id != provider.id && existing.name == provider.name
            })
          {
            True -> {
              process.send(
                reply,
                Error("provider name " <> provider.name <> " exists"),
              )
              actor.continue(state)
            }
            False -> {
              // update_provider.sql's SET list is name / base_url /
              // the gated key fields / enabled, with `updated_at =
              // now()` server-side: created_at and dialect stay from
              // the stored row. The mock mirrors that exactly, so
              // identical updates produce identical metadata through
              // either implementation.
              let updated =
                store.StoredProvider(
                  ..provider,
                  created_at: stored.created_at,
                  dialect: stored.dialect,
                  updated_at: timing.wall_now_s(),
                  api_key_encrypted: case replace_key {
                    True -> provider.api_key_encrypted
                    False -> stored.api_key_encrypted
                  },
                  key_version: case replace_key {
                    True -> provider.key_version
                    False -> stored.key_version
                  },
                )
              process.send(reply, Ok(Nil))
              actor.continue(
                State(
                  ..state,
                  providers: dict.insert(state.providers, provider.id, updated),
                  events: [EvUpdateProvider(provider.id), ..state.events],
                ),
              )
            }
          }
        }
      }

    CountThreadsForProvider(id, reply) -> {
      let count =
        state.threads
        |> dict.values
        |> list.filter(fn(stored) { stored.summary.provider_id == id })
        |> list.length
      process.send(reply, Ok(count))
      actor.continue(state)
    }

    DeleteProvider(id, reply) -> {
      // ON DELETE RESTRICT: the FK refuses while any thread OR bot pins
      // the provider (the counts are the registry's friendly 409
      // pre-check's halves).
      let referenced =
        state.threads
        |> dict.values
        |> list.any(fn(stored) { stored.summary.provider_id == id })
        || {
          state.bots
          |> dict.values
          |> list.any(fn(bot) { bot.provider_id == id })
        }
      case dict.has_key(state.providers, id), referenced {
        False, _ -> {
          process.send(reply, Ok(Nil))
          actor.continue(state)
        }
        True, True -> {
          process.send(
            reply,
            Error("provider " <> id <> " still pinned by threads"),
          )
          actor.continue(state)
        }
        True, False -> {
          process.send(reply, Ok(Nil))
          actor.continue(
            State(..state, providers: dict.delete(state.providers, id), events: [
              EvDeleteProvider(id),
              ..state.events
            ]),
          )
        }
      }
    }

    // ---- bot rows (docs/plans/completed/bots.md, Phase 1) ----
    ListBots(reply) -> {
      let bots =
        state.bots
        |> dict.values
        |> list.sort(fn(a, b) { string.compare(a.id, b.id) })
      process.send(reply, Ok(bots))
      actor.continue(state)
    }

    GetBot(id, reply) ->
      case dict.get(state.bots, id) {
        Ok(bot) -> {
          process.send(reply, Ok(bot))
          actor.continue(state)
        }
        Error(_) -> {
          process.send(reply, Error("no stored bot " <> id))
          actor.continue(state)
        }
      }

    InsertBot(bot, reply) ->
      // bot_pkey + bot_name, like the schema's constraints (bot_name is the
      // functional lower(name) index — CI-unique, #127); and the provider
      // FK (RESTRICT — a bot cannot outlive its provider).
      case
        dict.has_key(state.bots, bot.id),
        list.any(dict.values(state.bots), fn(existing) {
          string.lowercase(existing.name) == string.lowercase(bot.name)
        }),
        dict.has_key(state.providers, bot.provider_id),
        case bot.context_window {
          None -> True
          Some(n) -> n >= bot.min_context_window
        }
      {
        True, _, _, _ -> {
          process.send(reply, Error("bot " <> bot.id <> " exists"))
          actor.continue(state)
        }
        False, True, _, _ -> {
          process.send(reply, Error("bot name " <> bot.name <> " exists"))
          actor.continue(state)
        }
        False, False, False, _ -> {
          process.send(reply, Error("unknown provider " <> bot.provider_id))
          actor.continue(state)
        }
        False, False, True, False -> {
          process.send(reply, Error("bot.context_window check violation"))
          actor.continue(state)
        }
        False, False, True, True ->
          case validate_bot_skills_fk(bot.skill_ids, state.skills) {
            Error(err) -> {
              process.send(reply, Error(err))
              actor.continue(state)
            }
            Ok(Nil) -> {
              // insert_bot.sql writes created_at and updated_at from the same
              // $9 timestamp.
              let stored = bot.Bot(..bot, updated_at: bot.created_at)
              process.send(reply, Ok(Nil))
              actor.continue(
                State(
                  ..state,
                  bots: dict.insert(state.bots, bot.id, stored),
                  events: [EvInsertBot(bot.id), ..state.events],
                ),
              )
            }
          }
      }

    UpdateBot(bot, reply) ->
      case dict.get(state.bots, bot.id) {
        // Like the SQL `update ... where id = $1`: a missing row is a
        // silent no-op, not an error.
        Error(_) -> {
          process.send(reply, Ok(Nil))
          actor.continue(state)
        }
        Ok(stored) ->
          // bot_name: renaming onto another bot's name is refused, like
          // the schema's lower(name) UNIQUE index (#127) — case-
          // insensitive, no state change, no event.
          // The provider FK applies to the moved provider too.
          case
            list.any(dict.values(state.bots), fn(existing) {
              existing.id != bot.id
              && string.lowercase(existing.name) == string.lowercase(bot.name)
            }),
            dict.has_key(state.providers, bot.provider_id),
            case bot.context_window {
              None -> True
              Some(n) -> n >= bot.min_context_window
            }
          {
            True, _, _ -> {
              process.send(reply, Error("bot name " <> bot.name <> " exists"))
              actor.continue(state)
            }
            False, False, _ -> {
              process.send(reply, Error("unknown provider " <> bot.provider_id))
              actor.continue(state)
            }
            False, True, False -> {
              process.send(reply, Error("bot.context_window check violation"))
              actor.continue(state)
            }
            False, True, True ->
              case validate_bot_skills_fk(bot.skill_ids, state.skills) {
                Error(err) -> {
                  process.send(reply, Error(err))
                  actor.continue(state)
                }
                Ok(Nil) -> {
                  // Mirrors update_bot.sql: created_at stays from the stored
                  // row, and updated_at is server-side now().
                  let updated =
                    bot.Bot(
                      ..bot,
                      created_at: stored.created_at,
                      updated_at: timing.wall_now_s(),
                    )
                  process.send(reply, Ok(Nil))
                  actor.continue(
                    State(
                      ..state,
                      bots: dict.insert(state.bots, bot.id, updated),
                      events: [EvUpdateBot(bot.id), ..state.events],
                    ),
                  )
                }
              }
          }
      }

    DeleteBot(id, reply) -> {
      // ON DELETE SET NULL on thread.bot_id: provenance disappears, the
      // threads keep their frozen columns — mirrored as a metadata
      // scrub over the stored summaries.
      // Matches tombstone_bot_workspaces.sql + delete_bot.sql: any live
      // shared bot workspace owned by this bot with zero referencing threads
      // is tombstoned (bot_id = NULL, deleted_at = now()); any still-referenced
      // bot workspace stays live with bot_id = NULL so the last referencing
      // thread's delete tombstones it.
      case dict.has_key(state.bots, id) {
        False -> {
          process.send(reply, Ok([]))
          actor.continue(state)
        }
        True -> {
          let referenced =
            state.schedules
            |> dict.values
            |> list.any(fn(s) { s.bot_id == id })
          case referenced {
            True -> {
              process.send(
                reply,
                Error(
                  "foreign key violation: bot "
                  <> id
                  <> " is referenced by schedule(s)",
                ),
              )
              actor.continue(state)
            }
            False -> {
              let now = timing.wall_now_s()
              let threads =
                dict.fold(state.threads, dict.new(), fn(acc, thread_id, stored) {
                  let updated = case stored.summary.meta.bot_id {
                    Some(bot_id) if bot_id == id ->
                      Stored(
                        ..stored,
                        summary: store.StoredSummary(
                          ..stored.summary,
                          meta: thread.ThreadMeta(
                            ..stored.summary.meta,
                            bot_id: None,
                          ),
                        ),
                      )
                    _ -> stored
                  }
                  dict.insert(acc, thread_id, updated)
                })
              let #(workspaces, tombstoned) =
                dict.fold(state.workspaces, #(dict.new(), []), fn(acc, wid, ws) {
                  let #(map, list_acc) = acc
                  case ws.bot_id {
                    Some(bot_id) if bot_id == id -> {
                      let referenced =
                        state.threads
                        |> dict.values
                        |> list.any(fn(stored) {
                          case stored.summary.workspaces {
                            Some(tw) -> tw.workspace_id == wid
                            None -> False
                          }
                        })
                      case
                        ws.kind == store.BotWorkspace
                        && ws.deleted_at == None
                        && !referenced
                      {
                        True -> #(
                          dict.insert(
                            map,
                            wid,
                            store.StoredWorkspace(
                              ..ws,
                              bot_id: None,
                              deleted_at: Some(now),
                            ),
                          ),
                          [
                            store.TombstonedWorkspace(
                              id: ws.id,
                              root: ws.root,
                              rel_path: ws.rel_path,
                            ),
                            ..list_acc
                          ],
                        )
                        False -> #(
                          dict.insert(
                            map,
                            wid,
                            store.StoredWorkspace(..ws, bot_id: None),
                          ),
                          list_acc,
                        )
                      }
                    }
                    _ -> #(dict.insert(map, wid, ws), list_acc)
                  }
                })
              let sorted =
                list.sort(tombstoned, fn(a, b) { string.compare(a.id, b.id) })
              process.send(reply, Ok(sorted))
              actor.continue(
                State(
                  ..state,
                  threads: threads,
                  workspaces: workspaces,
                  bots: dict.delete(state.bots, id),
                  events: [EvDeleteBot(id), ..state.events],
                ),
              )
            }
          }
        }
      }
    }

    CountBotsForProvider(id, reply) -> {
      let count =
        state.bots
        |> dict.values
        |> list.filter(fn(bot) { bot.provider_id == id })
        |> list.length
      process.send(reply, Ok(count))
      actor.continue(state)
    }

    // ---- node rows (docs/plans/completed/environments.md, Phase 2b) ----
    ListNodes(reply) -> {
      let nodes =
        state.nodes
        |> dict.values
        |> list.sort(fn(a, b) { string.compare(a.id, b.id) })
      process.send(reply, Ok(nodes))
      actor.continue(state)
    }

    GetThreadNode(thread_id, name, reply) -> {
      let found =
        state.nodes
        |> dict.values
        |> list.find(fn(node) {
          node.name == name && node.thread_id == thread_id
        })
      case found {
        Ok(node) -> {
          process.send(reply, Ok(node))
          actor.continue(state)
        }
        Error(_) -> {
          process.send(
            reply,
            Error("no stored node " <> name <> " in thread " <> thread_id),
          )
          actor.continue(state)
        }
      }
    }

    InsertNode(node, reply) ->
      // node_pkey + node_thread_name, like the schema's constraints.
      // Names are unique PER THREAD (environments 2b-2): the same name
      // under a different thread is a DIFFERENT node.
      // node_thread_id_fkey: a node must reference a stored thread
      // (the insert-time half; CASCADE is the delete-time half).
      case
        dict.has_key(state.nodes, node.id),
        list.any(dict.values(state.nodes), fn(existing) {
          existing.name == node.name && existing.thread_id == node.thread_id
        }),
        dict.has_key(state.threads, node.thread_id)
      {
        True, _, _ -> {
          process.send(reply, Error("node " <> node.id <> " exists"))
          actor.continue(state)
        }
        False, True, _ -> {
          process.send(reply, Error("node name " <> node.name <> " exists"))
          actor.continue(state)
        }
        False, False, False -> {
          process.send(reply, Error("unknown thread " <> node.thread_id))
          actor.continue(state)
        }
        False, False, True -> {
          process.send(reply, Ok(Nil))
          actor.continue(
            State(
              ..state,
              nodes: dict.insert(state.nodes, node.id, node),
              events: [EvInsertNode(node.id), ..state.events],
            ),
          )
        }
      }

    TouchNode(id, reply) ->
      case dict.get(state.nodes, id) {
        // Like the SQL `update ... where id = $1`: a missing row is a
        // silent no-op, not an error.
        Error(_) -> {
          process.send(reply, Ok(Nil))
          actor.continue(state)
        }
        Ok(node) -> {
          let stamped =
            node.Node(..node, last_seen_at: Some(timing.wall_now_s()))
          process.send(reply, Ok(Nil))
          actor.continue(
            State(
              ..state,
              nodes: dict.insert(state.nodes, id, stamped),
              events: [EvTouchNode(id), ..state.events],
            ),
          )
        }
      }

    DeleteNode(id, reply) -> {
      case dict.has_key(state.nodes, id) {
        False -> {
          process.send(reply, Ok(Nil))
          actor.continue(state)
        }
        True -> {
          process.send(reply, Ok(Nil))
          actor.continue(
            State(..state, nodes: dict.delete(state.nodes, id), events: [
              EvDeleteNode(id),
              ..state.events
            ]),
          )
        }
      }
    }

    Nodes(reply) -> {
      let nodes =
        state.nodes
        |> dict.values
        |> list.sort(fn(a, b) { string.compare(a.id, b.id) })
      process.send(reply, nodes)
      actor.continue(state)
    }

    // ---- node pairing grants (docs/plans/tui-pairing.md, Phase A) ----
    ListNodeGrants(reply) -> {
      let grants =
        state.grants
        |> dict.values
        |> list.sort(fn(a, b) { string.compare(a.id, b.id) })
      process.send(reply, Ok(grants))
      actor.continue(state)
    }

    InsertNodeGrant(grant, reply) -> {
      // node_grant_pkey, like the schema's constraint. Codes are
      // 256-bit random — no unique hash index to model.
      // node_grant_thread_id_fkey: a pinned grant must reference a
      // stored thread (the insert-time half; CASCADE is the
      // delete-time half, mirrored by DeleteThread below — the
      // thread_provider/bot/parent checks above are the precedent).
      let thread_ok = case grant.thread_id {
        option.None -> True
        option.Some(tid) -> dict.has_key(state.threads, tid)
      }
      case dict.has_key(state.grants, grant.id), thread_ok {
        True, _ -> {
          process.send(reply, Error("node grant " <> grant.id <> " exists"))
          actor.continue(state)
        }
        False, False -> {
          let assert option.Some(tid) = grant.thread_id
          process.send(reply, Error("unknown thread " <> tid))
          actor.continue(state)
        }
        False, True -> {
          process.send(reply, Ok(Nil))
          actor.continue(
            State(
              ..state,
              grants: dict.insert(state.grants, grant.id, grant),
              events: [EvInsertNodeGrant(grant.id), ..state.events],
            ),
          )
        }
      }
    }

    TouchNodeGrant(id, reply) ->
      // Like the SQL `update ... where id = $1`: a missing row is a
      // silent no-op, and use_count is server-side increment (no lost
      // counts under concurrency).
      case dict.get(state.grants, id) {
        Error(_) -> {
          process.send(reply, Ok(Nil))
          actor.continue(state)
        }
        Ok(grant) -> {
          let stamped =
            node.Grant(
              ..grant,
              use_count: grant.use_count + 1,
              last_used_at: Some(timing.wall_now_s()),
            )
          process.send(reply, Ok(Nil))
          actor.continue(
            State(
              ..state,
              grants: dict.insert(state.grants, id, stamped),
              events: [EvTouchNodeGrant(id), ..state.events],
            ),
          )
        }
      }

    DeleteNodeGrant(id, reply) -> {
      case dict.has_key(state.grants, id) {
        False -> {
          process.send(reply, Ok(Nil))
          actor.continue(state)
        }
        True -> {
          process.send(reply, Ok(Nil))
          actor.continue(
            State(..state, grants: dict.delete(state.grants, id), events: [
              EvDeleteNodeGrant(id),
              ..state.events
            ]),
          )
        }
      }
    }

    DeleteExpiredNodeGrants(reply) -> {
      // The boot sweep's semantics: `expires_at < now()` deletes,
      // an exactly-now expiry survives (the SQL's strict <).
      let now = timing.wall_now_s()
      let #(kept, expired) =
        list.partition(dict.values(state.grants), fn(grant) {
          grant.expires_at >= now
        })
      let expired_ids = list.map(expired, fn(grant) { grant.id })
      process.send(reply, Ok(Nil))
      actor.continue(
        State(
          ..state,
          grants: list.fold(kept, dict.new(), fn(acc, grant) {
            dict.insert(acc, grant.id, grant)
          }),
          events: list.append(
            list.map(expired_ids, EvDeleteNodeGrant),
            state.events,
          ),
        ),
      )
    }

    DeleteIdleNodes(days, reply) -> {
      // The boot sweep's SQL semantics: `coalesce(last_seen_at,
      // created_at) < now - days`, one day = 86400 epoch seconds. The
      // swept NAMES ride the reply (the boot log names them).
      let now = timing.wall_now_s()
      let cutoff = now - days * 86_400
      let #(kept, swept) =
        state.nodes
        |> dict.values
        |> list.partition(fn(node_) {
          option.unwrap(node_.last_seen_at, node_.created_at) >= cutoff
        })
      let swept_names = list.map(swept, fn(node_) { node_.name })
      process.send(reply, Ok(swept_names))
      actor.continue(
        State(
          ..state,
          nodes: list.fold(kept, dict.new(), fn(acc, node_) {
            dict.insert(acc, node_.id, node_)
          }),
          events: [EvDeleteIdleNodes(days), ..state.events],
        ),
      )
    }

    // ---- plugin rows (docs/plans/completed/plugin-config.md, Phase 1) ----
    ListPlugins(reply) -> {
      let plugins =
        state.plugins
        |> dict.values
        |> list.sort(fn(a, b) { string.compare(a.name, b.name) })
      process.send(reply, Ok(plugins))
      actor.continue(state)
    }

    UpsertPlugin(plugin, reply) -> {
      let stored = case dict.get(state.plugins, plugin.name) {
        Error(_) -> store.StoredPlugin(..plugin, updated_at: plugin.created_at)
        Ok(existing) ->
          store.StoredPlugin(
            ..plugin,
            created_at: existing.created_at,
            updated_at: timing.wall_now_s(),
          )
      }
      process.send(reply, Ok(Nil))
      actor.continue(
        State(
          ..state,
          plugins: dict.insert(state.plugins, plugin.name, stored),
          events: [EvUpsertPlugin(plugin.name), ..state.events],
        ),
      )
    }

    Plugins(reply) -> {
      let plugins =
        state.plugins
        |> dict.values
        |> list.sort(fn(a, b) { string.compare(a.name, b.name) })
      process.send(reply, plugins)
      actor.continue(state)
    }

    // ---- mcp_server rows (docs/plans/completed/plugin-config.md, Phase 4) ----
    ListMcpServers(reply) -> {
      let servers =
        state.mcp_servers
        |> dict.values
        |> list.sort(fn(a, b) { string.compare(a.name, b.name) })
      process.send(reply, Ok(servers))
      actor.continue(state)
    }

    UpsertMcpServer(server, reply) -> {
      // Mirror Postgres's `mcp_server_transport_columns_check` so offline tests
      // catch transport/column mismatches before hitting a live database.
      let valid = case server.transport, server.auth_mode {
        "stdio", "headers" ->
          case server.command, server.url, server.headers_encrypted {
            Some(cmd), None, None if cmd != "" -> Ok(Nil)
            _, _, _ ->
              Error(
                "mcp_server_transport_columns_check violated: stdio requires non-empty command and NULL url/headers_encrypted",
              )
          }
        "stdio", "oauth" ->
          Error(
            "mcp_server_auth_mode_transport_check violated: stdio requires auth_mode = 'headers'",
          )
        "http", "headers" | "http", "oauth" ->
          case server.url, server.command, server.env_encrypted {
            Some(u), None, None if u != "" -> Ok(Nil)
            _, _, _ ->
              Error(
                "mcp_server_transport_columns_check violated: http requires non-empty url and NULL command/env_encrypted",
              )
          }
        "stdio", other | "http", other ->
          Error("mcp_server_auth_mode_check violated: " <> other)
        other, _ -> Error("mcp_server_transport_check violated: " <> other)
      }
      case valid {
        Error(err) -> {
          process.send(reply, Error(err))
          actor.continue(state)
        }
        Ok(Nil) -> {
          let stored = case dict.get(state.mcp_servers, server.name) {
            Error(_) ->
              store.StoredMcpServer(..server, updated_at: server.created_at)
            Ok(existing) ->
              store.StoredMcpServer(
                ..server,
                created_at: existing.created_at,
                updated_at: timing.wall_now_s(),
              )
          }
          process.send(reply, Ok(Nil))
          actor.continue(
            State(
              ..state,
              mcp_servers: dict.insert(state.mcp_servers, server.name, stored),
              events: [EvUpsertMcpServer(server.name), ..state.events],
            ),
          )
        }
      }
    }

    DeleteMcpServer(name, reply) -> {
      process.send(reply, Ok(Nil))
      actor.continue(
        State(
          ..state,
          mcp_servers: dict.delete(state.mcp_servers, name),
          mcp_server_oauth: dict.delete(state.mcp_server_oauth, name),
          events: [EvDeleteMcpServer(name), ..state.events],
        ),
      )
    }

    // ---- mcp_server_oauth rows (docs/plans/mcp-oauth.md, Phase 1) ----
    GetMcpServerOAuth(name, reply) -> {
      let found = case dict.get(state.mcp_server_oauth, name) {
        Ok(row) -> Some(row)
        Error(_) -> None
      }
      process.send(reply, Ok(found))
      actor.continue(state)
    }

    UpsertMcpServerOAuth(oauth, reply) -> {
      case dict.has_key(state.mcp_servers, oauth.mcp_server_name) {
        False -> {
          process.send(
            reply,
            Error(
              "mcp_server_oauth_mcp_server_name_fkey violated: unknown mcp_server "
              <> oauth.mcp_server_name,
            ),
          )
          actor.continue(state)
        }
        True -> {
          let non_empty_str = fn(v) {
            case v {
              Some("") -> None
              other -> other
            }
          }
          let non_empty_bytes = fn(v) {
            case v {
              Some(<<>>) -> None
              other -> other
            }
          }
          let non_zero_epoch = fn(v) {
            case v {
              Some(0) -> None
              other -> other
            }
          }
          let normalized =
            store.StoredMcpServerOAuth(
              mcp_server_name: oauth.mcp_server_name,
              client_id: non_empty_str(oauth.client_id),
              authorization_endpoint: non_empty_str(
                oauth.authorization_endpoint,
              ),
              token_endpoint: non_empty_str(oauth.token_endpoint),
              scopes: oauth.scopes,
              secrets_encrypted: non_empty_bytes(oauth.secrets_encrypted),
              token_expires_at: non_zero_epoch(oauth.token_expires_at),
              key_version: oauth.key_version,
              updated_at: oauth.updated_at,
            )
          process.send(reply, Ok(Nil))
          actor.continue(
            State(
              ..state,
              mcp_server_oauth: dict.insert(
                state.mcp_server_oauth,
                oauth.mcp_server_name,
                normalized,
              ),
              events: [
                EvUpsertMcpServerOAuth(oauth.mcp_server_name),
                ..state.events
              ],
            ),
          )
        }
      }
    }

    DeleteMcpServerOAuth(name, reply) -> {
      process.send(reply, Ok(Nil))
      actor.continue(
        State(
          ..state,
          mcp_server_oauth: dict.delete(state.mcp_server_oauth, name),
          events: [EvDeleteMcpServerOAuth(name), ..state.events],
        ),
      )
    }

    McpServers(reply) -> {
      let servers =
        state.mcp_servers
        |> dict.values
        |> list.sort(fn(a, b) { string.compare(a.name, b.name) })
      process.send(reply, servers)
      actor.continue(state)
    }

    // ---- account & session rows (docs/plans/completed/auth.md, Phase 1) ----
    CountAccounts(reply) -> {
      process.send(reply, Ok(dict.size(state.accounts)))
      actor.continue(state)
    }

    ListAccounts(reply) -> {
      process.send(reply, Ok(sorted_accounts(state.accounts)))
      actor.continue(state)
    }

    GetAccount(id, reply) -> {
      let found = case dict.get(state.accounts, id) {
        Ok(acct) -> Some(acct)
        Error(_) -> None
      }
      process.send(reply, Ok(found))
      actor.continue(state)
    }

    GetAccountByUsername(username, reply) -> {
      let target = string.lowercase(username)
      let found =
        state.accounts
        |> dict.values
        |> list.find(fn(acct) { string.lowercase(acct.username) == target })
      case found {
        Ok(acct) -> process.send(reply, Ok(Some(acct)))
        Error(_) -> process.send(reply, Ok(None))
      }
      actor.continue(state)
    }

    InsertInitialAdmin(account, reply) ->
      case dict.size(state.accounts) == 0 {
        False -> {
          process.send(reply, Ok(False))
          actor.continue(state)
        }
        True -> {
          let stored =
            auth.Account(
              ..account,
              role: auth.Admin,
              disabled_at: None,
              updated_at: account.created_at,
            )
          process.send(reply, Ok(True))
          actor.continue(
            State(
              ..state,
              accounts: dict.insert(state.accounts, stored.id, stored),
              events: [EvInsertAccount(stored.id), ..state.events],
            ),
          )
        }
      }

    InsertAccount(account, reply) -> {
      let lower_name = string.lowercase(account.username)
      let dup_name =
        state.accounts
        |> dict.values
        |> list.any(fn(existing) {
          string.lowercase(existing.username) == lower_name
        })
      case dict.has_key(state.accounts, account.id), dup_name {
        True, _ -> {
          process.send(reply, Error("duplicate account id " <> account.id))
          actor.continue(state)
        }
        _, True -> {
          process.send(
            reply,
            Error("username " <> account.username <> " already exists"),
          )
          actor.continue(state)
        }
        False, False -> {
          let stored = auth.Account(..account, updated_at: account.created_at)
          process.send(reply, Ok(Nil))
          actor.continue(
            State(
              ..state,
              accounts: dict.insert(state.accounts, stored.id, stored),
              events: [EvInsertAccount(stored.id), ..state.events],
            ),
          )
        }
      }
    }

    UpdateAccountRole(id, role, updated_at, reply) ->
      case dict.get(state.accounts, id) {
        Error(_) -> {
          process.send(reply, Ok(False))
          actor.continue(state)
        }
        Ok(acct) -> {
          let allowed =
            role == auth.Admin
            || acct.role != auth.Admin
            || acct.disabled_at != None
            || has_other_active_admin(state.accounts, id)
          case allowed {
            False -> {
              process.send(reply, Ok(False))
              actor.continue(state)
            }
            True -> {
              let updated =
                auth.Account(..acct, role: role, updated_at: updated_at)
              process.send(reply, Ok(True))
              actor.continue(
                State(
                  ..state,
                  accounts: dict.insert(state.accounts, id, updated),
                  events: [EvUpdateAccountRole(id, role), ..state.events],
                ),
              )
            }
          }
        }
      }

    DisableAccount(id, disabled_at, reply) ->
      case dict.get(state.accounts, id) {
        Error(_) -> {
          process.send(reply, Ok(False))
          actor.continue(state)
        }
        Ok(acct) -> {
          let allowed =
            acct.role != auth.Admin
            || acct.disabled_at != None
            || has_other_active_admin(state.accounts, id)
          case allowed {
            False -> {
              process.send(reply, Ok(False))
              actor.continue(state)
            }
            True -> {
              let updated =
                auth.Account(
                  ..acct,
                  disabled_at: Some(disabled_at),
                  updated_at: disabled_at,
                )
              let sessions =
                dict.filter(state.sessions, fn(_k, s) { s.account_id != id })
              process.send(reply, Ok(True))
              actor.continue(
                State(
                  ..state,
                  accounts: dict.insert(state.accounts, id, updated),
                  sessions: sessions,
                  events: [EvDisableAccount(id), ..state.events],
                ),
              )
            }
          }
        }
      }

    EnableAccount(id, updated_at, reply) ->
      case dict.get(state.accounts, id) {
        Error(_) -> {
          process.send(reply, Ok(False))
          actor.continue(state)
        }
        Ok(acct) -> {
          let updated =
            auth.Account(..acct, disabled_at: None, updated_at: updated_at)
          process.send(reply, Ok(True))
          actor.continue(
            State(
              ..state,
              accounts: dict.insert(state.accounts, id, updated),
              events: [EvEnableAccount(id), ..state.events],
            ),
          )
        }
      }

    UpdateAccountPassword(id, password_hash, updated_at, reply) ->
      case dict.get(state.accounts, id) {
        Error(_) -> {
          process.send(reply, Ok(False))
          actor.continue(state)
        }
        Ok(acct) -> {
          let updated =
            auth.Account(
              ..acct,
              password_hash: password_hash,
              updated_at: updated_at,
            )
          process.send(reply, Ok(True))
          actor.continue(
            State(
              ..state,
              accounts: dict.insert(state.accounts, id, updated),
              events: [EvUpdateAccountPassword(id), ..state.events],
            ),
          )
        }
      }

    DeleteAccount(id, reply) ->
      case dict.get(state.accounts, id) {
        Error(_) -> {
          process.send(reply, Ok(False))
          actor.continue(state)
        }
        Ok(acct) -> {
          let allowed =
            acct.role != auth.Admin
            || acct.disabled_at != None
            || has_other_active_admin(state.accounts, id)
          case allowed {
            False -> {
              process.send(reply, Ok(False))
              actor.continue(state)
            }
            True -> {
              let sessions =
                dict.filter(state.sessions, fn(_k, s) { s.account_id != id })
              let api_keys =
                dict.filter(state.api_keys, fn(_k, k) { k.account_id != id })
              process.send(reply, Ok(True))
              actor.continue(
                State(
                  ..state,
                  accounts: dict.delete(state.accounts, id),
                  sessions: sessions,
                  api_keys: api_keys,
                  events: [EvDeleteAccount(id), ..state.events],
                ),
              )
            }
          }
        }
      }

    InsertAccountSession(session, reply) -> {
      let dup_token =
        state.sessions
        |> dict.values
        |> list.any(fn(s) { s.token_hash == session.token_hash })
      case
        dict.has_key(state.sessions, session.id),
        dup_token,
        dict.has_key(state.accounts, session.account_id)
      {
        True, _, _ -> {
          process.send(reply, Error("duplicate session id " <> session.id))
          actor.continue(state)
        }
        _, True, _ -> {
          process.send(reply, Error("duplicate session token_hash"))
          actor.continue(state)
        }
        _, _, False -> {
          process.send(reply, Error("unknown account " <> session.account_id))
          actor.continue(state)
        }
        False, False, True -> {
          process.send(reply, Ok(Nil))
          actor.continue(
            State(
              ..state,
              sessions: dict.insert(state.sessions, session.id, session),
              events: [EvInsertAccountSession(session.id), ..state.events],
            ),
          )
        }
      }
    }

    GetAccountSessionByTokenHash(token_hash, reply) -> {
      let found =
        state.sessions
        |> dict.values
        |> list.find(fn(s) { s.token_hash == token_hash })
      case found {
        Error(_) -> process.send(reply, Ok(None))
        Ok(session) ->
          case dict.get(state.accounts, session.account_id) {
            Ok(account) ->
              process.send(
                reply,
                Ok(
                  Some(auth.ResolvedSession(session: session, account: account)),
                ),
              )
            Error(_) -> process.send(reply, Ok(None))
          }
      }
      actor.continue(state)
    }

    TouchAccountSession(id, last_seen_at, reply) -> {
      let sessions = case dict.get(state.sessions, id) {
        Ok(s) ->
          dict.insert(
            state.sessions,
            id,
            auth.AccountSession(..s, last_seen_at: last_seen_at),
          )
        Error(_) -> state.sessions
      }
      process.send(reply, Ok(Nil))
      actor.continue(State(..state, sessions: sessions))
    }

    DeleteAccountSession(id, reply) -> {
      process.send(reply, Ok(Nil))
      actor.continue(
        State(..state, sessions: dict.delete(state.sessions, id), events: [
          EvDeleteAccountSession(id),
          ..state.events
        ]),
      )
    }

    DeleteAccountSessionByTokenHash(token_hash, reply) -> {
      let sessions =
        dict.filter(state.sessions, fn(_k, s) { s.token_hash != token_hash })
      process.send(reply, Ok(Nil))
      actor.continue(State(..state, sessions: sessions))
    }

    DeleteAccountSessionsForAccount(account_id, reply) -> {
      let sessions =
        dict.filter(state.sessions, fn(_k, s) { s.account_id != account_id })
      process.send(reply, Ok(Nil))
      actor.continue(State(..state, sessions: sessions))
    }

    DeleteOtherAccountSessions(account_id, keep_session_id, reply) -> {
      let sessions =
        dict.filter(state.sessions, fn(_k, s) {
          s.account_id != account_id || s.id == keep_session_id
        })
      process.send(reply, Ok(Nil))
      actor.continue(State(..state, sessions: sessions))
    }

    DeleteExpiredAccountSessions(now_s, reply) -> {
      let sessions =
        dict.filter(state.sessions, fn(_k, s) { s.expires_at > now_s })
      process.send(reply, Ok(Nil))
      actor.continue(State(..state, sessions: sessions))
    }

    // ---- api_key rows (docs/plans/completed/auth.md, Phase 2) ----
    ListApiKeysForAccount(account_id, reply) -> {
      let keys =
        state.api_keys
        |> dict.values
        |> list.filter(fn(k) { k.account_id == account_id })
        |> sorted_api_keys
      process.send(reply, Ok(keys))
      actor.continue(state)
    }

    ListAllApiKeys(reply) -> {
      let keys = state.api_keys |> dict.values |> sorted_api_keys
      process.send(reply, Ok(keys))
      actor.continue(state)
    }

    InsertApiKey(key, reply) -> {
      let dup_token =
        state.api_keys
        |> dict.values
        |> list.any(fn(k) { k.token_hash == key.token_hash })
      case
        dict.has_key(state.api_keys, key.id),
        dup_token,
        dict.has_key(state.accounts, key.account_id)
      {
        True, _, _ -> {
          process.send(reply, Error("duplicate api_key id " <> key.id))
          actor.continue(state)
        }
        _, True, _ -> {
          process.send(reply, Error("duplicate api_key token_hash"))
          actor.continue(state)
        }
        _, _, False -> {
          process.send(reply, Error("unknown account " <> key.account_id))
          actor.continue(state)
        }
        False, False, True -> {
          process.send(reply, Ok(Nil))
          actor.continue(
            State(..state, api_keys: dict.insert(state.api_keys, key.id, key)),
          )
        }
      }
    }

    GetApiKeyByTokenHash(token_hash, reply) -> {
      let found =
        state.api_keys
        |> dict.values
        |> list.find(fn(k) { k.token_hash == token_hash })
      case found {
        Error(_) -> process.send(reply, Ok(None))
        Ok(key) ->
          case dict.get(state.accounts, key.account_id) {
            Ok(account) ->
              process.send(
                reply,
                Ok(Some(auth.ResolvedApiKey(key: key, account: account))),
              )
            Error(_) -> process.send(reply, Ok(None))
          }
      }
      actor.continue(state)
    }

    TouchApiKey(id, last_used_at, reply) -> {
      let api_keys = case dict.get(state.api_keys, id) {
        Ok(k) -> {
          let next_ts = case k.last_used_at {
            Some(prev) if prev > last_used_at -> prev
            _ -> last_used_at
          }
          dict.insert(
            state.api_keys,
            id,
            auth.ApiKeyRecord(..k, last_used_at: Some(next_ts)),
          )
        }
        Error(_) -> state.api_keys
      }
      process.send(reply, Ok(Nil))
      actor.continue(State(..state, api_keys: api_keys))
    }

    DeleteApiKey(id, reply) ->
      case dict.has_key(state.api_keys, id) {
        False -> {
          process.send(reply, Ok(False))
          actor.continue(state)
        }
        True -> {
          process.send(reply, Ok(True))
          actor.continue(
            State(..state, api_keys: dict.delete(state.api_keys, id)),
          )
        }
      }

    DeleteApiKeyForAccount(id, account_id, reply) ->
      case dict.get(state.api_keys, id) {
        Ok(k) if k.account_id == account_id -> {
          process.send(reply, Ok(True))
          actor.continue(
            State(..state, api_keys: dict.delete(state.api_keys, id)),
          )
        }
        _ -> {
          process.send(reply, Ok(False))
          actor.continue(state)
        }
      }

    // ---- skill rows (`docs/plans/skills.md`, Phase 1) ----
    ListSkills(reply) -> {
      let skills =
        state.skills
        |> dict.values
        |> list.map(fn(s) {
          skill.StoredSkill(
            ..s,
            bot_count: count_bots_for_db_skill(state.bots, s.id),
          )
        })
        |> list.sort(fn(a, b) {
          case string.compare(a.name, b.name) {
            order.Eq -> string.compare(a.id, b.id)
            other -> other
          }
        })
      process.send(reply, Ok(skills))
      actor.continue(state)
    }

    GetSkill(id, reply) ->
      case dict.get(state.skills, id) {
        Ok(s) -> {
          process.send(
            reply,
            Ok(
              skill.StoredSkill(
                ..s,
                bot_count: count_bots_for_db_skill(state.bots, s.id),
              ),
            ),
          )
          actor.continue(state)
        }
        Error(_) -> {
          process.send(reply, Error("no stored skill " <> id))
          actor.continue(state)
        }
      }

    InsertSkillWithFiles(s, files, reply) -> {
      let dup_path =
        list.length(files)
        != list.length(list.unique(list.map(files, fn(f) { f.path })))
      case
        dict.has_key(state.skills, s.id),
        list.any(dict.values(state.skills), fn(existing) {
          existing.name == s.name
        }),
        s.name == string.lowercase(s.name),
        dup_path
      {
        True, _, _, _ -> {
          process.send(reply, Error("skill " <> s.id <> " exists"))
          actor.continue(state)
        }
        False, True, _, _ -> {
          process.send(reply, Error("skill name " <> s.name <> " exists"))
          actor.continue(state)
        }
        False, False, False, _ -> {
          process.send(reply, Error("skill.name check violation"))
          actor.continue(state)
        }
        False, False, True, True -> {
          process.send(reply, Error("duplicate skill_file path in batch"))
          actor.continue(state)
        }
        False, False, True, False -> {
          let row =
            skill.StoredSkill(..s, bot_count: 0, updated_at: s.created_at)
          let next_files =
            list.fold(files, state.skill_files, fn(acc, f) {
              dict.insert(
                acc,
                #(s.id, f.path),
                skill.StoredSkillFile(
                  ..f,
                  skill_id: s.id,
                  updated_at: s.created_at,
                ),
              )
            })
          process.send(reply, Ok(Nil))
          actor.continue(
            State(
              ..state,
              skills: dict.insert(state.skills, s.id, row),
              skill_files: next_files,
            ),
          )
        }
      }
    }

    InsertSkill(s, reply) ->
      case
        dict.has_key(state.skills, s.id),
        list.any(dict.values(state.skills), fn(existing) {
          existing.name == s.name
        }),
        s.name == string.lowercase(s.name)
      {
        True, _, _ -> {
          process.send(reply, Error("skill " <> s.id <> " exists"))
          actor.continue(state)
        }
        False, True, _ -> {
          process.send(reply, Error("skill name " <> s.name <> " exists"))
          actor.continue(state)
        }
        False, False, False -> {
          process.send(reply, Error("skill.name check violation"))
          actor.continue(state)
        }
        False, False, True -> {
          let stored =
            skill.StoredSkill(..s, bot_count: 0, updated_at: s.created_at)
          process.send(reply, Ok(Nil))
          actor.continue(
            State(..state, skills: dict.insert(state.skills, s.id, stored)),
          )
        }
      }

    UpdateSkill(s, reply) ->
      case dict.get(state.skills, s.id) {
        Error(_) -> {
          process.send(reply, Ok(False))
          actor.continue(state)
        }
        Ok(existing) ->
          case
            list.any(dict.values(state.skills), fn(other) {
              other.id != s.id && other.name == s.name
            }),
            s.name == string.lowercase(s.name)
          {
            True, _ -> {
              process.send(reply, Error("skill name " <> s.name <> " exists"))
              actor.continue(state)
            }
            False, False -> {
              process.send(reply, Error("skill.name check violation"))
              actor.continue(state)
            }
            False, True -> {
              let updated =
                skill.StoredSkill(
                  ..existing,
                  name: s.name,
                  description: s.description,
                  body: s.body,
                  updated_at: timing.wall_now_s(),
                )
              process.send(reply, Ok(True))
              actor.continue(
                State(..state, skills: dict.insert(state.skills, s.id, updated)),
              )
            }
          }
      }

    DeleteSkill(id, reply) ->
      case dict.has_key(state.skills, id) {
        False -> {
          process.send(reply, Ok(False))
          actor.continue(state)
        }
        True -> {
          // ON DELETE CASCADE on bot_skill: detach from bots.
          let bots =
            dict.map_values(state.bots, fn(_bid, b) {
              bot.Bot(
                ..b,
                skill_ids: list.filter(b.skill_ids, fn(sid) { sid != id }),
              )
            })
          // ON DELETE SET NULL on thread_skill.skill_id: preserve frozen name.
          let threads =
            dict.map_values(state.threads, fn(_tid, stored) {
              let next_skills =
                list.map(stored.summary.skills, fn(ts) {
                  case ts.binding {
                    skill.DbBinding(Some(sid)) if sid == id ->
                      skill.ThreadSkill(..ts, binding: skill.DbBinding(None))
                    _ -> ts
                  }
                })
              Stored(
                ..stored,
                summary: store.StoredSummary(
                  ..stored.summary,
                  skills: next_skills,
                ),
              )
            })
          // ON DELETE CASCADE on skill_file.skill_id
          let skill_files =
            dict.filter(state.skill_files, fn(key, _v) { key.0 != id })
          process.send(reply, Ok(True))
          actor.continue(
            State(
              ..state,
              skills: dict.delete(state.skills, id),
              skill_files: skill_files,
              bots: bots,
              threads: threads,
            ),
          )
        }
      }

    ListStaticSkillBotCounts(reply) -> {
      let counts =
        state.bots
        |> dict.values
        |> list.flat_map(fn(b) {
          list.filter_map(b.skill_ids, fn(ref_str) {
            case skill.parse_ref(ref_str) {
              Ok(skill.StaticRef(src, name)) -> Ok(#(src, name))
              _ -> Error(Nil)
            }
          })
        })
        |> list.fold(dict.new(), fn(acc, key) {
          let current = result.unwrap(dict.get(acc, key), 0)
          dict.insert(acc, key, current + 1)
        })
        |> dict.to_list
        |> list.map(fn(entry) {
          let #(#(src, name), count) = entry
          store.StaticSkillBotCount(source: src, name: name, bot_count: count)
        })
        |> list.sort(fn(a, b) {
          case
            string.compare(
              skill.source_kind_to_string(a.source),
              skill.source_kind_to_string(b.source),
            )
          {
            order.Eq -> string.compare(a.name, b.name)
            other -> other
          }
        })
      process.send(reply, Ok(counts))
      actor.continue(state)
    }

    ListThreadSkills(thread_id, reply) -> {
      let skills = case dict.get(state.threads, thread_id) {
        Ok(stored) ->
          list.sort(stored.summary.skills, fn(a, b) {
            string.compare(a.name, b.name)
          })
        Error(_) -> []
      }
      process.send(reply, Ok(skills))
      actor.continue(state)
    }

    ListSkillFiles(skill_id, reply) -> {
      let files =
        state.skill_files
        |> dict.values
        |> list.filter(fn(f) { f.skill_id == skill_id })
        |> list.sort(fn(a, b) { string.compare(a.path, b.path) })
      process.send(reply, Ok(files))
      actor.continue(state)
    }

    ListSkillFilePaths(skill_id, reply) -> {
      let paths =
        state.skill_files
        |> dict.values
        |> list.filter(fn(f) { f.skill_id == skill_id })
        |> list.map(fn(f) { f.path })
        |> list.sort(string.compare)
      process.send(reply, Ok(paths))
      actor.continue(state)
    }

    GetSkillFile(skill_id, path, reply) -> {
      let result = case dict.get(state.skill_files, #(skill_id, path)) {
        Ok(f) -> Ok(f)
        Error(Nil) -> Error("no stored skill file " <> skill_id <> ":" <> path)
      }
      process.send(reply, result)
      actor.continue(state)
    }

    UpsertSkillFile(file, reply) -> {
      case dict.has_key(state.skills, file.skill_id) {
        False -> {
          process.send(
            reply,
            Error("foreign key violation: unknown skill " <> file.skill_id),
          )
          actor.continue(state)
        }
        True -> {
          let next_files =
            dict.insert(state.skill_files, #(file.skill_id, file.path), file)
          process.send(reply, Ok(Nil))
          actor.continue(State(..state, skill_files: next_files))
        }
      }
    }

    DeleteSkillFile(skill_id, path, reply) -> {
      case dict.has_key(state.skill_files, #(skill_id, path)) {
        False -> {
          process.send(reply, Ok(False))
          actor.continue(state)
        }
        True -> {
          let next_files = dict.delete(state.skill_files, #(skill_id, path))
          process.send(reply, Ok(True))
          actor.continue(State(..state, skill_files: next_files))
        }
      }
    }

    // ---- schedule & schedule_run rows (`docs/plans/scheduled-tasks.md`) ----
    ListSchedules(reply) -> {
      let rows =
        state.schedules
        |> dict.values
        |> list.sort(fn(a, b) {
          case
            string.compare(string.lowercase(a.name), string.lowercase(b.name))
          {
            order.Eq -> string.compare(a.id, b.id)
            other -> other
          }
        })
      process.send(reply, Ok(rows))
      actor.continue(state)
    }

    GetSchedule(id, reply) -> {
      let found = case dict.get(state.schedules, id) {
        Ok(sch) -> Some(sch)
        Error(_) -> None
      }
      process.send(reply, Ok(found))
      actor.continue(state)
    }

    InsertSchedule(sch, reply) -> {
      case dict.has_key(state.schedules, sch.id) {
        True -> {
          process.send(reply, Error("duplicate schedule id " <> sch.id))
          actor.continue(state)
        }
        False ->
          case dict.has_key(state.bots, sch.bot_id) {
            False -> {
              process.send(reply, Error("unknown bot_id " <> sch.bot_id))
              actor.continue(state)
            }
            True -> {
              let project_ok = case sch.project_slug {
                None -> True
                Some(slug) -> dict.has_key(state.projects, slug)
              }
              case project_ok {
                False -> {
                  process.send(reply, Ok(False))
                  actor.continue(state)
                }
                True -> {
                  process.send(reply, Ok(True))
                  actor.continue(
                    State(
                      ..state,
                      schedules: dict.insert(state.schedules, sch.id, sch),
                    ),
                  )
                }
              }
            }
          }
      }
    }

    UpdateSchedule(sch, reply) -> {
      case dict.has_key(state.schedules, sch.id) {
        False -> {
          process.send(reply, Ok(False))
          actor.continue(state)
        }
        True ->
          case dict.has_key(state.bots, sch.bot_id) {
            False -> {
              process.send(reply, Error("unknown bot_id " <> sch.bot_id))
              actor.continue(state)
            }
            True -> {
              let project_ok = case sch.project_slug {
                None -> True
                Some(slug) -> dict.has_key(state.projects, slug)
              }
              case project_ok {
                False -> {
                  process.send(reply, Ok(False))
                  actor.continue(state)
                }
                True -> {
                  process.send(reply, Ok(True))
                  actor.continue(
                    State(
                      ..state,
                      schedules: dict.insert(state.schedules, sch.id, sch),
                    ),
                  )
                }
              }
            }
          }
      }
    }

    DeleteSchedule(id, reply) -> {
      case dict.has_key(state.schedules, id) {
        False -> {
          process.send(reply, Ok(False))
          actor.continue(state)
        }
        True -> {
          let next_runs =
            dict.filter(state.schedule_runs, fn(_, r) { r.schedule_id != id })
          let next_threads =
            dict.map_values(state.threads, fn(_, stored) {
              case stored.summary.meta.schedule_id == Some(id) {
                True ->
                  Stored(
                    ..stored,
                    summary: store.StoredSummary(
                      ..stored.summary,
                      meta: thread.ThreadMeta(
                        ..stored.summary.meta,
                        schedule_id: None,
                      ),
                    ),
                  )
                False -> stored
              }
            })
          process.send(reply, Ok(True))
          actor.continue(
            State(
              ..state,
              threads: next_threads,
              schedules: dict.delete(state.schedules, id),
              schedule_runs: next_runs,
            ),
          )
        }
      }
    }

    ListScheduleNamesForBot(bot_id, reply) -> {
      let names =
        state.schedules
        |> dict.values
        |> list.filter(fn(s) { s.bot_id == bot_id })
        |> list.sort(fn(a, b) {
          case
            string.compare(string.lowercase(a.name), string.lowercase(b.name))
          {
            order.Eq -> string.compare(a.id, b.id)
            other -> other
          }
        })
        |> list.map(fn(s) { s.name })
      process.send(reply, Ok(names))
      actor.continue(state)
    }

    ListScheduleNamesForProject(project_slug, reply) -> {
      let names =
        state.schedules
        |> dict.values
        |> list.filter(fn(s) { s.project_slug == Some(project_slug) })
        |> list.sort(fn(a, b) {
          case
            string.compare(string.lowercase(a.name), string.lowercase(b.name))
          {
            order.Eq -> string.compare(a.id, b.id)
            other -> other
          }
        })
        |> list.map(fn(s) { s.name })
      process.send(reply, Ok(names))
      actor.continue(state)
    }

    ListScheduleRuns(schedule_id, limit, reply) -> {
      let runs =
        state.schedule_runs
        |> dict.values
        |> list.filter(fn(r) { r.schedule_id == schedule_id })
        |> list.sort(fn(a, b) {
          case int.compare(b.started_at, a.started_at) {
            order.Eq -> string.compare(b.id, a.id)
            other -> other
          }
        })
        |> list.take(limit)
      process.send(reply, Ok(runs))
      actor.continue(state)
    }

    ClaimScheduleRun(tick_update, run, reply) -> {
      case
        dict.has_key(state.schedule_runs, run.id),
        dict.has_key(state.schedules, run.schedule_id)
      {
        True, _ -> {
          process.send(reply, Error("duplicate schedule_run id " <> run.id))
          actor.continue(state)
        }
        _, False -> {
          process.send(reply, Error("unknown schedule_id " <> run.schedule_id))
          actor.continue(state)
        }
        False, True -> {
          let next_schedules = case tick_update {
            None -> state.schedules
            Some(upd) ->
              case dict.get(state.schedules, upd.schedule_id) {
                Error(_) -> state.schedules
                Ok(sch) ->
                  dict.insert(
                    state.schedules,
                    upd.schedule_id,
                    schedule.Schedule(
                      ..sch,
                      next_run_at: upd.next_run_at,
                      enabled: upd.enabled,
                      disabled_reason: upd.disabled_reason,
                      updated_at: upd.updated_at,
                    ),
                  )
              }
          }
          process.send(reply, Ok(Nil))
          actor.continue(
            State(
              ..state,
              schedules: next_schedules,
              schedule_runs: dict.insert(state.schedule_runs, run.id, run),
            ),
          )
        }
      }
    }

    UpdateScheduleRunThread(run_id, thread_id, reply) -> {
      let next_runs = case dict.get(state.schedule_runs, run_id) {
        Error(_) -> state.schedule_runs
        Ok(r) ->
          dict.insert(
            state.schedule_runs,
            run_id,
            schedule.ScheduleRun(..r, thread_id: Some(thread_id)),
          )
      }
      process.send(reply, Ok(Nil))
      actor.continue(State(..state, schedule_runs: next_runs))
    }

    FinishScheduleRun(
      run_id,
      status,
      finished_at,
      error,
      schedule_update,
      reply,
    ) -> {
      let next_runs = case dict.get(state.schedule_runs, run_id) {
        Error(_) -> state.schedule_runs
        Ok(r) ->
          dict.insert(
            state.schedule_runs,
            run_id,
            schedule.ScheduleRun(
              ..r,
              status: status,
              finished_at: Some(finished_at),
              error: error,
            ),
          )
      }
      let next_schedules = case schedule_update {
        None -> state.schedules
        Some(upd) ->
          case dict.get(state.schedules, upd.schedule_id) {
            Error(_) -> state.schedules
            Ok(sch) ->
              dict.insert(
                state.schedules,
                upd.schedule_id,
                schedule.Schedule(
                  ..sch,
                  consecutive_failures: upd.consecutive_failures,
                  last_run_at: case upd.last_run_at {
                    Some(ts) -> Some(ts)
                    None -> sch.last_run_at
                  },
                  enabled: upd.enabled,
                  disabled_reason: upd.disabled_reason,
                  next_run_at: upd.next_run_at,
                  updated_at: upd.updated_at,
                ),
              )
          }
      }
      process.send(reply, Ok(Nil))
      actor.continue(
        State(..state, schedules: next_schedules, schedule_runs: next_runs),
      )
    }

    UpdateSchedulePersistentThread(schedule_id, thread_id, updated_at, reply) -> {
      let next_schedules = case dict.get(state.schedules, schedule_id) {
        Error(_) -> state.schedules
        Ok(sch) ->
          dict.insert(
            state.schedules,
            schedule_id,
            schedule.Schedule(
              ..sch,
              persistent_thread_id: thread_id,
              updated_at: updated_at,
            ),
          )
      }
      process.send(reply, Ok(Nil))
      actor.continue(State(..state, schedules: next_schedules))
    }

    UpdateScheduleAfterTick(upd, reply) -> {
      let next_schedules = case dict.get(state.schedules, upd.schedule_id) {
        Error(_) -> state.schedules
        Ok(sch) ->
          dict.insert(
            state.schedules,
            upd.schedule_id,
            schedule.Schedule(
              ..sch,
              next_run_at: upd.next_run_at,
              enabled: upd.enabled,
              disabled_reason: upd.disabled_reason,
              updated_at: upd.updated_at,
            ),
          )
      }
      process.send(reply, Ok(Nil))
      actor.continue(State(..state, schedules: next_schedules))
    }

    ReconcileStaleScheduleRuns(now, failure_limit, reply) -> {
      let #(next_runs, counts, total) =
        dict.fold(
          state.schedule_runs,
          #(dict.new(), dict.new(), 0),
          fn(acc, rid, run) {
            let #(runs_acc, counts_acc, n) = acc
            case run.status {
              schedule.Running -> {
                let updated =
                  schedule.ScheduleRun(
                    ..run,
                    status: schedule.Failed,
                    finished_at: Some(now),
                    error: Some("interrupted by server restart"),
                  )
                let prev =
                  result.unwrap(dict.get(counts_acc, run.schedule_id), 0)
                #(
                  dict.insert(runs_acc, rid, updated),
                  dict.insert(counts_acc, run.schedule_id, prev + 1),
                  n + 1,
                )
              }
              _ -> #(dict.insert(runs_acc, rid, run), counts_acc, n)
            }
          },
        )
      let next_schedules =
        dict.fold(counts, state.schedules, fn(schs, sid, bump) {
          case dict.get(schs, sid) {
            Error(_) -> schs
            Ok(sch) -> {
              let next_failures = sch.consecutive_failures + bump
              let pause = sch.enabled && next_failures >= failure_limit
              dict.insert(
                schs,
                sid,
                schedule.Schedule(
                  ..sch,
                  consecutive_failures: next_failures,
                  enabled: case pause {
                    True -> False
                    False -> sch.enabled
                  },
                  disabled_reason: case pause {
                    True ->
                      Some(
                        "paused after "
                        <> int.to_string(failure_limit)
                        <> " consecutive failures",
                      )
                    False -> sch.disabled_reason
                  },
                  next_run_at: case pause {
                    True -> None
                    False -> sch.next_run_at
                  },
                  updated_at: now,
                ),
              )
            }
          }
        })
      process.send(reply, Ok(total))
      actor.continue(
        State(..state, schedules: next_schedules, schedule_runs: next_runs),
      )
    }

    ListScheduleThreadsForArchive(schedule_id, keep, reply) -> {
      let ids =
        state.threads
        |> dict.values
        |> list.filter(fn(stored) {
          stored.summary.meta.schedule_id == Some(schedule_id)
          && !stored.summary.meta.archived
        })
        |> list.sort(fn(a, b) {
          case
            int.compare(b.summary.meta.created_at, a.summary.meta.created_at)
          {
            order.Eq -> string.compare(b.summary.id, a.summary.id)
            other -> other
          }
        })
        |> list.map(fn(stored) { stored.summary.id })
        |> list.drop(keep)
        |> list.take(100)
      process.send(reply, Ok(ids))
      actor.continue(state)
    }

    ListTimezoneNames(reply) -> {
      process.send(reply, Ok(["UTC"]))
      actor.continue(state)
    }

    TzLocalParts(epoch_s, _tz, reply) -> {
      process.send(reply, Ok(schedule.epoch_to_utc(epoch_s)))
      actor.continue(state)
    }

    TzResolveLocal(year, month, day, hour, minute, _tz, reply) -> {
      process.send(
        reply,
        Ok(
          schedule.Unique(schedule.utc_to_epoch(year, month, day, hour, minute)),
        ),
      )
      actor.continue(state)
    }

    Accounts(reply) -> {
      process.send(reply, sorted_accounts(state.accounts))
      actor.continue(state)
    }

    AccountSessions(reply) -> {
      let sessions =
        state.sessions
        |> dict.values
        |> list.sort(fn(a, b) { string.compare(a.id, b.id) })
      process.send(reply, sessions)
      actor.continue(state)
    }

    Grants(reply) -> {
      let grants =
        state.grants
        |> dict.values
        |> list.sort(fn(a, b) { string.compare(a.id, b.id) })
      process.send(reply, grants)
      actor.continue(state)
    }

    Workspaces(reply) -> {
      let workspaces =
        state.workspaces
        |> dict.values
        |> list.sort(fn(a, b) { string.compare(a.id, b.id) })
      process.send(reply, workspaces)
      actor.continue(state)
    }

    Bots(reply) -> {
      let bots =
        state.bots
        |> dict.values
        |> list.sort(fn(a, b) { string.compare(a.id, b.id) })
      process.send(reply, bots)
      actor.continue(state)
    }

    SetLastActive(id, at, reply) -> {
      process.send(reply, Nil)
      actor.continue(
        update(state, id, fn(summary) {
          store.StoredSummary(..summary, last_active_at: at)
        }),
      )
    }
  }
}

fn update(
  state: State,
  id: String,
  f: fn(StoredSummary) -> StoredSummary,
) -> State {
  update_stored(state, id, fn(stored) {
    Stored(..stored, summary: f(stored.summary))
  })
}

fn update_stored(state: State, id: String, f: fn(Stored) -> Stored) -> State {
  case dict.get(state.threads, id) {
    Ok(stored) ->
      State(..state, threads: dict.insert(state.threads, id, f(stored)))
    Error(_) -> state
  }
}

/// The channel subtree of `root` over the stored rows (bot-channels
/// plan, #123): a fixpoint walk over `parent_thread_id` — hop chains
/// make channels of channels, so archive/unarchive/delete must reach
/// grandchildren too, exactly like the SQL's recursive CTE / CASCADE.
fn channel_subtree(
  threads: dict.Dict(String, Stored),
  root: String,
) -> List(String) {
  let children_of = fn(parent) {
    threads
    |> dict.values
    |> list.filter_map(fn(stored) {
      case stored.summary.meta.parent_thread_id {
        Some(id) if id == parent -> Ok(stored.summary.id)
        _ -> Error(Nil)
      }
    })
  }
  grow_subtree(children_of, [root], [root])
}

fn grow_subtree(
  children_of: fn(String) -> List(String),
  frontier: List(String),
  acc: List(String),
) -> List(String) {
  case frontier {
    [] -> acc
    [head, ..rest] -> {
      let fresh =
        children_of(head)
        |> list.filter(fn(id) { !list.contains(acc, id) })
      grow_subtree(
        children_of,
        list.append(rest, fresh),
        list.append(acc, fresh),
      )
    }
  }
}

/// The grace window, in seconds — mirrors the `interval '15 minutes'`
/// in prune_never_used.sql.
const prune_grace_s = 900

fn never_used(summary: StoredSummary, cutoff_s: Int) -> Bool {
  // Mirrors prune_never_used.sql: an environment thread's creation-time
  // roster row counts too (never-used env = system + roster = 2; the
  // first send persists >= 3).
  let empty =
    summary.message_count <= 1
    || { summary.workspace_root != None && summary.message_count <= 2 }
  empty
  && summary.meta.title_source == thread.AutoTitle
  && !summary.meta.pinned
  && option.is_none(summary.meta.schedule_id)
  && summary.last_active_at < cutoff_s
}

/// Insert a workspace row enforcing the `workspace_pkey`, `workspace_path`
/// (`UNIQUE (root, rel_path)`), and `workspace_bot_live`
/// (`UNIQUE (bot_id) WHERE kind = 'bot' AND deleted_at IS NULL`) constraints.
fn insert_workspace_checked(
  workspaces: Dict(String, store.StoredWorkspace),
  ws: store.StoredWorkspace,
) -> Result(Dict(String, store.StoredWorkspace), String) {
  case dict.has_key(workspaces, ws.id) {
    True -> Error("duplicate workspace id " <> ws.id)
    False -> {
      let path_taken =
        workspaces
        |> dict.values
        |> list.any(fn(existing) {
          existing.root == ws.root && existing.rel_path == ws.rel_path
        })
      let bot_live_taken = case ws.kind, ws.deleted_at, ws.bot_id {
        store.BotWorkspace, None, Some(bid) ->
          workspaces
          |> dict.values
          |> list.any(fn(existing) {
            existing.kind == store.BotWorkspace
            && existing.deleted_at == None
            && existing.bot_id == Some(bid)
          })
        _, _, _ -> False
      }
      let project_live_taken = case ws.kind, ws.deleted_at, ws.project_slug {
        store.ProjectWorkspace, None, Some(slug) ->
          workspaces
          |> dict.values
          |> list.any(fn(existing) {
            existing.kind == store.ProjectWorkspace
            && existing.deleted_at == None
            && existing.project_slug == Some(slug)
          })
        _, _, _ -> False
      }
      let skill_live_taken = case ws.kind, ws.deleted_at, ws.thread_id {
        store.SkillWorkspace, None, Some(tid) ->
          workspaces
          |> dict.values
          |> list.any(fn(existing) {
            existing.kind == store.SkillWorkspace
            && existing.deleted_at == None
            && existing.thread_id == Some(tid)
          })
        _, _, _ -> False
      }
      case path_taken, bot_live_taken, project_live_taken, skill_live_taken {
        True, _, _, _ ->
          Error("duplicate workspace_path " <> ws.root <> "/" <> ws.rel_path)
        False, True, _, _ -> Error("duplicate workspace_bot_live")
        False, False, True, _ -> Error("duplicate workspace_project_live")
        False, False, False, True -> Error("duplicate workspace_skill_live")
        False, False, False, False -> Ok(dict.insert(workspaces, ws.id, ws))
      }
    }
  }
}

/// Mirror the atomic tombstone logic in `delete_thread.sql` and
/// `prune_never_used.sql` for a set of doomed thread ids.
fn tombstone_for_threads(
  workspaces: Dict(String, store.StoredWorkspace),
  threads: Dict(String, Stored),
  doomed_ids: List(String),
) -> #(Dict(String, store.StoredWorkspace), List(store.TombstonedWorkspace)) {
  let now = timing.wall_now_s()
  let doomed_ws_ids =
    doomed_ids
    |> list.filter_map(fn(tid) {
      case dict.get(threads, tid) {
        Ok(stored) ->
          case stored.summary.workspaces {
            Some(ws) -> Ok(ws.workspace_id)
            None -> Error(Nil)
          }
        Error(_) -> Error(Nil)
      }
    })
  let doomed_tmp_ids =
    doomed_ids
    |> list.filter_map(fn(tid) {
      case dict.get(threads, tid) {
        Ok(stored) ->
          case stored.summary.workspaces {
            Some(store.ThreadWorkspaces(tmp_id: Some(tmp_ws_id), ..)) ->
              Ok(tmp_ws_id)
            _ -> Error(Nil)
          }
        Error(_) -> Error(Nil)
      }
    })
  let surviving_threads =
    threads
    |> dict.values
    |> list.filter(fn(stored) { !list.contains(doomed_ids, stored.summary.id) })
  let #(updated, tombstoned) =
    dict.fold(workspaces, #(dict.new(), []), fn(acc, wid, ws) {
      let #(map, list_acc) = acc
      let should_tombstone = case ws.deleted_at, ws.kind {
        Some(_), _ -> False
        None, store.ThreadWorkspace
        | None, store.TmpWorkspace
        | None, store.SkillWorkspace
        -> {
          let owned_by_thread = case ws.thread_id {
            Some(tid) -> list.contains(doomed_ids, tid)
            None -> False
          }
          owned_by_thread
          || list.contains(doomed_ws_ids, wid)
          || list.contains(doomed_tmp_ids, wid)
        }
        None, store.BotWorkspace -> {
          ws.bot_id == None
          && list.contains(doomed_ws_ids, wid)
          && !list.any(surviving_threads, fn(stored) {
            case stored.summary.workspaces {
              Some(tw) -> tw.workspace_id == wid
              None -> False
            }
          })
        }
        None, store.ProjectWorkspace -> False
      }
      case should_tombstone {
        False -> #(dict.insert(map, wid, ws), list_acc)
        True -> {
          let next_thread_id = case ws.kind {
            store.ThreadWorkspace | store.TmpWorkspace | store.SkillWorkspace ->
              None
            store.BotWorkspace | store.ProjectWorkspace -> ws.thread_id
          }
          let marked =
            store.StoredWorkspace(
              ..ws,
              deleted_at: Some(now),
              thread_id: next_thread_id,
            )
          #(dict.insert(map, wid, marked), [
            store.TombstonedWorkspace(
              id: ws.id,
              root: ws.root,
              rel_path: ws.rel_path,
            ),
            ..list_acc
          ])
        }
      }
    })
  let sorted = list.sort(tombstoned, fn(a, b) { string.compare(a.id, b.id) })
  #(updated, sorted)
}

fn sorted_accounts(
  accounts: Dict(String, store.StoredAccount),
) -> List(store.StoredAccount) {
  accounts
  |> dict.values
  |> list.sort(fn(a, b) {
    case int.compare(a.created_at, b.created_at) {
      order.Eq -> string.compare(a.id, b.id)
      other -> other
    }
  })
}

fn sorted_api_keys(keys: List(store.StoredApiKey)) -> List(store.StoredApiKey) {
  list.sort(keys, fn(a, b) {
    case int.compare(b.created_at, a.created_at) {
      order.Eq -> string.compare(a.id, b.id)
      other -> other
    }
  })
}

fn has_other_active_admin(
  accounts: Dict(String, store.StoredAccount),
  exclude_id: String,
) -> Bool {
  accounts
  |> dict.values
  |> list.any(fn(a) {
    a.id != exclude_id && a.role == auth.Admin && a.disabled_at == None
  })
}

fn count_bots_for_db_skill(
  bots: Dict(String, StoredBot),
  skill_id: String,
) -> Int {
  bots
  |> dict.values
  |> list.count(fn(b) { list.contains(b.skill_ids, skill_id) })
}

fn validate_bot_skills_fk(
  skill_ids: List(String),
  skills: Dict(String, store.StoredSkill),
) -> Result(Nil, String) {
  let seen =
    list.fold(skill_ids, dict.new(), fn(acc, ref_str) {
      dict.insert(acc, ref_str, True)
    })
  case dict.size(seen) == list.length(skill_ids) {
    False -> Error("duplicate bot skill reference")
    True ->
      list.try_each(skill_ids, fn(ref_str) {
        case skill.parse_ref(ref_str) {
          Ok(skill.DbRef(id)) ->
            case dict.has_key(skills, id) {
              True -> Ok(Nil)
              False -> Error("unknown skill " <> id)
            }
          Ok(skill.StaticRef(_, _)) -> Ok(Nil)
          Error(reason) -> Error(reason)
        }
      })
  }
}

fn validate_thread_skills_fk(
  thread_skills: List(skill.ThreadSkill),
  skills: Dict(String, store.StoredSkill),
) -> Result(Nil, String) {
  let seen =
    list.fold(thread_skills, dict.new(), fn(acc, ts) {
      dict.insert(acc, ts.name, True)
    })
  case dict.size(seen) == list.length(thread_skills) {
    False -> Error("duplicate thread_skill name")
    True ->
      list.try_each(thread_skills, fn(ts) {
        case ts.binding {
          skill.DbBinding(Some(id)) ->
            case dict.has_key(skills, id) {
              True -> Ok(Nil)
              False -> Error("unknown skill " <> id)
            }
          _ -> Ok(Nil)
        }
      })
  }
}
