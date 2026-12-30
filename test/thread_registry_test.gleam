//// Offline tests for the M2 thread registry: create/list/get, unique IDs,
//// injected runners, and the same-ID empty restart when a thread actor
//// dies. No network, no Bifrost.

import gleam/dict
import gleam/erlang/process.{type Monitor}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/otp/factory_supervisor
import gleam/result
import gleam/string
import gleeunit/should
import glopenai/chat as glopenai_chat
import nexus/bot
import nexus/bot_registry
import nexus/config
import nexus/llm/openai
import nexus/llm/provider_registry
import nexus/store
import nexus/support/log
import nexus/support/timing
import nexus/thread
import nexus/thread/loop
import nexus/thread/thread_create
import nexus/thread/thread_registry
import nexus/thread/transcript
import nexus/tools
import nexus/tools/plugin_registry
import nexus/workspace
import store_mock

fn test_config() -> config.Config {
  config.Config(
    encryption_key: "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=",
    sse_first_response_timeout_ms: 1000,
    stream_idle_timeout_ms: 1000,
    http_bind: "127.0.0.1",
    http_port: 8080,
    ui_token: None,
    system_prompt: "test system prompt",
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
    // These suites boot the registry via `start`, whose real utility
    // runner would stream from a network endpoint once a debounce fired —
    // and they never assert on the side call. Keep the feature off so
    // `gleam test` stays strictly offline/network-free (AGENTS.md).
    utility_enabled: False,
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
    skill_max_bytes: 65_536,
    schedule_max_concurrent: 2,
    schedule_failure_limit: 5,
    schedule_once_grace_seconds: 3600,
    schedule_default_timezone: "UTC",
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

fn happy_runner(
  _endpoint,
  tr,
  _cancel,
  _delivery,
  _environment,
  _call_context,
  _skills,
  on_event: fn(loop.LoopEvent) -> Nil,
) -> thread.TurnOutcome {
  on_event(loop.StreamEvent(openai.TokenDelta("hi")))
  thread.StreamDone(stats(), transcript.append_assistant(tr, "hi"))
}

fn start_registry() -> process.Subject(thread_registry.Msg) {
  start_registry_with(thread_registry.thread_child)
}

/// Environments plan Phase 1: a registry boot with NEXUS_WORKSPACE_ROOT
/// resolved, over an injected store seam (returned beside the subject so
/// tests can read rows back).
fn start_registry_with_workspace(
  root: String,
  persistence: store.Store,
) -> #(process.Subject(thread_registry.Msg), store.Store) {
  let factory_name = process.new_name("nexus_test_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  store_mock.ensure_fixture_provider(persistence)
  store_mock.ensure_fixture_bot(persistence)
  let assert Ok(started) =
    thread_registry.start_with_toolset(
      config.Config(..test_config(), workspace_root: option.Some(root)),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_test_registry"),
      persistence,
      toolset(happy_runner),
      fn() { [] },
      fixture_resolver(),
      process.new_name("nexus_bot_registry"),
      dict.new(),
      dict.new(),
    )
  #(started.data, persistence)
}

/// Boot a factory + registry pair over an injectable child starter (the
/// plan's test seam for startup failures).
fn start_registry_with(
  child: fn(thread_registry.ChildArgument) ->
    actor.StartResult(process.Subject(thread.Msg)),
) -> process.Subject(thread_registry.Msg) {
  start_registry_keeping_seam_with(child, store_mock.seam(store_mock.start())).0
}

/// The production resolver's offline stand-in: the fixture provider
/// resolves to a fixed endpoint, everything else is unknown.
pub fn fixture_resolver() -> thread_registry.ResolveProvider {
  fn(id) {
    case id == store_mock.fixture_provider_id {
      True -> Ok(test_endpoint())
      False -> Error(thread_registry.ProviderUnknown)
    }
  }
}

pub fn test_endpoint() -> openai.Endpoint {
  openai.Endpoint(
    base_url: "https://provider.example/v1",
    api_key: None,
    sse_first_response_timeout_ms: 1000,
    stream_idle_timeout_ms: 1000,
  )
}

/// Drain up to `n` events from a thread-event subject.
fn drain(
  sub: process.Subject(thread.ThreadEvent),
  n: Int,
) -> List(thread.ThreadEvent) {
  case n {
    0 -> []
    _ ->
      case process.receive(sub, 2000) {
        Ok(event) -> [event, ..drain(sub, n - 1)]
        Error(_) -> []
      }
  }
}

/// What a create hands the tests: the fresh summary's display fields plus
/// the live actor's identity (subject resolved through the registry, pid
/// derived from it — the create reply is a `ThreadSummary` now).
type Created {
  Created(
    id: String,
    model: String,
    subject: process.Subject(thread.Msg),
    pid: process.Pid,
  )
}

fn create(
  registry: process.Subject(thread_registry.Msg),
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
  let assert Ok(pid) = process.subject_owner(subject)
  Created(id: summary.id, model: summary.model, subject: subject, pid: pid)
}

/// The common creation request shape: a bot-sourced pin (every thread
/// is bot-sourced now — the id is provenance only here), config-default
/// prompt.
fn new_thread(provider_id: String, model: String) -> thread_registry.NewThread {
  thread_registry.NewThread(
    provider_id: provider_id,
    model: model,
    system_prompt: None,
    toolset: None,
    mcp_servers: [],
    bot_id: "b-fixture",
    parent_thread_id: None,
    project_slug: None,
    project_brief: None,
    schedule_id: None,
    title: "",
    context_window: None,
    workspace_mode: bot.WorkspaceThread,
    workspace_net: bot.NetNone,
    workspace_domains: [],
    skill_mode: bot.SkillsSelected,
    skill_ids: [],
  )
}

/// Wrap a fake turn runner in the toolset bundle the create seam now
/// carries (#76): the default specs of the test config, named by their
/// own wire names. The utility side refuses — no test here expects a
/// utility call from an injected runner.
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

/// Block until `pid` is observed down (the registry's own monitor fires
/// asynchronously; the test waits so the restart has landed).
fn wait_for_down(pid: process.Pid) -> Nil {
  let monitor: Monitor = process.monitor(pid)
  let selector =
    process.new_selector()
    |> process.select_monitors(fn(down) { down })
  let _ = process.selector_receive(selector, 5000)
  let _ = monitor
  // The registry's restart happens right after its monitor handler runs.
  let _ = process.sleep(100)
  Nil
}

pub fn create_returns_unique_ids_and_summaries_test() {
  let registry = start_registry()
  let a = create(registry, "alpha", happy_runner)
  let b = create(registry, "beta", happy_runner)

  should.not_equal(a.id, b.id)
  should.not_equal(a.pid, b.pid)
  a.model |> should.equal("alpha")
  b.model |> should.equal("beta")

  // Each subject is an independent thread with its own frozen alias.
  should.equal(thread.send_message(a.subject, "one"), thread.Sent)
  thread.snapshot(a.subject) |> transcript.model |> should.equal("alpha")
  thread.snapshot(b.subject) |> transcript.model |> should.equal("beta")
}

pub fn create_rejects_empty_model_test() {
  let registry = start_registry()
  thread_registry.create_with_toolset(
    registry,
    new_thread(store_mock.fixture_provider_id, "   "),
    toolset(happy_runner),
  )
  |> should.equal(Error(thread_registry.EmptyModel))
  thread_registry.list_threads(registry) |> should.equal([])
}

pub fn list_returns_creation_order_test() {
  let registry = start_registry()
  let a = create(registry, "first", happy_runner)
  let b = create(registry, "second", happy_runner)
  let _c = create(registry, "third", happy_runner)

  // Order under ties: threads created within the same wall second tie on
  // activity and list in creation order — but the creates cannot be
  // guaranteed to share one wall second on a loaded machine (the sort is
  // most-recently-active first), so this test asserts the list's MEMBERS
  // and per-thread fields, not positions. Regression (2026-11-08 CI): a
  // run where the creates and the turn below straddled a wall-second
  // boundary reordered the recency-sorted list and failed a positional
  // assert here.
  let summaries = thread_registry.list_threads(registry)
  list.length(summaries) |> should.equal(3)
  summaries
  |> list.map(fn(s) { s.model })
  |> list.sort(string.compare)
  |> should.equal(["first", "second", "third"])

  let assert Ok(first) = list.find(summaries, fn(s) { s.id == a.id })
  first.streaming |> should.be_false
  first.message_count |> should.equal(1)
  first.metrics |> should.equal([])

  // A turn on the middle thread shows up in the refreshed list. The fake
  // runner finishes immediately, so the count is 2 (mid-turn) or 3 (turn
  // committed); either way it has grown past the idle 1. The commit also
  // moves b's activity — possibly into a newer wall second than the
  // creates, which legitimately reorders the recency-sorted list — so the
  // refreshed thread is found by ID, not by position.
  should.equal(thread.send_message(b.subject, "go"), thread.Sent)
  let after = thread_registry.list_threads(registry)
  // The refresh must not have dropped anything: all three threads are
  // still listed (found by ID below, position-free).
  list.length(after) |> should.equal(3)
  let assert Ok(second) = list.find(after, fn(s) { s.id == b.id })
  should.be_true(second.message_count >= 2)
}

pub fn get_resolves_each_stored_subject_test() {
  let registry = start_registry()
  let a = create(registry, "alpha", happy_runner)
  let b = create(registry, "beta", happy_runner)

  let assert Ok(subject_a) = thread_registry.get(registry, a.id)
  let assert Ok(subject_b) = thread_registry.get(registry, b.id)
  // Resolved subjects reach the right actors.
  should.equal(thread.send_message(subject_a, "hello"), thread.Sent)
  thread.snapshot(subject_a) |> transcript.model |> should.equal("alpha")
  thread.snapshot(subject_b) |> transcript.model |> should.equal("beta")

  // Unknown IDs resolve to nothing.
  thread_registry.get(registry, "nope") |> should.equal(Error(Nil))
}

/// Phase 2 semantics: a killed thread's replacement REHYDRATES from the
/// store (its commits were persisted write-behind, in order, before the
/// registry processed the DOWN). Same ID, same frozen alias — and now the
/// same transcript instead of Phase 1's empty restart.
pub fn killed_thread_restarts_same_id_hydrated_test() {
  let registry = start_registry()
  let a = create(registry, "alpha", happy_runner)
  should.equal(thread.send_message(a.subject, "remember me"), thread.Sent)
  // Let the write-behind lane land before the kill.
  process.sleep(100)

  process.kill(a.pid)
  wait_for_down(a.pid)

  let summaries = thread_registry.list_threads(registry)
  summaries |> list.length |> should.equal(1)
  case list.first(summaries) {
    Ok(summary) -> {
      // Same user-visible ID and pinned alias...
      summary.id |> should.equal(a.id)
      summary.model |> should.equal("alpha")
      // ...and the rehydrated transcript: system + user + "hi". Metrics
      // are in-memory only by design, so they restart empty.
      summary.message_count |> should.equal(3)
      summary.metrics |> should.equal([])
    }
    Error(_) -> panic as "expected the restarted thread"
  }

  // The restarted actor is usable under the same ID and its transcript
  // survived the crash verbatim (system, user, assistant).
  let assert Ok(subject) = thread_registry.get(registry, a.id)
  let sub = process.new_subject()
  process.send(subject, thread.Join(sub, 0))
  let _ = process.receive(sub, 2000)
  let tr = thread.snapshot(subject)
  transcript.length(tr) |> should.equal(3)
  transcript.model(tr) |> should.equal("alpha")
  should.equal(thread.send_message(subject, "again"), thread.Sent)
  // Drain to the terminal event so the commit has landed before snapshot.
  let _ = drain(sub, 4)
  let tr = thread.snapshot(subject)
  transcript.length(tr) |> should.equal(5)
}

/// The delete cascade must survive a record whose named subject has no
/// owner behind it (CodeRabbit PR review on #137): a failed restart
/// leaves `start_error` set and the name unregistered — a send to it
/// panics the registry (the archive notify has skipped such records
/// since the cubic PR review; the delete path now shares that
/// discipline). The kill is the real stop for such a record; Stop is
/// the graceful cancel-commit for live actors only.
pub fn delete_survives_a_failed_start_record_test() {
  // The Down replacement rehydrates (the mock seam holds the rows), and
  // this starter refuses any HYDRATED argument — exactly the restart —
  // so the record is left with a failed start and no live actor. It is
  // hidden from `list_threads` (the unavailable discipline) and its GET
  // retries the rehydrate, which the starter refuses again.
  let #(registry, seam) =
    start_registry_keeping_seam_with(
      fn(argument: thread_registry.ChildArgument) {
        case argument.spec.hydrated {
          True -> Error(actor.InitFailed("restarted child refused"))
          False -> thread_registry.thread_child(argument)
        }
      },
      store_mock.seam(store_mock.start()),
    )
  let a = create(registry, "alpha", happy_runner)
  process.kill(a.pid)
  wait_for_down(a.pid)

  // Setup state, not just the outcome: hidden from listings, but the
  // store row stands — the delete has something real to remove.
  thread_registry.list_threads(registry) |> should.equal([])
  let assert Ok(_) = seam.get_thread(a.id)

  // Deleting the failed-start record must complete: the dead subject is
  // skipped, the store row goes, and the registry keeps answering.
  thread_registry.delete_thread(registry, a.id) |> should.be_true
  seam.get_thread(a.id)
  |> should.equal(Error("no stored thread " <> a.id))
  thread_registry.get(registry, a.id) |> should.equal(Error(Nil))
  thread_registry.delete_thread(registry, a.id) |> should.be_false
}

/// A child starter that cannot produce an actor: `Create` must report the
/// failure instead of crashing the registry (plan §8).
pub fn startup_failure_is_surfaced_not_a_crash_test() {
  let registry =
    start_registry_with(fn(_argument) {
      Error(actor.InitFailed("child start failed"))
    })

  case
    thread_registry.create_with_toolset(
      registry,
      new_thread(store_mock.fixture_provider_id, "alpha"),
      toolset(happy_runner),
    )
  {
    Error(thread_registry.StartFailed(_reason)) -> Nil
    _ -> panic as "expected a StartFailed error"
  }

  // The registry survived and still answers its protocol.
  thread_registry.list_threads(registry) |> should.equal([])
  thread_registry.get(registry, "s1") |> should.equal(Error(Nil))
}

// ---------------------------------------------------------------------------
// M3 thread organization: metadata, ordering, delete
// ---------------------------------------------------------------------------

fn find_summary(
  registry: process.Subject(thread_registry.Msg),
  id: String,
) -> thread.ThreadSummary {
  let assert Ok(summary) =
    thread_registry.list_threads(registry)
    |> list.find(fn(s) { s.id == id })
  summary
}

pub fn new_threads_start_with_default_metadata_test() {
  let registry = start_registry()
  let a = create(registry, "alpha", happy_runner)
  let summary = find_summary(registry, a.id)
  should.equal(summary.title, "")
  should.equal(summary.title_source, thread.AutoTitle)
  should.be_false(summary.pinned)
  should.equal(summary.tags, [])
  should.be_false(summary.archived)
  // created_at is a real wall-clock epoch; an empty thread's activity is
  // its creation time.
  should.be_true(summary.created_at > 1_600_000_000)
  should.equal(summary.last_active_at, summary.created_at)
}

pub fn set_title_marks_manual_and_auto_never_clobbers_test() {
  let registry = start_registry()
  let a = create(registry, "alpha", happy_runner)

  // Auto-title applies while the title is the untouched auto default…
  thread_registry.auto_title(registry, a.id, "first message")
  |> should.be_true
  find_summary(registry, a.id).title |> should.equal("first message")
  // …and only once: a second auto-title is refused.
  thread_registry.auto_title(registry, a.id, "other message")
  |> should.be_false
  find_summary(registry, a.id).title |> should.equal("first message")

  // A manual rename wins and pins the title source…
  thread_registry.set_title(registry, a.id, "renamed") |> should.be_true
  let renamed = find_summary(registry, a.id)
  should.equal(renamed.title, "renamed")
  should.equal(renamed.title_source, thread.ManualTitle)

  // …so no later auto-generation can clobber it.
  thread_registry.auto_title(registry, a.id, "sneaky") |> should.be_false
  find_summary(registry, a.id).title |> should.equal("renamed")

  // Unknown IDs report failure without crashing.
  thread_registry.set_title(registry, "nope", "x") |> should.be_false
  thread_registry.auto_title(registry, "nope", "x") |> should.be_false
}

pub fn set_tags_normalizes_on_write_test() {
  let registry = start_registry()
  let a = create(registry, "alpha", happy_runner)

  thread_registry.set_tags(registry, a.id, [" work ", "", "notes", "work"])
  |> should.be_true
  find_summary(registry, a.id).tags
  |> should.equal(["work", "notes"])

  // Clearing works; unknown IDs fail.
  thread_registry.set_tags(registry, a.id, []) |> should.be_true
  find_summary(registry, a.id).tags |> should.equal([])
  thread_registry.set_tags(registry, "nope", ["x"]) |> should.be_false
}

pub fn set_pinned_and_archived_roundtrip_test() {
  let registry = start_registry()
  let a = create(registry, "alpha", happy_runner)

  thread_registry.set_pinned(registry, a.id, True) |> should.be_true
  find_summary(registry, a.id).pinned |> should.be_true

  thread_registry.set_archived(registry, a.id, True) |> should.be_true
  find_summary(registry, a.id).archived |> should.be_true
  // Archiving implicitly unpins (see the dedicated invariant test).
  find_summary(registry, a.id).pinned |> should.be_false

  // Archived threads stay listed (soft-hide is the caller's business) and
  // restorable.
  thread_registry.set_archived(registry, a.id, False) |> should.be_true
  find_summary(registry, a.id).archived |> should.be_false

  thread_registry.set_pinned(registry, "nope", True) |> should.be_false
  thread_registry.set_archived(registry, "nope", True) |> should.be_false
}

/// Invariant: an archived thread is never pinned. Archiving clears the
/// pin; pinning an archived thread is refused; restoring does not
/// resurrect an old pin.
pub fn archived_threads_are_never_pinned_test() {
  let registry = start_registry()
  let a = create(registry, "alpha", happy_runner)
  let b = create(registry, "beta", happy_runner)

  // Pin, then archive: the pin is gone.
  thread_registry.set_pinned(registry, a.id, True) |> should.be_true
  thread_registry.set_archived(registry, a.id, True) |> should.be_true
  find_summary(registry, a.id).pinned |> should.be_false

  // Restore: the pin stays gone (the user re-pins if they still want it).
  thread_registry.set_archived(registry, a.id, False) |> should.be_true
  find_summary(registry, a.id).pinned |> should.be_false

  // Pinning an archived thread is refused outright.
  thread_registry.set_archived(registry, b.id, True) |> should.be_true
  thread_registry.set_pinned(registry, b.id, True) |> should.be_false
  find_summary(registry, b.id).pinned |> should.be_false

  // Unpinning an archived thread is a harmless success (it is already
  // unpinned by the invariant).
  thread_registry.set_pinned(registry, b.id, False) |> should.be_true
}

/// Pinned first, then most recently active first. Distinct wall seconds
/// separate the threads so the ordering is deterministic.
pub fn list_orders_pinned_then_recency_test() {
  let registry = start_registry()
  let a = create(registry, "alpha", happy_runner)
  process.sleep(1100)
  let b = create(registry, "beta", happy_runner)

  // b was created (and so last active) later: b leads.
  thread_registry.list_threads(registry)
  |> list.map(fn(s) { s.id })
  |> should.equal([b.id, a.id])

  // Pinning a lifts it above the more recent b.
  should.be_true(thread_registry.set_pinned(registry, a.id, True))
  thread_registry.list_threads(registry)
  |> list.map(fn(s) { s.id })
  |> should.equal([a.id, b.id])

  // Unpinned again, a turn on the older thread makes it the most recent.
  should.be_true(thread_registry.set_pinned(registry, a.id, False))
  process.sleep(1100)
  should.equal(thread.send_message(a.subject, "bump"), thread.Sent)
  process.sleep(50)
  thread_registry.list_threads(registry)
  |> list.map(fn(s) { s.id })
  |> should.equal([a.id, b.id])
  // And its activity moved past its creation time.
  let summary = find_summary(registry, a.id)
  should.be_true(summary.last_active_at > summary.created_at)
}

pub fn delete_removes_the_thread_hard_test() {
  let registry = start_registry()
  let a = create(registry, "alpha", happy_runner)
  let b = create(registry, "beta", happy_runner)

  thread_registry.delete_thread(registry, a.id) |> should.be_true
  thread_registry.list_threads(registry)
  |> list.map(fn(s) { s.id })
  |> should.equal([b.id])
  thread_registry.get(registry, a.id) |> should.equal(Error(Nil))

  // Deleting is one-shot: the second attempt reports unknown.
  thread_registry.delete_thread(registry, a.id) |> should.be_false
  thread_registry.delete_thread(registry, "nope") |> should.be_false
}

/// Deleting while a turn streams: the actor is stopped (cancel path) and
/// the row disappears; the registry and its other threads survive.
pub fn delete_while_streaming_drops_the_row_test() {
  let registry = start_registry()
  let a = create(registry, "alpha", blocking_runner)
  let b = create(registry, "beta", happy_runner)
  should.equal(thread.send_message(a.subject, "mid-turn"), thread.Sent)
  process.sleep(50)

  thread_registry.delete_thread(registry, a.id) |> should.be_true
  process.sleep(100)

  thread_registry.list_threads(registry)
  |> list.map(fn(s) { s.id })
  |> should.equal([b.id])
  // The registry still answers and the survivor still works.
  thread_registry.get(registry, b.id) |> should.be_ok
  should.equal(thread.send_message(b.subject, "still here"), thread.Sent)
}

/// A runner that parks on its cancel subject until Stop arrives — the
/// stand-in for a live streaming turn.
fn blocking_runner(
  _cfg,
  tr,
  cancel,
  _delivery,
  _environment,
  _call_context,
  _skills,
  _on_event,
) -> thread.TurnOutcome {
  let selector =
    process.new_selector()
    |> process.select_map(cancel, fn(_) { Nil })
  let _ = process.selector_receive(selector, 5000)
  thread.StreamStopped(tr, None)
}

// ---------------------------------------------------------------------------
// Utility-tags P4 (§5): model-tag merge, provenance guards, TagCorpus
// ---------------------------------------------------------------------------

/// Seed one stored (dormant) thread row carrying display tags — what
/// the corpus and merge tests fork from. `message_count` 3 keeps the
/// row out of the boot sweep (a used thread), and the row lands with
/// its auto path open (insert_thread defaults `tags_source` 'auto'),
/// exactly like a stored row this feature's era created.
fn seed_with_tags(seam: store.Store, id: String, tags: List(String)) -> Nil {
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(Nil) =
    seam.insert_thread(
      store.StoredSummary(
        id: id,
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        meta: thread.ThreadMeta(
          title: "stored " <> id,
          title_source: thread.AutoTitle,
          pinned: False,
          archived: False,
          tags: tags,
          tags_manual: [],
          tags_source: thread.AutoTags,
          bot_id: None,
          parent_thread_id: None,
          project_slug: None,
          schedule_id: None,
          read_only: False,
          created_at: 1_700_000_000,
        ),
        last_active_at: 1_700_000_000,
        toolset: thread_registry.plain_entries(
          tools.default_names(test_config()),
        ),
        skills: [],
        workspace_root: None,
        workspaces: None,
        roster: None,
        message_count: 3,
        context_window: None,
        last_context_tokens: None,
        workspace_net: bot.NetNone,
        workspace_domains: [],
      ),
      "test system prompt",
    )
  Nil
}

/// The model-metadata upgrade (§3.5): applies while BOTH provenance
/// columns are 'auto' — the title replaces the placeholder and the
/// attempt's tags land as the display set — and is refused WHOLE under
/// a manual title rename OR a manual tag edit: each closes its side
/// forever, and neither write of the one ask survives alone.
pub fn upgrade_applies_under_both_auto_guards_test() {
  let registry = start_registry()
  let a = create(registry, "alpha", happy_runner)

  // Both-auto: applied, fresh metadata in the reply.
  thread_registry.upgrade_auto_title(registry, a.id, "Model Title", [
    "login", "auth",
  ])
  |> should.equal(
    thread_registry.UpgradeApplied("Model Title", ["login", "auth"]),
  )
  let summary = find_summary(registry, a.id)
  should.equal(summary.title, "Model Title")
  should.equal(summary.title_source, thread.AutoTitle)
  should.equal(summary.tags, ["login", "auth"])

  // A manual title rename closes the title side: whole ask refused.
  let b = create(registry, "beta", happy_runner)
  should.be_true(thread_registry.set_title(registry, b.id, "renamed"))
  thread_registry.upgrade_auto_title(registry, b.id, "Sneaky", ["x"])
  |> should.equal(thread_registry.UpgradeRefused)
  let summary = find_summary(registry, b.id)
  should.equal(summary.title, "renamed")
  should.equal(summary.tags, [])

  // A manual tag edit closes the tags side: same refusal, even though
  // the title side is still auto.
  let c = create(registry, "gamma", happy_runner)
  should.be_true(thread_registry.set_tags(registry, c.id, ["mine"]))
  thread_registry.upgrade_auto_title(registry, c.id, "Sneaky", ["x"])
  |> should.equal(thread_registry.UpgradeRefused)
  let summary = find_summary(registry, c.id)
  should.equal(summary.title, "")
  should.equal(summary.tags, ["mine"])
}

/// The merge itself (§3.5), on a dormant row carrying LEGACY spellings:
/// existing display entries pass through VERBATIM in order, a canonical
/// twin of a legacy spelling is not a duplicate (the presence check
/// compares through the shared normalization), new tags append
/// normalized, and the union caps at 5 per thread.
pub fn upgrade_union_order_verbatim_and_cap_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  seed_with_tags(seam, "s1", ["Work Notes", "login"])
  let registry = start_registry_over(seam)

  thread_registry.upgrade_auto_title(registry, "s1", "Model Title", [
    "work-notes", "AUTH", "cache", "ops",
  ])
  |> should.equal(
    thread_registry.UpgradeApplied("Model Title", [
      "Work Notes", "login", "auth", "cache", "ops",
    ]),
  )
  // The cap: a later attempt's further tag cannot grow past five — the
  // existing order wins, the newcomer falls off.
  thread_registry.upgrade_auto_title(registry, "s1", "Retitled", ["extra"])
  |> should.equal(
    thread_registry.UpgradeApplied("Retitled", [
      "Work Notes", "login", "auth", "cache", "ops",
    ]),
  )
  find_summary(registry, "s1").tags
  |> should.equal(["Work Notes", "login", "auth", "cache", "ops"])
}

/// The review-caught P1 (§3.5): a manual `SetTags` racing an in-flight
/// apply refuses the apply. The worker forked while the row was
/// both-auto; the manual save lands FIRST (directly in the store,
/// behind the registry's memory); the worker's guarded write-through —
/// `tags_source` checked atomically by the SQL — is refused, and the
/// registry honors the refusal without mutating anything.
pub fn manual_tag_save_racing_in_flight_apply_refuses_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let registry = start_registry_over(seam)
  let a = create(registry, "alpha", happy_runner)

  // The manual save lands in the store behind the registry's back; its
  // in-memory record still says both-auto, exactly like an in-flight
  // worker that forked before the save.
  should.equal(seam.set_tags(a.id, ["mine"]), Ok(Nil))

  thread_registry.upgrade_auto_title(registry, a.id, "Model Title", [
    "model-tag",
  ])
  |> should.equal(thread_registry.UpgradeRefused)
  let summary = find_summary(registry, a.id)
  should.equal(summary.title, "")
  should.equal(summary.tags, [])
  // The store recorded the manual save and never an upgrade.
  store_mock.events(mock)
  |> list.filter(fn(event) {
    case event {
      store_mock.EvSetTags(id, _) -> id == a.id
      store_mock.EvAutoMetaUpgrade(_, _, _) -> True
      _ -> False
    }
  })
  |> should.equal([store_mock.EvSetTags(a.id, ["mine"])])
}

