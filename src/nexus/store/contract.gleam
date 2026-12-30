//// Shared differential `Store` contract suite (`docs/plans/verification.md`,
//// Phase 1).
////
//// Every case in `cases()` takes a fresh, empty `store.Store` and exercises
//// the exact behavioral contracts shared by `store_mock` (offline `gleam test`
//// via `test/store_contract_test.gleam`) and `nexus/store/persist` (live
//// Postgres 17 via `gleam run -m nexus/store/verify`).
////
//// Keeping this module pure Gleam under `src/` (zero `gleeunit` dependency,
//// zero direct database imports) lets both runners assert identical semantics
//// against every SQL query and seam invariant.

import gleam/bit_array
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import nexus/auth
import nexus/bot
import nexus/node
import nexus/project
import nexus/skill
import nexus/store.{type Store}
import nexus/support/crypto
import nexus/support/timing
import nexus/thread
import nexus/thread/transcript
import nexus/tools

/// One named contract check over a fresh, empty `Store`.
pub type Case {
  Case(name: String, run: fn(Store) -> Result(Nil, String))
}

/// Every differential contract case, in deterministic order.
pub fn cases() -> List(Case) {
  [
    Case(
      "transcript_round_trip_and_multi_call_seq",
      case_transcript_round_trip_and_multi_call_seq,
    ),
    Case(
      "atomic_creation_roster_and_watermarks",
      case_atomic_creation_roster_and_watermarks,
    ),
    Case("bot_channels_invariants", case_bot_channels_invariants),
    Case("workspace_lifecycle_and_gc", case_workspace_lifecycle_and_gc),
    Case("metadata_guards_and_timestamps", case_metadata_guards_and_timestamps),
    Case("providers_and_bots", case_providers_and_bots),
    Case("nodes_and_pairing_grants", case_nodes_and_pairing_grants),
    Case(
      "compaction_atomic_persistence_and_cascade",
      case_compaction_atomic_persistence_and_cascade,
    ),
    Case("accounts_and_sessions", case_accounts_and_sessions),
    Case("api_keys", case_api_keys),
    Case("mcp_servers_and_oauth", case_mcp_servers_and_oauth),
    Case("projects_and_workspaces", case_projects_and_workspaces),
    Case(
      "skills_and_atomic_thread_skills",
      case_skills_and_atomic_thread_skills,
    ),
  ]
}

// ---------------------------------------------------------------------------
// Assertion helpers
// ---------------------------------------------------------------------------

fn expect_eq(label: String, actual: a, expected: a) -> Result(Nil, String) {
  case actual == expected {
    True -> Ok(Nil)
    False ->
      Error(
        label
        <> ": expected "
        <> string.inspect(expected)
        <> ", got "
        <> string.inspect(actual),
      )
  }
}

fn expect_true(label: String, cond: Bool) -> Result(Nil, String) {
  case cond {
    True -> Ok(Nil)
    False -> Error(label <> ": expected True, got False")
  }
}

fn expect_ok(label: String, res: Result(a, String)) -> Result(a, String) {
  case res {
    Ok(v) -> Ok(v)
    Error(e) -> Error(label <> ": expected Ok, got Error(" <> e <> ")")
  }
}

fn expect_err(label: String, res: Result(a, String)) -> Result(Nil, String) {
  case res {
    Ok(v) ->
      Error(label <> ": expected Error, got Ok(" <> string.inspect(v) <> ")")
    Error(_) -> Ok(Nil)
  }
}

// ---------------------------------------------------------------------------
// Fixture builders
// ---------------------------------------------------------------------------

const test_epoch = 1_700_000_000

const test_crypto_key = "0123456789abcdef0123456789abcdef"

fn make_provider(
  id: String,
  name: String,
  key: Option(BitArray),
) -> store.StoredProvider {
  store.StoredProvider(
    id: id,
    name: name,
    base_url: "http://" <> id <> ".test/v1",
    api_key_encrypted: key,
    key_version: 1,
    dialect: "openai",
    enabled: True,
    created_at: test_epoch,
    updated_at: test_epoch,
  )
}

fn make_bot(id: String, name: String, provider_id: String) -> store.StoredBot {
  bot.Bot(
    id: id,
    name: name,
    description: "bot " <> name,
    provider_id: provider_id,
    model: "alias-1",
    system_prompt: Some("prompt for " <> name),
    tools: None,
    mcp_servers: [],
    allow_inbound: True,
    context_window: None,
    workspace_mode: bot.WorkspaceThread,
    workspace_net: bot.NetNone,
    workspace_domains: [],
    skill_mode: bot.SkillsSelected,
    skill_ids: [],
    created_at: test_epoch,
    updated_at: test_epoch,
  )
}

fn make_meta(
  bot_id: Option(String),
  parent_thread_id: Option(String),
  created_at: Int,
) -> thread.ThreadMeta {
  thread.ThreadMeta(
    title: "",
    title_source: thread.AutoTitle,
    pinned: False,
    tags: [],
    tags_manual: [],
    tags_source: thread.AutoTags,
    archived: False,
    bot_id: bot_id,
    parent_thread_id: parent_thread_id,
    project_slug: None,
    schedule_id: None,
    read_only: False,
    created_at: created_at,
  )
}

fn make_summary(
  id: String,
  provider_id: String,
  bot_id: Option(String),
  parent_thread_id: Option(String),
  created_at: Int,
) -> store.StoredSummary {
  store.StoredSummary(
    id: id,
    provider_id: provider_id,
    model: "alias-1",
    meta: make_meta(bot_id, parent_thread_id, created_at),
    toolset: [
      tools.ToolsetEntry(name: "web_search", description: "", schema_json: None),
    ],
    skills: [],
    workspace_root: None,
    workspaces: None,
    workspace_net: bot.NetNone,
    workspace_domains: [],
    roster: None,
    last_active_at: created_at,
    message_count: 1,
    context_window: None,
    last_context_tokens: None,
  )
}

fn seed_base(s: Store) -> Result(Nil, String) {
  use _ <- result.try(expect_ok(
    "seed provider p1",
    s.insert_provider(make_provider("p1", "primary", None)),
  ))
  use _ <- result.try(expect_ok(
    "seed bot b1",
    s.insert_bot(make_bot("b1", "Alpha", "p1")),
  ))
  use _ <- result.try(expect_ok(
    "seed bot b2",
    s.insert_bot(make_bot("b2", "Beta", "p1")),
  ))
  Ok(Nil)
}

// ---------------------------------------------------------------------------
// Case 1: Transcript round-trip, verbatim tool_args, multi-call seq & replay
// ---------------------------------------------------------------------------

fn case_transcript_round_trip_and_multi_call_seq(
  s: Store,
) -> Result(Nil, String) {
  use _ <- result.try(seed_base(s))

  let raw_schema =
    "{ \"type\": \"object\",  \"properties\": { \"z\": {\"type\":\"string\"}, \"a\": {\"type\":\"integer\"} } }"
  let manifest = [
    tools.ToolsetEntry(name: "http_fetch", description: "", schema_json: None),
    tools.ToolsetEntry(
      name: "mcp__srv__lookup",
      description: "Foreign lookup tool",
      schema_json: Some(raw_schema),
    ),
  ]
  let summary =
    store.StoredSummary(
      ..make_summary("t1", "p1", Some("b1"), None, test_epoch),
      toolset: manifest,
    )
  use _ <- result.try(expect_ok(
    "insert thread t1",
    s.insert_thread(summary, "Frozen system prompt."),
  ))

  // Verify foreign manifest schema_json survived verbatim (no JSON normalization).
  use stored <- result.try(expect_ok("get_thread t1", s.get_thread("t1")))
  use _ <- result.try(expect_eq(
    "manifest verbatim",
    stored.summary.toolset,
    manifest,
  ))
  use _ <- result.try(expect_eq(
    "system_prompt",
    stored.system_prompt,
    "Frozen system prompt.",
  ))

  // Non-normalized JSON strings: whitespace and key order MUST survive verbatim.
  let raw_args_1 = "{  \"z\": 1,  \"a\": [ 2, 3 ] }"
  let raw_args_2 = "{\"b\":true,   \"a\":\"keep  spaces\"}"
  let raw_args_3 = "{ }"

  // Turn 1: bot-authored user message -> 3 parallel tool calls with leading
  // text + reasoning + stamp on row 0 only -> 3 tool results (mixed ok) ->
  // final assistant with reasoning + stamp.
  let tr1 =
    transcript.new("alias-1", "Frozen system prompt.")
    |> transcript.append_user("Please run three tools")
    |> transcript.mark_origin(Some("Alpha"), 2)
    |> transcript.stamp(test_epoch + 10)
    |> transcript.append_assistant_tool_calls(
      text: Some("Calling tools now."),
      calls: [
        #("call_1", "http_fetch", raw_args_1),
        #("call_2", "mcp__srv__lookup", raw_args_2),
        #("call_3", "http_fetch", raw_args_3),
      ],
      reasoning: Some("Let me fan out three calls."),
    )
    |> transcript.stamp(test_epoch + 11)
    |> transcript.append_tool_result(
      tool_call_id: "call_1",
      content: "ok payload 1",
      ok: True,
    )
    |> transcript.stamp(test_epoch + 12)
    |> transcript.append_tool_result(
      tool_call_id: "call_2",
      content: "error payload 2",
      ok: False,
    )
    |> transcript.stamp(test_epoch + 13)
    |> transcript.append_tool_result(
      tool_call_id: "call_3",
      content: "ok payload 3",
      ok: True,
    )
    |> transcript.append_assistant_with_reasoning(
      "All three finished.",
      reasoning: Some("Summarizing outcomes."),
    )
    |> transcript.stamp(test_epoch + 14)

  s.commit("t1", tr1)

  // Synchronous load_messages orders after Commit on both actors.
  use rows1 <- result.try(expect_ok(
    "load_messages after turn 1",
    s.load_messages("t1"),
  ))
  let expected_rows1 = [
    store.UserRow(
      "Please run three tools",
      Some("Alpha"),
      2,
      Some(test_epoch + 10),
    ),
    store.ToolCallRow(
      content: "Calling tools now.",
      call_id: "call_1",
      name: "http_fetch",
      arguments: raw_args_1,
      reasoning: Some("Let me fan out three calls."),
      at: Some(test_epoch + 11),
    ),
    store.ToolCallRow(
      content: "",
      call_id: "call_2",
      name: "mcp__srv__lookup",
      arguments: raw_args_2,
      reasoning: None,
      at: None,
    ),
    store.ToolCallRow(
      content: "",
      call_id: "call_3",
      name: "http_fetch",
      arguments: raw_args_3,
      reasoning: None,
      at: None,
    ),
    store.ToolResultRow(
      "call_1",
      "http_fetch",
      True,
      "ok payload 1",
      Some(test_epoch + 12),
    ),
    store.ToolResultRow(
      "call_2",
      "mcp__srv__lookup",
      False,
      "error payload 2",
      Some(test_epoch + 13),
    ),
    store.ToolResultRow("call_3", "http_fetch", True, "ok payload 3", None),
    store.AssistantRow(
      "All three finished.",
      Some("Summarizing outcomes."),
      Some(test_epoch + 14),
    ),
  ]
  use _ <- result.try(expect_eq("turn 1 rows exact", rows1, expected_rows1))

  // Hydrated transcript must produce byte-identical request JSON.
  let hydrated1 =
    store.transcript_from_rows("alias-1", "Frozen system prompt.", rows1)
  use _ <- result.try(expect_eq(
    "turn 1 request body byte-identical",
    transcript.request_body(hydrated1, transcript.default_options()),
    transcript.request_body(tr1, transcript.default_options()),
  ))

  // Turn 2 AFTER a multi-call Turn 1: pins the seq-offset invariant (Turn 1
  // had 7 messages including system prompt, but 8 rows!).
  let tr2 =
    tr1
    |> transcript.append_user("Follow-up question")
    |> transcript.stamp(test_epoch + 20)
    |> transcript.append_assistant("Follow-up answer")
    |> transcript.stamp(test_epoch + 21)

  s.commit("t1", tr2)
  use rows2 <- result.try(expect_ok(
    "load_messages after turn 2",
    s.load_messages("t1"),
  ))
  let expected_rows2 =
    list.append(expected_rows1, [
      store.UserRow("Follow-up question", None, 0, Some(test_epoch + 20)),
      store.AssistantRow("Follow-up answer", None, Some(test_epoch + 21)),
    ])
  use _ <- result.try(expect_eq(
    "turn 2 rows exact (no seq collision)",
    rows2,
    expected_rows2,
  ))

  use after2 <- result.try(expect_ok(
    "get_thread after turn 2",
    s.get_thread("t1"),
  ))
  use _ <- result.try(expect_eq(
    "message_count after turn 2",
    after2.summary.message_count,
    transcript.length(tr2),
  ))

  let hydrated2 =
    store.transcript_from_rows("alias-1", "Frozen system prompt.", rows2)
  use _ <- result.try(expect_eq(
    "turn 2 request body byte-identical",
    transcript.request_body(hydrated2, transcript.default_options()),
    transcript.request_body(tr2, transcript.default_options()),
  ))

  // Idempotent replay: re-committing tr2 or older tr1 changes nothing.
  s.commit("t1", tr2)
  s.commit("t1", tr1)
  use rows_replay <- result.try(expect_ok(
    "load_messages after replay",
    s.load_messages("t1"),
  ))
  use _ <- result.try(expect_eq(
    "replay rows unchanged",
    rows_replay,
    expected_rows2,
  ))
  use after_replay <- result.try(expect_ok(
    "get_thread after replay",
    s.get_thread("t1"),
  ))
  use _ <- result.try(expect_eq(
    "replay message_count unchanged",
    after_replay.summary.message_count,
    transcript.length(tr2),
  ))

  // Unknown thread: load_messages returns Ok([]), and committing to an unknown
  // thread drops cleanly without breaking subsequent reads.
  use missing_rows <- result.try(expect_ok(
    "load_messages unknown thread",
    s.load_messages("does-not-exist"),
  ))
  use _ <- result.try(expect_eq("unknown thread rows empty", missing_rows, []))
  s.commit("does-not-exist", tr2)
  s.commit("does-not-exist", tr2)
  use still_ok <- result.try(expect_ok(
    "get_thread t1 after unknown commit",
    s.get_thread("t1"),
  ))
  expect_eq("t1 untouched", still_ok.summary.id, "t1")
}

// ---------------------------------------------------------------------------
// Case 2: Atomic creation, creation-time roster row, watermarks & FK checks
// ---------------------------------------------------------------------------

