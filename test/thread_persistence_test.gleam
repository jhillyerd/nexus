//// Phase 2 offline persistence tests, all through the in-memory store
//// seam (`test/store_mock`): hydrate rebuilds the transcript
//// byte-identically, write-behind commits land in order, metadata writes
//// through, replays are idempotent, and a full registry teardown +
//// re-boot (the mock store playing the external Postgres) restores a
//// thread whose request prefix is byte-identical and grows by suffix
//// only. No database, no network — plain `gleam test`.

import gleam/dict
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/otp/factory_supervisor
import gleam/string
import gleeunit/should
import nexus/bot
import nexus/bot_registry
import nexus/config
import nexus/llm/openai
import nexus/store
import nexus/support/log
import nexus/support/timing
import nexus/thread
import nexus/thread/loop
import nexus/thread/thread_registry
import nexus/thread/transcript.{type Options, type Transcript}
import nexus/tools
import store_mock

fn test_config() -> config.Config {
  config.Config(
    encryption_key: "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=",
    sse_first_response_timeout_ms: 1000,
    stream_idle_timeout_ms: 1000,
    http_bind: "127.0.0.1",
    http_port: 8080,
    ui_token: None,
    system_prompt: "frozen system prompt ZZ-SYS-ZZ",
    max_tool_iterations: 8,
    http_fetch_max_bytes: 20_000,
    http_fetch_timeout_ms: 2000,
    http_fetch_allow_private: False,
    web_fetch_max_raw_bytes: 1_048_576,
    web_fetch_default_chars: 12_000,
    web_fetch_max_chars: 32_000,
    web_fetch_max_decompressed_bytes: 8_388_608,
    web_fetch_cache_ttl_ms: 600_000,
    pg_host: "127.0.0.1",
    pg_port: 5433,
    pg_database: "nexus",
    pg_user: "nexus",
    pg_password: None,
    // Utility side-call on (the default): tests inject no-op fakes, and a
    // debounced failed attempt is invisible to event assertions.
    utility_enabled: True,
    utility_delay_ms: 1500,
    codemode: False,
    codemode_timeout_ms: 30_000,
    codemode_max_output_chars: 32_768,
    plugin_timeout_ms: 30_000,
    plugin_max_output_chars: 32_768,
    workspace_root: None,
    workspace_sandbox: config.SandboxNone,
    workspace_sandbox_bin: None,
    workspace_toolchain: None,
    workspace_state_dir: None,
    workspace_max_memory_mb: 1024,
    workspace_max_pids: 64,
    env_timeout_ms: 60_000,
    env_max_output_bytes: 100_000,
    node_idle_days: 7,
    log_level: log.Info,
    // Bots P3c: the delivery hop guard; 4 = the shipped default.
    max_bot_hops: 4,
    default_context_window: None,
    compaction_keep_tail_pct: 20,
    compaction_max_tokens: 4096,
    compaction_enabled: False,
    compaction_threshold_pct: 80,
    compaction_delay_ms: 1500,
    session_ttl_days: 30,
    secure_cookies: False,
    public_url: None,
  )
}

fn stats() -> openai.StreamStats {
  openai.StreamStats(
    ttft_ms: Some(1),
    duration_ms: 2,
    token_deltas: 1,
    reasoning_deltas: 0,
    tool_call_deltas: 0,
    events_parsed: 1,
    decode_errors: 0,
    saw_done: True,
    usage: None,
  )
}

/// Arguments JSON exactly as a model would emit it: whitespace inside,
/// keys in non-sorted order. Byte-stability of this string across a
/// store round-trip is the whole point (jsonb would normalize it).
const args_a = "{\"url\":  \"https://example.com/a?x=1\", \"limit\": 3}"

const args_b = "{\"q\": \"gleam  BEAM\",\"page\": 2}"

/// The production resolver's offline stand-in (same as the registry
/// suite's): the fixture provider resolves, anything else is unknown.
fn fixture_resolver() -> thread_registry.ResolveProvider {
  fn(id) {
    case id == store_mock.fixture_provider_id {
      True -> Ok(test_endpoint())
      False -> Error(thread_registry.ProviderUnknown)
    }
  }
}

fn test_endpoint() -> openai.Endpoint {
  openai.Endpoint(
    base_url: "https://provider.example/v1",
    api_key: None,
    sse_first_response_timeout_ms: 1000,
    stream_idle_timeout_ms: 1000,
  )
}

fn happy_runner(
  _endpoint,
  tr,
  _cancel,
  _delivery,
  _environment,
  on_event: fn(loop.LoopEvent) -> Nil,
) -> thread.TurnOutcome {
  on_event(loop.StreamEvent(openai.TokenDelta("hi")))
  thread.StreamDone(stats(), transcript.append_assistant(tr, "hi"))
}

/// A turn shaped like the real agent loop: one assistant message with
/// text AND two tool calls, tool results, then the final answer.
fn tool_round_runner(
  _endpoint,
  tr,
  _cancel,
  _delivery,
  _environment,
  on_event: fn(loop.LoopEvent) -> Nil,
) -> thread.TurnOutcome {
  on_event(loop.ToolCallAssembled("call_a", "http_fetch", args_a, None))
  on_event(loop.ToolCallAssembled("call_b", "web_search", args_b, None))
  on_event(loop.ToolResultEvent("call_a", "http_fetch", True, "fetched body"))
  on_event(loop.ToolResultEvent("call_b", "web_search", True, "search body"))
  let tr =
    tr
    |> transcript.append_assistant_tool_calls(
      text: Some("checking"),
      calls: [
        #("call_a", "http_fetch", args_a),
        #("call_b", "web_search", args_b),
      ],
      reasoning: None,
    )
    |> transcript.append_tool_result("call_a", "fetched body", ok: True)
    |> transcript.append_tool_result("call_b", "search body", ok: True)
    |> transcript.append_assistant("all done")
  thread.StreamDone(stats(), tr)
}

/// The encoding options the agent loop uses (stream on, frozen tools).
fn loop_options() -> Options {
  transcript.Options(
    ..transcript.default_options(),
    stream: True,
    tools: tools.default(test_config()) |> tools.schemas,
  )
}

// ---------------------------------------------------------------------------
// Pure mapper tests: transcript ⇄ rows
// ---------------------------------------------------------------------------

fn rich_transcript() -> Transcript {
  transcript.new("alias-1", test_config().system_prompt)
  |> transcript.append_user("first question")
  |> transcript.append_assistant("plain answer")
  |> transcript.append_user("go use tools")
  |> transcript.append_assistant_tool_calls(
    text: Some("checking"),
    calls: [
      #("call_a", "http_fetch", args_a),
      #("call_b", "web_search", args_b),
    ],
    reasoning: None,
  )
  |> transcript.append_tool_result("call_a", "fetched body", ok: True)
  |> transcript.append_tool_result("call_b", "search body", ok: True)
  |> transcript.append_assistant("all done")
}

pub fn rows_round_trip_is_byte_identical_test() {
  let tr = rich_transcript()
  let opts = loop_options()
  let body_before = transcript.request_body(tr, opts)

  // Rows for everything past the system prompt…
  let rows = store.transcript_rows(tr, 1)
  // …one assistant-with-two-calls message becomes three rows (text on the
  // first), each tool result its own row.
  should.equal(list.length(rows), 8)
  let rebuilt =
    store.transcript_from_rows("alias-1", test_config().system_prompt, rows)
  should.equal(transcript.request_body(rebuilt, opts), body_before)
  should.equal(transcript.length(rebuilt), transcript.length(tr))
}