/// `SetTags` writes all three fields through (§3.5): the user's
/// (normalized) set becomes the display set AND the manual set, and the
/// row's auto path closes — `tags_source = 'manual'` — in one atomic
/// statement.
pub fn set_tags_writes_display_manual_and_source_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let registry = start_registry_over(seam)
  let a = create(registry, "alpha", happy_runner)

  should.be_true(
    thread_registry.set_tags(registry, a.id, [" Work ", "notes", "work"]),
  )
  find_summary(registry, a.id).tags |> should.equal(["work", "notes"])

  let assert Ok(stored) = seam.get_thread(a.id)
  should.equal(stored.summary.meta.tags, ["work", "notes"])
  should.equal(stored.summary.meta.tags_manual, ["work", "notes"])
  should.equal(stored.summary.meta.tags_source, thread.ManualTags)
  // The mock recorded exactly the normalized tags write.
  store_mock.events(mock)
  |> list.filter(fn(event) {
    case event {
      store_mock.EvSetTags(_, _) -> True
      _ -> False
    }
  })
  |> should.equal([store_mock.EvSetTags(a.id, ["work", "notes"])])
}

/// `SetTags` on a FAILING store write keeps the in-memory freeze (the
/// documented degrade mode, §3.5): the record says manual, the reply
/// says applied, and a later utility apply is still refused by the
/// in-memory twin check — the store is never consulted again. The
/// stale persisted row is harmless in this pass; the next manual save
/// re-attempts the triple-write and heals it.
pub fn set_tags_store_failure_keeps_in_memory_freeze_test() {
  let mock = store_mock.start()
  let seam =
    store.Store(..store_mock.seam(mock), set_tags: fn(_id, _tags) {
      Error("disk full")
    })
  let registry = start_registry_over(seam)
  let a = create(registry, "alpha", happy_runner)

  should.be_true(thread_registry.set_tags(registry, a.id, ["work"]))
  find_summary(registry, a.id).tags |> should.equal(["work"])

  // The freeze stands in memory: a later apply is refused without the
  // store being asked.
  thread_registry.upgrade_auto_title(registry, a.id, "Model Title", ["x"])
  |> should.equal(thread_registry.UpgradeRefused)
  // The mock saw neither the failed save nor any upgrade.
  store_mock.events(mock)
  |> list.filter(fn(event) {
    case event {
      store_mock.EvSetTags(_, _) | store_mock.EvAutoMetaUpgrade(_, _, _) -> True
      _ -> False
    }
  })
  |> should.equal([])
}

/// `TagCorpus` (§3.3) is deterministic for a given registry state:
/// normalize-BEFORE-counting pools `Work Notes` / `work notes` /
/// `WORK-NOTES` into one entry; the frequency floor (≥ 2 threads)
/// keeps singletons out of Y; ordering is count descending with an
/// alphabetical tie-break.
pub fn tag_corpus_floor_order_and_tiebreak_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  seed_with_tags(seam, "s1", ["cache", "login", "Work Notes"])
  seed_with_tags(seam, "s2", ["cache", "auth", "work notes"])
  seed_with_tags(seam, "s3", ["auth", "WORK-NOTES", "singleton"])
  let registry = start_registry_over(seam)

  // work-notes: 3 threads pooled across spellings, so it leads; auth
  // and cache tie at 2 — alphabetical; login and singleton sit below
  // the floor and never reach Y.
  thread_registry.tag_corpus(registry)
  |> should.equal(["work-notes", "auth", "cache"])
}

