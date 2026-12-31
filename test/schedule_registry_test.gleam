import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleeunit/should
import nexus/bot
import nexus/config
import nexus/llm/openai
import nexus/schedule.{
  Cron, Failed, Manual, Missed, Once, PerRun, Persistent, Running, Schedule,
  ScheduleParams, ScheduleRun, Scheduled, Skipped, Succeeded,
}
import nexus/schedule_registry
import nexus/store
import nexus/support/log
import nexus/thread
import store_mock

fn test_config(
  max_concurrent: Int,
  failure_limit: Int,
  once_grace_s: Int,
) -> config.Config {
  config.Config(
    encryption_key: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
    sse_first_response_timeout_ms: 1000,
    stream_idle_timeout_ms: 1000,
    http_bind: "127.0.0.1",
    http_port: 8080,
    ui_token: None,
    system_prompt: "test",
    max_tool_iterations: 4,
    max_bot_hops: 2,
    http_fetch_max_bytes: 1024,
    http_fetch_timeout_ms: 1000,
    http_fetch_allow_private: False,
    web_fetch_max_raw_bytes: 1024,
    web_fetch_max_decompressed_bytes: 1024,
    web_fetch_default_chars: 100,
    web_fetch_max_chars: 200,
    web_fetch_cache_ttl_ms: 0,
    pg_host: "127.0.0.1",
    pg_port: 5433,
    pg_database: "nexus",
    pg_user: "nexus",
    pg_password: None,
    utility_enabled: False,
    utility_delay_ms: 0,
    codemode: False,
    codemode_timeout_ms: 1000,
    codemode_max_output_chars: 1000,
    plugin_timeout_ms: 1000,
    plugin_max_output_chars: 1000,
    workspace_root: None,
    workspace_sandbox: config.SandboxNone,
    workspace_sandbox_bin: None,
    workspace_toolchain: None,
    workspace_state_dir: None,
    workspace_max_memory_mb: 128,
    workspace_max_pids: 16,
    env_timeout_ms: 1000,
    env_max_output_bytes: 1024,
    node_idle_days: 0,
    log_level: log.Error,
    default_context_window: None,
    compaction_keep_tail_pct: 20,
    compaction_max_tokens: 1024,
    compaction_enabled: False,
    compaction_threshold_pct: 80,
    compaction_delay_ms: 0,
    session_ttl_days: 30,
    secure_cookies: False,
    public_url: None,
    skill_max_bytes: 65_536,
    schedule_max_concurrent: max_concurrent,
    schedule_failure_limit: failure_limit,
    schedule_once_grace_seconds: once_grace_s,
    schedule_default_timezone: "UTC",
  )
}