pub fn rows_round_trip_without_call_text_test() {
  // An assistant tool-call message with NO text (the common case).
  let tr =
    transcript.new("alias-1", "sys")
    |> transcript.append_user("q")
    |> transcript.append_assistant_tool_calls(
      text: None,
      calls: [
        #("c1", "web_search", args_b),
      ],
      reasoning: None,
    )
    |> transcript.append_tool_result("c1", "r", ok: True)
  let rows = store.transcript_rows(tr, 1)
  let rebuilt = store.transcript_from_rows("alias-1", "sys", rows)
  should.equal(
    transcript.request_body(rebuilt, loop_options()),
    transcript.request_body(tr, loop_options()),
  )
}

pub fn transcript_rows_skip_persisted_prefix_test() {
  let tr = rich_transcript()
  // After persisting 4 messages (system + 3), the delta is the rest:
  // 4 messages whose row shapes total 5 rows (an assistant message with
  // two calls is two rows).
  let delta = store.transcript_rows(tr, 4)
  should.equal(list.length(delta), 5)
  // Rebuilding from ALL rows still needs the full row list: the delta
  // alone plus the skipped prefix reconstructs everything.
  let all = store.transcript_rows(tr, 1)
  should.equal(
    store.transcript_from_rows("alias-1", test_config().system_prompt, all)
      |> transcript.request_body(loop_options()),
    transcript.request_body(tr, loop_options()),
  )
  // has_delta guards the write-behind lane.
  should.be_true(store.has_delta(tr, 4))
  should.be_false(store.has_delta(tr, transcript.length(tr)))
  should.be_false(store.has_delta(tr, 99))
}