/// The corpus counts EVERY thread the registry knows — active records
/// plus dormant summaries — and the floor counts THREADS, not mentions
/// (`normalize_tags` dedupes within one thread before counting).
pub fn tag_corpus_counts_active_and_dormant_by_thread_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  seed_with_tags(seam, "s1", ["shared", "dormant-only"])
  let registry = start_registry_over(seam)
  let a = create(registry, "alpha", happy_runner)
  should.be_true(
    thread_registry.set_tags(registry, a.id, [
      "shared",
      "active-only",
      "shared",
    ]),
  )

  // "shared" reaches the floor across one dormant + one active
  // thread; the singletons do not; the repeated mention in one save
  // still counts once.
  thread_registry.tag_corpus(registry)
  |> should.equal(["shared"])
}

/// The 30-entry cap: with more qualifying tags than the cap, the corpus
/// keeps thirty (all tied here) in the deterministic tie-break order —
/// 31 and beyond never reach Y.
fn tag_names(n: Int, acc: List(Int)) -> List(Int) {
  case n {
    0 -> list.reverse(acc)
    _ -> tag_names(n - 1, [n, ..acc])
  }
}

pub fn tag_corpus_caps_at_thirty_entries_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  // "tag-01" … "tag-35", zero-padded so the alphabetical tie-break is
  // also the numeric order.
  let tags =
    tag_names(35, [])
    |> list.map(fn(n) { "tag-" <> string.pad_start(int.to_string(n), 2, "0") })
  seed_with_tags(seam, "s1", tags)
  seed_with_tags(seam, "s2", tags)
  let registry = start_registry_over(seam)

  let corpus = thread_registry.tag_corpus(registry)
  list.length(corpus) |> should.equal(30)
  // The alphabetical tie-break fills the cap: tag-01 … tag-30 survive,
  // tag-31 … tag-35 fall off.
  should.be_true(list.contains(corpus, "tag-30"))
  should.be_false(list.contains(corpus, "tag-31"))
  case list.first(corpus) {
    Ok(first) -> should.equal(first, "tag-01")
    Error(_) -> panic as "expected a corpus"
  }
}

/// The 30 × 24 embedding bound holds BY CONSTRUCTION (§3.3): a 10 KB
/// legacy tag enters the corpus truncated at 24 kebab characters, and
/// case-insensitive pooling folds its spellings into the one bounded
/// entry — whatever older rows contain, Y's corpus share is bounded.
pub fn tag_corpus_truncates_and_pools_legacy_tags_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  // ~10 KB, mixed case and spacing: hostile to the bound, benign after
  // normalization.
  let flood = string.repeat("Ab Cd ", 1700)
  seed_with_tags(seam, "s1", [flood])
  seed_with_tags(seam, "s2", [string.lowercase(flood)])
  let registry = start_registry_over(seam)

  let corpus = thread_registry.tag_corpus(registry)
  should.equal(corpus, ["ab-cd-ab-cd-ab-cd-ab-cd-"])
  // Every entry obeys the per-tag cap: 30 × 24 is the hard ceiling.
  list.each(corpus, fn(tag) { should.be_true(string.length(tag) <= 24) })
}

// ---------------------------------------------------------------------------
// Boot sweep of never-used threads
// ---------------------------------------------------------------------------

/// Boot a factory + registry pair over an injectable store, so the sweep
/// runs against whatever the store was pre-seeded with — exactly what
/// production boot sees after a restart.
fn start_registry_over(
  persistence: store.Store,
) -> process.Subject(thread_registry.Msg) {
  // Threads created over this seam pin the fixture provider, and the
  // sweep tests below seed rows directly — both need it to exist.
  start_registry_keeping_seam_with(thread_registry.thread_child, persistence).0
}

/// Seed one stored thread row directly through the seam.
fn seed(
  seam: store.Store,
  id: String,
  title: String,
  title_source: thread.TitleSource,
  pinned: Bool,
  archived: Bool,
  message_count: Int,
) -> Nil {
  seed_at(
    seam,
    id,
    title,
    title_source,
    pinned,
    archived,
    message_count,
    1_700_000_000,
  )
}

/// Like `seed`, with an explicit `last_active_at` (epoch seconds) so the
/// sweep's grace window can be exercised.
fn seed_at(
  seam: store.Store,
  id: String,
  title: String,
  title_source: thread.TitleSource,
  pinned: Bool,
  archived: Bool,
  message_count: Int,
  last_active_at: Int,
) -> Nil {
  // The seeded row pins the fixture provider; the FK (enforced by the
  // mock too) needs it in place before the insert.
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(Nil) =
    seam.insert_thread(
      store.StoredSummary(
        id: id,
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        meta: thread.ThreadMeta(
          title: title,
          title_source: title_source,
          pinned: pinned,
          archived: archived,
          tags: [],
          tags_manual: [],
          tags_source: thread.AutoTags,
          bot_id: None,
          parent_thread_id: None,
          project_slug: None,
          schedule_id: None,
          read_only: False,
          created_at: last_active_at,
        ),
        last_active_at: last_active_at,
        toolset: thread_registry.plain_entries(
          tools.default_names(test_config()),
        ),
        skills: [],
        workspace_root: None,
        workspaces: None,
        roster: None,
        message_count: message_count,
        context_window: None,
        last_context_tokens: None,
        workspace_net: bot.NetNone,
        workspace_domains: [],
      ),
      "test system prompt",
    )
  case archived {
    True -> {
      let assert Ok(Nil) = seam.archive(id)
      Nil
    }
    False -> Nil
  }
}

/// Like `seed`, with a frozen workspace root (an environment thread —
/// the sweep's never-used ceiling for those is 2, system + roster).
fn seed_env(seam: store.Store, id: String, message_count: Int) -> Nil {
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(Nil) =
    seam.insert_thread(
      store.StoredSummary(
        id: id,
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        meta: thread.ThreadMeta(..fresh_meta(), created_at: 1_700_000_000),
        toolset: thread_registry.plain_entries(["bash"]),
        skills: [],
        workspace_root: Some("/srv/old-root"),
        workspaces: None,
        roster: None,
        last_active_at: 1_700_000_000,
        message_count: message_count,
        context_window: None,
        last_context_tokens: None,
        workspace_net: bot.NetNone,
        workspace_domains: [],
      ),
      "test system prompt",
    )
  Nil
}

/// A used channel row hanging off `parent` — the boot-sweep regression
/// rig: committed history (message_count 3) behind the parent link.
fn seed_channel(seam: store.Store, id: String, parent: String) -> Nil {
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(Nil) =
    seam.insert_thread(
      store.StoredSummary(
        id: id,
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        meta: thread.ThreadMeta(
          title: "beta",
          title_source: thread.AutoTitle,
          pinned: False,
          tags: [],
          tags_manual: [],
          tags_source: thread.AutoTags,
          archived: False,
          bot_id: None,
          parent_thread_id: option.Some(parent),
          project_slug: None,
          schedule_id: None,
          read_only: False,
          created_at: 1_700_000_000,
        ),
        toolset: thread_registry.plain_entries(
          tools.default_names(test_config()),
        ),
        skills: [],
        workspace_root: None,
        workspaces: None,
        roster: None,
        last_active_at: 1_700_000_060,
        message_count: 3,
        context_window: None,
        last_context_tokens: None,
        workspace_net: bot.NetNone,
        workspace_domains: [],
      ),
      "test system prompt",
    )
  Nil
}

fn listed_ids(registry: process.Subject(thread_registry.Msg)) -> List(String) {
  thread_registry.list_threads(registry)
  |> list.map(fn(summary) { summary.id })
  |> list.sort(string.compare)
}

/// The litter older boots left behind — empty (system-prompt-only),
/// auto-titled, unpinned, archived or not — is swept at boot, in ONE
/// bulk prune. Anything with a user message, a manual rename, a pin, or
/// an empty thread FRESHER than the grace window survives: that last
/// one may belong to another concurrently-running server's live actor.
pub fn boot_sweep_deletes_never_used_threads_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  // Swept: stale never-used rows from earlier runs.
  seed(seam, "s1", "", thread.AutoTitle, False, False, 1)
  seed(seam, "s2", "", thread.AutoTitle, False, True, 1)
  // Swept too: a never-used ENV thread (system + roster row = 2 —
  // cubic PR review: the ceiling is per-shape, or abandoned empty env
  // threads would live forever).
  seed_env(seam, "s7", 2)
  // Kept: used, manually renamed, pinned…
  seed(seam, "s3", "hello world", thread.AutoTitle, False, False, 3)
  // Kept: a SENT env thread (first commit takes the count to >= 3).
  seed_env(seam, "s8", 3)
  seed(seam, "s4", "keep me", thread.ManualTitle, False, False, 1)
  seed(seam, "s5", "", thread.AutoTitle, True, False, 1)
  // …and a never-used thread created moments ago (grace window).
  seed_at(
    seam,
    "s6",
    "",
    thread.AutoTitle,
    False,
    False,
    1,
    timing.wall_now_s(),
  )

  let registry = start_registry_over(seam)
  listed_ids(registry) |> should.equal(["s3", "s4", "s5", "s6", "s8"])

  let swept =
    store_mock.events(mock)
    |> list.filter_map(fn(event) {
      case event {
        store_mock.EvPruneNeverUsed(ids) -> Ok(ids)
        _ -> Error(Nil)
      }
    })
    |> list.flatten
  swept |> should.equal(["s1", "s2", "s7"])
}

/// A parent with a channel child is NEVER swept, however empty and
/// stale it looks on the sweep's own filters: the FK's CASCADE would
/// delete the child's committed history with it. A parent looks
/// never-used until its first turn commits, so a crash mid-first-turn
/// plus a restart past the grace window is exactly this state
/// (CodeRabbit PR review on #137).
pub fn boot_sweep_spares_parent_with_channel_child_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  // The parent is sweeps-eligible on EVERY filter: empty, auto-titled,
  // unpinned, far past the grace window.
  seed(seam, "s-parent", "", thread.AutoTitle, False, False, 1)
  // Its channel carries committed history (count 3 — it survives on
  // its own filters too; the parent is what needs the child check).
  seed_channel(seam, "s-child", "s-parent")

  let registry = start_registry_over(seam)
  // The parent survives the sweep and lists (the channel is
  // second-class: stored, never listed).
  listed_ids(registry) |> should.equal(["s-parent"])
  let swept =
    store_mock.events(mock)
    |> list.filter_map(fn(event) {
      case event {
        store_mock.EvPruneNeverUsed(ids) -> Ok(ids)
        _ -> Error(Nil)
      }
    })
    |> list.flatten
  swept |> should.equal([])
  let assert Ok(_) = seam.get_thread("s-child")
}

/// Minted ids seed past PRE-sweep stored ids: a swept id is never reused,
/// so a create right after boot cannot collide with a row a failed sweep
/// delete may have left behind.
pub fn create_after_sweep_mints_past_swept_ids_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  seed(seam, "s1", "", thread.AutoTitle, False, False, 1)

  let registry = start_registry_over(seam)
  let record = create(registry, "alpha", happy_runner)
  record.id |> should.equal("s2")
}

/// A prune that fails keeps every thread listed (dormant): the sidebar
/// must never show fewer rows than the store holds, and the next boot
/// retries the sweep.
pub fn boot_sweep_prune_failure_keeps_thread_test() {
  let mock = store_mock.start()
  let seam =
    store.Store(..store_mock.seam(mock), prune_never_used: fn() {
      Error("disk full")
    })
  seed(seam, "s1", "", thread.AutoTitle, False, False, 1)

  let registry = start_registry_over(seam)
  listed_ids(registry) |> should.equal(["s1"])
}

// ---------------------------------------------------------------------------
// P3: provider resolution on the create path
// ---------------------------------------------------------------------------

/// An unknown provider id refuses the create BEFORE any thread actor or
/// row exists (multi-provider §8: a thread is only ever created with its
/// (provider, model) pin in place).
pub fn create_rejects_unknown_provider_test() {
  let registry = start_registry()
  thread_registry.create_with_toolset(
    registry,
    new_thread("p-nope", "alpha"),
    toolset(happy_runner),
  )
  |> should.equal(
    Error(thread_registry.ProviderFailed(thread_registry.ProviderUnknown)),
  )
  thread_registry.list_threads(registry) |> should.equal([])
}

/// A disabled provider cannot back a new thread either — disabling is
/// the reversible delete, and resolve refuses it.
pub fn create_rejects_disabled_provider_test() {
  let factory_name = process.new_name("nexus_test_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let persistence = store_mock.seam(store_mock.start())
  store_mock.ensure_fixture_provider(persistence)
  store_mock.ensure_fixture_bot(persistence)
  let disabled: thread_registry.ResolveProvider = fn(id) {
    case id == store_mock.fixture_provider_id {
      True -> Error(thread_registry.ProviderDisabled)
      False -> Error(thread_registry.ProviderUnknown)
    }
  }
  let assert Ok(started) =
    thread_registry.start(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_test_registry"),
      persistence,
      disabled,
      process.new_name("nexus_bot_registry"),
      None,
      dict.new(),
      dict.new(),
      None,
    )
  thread_registry.create_with_toolset(
    started.data,
    new_thread(store_mock.fixture_provider_id, "alpha"),
    toolset(happy_runner),
  )
  |> should.equal(
    Error(thread_registry.ProviderFailed(thread_registry.ProviderDisabled)),
  )
}

/// The runner a created thread actually runs receives the endpoint the
/// resolver produced — the frozen provider transport (P3 acceptance:
/// "a thread streams via its frozen endpoint").
pub fn created_thread_runner_gets_resolved_endpoint_test() {
  let seen = process.new_subject()
  let capturing = fn(
    endpoint,
    tr,
    _cancel,
    _delivery,
    _environment,
    _call_context,
    _skills,
    _on_event,
  ) {
    process.send(seen, endpoint)
    thread.StreamDone(stats(), transcript.append_assistant(tr, "ok"))
  }
  let registry = start_registry()
  let _record = create(registry, "alpha", capturing)
  // A send makes the thread's worker invoke the runner.
  let assert Ok(sess) = thread_registry.get(registry, "s1")
  should.equal(thread.send_message(sess, "hi"), thread.Sent)
  let assert Ok(endpoint) = process.receive(seen, 2000)
  endpoint |> should.equal(test_endpoint())
}

// ---------------------------------------------------------------------------
// Bots plan P1: create-from-bot provenance (bots → frozen columns)
// ---------------------------------------------------------------------------

/// A rig that KEEPS its seam, so tests can seed bot rows and read back
/// frozen thread columns.
fn start_registry_keeping_seam() -> #(
  process.Subject(thread_registry.Msg),
  store.Store,
) {
  start_registry_keeping_seam_with(
    thread_registry.thread_child,
    store_mock.seam(store_mock.start()),
  )
}

/// The ONE boot body behind the registry rigs: factory + registry over
/// `persistence`, keeping the seam so callers can seed rows and read
/// back stored columns.
fn start_registry_keeping_seam_with(
  child: fn(thread_registry.ChildArgument) ->
    actor.StartResult(process.Subject(thread.Msg)),
  persistence: store.Store,
) -> #(process.Subject(thread_registry.Msg), store.Store) {
  let factory_name = process.new_name("nexus_test_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder_with_child(
      factory_name,
      child,
    ))
  store_mock.ensure_fixture_provider(persistence)
  store_mock.ensure_fixture_bot(persistence)
  let assert Ok(started) =
    thread_registry.start(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_test_registry"),
      persistence,
      fixture_resolver(),
      // Bots P3c: the delivery wrapper's sender-name ask resolves this
      // name at ask time; no bot registry actor needs to exist for tests
      // that never deliver.
      process.new_name("nexus_bot_registry"),
      None,
      dict.new(),
      dict.new(),
      None,
    )
  #(started.data, persistence)
}

fn seed_bot(
  seam: store.Store,
  id: String,
  prompt: option.Option(String),
) -> Result(Nil, String) {
  seed_bot_with_tools(seam, id, prompt, None)
}