fn case_atomic_creation_roster_and_watermarks(s: Store) -> Result(Nil, String) {
  use _ <- result.try(seed_base(s))

  let roster_text = "Attached environments: workspace"
  let env_summary =
    store.StoredSummary(
      id: "t-env",
      provider_id: "p1",
      model: "alias-1",
      meta: thread.ThreadMeta(
        ..make_meta(Some("b1"), None, test_epoch),
        tags: ["seed-tag"],
        // Fresh inserts must ignore passed manual provenance / archived state.
        tags_manual: ["ignored"],
        tags_source: thread.ManualTags,
        archived: True,
      ),
      toolset: [
        tools.ToolsetEntry(name: "bash", description: "", schema_json: None),
      ],
      skills: [],
      workspace_root: Some("/srv/workspaces"),
      workspaces: Some(store.ThreadWorkspaces(
        workspace_id: "ws-thread-t-env",
        rel_path: "threads/t-env",
        tmp_id: Some("ws-tmp-t-env"),
        tmp_rel_path: Some("tmp/t-env"),
      )),
      workspace_net: bot.NetProxy,
      workspace_domains: ["api.github.com", "*.pypi.org"],
      roster: Some(#(roster_text, test_epoch + 1)),
      last_active_at: test_epoch + 999,
      message_count: 2,
      context_window: Some(32_768),
      last_context_tokens: None,
    )

  use _ <- result.try(expect_ok(
    "insert env thread",
    s.insert_thread(env_summary, "Env prompt"),
  ))

  // Duplicate thread id refused (thread_pkey).
  use _ <- result.try(expect_err(
    "duplicate thread id",
    s.insert_thread(env_summary, "Env prompt"),
  ))

  // Unknown provider / bot / parent FKs refused.
  use _ <- result.try(expect_err(
    "unknown provider FK",
    s.insert_thread(
      make_summary("t-bad-p", "p-nope", None, None, test_epoch),
      "s",
    ),
  ))
  use _ <- result.try(expect_err(
    "unknown bot FK",
    s.insert_thread(
      make_summary("t-bad-b", "p1", Some("b-nope"), None, test_epoch),
      "s",
    ),
  ))
  use _ <- result.try(expect_err(
    "unknown parent FK",
    s.insert_thread(
      make_summary("t-bad-parent", "p1", Some("b1"), Some("t-nope"), test_epoch),
      "s",
    ),
  ))

  // Check get_thread and list_summaries agree and reflect insert defaults.
  use got <- result.try(expect_ok("get_thread t-env", s.get_thread("t-env")))
  use #(summaries, skipped) <- result.try(expect_ok(
    "list_summaries",
    s.list_summaries(),
  ))
  use _ <- result.try(expect_eq("skipped corrupt rows", skipped, []))
  use _ <- result.try(
    expect_eq("list_summaries matches get_thread", summaries, [got.summary]),
  )
  use _ <- result.try(expect_eq(
    "roster cleared on read",
    got.summary.roster,
    None,
  ))
  use _ <- result.try(expect_eq(
    "archived false on insert",
    got.summary.meta.archived,
    False,
  ))
  use _ <- result.try(
    expect_eq("tags_manual empty on insert", got.summary.meta.tags_manual, []),
  )
  use _ <- result.try(expect_eq(
    "tags_source auto on insert",
    got.summary.meta.tags_source,
    thread.AutoTags,
  ))
  use _ <- result.try(expect_eq(
    "last_active_at equals created_at on insert",
    got.summary.last_active_at,
    test_epoch,
  ))
  use _ <- result.try(expect_eq(
    "workspaces round-tripped",
    got.summary.workspaces,
    env_summary.workspaces,
  ))
  use _ <- result.try(expect_eq(
    "workspace_net round-tripped",
    got.summary.workspace_net,
    bot.NetProxy,
  ))
  use _ <- result.try(
    expect_eq("workspace_domains round-tripped", got.summary.workspace_domains, [
      "api.github.com",
      "*.pypi.org",
    ]),
  )

  // Creation-time roster row exists at seq 0 BEFORE any Commit.
  use initial_rows <- result.try(expect_ok(
    "initial load_messages",
    s.load_messages("t-env"),
  ))
  let expected_roster =
    store.UserRow(roster_text, Some("system"), 0, Some(test_epoch + 1))
  use _ <- result.try(
    expect_eq("creation-time roster row", initial_rows, [expected_roster]),
  )

  // First turn Commit starts at watermark=2 (system + roster), appending user
  // at seq 1 and assistant at seq 2 without duplicating or skipping the roster.
  let tr =
    transcript.new("alias-1", "Env prompt")
    |> transcript.append_user(roster_text)
    |> transcript.mark_origin(Some("system"), 0)
    |> transcript.stamp(test_epoch + 1)
    |> transcript.append_user("ls")
    |> transcript.stamp(test_epoch + 5)
    |> transcript.append_assistant("done")
    |> transcript.stamp(test_epoch + 6)

  s.commit("t-env", tr)
  use after_rows <- result.try(expect_ok(
    "load_messages after first turn",
    s.load_messages("t-env"),
  ))
  expect_eq("roster + first turn rows", after_rows, [
    expected_roster,
    store.UserRow("ls", None, 0, Some(test_epoch + 5)),
    store.AssistantRow("done", None, Some(test_epoch + 6)),
  ])
}

// ---------------------------------------------------------------------------
// Case 3: Bot channels, partial unique index, recursive archive/delete, prune
// ---------------------------------------------------------------------------

fn case_bot_channels_invariants(s: Store) -> Result(Nil, String) {
  use _ <- result.try(seed_base(s))
  let now = timing.wall_now_s()
  let old = now - 3600

  // Parent p -> channel c1 (b1) -> grandchild g1 (b2), plus ordinary sibling.
  use _ <- result.try(expect_ok(
    "insert parent p",
    s.insert_thread(
      store.StoredSummary(
        ..make_summary("p", "p1", Some("b1"), None, now),
        message_count: 3,
      ),
      "sys",
    ),
  ))
  use _ <- result.try(expect_ok(
    "insert ordinary sibling s-ord with same bot b1",
    s.insert_thread(
      store.StoredSummary(
        ..make_summary("s-ord", "p1", Some("b1"), None, now),
        message_count: 3,
      ),
      "sys",
    ),
  ))
  use _ <- result.try(expect_ok(
    "insert channel c1",
    s.insert_thread(
      store.StoredSummary(
        ..make_summary("c1", "p1", Some("b1"), Some("p"), now),
        message_count: 3,
      ),
      "channel-bot-sys",
    ),
  ))
  use _ <- result.try(expect_ok(
    "insert grandchild g1",
    s.insert_thread(
      store.StoredSummary(
        ..make_summary("g1", "p1", Some("b2"), Some("c1"), now),
        message_count: 3,
      ),
      "sys",
    ),
  ))

  // thread_channel partial unique index refuses duplicate (parent, bot).
  use _ <- result.try(expect_err(
    "duplicate channel (p, b1) refused",
    s.insert_thread(
      make_summary("c1-dup", "p1", Some("b1"), Some("p"), now),
      "sys",
    ),
  ))

  // find_channel re-derivation.
  use fc1 <- result.try(expect_ok(
    "find_channel p b1",
    s.find_channel("p", "b1"),
  ))
  use _ <- result.try(expect_eq("find_channel p b1 hit", fc1, Some("c1")))
  use fc2 <- result.try(expect_ok(
    "find_channel p b2",
    s.find_channel("p", "b2"),
  ))
  use _ <- result.try(expect_eq("find_channel p b2 miss", fc2, None))
  use fc3 <- result.try(expect_ok(
    "find_channel c1 b2",
    s.find_channel("c1", "b2"),
  ))
  use _ <- result.try(expect_eq("find_channel c1 b2 hit", fc3, Some("g1")))

  // Pin all four, then archive p -> recursive cascade archives p, c1, g1 and
  // clears their pins while leaving s-ord untouched.
  use _ <- result.try(expect_ok("pin p", s.set_pinned("p", True)))
  use _ <- result.try(expect_ok("pin c1", s.set_pinned("c1", True)))
  use _ <- result.try(expect_ok("pin g1", s.set_pinned("g1", True)))
  use _ <- result.try(expect_ok("pin s-ord", s.set_pinned("s-ord", True)))
  use _ <- result.try(expect_ok("archive p", s.archive("p")))

  use gp <- result.try(expect_ok("get p", s.get_thread("p")))
  use gc1 <- result.try(expect_ok("get c1", s.get_thread("c1")))
  use gg1 <- result.try(expect_ok("get g1", s.get_thread("g1")))
  use gord <- result.try(expect_ok("get s-ord", s.get_thread("s-ord")))
  use _ <- result.try(
    expect_eq(
      "p archived+unpinned",
      #(gp.summary.meta.archived, gp.summary.meta.pinned),
      #(True, False),
    ),
  )
  use _ <- result.try(
    expect_eq(
      "c1 archived+unpinned",
      #(gc1.summary.meta.archived, gc1.summary.meta.pinned),
      #(True, False),
    ),
  )
  use _ <- result.try(
    expect_eq(
      "g1 archived+unpinned",
      #(gg1.summary.meta.archived, gg1.summary.meta.pinned),
      #(True, False),
    ),
  )
  use _ <- result.try(
    expect_eq(
      "s-ord active+pinned",
      #(gord.summary.meta.archived, gord.summary.meta.pinned),
      #(False, True),
    ),
  )

  // Unarchive p -> symmetric recursive cascade restores p, c1, g1.
  use _ <- result.try(expect_ok("unarchive p", s.unarchive("p")))
  use up <- result.try(expect_ok("get p unarchived", s.get_thread("p")))
  use uc1 <- result.try(expect_ok("get c1 unarchived", s.get_thread("c1")))
  use ug1 <- result.try(expect_ok("get g1 unarchived", s.get_thread("g1")))
  use _ <- result.try(
    expect_eq(
      "subtree unarchived",
      #(
        up.summary.meta.archived,
        uc1.summary.meta.archived,
        ug1.summary.meta.archived,
      ),
      #(False, False, False),
    ),
  )

  // ON DELETE SET NULL on bot delete: c1 survives with bot_id = None and
  // frozen model/provider intact.
  use _ <- result.try(expect_ok("delete bot b1", s.delete_bot("b1")))
  use c1_after_bot <- result.try(expect_ok(
    "get c1 after delete_bot",
    s.get_thread("c1"),
  ))
  use _ <- result.try(expect_eq(
    "c1 bot_id nulled",
    c1_after_bot.summary.meta.bot_id,
    None,
  ))
  use _ <- result.try(expect_eq(
    "c1 model preserved",
    c1_after_bot.summary.model,
    "alias-1",
  ))
  use _ <- result.try(expect_eq(
    "c1 system_prompt preserved",
    c1_after_bot.system_prompt,
    "channel-bot-sys",
  ))

  // PruneNeverUsed: parent-with-children guard + env ceiling + age + pin + manual title.
  use _ <- result.try(expect_ok(
    "insert old-parent",
    s.insert_thread(make_summary("old-parent", "p1", None, None, old), "sys"),
  ))
  use _ <- result.try(expect_ok(
    "insert old-child under old-parent",
    s.insert_thread(
      store.StoredSummary(
        ..make_summary("old-child", "p1", Some("b2"), Some("old-parent"), old),
        message_count: 3,
      ),
      "sys",
    ),
  ))
  use _ <- result.try(expect_ok(
    "insert old-orphan",
    s.insert_thread(make_summary("old-orphan", "p1", None, None, old), "sys"),
  ))
  use _ <- result.try(expect_ok(
    "insert old-env (message_count 2 = never used)",
    s.insert_thread(
      store.StoredSummary(
        ..make_summary("old-env", "p1", None, None, old),
        workspace_root: Some("/srv/ws"),
        message_count: 2,
      ),
      "sys",
    ),
  ))
  use _ <- result.try(expect_ok(
    "insert old-env-used (message_count 3 = used)",
    s.insert_thread(
      store.StoredSummary(
        ..make_summary("old-env-used", "p1", None, None, old),
        workspace_root: Some("/srv/ws"),
        message_count: 3,
      ),
      "sys",
    ),
  ))
  use _ <- result.try(expect_ok(
    "insert old-pinned",
    s.insert_thread(
      store.StoredSummary(
        ..make_summary("old-pinned", "p1", None, None, old),
        meta: thread.ThreadMeta(..make_meta(None, None, old), pinned: True),
      ),
      "sys",
    ),
  ))
  use _ <- result.try(expect_ok(
    "insert old-manual-title",
    s.insert_thread(
      store.StoredSummary(
        ..make_summary("old-manual", "p1", None, None, old),
        meta: thread.ThreadMeta(
          ..make_meta(None, None, old),
          title: "keep",
          title_source: thread.ManualTitle,
        ),
      ),
      "sys",
    ),
  ))
  use _ <- result.try(expect_ok(
    "insert fresh-empty",
    s.insert_thread(make_summary("fresh-empty", "p1", None, None, now), "sys"),
  ))

  use pruned <- result.try(expect_ok("prune_never_used", s.prune_never_used()))
  use _ <- result.try(
    expect_eq("pruned ids exact", pruned, ["old-env", "old-orphan"]),
  )
  use _ <- result.try(expect_ok(
    "old-parent survived prune",
    s.get_thread("old-parent"),
  ))
  use _ <- result.try(expect_ok(
    "old-child survived prune",
    s.get_thread("old-child"),
  ))
  use _ <- result.try(expect_ok(
    "old-env-used survived prune",
    s.get_thread("old-env-used"),
  ))
  use _ <- result.try(expect_ok(
    "old-pinned survived prune",
    s.get_thread("old-pinned"),
  ))
  use _ <- result.try(expect_ok(
    "old-manual survived prune",
    s.get_thread("old-manual"),
  ))
  use _ <- result.try(expect_ok(
    "fresh-empty survived prune",
    s.get_thread("fresh-empty"),
  ))

  // Delete p -> ON DELETE CASCADE deletes p, c1, g1; s-ord stays.
  use _ <- result.try(expect_ok("delete_thread p", s.delete_thread("p")))
  use _ <- result.try(expect_err("p gone", s.get_thread("p")))
  use _ <- result.try(expect_err("c1 cascaded", s.get_thread("c1")))
  use _ <- result.try(expect_err("g1 cascaded", s.get_thread("g1")))
  use _ <- result.try(expect_ok("s-ord untouched", s.get_thread("s-ord")))
  Ok(Nil)
}

// ---------------------------------------------------------------------------
// Case 4: Workspace lifecycle, cascade tombstones, shared bot ws & GC
// ---------------------------------------------------------------------------