/// Behavior of a lightweight fake thread actor for deterministic scheduler tests.
type FakeBehavior {
  SucceedNow
  FailNow(reason: String)
  StopNow
  RespondBusy
  /// Block until a signal arrives on the worker's own gate, sent back on `started`.
  BlockUntil(started: Subject(#(String, Subject(Nil))))
}

type FakeThreadState {
  FakeThreadState(
    id: String,
    behavior: FakeBehavior,
    subs: List(#(Subject(thread.ThreadEvent), Int)),
    received: Subject(#(String, String, option.Option(String))),
  )
}

fn start_fake_thread(
  id: String,
  behavior: FakeBehavior,
  received: Subject(#(String, String, option.Option(String))),
) -> Subject(thread.Msg) {
  let assert Ok(started) =
    actor.new(FakeThreadState(
      id: id,
      behavior: behavior,
      subs: [],
      received: received,
    ))
    |> actor.on_message(fn(state, msg) {
      case msg {
        thread.Join(sub, visit) ->
          actor.continue(
            FakeThreadState(..state, subs: [#(sub, visit), ..state.subs]),
          )
        thread.Leave(sub) ->
          actor.continue(
            FakeThreadState(
              ..state,
              subs: list.filter(state.subs, fn(p) { p.0 != sub }),
            ),
          )
        thread.Send(text, author, _depth, reply) -> {
          process.send(state.received, #(state.id, text, author))
          case state.behavior {
            RespondBusy -> {
              process.send(reply, thread.Busy)
              actor.continue(state)
            }
            SucceedNow -> {
              process.send(reply, thread.Sent)
              broadcast_fake(state, fake_done())
              actor.continue(state)
            }
            FailNow(reason) -> {
              process.send(reply, thread.Sent)
              broadcast_fake(state, thread.TurnFailed(reason: reason, at: None))
              actor.continue(state)
            }
            StopNow -> {
              process.send(reply, thread.Sent)
              broadcast_fake(state, fake_stopped())
              actor.continue(state)
            }
            BlockUntil(started_sub) -> {
              process.send(reply, thread.Sent)
              let subs = state.subs
              let tid = state.id
              let _ =
                process.spawn_unlinked(fn() {
                  let my_gate = process.new_subject()
                  process.send(started_sub, #(tid, my_gate))
                  let _ = process.receive(my_gate, 5000)
                  list.each(subs, fn(pair) {
                    process.send(
                      pair.0,
                      thread.ThreadEvent(tid, pair.1, fake_done()),
                    )
                  })
                })
              actor.continue(state)
            }
          }
        }
        _ -> actor.continue(state)
      }
    })
    |> actor.start
  started.data
}

fn broadcast_fake(state: FakeThreadState, kind: thread.EventKind) -> Nil {
  list.each(state.subs, fn(pair) {
    process.send(pair.0, thread.ThreadEvent(state.id, pair.1, kind))
  })
}

fn fake_done() -> thread.EventKind {
  thread.TurnDone(
    stats: openai.StreamStats(
      ttft_ms: Some(1),
      duration_ms: 2,
      token_deltas: 1,
      reasoning_deltas: 0,
      tool_call_deltas: 0,
      events_parsed: 1,
      decode_errors: 0,
      saw_done: True,
      usage: None,
    ),
    at: None,
  )
}

fn fake_stopped() -> thread.EventKind {
  thread.TurnStopped(chars: 0, at: None)
}

/// Controllable clock actor for deterministic time advancement in tests.
fn start_clock(initial: Int) -> #(fn() -> Int, fn(Int) -> Nil) {
  let assert Ok(started) =
    actor.new(initial)
    |> actor.on_message(fn(now, msg) {
      case msg {
        GetTime(reply) -> {
          process.send(reply, now)
          actor.continue(now)
        }
        SetTime(next) -> actor.continue(next)
      }
    })
    |> actor.start
  let sub = started.data
  #(fn() { actor.call(sub, 1000, GetTime) }, fn(next) {
    process.send(sub, SetTime(next))
  })
}

type ClockMsg {
  GetTime(Subject(Int))
  SetTime(Int)
}

/// Simple counter actor for minting fake thread IDs.
fn start_counter() -> fn() -> Int {
  let assert Ok(started) =
    actor.new(0)
    |> actor.on_message(fn(n, reply) {
      let next = n + 1
      process.send(reply, next)
      actor.continue(next)
    })
    |> actor.start
  let sub = started.data
  fn() { actor.call(sub, 1000, fn(r) { r }) }
}

fn wait_until(attempts: Int, check: fn() -> Bool) -> Bool {
  case check() {
    True -> True
    False ->
      case attempts <= 0 {
        True -> False
        False -> {
          process.sleep(15)
          wait_until(attempts - 1, check)
        }
      }
  }
}

// ---------------------------------------------------------------------------
// 1. Cron fire, per_run title, author = Some("schedule"), next_run_at advance
// ---------------------------------------------------------------------------

pub fn cron_fire_creates_per_run_thread_and_advances_next_run_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_bot(seam)

  let t0 = schedule.utc_to_epoch(2026, 5, 1, 10, 0)
  let #(now_fn, set_now) = start_clock(t0)
  let received = process.new_subject()
  let titles = process.new_subject()
  let next_id = start_counter()

  let reg_name = process.new_name("sch_cron_fire")
  let assert Ok(started) =
    schedule_registry.start(
      test_config(2, 5, 3600),
      seam,
      reg_name,
      schedule_registry.Hooks(
        tz_resolver: schedule.utc_resolver(),
        now_s: now_fn,
        validate_bot: fn(_) { Ok(Nil) },
        validate_project: fn(_) { Ok(Nil) },
        create_thread: fn(_sch, title) {
          let tid = "t-" <> int.to_string(next_id())
          process.send(titles, #(tid, title))
          Ok(#(tid, start_fake_thread(tid, SucceedNow, received)))
        },
        get_thread: fn(_) { Ok(None) },
        archive_thread: fn(_) { Ok(Nil) },
      ),
    )
  let reg = started.data

  let assert Ok(created) =
    schedule_registry.create_schedule(
      reg,
      ScheduleParams(
        name: "Hourly Report",
        bot_id: store_mock.fixture_bot_id,
        project_slug: None,
        prompt: "Summarize metrics",
        trigger: Cron("0 * * * *"),
        timezone: "UTC",
        thread_mode: PerRun,
        auto_archive_after_runs: None,
        enabled: True,
      ),
    )
  let expected_due = schedule.utc_to_epoch(2026, 5, 1, 11, 0)
  created.next_run_at |> should.equal(Some(expected_due))

  // Advance clock to 11:00 and tick
  set_now(expected_due)
  schedule_registry.tick_now(reg)

  // Verify title + scheduled author stamp
  let assert Ok(#(tid, title)) = process.receive(titles, 1000)
  title |> should.equal("Hourly Report — 2026-05-01 11:00")
  let assert Ok(#(got_tid, got_prompt, got_author)) =
    process.receive(received, 1000)
  got_tid |> should.equal(tid)
  got_prompt |> should.equal("Summarize metrics")
  got_author |> should.equal(Some("schedule"))

  // Wait for run to settle as Succeeded
  wait_until(40, fn() {
    case schedule_registry.list_runs(reg, created.id, 10) {
      Ok([r]) -> r.status == Succeeded
      _ -> False
    }
  })
  |> should.be_true

  let assert Ok([run]) = schedule_registry.list_runs(reg, created.id, 10)
  run.thread_id |> should.equal(Some(tid))
  run.trigger |> should.equal(Scheduled)

  // Schedule next_run_at advanced to 12:00 and last_run_at set
  let assert Ok(after) = schedule_registry.get_schedule(reg, created.id)
  after.next_run_at
  |> should.equal(Some(schedule.utc_to_epoch(2026, 5, 1, 12, 0)))
  after.last_run_at |> should.equal(Some(expected_due))
  after.consecutive_failures |> should.equal(0)
}

// ---------------------------------------------------------------------------
// 2. One-shot fire & auto-disable
// ---------------------------------------------------------------------------

pub fn once_fire_auto_disables_schedule_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_bot(seam)

  let t0 = 1_700_000_000
  let #(now_fn, set_now) = start_clock(t0)
  let received = process.new_subject()

  let reg_name = process.new_name("sch_once_fire")
  let assert Ok(started) =
    schedule_registry.start(
      test_config(2, 5, 3600),
      seam,
      reg_name,
      schedule_registry.Hooks(
        tz_resolver: schedule.utc_resolver(),
        now_s: now_fn,
        validate_bot: fn(_) { Ok(Nil) },
        validate_project: fn(_) { Ok(Nil) },
        create_thread: fn(_sch, _title) {
          Ok(#("t-once", start_fake_thread("t-once", SucceedNow, received)))
        },
        get_thread: fn(_) { Ok(None) },
        archive_thread: fn(_) { Ok(Nil) },
      ),
    )
  let reg = started.data

  // Past one-shot rejected on create
  schedule_registry.create_schedule(
    reg,
    ScheduleParams(
      name: "Past",
      bot_id: store_mock.fixture_bot_id,
      project_slug: None,
      prompt: "Too late",
      trigger: Once(t0 - 10),
      timezone: "UTC",
      thread_mode: PerRun,
      auto_archive_after_runs: None,
      enabled: True,
    ),
  )
  |> should.equal(Error(schedule_registry.InvalidRunAt))

  let run_at = t0 + 300
  let assert Ok(created) =
    schedule_registry.create_schedule(
      reg,
      ScheduleParams(
        name: "Deploy Reminder",
        bot_id: store_mock.fixture_bot_id,
        project_slug: None,
        prompt: "Cut release",
        trigger: Once(run_at),
        timezone: "UTC",
        thread_mode: PerRun,
        auto_archive_after_runs: None,
        enabled: True,
      ),
    )

  set_now(run_at)
  schedule_registry.tick_now(reg)

  wait_until(40, fn() {
    case schedule_registry.list_runs(reg, created.id, 10) {
      Ok([r]) -> r.status == Succeeded
      _ -> False
    }
  })
  |> should.be_true

  let assert Ok(after) = schedule_registry.get_schedule(reg, created.id)
  after.enabled |> should.be_false
  after.disabled_reason |> should.equal(Some("completed one-shot"))
  after.next_run_at |> should.equal(None)
}

// ---------------------------------------------------------------------------
// 3. Boot reconciliation: stale running, cron skip, one-shot grace vs missed
// ---------------------------------------------------------------------------

pub fn boot_reconciliation_handles_stale_cron_and_once_rules_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_bot(seam)

  let now = schedule.utc_to_epoch(2026, 5, 2, 12, 0)

  // (a) Schedule with stale running run at failure_limit = 1 -> auto-paused on boot
  let assert Ok(True) =
    seam.insert_schedule(Schedule(
      id: "sch-stale",
      name: "Stale",
      bot_id: store_mock.fixture_bot_id,
      project_slug: None,
      prompt: "p",
      trigger: Cron("0 * * * *"),
      timezone: "UTC",
      thread_mode: PerRun,
      persistent_thread_id: None,
      auto_archive_after_runs: None,
      enabled: True,
      disabled_reason: None,
      consecutive_failures: 0,
      next_run_at: Some(now - 3600),
      last_run_at: None,
      created_at: now - 7200,
      updated_at: now - 7200,
    ))
  let assert Ok(Nil) =
    seam.claim_schedule_run(
      None,
      ScheduleRun(
        id: "sr-stale",
        schedule_id: "sch-stale",
        thread_id: None,
        trigger: Scheduled,
        status: Running,
        scheduled_at: now - 3600,
        started_at: now - 3600,
        finished_at: None,
        error: None,
      ),
    )

  // (b) Overdue cron -> skips missed ticks, advances strictly > now
  let assert Ok(True) =
    seam.insert_schedule(Schedule(
      id: "sch-cron-overdue",
      name: "Overdue Cron",
      bot_id: store_mock.fixture_bot_id,
      project_slug: None,
      prompt: "p",
      trigger: Cron("0 * * * *"),
      timezone: "UTC",
      thread_mode: PerRun,
      persistent_thread_id: None,
      auto_archive_after_runs: None,
      enabled: True,
      disabled_reason: None,
      consecutive_failures: 0,
      next_run_at: Some(now - 7200),
      last_run_at: None,
      created_at: now - 10_000,
      updated_at: now - 10_000,
    ))

  // (c) Overdue one-shot WITHIN grace (300s <= 3600s) -> fires on boot
  let assert Ok(True) =
    seam.insert_schedule(Schedule(
      id: "sch-once-grace",
      name: "Grace Once",
      bot_id: store_mock.fixture_bot_id,
      project_slug: None,
      prompt: "Run within grace",
      trigger: Once(now - 300),
      timezone: "UTC",
      thread_mode: PerRun,
      persistent_thread_id: None,
      auto_archive_after_runs: None,
      enabled: True,
      disabled_reason: None,
      consecutive_failures: 0,
      next_run_at: Some(now - 300),
      last_run_at: None,
      created_at: now - 10_000,
      updated_at: now - 10_000,
    ))

  // (d) Overdue one-shot PAST grace (7200s > 3600s) -> Missed & disabled
  let assert Ok(True) =
    seam.insert_schedule(Schedule(
      id: "sch-once-missed",
      name: "Missed Once",
      bot_id: store_mock.fixture_bot_id,
      project_slug: None,
      prompt: "Too old",
      trigger: Once(now - 7200),
      timezone: "UTC",
      thread_mode: PerRun,
      persistent_thread_id: None,
      auto_archive_after_runs: None,
      enabled: True,
      disabled_reason: None,
      consecutive_failures: 0,
      next_run_at: Some(now - 7200),
      last_run_at: None,
      created_at: now - 10_000,
      updated_at: now - 10_000,
    ))

  let received = process.new_subject()
  let reg_name = process.new_name("sch_boot_reconcile")
  let assert Ok(started) =
    schedule_registry.start(
      test_config(2, 1, 3600),
      seam,
      reg_name,
      schedule_registry.Hooks(
        tz_resolver: schedule.utc_resolver(),
        now_s: fn() { now },
        validate_bot: fn(_) { Ok(Nil) },
        validate_project: fn(_) { Ok(Nil) },
        create_thread: fn(sch, _title) {
          let tid = "t-" <> sch.id
          Ok(#(tid, start_fake_thread(tid, SucceedNow, received)))
        },
        get_thread: fn(_) { Ok(None) },
        archive_thread: fn(_) { Ok(Nil) },
      ),
    )
  let reg = started.data

  // (a) Stale schedule auto-paused
  let assert Ok(stale_sch) = schedule_registry.get_schedule(reg, "sch-stale")
  stale_sch.enabled |> should.be_false
  stale_sch.consecutive_failures |> should.equal(1)

  // (b) Overdue cron skipped to 13:00 (no runs created!)
  let assert Ok(cron_sch) =
    schedule_registry.get_schedule(reg, "sch-cron-overdue")
  cron_sch.next_run_at
  |> should.equal(Some(schedule.utc_to_epoch(2026, 5, 2, 13, 0)))
  let assert Ok([]) = schedule_registry.list_runs(reg, "sch-cron-overdue", 10)

  // (c) Grace one-shot fired on boot and succeeded
  wait_until(40, fn() {
    case schedule_registry.list_runs(reg, "sch-once-grace", 10) {
      Ok([r]) -> r.status == Succeeded
      _ -> False
    }
  })
  |> should.be_true

  // (d) Past-grace one-shot recorded Missed and disabled
  let assert Ok(missed_sch) =
    schedule_registry.get_schedule(reg, "sch-once-missed")
  missed_sch.enabled |> should.be_false
  missed_sch.disabled_reason |> should.equal(Some("missed during downtime"))
  let assert Ok([missed_run]) =
    schedule_registry.list_runs(reg, "sch-once-missed", 10)
  missed_run.status |> should.equal(Missed)
}

// ---------------------------------------------------------------------------
// 4. Overlap skip, global concurrency cap FIFO & delete mid-run slot release
// ---------------------------------------------------------------------------

pub fn overlap_skip_concurrency_cap_and_delete_mid_run_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_bot(seam)

  let started_sub = process.new_subject()
  let received = process.new_subject()
  let reg_name = process.new_name("sch_cap_overlap")
  let assert Ok(started) =
    schedule_registry.start(
      // max_concurrent = 1!
      test_config(1, 5, 3600),
      seam,
      reg_name,
      schedule_registry.Hooks(
        tz_resolver: schedule.utc_resolver(),
        now_s: fn() { 1_700_000_000 },
        validate_bot: fn(_) { Ok(Nil) },
        validate_project: fn(_) { Ok(Nil) },
        create_thread: fn(sch, _title) {
          let behavior = case sch.name {
            "Slow" -> BlockUntil(started_sub)
            _ -> SucceedNow
          }
          let tid = "t-" <> sch.id
          Ok(#(tid, start_fake_thread(tid, behavior, received)))
        },
        get_thread: fn(_) { Ok(None) },
        archive_thread: fn(_) { Ok(Nil) },
      ),
    )
  let reg = started.data

  let assert Ok(slow) =
    schedule_registry.create_schedule(
      reg,
      ScheduleParams(
        name: "Slow",
        bot_id: store_mock.fixture_bot_id,
        project_slug: None,
        prompt: "slow work",
        trigger: Cron("0 * * * *"),
        timezone: "UTC",
        thread_mode: PerRun,
        auto_archive_after_runs: None,
        enabled: False,
      ),
    )
  let assert Ok(fast) =
    schedule_registry.create_schedule(
      reg,
      ScheduleParams(
        name: "Fast",
        bot_id: store_mock.fixture_bot_id,
        project_slug: None,
        prompt: "fast work",
        trigger: Cron("0 * * * *"),
        timezone: "UTC",
        thread_mode: PerRun,
        auto_archive_after_runs: None,
        enabled: False,
      ),
    )

  // Start Slow (occupies the single concurrency slot)
  let assert Ok(r1) = schedule_registry.run_now(reg, slow.id)
  r1.status |> should.equal(Running)
  r1.trigger |> should.equal(Manual)
  let assert Ok(#(_, slow_gate)) = process.receive(started_sub, 1000)

  // Overlap: second RunNow on Slow is Skipped without failing
  let assert Ok(r_overlap) = schedule_registry.run_now(reg, slow.id)
  r_overlap.status |> should.equal(Skipped)
  r_overlap.error |> should.equal(Some("previous run still in progress"))

  // Concurrency cap: RunNow on Fast queues behind Slow (does not start yet)
  let assert Ok(r_fast) = schedule_registry.run_now(reg, fast.id)
  r_fast.status |> should.equal(Running)
  // Another RunNow on Fast while queued is Skipped as queued
  let assert Ok(r_fast_overlap) = schedule_registry.run_now(reg, fast.id)
  r_fast_overlap.status |> should.equal(Skipped)
  r_fast_overlap.error |> should.equal(Some("queued run still pending"))

  // Deleting Slow mid-run immediately releases the slot and dispatches Fast!
  let assert Ok(Nil) = schedule_registry.delete_schedule(reg, slow.id)
  // Also unblock the orphaned Slow watcher to verify late RunFinished is ignored
  process.send(slow_gate, Nil)

  wait_until(40, fn() {
    case schedule_registry.list_runs(reg, fast.id, 10) {
      Ok(runs) ->
        list.any(runs, fn(r) { r.id == r_fast.id && r.status == Succeeded })
      _ -> False
    }
  })
  |> should.be_true
}

// ---------------------------------------------------------------------------
// 5. Persistent thread reuse, recreation when archived/missing, and Busy skip
// ---------------------------------------------------------------------------

pub fn persistent_thread_reuse_recreation_and_busy_skip_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_bot(seam)

  let received = process.new_subject()
  let titles = process.new_subject()
  let next_id = start_counter()
  // Track created persistent threads & archived flag in a tiny actor
  let assert Ok(tracker_started) =
    actor.new(#(None, False))
    |> actor.on_message(fn(state, msg) {
      let #(tid_sub, archived) = state
      case msg {
        SetThread(tid, sub, reply) -> {
          process.send(reply, Nil)
          actor.continue(#(Some(#(tid, sub)), False))
        }
        SetArchivedFlag(a, reply) -> {
          process.send(reply, Nil)
          actor.continue(#(tid_sub, a))
        }
        LookupThread(wanted, reply) -> {
          let res = case tid_sub {
            Some(#(tid, sub)) if tid == wanted -> Some(#(sub, archived))
            _ -> None
          }
          process.send(reply, res)
          actor.continue(state)
        }
      }
    })
    |> actor.start
  let tracker = tracker_started.data

  let reg_name = process.new_name("sch_persistent")
  let assert Ok(started) =
    schedule_registry.start(
      test_config(2, 5, 3600),
      seam,
      reg_name,
      schedule_registry.Hooks(
        tz_resolver: schedule.utc_resolver(),
        now_s: fn() { 1_700_000_000 },
        validate_bot: fn(_) { Ok(Nil) },
        validate_project: fn(_) { Ok(Nil) },
        create_thread: fn(_sch, title) {
          process.send(titles, title)
          let tid = "tp-" <> int.to_string(next_id())
          let sub = start_fake_thread(tid, SucceedNow, received)
          actor.call(tracker, 1000, fn(r) { SetThread(tid, sub, r) })
          Ok(#(tid, sub))
        },
        get_thread: fn(tid) {
          Ok(actor.call(tracker, 1000, fn(r) { LookupThread(tid, r) }))
        },
        archive_thread: fn(_) { Ok(Nil) },
      ),
    )
  let reg = started.data

  let assert Ok(sch) =
    schedule_registry.create_schedule(
      reg,
      ScheduleParams(
        name: "Standing Standup",
        bot_id: store_mock.fixture_bot_id,
        project_slug: None,
        prompt: "Standup update",
        trigger: Cron("0 9 * * *"),
        timezone: "UTC",
        thread_mode: Persistent,
        auto_archive_after_runs: None,
        enabled: False,
      ),
    )

  // Run 1: creates tp-1 and binds persistent_thread_id
  let assert Ok(r1) = schedule_registry.run_now(reg, sch.id)
  process.receive(titles, 1000) |> should.equal(Ok("Standing Standup"))
  wait_until(40, fn() {
    case schedule_registry.list_runs(reg, sch.id, 10) {
      Ok([r, ..]) -> r.id == r1.id && r.status == Succeeded
      _ -> False
    }
  })
  |> should.be_true
  let assert Ok(s1) = schedule_registry.get_schedule(reg, sch.id)
  s1.persistent_thread_id |> should.equal(Some("tp-1"))

  // Run 2: reuses tp-1
  let assert Ok(r2) = schedule_registry.run_now(reg, sch.id)
  wait_until(40, fn() {
    case schedule_registry.list_runs(reg, sch.id, 10) {
      Ok(runs) ->
        list.any(runs, fn(r) { r.id == r2.id && r.status == Succeeded })
      _ -> False
    }
  })
  |> should.be_true
  let assert Ok(runs2) = schedule_registry.list_runs(reg, sch.id, 10)
  let assert Ok(run2) = list.find(runs2, fn(r) { r.id == r2.id })
  run2.thread_id |> should.equal(Some("tp-1"))

  // Archive tp-1 -> Run 3 silently creates tp-2 and rebinds persistent_thread_id
  actor.call(tracker, 1000, fn(r) { SetArchivedFlag(True, r) })
  let assert Ok(r3) = schedule_registry.run_now(reg, sch.id)
  wait_until(40, fn() {
    case schedule_registry.list_runs(reg, sch.id, 10) {
      Ok(runs) ->
        list.any(runs, fn(r) { r.id == r3.id && r.status == Succeeded })
      _ -> False
    }
  })
  |> should.be_true
  let assert Ok(s3) = schedule_registry.get_schedule(reg, sch.id)
  s3.persistent_thread_id |> should.equal(Some("tp-2"))

  // Busy persistent thread -> Skipped without incrementing consecutive_failures
  let busy_sub = start_fake_thread("tp-2", RespondBusy, received)
  actor.call(tracker, 1000, fn(r) { SetThread("tp-2", busy_sub, r) })
  let assert Ok(r4) = schedule_registry.run_now(reg, sch.id)
  wait_until(40, fn() {
    case schedule_registry.list_runs(reg, sch.id, 10) {
      Ok(runs) -> list.any(runs, fn(r) { r.id == r4.id && r.status == Skipped })
      _ -> False
    }
  })
  |> should.be_true
  let assert Ok(s4) = schedule_registry.get_schedule(reg, sch.id)
  s4.consecutive_failures |> should.equal(0)
}

type TrackerMsg {
  SetThread(String, Subject(thread.Msg), Subject(Nil))
  SetArchivedFlag(Bool, Subject(Nil))
  LookupThread(String, Subject(option.Option(#(Subject(thread.Msg), Bool))))
}

// ---------------------------------------------------------------------------
// 6. Failure auto-pause, manual stop (no failure bump), & re-enable reset
// ---------------------------------------------------------------------------

pub fn consecutive_failures_auto_pause_and_reset_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_bot(seam)

  let received = process.new_subject()
  let assert Ok(mode_actor) =
    actor.new(FailNow("provider 503"))
    |> actor.on_message(fn(behavior, msg) {
      case msg {
        GetBehavior(reply) -> {
          process.send(reply, behavior)
          actor.continue(behavior)
        }
        SetBehavior(next, reply) -> {
          process.send(reply, Nil)
          actor.continue(next)
        }
      }
    })
    |> actor.start
  let mode_sub = mode_actor.data

  let reg_name = process.new_name("sch_failures")
  let assert Ok(started) =
    schedule_registry.start(
      // failure_limit = 2
      test_config(2, 2, 3600),
      seam,
      reg_name,
      schedule_registry.Hooks(
        tz_resolver: schedule.utc_resolver(),
        now_s: fn() { 1_700_000_000 },
        validate_bot: fn(_) { Ok(Nil) },
        validate_project: fn(_) { Ok(Nil) },
        create_thread: fn(_sch, _title) {
          let b = actor.call(mode_sub, 1000, GetBehavior)
          Ok(#("t-fail", start_fake_thread("t-fail", b, received)))
        },
        get_thread: fn(_) { Ok(None) },
        archive_thread: fn(_) { Ok(Nil) },
      ),
    )
  let reg = started.data

  let assert Ok(sch) =
    schedule_registry.create_schedule(
      reg,
      ScheduleParams(
        name: "Flaky Job",
        bot_id: store_mock.fixture_bot_id,
        project_slug: None,
        prompt: "ping",
        trigger: Cron("0 * * * *"),
        timezone: "UTC",
        thread_mode: PerRun,
        auto_archive_after_runs: None,
        enabled: True,
      ),
    )

  // Manual stop: marks run Failed ("stopped by user"), does NOT bump consecutive_failures
  actor.call(mode_sub, 1000, fn(r) { SetBehavior(StopNow, r) })
  let assert Ok(r_stop) = schedule_registry.run_now(reg, sch.id)
  wait_until(40, fn() {
    case schedule_registry.list_runs(reg, sch.id, 10) {
      Ok(runs) ->
        list.any(runs, fn(r) { r.id == r_stop.id && r.status == Failed })
      _ -> False
    }
  })
  |> should.be_true
  let assert Ok(after_stop) = schedule_registry.get_schedule(reg, sch.id)
  after_stop.consecutive_failures |> should.equal(0)
  after_stop.enabled |> should.be_true

  // Failure 1 -> consecutive_failures = 1, still enabled
  actor.call(mode_sub, 1000, fn(r) { SetBehavior(FailNow("provider 503"), r) })
  let assert Ok(r1) = schedule_registry.run_now(reg, sch.id)
  wait_until(40, fn() {
    case schedule_registry.list_runs(reg, sch.id, 10) {
      Ok(runs) -> list.any(runs, fn(r) { r.id == r1.id && r.status == Failed })
      _ -> False
    }
  })
  |> should.be_true
  let assert Ok(after_f1) = schedule_registry.get_schedule(reg, sch.id)
  after_f1.consecutive_failures |> should.equal(1)
  after_f1.enabled |> should.be_true

  // Failure 2 -> hits limit 2, auto-paused!
  let assert Ok(r2) = schedule_registry.run_now(reg, sch.id)
  wait_until(40, fn() {
    case schedule_registry.list_runs(reg, sch.id, 10) {
      Ok(runs) -> list.any(runs, fn(r) { r.id == r2.id && r.status == Failed })
      _ -> False
    }
  })
  |> should.be_true
  let assert Ok(after_f2) = schedule_registry.get_schedule(reg, sch.id)
  after_f2.consecutive_failures |> should.equal(2)
  after_f2.enabled |> should.be_false
  after_f2.disabled_reason
  |> should.equal(Some("paused after 2 consecutive failures"))
  after_f2.next_run_at |> should.equal(None)

  // Manual re-enable clears disabled_reason and resets consecutive_failures
  let assert Ok(reenabled) = schedule_registry.set_enabled(reg, sch.id, True)
  reenabled.enabled |> should.be_true
  reenabled.disabled_reason |> should.equal(None)
  reenabled.consecutive_failures |> should.equal(0)
  option.is_some(reenabled.next_run_at) |> should.be_true
}

type ModeMsg {
  GetBehavior(Subject(FakeBehavior))
  SetBehavior(FakeBehavior, Subject(Nil))
}

// ---------------------------------------------------------------------------
// 7. Auto-archive retention (per_run only)
// ---------------------------------------------------------------------------

pub fn per_run_auto_archive_retains_newest_n_threads_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_bot(seam)

  let archived = process.new_subject()
  let received = process.new_subject()
  let next_id = start_counter()
  let #(now_fn, set_now) = start_clock(1_700_000_000)

  let reg_name = process.new_name("sch_auto_archive")
  let assert Ok(started) =
    schedule_registry.start(
      test_config(2, 5, 3600),
      seam,
      reg_name,
      schedule_registry.Hooks(
        tz_resolver: schedule.utc_resolver(),
        now_s: now_fn,
        validate_bot: fn(_) { Ok(Nil) },
        validate_project: fn(_) { Ok(Nil) },
        create_thread: fn(sch, title) {
          let n = next_id()
          let tid = "ta-" <> int.to_string(n)
          let created_at = now_fn()
          let assert Ok(Nil) =
            seam.insert_thread(
              store.StoredSummary(
                id: tid,
                provider_id: store_mock.fixture_provider_id,
                model: "gpt-test",
                meta: thread.ThreadMeta(
                  title: title,
                  title_source: thread.AutoTitle,
                  pinned: False,
                  tags: [],
                  tags_manual: [],
                  tags_source: thread.AutoTags,
                  archived: False,
                  bot_id: Some(sch.bot_id),
                  parent_thread_id: None,
                  project_slug: None,
                  schedule_id: Some(sch.id),
                  read_only: False,
                  created_at: created_at,
                ),
                toolset: [],
                skills: [],
                workspace_root: None,
                workspaces: None,
                workspace_net: nexus_bot_net_none(),
                workspace_domains: [],
                roster: None,
                last_active_at: created_at,
                message_count: 1,
                context_window: None,
                last_context_tokens: None,
              ),
              "sys",
            )
          Ok(#(tid, start_fake_thread(tid, SucceedNow, received)))
        },
        get_thread: fn(_) { Ok(None) },
        archive_thread: fn(tid) {
          let _ = seam.archive(tid)
          process.send(archived, tid)
          Ok(Nil)
        },
      ),
    )
  let reg = started.data

  let assert Ok(sch) =
    schedule_registry.create_schedule(
      reg,
      ScheduleParams(
        name: "Retain 2",
        bot_id: store_mock.fixture_bot_id,
        project_slug: None,
        prompt: "run",
        trigger: Cron("0 * * * *"),
        timezone: "UTC",
        thread_mode: PerRun,
        auto_archive_after_runs: Some(2),
        enabled: False,
      ),
    )

  // Run 1 (t=0)
  let assert Ok(r1) = schedule_registry.run_now(reg, sch.id)
  wait_until(40, fn() {
    case schedule_registry.list_runs(reg, sch.id, 10) {
      Ok(runs) ->
        list.any(runs, fn(r) { r.id == r1.id && r.status == Succeeded })
      _ -> False
    }
  })
  |> should.be_true

  // Run 2 (t=10)
  set_now(1_700_000_010)
  let assert Ok(r2) = schedule_registry.run_now(reg, sch.id)
  wait_until(40, fn() {
    case schedule_registry.list_runs(reg, sch.id, 10) {
      Ok(runs) ->
        list.any(runs, fn(r) { r.id == r2.id && r.status == Succeeded })
      _ -> False
    }
  })
  |> should.be_true

  // Run 3 (t=20) -> oldest (ta-1) must be archived, keeping ta-3 and ta-2!
  set_now(1_700_000_020)
  let assert Ok(r3) = schedule_registry.run_now(reg, sch.id)
  wait_until(40, fn() {
    case schedule_registry.list_runs(reg, sch.id, 10) {
      Ok(runs) ->
        list.any(runs, fn(r) { r.id == r3.id && r.status == Succeeded })
      _ -> False
    }
  })
  |> should.be_true

  process.receive(archived, 1000) |> should.equal(Ok("ta-1"))
}

fn nexus_bot_net_none() {
  store_mock.fixture_bot().workspace_net
}

pub fn persistent_thread_binding_survives_mid_run_edit_and_clears_on_bot_change_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_bot(seam)
  let other_bot =
    store_mock.fixture_bot()
    |> fn(b) { nexus_bot_with_id(b, "b-other", "Other Bot") }
  let assert Ok(Nil) = seam.insert_bot(other_bot)

  let started_sub = process.new_subject()
  let received = process.new_subject()
  let reg_name = process.new_name("sch_persist_edit_race")
  let assert Ok(started) =
    schedule_registry.start(
      test_config(2, 5, 3600),
      seam,
      reg_name,
      schedule_registry.Hooks(
        tz_resolver: schedule.utc_resolver(),
        now_s: fn() { 1_700_000_000 },
        validate_bot: fn(_) { Ok(Nil) },
        validate_project: fn(_) { Ok(Nil) },
        create_thread: fn(_sch, _title) {
          Ok(#(
            "tp-edit",
            start_fake_thread("tp-edit", BlockUntil(started_sub), received),
          ))
        },
        get_thread: fn(_) { Ok(None) },
        archive_thread: fn(_) { Ok(Nil) },
      ),
    )
  let reg = started.data

  let assert Ok(sch) =
    schedule_registry.create_schedule(
      reg,
      ScheduleParams(
        name: "Standing",
        bot_id: store_mock.fixture_bot_id,
        project_slug: None,
        prompt: "ping",
        trigger: Cron("0 9 * * *"),
        timezone: "UTC",
        thread_mode: Persistent,
        auto_archive_after_runs: None,
        enabled: False,
      ),
    )

  // Start run -> worker creates tp-edit and binds it synchronously through registry
  let assert Ok(r1) = schedule_registry.run_now(reg, sch.id)
  let assert Ok(#("tp-edit", gate)) = process.receive(started_sub, 1000)

  // Edit schedule name MID-RUN -> must preserve the newly bound persistent_thread_id
  let assert Ok(edited) =
    schedule_registry.update_schedule(
      reg,
      sch.id,
      schedule.ScheduleUpdate(
        name: Some("Standing Renamed"),
        bot_id: None,
        project_slug: None,
        prompt: None,
        trigger: None,
        timezone: None,
        thread_mode: None,
        auto_archive_after_runs: None,
        enabled: None,
      ),
    )
  edited.persistent_thread_id |> should.equal(Some("tp-edit"))

  // Finish run and confirm BOTH memory and Postgres store hold tp-edit
  process.send(gate, Nil)
  wait_until(40, fn() {
    case schedule_registry.list_runs(reg, sch.id, 10) {
      Ok([r]) -> r.id == r1.id && r.status == Succeeded
      _ -> False
    }
  })
  |> should.be_true
  let assert Ok(Some(stored)) = seam.get_schedule(sch.id)
  stored.persistent_thread_id |> should.equal(Some("tp-edit"))

  // Changing bot_id clears persistent_thread_id so next run gets a fresh thread
  let assert Ok(rebound) =
    schedule_registry.update_schedule(
      reg,
      sch.id,
      schedule.ScheduleUpdate(
        name: None,
        bot_id: Some("b-other"),
        project_slug: None,
        prompt: None,
        trigger: None,
        timezone: None,
        thread_mode: None,
        auto_archive_after_runs: None,
        enabled: None,
      ),
    )
  rebound.persistent_thread_id |> should.equal(None)
  let assert Ok(Some(stored_after)) = seam.get_schedule(sch.id)
  stored_after.persistent_thread_id |> should.equal(None)
}

fn nexus_bot_with_id(b: bot.Bot, id: String, name: String) -> bot.Bot {
  bot.Bot(..b, id: id, name: name)
}

pub fn subscribe_notifies_on_mutations_runs_ticks_and_prunes_on_down_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_bot(seam)
  let #(now_s, set_now) = start_clock(1_700_000_000)
  let next_tid = start_counter()
  let received = process.new_subject()
  let reg_name = process.new_name("sch_subscribe_test")
  let assert Ok(started) =
    schedule_registry.start(
      test_config(2, 5, 3600),
      seam,
      reg_name,
      schedule_registry.Hooks(
        tz_resolver: schedule.utc_resolver(),
        now_s: now_s,
        validate_bot: fn(_) { Ok(Nil) },
        validate_project: fn(_) { Ok(Nil) },
        create_thread: fn(_sch, _title) {
          let tid = "t-sub-" <> int.to_string(next_tid())
          Ok(#(tid, start_fake_thread(tid, SucceedNow, received)))
        },
        get_thread: fn(_) { Ok(None) },
        archive_thread: fn(_) { Ok(Nil) },
      ),
    )
  let reg = started.data

  let sub = process.new_subject()
  schedule_registry.subscribe(reg, sub)
  // Duplicate subscribe does not double-register
  schedule_registry.subscribe(reg, sub)
  schedule_registry.subscriber_count(reg) |> should.equal(1)

  // Empty tick (no due schedules) does NOT notify
  schedule_registry.tick_now(reg)
  process.receive(sub, 50) |> should.equal(Error(Nil))

  // Create notifies
  let assert Ok(sch) =
    schedule_registry.create_schedule(
      reg,
      ScheduleParams(
        name: "Hourly check",
        bot_id: store_mock.fixture_bot_id,
        project_slug: None,
        prompt: "check",
        trigger: Once(1_700_000_100),
        timezone: "UTC",
        thread_mode: PerRun,
        auto_archive_after_runs: None,
        enabled: True,
      ),
    )
  process.receive(sub, 200) |> should.equal(Ok(Nil))

  // Update notifies
  let assert Ok(_) =
    schedule_registry.update_schedule(
      reg,
      sch.id,
      schedule.ScheduleUpdate(
        name: Some("Hourly check v2"),
        bot_id: None,
        project_slug: None,
        prompt: None,
        trigger: None,
        timezone: None,
        thread_mode: None,
        auto_archive_after_runs: None,
        enabled: None,
      ),
    )
  process.receive(sub, 200) |> should.equal(Ok(Nil))

  // SetEnabled notifies
  let assert Ok(_) = schedule_registry.set_enabled(reg, sch.id, False)
  process.receive(sub, 200) |> should.equal(Ok(Nil))
  let assert Ok(_) = schedule_registry.set_enabled(reg, sch.id, True)
  process.receive(sub, 200) |> should.equal(Ok(Nil))

  // Manual run_now notifies on start AND on finish
  let assert Ok(_) = schedule_registry.run_now(reg, sch.id)
  process.receive(sub, 200) |> should.equal(Ok(Nil))
  process.receive(sub, 1000) |> should.equal(Ok(Nil))

  // Scheduled tick notifies when due schedule triggers and when run finishes
  set_now(1_700_000_200)
  let _ = now_s()
  schedule_registry.tick_now(reg)
  process.receive(sub, 500) |> should.equal(Ok(Nil))
  process.receive(sub, 1000) |> should.equal(Ok(Nil))

  // Delete notifies
  let assert Ok(Nil) = schedule_registry.delete_schedule(reg, sch.id)
  process.receive(sub, 200) |> should.equal(Ok(Nil))

  // Unsubscribe stops notifications and decrements count
  schedule_registry.unsubscribe(reg, sub)
  schedule_registry.subscriber_count(reg) |> should.equal(0)
  let assert Ok(sch_after_unsub) =
    schedule_registry.create_schedule(
      reg,
      ScheduleParams(
        name: "After Unsub",
        bot_id: store_mock.fixture_bot_id,
        project_slug: None,
        prompt: "Check",
        trigger: Once(1_700_000_500),
        timezone: "UTC",
        thread_mode: PerRun,
        auto_archive_after_runs: None,
        enabled: True,
      ),
    )
  process.receive(sub, 50) |> should.equal(Error(Nil))
  let assert Ok(Nil) =
    schedule_registry.delete_schedule(reg, sch_after_unsub.id)

  // Spawned subscriber is automatically pruned when its process exits (DOWN)
  let ready = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      let ephemeral_sub = process.new_subject()
      let gate = process.new_subject()
      schedule_registry.subscribe(reg, ephemeral_sub)
      process.send(ready, gate)
      let _ = process.receive(gate, 5000)
      Nil
    })
  let assert Ok(gate) = process.receive(ready, 1000)
  wait_until(40, fn() { schedule_registry.subscriber_count(reg) == 1 })
  |> should.be_true
  process.send(gate, Nil)
  wait_until(40, fn() { schedule_registry.subscriber_count(reg) == 0 })
  |> should.be_true
}