/// Same, with the bot's toolset (bots plan P2's live template field).
fn seed_bot_with_tools(
  seam: store.Store,
  id: String,
  prompt: option.Option(String),
  tools: option.Option(List(String)),
) -> Result(Nil, String) {
  seam.insert_bot(
    bot.Bot(
      id: id,
      name: "bot " <> id,
      description: "",
      provider_id: store_mock.fixture_provider_id,
      model: "alpha",
      system_prompt: prompt,
      tools: tools,
      mcp_servers: [],
      allow_inbound: True,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
      context_window: None,
      workspace_mode: bot.WorkspaceThread,
      workspace_net: bot.NetNone,
      workspace_domains: [],
      skill_mode: bot.SkillsSelected,
      skill_ids: [],
    ),
  )
}

/// A dormant stored thread with a MANUAL title (survives the boot sweep)
/// carrying an explicit toolset snapshot — the hydration rigs' fixture.
fn stored_with_toolset(id: String, names: List(String)) -> store.StoredSummary {
  store.StoredSummary(
    id: id,
    provider_id: store_mock.fixture_provider_id,
    model: "alpha",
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
      project_slug: None,
      schedule_id: None,
      read_only: False,
      created_at: timing.wall_now_s(),
    ),
    toolset: thread_registry.plain_entries(names),
    skills: [],
    workspace_root: None,
    workspaces: None,
    roster: None,
    last_active_at: timing.wall_now_s(),
    message_count: 1,
    context_window: None,
    last_context_tokens: None,
    workspace_net: bot.NetNone,
    workspace_domains: [],
  )
}

type Boot {
  Boot(registry: process.Subject(thread_registry.Msg))
}

/// Boot a registry over `seam` with the test config's default bundle —
/// the hydration rigs (dormant threads rehydrate from their snapshots).
/// `spec_captor` receives every child `ThreadSpec` the factory starts,
/// so the rigs can assert WHICH toolset bundle a hydration selected
/// (the persisted snapshot, not the boot default — the distinction a
/// bare `get → Ok` cannot make).
fn boot(
  seam: store.Store,
  spec_captor: process.Subject(thread.ThreadSpec),
) -> Boot {
  boot_with_config(seam, test_config(), spec_captor)
}

fn boot_with_config(
  seam: store.Store,
  cfg: config.Config,
  spec_captor: process.Subject(thread.ThreadSpec),
) -> Boot {
  let factory_name = process.new_name("nexus_hydration_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(
      thread_registry.factory_builder_with_child(
        factory_name,
        fn(argument: thread_registry.ChildArgument) {
          process.send(spec_captor, argument.spec)
          thread_registry.thread_child(argument)
        },
      ),
    )
  let assert Ok(started) =
    thread_registry.start(
      cfg,
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_hydration_registry"),
      seam,
      fixture_resolver(),
      // Bots P3c: the delivery wrapper's sender-name ask resolves this
      // name at ask time; no bot registry actor needs to exist for tests
      // that never deliver.
      process.new_name("nexus_bot_registry"),
      None,
      dict.new(),
      dict.new(),
      None,
    )
  Boot(registry: started.data)
}

/// What `thread_create.create_thread_from_bot` asks for once it has
/// resolved the bot: the bot's explicit prompt, and its id as
/// provenance. The registry freezes both — the stored row's prompt is
/// the exact bytes the transcript froze, and `bot_id` is display-only.
pub fn create_from_bot_freezes_columns_and_provenance_test() {
  let #(registry, seam) = start_registry_keeping_seam()
  let assert Ok(Nil) = seed_bot(seam, "b1", Some("be terse"))

  let assert Ok(summary) =
    thread_registry.create_with_toolset(
      registry,
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: Some("be terse"),
        toolset: None,
        mcp_servers: [],
        bot_id: "b1",
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
      toolset(happy_runner),
    )
  should.equal(summary.bot_id, Some("b1"))

  let assert Ok(stored) = seam.get_thread(summary.id)
  should.equal(stored.system_prompt, "be terse")
  should.equal(stored.summary.model, "alpha")
  should.equal(stored.summary.meta.bot_id, Some("b1"))

  // EVERY create is bot-sourced now: the fixture-helper request (a
  // blank bot id refuses — see the snapshot test's tail) carries the
  // seeded fixture bot as its required provenance.
  let assert Ok(plain) =
    thread_registry.create_with_toolset(
      registry,
      new_thread(store_mock.fixture_provider_id, "alpha"),
      toolset(happy_runner),
    )
  should.equal(plain.bot_id, Some("b-fixture"))
  let assert Ok(plain_stored) = seam.get_thread(plain.id)
  should.equal(plain_stored.summary.meta.bot_id, Some("b-fixture"))
}

/// The bot's NULL prompt is the config default resolved AT CREATION
/// (#72's one resolution point): a bot without an explicit prompt
/// creates threads with `cfg.system_prompt` frozen — never a NULL that
/// hydration would later re-resolve against changed config.
pub fn create_from_null_prompt_bot_freezes_config_default_test() {
  let #(registry, seam) = start_registry_keeping_seam()
  let assert Ok(Nil) = seed_bot(seam, "b2", None)

  let assert Ok(summary) =
    thread_registry.create_with_toolset(
      registry,
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        toolset: None,
        mcp_servers: [],
        bot_id: "b2",
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
      toolset(happy_runner),
    )
  should.equal(summary.bot_id, Some("b2"))
  let assert Ok(stored) = seam.get_thread(summary.id)
  should.equal(stored.system_prompt, "test system prompt")
}

// ---------------------------------------------------------------------------
// Per-bot toolsets (bots plan P2): every thread snapshots RESOLVED names
// at creation; unknown names refuse loudly.
// ---------------------------------------------------------------------------

/// A `'{}'` (chat-only) toolset builds its own bundle (cache miss on the
/// boot tuple) and persists the empty snapshot.
pub fn chat_only_toolset_create_test() {
  let #(registry, seam) = start_registry_keeping_seam()

  let assert Ok(summary) =
    thread_registry.create(
      registry,
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        toolset: Some([]),
        mcp_servers: [],
        bot_id: "b-fixture",
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )
  let assert Ok(stored) = seam.get_thread(summary.id)
  should.equal(entry_names(stored.summary.toolset), [])

  // The chat-only bundle is cached by its own tuple: a second thread of
  // the same toolset resolves through the shared bundle and starts fine.
  let assert Ok(second) =
    thread_registry.create(
      registry,
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        toolset: Some([]),
        mcp_servers: [],
        bot_id: "b-fixture",
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )
  let assert Ok(second_stored) = seam.get_thread(second.id)
  should.equal(entry_names(second_stored.summary.toolset), [])
}

/// A toolset naming a tool outside the compiled catalog refuses the
/// create with `UnknownToolset` (a 400-class client error) and inserts
/// nothing.
pub fn unknown_toolset_create_refused_test() {
  let #(registry, _seam) = start_registry_keeping_seam()

  thread_registry.create(
    registry,
    thread_registry.NewThread(
      provider_id: store_mock.fixture_provider_id,
      model: "alpha",
      system_prompt: None,
      toolset: Some(["nope"]),
      mcp_servers: [],
      bot_id: "b-fixture",
      parent_thread_id: None,
      project_slug: None,
      project_brief: None,
      schedule_id: None,
      title: "",
      context_window: None,
      workspace_mode: bot.WorkspaceThread,
      workspace_net: bot.NetNone,
      workspace_domains: [],
      skill_mode: bot.SkillsSelected,
      skill_ids: [],
    ),
  )
  |> should.equal(
    Error(thread_registry.UnknownToolset("unknown tool name: nope")),
  )

  // Nothing was created.
  thread_registry.list_threads(registry) |> should.equal([])
}

/// Plugin-api Phase 1, at the registry seam: an explicit create naming
/// a plugin's qualified tool resolves through the `plugin_registry` provider
/// table (real supervised actor — the full stack), persists the
/// resolved names like any toolset, and a plugin-shaped name the table
/// does not know refuses with the SAME `UnknownToolset` error as any
/// other unknown name — one refusal vocabulary, no new semantics.
pub fn plugin_toolset_create_resolves_through_provider_table_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  // The production path: plugin_registry enables example → supervised actor →
  // bounded ListTools → validated ProviderTable.
  let plugin_factory = process.new_name("nexus_plugin_sup_factory")
  let assert Ok(_) =
    factory_supervisor.start(plugin_registry.factory_builder(plugin_factory))
  let assert Ok(plug_reg_started) =
    plugin_registry.start(
      test_config(),
      factory_supervisor.get_by_name(plugin_factory),
      seam,
      process.new_name("nexus_plugin_reg_test"),
      fn(_) { Nil },
    )
  let assert Ok(_) =
    plugin_registry.set_enabled(plug_reg_started.data, "example", True)
  let providers = plugin_registry.provider_table(plug_reg_started.data)

  let factory_name = process.new_name("nexus_plugin_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder_with_child(
      factory_name,
      thread_registry.thread_child,
    ))
  let assert Ok(started) =
    thread_registry.start(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_plugin_registry"),
      seam,
      fixture_resolver(),
      process.new_name("nexus_bot_registry"),
      None,
      providers,
      dict.new(),
      None,
    )
  let registry = started.data

  let assert Ok(summary) =
    thread_registry.create(
      registry,
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        toolset: Some(["http_fetch", "example__echo"]),
        mcp_servers: [],
        bot_id: "b-fixture",
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )
  let assert Ok(stored) = seam.get_thread(summary.id)
  should.equal(entry_names(stored.summary.toolset), [
    "http_fetch",
    "example__echo",
  ])

  // A plugin-shaped name outside the table: same loud refusal.
  thread_registry.create(
    registry,
    thread_registry.NewThread(
      provider_id: store_mock.fixture_provider_id,
      model: "alpha",
      system_prompt: None,
      toolset: Some(["nosuch__thing"]),
      mcp_servers: [],
      bot_id: "b-fixture",
      parent_thread_id: None,
      project_slug: None,
      project_brief: None,
      schedule_id: None,
      title: "",
      context_window: None,
      workspace_mode: bot.WorkspaceThread,
      workspace_net: bot.NetNone,
      workspace_domains: [],
      skill_mode: bot.SkillsSelected,
      skill_ids: [],
    ),
  )
  // Per-bot MCP server toggles: a QUALIFIED name is no longer live-resolved
  // against its server half — if it is not in the provider table it is
  // refused as an unknown plain name, regardless of the server's mount
  // state. Per-server refusals now come only through `mcp_servers`.
  |> should.equal(
    Error(thread_registry.UnknownToolset("unknown tool name: nosuch__thing")),
  )
}

/// A bot's toolset snapshots into the threads created from it: the
/// orchestration passes `bot.tools` as the request's toolset (the same
/// shape `create_thread_from_bot` builds), and the registry persists the
/// resolved names.
pub fn create_from_bot_toolset_snapshot_test() {
  let #(registry, seam) = start_registry_keeping_seam()
  let assert Ok(Nil) =
    seed_bot_with_tools(seam, "b-tools", None, Some(["http_fetch"]))

  let assert Ok(summary) =
    thread_registry.create(
      registry,
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        toolset: Some(["http_fetch"]),
        mcp_servers: [],
        bot_id: "b-tools",
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )
  let assert Ok(stored) = seam.get_thread(summary.id)
  should.equal(entry_names(stored.summary.toolset), ["http_fetch"])
  should.equal(stored.summary.meta.bot_id, Some("b-tools"))

  // The NULL-tools bot is the LIVE template half: `None` resolves to
  // the current default at each create — and, since bots P3c (#97), the
  // bot-default form carries `bot_message` on top: bots are the only
  // senders, so an ordinary bot gets the delivery tool without listing
  // it — plus its discovery half `list_bots` (#127). A PLAIN thread (no
  // bot) still snapshots the bare default set.
  let assert Ok(Nil) = seed_bot_with_tools(seam, "b-default", None, None)
  let assert Ok(from_default_bot) =
    thread_registry.create(
      registry,
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        toolset: None,
        mcp_servers: [],
        bot_id: "b-default",
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )
  let assert Ok(stored) = seam.get_thread(from_default_bot.id)
  should.equal(
    entry_names(stored.summary.toolset),
    list.append(tools.default_names(test_config()), [
      "bot_message",
      "list_bots",
    ]),
  )

  // Botless threads are GONE: a blank bot id refuses the create
  // (`BotRequired`) before anything freezes or persists — the surfaces
  // refuse earlier; this is the registry's backstop. The threads the
  // test created above stay; the refusal adds nothing.
  let before = thread_registry.list_threads(registry) |> list.length
  thread_registry.create(
    registry,
    thread_registry.NewThread(
      provider_id: store_mock.fixture_provider_id,
      model: "alpha",
      system_prompt: None,
      toolset: None,
      mcp_servers: [],
      bot_id: "  ",
      parent_thread_id: None,
      project_slug: None,
      project_brief: None,
      schedule_id: None,
      title: "",
      context_window: None,
      workspace_mode: bot.WorkspaceThread,
      workspace_net: bot.NetNone,
      workspace_domains: [],
      skill_mode: bot.SkillsSelected,
      skill_ids: [],
    ),
  )
  |> should.equal(Error(thread_registry.BotRequired))
  should.equal(list.length(thread_registry.list_threads(registry)), before)
}

/// THE shared orchestration (the gap the registry-level snapshot tests
/// leave): `thread_create.create_thread_from_bot` must carry `bot.tools`
/// into the creation request — a regression that drops or mis-resolves
/// the field would otherwise still pass. Real registries over the mock
/// store, the bot created THROUGH the bot registry (catalog-checked).
pub fn create_from_bot_orchestration_carries_bot_toolset_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let cfg = test_config()
  let assert Ok(started_bots) =
    bot_registry.start(
      seam,
      process.new_name("nexus_orch_bots"),
      fn(names) { tools.by_names(cfg, names) |> result.replace(names) },
      fn(servers) { Ok(servers) },
      fn() { bot_registry.ToolCatalog([]) },
    )
  let bots = started_bots.data
  // The provider registry's live model list, fixed — inert now (creates
  // fetch nothing) but it keeps the rig strictly offline.
  let assert Ok(started_providers) =
    provider_registry.start_with_model_fetcher(
      cfg,
      seam,
      process.new_name("nexus_orch_providers"),
      fn(_endpoint) { Ok(["alpha"]) },
    )
  let providers = started_providers.data
  let factory_name = process.new_name("nexus_orch_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(started_registry) =
    thread_registry.start(
      cfg,
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_orch_registry"),
      seam,
      fixture_resolver(),
      // Bots P3c: the delivery wrapper's sender-name ask resolves this
      // name at ask time; no bot registry actor needs to exist for tests
      // that never deliver.
      process.new_name("nexus_bot_registry"),
      None,
      dict.new(),
      dict.new(),
      None,
    )
  let registry = started_registry.data

  // A toolset-carrying bot, created through the bot registry.
  let assert Ok(bot_row) =
    bot_registry.create_bot(
      bots,
      bot.BotParams(
        name: "researcher",
        description: "",
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        tools: Some(["http_fetch"]),
        mcp_servers: [],
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )
  let assert Ok(summary) =
    thread_create.create_thread_from_bot(bots, providers, registry, bot_row.id)
  let assert Ok(stored) = seam.get_thread(summary.id)
  should.equal(entry_names(stored.summary.toolset), ["http_fetch"])
  should.equal(stored.summary.meta.bot_id, Some(bot_row.id))

  // The chat-only bot's empty set survives the same path.
  let assert Ok(chat_bot) =
    bot_registry.create_bot(
      bots,
      bot.BotParams(
        name: "quiet",
        description: "",
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        tools: Some([]),
        mcp_servers: [],
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )
  let assert Ok(chat_summary) =
    thread_create.create_thread_from_bot(bots, providers, registry, chat_bot.id)
  let assert Ok(chat_stored) = seam.get_thread(chat_summary.id)
  should.equal(entry_names(chat_stored.summary.toolset), [])
}

/// A dormant thread's PERSISTED toolset rehydrates through the same
/// cache a create uses — the snapshot wins over today's boot default.
/// The captured child spec is the observable: the hydrated actor must
/// carry the CHAT-ONLY bundle ([]), not the boot default's.
pub fn dormant_toolset_rehydrates_through_snapshot_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  // A row whose snapshot is a NON-default toolset (the test config's
  // default is ["http_fetch"]; this thread pinned chat-only).
  let assert Ok(Nil) =
    seam.insert_thread(stored_with_toolset("s-chat", []), "sys")

  let spec_captor = process.new_subject()
  let booted = boot(seam, spec_captor)
  // Lazy start resolves [] through by_names (an empty bundle — valid:
  // a chat-only thread) instead of falling back to the default bundle.
  thread_registry.get(booted.registry, "s-chat")
  |> should.be_ok
  let assert Ok(spec) = process.receive(spec_captor, 5000)
  should.equal(spec.toolset.names, [])
}

/// A snapshot naming a tool absent from the compiled code fails
/// hydration LOUDLY — no silent skip, no envelope change. The thread
/// stays dormant (a later Get retries, like the provider-failure path);
/// the remedy is recreating the thread or hand-editing its row.
pub fn absent_tool_name_hydration_fails_loud_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(Nil) =
    seam.insert_thread(stored_with_toolset("s-gone", ["vanished"]), "sys")

  let spec_captor = process.new_subject()
  let booted = boot(seam, spec_captor)
  thread_registry.get(booted.registry, "s-gone")
  |> should.equal(Error(Nil))
  // Still listed (dormant), still refusing.
  should.be_true(
    thread_registry.list_threads(booted.registry)
    |> list.any(fn(summary) { summary.id == "s-gone" }),
  )
  thread_registry.get(booted.registry, "s-gone")
  |> should.equal(Error(Nil))
  // No child was ever started — the loud refusal never silently falls
  // back to any bundle.
  let assert Error(Nil) = process.receive(spec_captor, 300)
}