fn case_workspace_lifecycle_and_gc(s: Store) -> Result(Nil, String) {
  use _ <- result.try(seed_base(s))
  let now = timing.wall_now_s()
  let old = now - 3600
  let root = "/srv/ws"

  let env_thread = fn(id: String, parent: Option(String), ts: Int, count: Int) {
    store.StoredSummary(
      ..make_summary(id, "p1", None, parent, ts),
      workspace_root: Some(root),
      workspaces: Some(store.ThreadWorkspaces(
        workspace_id: "ws-thread-" <> id,
        rel_path: "threads/" <> id,
        tmp_id: Some("ws-tmp-" <> id),
        tmp_rel_path: Some("tmp/" <> id),
      )),
      message_count: count,
    )
  }

  // Cascade delete tombstones parent + child thread & tmp workspaces.
  use _ <- result.try(expect_ok(
    "insert t1",
    s.insert_thread(env_thread("t1", None, now, 3), "sys"),
  ))
  use _ <- result.try(expect_ok(
    "insert t2 under t1",
    s.insert_thread(env_thread("t2", Some("t1"), now, 3), "sys"),
  ))
  use _ <- result.try(expect_ok(
    "insert live sibling t3",
    s.insert_thread(env_thread("t3", None, now, 3), "sys"),
  ))

  // delete_workspace on a LIVE workspace must be a no-op.
  use _ <- result.try(expect_ok(
    "delete_workspace on live row is no-op",
    s.delete_workspace("ws-thread-t3"),
  ))
  use t3_still <- result.try(expect_ok(
    "t3 still has workspace",
    s.get_thread("t3"),
  ))
  use _ <- result.try(expect_eq(
    "t3 workspace intact",
    t3_still.summary.workspaces,
    Some(store.ThreadWorkspaces(
      workspace_id: "ws-thread-t3",
      rel_path: "threads/t3",
      tmp_id: Some("ws-tmp-t3"),
      tmp_rel_path: Some("tmp/t3"),
    )),
  ))

  use tombstoned <- result.try(expect_ok(
    "delete_thread t1",
    s.delete_thread("t1"),
  ))
  let expected_ids = ["ws-thread-t1", "ws-thread-t2", "ws-tmp-t1", "ws-tmp-t2"]
  use _ <- result.try(expect_eq(
    "t1 cascade tombstoned ids",
    list.map(tombstoned, fn(w) { w.id }),
    expected_ids,
  ))

  use pending <- result.try(expect_ok(
    "list_deleted_workspaces",
    s.list_deleted_workspaces(),
  ))
  use _ <- result.try(expect_eq(
    "list_deleted_workspaces sorted ids",
    list.map(pending, fn(w) { w.id }) |> list.sort(string.compare),
    expected_ids,
  ))

  // Delete one tombstoned workspace and verify it disappears from pending GC.
  use _ <- result.try(expect_ok(
    "delete_workspace ws-tmp-t1",
    s.delete_workspace("ws-tmp-t1"),
  ))
  use pending2 <- result.try(expect_ok(
    "list_deleted_workspaces after gc",
    s.list_deleted_workspaces(),
  ))
  use _ <- result.try(
    expect_eq(
      "ws-tmp-t1 removed",
      list.map(pending2, fn(w) { w.id }) |> list.sort(string.compare),
      ["ws-thread-t1", "ws-thread-t2", "ws-tmp-t2"],
    ),
  )

  // Shared BotWorkspace constraints, idempotent ensure_bot_workspace, & ref-counted tombstoning.
  use ensured1 <- result.try(expect_ok(
    "ensure_bot_workspace b1 creates row",
    s.ensure_bot_workspace("b1", root, "bots/b1", now),
  ))
  use _ <- result.try(expect_eq(
    "ensure_bot_workspace ref",
    ensured1,
    store.BotWorkspaceRef(id: "ws-bot-b1", root: root, rel_path: "bots/b1"),
  ))
  // Second call is idempotent and preserves the existing live row (even with a
  // different root passed in, mirroring a NEXUS_WORKSPACE_ROOT change).
  use ensured2 <- result.try(expect_ok(
    "ensure_bot_workspace b1 idempotent",
    s.ensure_bot_workspace("b1", "/other/root", "bots/b1", now + 10),
  ))
  use _ <- result.try(expect_eq(
    "ensure_bot_workspace returns original live row",
    ensured2,
    ensured1,
  ))
  let ws_b1 =
    store.StoredWorkspace(
      id: "ws-bot-b1",
      kind: store.BotWorkspace,
      root: root,
      rel_path: "bots/b1",
      thread_id: None,
      bot_id: Some("b1"),
      project_slug: None,
      created_at: now,
      last_used_at: None,
      deleted_at: None,
    )
  // Duplicate live BotWorkspace for b1 refused (workspace_bot_live).
  use _ <- result.try(expect_err(
    "duplicate live bot workspace refused",
    s.insert_workspace(
      store.StoredWorkspace(
        ..ws_b1,
        id: "ws-bot-b1-dup",
        rel_path: "bots/b1-dup",
      ),
    ),
  ))
  // Duplicate (root, rel_path) refused (workspace_path).
  use _ <- result.try(expect_err(
    "duplicate workspace_path refused",
    s.insert_workspace(
      store.StoredWorkspace(..ws_b1, id: "ws-bot-path-dup", bot_id: Some("b2")),
    ),
  ))

  // Unreferenced bot delete immediately tombstones ws-bot-b1.
  use b1_tomb <- result.try(expect_ok("delete_bot b1", s.delete_bot("b1")))
  use _ <- result.try(
    expect_eq(
      "b1 unreferenced ws tombstoned",
      list.map(b1_tomb, fn(w) { w.id }),
      ["ws-bot-b1"],
    ),
  )

  // Calling ensure_bot_workspace while ws-bot-b1 is tombstoned (pending GC)
  // fails closed instead of resurrecting or leaking the tombstoned row.
  use _ <- result.try(expect_ok(
    "re-insert bot b1 for tombstoned ensure check",
    s.insert_bot(make_bot("b1", "Bot One Reborn", "p1")),
  ))
  use _ <- result.try(expect_err(
    "ensure_bot_workspace fails closed on tombstoned row",
    s.ensure_bot_workspace("b1", root, "bots/b1", now + 20),
  ))

  // Referenced bot workspace stays live across delete_bot until last thread dies.
  let ws_b2 =
    store.StoredWorkspace(
      id: "ws-bot-b2",
      kind: store.BotWorkspace,
      root: root,
      rel_path: "bots/b2",
      thread_id: None,
      bot_id: Some("b2"),
      project_slug: None,
      created_at: now,
      last_used_at: None,
      deleted_at: None,
    )
  use _ <- result.try(expect_ok("insert ws-bot-b2", s.insert_workspace(ws_b2)))
  let shared_thread = fn(id: String) {
    store.StoredSummary(
      ..make_summary(id, "p1", Some("b2"), None, now),
      workspace_root: Some(root),
      workspaces: Some(store.ThreadWorkspaces(
        workspace_id: "ws-bot-b2",
        rel_path: "bots/b2",
        tmp_id: Some("ws-tmp-" <> id),
        tmp_rel_path: Some("tmp/" <> id),
      )),
      message_count: 3,
    )
  }
  use _ <- result.try(expect_ok(
    "insert tb1",
    s.insert_thread(shared_thread("tb1"), "sys"),
  ))
  use _ <- result.try(expect_ok(
    "insert tb2",
    s.insert_thread(shared_thread("tb2"), "sys"),
  ))

  use b2_tomb <- result.try(expect_ok(
    "delete_bot b2 (still referenced)",
    s.delete_bot("b2"),
  ))
  use _ <- result.try(expect_eq("b2 ws stays live", b2_tomb, []))

  use tb1_tomb <- result.try(expect_ok(
    "delete_thread tb1",
    s.delete_thread("tb1"),
  ))
  use _ <- result.try(
    expect_eq("tb1 tombstones only tmp", list.map(tb1_tomb, fn(w) { w.id }), [
      "ws-tmp-tb1",
    ]),
  )

  use tb2_tomb <- result.try(expect_ok(
    "delete_thread tb2 (last ref)",
    s.delete_thread("tb2"),
  ))
  use _ <- result.try(
    expect_eq(
      "tb2 tombstones orphaned bot ws + tmp",
      list.map(tb2_tomb, fn(w) { w.id }),
      ["ws-bot-b2", "ws-tmp-tb2"],
    ),
  )

  // prune_never_used also tombstones workspaces of pruned env threads.
  use _ <- result.try(expect_ok(
    "insert stale never-used env thread",
    s.insert_thread(env_thread("t-stale", None, old, 2), "sys"),
  ))
  use pruned <- result.try(expect_ok("prune_never_used", s.prune_never_used()))
  use _ <- result.try(expect_eq("t-stale pruned", pruned, ["t-stale"]))
  use pending3 <- result.try(expect_ok(
    "list_deleted_workspaces after prune",
    s.list_deleted_workspaces(),
  ))
  let pending3_ids = list.map(pending3, fn(w) { w.id })
  use _ <- result.try(expect_true(
    "ws-thread-t-stale tombstoned",
    list.contains(pending3_ids, "ws-thread-t-stale"),
  ))
  expect_true(
    "ws-tmp-t-stale tombstoned",
    list.contains(pending3_ids, "ws-tmp-t-stale"),
  )
}

// ---------------------------------------------------------------------------
// Case 5: Metadata guards & timestamp round-trips
// ---------------------------------------------------------------------------

fn case_metadata_guards_and_timestamps(s: Store) -> Result(Nil, String) {
  use _ <- result.try(seed_base(s))

  use _ <- result.try(expect_ok(
    "insert t1",
    s.insert_thread(
      make_summary("t1", "p1", Some("b1"), None, test_epoch),
      "sys",
    ),
  ))
  use _ <- result.try(expect_ok(
    "insert t2",
    s.insert_thread(
      make_summary("t2", "p1", Some("b1"), None, test_epoch),
      "sys",
    ),
  ))
  use _ <- result.try(expect_ok(
    "insert t3",
    s.insert_thread(
      make_summary("t3", "p1", Some("b1"), None, test_epoch),
      "sys",
    ),
  ))

  // auto_title applies once on untouched auto default, then refuses.
  use a1 <- result.try(expect_ok(
    "auto_title first",
    s.auto_title("t1", "Heuristic"),
  ))
  use _ <- result.try(expect_eq("auto_title first applied", a1, True))
  use a2 <- result.try(expect_ok(
    "auto_title second",
    s.auto_title("t1", "Second"),
  ))
  use _ <- result.try(expect_eq("auto_title second refused", a2, False))
  use a_missing <- result.try(expect_ok(
    "auto_title missing",
    s.auto_title("nope", "X"),
  ))
  use _ <- result.try(expect_eq(
    "auto_title missing returns False",
    a_missing,
    False,
  ))

  // auto_meta_upgrade replaces auto title + tags while both sources stay auto.
  use u1 <- result.try(expect_ok(
    "auto_meta_upgrade first",
    s.auto_meta_upgrade("t1", "Model Title", ["alpha", "beta"]),
  ))
  use _ <- result.try(expect_eq("upgrade 1 applied", u1, True))
  use t1_u1 <- result.try(expect_ok("get t1 after u1", s.get_thread("t1")))
  use _ <- result.try(expect_eq(
    "t1 title",
    t1_u1.summary.meta.title,
    "Model Title",
  ))
  use _ <- result.try(
    expect_eq("t1 tags", t1_u1.summary.meta.tags, ["alpha", "beta"]),
  )
  use _ <- result.try(expect_eq(
    "t1 title_source still auto",
    t1_u1.summary.meta.title_source,
    thread.AutoTitle,
  ))
  use _ <- result.try(expect_eq(
    "t1 tags_source still auto",
    t1_u1.summary.meta.tags_source,
    thread.AutoTags,
  ))

  // Manual rename closes auto_meta_upgrade forever on t2.
  use _ <- result.try(expect_ok(
    "set_title t2",
    s.set_title("t2", "Custom Name"),
  ))
  use u2 <- result.try(expect_ok(
    "auto_meta_upgrade refused after manual title",
    s.auto_meta_upgrade("t2", "Sneaky", ["bad"]),
  ))
  use _ <- result.try(expect_eq("u2 refused", u2, False))
  use t2 <- result.try(expect_ok("get t2", s.get_thread("t2")))
  use _ <- result.try(expect_eq(
    "t2 title kept",
    t2.summary.meta.title,
    "Custom Name",
  ))
  use _ <- result.try(expect_eq("t2 tags untouched", t2.summary.meta.tags, []))
  use _ <- result.try(expect_eq(
    "t2 title_source manual",
    t2.summary.meta.title_source,
    thread.ManualTitle,
  ))

  // Manual set_tags atomically sets tags, tags_manual, and ManualTags — and
  // closes auto_meta_upgrade on BOTH title and tags for t3.
  use _ <- result.try(expect_ok(
    "set_tags t3",
    s.set_tags("t3", ["mine", "pinned-tag"]),
  ))
  use u3 <- result.try(expect_ok(
    "auto_meta_upgrade refused after manual tags",
    s.auto_meta_upgrade("t3", "Sneaky Title", ["auto-tag"]),
  ))
  use _ <- result.try(expect_eq("u3 refused", u3, False))
  use t3 <- result.try(expect_ok("get t3", s.get_thread("t3")))
  use _ <- result.try(expect_eq("t3 title untouched", t3.summary.meta.title, ""))
  use _ <- result.try(
    expect_eq("t3 tags", t3.summary.meta.tags, ["mine", "pinned-tag"]),
  )
  use _ <- result.try(
    expect_eq("t3 tags_manual", t3.summary.meta.tags_manual, [
      "mine",
      "pinned-tag",
    ]),
  )
  use _ <- result.try(expect_eq(
    "t3 tags_source manual",
    t3.summary.meta.tags_source,
    thread.ManualTags,
  ))

  // Unknown thread id on auto_meta_upgrade returns Ok(False).
  use u_missing <- result.try(expect_ok(
    "auto_meta_upgrade missing",
    s.auto_meta_upgrade("nope", "X", []),
  ))
  use _ <- result.try(expect_eq(
    "auto_meta_upgrade missing returns False",
    u_missing,
    False,
  ))

  // Pin & archive-clears-pin + created_at epoch preservation.
  use _ <- result.try(expect_ok("set_pinned t1 True", s.set_pinned("t1", True)))
  use t1_pinned <- result.try(expect_ok("get t1 pinned", s.get_thread("t1")))
  use _ <- result.try(expect_eq(
    "t1 pinned",
    t1_pinned.summary.meta.pinned,
    True,
  ))
  use _ <- result.try(expect_ok("archive t1", s.archive("t1")))
  use t1_arch <- result.try(expect_ok("get t1 archived", s.get_thread("t1")))
  use _ <- result.try(
    expect_eq(
      "t1 archived clears pin",
      #(t1_arch.summary.meta.archived, t1_arch.summary.meta.pinned),
      #(True, False),
    ),
  )
  expect_eq(
    "t1 created_at exact epoch",
    t1_arch.summary.meta.created_at,
    test_epoch,
  )
}