pub fn failed_tool_result_round_trips_through_rows_test() {
  // A failed call must survive both the write-behind (rows carry the
  // real tool_ok) and the rehydration read (sidecar restored), so a
  // reload or restart replay keeps the card red instead of laundering
  // it green.
  let tr =
    transcript.new("alias-1", "sys")
    |> transcript.append_user("q")
    |> transcript.append_assistant_tool_calls(
      text: None,
      calls: [#("c1", "http_fetch", "{\"url\":\"x\"}")],
      reasoning: None,
    )
    |> transcript.append_tool_result("c1", "{\"error\":\"boom\"}", ok: False)
  let rows = store.transcript_rows(tr, 1)
  let assert [_, _, store.ToolResultRow(ok: False, ..)] = rows

  // The rebuilt transcript restores the outcome at the tool message's
  // chronological index (user=1, assistant=2, tool=3).
  let rebuilt = store.transcript_from_rows("alias-1", "sys", rows)
  transcript.tool_result_at(rebuilt, 3) |> should.equal(Some(False))
  // Successes keep the same shape with the real ok.
  let ok_tr =
    transcript.new("alias-1", "sys")
    |> transcript.append_user("q")
    |> transcript.append_assistant_tool_calls(
      text: None,
      calls: [#("c1", "http_fetch", "{\"url\":\"x\"}")],
      reasoning: None,
    )
    |> transcript.append_tool_result("c1", "{\"status\":200}", ok: True)
  store.transcript_rows(ok_tr, 1)
  |> list.drop(2)
  |> list.first
  |> should.equal(
    Ok(store.ToolResultRow(
      call_id: "c1",
      name: "http_fetch",
      ok: True,
      content: "{\"status\":200}",
      at: None,
    )),
  )
}

// ---------------------------------------------------------------------------
// Registry + functional mock store
// ---------------------------------------------------------------------------

type Boot {
  Boot(
    registry: Subject(thread_registry.Msg),
    registry_pid: Pid,
    factory_pid: Pid,
  )
}

/// Boot a factory + registry over a given store seam, keeping the pids so
/// a test can tear the whole "VM" down while the store survives.
fn boot(seam: store.Store) -> Boot {
  // Threads created through the registry pin the fixture provider.
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let factory_name = process.new_name("nexus_persist_factory")
  let registry_name = process.new_name("nexus_persist_registry")
  let assert Ok(factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(started) =
    thread_registry.start_with_toolset(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      registry_name,
      seam,
      toolset(tool_round_runner),
      // The corpus seam: never asked in these tests (the fake runner
      // above refuses before any request), pure to stay offline.
      fn() { [] },
      fixture_resolver(),
      // Bots P3c: the delivery wrapper's sender-name ask resolves this
      // name at ask time; no bot registry actor needs to exist for tests
      // that never deliver.
      process.new_name("nexus_bot_registry"),
      dict.new(),
      dict.new(),
    )
  Boot(
    registry: started.data,
    registry_pid: started.pid,
    factory_pid: factory.pid,
  )
}

/// Simulate a whole-VM restart: the registry and its thread factory die;
/// the store (the external database) survives. Unlink first — the test
/// process started (and is therefore linked to) both supervisors, and a
/// plain kill would drag the test runner down with them.
fn restart_vm(booted: Boot) -> Nil {
  process.unlink(booted.registry_pid)
  process.unlink(booted.factory_pid)
  process.kill(booted.registry_pid)
  process.kill(booted.factory_pid)
  process.sleep(100)
}

/// What a create hands the tests: the fresh summary's id plus the live
/// actor's subject (resolved through the registry — the create reply is a
/// `ThreadSummary` now, and subjects are always fetched via `Get`).
type Created {
  Created(id: String, subject: Subject(thread.Msg))
}

/// Wrap a fake turn runner in the toolset bundle the registry seams now
/// carry (#76): the default specs of the test config, named by their own
/// wire names. The utility side refuses — these tests drive turns through
/// the turn runner only.
fn toolset(runner: thread.TurnRunner) -> thread.Toolset {
  let specs = tools.default(test_config())
  thread.Toolset(
    names: list.map(specs, tools.tool_name),
    specs: specs,
    runner: runner,
    utility_runner: fn(_endpoint, _tr, _cancel, _allow_pass) {
      Error("no utility call in this test")
    },
    compaction_runner: fn(_endpoint, _tr, _cutoff, _focus, _ctx, _bpt, _cancel) {
      Error("no compaction in this test")
    },
  )
}

fn create(
  registry: Subject(thread_registry.Msg),
  model: String,
  runner: thread.TurnRunner,
) -> Created {
  let assert Ok(summary) =
    thread_registry.create_with_toolset(
      registry,
      new_thread(store_mock.fixture_provider_id, model),
      toolset(runner),
    )
  let assert Ok(subject) = thread_registry.get(registry, summary.id)
  Created(id: summary.id, subject: subject)
}

/// The common creation request shape: pin provider + model,
/// config-default prompt.
fn new_thread(provider_id: String, model: String) -> thread_registry.NewThread {
  thread_registry.NewThread(
    provider_id: provider_id,
    model: model,
    system_prompt: None,
    toolset: None,
    mcp_servers: [],
    bot_id: "b-fixture",
    parent_thread_id: None,
    title: "",
    context_window: None,
    workspace_mode: bot.WorkspaceThread,
    workspace_net: bot.NetNone,
    workspace_domains: [],
  )
}

/// Run one turn and wait for its commit to land in the store.
fn run_turn(
  subject: Subject(thread.Msg),
  text: String,
  mock: Subject(store_mock.MockMsg),
  commits_before: Int,
) -> Nil {
  should.equal(thread.send_message(subject, text), thread.Sent)
  store_mock.await_commits(mock, commits_before + 2)
}

pub fn write_behind_persists_in_order_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let booted = boot(seam)
  let record = create(booted.registry, "alias-1", tool_round_runner)

  run_turn(record.subject, "first question", mock, 0)
  run_turn(record.subject, "second question", mock, 2)

  // Two turns → four commits (user + completion each), in order.
  let commits =
    store_mock.events(mock)
    |> list.filter_map(fn(event) {
      case event {
        store_mock.EvCommit(id, messages) -> Ok(#(id, messages))
        _ -> Error(Nil)
      }
    })
  should.equal(commits, [
    #(record.id, 2),
    #(record.id, 6),
    #(record.id, 7),
    #(record.id, 11),
  ])

  // The final rows reconstruct the full transcript byte-identically.
  let assert Ok([#(_, rows)]) = Ok(store_mock.rows(mock))
  let rebuilt =
    store.transcript_from_rows("alias-1", test_config().system_prompt, rows)
  should.equal(
    transcript.request_body(rebuilt, loop_options()),
    transcript.request_body(thread.snapshot(record.subject), loop_options()),
  )
}

/// Bot channels (bot-channels plan, #123): the parent link, the
/// deterministic channel title, and the pair lookup round-trip through
/// the store — insert → list/get → find_channel — plus the parent FK's
/// insert-time half (an unknown parent refuses, like the real
/// thread_parent_thread_id_fkey).
pub fn channel_parent_link_round_trips_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  // The channel FKs both ways: store the bot the channel points at.
  let assert Ok(_) =
    seam.insert_bot(
      bot.Bot(
        id: "b1",
        name: "beta",
        description: "",
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        tools: None,
        mcp_servers: [],
        allow_inbound: True,
        created_at: 1_700_000_000,
        updated_at: 1_700_000_000,
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
      ),
    )
  let parent = stored_summary("s1", None, None, "")
  let assert Ok(_) = seam.insert_thread(parent, "prompt")
  let channel = stored_summary("s2", Some("s1"), Some("b1"), "beta")
  let assert Ok(_) = seam.insert_thread(channel, "prompt")

  // list_summaries (the boot load) carries the parent link.
  let assert Ok(#(summaries, _)) = seam.list_summaries()
  let assert [stored] = list.filter(summaries, fn(s) { s.id == "s2" })
  should.equal(stored.meta.parent_thread_id, Some("s1"))
  should.equal(stored.meta.bot_id, Some("b1"))
  should.equal(stored.meta.title, "beta")
  // get_thread (hydration's read) carries it too.
  let assert Ok(stored_thread) = seam.get_thread("s2")
  should.equal(stored_thread.summary.meta.parent_thread_id, Some("s1"))
  // find_channel answers the pair; a different bot is a miss.
  should.equal(seam.find_channel("s1", "b1"), Ok(Some("s2")))
  should.equal(seam.find_channel("s1", "b2"), Ok(None))
  // The FK's insert-time half: an unknown parent refuses.
  let orphan = stored_summary("s3", Some("s-missing"), None, "")
  should.equal(
    seam.insert_thread(orphan, "prompt"),
    Error("unknown parent thread s-missing"),
  )
}

fn stored_summary(
  id: String,
  parent: option.Option(String),
  bot_id: option.Option(String),
  title: String,
) -> store.StoredSummary {
  store.StoredSummary(
    id: id,
    provider_id: store_mock.fixture_provider_id,
    model: "alpha",
    meta: thread.ThreadMeta(
      title: title,
      title_source: thread.AutoTitle,
      pinned: False,
      tags: [],
      tags_manual: [],
      tags_source: thread.AutoTags,
      archived: False,
      bot_id: bot_id,
      parent_thread_id: parent,
      created_at: 1_700_000_000,
    ),
    toolset: [],
    workspace_root: None,
    workspaces: None,
    roster: None,
    last_active_at: 1_700_000_000,
    message_count: 1,
    context_window: None,
    last_context_tokens: None,
    workspace_net: bot.NetNone,
    workspace_domains: [],
  )
}

pub fn metadata_writes_through_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let booted = boot(seam)
  let record = create(booted.registry, "alias-1", happy_runner)

  // Auto-title applies once and is guarded in the store too.
  should.be_true(thread_registry.auto_title(
    booted.registry,
    record.id,
    "first msg",
  ))
  should.be_false(thread_registry.auto_title(
    booted.registry,
    record.id,
    "sneaky",
  ))
  should.be_true(thread_registry.set_title(
    booted.registry,
    record.id,
    "renamed",
  ))
  should.be_true(
    thread_registry.set_tags(booted.registry, record.id, ["work", "notes"]),
  )
  should.be_true(thread_registry.set_pinned(booted.registry, record.id, True))
  should.be_true(thread_registry.set_archived(booted.registry, record.id, True))

  // The store saw the same sequence (write-through), archive included.
  let events =
    store_mock.events(mock)
    |> list.filter(fn(event) {
      case event {
        store_mock.EvInsertThread(_)
        | store_mock.EvCommit(_, _)
        | store_mock.EvAutoTitle(_, _) -> True
        _ -> False
      }
    })
  should.equal(events, [
    store_mock.EvInsertThread(record.id),
    store_mock.EvAutoTitle(record.id, "first msg"),
  ])
  let tail =
    store_mock.events(mock)
    |> list.filter(fn(event) {
      case event {
        store_mock.EvCommit(_, _) -> False
        // Fixture provider + bot seeding is setup, not the sequence
        // under test here.
        store_mock.EvInsertProvider(_)
        | store_mock.EvUpdateProvider(_)
        | store_mock.EvDeleteProvider(_)
        | store_mock.EvInsertBot(_)
        | store_mock.EvUpdateBot(_)
        | store_mock.EvDeleteBot(_) -> False
        _ -> True
      }
    })
    |> list.drop(2)
  should.equal(tail, [
    store_mock.EvSetTitle(record.id, "renamed"),
    store_mock.EvSetTags(record.id, ["work", "notes"]),
    store_mock.EvSetPinned(record.id, True),
    store_mock.EvArchive(record.id),
  ])

  // And a fresh boot (the sidebar's view of the stored row) sees it all.
  restart_vm(booted)
  let booted2 = boot(store_mock.seam(mock))
  let assert Ok(summary) =
    thread_registry.list_threads(booted2.registry)
    |> list.find(fn(summary) { summary.id == record.id })
  should.equal(summary.title, "renamed")
  should.equal(summary.title_source, thread.ManualTitle)
  should.equal(summary.tags, ["work", "notes"])
  should.be_true(summary.archived)
  // Archiving cleared the pin in the stored row as well.
  should.be_false(summary.pinned)
}

pub fn restart_hydrates_byte_identical_prefix_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let booted = boot(seam)
  let record = create(booted.registry, "alias-1", tool_round_runner)
  should.be_true(thread_registry.auto_title(
    booted.registry,
    record.id,
    "first question",
  ))

  run_turn(record.subject, "first question", mock, 0)
  run_turn(record.subject, "second question", mock, 2)
  let opts = loop_options()
  let body_before =
    transcript.request_body(thread.snapshot(record.subject), opts)

  // ---- the "VM" restarts; only the store survives ---------------------
  restart_vm(booted)
  let booted2 = boot(store_mock.seam(mock))

  // The thread is listed from the store (dormant), with its stored
  // metadata and message count (turn 1: 6 messages; turn 2 adds 5).
  let summaries = thread_registry.list_threads(booted2.registry)
  should.equal(list.length(summaries), 1)
  let assert Ok(summary) = list.first(summaries)
  should.equal(summary.id, record.id)
  should.equal(summary.model, "alias-1")
  should.equal(summary.title, "first question")
  should.equal(summary.message_count, 11)
  should.be_false(summary.streaming)
  should.equal(summary.metrics, [])

  // Lazily start it: the first Get hydrates from the store.
  let assert Ok(subject2) = thread_registry.get(booted2.registry, record.id)
  let snapshot2 = thread.snapshot(subject2)
  should.equal(transcript.model(snapshot2), "alias-1")
  // BYTE-IDENTICAL across the restart — the KV-cache contract.
  let body_after = transcript.request_body(snapshot2, opts)
  should.equal(body_after, body_before)

  // Continuing the thread grows the body by suffix only.
  should.equal(thread.send_message(subject2, "third question"), thread.Sent)
  store_mock.await_commits(mock, 6)
  let body_next = transcript.request_body(thread.snapshot(subject2), opts)
  should.be_true(extends(body_before, body_next))
}

/// Copied from the m3 golden test's shape: the messages array grows by
/// suffix only and the envelope after it stays byte-identical.
fn body_parts(body: String) -> #(String, String) {
  case string.split(body, on: ",\"stream\"") {
    [messages, envelope] -> #(messages, ",\"stream\"" <> envelope)
    _ -> panic as "request body has no stream marker"
  }
}

fn extends(prev: String, next: String) -> Bool {
  let #(prev_messages, prev_envelope) = body_parts(prev)
  let #(next_messages, next_envelope) = body_parts(next)
  string.starts_with(next_messages, string.drop_end(prev_messages, 1))
  && prev_envelope == next_envelope
}

pub fn lazy_start_is_one_shot_and_continues_ids_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  // Pre-populate the "database" with two stored threads.
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(_) = seam.insert_thread(stored("s1"), "sys-1")
  let assert Ok(_) = seam.insert_thread(stored("s2"), "sys-2")

  let booted = boot(seam)
  let summaries = thread_registry.list_threads(booted.registry)
  should.equal(summaries |> list.map(fn(summary) { summary.id }), ["s1", "s2"])

  // The first Get hydrates; the second returns the SAME actor (one
  // thread, one commit lane: both sends' commits land on the one id,
  // and the snapshot grows monotonically).
  let assert Ok(subject_a) = thread_registry.get(booted.registry, "s2")
  let assert Ok(subject_b) = thread_registry.get(booted.registry, "s2")
  run_turn(subject_a, "hi", mock, 0)
  run_turn(subject_b, "again", mock, 2)
  should.equal(
    store_mock.events(mock)
      |> list.filter(fn(e) {
        case e {
          store_mock.EvCommit("s2", _) -> True
          _ -> False
        }
      })
      |> list.length,
    4,
  )
  // Both subjects address one transcript: sys + two complete tool rounds
  // (each: user, assistant-with-2-calls, 2 tool results, final).
  should.equal(transcript.length(thread.snapshot(subject_a)), 11)
  should.equal(transcript.length(thread.snapshot(subject_b)), 11)

  // A fresh create mints past the stored ids: s3, not a collision.
  let created = create(booted.registry, "alias-x", happy_runner)
  should.equal(created.id, "s3")
}

fn stored(id: String) -> store.StoredSummary {
  store.StoredSummary(
    id: id,
    provider_id: store_mock.fixture_provider_id,
    model: "alias-1",
    // Manually titled: a dormant row the boot sweep must KEEP (a rename
    // is user intent, unlike a never-used empty). message_count stays 1 —
    // system prompt only, consistent with the empty row list.
    meta: thread.ThreadMeta(
      title: "stored",
      title_source: thread.ManualTitle,
      pinned: False,
      tags: [],
      tags_manual: [],
      tags_source: thread.AutoTags,
      archived: False,
      bot_id: None,
      parent_thread_id: None,
      created_at: timing.wall_now_s(),
    ),
    last_active_at: timing.wall_now_s(),
    toolset: thread_registry.plain_entries(tools.default_names(test_config())),
    workspace_root: None,
    workspaces: None,
    roster: None,
    message_count: 1,
    context_window: None,
    last_context_tokens: None,
    workspace_net: bot.NetNone,
    workspace_domains: [],
  )
}

pub fn duplicate_commit_is_idempotent_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let booted = boot(seam)
  let record = create(booted.registry, "alias-1", tool_round_runner)
  run_turn(record.subject, "first question", mock, 0)

  let assert Ok([#(_, rows_before)]) = Ok(store_mock.rows(mock))
  let snapshot = thread.snapshot(record.subject)

  // Crash-recovery replay: the same commit arrives twice.
  seam.commit(record.id, snapshot)
  store_mock.await_commits(mock, 4)
  let assert Ok([#(_, rows_after)]) = Ok(store_mock.rows(mock))
  should.equal(rows_after, rows_before)

  // An OLDER transcript (as after a stale write-behind flush) is a no-op.
  let older = transcript.new("alias-1", test_config().system_prompt)
  seam.commit(record.id, older)
  store_mock.await_commits(mock, 5)
  let assert Ok([#(_, rows_still)]) = Ok(store_mock.rows(mock))
  should.equal(rows_still, rows_before)
}

pub fn replay_after_missed_commit_repair_rows_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let booted = boot(seam)
  let record = create(booted.registry, "alias-1", tool_round_runner)
  run_turn(record.subject, "first question", mock, 0)
  run_turn(record.subject, "second question", mock, 2)

  let assert Ok([#(_, rows_full)]) = Ok(store_mock.rows(mock))
  let snapshot = thread.snapshot(record.subject)

  // A crash loses the last flush: the store only has the first turn's
  // rows. The next commit (the retry) re-emits the missing delta.
  store_mock.rewind(mock, record.id, 6, 6)
  let assert Ok([#(_, rows_rewound)]) = Ok(store_mock.rows(mock))
  should.equal(list.length(rows_rewound), 6)
  seam.commit(record.id, snapshot)
  store_mock.await_commits(mock, 5)
  let assert Ok([#(_, rows_repaired)]) = Ok(store_mock.rows(mock))
  should.equal(rows_repaired, rows_full)
}

pub fn delete_removes_stored_rows_and_dormant_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  // Stored BEFORE boot, so the registry hydrates it into the dormant set
  // (the store is single-writer: rows appear there only through this
  // registry's create path or a previous boot).
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(_) = seam.insert_thread(stored("s99"), "sys")
  let booted = boot(seam)
  let live = create(booted.registry, "alias-1", happy_runner)

  // Deleting a dormant thread (no live actor) removes the stored row.
  should.be_true(thread_registry.delete_thread(booted.registry, "s99"))
  should.equal(seam.get_thread("s99") |> result_is_error, True)

  // Deleting a live one stops the actor and removes the row + records.
  run_turn(live.subject, "hello", mock, 0)
  should.be_true(thread_registry.delete_thread(booted.registry, live.id))
  should.equal(seam.get_thread(live.id) |> result_is_error, True)
  should.equal(store_mock.rows(mock), [])

  // And it stays gone across a restart.
  restart_vm(booted)
  let booted2 = boot(store_mock.seam(mock))
  should.equal(thread_registry.list_threads(booted2.registry), [])
  should.equal(thread_registry.get(booted2.registry, live.id), Error(Nil))
}

fn result_is_error(result: Result(a, e)) -> Bool {
  case result {
    Ok(_) -> False
    Error(_) -> True
  }
}

pub fn dormant_metadata_writes_through_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(_) = seam.insert_thread(stored("s1"), "sys")
  let booted = boot(seam)

  // Metadata mutations on a DORMANT thread apply to the stored row and
  // are visible to the next boot — no live actor needed.
  should.be_true(thread_registry.set_title(booted.registry, "s1", "named"))
  should.be_true(thread_registry.set_tags(booted.registry, "s1", ["a"]))
  should.be_true(thread_registry.set_pinned(booted.registry, "s1", True))

  restart_vm(booted)
  let booted2 = boot(store_mock.seam(mock))
  let assert Ok(summary) =
    thread_registry.list_threads(booted2.registry)
    |> list.find(fn(summary) { summary.id == "s1" })
  should.equal(summary.title, "named")
  should.equal(summary.title_source, thread.ManualTitle)
  should.equal(summary.tags, ["a"])
  should.be_true(summary.pinned)
}

pub fn boot_fails_when_store_unreachable_test() {
  // A seam whose list_summaries fails must refuse to start the registry:
  // persistence is mandatory, no silent ephemeral mode.
  let broken =
    store.Store(..store_mock.seam(store_mock.start()), list_summaries: fn() {
      Error("connection refused")
    })
  let factory_name = process.new_name("nexus_broken_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let started =
    thread_registry.start(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_broken_registry"),
      broken,
      fixture_resolver(),
      // Bots P3c: the delivery wrapper's sender-name ask resolves this
      // name at ask time; no bot registry actor needs to exist for tests
      // that never deliver.
      process.new_name("nexus_bot_registry"),
      dict.new(),
      dict.new(),
      None,
    )
  case started {
    Ok(_) -> panic as "registry must not start with an unreachable store"
    Error(_) -> Nil
  }
}

// ---------------------------------------------------------------------------
// Reasoning round-trip
// ---------------------------------------------------------------------------

pub fn reasoning_rows_round_trip_test() {
  let tr =
    transcript.new("alias-1", test_config().system_prompt)
    |> transcript.append_user("think hard")
    |> transcript.append_assistant_with_reasoning(
      "the answer",
      reasoning: Some("step one, then step two"),
    )
    |> transcript.append_user("again")
    |> transcript.append_assistant("done")
  let rows = store.transcript_rows(tr, 1)
  rows
  |> should.equal([
    store.UserRow("think hard", None, 0, None),
    store.AssistantRow("the answer", Some("step one, then step two"), None),
    store.UserRow("again", None, 0, None),
    store.AssistantRow("done", None, None),
  ])
  let rebuilt =
    store.transcript_from_rows("alias-1", test_config().system_prompt, rows)
  transcript.reasoning_at(rebuilt, 2)
  |> should.equal(Some("step one, then step two"))
  transcript.reasoning_at(rebuilt, 4) |> should.equal(None)
}

pub fn tool_call_reasoning_rides_first_row_of_run_test() {
  let tr =
    transcript.new("alias-1", "sys")
    |> transcript.append_user("q")
    |> transcript.append_assistant_tool_calls(
      text: None,
      calls: [#("c1", "echo", "{}"), #("c2", "echo", "{}")],
      reasoning: Some("two calls needed"),
    )
    |> transcript.append_tool_result("c1", "r1", ok: True)
    |> transcript.append_tool_result("c2", "r2", ok: True)
  store.transcript_rows(tr, 1)
  |> should.equal([
    store.UserRow("q", None, 0, None),
    store.ToolCallRow("", "c1", "echo", "{}", Some("two calls needed"), None),
    store.ToolCallRow("", "c2", "echo", "{}", None, None),
    store.ToolResultRow("c1", "echo", True, "r1", None),
    store.ToolResultRow("c2", "echo", True, "r2", None),
  ])
}

// ---------------------------------------------------------------------------
// Timestamp stamps (display-only created_at round-trip)
// ---------------------------------------------------------------------------

pub fn timestamp_rows_round_trip_test() {
  let tr =
    transcript.new("alias-1", test_config().system_prompt)
    |> transcript.append_user("q")
    |> transcript.stamp(1000)
    |> transcript.append_assistant("a")
    |> transcript.stamp(2000)
    |> transcript.append_user("again")
    |> transcript.stamp(3000)
    |> transcript.append_assistant("done")
    |> transcript.stamp(4000)
  let rows = store.transcript_rows(tr, 1)
  rows
  |> should.equal([
    store.UserRow("q", None, 0, Some(1000)),
    store.AssistantRow("a", None, Some(2000)),
    store.UserRow("again", None, 0, Some(3000)),
    store.AssistantRow("done", None, Some(4000)),
  ])
  // Hydration restores the stamps at the same chronological indexes, so
  // a reloaded thread renders the same per-message ages.
  let rebuilt =
    store.transcript_from_rows("alias-1", test_config().system_prompt, rows)
  transcript.stamped_at(rebuilt, 1) |> should.equal(Some(1000))
  transcript.stamped_at(rebuilt, 2) |> should.equal(Some(2000))
  // The second user message rides the same round-trip: a hydration bug
  // affecting later USER timestamps must not slip through.
  transcript.stamped_at(rebuilt, 3) |> should.equal(Some(3000))
  transcript.stamped_at(rebuilt, 4) |> should.equal(Some(4000))
}

pub fn tool_call_stamp_rides_first_row_of_run_test() {
  let tr =
    transcript.new("alias-1", "sys")
    |> transcript.append_user("q")
    |> transcript.stamp(1000)
    |> transcript.append_assistant_tool_calls(
      text: None,
      calls: [#("c1", "echo", "{}"), #("c2", "echo", "{}")],
      reasoning: None,
    )
    |> transcript.stamp(2000)
    |> transcript.append_tool_result("c1", "r1", ok: True)
    |> transcript.stamp(3000)
  store.transcript_rows(tr, 1)
  |> should.equal([
    store.UserRow("q", None, 0, Some(1000)),
    // One assistant message = one stamp, on the run's FIRST row only —
    // same rule as content/reasoning.
    store.ToolCallRow("", "c1", "echo", "{}", None, Some(2000)),
    store.ToolCallRow("", "c2", "echo", "{}", None, None),
    store.ToolResultRow("c1", "echo", True, "r1", Some(3000)),
  ])
  let rebuilt =
    store.transcript_from_rows("alias-1", "sys", store.transcript_rows(tr, 1))
  transcript.stamped_at(rebuilt, 2) |> should.equal(Some(2000))
  transcript.stamped_at(rebuilt, 3) |> should.equal(Some(3000))
}

// ---------------------------------------------------------------------------
// Bots P3b: author + hop-depth provenance round-trip (display-only,
// like the stamps above — never a request byte)
// ---------------------------------------------------------------------------

pub fn origin_rows_round_trip_test() {
  let tr =
    transcript.new("alias-1", test_config().system_prompt)
    |> transcript.append_user("from the bot")
    |> transcript.mark_origin(Some("Hermes"), 2)
    |> transcript.stamp(1000)
    |> transcript.append_assistant("reply")
    |> transcript.stamp(2000)
    |> transcript.append_user("from the human")
    |> transcript.stamp(3000)
  let rows = store.transcript_rows(tr, 1)
  rows
  |> should.equal([
    // The authored row carries the frozen display name and hop count.
    store.UserRow("from the bot", Some("Hermes"), 2, Some(1000)),
    store.AssistantRow("reply", None, Some(2000)),
    // A human row records absence: author None, hop_depth 0 — the
    // schema's `NOT NULL DEFAULT 0` shape, never a fake author.
    store.UserRow("from the human", None, 0, Some(3000)),
  ])
  // Hydration restores the provenance at the same chronological indexes.
  let rebuilt =
    store.transcript_from_rows("alias-1", test_config().system_prompt, rows)
  transcript.origin_at(rebuilt, 1)
  |> should.equal(Some(transcript.Origin("Hermes", 2)))
  transcript.origin_at(rebuilt, 2) |> should.equal(None)
  transcript.origin_at(rebuilt, 3) |> should.equal(None)
}

pub fn authored_send_badge_survives_restart_test() {
  // Replay parity across a reload: the author the live tab sees and the
  // author a post-reload tab sees are the SAME for the same message —
  // one shape per render path (live echo, hydration replay), so a
  // reload never drops a badge (the empty-pill lesson).
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let booted = boot(seam)
  let record = create(booted.registry, "alias-1", happy_runner)

  // Subscribe like a UI tab, then drive the authored send through the
  // seam — what the P3c delivery registry will call. `send_message`
  // (the human helper) keeps its None/0 shape; Send is the ONE path.
  let events = process.new_subject()
  process.send(record.subject, thread.Join(events, 1))
  let assert Ok(thread.ThreadEvent(_, _, thread.Hello(_, _, _, _))) =
    process.receive(events, 2000)
  let assert thread.Sent =
    actor.call(record.subject, 5000, fn(reply) {
      thread.Send("status?", Some("Hermes"), 1, reply)
    })
  // The live echo carries the author — the badge every tab sees now.
  let assert Ok(thread.ThreadEvent(
    _,
    _,
    thread.UserEcho(live_text, Some(_), Some(live_author)),
  )) = process.receive(events, 2000)
  live_text |> should.equal("status?")
  live_author |> should.equal("Hermes")

  store_mock.await_commits(mock, 2)

  // ---- the "VM" restarts; only the store survives ---------------------
  restart_vm(booted)
  let booted2 = boot(store_mock.seam(mock))
  let assert Ok(subject2) = thread_registry.get(booted2.registry, record.id)

  // The hydrated transcript carries the same provenance, depth included.
  transcript.origin_at(thread.snapshot(subject2), 1)
  |> should.equal(Some(transcript.Origin("Hermes", 1)))

  // And the replay a reloading tab receives carries the SAME author:
  // the post-reload badge equals the live one.
  let replay = process.new_subject()
  process.send(subject2, thread.Join(replay, 1))
  let assert Ok(thread.ThreadEvent(_, _, thread.Hello(_, _, _, _))) =
    process.receive(replay, 2000)
  let assert Ok(thread.ThreadEvent(
    _,
    _,
    thread.UserEcho(replay_text, _, Some(replay_author)),
  )) = process.receive(replay, 2000)
  replay_text |> should.equal(live_text)
  replay_author |> should.equal(live_author)
}

// ---------------------------------------------------------------------------
// Utility-titles/tags: auto_meta_upgrade guard semantics (utility-titles
// plan §4.4, utility-tags plan §3.6) — the store-side twin of the
// registry's UpgradeAutoTitle guard: applies while BOTH provenance
// columns are 'auto', refused after a manual title rename OR a manual
// tag save, and the mock records the tags writes.
// ---------------------------------------------------------------------------

/// A stored summary like the heuristic title leaves behind: still
/// auto-generated, already carrying the placeholder text.
fn auto_stored(id: String, title: String) -> store.StoredSummary {
  store.StoredSummary(
    ..stored(id),
    meta: thread.ThreadMeta(
      ..stored(id).meta,
      title: title,
      title_source: thread.AutoTitle,
    ),
  )
}

/// `title_source = 'auto'`: the upgrade APPLIES and REPLACES — first the
/// heuristic placeholder, then even a previously upgraded title (the
/// guard is provenance only, never "empty title only").
pub fn auto_meta_upgrade_replaces_auto_title_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(_) = seam.insert_thread(auto_stored("s1", "heuristic"), "sys")

  should.equal(seam.auto_meta_upgrade("s1", "Model Title", []), Ok(True))
  let assert Ok(stored) = seam.get_thread("s1")
  should.equal(stored.summary.meta.title, "Model Title")
  should.equal(stored.summary.meta.title_source, thread.AutoTitle)

  // An upgraded title is still auto-generated: it may be replaced again.
  should.equal(seam.auto_meta_upgrade("s1", "Better Title", []), Ok(True))
  let assert Ok(stored) = seam.get_thread("s1")
  should.equal(stored.summary.meta.title, "Better Title")
}

/// `title_source = 'manual'`: the upgrade is REFUSED and replies False —
/// a rename wins forever, in the store exactly as in memory. An unknown
/// id updates 0 rows and also replies Ok(False), like Postgres.
pub fn auto_meta_upgrade_refuses_manual_title_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(_) = seam.insert_thread(auto_stored("s2", "heuristic"), "sys")

  should.equal(seam.set_title("s2", "renamed"), Ok(Nil))
  should.equal(seam.auto_meta_upgrade("s2", "Sneaky", []), Ok(False))
  let assert Ok(stored) = seam.get_thread("s2")
  should.equal(stored.summary.meta.title, "renamed")
  should.equal(stored.summary.meta.title_source, thread.ManualTitle)

  should.equal(seam.auto_meta_upgrade("nope", "X", []), Ok(False))
}

/// The tags side of the same guard: a manual tag save (`set_tags.sql`'s
/// atomic triple-write) flips `tags_source` to 'manual' FIRST, so a
/// racing in-flight apply's write-through is refused — the whole write,
/// not just the tags half. The row keeps the user's exact set.
pub fn auto_meta_upgrade_refuses_after_manual_tag_save_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(_) = seam.insert_thread(auto_stored("s3", "heuristic"), "sys")

  should.equal(seam.set_tags("s3", ["mine"]), Ok(Nil))
  should.equal(
    seam.auto_meta_upgrade("s3", "Model Title", ["model-tag"]),
    Ok(False),
  )
  let assert Ok(stored) = seam.get_thread("s3")
  // Refused WHOLE: the title stays untouched too, not just the tags.
  should.equal(stored.summary.meta.title, "heuristic")
  should.equal(stored.summary.meta.tags, ["mine"])
  should.equal(stored.summary.meta.tags_manual, ["mine"])
  should.equal(stored.summary.meta.tags_source, thread.ManualTags)

  // The mock recorded the manual save; no upgrade was written.
  store_mock.events(mock)
  |> list.filter(fn(event) {
    case event {
      store_mock.EvSetTags(_, _) | store_mock.EvAutoMetaUpgrade(_, _, _) -> True
      _ -> False
    }
  })
  |> should.equal([store_mock.EvSetTags("s3", ["mine"])])
}

/// The applying side records the TAGS write (§5): while both sources
/// are auto the upgrade lands title AND display tags in one guarded
/// statement, and the mock's event log carries the exact payload.
pub fn auto_meta_upgrade_applies_and_records_tags_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(_) = seam.insert_thread(auto_stored("s4", "heuristic"), "sys")

  should.equal(
    seam.auto_meta_upgrade("s4", "Model Title", ["login", "auth"]),
    Ok(True),
  )
  let assert Ok(stored) = seam.get_thread("s4")
  should.equal(stored.summary.meta.title, "Model Title")
  should.equal(stored.summary.meta.tags, ["login", "auth"])
  // Both provenance columns stay 'auto': a later attempt may merge again.
  should.equal(stored.summary.meta.title_source, thread.AutoTitle)
  should.equal(stored.summary.meta.tags_source, thread.AutoTags)
  store_mock.events(mock)
  |> list.filter(fn(event) {
    case event {
      store_mock.EvAutoMetaUpgrade(_, _, _) -> True
      _ -> False
    }
  })
  |> should.equal([
    store_mock.EvAutoMetaUpgrade("s4", "Model Title", ["login", "auth"]),
  ])
}

/// The registry's UpgradeAutoTitle — what the utility worker's apply step
/// calls — applies for a LIVE thread with an auto title, writes through
/// to the store, and refuses (without touching the store) once a manual
/// rename landed. Across a restart the store's answer stands.
pub fn upgrade_auto_title_writes_through_and_survives_restart_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let booted = boot(seam)
  let record = create(booted.registry, "alias-1", happy_runner)
  should.be_true(thread_registry.auto_title(
    booted.registry,
    record.id,
    "first msg",
  ))

  // The utility worker's apply step: the heuristic placeholder is
  // upgraded to the model title, in memory and in the store.
  should.equal(
    thread_registry.upgrade_auto_title(
      booted.registry,
      record.id,
      "Model Title",
      [],
    ),
    thread_registry.UpgradeApplied("Model Title", []),
  )
  let assert Ok(summary) =
    thread_registry.list_threads(booted.registry)
    |> list.find(fn(summary) { summary.id == record.id })
  should.equal(summary.title, "Model Title")
  should.equal(summary.title_source, thread.AutoTitle)
  should.equal(
    store_mock.events(mock)
      |> list.filter(fn(event) {
        case event {
          store_mock.EvAutoMetaUpgrade(id, _title, _tags) -> id == record.id
          _ -> False
        }
      }),
    [store_mock.EvAutoMetaUpgrade(record.id, "Model Title", [])],
  )

  // A manual rename wins forever: refused, and the store is never asked.
  should.be_true(thread_registry.set_title(
    booted.registry,
    record.id,
    "renamed",
  ))
  should.equal(
    thread_registry.upgrade_auto_title(booted.registry, record.id, "Sneaky", []),
    thread_registry.UpgradeRefused,
  )
  should.equal(
    store_mock.events(mock)
      |> list.filter(fn(event) {
        case event {
          store_mock.EvAutoMetaUpgrade(_, "Sneaky", _) -> True
          _ -> False
        }
      }),
    [],
  )

  // The restart reads the stored row: the upgrade survived, and the
  // manual rename after it stands.
  restart_vm(booted)
  let booted2 = boot(store_mock.seam(mock))
  let assert Ok(summary) =
    thread_registry.list_threads(booted2.registry)
    |> list.find(fn(summary) { summary.id == record.id })
  should.equal(summary.title, "renamed")
  should.equal(summary.title_source, thread.ManualTitle)
}

/// The store guard has the final word (twin-invariant): a concurrent
/// manual rename can land in the store while a registry instance still
/// holds `AutoTitle` in memory. The registry then REFUSES — no local
/// mutation, no `UpgradeApplied` — instead of clobbering the rename with
/// a title its own guard would have rejected.
pub fn upgrade_auto_title_honors_store_refusal_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let booted = boot(seam)
  let record = create(booted.registry, "alias-1", happy_runner)
  should.be_true(thread_registry.auto_title(
    booted.registry,
    record.id,
    "first msg",
  ))

  // A concurrent rename lands in the store BEHIND the registry's back
  // (direct seam write, bypassing the registry's in-memory record).
  should.equal(seam.set_title(record.id, "concurrent rename"), Ok(Nil))

  // The registry's memory still says AutoTitle, but the store refuses —
  // and the registry honors it: nothing applied, nothing changed.
  should.equal(
    thread_registry.upgrade_auto_title(
      booted.registry,
      record.id,
      "Model Title",
      [],
    ),
    thread_registry.UpgradeRefused,
  )
  let assert Ok(summary) =
    thread_registry.list_threads(booted.registry)
    |> list.find(fn(summary) { summary.id == record.id })
  should.equal(summary.title, "first msg")
  should.equal(summary.title_source, thread.AutoTitle)
  should.equal(
    store_mock.events(mock)
      |> list.filter(fn(event) {
        case event {
          store_mock.EvAutoMetaUpgrade(_, _, _) -> True
          _ -> False
        }
      }),
    [],
  )
}

/// The upgrade also reaches a DORMANT (stored-but-not-live) thread —
/// the registry branch for ids with no live actor.
pub fn upgrade_auto_title_on_dormant_thread_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(_) = seam.insert_thread(auto_stored("s9", "heuristic"), "sys")
  let booted = boot(seam)

  should.equal(
    thread_registry.upgrade_auto_title(booted.registry, "s9", "Model Title", []),
    thread_registry.UpgradeApplied("Model Title", []),
  )
  restart_vm(booted)
  let booted2 = boot(store_mock.seam(mock))
  let assert Ok(summary) =
    thread_registry.list_threads(booted2.registry)
    |> list.find(fn(summary) { summary.id == "s9" })
  should.equal(summary.title, "Model Title")
  should.equal(summary.title_source, thread.AutoTitle)
}

/// The tags ride the SAME write as the title (§5): the registry's
/// upgrade merges the attempt's tags into the display set, writes them
/// through in one guarded statement (the mock records the payload),
/// and a restart reads the merged set back from the stored row.
pub fn upgrade_auto_title_merges_tags_and_survives_restart_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let booted = boot(seam)
  let record = create(booted.registry, "alias-1", happy_runner)
  should.be_true(thread_registry.auto_title(
    booted.registry,
    record.id,
    "first msg",
  ))

  thread_registry.upgrade_auto_title(booted.registry, record.id, "Model Title", [
    "Login Bug",
    "auth",
  ])
  |> should.equal(
    thread_registry.UpgradeApplied("Model Title", ["login-bug", "auth"]),
  )
  store_mock.events(mock)
  |> list.filter(fn(event) {
    case event {
      store_mock.EvAutoMetaUpgrade(id, _, _) -> id == record.id
      _ -> False
    }
  })
  |> should.equal([
    store_mock.EvAutoMetaUpgrade(record.id, "Model Title", ["login-bug", "auth"]),
  ])

  restart_vm(booted)
  let booted2 = boot(store_mock.seam(mock))
  let assert Ok(summary) =
    thread_registry.list_threads(booted2.registry)
    |> list.find(fn(summary) { summary.id == record.id })
  should.equal(summary.title, "Model Title")
  should.equal(summary.tags, ["login-bug", "auth"])
}

// ---------------------------------------------------------------------------
// Context monitoring (Phase 1): freeze, default fallback, hydration seeding
// ---------------------------------------------------------------------------

pub fn context_window_freezes_and_last_context_tokens_hydrates_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let cfg_with_default =
    config.Config(..test_config(), default_context_window: Some(65_536))
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let factory_name = process.new_name("nexus_ctx_factory")
  let assert Ok(factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let bots_name = process.new_name("nexus_ctx_bots")
  let assert Ok(started_bots) =
    bot_registry.start(
      seam,
      bots_name,
      fn(names) { Ok(names) },
      fn(servers) { Ok(servers) },
      fn() { bot_registry.ToolCatalog([]) },
    )
  let assert Ok(started) =
    thread_registry.start_with_toolset(
      cfg_with_default,
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_ctx_registry"),
      seam,
      toolset(happy_runner),
      fn() { [] },
      fixture_resolver(),
      bots_name,
      dict.new(),
      dict.new(),
    )
  let registry = started.data

  // Thread without explicit context_window inherits NEXUS_DEFAULT_CONTEXT_WINDOW.
  let assert Ok(defaulted) =
    thread_registry.create_with_toolset(
      registry,
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alias-1",
        system_prompt: None,
        toolset: None,
        mcp_servers: [],
        bot_id: store_mock.fixture_bot_id,
        parent_thread_id: None,
        title: "",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
      ),
      toolset(happy_runner),
    )
  let assert Ok(defaulted_subj) = thread_registry.get(registry, defaulted.id)
  thread.inspect(defaulted_subj).usage.context_window
  |> should.equal(Some(65_536))

  // Thread with explicit context_window freezes its own cap over the server default.
  let assert Ok(explicit) =
    thread_registry.create_with_toolset(
      registry,
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alias-1",
        system_prompt: None,
        toolset: None,
        mcp_servers: [],
        bot_id: store_mock.fixture_bot_id,
        parent_thread_id: None,
        title: "",
        context_window: Some(32_768),
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
      ),
      toolset(happy_runner),
    )
  let assert Ok(explicit_subj) = thread_registry.get(registry, explicit.id)
  thread.inspect(explicit_subj).usage.context_window
  |> should.equal(Some(32_768))

  // Commit a turn so last_context_tokens writes through to the store.
  should.equal(thread.send_message(explicit_subj, "hello"), thread.Sent)
  store_mock.await_commits(mock, 2)
  let live_tokens = thread.inspect(explicit_subj).usage.tokens
  should.be_true(live_tokens > 0)

  // Verify the persisted row recorded both context_window and last_context_tokens.
  let assert Ok(stored_row) = seam.get_thread(explicit.id)
  stored_row.summary.context_window |> should.equal(Some(32_768))
  stored_row.summary.last_context_tokens |> should.equal(Some(live_tokens))

  // Simulate VM restart: unlink before killing so the test process stays alive,
  // then hydrate from the store into a new registry with NO default.
  process.unlink(started.pid)
  process.unlink(factory.pid)
  process.unlink(started_bots.pid)
  process.kill(started.pid)
  process.kill(factory.pid)
  process.kill(started_bots.pid)

  let booted2 = boot(store_mock.seam(mock))
  let assert Ok(rehydrated) = thread_registry.get(booted2.registry, explicit.id)
  let hydrated_usage = thread.inspect(rehydrated).usage
  hydrated_usage.context_window |> should.equal(Some(32_768))
  hydrated_usage.tokens |> should.equal(live_tokens)
  hydrated_usage.source |> should.equal(thread.Estimated)
}

// ---------------------------------------------------------------------------
// Context compaction (Phase 2): atomic persistence & byte-identical hydration
// ---------------------------------------------------------------------------

pub fn compaction_persists_atomically_and_rehydrates_byte_identically_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)

  let cfg = config.Config(..test_config(), compaction_keep_tail_pct: 0)
  let factory_name = process.new_name("nexus_cp_factory")
  let assert Ok(factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let bots_name = process.new_name("nexus_cp_bots")
  let assert Ok(started_bots) =
    bot_registry.start(
      seam,
      bots_name,
      fn(names) { Ok(names) },
      fn(servers) { Ok(servers) },
      fn() { bot_registry.ToolCatalog([]) },
    )
  let specs = tools.default(cfg)
  let cp_bundle =
    thread.Toolset(
      names: list.map(specs, tools.tool_name),
      specs: specs,
      runner: happy_runner,
      utility_runner: fn(_ep, _tr, _cancel, _allow) { Error("unused") },
      compaction_runner: fn(_ep, _tr, _cut, _focus, _ctx, _bpt, _cancel) {
        Ok("## Goal & Constraints\nPersisted compaction summary.")
      },
    )
  let assert Ok(started) =
    thread_registry.start_with_toolset(
      cfg,
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_cp_registry"),
      seam,
      cp_bundle,
      fn() { [] },
      fixture_resolver(),
      bots_name,
      dict.new(),
      dict.new(),
    )
  let registry = started.data

  let assert Ok(summary) =
    thread_registry.create_with_toolset(
      registry,
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alias-1",
        system_prompt: Some("Frozen sys"),
        toolset: None,
        mcp_servers: [],
        bot_id: store_mock.fixture_bot_id,
        parent_thread_id: None,
        title: "",
        context_window: Some(32_768),
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
      ),
      cp_bundle,
    )
  let assert Ok(sess) = thread_registry.get(registry, summary.id)
  let sub = process.new_subject()
  process.send(sess, thread.Join(sub, 1))
  let _ = process.receive(sub, 2000)

  should.equal(
    thread.send_message(sess, string.repeat("hello world ", 40)),
    thread.Sent,
  )
  store_mock.await_commits(mock, 2)

  // Compact via thread_registry.compact.
  thread_registry.compact(registry, summary.id, Some("keep details"))
  |> should.equal(Ok(thread.Compacting))

  // Wait until CompactionFinished arrives on subscriber.
  let rec = fn() {
    let assert Ok(ev) = process.receive(sub, 5000)
    ev
  }
  // Drain remaining turn events + compaction events until CompactionFinished.
  wait_for_compaction_finished(rec, 20)

  let live_tr = thread.snapshot(sess)
  let live_body = transcript.request_body(live_tr, transcript.default_options())
  let live_tokens = thread.inspect(sess).usage.tokens

  // Store persisted the checkpoint AND updated last_context_tokens.
  let assert Ok([stored_cp]) = seam.load_compactions(summary.id)
  stored_cp.summary
  |> should.equal("## Goal & Constraints\nPersisted compaction summary.")
  stored_cp.focus |> should.equal(Some("keep details"))
  stored_cp.after_tokens |> should.equal(Some(live_tokens))
  let assert Ok(stored_row) = seam.get_thread(summary.id)
  stored_row.summary.last_context_tokens |> should.equal(Some(live_tokens))

  // Restart into a brand-new registry and hydrate from store.
  process.unlink(started.pid)
  process.unlink(factory.pid)
  process.unlink(started_bots.pid)
  process.kill(started.pid)
  process.kill(factory.pid)
  process.kill(started_bots.pid)

  let booted2 = boot(store_mock.seam(mock))
  let assert Ok(rehydrated) = thread_registry.get(booted2.registry, summary.id)
  let hydrated_tr = thread.snapshot(rehydrated)
  // Hydrated request JSON is byte-identical to pre-restart live request JSON.
  transcript.request_body(hydrated_tr, transcript.default_options())
  |> should.equal(live_body)
  transcript.compactions(hydrated_tr) |> should.equal([stored_cp])
}