/// The snapshot keeps its envelope across a restart under a registry
/// whose DEFAULT config differs: the dormant thread's names resolve
/// against the config-independent catalog, never against the new boot
/// default (the rejected NULL-for-default design would re-aim it here).
pub fn toolset_snapshot_survives_changed_default_config_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  // Created under a default of ["web_fetch"], the thread pinned a
  // DIFFERENT explicit toolset.
  let assert Ok(Nil) =
    seam.insert_thread(stored_with_toolset("s-pin", ["http_fetch"]), "sys")

  // The next boot runs with codemode ON — its default tuple is now
  // ["codemode", "web_fetch"] (the sorted catalog order; codemode's
  // schema still registers last wherever the name sits).
  let codemode_on = config.Config(..test_config(), codemode: True)
  should.equal(tools.default_names(codemode_on), [
    "codemode",
    "web_fetch",
  ])
  let spec_captor = process.new_subject()
  let booted = boot_with_config(seam, codemode_on, spec_captor)

  // The thread starts — with ITS snapshot ("http_fetch" resolves
  // config-independently), not the new default. The captured child spec
  // is the observable that the persisted tuple SELECTED the bundle: a
  // fallback-to-default design would hand the actor
  // ["web_fetch", "codemode"] here. The config-independent schemas are
  // pinned by tools_test, the wire bytes by loop_test.
  thread_registry.get(booted.registry, "s-pin") |> should.be_ok
  let assert Ok(spec) = process.receive(spec_captor, 5000)
  should.equal(spec.toolset.names, ["http_fetch"])
  let assert Ok(stored) = seam.get_thread("s-pin")
  should.equal(entry_names(stored.summary.toolset), ["http_fetch"])
}

/// The create seam carries the WHOLE toolset bundle (#76): the created
/// thread turns through the bundle's turn runner and its utility branch
/// calls the bundle's utility runner — not the registry default's. Before
/// the bundling, the utility side always came from the registry state, so
/// the bundle's own pinging fake is the observable that per-toolset
/// carriage is real (the default's fake refuses silently, which would be
/// indistinguishable from a lost call).
pub fn create_with_toolset_carries_the_whole_bundle_test() {
  // The utility branch is config-gated OFF in this suite's test_config
  // (keeps `gleam test` offline); this pin asserts the side call itself,
  // so this one registry boots with it on — the bundle's fake keeps it
  // offline regardless.
  let factory_name = process.new_name("nexus_bundle_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let persistence = store_mock.seam(store_mock.start())
  store_mock.ensure_fixture_provider(persistence)
  store_mock.ensure_fixture_bot(persistence)
  let assert Ok(started) =
    thread_registry.start(
      config.Config(..test_config(), utility_enabled: True),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_bundle_registry"),
      persistence,
      fixture_resolver(),
      // Bots P3c: the delivery wrapper's sender-name ask resolves this
      // name at ask time; no bot registry actor needs to exist for tests
      // that never deliver.
      process.new_name("nexus_bot_registry"),
      None,
      dict.new(),
      dict.new(),
      None,
    )
  let registry = started.data
  let ping = process.new_subject()
  let specs = tools.default(test_config())
  let bundle =
    thread.Toolset(
      names: list.map(specs, tools.tool_name),
      specs: specs,
      runner: happy_runner,
      utility_runner: fn(_endpoint, _tr, _cancel, _allow_pass) {
        process.send(ping, Nil)
        Error("asserted by the ping, not the verdict")
      },
      compaction_runner: fn(
        _endpoint,
        _tr,
        _cutoff,
        _focus,
        _ctx,
        _bpt,
        _cancel,
      ) {
        Error("no compaction in this test")
      },
    )
  let assert Ok(summary) =
    thread_registry.create_with_toolset(
      registry,
      new_thread(store_mock.fixture_provider_id, "alpha"),
      bundle,
    )
  let assert Ok(subject) = thread_registry.get(registry, summary.id)

  // The first committed exchange arms the utility branch (utility-titles
  // plan §8): the call must land on the bundle's utility runner.
  should.equal(thread.send_message(subject, "hello"), thread.Sent)
  let assert Ok(Nil) = process.receive(ping, 5000)
}

/// Provenance survives the boot round trip: a dormant stored thread
/// with a bot_id lists with it (the sidebar's subtitle source), and a
/// deleted bot leaves the stored row NULLed (SET NULL) — so the boot
/// load can never resurrect a dead pointer.
pub fn dormant_summary_carries_bot_provenance_test() {
  let #(registry, seam) = start_registry_keeping_seam()
  let assert Ok(Nil) = seed_bot(seam, "b1", Some("p"))

  let assert Ok(Nil) =
    seam.insert_thread(
      store.StoredSummary(
        id: "s9",
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        meta: thread.ThreadMeta(
          title: "from bot",
          title_source: thread.AutoTitle,
          pinned: False,
          archived: False,
          tags: [],
          tags_manual: [],
          tags_source: thread.AutoTags,
          bot_id: Some("b1"),
          parent_thread_id: None,
          project_slug: None,
          schedule_id: None,
          read_only: False,
          created_at: 1_700_000_000,
        ),
        last_active_at: 1_700_000_000,
        toolset: thread_registry.plain_entries(
          tools.default_names(test_config()),
        ),
        skills: [],
        workspace_root: None,
        workspaces: None,
        roster: None,
        message_count: 3,
        context_window: None,
        last_context_tokens: None,
        workspace_net: bot.NetNone,
        workspace_domains: [],
      ),
      "frozen",
    )

  // Boot a SECOND registry over the same seam (the first is discardable
  // scaffolding; the mock store is the survivor).
  let factory_name = process.new_name("nexus_test_factory_boot")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder_with_child(
      factory_name,
      thread_registry.thread_child,
    ))
  let assert Ok(booted) =
    thread_registry.start(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_test_registry_boot"),
      seam,
      fixture_resolver(),
      // Bots P3c: the delivery wrapper's sender-name ask resolves this
      // name at ask time; no bot registry actor needs to exist for tests
      // that never deliver.
      process.new_name("nexus_bot_registry"),
      None,
      dict.new(),
      dict.new(),
      None,
    )

  let summaries = thread_registry.list_threads(booted.data)
  let assert Ok(found) = list.find(summaries, fn(s) { s.id == "s9" })
  should.equal(found.bot_id, Some("b1"))

  // Deleting the bot NULLs the stored provenance (the mock mirrors SET
  // NULL): a later boot lists the thread unprovenanced.
  let assert Ok(_) = seam.delete_bot("b1")
  let factory2 = process.new_name("nexus_test_factory_boot2")
  let assert Ok(_factory2) =
    factory_supervisor.start(thread_registry.factory_builder_with_child(
      factory2,
      thread_registry.thread_child,
    ))
  let assert Ok(rebooted) =
    thread_registry.start(
      test_config(),
      factory_supervisor.get_by_name(factory2),
      process.new_name("nexus_test_registry_boot2"),
      seam,
      fixture_resolver(),
      // Bots P3c: the delivery wrapper's sender-name ask resolves this
      // name at ask time; no bot registry actor needs to exist for tests
      // that never deliver.
      process.new_name("nexus_bot_registry"),
      None,
      dict.new(),
      dict.new(),
      None,
    )
  let after = thread_registry.list_threads(rebooted.data)
  let assert Ok(after_found) = list.find(after, fn(s) { s.id == "s9" })
  should.equal(after_found.bot_id, None)

  let _ = registry
  Nil
}

/// A bot delete must also reach the registry's IN-MEMORY mirror: the FK
/// fixes the stored rows inside the delete itself, but the live records
/// and the boot-hydrated dormant dict would keep reporting the dead id
/// until the next rehydration. The scrub (bot_deleted, the delete
/// caller's orchestration step) clears exactly that bot's pointer from
/// both summary halves and preserves every other bot's.
pub fn bot_delete_scrubs_cached_provenance_test() {
  // Seed BEFORE the boot: the registry hydrates its dormant dict from
  // `list_summaries` at start, so rows inserted after boot are invisible
  // to it. Ids stay clear of the live "s<n>" counter range (the boot
  // counter only scans ids present at start, so later live creates
  // would otherwise mint colliding ids).
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(Nil) = seed_bot(seam, "b1", Some("p"))
  // The unrelated bot exists too — the mock enforces the insert-time FK.
  let assert Ok(Nil) = seed_bot(seam, "b9", Some("p"))

  // Dormant threads: one provenanced by the bot-to-be-deleted, one by
  // an unrelated bot that must survive the scrub untouched.
  let dormant = fn(id: String, bot: String) {
    let assert Ok(Nil) =
      seam.insert_thread(
        store.StoredSummary(
          id: id,
          provider_id: store_mock.fixture_provider_id,
          model: "alpha",
          meta: thread.ThreadMeta(
            title: "from " <> bot,
            title_source: thread.AutoTitle,
            pinned: False,
            archived: False,
            tags: [],
            tags_manual: [],
            tags_source: thread.AutoTags,
            bot_id: Some(bot),
            parent_thread_id: None,
            project_slug: None,
            schedule_id: None,
            read_only: False,
            created_at: 1_700_000_000,
          ),
          last_active_at: 1_700_000_000,
          toolset: thread_registry.plain_entries(
            tools.default_names(test_config()),
          ),
          skills: [],
          workspace_root: None,
          workspaces: None,
          roster: None,
          message_count: 3,
          context_window: None,
          last_context_tokens: None,
          workspace_net: bot.NetNone,
          workspace_domains: [],
        ),
        "frozen",
      )
    Nil
  }
  dormant("s9", "b1")
  dormant("s8", "b9")

  // Boot the registry over the prepared seam (keeps it for the
  // orchestration's store half below).
  let #(registry, seam) =
    start_registry_keeping_seam_with(thread_registry.thread_child, seam)

  // And a LIVE thread sourced from b1.
  let assert Ok(live) =
    thread_registry.create_with_toolset(
      registry,
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: Some("p"),
        toolset: None,
        mcp_servers: [],
        bot_id: "b1",
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
      toolset(happy_runner),
    )

  let bot_of = fn(id: String) {
    let assert Ok(found) =
      list.find(thread_registry.list_threads(registry), fn(s) { s.id == id })
    found.bot_id
  }
  should.equal(bot_of(live.id), Some("b1"))
  should.equal(bot_of("s9"), Some("b1"))
  should.equal(bot_of("s8"), Some("b9"))

  // The delete orchestration's order: the store NULLs the rows (SET
  // NULL) inside the bot delete, then the registry mirror is scrubbed.
  let assert Ok(_) = seam.delete_bot("b1")
  thread_registry.bot_deleted(registry, "b1")

  // Both halves scrubbed; the unrelated pointer preserved.
  should.equal(bot_of(live.id), None)
  should.equal(bot_of("s9"), None)
  should.equal(bot_of("s8"), Some("b9"))

  // The scrub writes nothing: bot_id rides no query but insert_thread,
  // so the stored rows keep whatever the FK last set (None here — the
  // delete's SET NULL; scrubbing must not resurrect).
  let assert Ok(stored) = seam.get_thread(live.id)
  should.equal(stored.summary.meta.bot_id, None)
  Nil
}

/// The residual of the bot-delete race (coderabbit re-review, PR #87):
/// a create-from-bot that reads the bot BEFORE deletion but reaches the
/// registry AFTER the scrub fails its insert (the FK rejects the dead
/// pointer) and lands in the unpersisted lane — the one record the
/// delete-time scrub could not reach. Provenance mirrors a stored row's
/// FK-maintained column, so an unpersisted create carries NO pointer:
/// neither the create reply nor a following List may report one.
pub fn unpersisted_create_carries_no_provenance_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(Nil) = seed_bot(seam, "b1", Some("p"))

  // A store whose thread inserts always fail (the store-down half of
  // the lane; the FK half fails the same insert with the same shape).
  let failing =
    store.Store(..seam, insert_thread: fn(_summary, _prompt) {
      Error("disk full")
    })
  let #(registry, _seam) =
    start_registry_keeping_seam_with(thread_registry.thread_child, failing)

  let assert Ok(summary) =
    thread_registry.create_with_toolset(
      registry,
      thread_registry.NewThread(
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: Some("p"),
        toolset: None,
        mcp_servers: [],
        bot_id: "b1",
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
      toolset(happy_runner),
    )
  // The create reply strips the pointer (the request asked for Some).
  should.equal(summary.bot_id, None)
  // And the registry's own summary path agrees.
  let assert Ok(listed) =
    list.find(thread_registry.list_threads(registry), fn(s) {
      s.id == summary.id
    })
  should.equal(listed.bot_id, None)
  // Nothing was stored, so nothing could resurrect the pointer later.
  let assert Error(_) = seam.get_thread(summary.id)
  Nil
}

fn entry_names(entries: List(tools.ToolsetEntry)) -> List(String) {
  list.map(entries, fn(entry) { entry.name })
}

// ---------------------------------------------------------------------------
// Environments plan Phase 1
// ---------------------------------------------------------------------------

/// A create naming env tools without NEXUS_WORKSPACE_ROOT refuses with
/// The `/node/ws` join-authorization ask (Phase 2b-3): env capability
/// reads from the FROZEN toolset the registry carries — an env-toolset
/// thread answers True (workspace root frozen at create), a plain
/// thread False, an unknown id False. A dormant env thread answers
/// without waking (the record's spec predates the actor).
pub fn env_capable_ask_test() {
  let root = "/tmp/nexus-env-capable-" <> int.to_string(timing.now_us())
  let #(registry, _seam) =
    start_registry_with_workspace(root, store_mock.seam(store_mock.start()))
  let assert Ok(env_thread) =
    thread_registry.create(
      registry,
      thread_registry.NewThread(
        ..new_thread(store_mock.fixture_provider_id, "env-thread"),
        toolset: Some(["bash"]),
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "",
      ),
    )
  // The non-env counterpart is an EXPLICIT chat-only toolset (there is
  // no plain default anymore: a default-toolset thread under a
  // workspace root carries the env four — `default_names` includes them
  // exactly when the config has a root — so it would BE env-capable).
  let assert Ok(plain_thread) =
    thread_registry.create(
      registry,
      thread_registry.NewThread(
        ..new_thread(store_mock.fixture_provider_id, "plain-thread"),
        toolset: Some([]),
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "",
      ),
    )
  should.be_true(thread_registry.env_capable(registry, env_thread.id))
  should.be_false(thread_registry.env_capable(registry, plain_thread.id))
  should.be_false(thread_registry.env_capable(registry, "t-ghost"))
}