// ---------------------------------------------------------------------------
// Case 6: Providers & bots (ciphertext, replace_key, guards, CI uniqueness)
// ---------------------------------------------------------------------------

fn case_providers_and_bots(s: Store) -> Result(Nil, String) {
  let key_bytes = bit_array.from_string(test_crypto_key)
  use env1 <- result.try(expect_ok(
    "encrypt env1",
    crypto.encrypt(key_bytes, "p1", "sk-secret-1")
      |> result.map_error(string.inspect),
  ))
  use env2 <- result.try(expect_ok(
    "encrypt env2",
    crypto.encrypt(key_bytes, "p1", "sk-secret-2")
      |> result.map_error(string.inspect),
  ))

  use _ <- result.try(expect_ok(
    "insert keyed p1",
    s.insert_provider(make_provider("p1", "OpenAI", Some(env1))),
  ))
  use _ <- result.try(expect_ok(
    "insert keyless p2",
    s.insert_provider(make_provider("p2", "Local", None)),
  ))
  // Duplicate id & name refused.
  use _ <- result.try(expect_err(
    "duplicate provider id",
    s.insert_provider(make_provider("p1", "Other", None)),
  ))
  use _ <- result.try(expect_err(
    "duplicate provider name",
    s.insert_provider(make_provider("p3", "OpenAI", None)),
  ))
  use _ <- result.try(expect_err("get unknown provider", s.get_provider("nope")))

  // Ciphertext round-trip & decrypt under AAD.
  use p1 <- result.try(expect_ok("get p1", s.get_provider("p1")))
  use _ <- result.try(expect_eq(
    "p1 ciphertext exact",
    p1.api_key_encrypted,
    Some(env1),
  ))
  use plain1 <- result.try(case p1.api_key_encrypted {
    Some(stored_env) ->
      expect_ok(
        "p1 decrypt under AAD",
        crypto.decrypt(key_bytes, "p1", stored_env)
          |> result.map_error(string.inspect),
      )
    None -> Error("p1 ciphertext unexpectedly None")
  })
  use _ <- result.try(expect_eq("p1 decrypted plaintext", plain1, "sk-secret-1"))
  use p2 <- result.try(expect_ok("get p2", s.get_provider("p2")))
  use _ <- result.try(expect_eq("p2 keyless", p2.api_key_encrypted, None))
  use all_p <- result.try(expect_ok("list_providers", s.list_providers()))
  use _ <- result.try(
    expect_eq("list_providers id-ordered", list.map(all_p, fn(p) { p.id }), [
      "p1",
      "p2",
    ]),
  )

  // update_provider with replace_key=False keeps envelope, key_version, created_at, dialect.
  use _ <- result.try(expect_ok(
    "update p1 replace_key=False",
    s.update_provider(
      store.StoredProvider(
        ..make_provider("p1", "OpenAI-Renamed", None),
        base_url: "http://new.test/v1",
        key_version: 99,
        dialect: "mutated",
        enabled: False,
        created_at: 9_999_999_999,
        updated_at: 9_999_999_999,
      ),
      False,
    ),
  ))
  use p1_kept <- result.try(expect_ok(
    "get p1 after keep-key update",
    s.get_provider("p1"),
  ))
  use _ <- result.try(expect_eq("p1 renamed", p1_kept.name, "OpenAI-Renamed"))
  use _ <- result.try(expect_eq(
    "p1 base_url updated",
    p1_kept.base_url,
    "http://new.test/v1",
  ))
  use _ <- result.try(expect_eq(
    "p1 key kept",
    p1_kept.api_key_encrypted,
    Some(env1),
  ))
  use _ <- result.try(expect_eq("p1 key_version kept", p1_kept.key_version, 1))
  use _ <- result.try(expect_eq("p1 dialect kept", p1_kept.dialect, "openai"))
  use _ <- result.try(expect_eq(
    "p1 created_at kept",
    p1_kept.created_at,
    test_epoch,
  ))
  use _ <- result.try(expect_true(
    "p1 updated_at bumped",
    p1_kept.updated_at > test_epoch && p1_kept.updated_at < 9_999_999_999,
  ))
  use _ <- result.try(expect_eq("p1 enabled false", p1_kept.enabled, False))

  // Rename collision refused and leaves p1 unchanged.
  use _ <- result.try(expect_err(
    "update provider rename collision",
    s.update_provider(make_provider("p1", "Local", None), False),
  ))
  use p1_after_collision <- result.try(expect_ok(
    "get p1 after rename collision",
    s.get_provider("p1"),
  ))
  use _ <- result.try(expect_eq(
    "p1 unchanged after rename collision",
    p1_after_collision.name,
    "OpenAI-Renamed",
  ))

  // replace_key=True replaces envelope, then clears to keyless (None).
  use _ <- result.try(expect_ok(
    "update p1 replace_key=True env2",
    s.update_provider(
      store.StoredProvider(
        ..make_provider("p1", "OpenAI-Renamed", Some(env2)),
        key_version: 2,
      ),
      True,
    ),
  ))
  use p1_rot <- result.try(expect_ok("get p1 rotated", s.get_provider("p1")))
  use _ <- result.try(expect_eq("p1 env2", p1_rot.api_key_encrypted, Some(env2)))
  use _ <- result.try(expect_eq("p1 version 2", p1_rot.key_version, 2))

  use _ <- result.try(expect_ok(
    "update p1 replace_key=True None",
    s.update_provider(
      store.StoredProvider(
        ..make_provider("p1", "OpenAI-Renamed", None),
        key_version: 3,
      ),
      True,
    ),
  ))
  use p1_none <- result.try(expect_ok("get p1 keyless", s.get_provider("p1")))
  use _ <- result.try(expect_eq(
    "p1 now keyless",
    p1_none.api_key_encrypted,
    None,
  ))
  use _ <- result.try(expect_eq("p1 version 3", p1_none.key_version, 3))

  // Bots: tools tri-state (None vs Some([]) vs Some([...])), CI-unique name,
  // allow_inbound, workspace policies, FK guards.
  let b1 =
    bot.Bot(
      ..make_bot("b1", "Researcher", "p1"),
      system_prompt: None,
      tools: Some([]),
      mcp_servers: ["github"],
      allow_inbound: False,
      workspace_mode: bot.WorkspaceBot,
      workspace_net: bot.NetProxy,
      workspace_domains: ["api.github.com", "*.pypi.org"],
    )
  use _ <- result.try(expect_ok("insert b1", s.insert_bot(b1)))
  use _ <- result.try(expect_err(
    "bot CI duplicate name refused",
    s.insert_bot(make_bot("b2", "researcher", "p1")),
  ))
  use _ <- result.try(expect_err(
    "bot unknown provider refused",
    s.insert_bot(make_bot("b2", "Other", "p-nope")),
  ))
  use got_b1 <- result.try(expect_ok("get b1", s.get_bot("b1")))
  use _ <- result.try(expect_eq(
    "b1 system_prompt None",
    got_b1.system_prompt,
    None,
  ))
  use _ <- result.try(expect_eq("b1 tools Some([])", got_b1.tools, Some([])))
  use _ <- result.try(
    expect_eq("b1 mcp_servers", got_b1.mcp_servers, ["github"]),
  )
  use _ <- result.try(expect_eq(
    "b1 allow_inbound False",
    got_b1.allow_inbound,
    False,
  ))
  use _ <- result.try(expect_eq(
    "b1 workspace_mode Bot",
    got_b1.workspace_mode,
    bot.WorkspaceBot,
  ))
  use _ <- result.try(expect_eq(
    "b1 workspace_net Proxy",
    got_b1.workspace_net,
    bot.NetProxy,
  ))
  use _ <- result.try(
    expect_eq("b1 workspace_domains", got_b1.workspace_domains, [
      "api.github.com",
      "*.pypi.org",
    ]),
  )

  // Update bot across tools & workspace policy states and verify created_at preserved.
  use _ <- result.try(expect_ok(
    "update b1",
    s.update_bot(
      bot.Bot(
        ..b1,
        name: "Analyst",
        system_prompt: Some("Custom sys"),
        tools: Some(["web_search", "http_fetch"]),
        mcp_servers: ["github", "linear"],
        allow_inbound: True,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetHost,
        workspace_domains: [],
        created_at: 9_999_999_999,
        updated_at: 9_999_999_999,
      ),
    ),
  ))
  use got_b1_u <- result.try(expect_ok("get b1 updated", s.get_bot("b1")))
  use _ <- result.try(expect_eq("b1 name updated", got_b1_u.name, "Analyst"))
  use _ <- result.try(expect_eq(
    "b1 system_prompt Some",
    got_b1_u.system_prompt,
    Some("Custom sys"),
  ))
  use _ <- result.try(expect_eq(
    "b1 tools explicit",
    got_b1_u.tools,
    Some(["web_search", "http_fetch"]),
  ))
  use _ <- result.try(
    expect_eq("b1 mcp_servers updated", got_b1_u.mcp_servers, [
      "github",
      "linear",
    ]),
  )
  use _ <- result.try(expect_eq(
    "b1 allow_inbound True",
    got_b1_u.allow_inbound,
    True,
  ))
  use _ <- result.try(expect_eq(
    "b1 workspace_mode updated",
    got_b1_u.workspace_mode,
    bot.WorkspaceThread,
  ))
  use _ <- result.try(expect_eq(
    "b1 workspace_net updated",
    got_b1_u.workspace_net,
    bot.NetHost,
  ))
  use _ <- result.try(
    expect_eq("b1 workspace_domains cleared", got_b1_u.workspace_domains, []),
  )
  use _ <- result.try(expect_eq(
    "b1 created_at preserved",
    got_b1_u.created_at,
    test_epoch,
  ))
  use _ <- result.try(expect_true(
    "b1 updated_at bumped strictly past created_at",
    got_b1_u.updated_at > test_epoch && got_b1_u.updated_at < 9_999_999_999,
  ))

  // Switch b1.tools back to None (default sentinel).
  use _ <- result.try(expect_ok(
    "update b1 tools None",
    s.update_bot(bot.Bot(..got_b1_u, tools: None)),
  ))
  use got_b1_def <- result.try(expect_ok(
    "get b1 default tools",
    s.get_bot("b1"),
  ))
  use _ <- result.try(expect_eq("b1 tools None", got_b1_def.tools, None))

  // Bot context_window roundtrip (set -> clear -> CHECK violation < 4096).
  use _ <- result.try(expect_ok(
    "update b1 context_window 65536",
    s.update_bot(bot.Bot(..got_b1_def, context_window: Some(65_536))),
  ))
  use got_b1_cw <- result.try(expect_ok(
    "get b1 context_window",
    s.get_bot("b1"),
  ))
  use _ <- result.try(expect_eq(
    "b1 context_window 65536",
    got_b1_cw.context_window,
    Some(65_536),
  ))
  use _ <- result.try(expect_err(
    "update b1 context_window below 4096 rejected",
    s.update_bot(bot.Bot(..got_b1_cw, context_window: Some(4095))),
  ))
  use _ <- result.try(expect_ok(
    "update b1 context_window cleared",
    s.update_bot(bot.Bot(..got_b1_cw, context_window: None)),
  ))
  use got_b1_cw_none <- result.try(expect_ok(
    "get b1 context_window cleared",
    s.get_bot("b1"),
  ))
  use _ <- result.try(expect_eq(
    "b1 context_window None",
    got_b1_cw_none.context_window,
    None,
  ))

  // Provider delete guard: blocked by bot AND by thread; counts match.
  use _ <- result.try(expect_ok(
    "insert thread pinning p1",
    s.insert_thread(
      store.StoredSummary(
        ..make_summary("t1", "p1", Some("b1"), None, test_epoch),
        context_window: Some(32_768),
      ),
      "sys",
    ),
  ))
  use _ <- result.try(expect_err(
    "insert thread context_window below 4096 rejected",
    s.insert_thread(
      store.StoredSummary(
        ..make_summary("t1-bad", "p1", Some("b1"), None, test_epoch),
        context_window: Some(2048),
      ),
      "sys",
    ),
  ))
  let _ = s.set_last_context_tokens("t1", 12_345)
  use got_t1 <- result.try(expect_ok("get thread t1", s.get_thread("t1")))
  use _ <- result.try(expect_eq(
    "t1 context_window preserved",
    got_t1.summary.context_window,
    Some(32_768),
  ))
  use _ <- result.try(expect_eq(
    "t1 last_context_tokens persisted",
    got_t1.summary.last_context_tokens,
    Some(12_345),
  ))
  use tc <- result.try(expect_ok(
    "count_threads_for_provider",
    s.count_threads_for_provider("p1"),
  ))
  use _ <- result.try(expect_eq("thread count 1", tc, 1))
  use bc <- result.try(expect_ok(
    "count_bots_for_provider",
    s.count_bots_for_provider("p1"),
  ))
  use _ <- result.try(expect_eq("bot count 1", bc, 1))
  use bc2 <- result.try(expect_ok(
    "count_bots_for_provider p2",
    s.count_bots_for_provider("p2"),
  ))
  use _ <- result.try(expect_eq("bot count p2 0", bc2, 0))
  use _ <- result.try(expect_err(
    "delete_provider blocked by thread+bot",
    s.delete_provider("p1"),
  ))

  use _ <- result.try(expect_ok("delete thread t1", s.delete_thread("t1")))
  use _ <- result.try(expect_err(
    "delete_provider still blocked by bot",
    s.delete_provider("p1"),
  ))

  use _ <- result.try(expect_ok("delete bot b1", s.delete_bot("b1")))
  use _ <- result.try(expect_ok(
    "delete_provider succeeds once unreferenced",
    s.delete_provider("p1"),
  ))
  expect_err("p1 deleted", s.get_provider("p1"))
}

// ---------------------------------------------------------------------------
// Case 7: Nodes, per-thread name scoping, idle sweep, grants & cascades
// ---------------------------------------------------------------------------