fn wait_for_compaction_finished(
  next: fn() -> thread.ThreadEvent,
  budget: Int,
) -> Nil {
  case budget <= 0 {
    True -> panic as "timed out waiting for CompactionFinished"
    False ->
      case next() {
        thread.ThreadEvent(_, _, thread.CompactionFinished(_, None)) -> Nil
        thread.ThreadEvent(_, _, thread.CompactionFinished(_, Some(err))) ->
          panic as { "compaction failed unexpectedly: " <> err }
        _ -> wait_for_compaction_finished(next, budget - 1)
      }
  }
}

pub fn hydration_skips_out_of_bounds_compaction_checkpoint_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)

  let tr =
    transcript.new("alias-1", "sys")
    |> transcript.append_user("hi")
    |> transcript.append_assistant("hello")
  let assert Ok(Nil) =
    seam.insert_thread(
      store.StoredSummary(
        id: "t-bad-cp",
        provider_id: store_mock.fixture_provider_id,
        model: "alias-1",
        meta: thread.ThreadMeta(
          title: "",
          title_source: thread.AutoTitle,
          pinned: False,
          tags: [],
          tags_manual: [],
          tags_source: thread.AutoTags,
          archived: False,
          bot_id: Some(store_mock.fixture_bot_id),
          parent_thread_id: None,
          created_at: 1000,
        ),
        toolset: [],
        workspace_root: None,
        workspaces: None,
        roster: None,
        last_active_at: 1000,
        message_count: 1,
        context_window: None,
        last_context_tokens: None,
        workspace_net: bot.NetNone,
        workspace_domains: [],
      ),
      "sys",
    )
  // Inject a checkpoint whose cutoff_index (99) exceeds transcript.length(tr) (3).
  let bad_cp =
    transcript.Compaction(
      cutoff_index: 99,
      summary: "corrupt cutoff",
      roster_snapshot: None,
      focus: None,
      trigger: transcript.ManualCompact,
      before_tokens: None,
      after_tokens: None,
      created_at: 1001,
    )
  seam.record_compaction("t-bad-cp", tr, bad_cp)

  let booted = boot(seam)
  let assert Ok(sess) = thread_registry.get(booted.registry, "t-bad-cp")
  // Invalid checkpoint is defensively skipped; thread hydrates cleanly.
  transcript.compactions(thread.snapshot(sess)) |> should.equal([])
  transcript.length(thread.snapshot(sess)) |> should.equal(3)
}