/// the honest reason (UnknownToolset, a 400-class client error) — there
/// is no root to freeze.
/// The dormant half of the ask (cubic review): rows hydrated at boot
/// answer from the STORED manifest without waking — reachable only by
/// a direct ask on the /node/ws path (the route's `get` wakes first),
/// so it is pinned here at the seam it lives on.
pub fn env_capable_dormant_thread_test() {
  let seam = store_mock.seam(store_mock.start())
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(Nil) =
    seam.insert_thread(
      store.StoredSummary(
        id: "s-env-dormant",
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        meta: fresh_meta(),
        toolset: thread_registry.plain_entries(["bash"]),
        skills: [],
        workspace_root: Some("/srv/dormant"),
        workspaces: None,
        roster: Some(#(
          workspace.roster_attach_text(
            "workspace",
            workspace.attached_targets(),
          ),
          1_700_000_000,
        )),
        last_active_at: timing.wall_now_s(),
        message_count: 1,
        context_window: None,
        last_context_tokens: None,
        workspace_net: bot.NetNone,
        workspace_domains: [],
      ),
      "prompt",
    )
  let assert Ok(Nil) =
    seam.insert_thread(
      store.StoredSummary(
        id: "s-plain-dormant",
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        meta: fresh_meta(),
        toolset: thread_registry.plain_entries(["http_fetch"]),
        skills: [],
        workspace_root: None,
        workspaces: None,
        roster: None,
        last_active_at: timing.wall_now_s(),
        message_count: 1,
        context_window: None,
        last_context_tokens: None,
        workspace_net: bot.NetNone,
        workspace_domains: [],
      ),
      "prompt",
    )
  let #(registry, _seam2) = start_registry_with_workspace("/srv/root", seam)
  should.be_true(thread_registry.env_capable(registry, "s-env-dormant"))
  should.be_false(thread_registry.env_capable(registry, "s-plain-dormant"))
}

pub fn env_toolset_refused_without_workspace_root_test() {
  let registry = start_registry()
  thread_registry.create(
    registry,
    thread_registry.NewThread(
      ..new_thread(store_mock.fixture_provider_id, "alpha"),
      toolset: Some(["bash", "read_file"]),
      parent_thread_id: None,
      project_slug: None,
      project_brief: None,
      schedule_id: None,
      title: "",
    ),
  )
  |> should.equal(
    Error(thread_registry.UnknownToolset(
      "bash: workspace tools require NEXUS_WORKSPACE_ROOT to be set",
    )),
  )
}

/// With a root resolved, the create freezes it onto the thread (the
/// store row carries it) and appends the roster message to the starting
/// transcript — a user-role row with the `system` author sidecar, never
/// a turn trigger, replayed like any other row.
pub fn env_toolset_create_freezes_root_and_appends_roster_test() {
  let root = "/tmp/nexus-env-registry-" <> int.to_string(timing.now_us())
  let #(registry, seam) =
    start_registry_with_workspace(root, store_mock.seam(store_mock.start()))
  let assert Ok(summary) =
    thread_registry.create(
      registry,
      thread_registry.NewThread(
        ..new_thread(store_mock.fixture_provider_id, "alpha"),
        toolset: Some(["bash"]),
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "",
      ),
    )
  // The persisted row carries the frozen root.
  let assert Ok(stored) = seam.get_thread(summary.id)
  should.equal(stored.summary.workspace_root, Some(root))
  // The roster message rides the starting transcript as a system-
  // authored user row.
  let assert Ok(sess) = thread_registry.get(registry, summary.id)
  let snapshot = actor.call(sess, 5000, thread.Snapshot)
  let messages = transcript.messages(snapshot)
  should.equal(list.length(messages), 2)
  // The newest message is the roster row (the oldest is the system
  // prompt): a user-role row whose author sidecar is `system`.
  let assert [
    glopenai_chat.UserMessage(content: glopenai_chat.UserTextContent(text), ..),
    _,
  ] = list.reverse(messages)
  should.equal(text, "attached targets: workspace.")
  let assert Some(transcript.Origin("system", 0)) =
    transcript.origin_at(snapshot, 1)
}

/// The environment wrapper (the registry's per-thread injection, the
/// bots-P3c delivery pattern): an env-carrying thread's runner receives
/// Some(Environment) built from the FROZEN root + thread id — observed
/// through the injected-bundle seam, whose names drive the manifest
/// exactly like a freeze-path create.
pub fn env_toolset_runner_receives_environment_handle_test() {
  let root = "/tmp/nexus-env-handle-" <> int.to_string(timing.now_us())
  let #(registry, _seam) =
    start_registry_with_workspace(root, store_mock.seam(store_mock.start()))
  let seen = process.new_subject()
  let env_toolset =
    thread.Toolset(
      // NAMES drive the registry's env derivation; the runner is a fake
      // observing the wrapper's injection (specs are unused by it).
      names: ["bash"],
      specs: tools.default(test_config()),
      runner: fn(
        _endpoint,
        tr,
        _cancel,
        _delivery,
        environment,
        _call_context,
        _skills,
        _on_event,
      ) {
        process.send(seen, environment)
        thread.StreamDone(stats(), transcript.append_assistant(tr, "ok"))
      },
      utility_runner: fn(_endpoint, _tr, _cancel, _allow_pass) {
        Error("no utility call in this test")
      },
      compaction_runner: fn(
        _endpoint,
        _tr,
        _cutoff,
        _focus,
        _ctx,
        _bpt,
        _cancel,
      ) {
        Error("no compaction in this test")
      },
    )
  let assert Ok(summary) =
    thread_registry.create_with_toolset(
      registry,
      new_thread(store_mock.fixture_provider_id, "alpha"),
      env_toolset,
    )
  let assert Ok(sess) = thread_registry.get(registry, summary.id)
  let assert thread.Sent = thread.send_message(sess, "run something")
  let assert Ok(Some(workspace.Environment(
    got_root,
    id,
    rel_path,
    tmp_rel_path,
    _workspace_net,
    _workspace_domains,
    roster,
    _remote,
    _stage_skills,
  ))) = process.receive(seen, 5000)
  should.equal(got_root, root)
  should.equal(id, summary.id)
  should.equal(rel_path, Some("threads/" <> summary.id))
  should.equal(tmp_rel_path, Some("tmp/" <> summary.id))
  should.equal(roster, ["workspace"])
}

/// The roster row persists ATOMICALLY with the thread row: without
/// it, the insert's watermark (message_count = 2) would make the first
/// commit start PAST the roster and it would never persist (CodeRabbit
/// review). After one send, the stored rows must lead with the
/// system-authored roster row.
pub fn env_roster_row_persists_with_first_commit_test() {
  let root = "/tmp/nexus-env-roster-" <> int.to_string(timing.now_us())
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let #(registry, _seam) = start_registry_with_workspace(root, seam)
  let env_toolset =
    thread.Toolset(
      names: ["bash"],
      specs: tools.default(test_config()),
      runner: fn(
        _endpoint,
        tr,
        _cancel,
        _delivery,
        _environment,
        _call_context,
        _skills,
        _on_event,
      ) {
        thread.StreamDone(stats(), transcript.append_assistant(tr, "ok"))
      },
      utility_runner: fn(_endpoint, _tr, _cancel, _allow_pass) {
        Error("no utility call in this test")
      },
      compaction_runner: fn(
        _endpoint,
        _tr,
        _cutoff,
        _focus,
        _ctx,
        _bpt,
        _cancel,
      ) {
        Error("no compaction in this test")
      },
    )
  let assert Ok(summary) =
    thread_registry.create_with_toolset(
      registry,
      new_thread(store_mock.fixture_provider_id, "alpha"),
      env_toolset,
    )
  let assert Ok(sess) = thread_registry.get(registry, summary.id)
  let assert thread.Sent = thread.send_message(sess, "do something")
  // Synchronize with the write-behind lane instead of sleeping (cubic
  // PR review): the mock exposes its commit counter. TWO commits —
  // the user append at Send, then the worker's turn completion —
  // land the assistant row the third pattern asserts on.
  store_mock.await_commits(mock, 2)
  let assert Ok(rows) = seam.load_messages(summary.id)
  let assert [
    store.UserRow(
      content: "attached targets: workspace.",
      author: Some("system"),
      hop_depth: 0,
      ..,
    ),
    store.UserRow(content: "do something", ..),
    _,
  ] = rows
}

/// Hydration replays the frozen root from the ROW, not the config: a
/// dormant env thread rehydrates and runs even after the config root
/// changed (the frozen-endpoint property, applied to a directory).
pub fn env_toolset_hydrates_from_persisted_root_test() {
  let old_root = "/srv/old-root"
  let seam = store_mock.seam(store_mock.start())
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  // Seed BEFORE the boot: dormant rows hydrate at registry start (and
  // recent timestamps keep the row past the boot sweep's grace window).
  let assert Ok(Nil) =
    seam.insert_thread(
      store.StoredSummary(
        id: "s77",
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        meta: fresh_meta(),
        toolset: thread_registry.plain_entries(["bash"]),
        skills: [],
        workspace_root: Some(old_root),
        workspaces: None,
        // The creation-time roster row, as insert_thread persists it.
        roster: Some(#(
          workspace.roster_attach_text(
            "workspace",
            workspace.attached_targets(),
          ),
          1_700_000_000,
        )),
        last_active_at: timing.wall_now_s(),
        message_count: 1,
        context_window: None,
        last_context_tokens: None,
        workspace_net: bot.NetNone,
        workspace_domains: [],
      ),
      "prompt",
    )
  let #(registry, _seam2) = start_registry_with_workspace("/srv/new-root", seam)
  // The lazy start resolves the env names through the catalog (config-
  // independent) and wraps with the ROW's root (the handle-value
  // injection is the same `env_toolset` wrapper the create-path test
  // observes end to end). Strengthened per cubic review: the hydrated
  // actor must also carry the roster row — the env path hydrated, not
  // just any start.
  let assert Ok(sess) = thread_registry.get(registry, "s77")
  let snapshot = actor.call(sess, 5000, thread.Snapshot)
  let messages = transcript.messages(snapshot)
  // The roster row replays FROM THE STORED ROWS (the insert persisted
  // it; no in-memory repair).
  let assert [
    glopenai_chat.UserMessage(
      content: glopenai_chat.UserTextContent("attached targets: workspace."),
      ..,
    ),
    _,
  ] = list.reverse(messages)
}

/// Hydration (`lazy_start`) threads BOTH `rel_path` and `tmp_rel_path` from
/// `summary.workspaces` into the injected `env.Environment` handle — pinning
/// the dormant-thread twin of `env_toolset_runner_receives_environment_handle_test`.
pub fn env_toolset_hydrate_injects_workspace_and_tmp_rel_paths_test() {
  let old_root = "/srv/old-root"
  let seam = store_mock.seam(store_mock.start())
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(Nil) =
    seam.insert_thread(
      store.StoredSummary(
        id: "s78",
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        meta: fresh_meta(),
        toolset: thread_registry.plain_entries(["bash"]),
        skills: [],
        workspace_root: Some(old_root),
        workspaces: Some(store.ThreadWorkspaces(
          workspace_id: "ws-thread-s78",
          rel_path: "threads/s78",
          tmp_id: Some("ws-tmp-s78"),
          tmp_rel_path: Some("tmp/s78"),
        )),
        roster: Some(#(
          workspace.roster_attach_text(
            "workspace",
            workspace.attached_targets(),
          ),
          1_700_000_000,
        )),
        last_active_at: timing.wall_now_s(),
        message_count: 1,
        context_window: None,
        last_context_tokens: None,
        workspace_net: bot.NetNone,
        workspace_domains: [],
      ),
      "prompt",
    )
  let seen = process.new_subject()
  let capture_bundle =
    thread.Toolset(
      names: ["bash"],
      specs: tools.default(test_config()),
      runner: fn(
        _endpoint,
        tr,
        _cancel,
        _delivery,
        environment,
        _call_context,
        _skills,
        _on_event,
      ) {
        process.send(seen, environment)
        thread.StreamDone(stats(), transcript.append_assistant(tr, "ok"))
      },
      utility_runner: fn(_endpoint, _tr, _cancel, _allow_pass) {
        Error("no utility call in this test")
      },
      compaction_runner: fn(
        _endpoint,
        _tr,
        _cutoff,
        _focus,
        _ctx,
        _bpt,
        _cancel,
      ) {
        Error("no compaction in this test")
      },
    )
  let factory_name = process.new_name("nexus_test_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(started) =
    thread_registry.start_with_toolset(
      config.Config(..test_config(), workspace_root: Some("/srv/new-root")),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_test_registry"),
      seam,
      capture_bundle,
      fn() { [] },
      fixture_resolver(),
      process.new_name("nexus_bot_registry"),
      dict.new(),
      dict.new(),
    )
  let assert Ok(sess) = thread_registry.get(started.data, "s78")
  let assert thread.Sent = thread.send_message(sess, "run hydrated")
  let assert Ok(Some(workspace.Environment(
    got_root,
    id,
    rel_path,
    tmp_rel_path,
    _workspace_net,
    _workspace_domains,
    roster,
    _remote,
    _stage_skills,
  ))) = process.receive(seen, 5000)
  should.equal(got_root, old_root)
  should.equal(id, "s78")
  should.equal(rel_path, Some("threads/s78"))
  should.equal(tmp_rel_path, Some("tmp/s78"))
  should.equal(roster, ["workspace"])
}

/// The legacy-wording fallback (Phase 1 → Phase 2a, environments plan
/// §Phase 2a "tail-short form"): a dormant env thread whose creation
/// roster row used the Phase 1 wording (`environment attached:
/// "workspace". attached targets: workspace.`) does NOT match the 2a
/// roster-line prefix, so the re-derivation's `None` branch must re-seed
/// the constant `["workspace"]` (nothing could attach before 2a) rather
/// than drop to `[]` and leave `workspace` unreachable (it is reserved,
/// so it could never re-enter). Observed through the actor's guard: an
/// attach of a NEW name succeeds, proving the roster still carries
/// `workspace` (a `[]` roster would still allow the attach, so we pin
/// the presence indirectly — the reserve refusal below is the direct
/// assert).
pub fn env_roster_legacy_row_falls_back_to_workspace_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)

  // Seed a dormant env thread whose creation roster row carries the
  // LEGACY Phase 1 wording (no `attached targets: ` prefix).
  let legacy_text =
    "environment attached: \"workspace\". attached targets: workspace."
  let assert Ok(Nil) =
    seam.insert_thread(
      store.StoredSummary(
        id: "s77",
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        meta: fresh_meta(),
        toolset: thread_registry.plain_entries(["bash"]),
        skills: [],
        workspace_root: Some("/srv/old-root"),
        workspaces: None,
        roster: Some(#(legacy_text, 1_700_000_000)),
        last_active_at: timing.wall_now_s(),
        message_count: 1,
        context_window: None,
        last_context_tokens: None,
        workspace_net: bot.NetNone,
        workspace_domains: [],
      ),
      "prompt",
    )

  let #(registry, _seam2) = start_registry_with_workspace("/srv/new-root", seam)
  let assert Ok(sess) = thread_registry.get(registry, "s77")

  // The re-derived roster must still carry `workspace`: attach a NEW
  // name, then read the committed transcript's tail. A correct
  // `["workspace"]` seed yields `attached targets: workspace, node-9.`;
  // a `[]` seed (the buggy fallback) would yield `attached targets:
  // node-9.` and silently drop `workspace` forever (it is reserved, so
  // it could never re-enter).
  let reply = process.new_subject()
  process.send(sess, thread.AttachTarget("node-9", None, reply))
  let assert Ok(Ok(Nil)) = process.receive(reply, 2000)

  let snapshot = actor.call(sess, 5000, thread.Snapshot)
  let messages = transcript.messages(snapshot)
  // The roster line appended by the attach names the full CURRENT list,
  // workspace first.
  let assert Ok(glopenai_chat.UserMessage(
    content: glopenai_chat.UserTextContent(
      "attached targets: workspace, node-9.",
    ),
    ..,
  )) = list.last(messages)
}