fn case_nodes_and_pairing_grants(s: Store) -> Result(Nil, String) {
  use _ <- result.try(seed_base(s))
  let now = timing.wall_now_s()
  let ten_days_ago = now - 10 * 86_400

  use _ <- result.try(expect_ok(
    "insert t1",
    s.insert_thread(make_summary("t1", "p1", Some("b1"), None, now), "sys"),
  ))
  use _ <- result.try(expect_ok(
    "insert t2",
    s.insert_thread(make_summary("t2", "p1", Some("b1"), None, now), "sys"),
  ))

  let n1 =
    node.Node(
      id: "n1",
      thread_id: "t1",
      name: "laptop",
      token_hash: "hash-1",
      created_at: ten_days_ago,
      last_seen_at: None,
    )
  // Same node name allowed on a DIFFERENT thread (per-thread uniqueness).
  let n2 =
    node.Node(
      id: "n2",
      thread_id: "t2",
      name: "laptop",
      token_hash: "hash-2",
      created_at: ten_days_ago,
      last_seen_at: None,
    )
  let n3 =
    node.Node(
      id: "n3",
      thread_id: "t2",
      name: "fresh-box",
      token_hash: "hash-3",
      created_at: now,
      last_seen_at: None,
    )
  use _ <- result.try(expect_ok("insert n1", s.insert_node(n1)))
  use _ <- result.try(expect_ok(
    "insert n2 (same name, diff thread)",
    s.insert_node(n2),
  ))
  use _ <- result.try(expect_ok("insert n3", s.insert_node(n3)))

  // Duplicate (thread_id, name), duplicate id, and unknown thread refused.
  use _ <- result.try(expect_err(
    "duplicate (thread_id, name) refused",
    s.insert_node(node.Node(..n1, id: "n1-dup")),
  ))
  use _ <- result.try(expect_err(
    "duplicate node id refused",
    s.insert_node(node.Node(..n1, name: "other")),
  ))
  use _ <- result.try(expect_err(
    "unknown thread_id on node refused",
    s.insert_node(node.Node(..n1, id: "n-bad", thread_id: "t-nope", name: "x")),
  ))

  // Scoped lookup & list ordering.
  use got_n1 <- result.try(expect_ok(
    "get_thread_node t1 laptop",
    s.get_thread_node("t1", "laptop"),
  ))
  use _ <- result.try(expect_eq("got n1 exact", got_n1, n1))
  use _ <- result.try(expect_err(
    "get_thread_node wrong thread",
    s.get_thread_node("t1", "fresh-box"),
  ))
  use _ <- result.try(expect_err(
    "get_thread_node ghost",
    s.get_thread_node("t1", "ghost"),
  ))
  use all_n <- result.try(expect_ok("list_nodes", s.list_nodes()))
  use _ <- result.try(
    expect_eq("list_nodes id-ordered", list.map(all_n, fn(n) { n.id }), [
      "n1",
      "n2",
      "n3",
    ]),
  )

  // Touch n2 -> last_seen_at becomes recent, so idle sweep deletes ONLY n1.
  use _ <- result.try(expect_ok("touch_node n2", s.touch_node("n2")))
  use touched_n2 <- result.try(expect_ok(
    "get touched n2",
    s.get_thread_node("t2", "laptop"),
  ))
  use _ <- result.try(case touched_n2.last_seen_at {
    Some(ts) -> expect_true("n2 last_seen_at recent", ts >= now - 60)
    None -> Error("n2 last_seen_at should be Some after touch")
  })

  use swept <- result.try(expect_ok(
    "delete_idle_nodes(7)",
    s.delete_idle_nodes(7),
  ))
  use _ <- result.try(
    expect_eq("swept idle node names", list.sort(swept, string.compare), [
      "laptop",
    ]),
  )
  use _ <- result.try(expect_err("n1 swept", s.get_thread_node("t1", "laptop")))
  use _ <- result.try(expect_ok(
    "n2 kept (touched)",
    s.get_thread_node("t2", "laptop"),
  ))
  use _ <- result.try(expect_ok(
    "n3 kept (fresh)",
    s.get_thread_node("t2", "fresh-box"),
  ))

  // Pairing grants: pinned, unpinned, expired sweep, touch increment, delete.
  let g_exp =
    node.Grant(
      id: "g1",
      code_hash: "ch-1",
      thread_id: Some("t2"),
      created_at: now - 7200,
      expires_at: now - 3600,
      use_count: 0,
      last_used_at: None,
    )
  let g_live =
    node.Grant(
      id: "g2",
      code_hash: "ch-2",
      thread_id: Some("t2"),
      created_at: now,
      expires_at: now + 3600,
      use_count: 0,
      last_used_at: None,
    )
  let g_unpinned =
    node.Grant(
      id: "g3",
      code_hash: "ch-3",
      thread_id: None,
      created_at: now,
      expires_at: now + 3600,
      use_count: 0,
      last_used_at: None,
    )
  use _ <- result.try(expect_ok("insert g1", s.insert_node_grant(g_exp)))
  use _ <- result.try(expect_ok("insert g2", s.insert_node_grant(g_live)))
  use _ <- result.try(expect_ok(
    "insert g3 (unpinned)",
    s.insert_node_grant(g_unpinned),
  ))
  use _ <- result.try(expect_err(
    "duplicate grant id",
    s.insert_node_grant(g_live),
  ))
  use _ <- result.try(expect_err(
    "unknown thread on grant",
    s.insert_node_grant(
      node.Grant(..g_live, id: "g-bad", thread_id: Some("t-nope")),
    ),
  ))

  use _ <- result.try(expect_ok("touch g2 #1", s.touch_node_grant("g2")))
  use _ <- result.try(expect_ok("touch g2 #2", s.touch_node_grant("g2")))
  use _ <- result.try(expect_ok(
    "delete_expired_node_grants",
    s.delete_expired_node_grants(),
  ))

  use grants_after <- result.try(expect_ok(
    "list_node_grants",
    s.list_node_grants(),
  ))
  use _ <- result.try(
    expect_eq(
      "only live grants remain",
      list.map(grants_after, fn(g) { #(g.id, g.use_count) }),
      [#("g2", 2), #("g3", 0)],
    ),
  )
  use _ <- result.try(case grants_after {
    [g2_row, _] ->
      case g2_row.last_used_at {
        Some(ts) -> expect_true("g2 last_used_at recent", ts >= now - 60)
        None -> Error("g2 last_used_at should be Some after touch")
      }
    _ -> Error("expected 2 grants")
  })

  // Delete thread t2 -> CASCADEs n2, n3 and pinned grant g2, leaving unpinned g3.
  use _ <- result.try(expect_ok("delete_thread t2", s.delete_thread("t2")))
  use nodes_after <- result.try(expect_ok(
    "list_nodes after t2 delete",
    s.list_nodes(),
  ))
  use _ <- result.try(expect_eq("t2 nodes cascaded", nodes_after, []))
  use grants_final <- result.try(expect_ok(
    "list_node_grants after t2 delete",
    s.list_node_grants(),
  ))
  use _ <- result.try(
    expect_eq(
      "pinned g2 cascaded, unpinned g3 kept",
      list.map(grants_final, fn(g) { g.id }),
      ["g3"],
    ),
  )

  // Idempotent deletes on grants & nodes.
  use _ <- result.try(expect_ok(
    "delete_node_grant g3",
    s.delete_node_grant("g3"),
  ))
  use _ <- result.try(expect_ok(
    "delete_node_grant missing",
    s.delete_node_grant("g3"),
  ))
  use _ <- result.try(expect_ok(
    "delete_node missing",
    s.delete_node("n-missing"),
  ))
  use grants_empty <- result.try(expect_ok(
    "list_node_grants empty",
    s.list_node_grants(),
  ))
  expect_eq("all grants gone", grants_empty, [])
}

// ---------------------------------------------------------------------------
// Case 8: Context compaction atomic persistence, ordering & cascade delete
// ---------------------------------------------------------------------------

fn case_compaction_atomic_persistence_and_cascade(
  s: Store,
) -> Result(Nil, String) {
  use _ <- result.try(seed_base(s))

  let summary =
    store.StoredSummary(
      ..make_summary("tc1", "p1", Some("b1"), None, test_epoch),
      context_window: Some(32_768),
    )
  use _ <- result.try(expect_ok(
    "insert thread tc1",
    s.insert_thread(summary, "System prompt."),
  ))

  // Build two turns WITHOUT committing the second turn beforehand:
  // `record_compaction` must atomically flush uncommitted messages up to the
  // transcript length, insert the compaction row, and update
  // `thread.last_context_tokens` in a single transaction.
  let tr1 =
    transcript.new("alias-1", "System prompt.")
    |> transcript.append_user("first question")
    |> transcript.stamp(test_epoch + 10)
    |> transcript.append_assistant("first answer")
    |> transcript.stamp(test_epoch + 11)
  s.commit("tc1", tr1)

  let tr2 =
    tr1
    |> transcript.append_user("second question")
    |> transcript.stamp(test_epoch + 20)
    |> transcript.append_assistant("second answer")
    |> transcript.stamp(test_epoch + 21)

  let cp1 =
    transcript.Compaction(
      cutoff_index: 3,
      summary: "## Goal & Constraints\nKeep going.",
      roster_snapshot: Some("Attached environments: workspace, laptop."),
      focus: Some("retain file paths"),
      trigger: transcript.ManualCompact,
      before_tokens: Some(4200),
      after_tokens: Some(900),
      created_at: test_epoch + 30,
    )
  s.record_compaction("tc1", tr2, cp1)

  // Uncommitted messages from tr2 were atomically flushed before the checkpoint.
  use rows <- result.try(expect_ok("load_messages tc1", s.load_messages("tc1")))
  use _ <- result.try(expect_eq("flushed 4 rows", list.length(rows), 4))
  use stored <- result.try(expect_ok("get_thread tc1", s.get_thread("tc1")))
  use _ <- result.try(expect_eq(
    "message_count updated",
    stored.summary.message_count,
    transcript.length(tr2),
  ))
  use _ <- result.try(expect_eq(
    "last_context_tokens updated",
    stored.summary.last_context_tokens,
    Some(900),
  ))

  // Second checkpoint with None optional fields + AutoCompact trigger.
  let cp2 =
    transcript.Compaction(
      cutoff_index: 5,
      summary: "## Goal & Constraints\nMerged summary.",
      roster_snapshot: None,
      focus: None,
      trigger: transcript.AutoCompact,
      before_tokens: None,
      after_tokens: None,
      created_at: test_epoch + 60,
    )
  s.record_compaction("tc1", tr2, cp2)

  // After a None after_tokens checkpoint, last_context_tokens stays untouched.
  use stored2 <- result.try(expect_ok(
    "get_thread tc1 after cp2",
    s.get_thread("tc1"),
  ))
  use _ <- result.try(expect_eq(
    "last_context_tokens preserved on None",
    stored2.summary.last_context_tokens,
    Some(900),
  ))

  // load_compactions returns both checkpoints in ascending creation order.
  use loaded <- result.try(expect_ok(
    "load_compactions tc1",
    s.load_compactions("tc1"),
  ))
  use _ <- result.try(expect_eq("two checkpoints loaded", loaded, [cp1, cp2]))

  // Invalid cutoff_index (<= 0) fails the DB CHECK constraint and mock parity
  // guard and rolls back the entire transaction, including uncommitted
  // messages in `tr3`.
  let tr3 =
    tr2
    |> transcript.append_user("uncommitted question")
    |> transcript.stamp(test_epoch + 70)
    |> transcript.append_assistant("uncommitted answer")
    |> transcript.stamp(test_epoch + 71)
  let bad_cp = transcript.Compaction(..cp2, cutoff_index: 0)
  s.record_compaction("tc1", tr3, bad_cp)
  use loaded_after_err <- result.try(expect_ok(
    "load_compactions after error",
    s.load_compactions("tc1"),
  ))
  use _ <- result.try(
    expect_eq("checkpoints unchanged after failed insert", loaded_after_err, [
      cp1,
      cp2,
    ]),
  )
  use rows_after_err <- result.try(expect_ok(
    "load_messages after failed compaction",
    s.load_messages("tc1"),
  ))
  use _ <- result.try(expect_eq(
    "uncommitted message flush rolled back",
    list.length(rows_after_err),
    4,
  ))
  use stored_after_err <- result.try(expect_ok(
    "get_thread after failed compaction",
    s.get_thread("tc1"),
  ))
  use _ <- result.try(expect_eq(
    "message_count unchanged after failed compaction",
    stored_after_err.summary.message_count,
    transcript.length(tr2),
  ))

  // Deleting the thread cascades to thread_compaction.
  use _ <- result.try(expect_ok("delete_thread tc1", s.delete_thread("tc1")))
  use loaded_deleted <- result.try(expect_ok(
    "load_compactions after delete",
    s.load_compactions("tc1"),
  ))
  expect_eq("compactions cascaded", loaded_deleted, [])
}

fn case_accounts_and_sessions(s: Store) -> Result(Nil, String) {
  use c0 <- result.try(expect_ok("count_accounts empty", s.count_accounts()))
  use _ <- result.try(expect_eq("initial count 0", c0, 0))

  let now = timing.wall_now_s()
  let admin1 =
    auth.Account(
      id: "acct_c1",
      username: "AdminOne",
      password_hash: "pbkdf2-sha256$1000$AAAAAAAAAAAAAAAAAAAAAA==$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
      role: auth.Admin,
      disabled_at: None,
      created_at: now,
      updated_at: now,
    )
  let admin2 =
    auth.Account(
      id: "acct_c2",
      username: "admin_two",
      password_hash: admin1.password_hash,
      role: auth.Admin,
      disabled_at: None,
      created_at: now + 1,
      updated_at: now + 1,
    )

  // Atomic initial admin: first succeeds, second returns Ok(False).
  use ins1 <- result.try(expect_ok(
    "insert_initial_admin #1",
    s.insert_initial_admin(admin1),
  ))
  use _ <- result.try(expect_eq("initial admin inserted", ins1, True))
  use ins2 <- result.try(expect_ok(
    "insert_initial_admin #2",
    s.insert_initial_admin(admin2),
  ))
  use _ <- result.try(expect_eq("second initial admin skipped", ins2, False))

  // Case-insensitive lookup and unique username constraint.
  use by_name <- result.try(expect_ok(
    "get_account_by_username lower",
    s.get_account_by_username("adminone"),
  ))
  use _ <- result.try(case by_name {
    Some(acct) -> expect_eq("matched admin1 id", acct.id, "acct_c1")
    None -> Error("expected admin1 by lowercase username")
  })
  use _ <- result.try(expect_err(
    "duplicate case-insensitive username",
    s.insert_account(auth.Account(..admin2, username: "ADMINONE")),
  ))

  // Last-active-admin guard blocks demote, disable, and delete.
  use demote1 <- result.try(expect_ok(
    "demote sole admin",
    s.update_account_role("acct_c1", auth.Member, now + 10),
  ))
  use _ <- result.try(expect_eq("sole admin demote refused", demote1, False))
  use dis1 <- result.try(expect_ok(
    "disable sole admin",
    s.disable_account("acct_c1", now + 10),
  ))
  use _ <- result.try(expect_eq("sole admin disable refused", dis1, False))
  use del1 <- result.try(expect_ok(
    "delete sole admin",
    s.delete_account("acct_c1"),
  ))
  use _ <- result.try(expect_eq("sole admin delete refused", del1, False))

  // Adding a second active admin unlocks modifying the first.
  use _ <- result.try(expect_ok("insert admin2", s.insert_account(admin2)))
  use demote_ok <- result.try(expect_ok(
    "demote admin1 with admin2 present",
    s.update_account_role("acct_c1", auth.Member, now + 20),
  ))
  use _ <- result.try(expect_eq("admin1 demoted", demote_ok, True))

  // Sessions: insert, lookup, delete_other, disable cascades sessions, expiry sweep.
  let #(_tok1, sess1) = auth.mint_session("acct_c1", now, 100)
  let #(_tok2, sess2) = auth.mint_session("acct_c1", now, 500)
  use _ <- result.try(expect_ok("insert sess1", s.insert_account_session(sess1)))
  use _ <- result.try(expect_ok("insert sess2", s.insert_account_session(sess2)))
  use resolved1 <- result.try(expect_ok(
    "lookup sess1",
    s.get_account_session_by_token_hash(sess1.token_hash),
  ))
  use _ <- result.try(case resolved1 {
    Some(r) ->
      expect_eq("sess1 account username", r.account.username, "AdminOne")
    None -> Error("expected sess1 resolved")
  })

  use _ <- result.try(expect_ok(
    "delete_other_account_sessions",
    s.delete_other_account_sessions("acct_c1", sess2.id),
  ))
  use after_other1 <- result.try(expect_ok(
    "sess1 gone after delete_other",
    s.get_account_session_by_token_hash(sess1.token_hash),
  ))
  use _ <- result.try(expect_eq("sess1 deleted", after_other1, None))

  // Disabling acct_c1 immediately revokes sess2.
  use dis_member <- result.try(expect_ok(
    "disable member",
    s.disable_account("acct_c1", now + 30),
  ))
  use _ <- result.try(expect_eq("member disabled", dis_member, True))
  use after_dis <- result.try(expect_ok(
    "sess2 gone after disable",
    s.get_account_session_by_token_hash(sess2.token_hash),
  ))
  use _ <- result.try(expect_eq("sess2 revoked on disable", after_dis, None))

  // Expired session sweep removes expired rows while keeping live ones.
  let #(_tok3, sess_exp) = auth.mint_session("acct_c2", now - 200, 100)
  let #(_tok4, sess_live) = auth.mint_session("acct_c2", now, 3600)
  use _ <- result.try(expect_ok(
    "insert expired session",
    s.insert_account_session(sess_exp),
  ))
  use _ <- result.try(expect_ok(
    "insert live session",
    s.insert_account_session(sess_live),
  ))
  use _ <- result.try(expect_ok(
    "delete_expired_account_sessions",
    s.delete_expired_account_sessions(now),
  ))
  use exp_after <- result.try(expect_ok(
    "expired session swept",
    s.get_account_session_by_token_hash(sess_exp.token_hash),
  ))
  use _ <- result.try(expect_eq("expired gone", exp_after, None))
  use live_after <- result.try(expect_ok(
    "live session kept",
    s.get_account_session_by_token_hash(sess_live.token_hash),
  ))
  case live_after {
    Some(_) -> Ok(Nil)
    None -> Error("expected live session to survive expiry sweep")
  }
}

fn case_api_keys(s: Store) -> Result(Nil, String) {
  let now = timing.wall_now_s()
  let admin =
    auth.Account(
      id: "acct_k1",
      username: "key_admin",
      password_hash: "pbkdf2-sha256$1000$AAAAAAAAAAAAAAAAAAAAAA==$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
      role: auth.Admin,
      disabled_at: None,
      created_at: now,
      updated_at: now,
    )
  let member =
    auth.Account(
      id: "acct_k2",
      username: "key_member",
      password_hash: admin.password_hash,
      role: auth.Member,
      disabled_at: None,
      created_at: now + 1,
      updated_at: now + 1,
    )
  use _ <- result.try(expect_ok("insert admin", s.insert_account(admin)))
  use _ <- result.try(expect_ok("insert member", s.insert_account(member)))

  // FK violation for unknown account.
  let #(_tok_bad, bad_key) =
    auth.mint_api_key("acct_missing", "orphan", auth.ReadOnly, now, None)
  use _ <- result.try(expect_err(
    "insert_api_key unknown account",
    s.insert_api_key(bad_key),
  ))

  let #(_tok1, key1) =
    auth.mint_api_key("acct_k1", "ci-bot", auth.Admin, now, None)
  let #(_tok2, key2) =
    auth.mint_api_key(
      "acct_k1",
      "ro-script",
      auth.ReadOnly,
      now + 5,
      Some(now + 3600),
    )
  let #(_tok3, key3) =
    auth.mint_api_key("acct_k2", "member-cli", auth.Member, now + 10, None)

  use _ <- result.try(expect_ok("insert key1", s.insert_api_key(key1)))
  use _ <- result.try(expect_ok("insert key2", s.insert_api_key(key2)))
  use _ <- result.try(expect_ok("insert key3", s.insert_api_key(key3)))

  // Duplicate token_hash refused.
  use _ <- result.try(expect_err(
    "duplicate token_hash",
    s.insert_api_key(auth.ApiKeyRecord(..key1, id: "key_dup_hash")),
  ))

  // Per-account listing is newest first.
  use k1_list <- result.try(expect_ok(
    "list_api_keys_for_account acct_k1",
    s.list_api_keys_for_account("acct_k1"),
  ))
  use _ <- result.try(
    expect_eq("acct_k1 keys newest first", list.map(k1_list, fn(k) { k.id }), [
      key2.id,
      key1.id,
    ]),
  )

  // Admin all-keys listing includes all accounts, newest first.
  use all_list <- result.try(expect_ok(
    "list_all_api_keys",
    s.list_all_api_keys(),
  ))
  use _ <- result.try(
    expect_eq("all keys newest first", list.map(all_list, fn(k) { k.id }), [
      key3.id,
      key2.id,
      key1.id,
    ]),
  )

  // Lookup by token_hash joins account + key and preserves nullable expires_at / last_used_at.
  use got2 <- result.try(expect_ok(
    "get_api_key_by_token_hash key2",
    s.get_api_key_by_token_hash(key2.token_hash),
  ))
  use _ <- result.try(case got2 {
    Some(resolved) -> {
      use _ <- result.try(expect_eq("resolved key id", resolved.key.id, key2.id))
      use _ <- result.try(expect_eq(
        "resolved key expires_at",
        resolved.key.expires_at,
        Some(now + 3600),
      ))
      use _ <- result.try(expect_eq(
        "resolved key last_used_at none",
        resolved.key.last_used_at,
        None,
      ))
      expect_eq(
        "resolved account username",
        resolved.account.username,
        "key_admin",
      )
    }
    None -> Error("expected key2 resolved")
  })

  // Touch updates last_used_at and never moves it backwards on older timestamps.
  use _ <- result.try(expect_ok(
    "touch_api_key key2",
    s.touch_api_key(key2.id, now + 50),
  ))
  use _ <- result.try(expect_ok(
    "touch_api_key key2 older timestamp ignored",
    s.touch_api_key(key2.id, now + 10),
  ))
  use got2_touched <- result.try(expect_ok(
    "get_api_key_by_token_hash after touch",
    s.get_api_key_by_token_hash(key2.token_hash),
  ))
  use _ <- result.try(case got2_touched {
    Some(r) ->
      expect_eq("last_used_at updated", r.key.last_used_at, Some(now + 50))
    None -> Error("expected key2 after touch")
  })

  // delete_api_key_for_account enforces ownership.
  use wrong_owner <- result.try(expect_ok(
    "delete_api_key_for_account wrong owner",
    s.delete_api_key_for_account(key1.id, "acct_k2"),
  ))
  use _ <- result.try(expect_eq("wrong owner refused", wrong_owner, False))
  use right_owner <- result.try(expect_ok(
    "delete_api_key_for_account right owner",
    s.delete_api_key_for_account(key1.id, "acct_k1"),
  ))
  use _ <- result.try(expect_eq("right owner deleted", right_owner, True))

  // Admin delete_api_key removes any key and returns False when already gone.
  use del2 <- result.try(expect_ok(
    "delete_api_key key2",
    s.delete_api_key(key2.id),
  ))
  use _ <- result.try(expect_eq("key2 deleted", del2, True))
  use del2_again <- result.try(expect_ok(
    "delete_api_key key2 again",
    s.delete_api_key(key2.id),
  ))
  use _ <- result.try(expect_eq("key2 already gone", del2_again, False))

  // Deleting an account cascades to its api_key rows.
  use del_member <- result.try(expect_ok(
    "delete member",
    s.delete_account("acct_k2"),
  ))
  use _ <- result.try(expect_eq("member deleted", del_member, True))
  use after_cascade <- result.try(expect_ok(
    "key3 gone after account delete",
    s.get_api_key_by_token_hash(key3.token_hash),
  ))
  expect_eq("key3 cascaded", after_cascade, None)
}

fn case_mcp_servers_and_oauth(s: Store) -> Result(Nil, String) {
  let key = bit_array.from_string("0123456789abcdef0123456789abcdef")
  let now = timing.wall_now_s()

  // Missing OAuth row returns Ok(None).
  use initial <- result.try(expect_ok(
    "get_mcp_server_oauth missing",
    s.get_mcp_server_oauth("ha"),
  ))
  use _ <- result.try(expect_eq("missing oauth is None", initial, None))

  // CHECK constraint: stdio + oauth is rejected.
  let bad_stdio_oauth =
    store.StoredMcpServer(
      name: "bad_stdio",
      enabled: True,
      transport: "stdio",
      auth_mode: "oauth",
      command: Some("./mcp"),
      args_json: "[]",
      env_encrypted: None,
      url: None,
      headers_encrypted: None,
      timeout_ms: None,
      key_version: 1,
      created_at: now,
      updated_at: now,
    )
  use _ <- result.try(expect_err(
    "stdio with oauth rejected",
    s.upsert_mcp_server(bad_stdio_oauth),
  ))

  // CHECK constraint: unknown auth_mode is rejected.
  let bad_auth_mode =
    store.StoredMcpServer(
      name: "bad_mode",
      enabled: True,
      transport: "http",
      auth_mode: "mtls",
      command: None,
      args_json: "[]",
      env_encrypted: None,
      url: Some("https://ha.example.com/api/mcp/assist"),
      headers_encrypted: None,
      timeout_ms: None,
      key_version: 1,
      created_at: now,
      updated_at: now,
    )
  use _ <- result.try(expect_err(
    "unknown auth_mode rejected",
    s.upsert_mcp_server(bad_auth_mode),
  ))

  // FK constraint: orphan mcp_server_oauth row is rejected.
  let orphan =
    store.StoredMcpServerOAuth(
      mcp_server_name: "ha",
      client_id: Some("https://nexus.example.com/oauth/client.json"),
      authorization_endpoint: Some("https://ha.example.com/auth/authorize"),
      token_endpoint: Some("https://ha.example.com/auth/token"),
      scopes: "",
      secrets_encrypted: None,
      token_expires_at: None,
      key_version: 1,
      updated_at: now,
    )
  use _ <- result.try(expect_err(
    "orphan oauth rejected",
    s.upsert_mcp_server_oauth(orphan),
  ))

  // Insert HTTP server "ha" first, then stdio server "fs" (which sorts
  // before "ha") so list_mcp_servers proves ORDER BY name rather than
  // insertion order.
  let ha =
    store.StoredMcpServer(
      name: "ha",
      enabled: True,
      transport: "http",
      auth_mode: "oauth",
      command: None,
      args_json: "[]",
      env_encrypted: None,
      url: Some("https://ha.example.com/api/mcp/assist"),
      headers_encrypted: None,
      timeout_ms: Some(15_000),
      key_version: 1,
      created_at: now,
      updated_at: now,
    )
  let fs =
    store.StoredMcpServer(
      name: "fs",
      enabled: True,
      transport: "stdio",
      auth_mode: "headers",
      command: Some("./mcp-fs"),
      args_json: "[]",
      env_encrypted: None,
      url: None,
      headers_encrypted: None,
      timeout_ms: None,
      key_version: 1,
      created_at: now,
      updated_at: now,
    )
  use _ <- result.try(expect_ok("upsert ha", s.upsert_mcp_server(ha)))
  use _ <- result.try(expect_ok("upsert fs", s.upsert_mcp_server(fs)))

  use servers <- result.try(expect_ok("list_mcp_servers", s.list_mcp_servers()))
  use _ <- result.try(
    expect_eq(
      "list_mcp_servers ordered by name",
      list.map(servers, fn(row) { row.name }),
      ["fs", "ha"],
    ),
  )
  use ha_row <- result.try(case servers {
    [_, row] -> Ok(row)
    other ->
      Error(
        "expected 2 mcp_servers, got " <> string.inspect(list.length(other)),
      )
  })
  use _ <- result.try(expect_eq("ha auth_mode", ha_row.auth_mode, "oauth"))

  // Conflict re-upsert updates mutable fields while preserving original
  // created_at (ON CONFLICT ... DO UPDATE omits created_at).
  let ha_reupsert =
    store.StoredMcpServer(
      ..ha,
      timeout_ms: Some(20_000),
      created_at: now + 999,
      updated_at: now + 10,
    )
  use _ <- result.try(expect_ok(
    "re-upsert ha",
    s.upsert_mcp_server(ha_reupsert),
  ))
  use servers_after_reupsert <- result.try(expect_ok(
    "list_mcp_servers after re-upsert",
    s.list_mcp_servers(),
  ))
  use ha_after <- result.try(case servers_after_reupsert {
    [_, row] -> Ok(row)
    other ->
      Error(
        "expected 2 mcp_servers after re-upsert, got "
        <> string.inspect(list.length(other)),
      )
  })
  use _ <- result.try(expect_eq(
    "re-upsert preserves created_at",
    ha_after.created_at,
    now,
  ))
  use _ <- result.try(expect_true(
    "re-upsert sets updated_at >= created_at",
    ha_after.updated_at >= now,
  ))
  use _ <- result.try(expect_eq(
    "re-upsert updates timeout_ms",
    ha_after.timeout_ms,
    Some(20_000),
  ))

  // Upsert OAuth row with ciphertext and expiry, then verify round-trip.
  let secrets_plain =
    "{\"access_token\":\"at1\",\"refresh_token\":\"rt1\",\"client_secret\":null}"
  let assert Ok(secrets_ct) =
    crypto.encrypt(key, "mcp_server_oauth:ha", secrets_plain)
  let oauth1 =
    store.StoredMcpServerOAuth(
      mcp_server_name: "ha",
      client_id: Some("https://nexus.example.com/oauth/client.json"),
      authorization_endpoint: Some("https://ha.example.com/auth/authorize"),
      token_endpoint: Some("https://ha.example.com/auth/token"),
      scopes: "read write",
      secrets_encrypted: Some(secrets_ct),
      token_expires_at: Some(now + 1800),
      key_version: 1,
      updated_at: now,
    )
  use _ <- result.try(expect_ok(
    "upsert_mcp_server_oauth 1",
    s.upsert_mcp_server_oauth(oauth1),
  ))
  use got1 <- result.try(expect_ok(
    "get_mcp_server_oauth 1",
    s.get_mcp_server_oauth("ha"),
  ))
  use _ <- result.try(expect_eq("oauth1 round-trip", got1, Some(oauth1)))

  // Conflict upsert overwrites and clears optional columns to NULL.
  let oauth2 =
    store.StoredMcpServerOAuth(
      mcp_server_name: "ha",
      client_id: None,
      authorization_endpoint: None,
      token_endpoint: Some("https://ha.example.com/auth/token"),
      scopes: "",
      secrets_encrypted: None,
      token_expires_at: None,
      key_version: 2,
      updated_at: now + 60,
    )
  use _ <- result.try(expect_ok(
    "upsert_mcp_server_oauth 2",
    s.upsert_mcp_server_oauth(oauth2),
  ))
  use got2 <- result.try(expect_ok(
    "get_mcp_server_oauth 2",
    s.get_mcp_server_oauth("ha"),
  ))
  use _ <- result.try(expect_eq("oauth2 round-trip", got2, Some(oauth2)))

  // Explicit delete_mcp_server_oauth removes row but keeps parent server.
  use _ <- result.try(expect_ok(
    "delete_mcp_server_oauth",
    s.delete_mcp_server_oauth("ha"),
  ))
  use after_del <- result.try(expect_ok(
    "get after delete_mcp_server_oauth",
    s.get_mcp_server_oauth("ha"),
  ))
  use _ <- result.try(expect_eq("oauth deleted", after_del, None))

  // Re-insert OAuth row and verify ON DELETE CASCADE from delete_mcp_server.
  use _ <- result.try(expect_ok(
    "upsert_mcp_server_oauth for cascade",
    s.upsert_mcp_server_oauth(oauth1),
  ))
  use _ <- result.try(expect_ok("delete_mcp_server", s.delete_mcp_server("ha")))
  use after_cascade <- result.try(expect_ok(
    "get after parent delete",
    s.get_mcp_server_oauth("ha"),
  ))
  expect_eq("oauth cascaded on parent delete", after_cascade, None)
}

// ---------------------------------------------------------------------------
// Case 12: Projects CRUD, soft-delete slug reservation, & shared workspaces
// ---------------------------------------------------------------------------

fn case_projects_and_workspaces(s: Store) -> Result(Nil, String) {
  let now = test_epoch
  let root = "/srv/ws"

  // Empty at start.
  use initial <- result.try(expect_ok("list_projects empty", s.list_projects()))
  use _ <- result.try(expect_eq("initial projects empty", initial, []))
  use missing <- result.try(expect_ok(
    "get_project missing",
    s.get_project("alpha"),
  ))
  use _ <- result.try(expect_eq("missing project is None", missing, None))

  // Insert two projects and verify ordering (lower(name), slug).
  let zeta =
    project.Project(
      slug: "zeta",
      name: "Zeta",
      brief: "Zeta brief",
      archived_at: None,
      created_at: now,
      updated_at: now,
    )
  let alpha =
    project.Project(
      slug: "alpha",
      name: "alpha",
      brief: "",
      archived_at: None,
      created_at: now,
      updated_at: now,
    )
  use ins1 <- result.try(expect_ok(
    "insert_project zeta",
    s.insert_project(zeta),
  ))
  use _ <- result.try(expect_true("zeta inserted", ins1))
  use ins2 <- result.try(expect_ok(
    "insert_project alpha",
    s.insert_project(alpha),
  ))
  use _ <- result.try(expect_true("alpha inserted", ins2))

  // Duplicate live slug returns Ok(False).
  use dup <- result.try(expect_ok(
    "duplicate slug insert",
    s.insert_project(alpha),
  ))
  use _ <- result.try(expect_eq("duplicate slug refused", dup, False))

  use listed <- result.try(expect_ok("list_projects", s.list_projects()))
  use _ <- result.try(
    expect_eq(
      "projects ordered by lower(name), slug",
      list.map(listed, fn(p) { p.slug }),
      ["alpha", "zeta"],
    ),
  )

  // Update mutable name & brief.
  use upd <- result.try(expect_ok(
    "update_project alpha",
    s.update_project("alpha", "Alpha Prime", "Updated brief", now + 10),
  ))
  use _ <- result.try(expect_true("update_project applied", upd))
  use got_alpha <- result.try(expect_ok(
    "get_project alpha",
    s.get_project("alpha"),
  ))
  use _ <- result.try(expect_eq(
    "updated alpha round-trips",
    got_alpha,
    Some(
      project.Project(
        ..alpha,
        name: "Alpha Prime",
        brief: "Updated brief",
        updated_at: now + 10,
      ),
    ),
  ))

  // Archive (idempotent timestamp) and restore.
  use arch1 <- result.try(expect_ok(
    "archive_project alpha",
    s.archive_project("alpha", now + 20),
  ))
  use _ <- result.try(expect_true("archive_project applied", arch1))
  use arch2 <- result.try(expect_ok(
    "archive_project alpha idempotent",
    s.archive_project("alpha", now + 30),
  ))
  use _ <- result.try(expect_true("archive_project idempotent ok", arch2))
  use got_archived <- result.try(expect_ok(
    "get archived alpha",
    s.get_project("alpha"),
  ))
  use _ <- result.try(expect_eq(
    "archived_at preserved on second archive",
    option.map(got_archived, fn(p) { p.archived_at }),
    Some(Some(now + 20)),
  ))

  use unarch <- result.try(expect_ok(
    "unarchive_project alpha",
    s.unarchive_project("alpha", now + 40),
  ))
  use _ <- result.try(expect_true("unarchive_project applied", unarch))
  use got_restored <- result.try(expect_ok(
    "get restored alpha",
    s.get_project("alpha"),
  ))
  use _ <- result.try(expect_eq(
    "archived_at cleared on restore",
    option.map(got_restored, fn(p) { p.archived_at }),
    Some(None),
  ))

  // ensure_project_workspace: refuses unknown slug, idempotent for live slug.
  use _ <- result.try(expect_err(
    "ensure_project_workspace unknown slug refused",
    s.ensure_project_workspace("missing", root, "projects/missing", now),
  ))
  use ws1 <- result.try(expect_ok(
    "ensure_project_workspace alpha 1",
    s.ensure_project_workspace("alpha", root, "projects/alpha", now),
  ))
  use ws2 <- result.try(expect_ok(
    "ensure_project_workspace alpha 2",
    s.ensure_project_workspace(
      "alpha",
      "/other/root",
      "projects/alpha",
      now + 50,
    ),
  ))
  use _ <- result.try(expect_eq("ensure_project_workspace idempotent", ws2, ws1))

  // Insert a project thread + DM child sharing the live project workspace
  // (verifies `ws_main` skips inserting a duplicate 'thread' row for kind='project'
  // and that `project_slug` + `read_only` round-trip through get_thread/list_summaries).
  use _ <- result.try(seed_base(s))
  let proj_parent =
    store.StoredSummary(
      ..make_summary("t-proj", "p1", Some("b1"), None, now),
      meta: thread.ThreadMeta(
        ..make_meta(Some("b1"), None, now),
        pinned: True,
        project_slug: Some("alpha"),
      ),
      workspace_root: Some(root),
      workspaces: Some(store.ThreadWorkspaces(
        workspace_id: ws1.id,
        rel_path: ws1.rel_path,
        tmp_id: Some("ws-tmp-t-proj"),
        tmp_rel_path: Some("tmp/t-proj"),
      )),
    )
  let proj_dm =
    store.StoredSummary(
      ..make_summary("t-proj-dm", "p1", Some("b2"), Some("t-proj"), now),
      meta: thread.ThreadMeta(
        ..make_meta(Some("b2"), Some("t-proj"), now),
        project_slug: Some("alpha"),
      ),
      workspace_root: Some(root),
      workspaces: Some(store.ThreadWorkspaces(
        workspace_id: ws1.id,
        rel_path: ws1.rel_path,
        tmp_id: Some("ws-tmp-t-proj-dm"),
        tmp_rel_path: Some("tmp/t-proj-dm"),
      )),
    )
  use _ <- result.try(expect_ok(
    "insert project parent thread",
    s.insert_thread(proj_parent, "sys"),
  ))
  use _ <- result.try(expect_ok(
    "insert project DM child thread",
    s.insert_thread(proj_dm, "sys"),
  ))
  use got_parent <- result.try(expect_ok(
    "get_thread t-proj",
    s.get_thread("t-proj"),
  ))
  use _ <- result.try(
    expect_eq(
      "t-proj project_slug & read_only",
      #(got_parent.summary.meta.project_slug, got_parent.summary.meta.read_only),
      #(Some("alpha"), False),
    ),
  )
  use _ <- result.try(expect_eq(
    "t-proj bound to shared project workspace",
    option.map(got_parent.summary.workspaces, fn(w) { w.workspace_id }),
    Some(ws1.id),
  ))
  use #(listed_summaries, _skipped) <- result.try(expect_ok(
    "list_summaries project round-trip",
    s.list_summaries(),
  ))
  use _ <- result.try(expect_true(
    "t-proj listed with project_slug & not read_only",
    list.any(listed_summaries, fn(summary) {
      summary.id == "t-proj"
      && summary.meta.project_slug == Some("alpha")
      && summary.meta.read_only == False
    }),
  ))

  // Soft-delete alpha: archives + locks threads & DM subtree as read_only,
  // detaches workspace_id, tombstones workspace, hides from get/list, reserves slug.
  use del <- result.try(expect_ok(
    "delete_project alpha",
    s.delete_project("alpha", now + 60),
  ))
  let del_opt = case del {
    store.ProjectDeleted(d) -> Some(d)
    _ -> None
  }
  use _ <- result.try(expect_eq(
    "delete_project archives project threads + DM subtree",
    option.map(del_opt, fn(d) { d.archived_thread_ids }),
    Some(["t-proj", "t-proj-dm"]),
  ))
  use _ <- result.try(expect_eq(
    "delete_project tombstones workspace",
    option.map(del_opt, fn(d) {
      list.map(d.tombstoned_workspaces, fn(w) { w.id })
    }),
    Some(["ws-project-alpha"]),
  ))
  use locked_parent <- result.try(expect_ok(
    "get_thread t-proj after project delete",
    s.get_thread("t-proj"),
  ))
  use _ <- result.try(
    expect_eq(
      "t-proj archived, unpinned, read_only, provenance preserved, workspace detached",
      #(
        locked_parent.summary.meta.archived,
        locked_parent.summary.meta.pinned,
        locked_parent.summary.meta.read_only,
        locked_parent.summary.meta.project_slug,
        locked_parent.summary.workspaces,
      ),
      #(True, False, True, Some("alpha"), None),
    ),
  )
  // unarchive must refuse to restore read_only threads (SQL `and not read_only`).
  use _ <- result.try(expect_ok(
    "unarchive read_only t-proj",
    s.unarchive("t-proj"),
  ))
  use still_locked <- result.try(expect_ok(
    "get_thread t-proj after unarchive",
    s.get_thread("t-proj"),
  ))
  use _ <- result.try(expect_eq(
    "read_only thread stays archived after unarchive",
    still_locked.summary.meta.archived,
    True,
  ))
  use del_again <- result.try(expect_ok(
    "delete_project alpha second time",
    s.delete_project("alpha", now + 70),
  ))
  use _ <- result.try(expect_eq(
    "second delete_project returns ProjectNotFound",
    del_again,
    store.ProjectNotFound,
  ))
  use after_del <- result.try(expect_ok(
    "get_project deleted alpha",
    s.get_project("alpha"),
  ))
  use _ <- result.try(expect_eq("deleted project hidden", after_del, None))

  // Slug remains permanently reserved even after hard-deleting its workspace tombstone.
  use _ <- result.try(expect_ok(
    "hard-delete tombstoned project workspace",
    s.delete_workspace("ws-project-alpha"),
  ))
  use recreate <- result.try(expect_ok(
    "recreate deleted slug",
    s.insert_project(alpha),
  ))
  use _ <- result.try(expect_eq("deleted slug stays reserved", recreate, False))

  // Inserting a thread into a soft-deleted project must be refused atomically.
  let post_delete_thread =
    store.StoredSummary(
      ..make_summary("t-proj-after-del", "p1", Some("b1"), None, now + 75),
      meta: thread.ThreadMeta(
        ..make_meta(Some("b1"), None, now + 75),
        project_slug: Some("alpha"),
      ),
    )
  use _ <- result.try(expect_err(
    "insert_thread into deleted project refused",
    s.insert_thread(post_delete_thread, "sys"),
  ))

  // Stray ensure_project_workspace on a deleted project fails closed even after
  // boot GC has hard-deleted its workspace tombstone.
  expect_err(
    "ensure_project_workspace deleted slug refused",
    s.ensure_project_workspace("alpha", root, "projects/alpha", now + 80),
  )
}