pub fn down_rehydrate_failure_keeps_thread_unavailable_test() {
  let mock = store_mock.start()
  let base_seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(base_seam)
  store_mock.ensure_fixture_bot(base_seam)
  // Fresh thread creation does not call `load_compactions`; crashing the live
  // actor triggers `Down` -> `rebuild_transcript`, which calls `load_compactions`.
  let failing_seam =
    store.Store(..base_seam, load_compactions: fn(_) { Error("db timeout") })
  let booted = boot(failing_seam)
  let created = create(booted.registry, "alias-1", happy_runner)
  should.equal(thread.send_message(created.subject, "hello"), thread.Sent)
  store_mock.await_commits(mock, 2)

  // Crash the live thread actor and wait for it to die.
  let assert Ok(pid) = process.subject_owner(created.subject)
  let mon = process.monitor(pid)
  process.kill(pid)
  let _ =
    process.new_selector()
    |> process.select_monitors(fn(d) { d })
    |> process.selector_receive(2000)
  process.demonitor_process(mon)

  // `Down` must NOT fall back to starting an empty replacement from `record.spec`:
  // the record stays unavailable (`start_error`) and `get` retries hydration
  // (which fails while `load_compactions` returns Error).
  thread_registry.get(booted.registry, created.id) |> should.equal(Error(Nil))
}