fn fresh_meta() -> thread.ThreadMeta {
  thread.ThreadMeta(
    title: "",
    title_source: thread.AutoTitle,
    pinned: False,
    tags: [],
    tags_manual: [],
    tags_source: thread.AutoTags,
    archived: False,
    bot_id: None,
    // Recent: the boot sweep prunes never-used rows past its grace
    // window, keyed on last_active_at.
    parent_thread_id: None,
    project_slug: None,
    schedule_id: None,
    read_only: False,
    created_at: timing.wall_now_s(),
  )
}

/// Hydration re-derives the live roster from the PERSISTED rows
/// (environments plan Phase 2b): a dormant env thread whose committed
/// transcript carries an attach line (`attached targets: workspace,
/// proxmox-2.`) must rehydrate with BOTH names in its roster — not just
/// the `["workspace"]` seed the constant would produce. Observed through
/// the actor's own guard: attaching an already-attached name refuses
/// (a re-derived roster contains it), whereas on the Phase-1 seed it
/// would be accepted.
pub fn env_roster_rehydrates_from_persisted_attach_row_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)

  // Seed a dormant env thread: the creation-time roster row (workspace)
  // rides the INSERT (as insert_thread persists it).
  let assert Ok(Nil) =
    seam.insert_thread(
      store.StoredSummary(
        id: "s77",
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        meta: fresh_meta(),
        toolset: thread_registry.plain_entries(["bash"]),
        skills: [],
        workspace_root: Some("/srv/old-root"),
        workspaces: None,
        roster: Some(#(
          workspace.roster_attach_text(
            "workspace",
            workspace.attached_targets(),
          ),
          1_700_000_000,
        )),
        last_active_at: timing.wall_now_s(),
        message_count: 1,
        context_window: None,
        last_context_tokens: None,
        workspace_net: bot.NetNone,
        workspace_domains: [],
      ),
      "prompt",
    )

  // Commit a transcript that appends an ATTACH line as a system-author
  // user row — the persisted shape a live attach leaves behind.
  let committed =
    transcript.new("alpha", "prompt")
    |> transcript.append_user("attached targets: workspace, proxmox-2.")
    |> transcript.mark_origin(Some("system"), 0)
    |> transcript.stamp(timing.wall_now_s())
  seam.commit("s77", committed)
  store_mock.await_commits(mock, 1)

  // Hydrate: the re-derived roster must include `proxmox-2`.
  let #(registry, _seam) = start_registry_with_workspace("/srv/new-root", seam)
  let assert Ok(sess) = thread_registry.get(registry, "s77")

  // The actor's own guard observes the re-derived roster: an attach of
  // the ALREADY-attached `proxmox-2` refuses. (Phase 1's constant seed
  // would accept it — this pins the re-derivation, not the fallback.)
  let reply = process.new_subject()
  process.send(sess, thread.AttachTarget("proxmox-2", None, reply))
  let assert Ok(Error(reason)) = process.receive(reply, 2000)
  reason |> should.equal("target \"proxmox-2\" is already attached")

  // And a genuinely NEW name still attaches (the roster is live, not
  // frozen at the seed).
  let reply2 = process.new_subject()
  process.send(sess, thread.AttachTarget("node-9", None, reply2))
  let assert Ok(Ok(Nil)) = process.receive(reply2, 2000)
}

// ---------------------------------------------------------------------------
// Environment routing ask (environments plan Phase 2b-2)
// ---------------------------------------------------------------------------

fn registry_route_env(
  registry: process.Subject(thread_registry.Msg),
  thread_id: String,
  target: String,
) -> Result(thread.EnvExec, String) {
  let reply = process.new_subject()
  process.send(registry, thread_registry.RouteEnv(thread_id, target, reply))
  let assert Ok(outcome) = process.receive(reply, 5000)
  outcome
}

pub fn route_env_refuses_unknown_thread_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let #(registry, _seam) = start_registry_with_workspace("/srv/nx-ws", seam)
  let assert Error("thread is unavailable") =
    registry_route_env(registry, "no-such-thread", "node-a")
}

pub fn route_env_resolves_live_thread_and_attaches_plane_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let #(registry, _seam) = start_registry_with_workspace("/srv/nx-ws", seam)

  // An env-toolset thread through the REAL create path (the registry
  // wraps its runner with the routing closure this ask serves).
  let assert Ok(summary) =
    thread_registry.create(
      registry,
      thread_registry.NewThread(
        ..new_thread(store_mock.fixture_provider_id, "alpha"),
        toolset: option.Some(["bash"]),
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "",
      ),
    )
  let assert Ok(sess) = thread_registry.get(registry, summary.id)

  // Before any attach: the honest not-attached wording via the FULL
  // ask path (worker → registry → thread actor).
  let assert Error(
    "target \"node-a\" is not attached. attached targets: workspace",
  ) = registry_route_env(registry, summary.id, "node-a")

  // A parked fake node registers its plane; the ask resolves it.
  let back = process.new_subject()
  let node_pid =
    process.spawn_unlinked(fn() {
      let own = process.new_subject()
      process.send(back, own)
      process.sleep_forever()
    })
  let assert Ok(node_sub) = process.receive(back, 2000)
  let reply = process.new_subject()
  process.send(
    sess,
    thread.AttachTarget(
      "node-a",
      Some(thread.EnvExec(node_sub, node_pid)),
      reply,
    ),
  )
  let assert Ok(Ok(Nil)) = process.receive(reply, 2000)

  let assert Ok(thread.EnvExec(got_sub, got_pid)) =
    registry_route_env(registry, summary.id, "node-a")
  should.equal(got_sub, node_sub)
  should.equal(got_pid, node_pid)

  process.kill(node_pid)
}

/// Regression: `delivery_toolset` and `resolve_entries` must not capture
/// `thread_registry.State` in their per-thread / per-toolset closures.
/// Capturing `State` chains every prior thread's `Record` (and its own
/// captured `State`) into a DAG whose flattened size grows exponentially
/// with thread count; when `codemode` spawns its heap-capped engine child
/// with `hosts` closing over `ToolCtx`, BEAM's term copy blows straight
/// past `max_heap_size` even on a trivial pure-Lua script.
pub fn codemode_survives_many_prior_threads_without_heap_blowup_test() {
  let factory_name = process.new_name("nexus_codemode_heap_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let persistence = store_mock.seam(store_mock.start())
  store_mock.ensure_fixture_provider(persistence)
  store_mock.ensure_fixture_bot(persistence)
  let root = "/tmp/nexus-codemode-heap-" <> int.to_string(timing.now_us())
  let cfg =
    config.Config(..test_config(), codemode: True, workspace_root: Some(root))
  let assert Ok(started) =
    thread_registry.start(
      cfg,
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_codemode_heap_registry"),
      persistence,
      fixture_resolver(),
      process.new_name("nexus_codemode_heap_bots"),
      None,
      dict.new(),
      dict.new(),
      None,
    )
  let registry = started.data

  // Create several real codemode+env bot threads first — including
  // distinct toolsets so `resolve_entries` caches multiple bundles — to
  // mirror a live server with many active threads.
  let full_toolset = [
    "bash",
    "bot_message",
    "codemode",
    "http_fetch",
    "list_bots",
    "list_dir",
    "read_file",
    "web_fetch",
    "write_file",
  ]
  let alt_toolset = ["codemode", "http_fetch", "web_fetch"]
  list.index_map(list.repeat(Nil, 25), fn(_, idx) {
    let chosen = case idx % 3 == 0 {
      True -> alt_toolset
      False -> full_toolset
    }
    let assert Ok(_) =
      thread_registry.create(
        registry,
        thread_registry.NewThread(
          ..new_thread(store_mock.fixture_provider_id, "alpha"),
          toolset: Some(chosen),
          parent_thread_id: None,
          project_slug: None,
          project_brief: None,
          schedule_id: None,
          title: "",
        ),
      )
  })

  // Now run a real codemode script through the registry's delivery + env
  // wrappers on the next thread (real `tools.by_names` -> `codemode_spec`
  // -> `codemode.run` -> heap-capped engine child).
  let assert Ok(specs) = tools.by_names(cfg, full_toolset)
  let outcome_sub = process.new_subject()
  let runner: thread.TurnRunner = fn(
    _endpoint,
    tr,
    cancel,
    delivery,
    environment,
    call_context,
    _skills,
    _on_event,
  ) {
    let ctx =
      tools.ToolCtx(
        cancel:,
        delivery:,
        environment:,
        call_context:,
        skills: option.None,
      )
    let res =
      tools.execute(
        specs,
        ctx,
        "codemode",
        "{\"code\":\"text(\\\"pure script ok\\\")\\nreturn 1 + 1\"}",
      )
    process.send(outcome_sub, res)
    thread.StreamDone(stats(), transcript.append_assistant(tr, "done"))
  }
  let bundle =
    thread.Toolset(
      names: list.map(specs, tools.tool_name),
      specs: specs,
      runner: runner,
      utility_runner: fn(_, _, _, _) { Error("unused") },
      compaction_runner: fn(_, _, _, _, _, _, _) { Error("unused") },
    )
  let assert Ok(summary) =
    thread_registry.create_with_toolset(
      registry,
      thread_registry.NewThread(
        ..new_thread(store_mock.fixture_provider_id, "alpha"),
        toolset: Some(full_toolset),
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "",
      ),
      bundle,
    )
  let assert Ok(sess) = thread_registry.get(registry, summary.id)
  should.equal(thread.send_message(sess, "run codemode"), thread.Sent)
  let assert Ok(res) = process.receive(outcome_sub, 10_000)
  let assert Ok(output) = res
  string.contains(output, "pure script ok") |> should.be_true
}

/// Workspace-sandbox Phase 3: `WorkspaceBot` shares ONE `bots/<bot_id>`
/// workspace directory across all threads of that bot while giving every
/// thread its own isolated `tmp/<thread_id>`, freezes `workspace_net` and
/// `workspace_domains` onto each thread across hydration, and ref-counts
/// bot-delete GC cleanly.
pub fn shared_bot_workspace_and_frozen_net_policy_across_hydration_test() {
  let root = "/srv/nexus-shared-bot-ws"
  let cfg = config.Config(..test_config(), workspace_root: Some(root))
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)

  let seen = process.new_subject()
  let runner: thread.TurnRunner = fn(
    _endpoint,
    tr,
    _cancel,
    _delivery,
    environment,
    _call_context,
    _skills,
    _on_event,
  ) {
    process.send(seen, environment)
    thread.StreamDone(stats(), transcript.append_assistant(tr, "ok"))
  }
  let env_bundle =
    thread.Toolset(
      names: ["bash"],
      specs: [],
      runner: runner,
      utility_runner: fn(_, _, _, _) { Error("unused") },
      compaction_runner: fn(_, _, _, _, _, _, _) { Error("unused") },
    )
  let factory_name = process.new_name("nexus_reg_shared_ws_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(started) =
    thread_registry.start_with_toolset(
      cfg,
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_reg_shared_ws"),
      seam,
      env_bundle,
      fn() { [] },
      fixture_resolver(),
      process.new_name("nexus_reg_shared_ws_bots"),
      dict.new(),
      dict.new(),
    )
  let registry = started.data

  let req =
    thread_registry.NewThread(
      ..new_thread(store_mock.fixture_provider_id, "alpha"),
      toolset: Some(["bash"]),
      workspace_mode: bot.WorkspaceBot,
      workspace_net: bot.NetProxy,
      workspace_domains: ["api.github.com", "*.pypi.org"],
      skill_mode: bot.SkillsSelected,
      skill_ids: [],
    )
  let assert Ok(s1) =
    thread_registry.create_with_toolset(registry, req, env_bundle)
  let assert Ok(s2) =
    thread_registry.create_with_toolset(registry, req, env_bundle)

  // Both threads share `bots/<bot_id>`, get distinct `tmp/<id>`, and freeze
  // `workspace_net` + `workspace_domains`.
  let assert Ok(t1) = thread_registry.get(registry, s1.id)
  let assert thread.Sent = thread.send_message(t1, "first")
  let assert Ok(Some(env1)) = process.receive(seen, 5000)
  should.equal(env1.workspace_root, root)
  should.equal(
    env1.workspace_rel_path,
    Some("bots/" <> store_mock.fixture_bot_id),
  )
  should.equal(env1.tmp_rel_path, Some("tmp/" <> s1.id))
  should.equal(env1.workspace_net, workspace.NetProxy)
  should.equal(env1.workspace_domains, ["api.github.com", "*.pypi.org"])

  let assert Ok(t2) = thread_registry.get(registry, s2.id)
  let assert thread.Sent = thread.send_message(t2, "second")
  let assert Ok(Some(env2)) = process.receive(seen, 5000)
  should.equal(
    env2.workspace_rel_path,
    Some("bots/" <> store_mock.fixture_bot_id),
  )
  should.equal(env2.tmp_rel_path, Some("tmp/" <> s2.id))
  should.not_equal(env1.tmp_rel_path, env2.tmp_rel_path)

  // Only ONE `kind = BotWorkspace` row exists for the bot.
  let bot_ws_rows =
    store_mock.workspaces(mock)
    |> list.filter(fn(w) { w.kind == store.BotWorkspace })
  list.length(bot_ws_rows) |> should.equal(1)

  // Deleting s1 tombstones ONLY `tmp/s1`, leaving the shared bot workspace live.
  thread_registry.delete_thread(registry, s1.id) |> should.be_true
  let assert Ok(bot_ws_after_s1) =
    store_mock.workspaces(mock)
    |> list.find(fn(w) { w.kind == store.BotWorkspace })
  should.equal(bot_ws_after_s1.deleted_at, None)

  // Restart into a fresh registry over the same store with a different
  // workspace_root: s2 rehydrates its frozen bot workspace & network policy.
  let seen_rehydrated = process.new_subject()
  let rehydrated_bundle =
    thread.Toolset(
      ..env_bundle,
      runner: fn(
        _endpoint,
        tr,
        _cancel,
        _delivery,
        environment,
        _call_context,
        _skills,
        _on_event,
      ) {
        process.send(seen_rehydrated, environment)
        thread.StreamDone(stats(), transcript.append_assistant(tr, "ok"))
      },
    )
  let factory_name2 = process.new_name("nexus_reg_shared_ws_factory2")
  let assert Ok(_factory2) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name2))
  let assert Ok(started2) =
    thread_registry.start_with_toolset(
      config.Config(..cfg, workspace_root: Some("/srv/moved-root")),
      factory_supervisor.get_by_name(factory_name2),
      process.new_name("nexus_reg_shared_ws2"),
      seam,
      rehydrated_bundle,
      fn() { [] },
      fixture_resolver(),
      process.new_name("nexus_reg_shared_ws_bots2"),
      dict.new(),
      dict.new(),
    )
  let assert Ok(t2_rehydrated) = thread_registry.get(started2.data, s2.id)
  let assert thread.Sent = thread.send_message(t2_rehydrated, "after restart")
  let assert Ok(Some(env2_rehydrated)) = process.receive(seen_rehydrated, 5000)
  should.equal(env2_rehydrated.workspace_root, root)
  should.equal(
    env2_rehydrated.workspace_rel_path,
    Some("bots/" <> store_mock.fixture_bot_id),
  )
  should.equal(env2_rehydrated.tmp_rel_path, Some("tmp/" <> s2.id))
  should.equal(env2_rehydrated.workspace_net, workspace.NetProxy)
  should.equal(env2_rehydrated.workspace_domains, [
    "api.github.com",
    "*.pypi.org",
  ])

  // Deleting the bot while s2 still references its shared workspace leaves
  // the bot workspace live; deleting s2 (last referencing thread) tombstones
  // both `tmp/s2` and the shared bot workspace.
  let assert Ok([]) = seam.delete_bot(store_mock.fixture_bot_id)
  let assert Ok(bot_ws_after_bot_del) =
    store_mock.workspaces(mock)
    |> list.find(fn(w) { w.kind == store.BotWorkspace })
  should.equal(bot_ws_after_bot_del.deleted_at, None)

  thread_registry.delete_thread(started2.data, s2.id) |> should.be_true
  let assert Ok(bot_ws_after_s2) =
    store_mock.workspaces(mock)
    |> list.find(fn(w) { w.kind == store.BotWorkspace })
  should.not_equal(bot_ws_after_s2.deleted_at, None)
}