// ---------------------------------------------------------------------------
// Case 12: Skills CRUD, bot_skill/bot_static_skill, atomic thread_skill CTE
// ---------------------------------------------------------------------------

fn case_skills_and_atomic_thread_skills(s: Store) -> Result(Nil, String) {
  use _ <- result.try(seed_base(s))

  let sk1 =
    skill.StoredSkill(
      id: "sk1",
      name: "deploy-app",
      description: "Deploy services safely",
      body: "# Deploy\nRun checks first.",
      bot_count: 0,
      created_at: test_epoch,
      updated_at: test_epoch,
    )
  let sk2 =
    skill.StoredSkill(
      id: "sk2",
      name: "triage-bug",
      description: "Triage incoming issues",
      body: "# Triage\nReproduce before fixing.",
      bot_count: 0,
      created_at: test_epoch + 1,
      updated_at: test_epoch + 1,
    )

  use _ <- result.try(expect_ok("insert sk1", s.insert_skill(sk1)))
  use _ <- result.try(expect_ok("insert sk2", s.insert_skill(sk2)))
  use _ <- result.try(expect_err(
    "duplicate skill name refused",
    s.insert_skill(skill.StoredSkill(..sk1, id: "sk3")),
  ))
  use _ <- result.try(expect_err(
    "uppercase skill name refused by check",
    s.insert_skill(skill.StoredSkill(..sk1, id: "sk4", name: "UpperCase")),
  ))

  use got1 <- result.try(expect_ok("get sk1", s.get_skill("sk1")))
  use _ <- result.try(expect_eq("sk1 name", got1.name, "deploy-app"))
  use _ <- result.try(expect_eq("sk1 body", got1.body, sk1.body))
  use _ <- result.try(expect_eq("sk1 initial bot_count", got1.bot_count, 0))

  // Update bot b1 with skill_mode = selected + DB sk1 + builtin:nexus.
  use b1 <- result.try(expect_ok("get b1", s.get_bot("b1")))
  let b1_updated =
    bot.Bot(..b1, skill_mode: bot.SkillsSelected, skill_ids: [
      "builtin:nexus",
      "sk1",
    ])
  use _ <- result.try(expect_ok("update b1 skills", s.update_bot(b1_updated)))
  // Re-updating b1 while retaining existing skill assignments must succeed
  // without a PK conflict on (bot_id, skill_id) or (bot_id, source, name).
  use _ <- result.try(expect_ok(
    "re-update b1 retaining skills",
    s.update_bot(bot.Bot(..b1_updated, description: "Retained skills")),
  ))
  use b1_after <- result.try(expect_ok("get b1 after update", s.get_bot("b1")))
  use _ <- result.try(expect_eq(
    "b1 skill_mode",
    b1_after.skill_mode,
    bot.SkillsSelected,
  ))
  use _ <- result.try(
    expect_eq("b1 skill_ids round-trip", b1_after.skill_ids, [
      "builtin:nexus",
      "sk1",
    ]),
  )

  // Bot referencing counts reflect both DB bot_skill and static bot_static_skill.
  use got1_counted <- result.try(expect_ok(
    "get sk1 counted",
    s.get_skill("sk1"),
  ))
  use _ <- result.try(expect_eq("sk1 bot_count = 1", got1_counted.bot_count, 1))
  use static_counts <- result.try(expect_ok(
    "list_static_skill_bot_counts",
    s.list_static_skill_bot_counts(),
  ))
  use _ <- result.try(
    expect_eq("builtin:nexus bot_count = 1", static_counts, [
      store.StaticSkillBotCount(
        source: skill.Builtin,
        name: "nexus",
        bot_count: 1,
      ),
    ]),
  )

  // Atomic insert_thread with DB + builtin thread_skill bindings.
  let bindings = [
    skill.ThreadSkill(name: "deploy-app", binding: skill.DbBinding(Some("sk1"))),
    skill.ThreadSkill(name: "nexus", binding: skill.BuiltinBinding("nexus")),
  ]
  let t_skills =
    store.StoredSummary(
      ..make_summary("t-skills", "p1", Some("b1"), None, test_epoch + 10),
      skills: bindings,
    )
  use _ <- result.try(expect_ok(
    "insert_thread with skills",
    s.insert_thread(t_skills, "sys + skills"),
  ))
  use got_t <- result.try(expect_ok(
    "get_thread t-skills",
    s.get_thread("t-skills"),
  ))
  use _ <- result.try(expect_eq(
    "get_thread skills round-trip",
    got_t.summary.skills,
    bindings,
  ))
  use listed_ts <- result.try(expect_ok(
    "list_thread_skills t-skills",
    s.list_thread_skills("t-skills"),
  ))
  use _ <- result.try(expect_eq(
    "list_thread_skills matches",
    listed_ts,
    bindings,
  ))

  // Atomicity / rollback: inserting a thread with a nonexistent DB skill_id
  // must fail and roll back the thread row (no half-thread).
  let bad_thread =
    store.StoredSummary(
      ..make_summary("t-bad-skill", "p1", Some("b1"), None, test_epoch + 11),
      skills: [
        skill.ThreadSkill(
          name: "ghost",
          binding: skill.DbBinding(Some("sk999")),
        ),
      ],
    )
  use _ <- result.try(expect_err(
    "insert_thread with unknown skill_id refused",
    s.insert_thread(bad_thread, "sys"),
  ))
  use _ <- result.try(expect_err(
    "rolled-back thread t-bad-skill does not exist",
    s.get_thread("t-bad-skill"),
  ))

  // Update skill sk1 (rename): thread_skill still points to sk1 by id.
  use updated_ok <- result.try(expect_ok(
    "update sk1 rename",
    s.update_skill(
      skill.StoredSkill(
        ..sk1,
        name: "deploy-v2",
        description: "Updated desc",
        body: "# Deploy v2",
      ),
    ),
  ))
  use _ <- result.try(expect_eq("update_skill returned True", updated_ok, True))
  use got1_renamed <- result.try(expect_ok(
    "get sk1 renamed",
    s.get_skill("sk1"),
  ))
  use _ <- result.try(expect_eq("sk1 renamed", got1_renamed.name, "deploy-v2"))

  // Skill files (Phase 2): upsert, list, list paths, get, replace, delete,
  // FK enforcement, and ON DELETE CASCADE on skill deletion.
  let sf1 =
    skill.StoredSkillFile(
      skill_id: "sk1",
      path: "scripts/deploy.sh",
      content: "#!/bin/sh\necho deploy\n",
      executable: True,
      updated_at: test_epoch + 20,
    )
  let sf2 =
    skill.StoredSkillFile(
      skill_id: "sk1",
      path: "references/api.md",
      content: "# API\nGET /health\n",
      executable: False,
      updated_at: test_epoch + 21,
    )
  use _ <- result.try(expect_ok("upsert sf1", s.upsert_skill_file(sf1)))
  use _ <- result.try(expect_ok("upsert sf2", s.upsert_skill_file(sf2)))
  use _ <- result.try(expect_err(
    "upsert skill_file for unknown skill refused by FK",
    s.upsert_skill_file(skill.StoredSkillFile(..sf1, skill_id: "sk999")),
  ))
  use paths <- result.try(expect_ok(
    "list_skill_file_paths sorted",
    s.list_skill_file_paths("sk1"),
  ))
  use _ <- result.try(
    expect_eq("skill_file paths ascending", paths, [
      "references/api.md",
      "scripts/deploy.sh",
    ]),
  )
  use all_files <- result.try(expect_ok(
    "list_skill_files non-empty round-trip",
    s.list_skill_files("sk1"),
  ))
  use _ <- result.try(
    expect_eq("list_skill_files full rows", all_files, [sf2, sf1]),
  )
  // Atomic insert_skill_with_files commits skill + files together, and rolls
  // back completely on duplicate file path.
  let sk_bulk =
    skill.StoredSkill(
      id: "sk-bulk",
      name: "bulk-skill",
      description: "Bulk import test",
      body: "# Bulk",
      bot_count: 0,
      created_at: test_epoch + 30,
      updated_at: test_epoch + 30,
    )
  let sf_bulk =
    skill.StoredSkillFile(
      skill_id: "sk-bulk",
      path: "references/a.md",
      content: "alpha\n",
      executable: False,
      updated_at: test_epoch + 30,
    )
  use _ <- result.try(expect_ok(
    "insert_skill_with_files atomic",
    s.insert_skill_with_files(sk_bulk, [sf_bulk]),
  ))
  use bulk_files <- result.try(expect_ok(
    "list_skill_files sk-bulk",
    s.list_skill_files("sk-bulk"),
  ))
  use _ <- result.try(
    expect_eq("sk-bulk files persisted", bulk_files, [sf_bulk]),
  )
  use _ <- result.try(expect_err(
    "insert_skill_with_files rolls back on duplicate file path",
    s.insert_skill_with_files(
      skill.StoredSkill(..sk_bulk, id: "sk-bulk-bad", name: "bulk-bad"),
      [sf_bulk, sf_bulk],
    ),
  ))
  use _ <- result.try(expect_err(
    "rolled-back sk-bulk-bad does not exist",
    s.get_skill("sk-bulk-bad"),
  ))
  use got_sf1 <- result.try(expect_ok(
    "get_skill_file sf1",
    s.get_skill_file("sk1", "scripts/deploy.sh"),
  ))
  use _ <- result.try(expect_eq("sf1 content", got_sf1.content, sf1.content))
  use _ <- result.try(expect_eq("sf1 executable", got_sf1.executable, True))

  // Upsert replaces existing file cleanly.
  let sf1_v2 =
    skill.StoredSkillFile(
      ..sf1,
      content: "#!/bin/sh\necho deploy v2\n",
      executable: False,
      updated_at: test_epoch + 22,
    )
  use _ <- result.try(expect_ok("upsert sf1 v2", s.upsert_skill_file(sf1_v2)))
  use got_sf1_v2 <- result.try(expect_ok(
    "get_skill_file sf1 v2",
    s.get_skill_file("sk1", "scripts/deploy.sh"),
  ))
  use _ <- result.try(expect_eq(
    "sf1 v2 content",
    got_sf1_v2.content,
    sf1_v2.content,
  ))
  use _ <- result.try(expect_eq(
    "sf1 v2 executable updated",
    got_sf1_v2.executable,
    False,
  ))
  use del_sf2 <- result.try(expect_ok(
    "delete_skill_file sf2",
    s.delete_skill_file("sk1", "references/api.md"),
  ))
  use _ <- result.try(expect_eq(
    "delete_skill_file returned True",
    del_sf2,
    True,
  ))
  use del_sf2_again <- result.try(expect_ok(
    "delete_skill_file missing returns False",
    s.delete_skill_file("sk1", "references/api.md"),
  ))
  use _ <- result.try(expect_eq(
    "delete_skill_file missing is False",
    del_sf2_again,
    False,
  ))

  // Delete skill sk1: ON DELETE CASCADE detaches bot_skill & removes
  // skill_file rows, ON DELETE SET NULL preserves thread_skill row with
  // skill_id = None.
  use deleted_ok <- result.try(expect_ok("delete sk1", s.delete_skill("sk1")))
  use _ <- result.try(expect_eq("delete_skill returned True", deleted_ok, True))
  use files_post_del <- result.try(expect_ok(
    "skill_file rows cascaded on skill delete",
    s.list_skill_files("sk1"),
  ))
  use _ <- result.try(
    expect_eq("sk1 has 0 skill_file rows after delete", files_post_del, []),
  )
  use b1_post_del <- result.try(expect_ok(
    "get b1 after sk1 delete",
    s.get_bot("b1"),
  ))
  use _ <- result.try(
    expect_eq(
      "b1 detached deleted sk1, kept builtin:nexus",
      b1_post_del.skill_ids,
      ["builtin:nexus"],
    ),
  )
  use ts_post_del <- result.try(expect_ok(
    "list_thread_skills after sk1 delete",
    s.list_thread_skills("t-skills"),
  ))
  use _ <- result.try(
    expect_eq("thread_skill nulled deleted sk1", ts_post_del, [
      skill.ThreadSkill(name: "deploy-app", binding: skill.DbBinding(None)),
      skill.ThreadSkill(name: "nexus", binding: skill.BuiltinBinding("nexus")),
    ]),
  )

  // Phase 3: ensure_skill_workspace + atomic tombstoning on thread delete.
  let now = test_epoch
  let skill_root = "/var/lib/nexus/workspaces"
  use _ <- result.try(expect_err(
    "ensure_skill_workspace refuses unknown thread",
    s.ensure_skill_workspace("no-such-thread", skill_root, "skills/none", now),
  ))
  use sws1 <- result.try(expect_ok(
    "ensure_skill_workspace t-skills 1",
    s.ensure_skill_workspace("t-skills", skill_root, "skills/t-skills", now),
  ))
  use _ <- result.try(expect_eq(
    "ensure_skill_workspace ref",
    sws1,
    store.SkillWorkspaceRef(
      id: "ws-skill-t-skills",
      root: skill_root,
      rel_path: "skills/t-skills",
    ),
  ))
  use sws2 <- result.try(expect_ok(
    "ensure_skill_workspace t-skills idempotent",
    s.ensure_skill_workspace(
      "t-skills",
      "/other/root",
      "skills/t-skills",
      now + 10,
    ),
  ))
  use _ <- result.try(expect_eq(
    "ensure_skill_workspace returns original live row",
    sws2,
    sws1,
  ))
  // Duplicate live SkillWorkspace for the same thread is refused
  // (`workspace_skill_live`).
  use _ <- result.try(expect_err(
    "duplicate live skill workspace refused",
    s.insert_workspace(store.StoredWorkspace(
      id: "ws-skill-t-skills-dup",
      kind: store.SkillWorkspace,
      root: skill_root,
      rel_path: "skills/t-skills-dup",
      thread_id: Some("t-skills"),
      bot_id: None,
      project_slug: None,
      created_at: now,
      last_used_at: None,
      deleted_at: None,
    )),
  ))

  use del_t_skills <- result.try(expect_ok(
    "delete_thread t-skills tombstones skill workspace",
    s.delete_thread("t-skills"),
  ))
  use _ <- result.try(expect_err(
    "deleted t-skills no longer exists",
    s.get_thread("t-skills"),
  ))
  use _ <- result.try(
    expect_eq(
      "delete_thread t-skills tombstoned ws-skill-t-skills",
      list.map(del_t_skills, fn(w) { w.id }),
      ["ws-skill-t-skills"],
    ),
  )
  use deleted_ws <- result.try(expect_ok(
    "list_deleted_workspaces includes ws-skill-t-skills",
    s.list_deleted_workspaces(),
  ))
  use _ <- result.try(expect_eq(
    "ws-skill-t-skills is pending GC",
    list.any(deleted_ws, fn(w) { w.id == "ws-skill-t-skills" }),
    True,
  ))
  expect_ok(
    "delete_workspace cleans tombstoned ws-skill-t-skills",
    s.delete_workspace("ws-skill-t-skills"),
  )
}