/// nexus-vrba: `ThreadSummary.toolset` carries the frozen toolset names across
/// fresh creates, live listings/lookups, and dormant listings/lookups without
/// waking dormant threads.
pub fn thread_summary_carries_frozen_toolset_live_and_dormant_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(Nil) =
    seam.insert_thread(
      stored_with_toolset("dormant-tools", ["http_fetch", "web_fetch"]),
      "prompt",
    )
  let assert Ok(Nil) =
    seam.insert_thread(stored_with_toolset("dormant-empty", []), "prompt")

  let spec_captor = process.new_subject()
  let Boot(registry) = boot(seam, spec_captor)

  // Dormant threads report their persisted frozen toolset names without waking.
  let dormant_list = thread_registry.list_threads(registry)
  let assert Ok(dormant_tools) =
    list.find(dormant_list, fn(s) { s.id == "dormant-tools" })
  dormant_tools.toolset |> should.equal(["http_fetch", "web_fetch"])
  let assert Ok(dormant_empty) =
    list.find(dormant_list, fn(s) { s.id == "dormant-empty" })
  dormant_empty.toolset |> should.equal([])
  let assert Ok(dormant_of) =
    thread_registry.summary_of(registry, "dormant-tools")
  dormant_of.toolset |> should.equal(["http_fetch", "web_fetch"])
  // Listing and inspecting dormant summaries never wakes the actor.
  process.receive(spec_captor, 50) |> should.equal(Error(Nil))

  // Freshly created threads carry their frozen toolset on the create reply,
  // live list_threads, and summary_of (both non-empty and chat-only).
  let base_req = new_thread(store_mock.fixture_provider_id, "alpha")
  let assert Ok(created_tools) =
    thread_registry.create(
      registry,
      thread_registry.NewThread(
        ..base_req,
        toolset: Some(["codemode", "http_fetch"]),
      ),
    )
  created_tools.toolset |> should.equal(["codemode", "http_fetch"])
  let assert Ok(created_empty) =
    thread_registry.create(
      registry,
      thread_registry.NewThread(..base_req, toolset: Some([])),
    )
  created_empty.toolset |> should.equal([])

  let live_list = thread_registry.list_threads(registry)
  let assert Ok(live_tools) =
    list.find(live_list, fn(s) { s.id == created_tools.id })
  live_tools.toolset |> should.equal(["codemode", "http_fetch"])
  let assert Ok(live_empty) =
    list.find(live_list, fn(s) { s.id == created_empty.id })
  live_empty.toolset |> should.equal([])
  let assert Ok(live_of) =
    thread_registry.summary_of(registry, created_tools.id)
  live_of.toolset |> should.equal(["codemode", "http_fetch"])
}

pub fn join_thread_replays_read_only_on_unknown_tool_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(Nil) =
    seam.insert_thread(
      stored_with_toolset("s-ro-tool", ["http_fetch", "web_search"]),
      "prompt",
    )
  let committed =
    transcript.new("alpha", "prompt")
    |> transcript.append_user("hello from history")
    |> transcript.stamp(1_700_000_001)
    |> transcript.append_assistant("reply from history")
    |> transcript.stamp(1_700_000_002)
  seam.commit("s-ro-tool", committed)
  store_mock.await_commits(mock, 1)

  let spec_captor = process.new_subject()
  let Boot(registry) = boot(seam, spec_captor)

  let sub = process.new_subject()
  thread_registry.join_thread(registry, "s-ro-tool", sub, 7)
  |> should.equal(thread_registry.ReadOnly("unknown tool name: web_search"))

  // No actor was started, yet the persisted transcript replayed onto `sub`
  // with the caller's visit generation.
  process.receive(spec_captor, 50) |> should.equal(Error(Nil))
  let assert Ok(thread.ThreadEvent(
    "s-ro-tool",
    7,
    thread.Hello("alpha", 3, [], _),
  )) = process.receive(sub, 500)
  let assert Ok(thread.ThreadEvent(
    "s-ro-tool",
    7,
    thread.UserEcho("hello from history", Some(1_700_000_001), None),
  )) = process.receive(sub, 500)
  let assert Ok(thread.ThreadEvent(
    "s-ro-tool",
    7,
    thread.AssistantFull("reply from history", Some(1_700_000_002)),
  )) = process.receive(sub, 500)
  process.receive(sub, 50) |> should.equal(Error(Nil))

  // Leaving a dormant/read-only thread is a no-op and never starts an actor.
  thread_registry.leave_thread(registry, "s-ro-tool", sub)
  process.receive(spec_captor, 50) |> should.equal(Error(Nil))

  // Missing thread id reports NotFound.
  thread_registry.join_thread(registry, "s-no-such", sub, 8)
  |> should.equal(thread_registry.NotFound)
}

pub fn join_thread_replays_read_only_on_disabled_provider_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(Nil) =
    seam.insert_thread(
      stored_with_toolset("s-ro-prov", ["http_fetch"]),
      "prompt",
    )
  let committed =
    transcript.new("alpha", "prompt")
    |> transcript.append_user("saved before disable")
  seam.commit("s-ro-prov", committed)
  store_mock.await_commits(mock, 1)

  let spec_captor = process.new_subject()
  let factory_name = process.new_name("ro_prov_factory")
  let assert Ok(_) =
    factory_supervisor.start(
      thread_registry.factory_builder_with_child(
        factory_name,
        fn(argument: thread_registry.ChildArgument) {
          process.send(spec_captor, argument.spec)
          thread_registry.thread_child(argument)
        },
      ),
    )
  let assert Ok(started) =
    thread_registry.start(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("ro_prov_reg"),
      seam,
      fn(_id) { Error(thread_registry.ProviderDisabled) },
      process.new_name("ro_prov_bots"),
      None,
      dict.new(),
      dict.new(),
      None,
    )
  let registry = started.data

  let sub = process.new_subject()
  thread_registry.join_thread(registry, "s-ro-prov", sub, 3)
  |> should.equal(thread_registry.ReadOnly(
    "provider \"" <> store_mock.fixture_provider_id <> "\" is disabled",
  ))

  let assert Ok(thread.ThreadEvent(
    "s-ro-prov",
    3,
    thread.Hello("alpha", 2, [], _),
  )) = process.receive(sub, 500)
  let assert Ok(thread.ThreadEvent(
    "s-ro-prov",
    3,
    thread.UserEcho("saved before disable", None, None),
  )) = process.receive(sub, 500)
}

fn await_turn_done(sub: process.Subject(thread.ThreadEvent)) -> Nil {
  case process.receive(sub, 5000) {
    Ok(thread.ThreadEvent(_, _, thread.TurnDone(_, _))) -> Nil
    Ok(_) -> await_turn_done(sub)
    Error(Nil) -> panic as "timed out waiting for TurnDone"
  }
}

/// Workspace network policy (`workspace_net` + `workspace_domains`) resolves
/// live from the thread's bot on every turn, so enabling proxy mode or adding
/// hosts to the allowlist takes effect on existing threads without restarting
/// the session. Deleting the bot falls back to the thread's creation snapshot.
pub fn env_workspace_net_follows_live_bot_updates_test() {
  let root = "/tmp/nexus-env-live-net-" <> int.to_string(timing.now_us())
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  let cfg = config.Config(..test_config(), workspace_root: Some(root))
  let bots_name = process.new_name("nexus_live_net_bots")
  let assert Ok(started_bots) =
    bot_registry.start(
      seam,
      bots_name,
      fn(names) { tools.by_names(cfg, names) |> result.replace(names) },
      fn(servers) { Ok(servers) },
      fn() { bot_registry.ToolCatalog([]) },
    )
  let bots = started_bots.data

  let assert Ok(bot_row) =
    bot_registry.create_bot(
      bots,
      bot.BotParams(
        name: "net-bot",
        description: "",
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        tools: Some(["bash"]),
        mcp_servers: [],
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )

  let seen = process.new_subject()
  let env_toolset =
    thread.Toolset(
      names: ["bash"],
      specs: tools.default(cfg),
      runner: fn(
        _endpoint,
        tr,
        _cancel,
        _delivery,
        environment,
        _call_context,
        _skills,
        _on_event,
      ) {
        process.send(seen, environment)
        thread.StreamDone(stats(), transcript.append_assistant(tr, "ok"))
      },
      utility_runner: fn(_endpoint, _tr, _cancel, _allow_pass) {
        Error("no utility call in this test")
      },
      compaction_runner: fn(_endpoint, _tr, _cutoff, _prev, _ctx, _bpt, _cancel) {
        Error("no compaction in this test")
      },
    )

  let factory_name = process.new_name("nexus_live_net_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(started_reg) =
    thread_registry.start_with_toolset(
      cfg,
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_live_net_reg"),
      seam,
      env_toolset,
      fn() { [] },
      fixture_resolver(),
      bots_name,
      dict.new(),
      dict.new(),
    )
  let registry = started_reg.data

  let assert Ok(summary) =
    thread_registry.create_with_toolset(
      registry,
      thread_registry.NewThread(
        ..new_thread(store_mock.fixture_provider_id, "alpha"),
        bot_id: bot_row.id,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
      env_toolset,
    )
  let assert Ok(sess) = thread_registry.get(registry, summary.id)
  let events = process.new_subject()
  process.send(sess, thread.Join(events, 1))

  // Turn 1: initial NetNone / [].
  let assert thread.Sent = thread.send_message(sess, "turn 1")
  let assert Ok(Some(workspace.Environment(
    workspace_net: net1,
    workspace_domains: domains1,
    ..,
  ))) = process.receive(seen, 5000)
  should.equal(net1, workspace.NetNone)
  should.equal(domains1, [])
  await_turn_done(events)

  // Enable proxy mode + allowlist on the bot.
  let assert Ok(_) =
    bot_registry.update_bot(
      bots,
      bot_row.id,
      bot.BotUpdate(
        name: None,
        description: None,
        provider_id: None,
        model: None,
        system_prompt: None,
        tools: None,
        mcp_servers: None,
        allow_inbound: None,
        context_window: None,
        workspace_mode: None,
        workspace_net: Some(bot.NetProxy),
        workspace_domains: Some(["api.github.com"]),
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )

  // Turn 2 on the SAME thread: picks up NetProxy + ["api.github.com"].
  let assert thread.Sent = thread.send_message(sess, "turn 2")
  let assert Ok(Some(workspace.Environment(
    workspace_net: net2,
    workspace_domains: domains2,
    ..,
  ))) = process.receive(seen, 5000)
  should.equal(net2, workspace.NetProxy)
  should.equal(domains2, ["api.github.com"])
  await_turn_done(events)

  // Expand the allowlist on the bot.
  let assert Ok(_) =
    bot_registry.update_bot(
      bots,
      bot_row.id,
      bot.BotUpdate(
        name: None,
        description: None,
        provider_id: None,
        model: None,
        system_prompt: None,
        tools: None,
        mcp_servers: None,
        allow_inbound: None,
        context_window: None,
        workspace_mode: None,
        workspace_net: None,
        workspace_domains: Some(["api.github.com", "*.pypi.org"]),
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )

  // Turn 3 on the SAME thread: picks up the updated allowlist.
  let assert thread.Sent = thread.send_message(sess, "turn 3")
  let assert Ok(Some(workspace.Environment(
    workspace_net: net3,
    workspace_domains: domains3,
    ..,
  ))) = process.receive(seen, 5000)
  should.equal(net3, workspace.NetProxy)
  should.equal(domains3, ["api.github.com", "*.pypi.org"])
  await_turn_done(events)

  // Deleting the bot falls back cleanly to the thread's creation snapshot.
  let assert Ok(Nil) = bot_registry.delete_bot(bots, bot_row.id)
  let assert thread.Sent = thread.send_message(sess, "turn 4")
  let assert Ok(Some(workspace.Environment(
    workspace_net: net4,
    workspace_domains: domains4,
    ..,
  ))) = process.receive(seen, 5000)
  should.equal(net4, workspace.NetNone)
  should.equal(domains4, [])
  await_turn_done(events)
}

/// A hydrated thread also resolves workspace network policy live from its bot
/// rather than staying stuck on the stored creation-time snapshot.
pub fn env_hydrated_thread_follows_live_bot_network_policy_test() {
  let root = "/tmp/nexus-env-hyd-net-" <> int.to_string(timing.now_us())
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  let cfg = config.Config(..test_config(), workspace_root: Some(root))
  let bots_name = process.new_name("nexus_hyd_net_bots")
  let assert Ok(started_bots) =
    bot_registry.start(
      seam,
      bots_name,
      fn(names) { tools.by_names(cfg, names) |> result.replace(names) },
      fn(servers) { Ok(servers) },
      fn() { bot_registry.ToolCatalog([]) },
    )
  let bots = started_bots.data

  let assert Ok(bot_row) =
    bot_registry.create_bot(
      bots,
      bot.BotParams(
        name: "hyd-net-bot",
        description: "",
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        system_prompt: None,
        tools: Some(["bash"]),
        mcp_servers: [],
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetProxy,
        workspace_domains: ["example.com"],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )

  // Seed a dormant thread with stale NetNone / [] snapshot pointing at bot_row.
  let assert Ok(Nil) =
    seam.insert_thread(
      store.StoredSummary(
        id: "s-hyd-net",
        provider_id: store_mock.fixture_provider_id,
        model: "alpha",
        meta: thread.ThreadMeta(..fresh_meta(), bot_id: Some(bot_row.id)),
        last_active_at: 100,
        message_count: 1,
        toolset: thread_registry.plain_entries(["bash"]),
        skills: [],
        workspace_root: Some(root),
        workspaces: Some(store.ThreadWorkspaces(
          workspace_id: "ws-hyd-net",
          rel_path: "threads/s-hyd-net",
          tmp_id: Some("ws-hyd-net-tmp"),
          tmp_rel_path: Some("tmp/s-hyd-net"),
        )),
        workspace_net: bot.NetNone,
        workspace_domains: [],
        roster: None,
        context_window: None,
        last_context_tokens: None,
      ),
      "prompt",
    )

  let seen = process.new_subject()
  let capture_bundle =
    thread.Toolset(
      names: ["bash"],
      specs: tools.default(cfg),
      runner: fn(
        _endpoint,
        tr,
        _cancel,
        _delivery,
        environment,
        _call_context,
        _skills,
        _on_event,
      ) {
        process.send(seen, environment)
        thread.StreamDone(stats(), transcript.append_assistant(tr, "ok"))
      },
      utility_runner: fn(_endpoint, _tr, _cancel, _allow_pass) {
        Error("no utility call in this test")
      },
      compaction_runner: fn(_endpoint, _tr, _cutoff, _prev, _ctx, _bpt, _cancel) {
        Error("no compaction in this test")
      },
    )

  let factory_name = process.new_name("nexus_hyd_net_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(started) =
    thread_registry.start_with_toolset(
      cfg,
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_hyd_net_reg"),
      seam,
      capture_bundle,
      fn() { [] },
      fixture_resolver(),
      bots_name,
      dict.new(),
      dict.new(),
    )

  let assert Ok(sess) = thread_registry.get(started.data, "s-hyd-net")
  let assert thread.Sent = thread.send_message(sess, "run hydrated")
  let assert Ok(Some(workspace.Environment(
    workspace_net: net,
    workspace_domains: domains,
    ..,
  ))) = process.receive(seen, 5000)
  should.equal(net, workspace.NetProxy)
  should.equal(domains, ["example.com"])
}
