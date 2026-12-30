import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleeunit/should
import nexus/bot
import nexus/bot_registry
import nexus/project.{ProjectParams}
import nexus/project_registry
import nexus/schedule.{
  Ambiguous, Cron, Failed, LocalDateTime, NonExistent, Once, PerRun, Persistent,
  Running, Schedule, ScheduleRun, Scheduled, TzResolver, Unique,
}
import store_mock

// ---------------------------------------------------------------------------
// Validation & formatting
// ---------------------------------------------------------------------------

pub fn validate_name_test() {
  schedule.validate_name("  Daily Digest  ")
  |> should.equal(Ok("Daily Digest"))

  schedule.validate_name("   ")
  |> should.equal(Error(schedule.InvalidName))

  let max_ok = repeat("a", 120)
  schedule.validate_name(max_ok) |> should.equal(Ok(max_ok))

  let too_long = repeat("a", 121)
  schedule.validate_name(too_long) |> should.equal(Error(schedule.InvalidName))
}

pub fn validate_prompt_and_limits_test() {
  schedule.validate_prompt("  Check CI  ") |> should.equal(Ok("Check CI"))
  schedule.validate_prompt(" \n\t ")
  |> should.equal(Error(schedule.InvalidPrompt))

  schedule.validate_auto_archive(None) |> should.equal(Ok(None))
  schedule.validate_auto_archive(Some(1)) |> should.equal(Ok(Some(1)))
  schedule.validate_auto_archive(Some(0))
  |> should.equal(Error(schedule.InvalidAutoArchive))
  schedule.validate_auto_archive(Some(-3))
  |> should.equal(Error(schedule.InvalidAutoArchive))

  schedule.validate_once_future(1001, 1000) |> should.equal(Ok(1001))
  schedule.validate_once_future(1000, 1000)
  |> should.equal(Error(schedule.InvalidRunAt))
  schedule.validate_once_future(999, 1000)
  |> should.equal(Error(schedule.InvalidRunAt))
}

pub fn format_per_run_title_test() {
  let dt =
    LocalDateTime(year: 2026, month: 3, day: 8, hour: 9, minute: 5, dow: 0)
  schedule.format_per_run_title("Morning Brief", dt)
  |> should.equal("Morning Brief — 2026-03-08 09:05")
}

pub fn bot_reserves_schedule_name_test() {
  bot.validate_name("system") |> should.equal(Error(bot.ReservedName))
  bot.validate_name("schedule") |> should.equal(Error(bot.ReservedName))
  bot.validate_name("  schedule  ") |> should.equal(Error(bot.ReservedName))
  bot.validate_name("scheduler") |> should.equal(Ok("scheduler"))
}

// ---------------------------------------------------------------------------
// Cron parsing & matching
// ---------------------------------------------------------------------------

pub fn parse_cron_features_test() {
  let assert Ok(spec) = schedule.parse_cron("*/15 9-17 1,15 JAN-MAR mon-fri")
  spec.minutes |> should.equal([0, 15, 30, 45])
  spec.hours |> should.equal([9, 10, 11, 12, 13, 14, 15, 16, 17])
  spec.doms |> should.equal([1, 15])
  spec.months |> should.equal([1, 2, 3])
  spec.dows |> should.equal([1, 2, 3, 4, 5])
  spec.dom_restricted |> should.be_true
  spec.dow_restricted |> should.be_true

  // Sunday as both 0 and 7, plus stepped range
  let assert Ok(sun) = schedule.parse_cron("0 0 * * 5-7")
  sun.dows |> should.equal([0, 5, 6])
  sun.dom_restricted |> should.be_false
  sun.dow_restricted |> should.be_true

  let assert Ok(step_range) = schedule.parse_cron("1-10/3 5/10 * * sun")
  step_range.minutes |> should.equal([1, 4, 7, 10])
  step_range.hours |> should.equal([5, 15])
  step_range.dows |> should.equal([0])
}

pub fn parse_cron_rejects_invalid_test() {
  schedule.parse_cron("* * * *") |> should.be_error
  schedule.parse_cron("* * * * * *") |> should.be_error
  schedule.parse_cron("60 * * * *") |> should.be_error
  schedule.parse_cron("* 24 * * *") |> should.be_error
  schedule.parse_cron("* * 0 * *") |> should.be_error
  schedule.parse_cron("* * 32 * *") |> should.be_error
  schedule.parse_cron("* * * 13 *") |> should.be_error
  schedule.parse_cron("* * * * 8") |> should.be_error
  schedule.parse_cron("*/0 * * * *") |> should.be_error
  schedule.parse_cron("10-5 * * * *") |> should.be_error
  schedule.parse_cron("* * * FOO *") |> should.be_error
}

pub fn matches_local_dom_dow_or_rule_test() {
  // Both DOM=15 and DOW=MON(1) restricted -> matches if EITHER matches
  let assert Ok(both) = schedule.parse_cron("0 9 15 * MON")
  // 2026-06-15 is Monday (matches both)
  schedule.matches_local(both, LocalDateTime(2026, 6, 15, 9, 0, 1))
  |> should.be_true
  // 2026-06-16 is Tuesday, not 15th (matches neither)
  schedule.matches_local(both, LocalDateTime(2026, 6, 16, 9, 0, 2))
  |> should.be_false
  // 2026-06-08 is Monday, not 15th (matches DOW)
  schedule.matches_local(both, LocalDateTime(2026, 6, 8, 9, 0, 1))
  |> should.be_true
  // 2026-07-15 is Wednesday (matches DOM)
  schedule.matches_local(both, LocalDateTime(2026, 7, 15, 9, 0, 3))
  |> should.be_true

  // Only DOM restricted -> DOW is ignored
  let assert Ok(dom_only) = schedule.parse_cron("0 9 15 * *")
  schedule.matches_local(dom_only, LocalDateTime(2026, 7, 15, 9, 0, 3))
  |> should.be_true
  schedule.matches_local(dom_only, LocalDateTime(2026, 7, 16, 9, 0, 4))
  |> should.be_false

  // Vixie stepped wildcards: `*/1` and `*/2` are wildcard-based, so they
  // INTERSECT with DOW rather than ORing.
  let assert Ok(step1_mon) = schedule.parse_cron("0 9 */1 * MON")
  schedule.matches_local(step1_mon, LocalDateTime(2026, 6, 8, 9, 0, 1))
  |> should.be_true
  schedule.matches_local(step1_mon, LocalDateTime(2026, 6, 9, 9, 0, 2))
  |> should.be_false

  let assert Ok(step2_mon) = schedule.parse_cron("0 9 */2 * MON")
  // 2026-06-15 is odd day (15) AND Monday -> matches
  schedule.matches_local(step2_mon, LocalDateTime(2026, 6, 15, 9, 0, 1))
  |> should.be_true
  // 2026-06-08 is even day (8) AND Monday -> does not match */2
  schedule.matches_local(step2_mon, LocalDateTime(2026, 6, 8, 9, 0, 1))
  |> should.be_false
  // 2026-06-17 is odd day (17) AND Wednesday -> does not match MON
  schedule.matches_local(step2_mon, LocalDateTime(2026, 6, 17, 9, 0, 3))
  |> should.be_false
}

// ---------------------------------------------------------------------------
// Next-fire calculation (UTC & DST transitions)
// ---------------------------------------------------------------------------

pub fn next_fire_utc_and_leap_year_test() {
  let utc = schedule.utc_resolver()

  // Every 15 minutes
  let assert Ok(spec) = schedule.parse_cron("*/15 * * * *")
  let base = schedule.utc_to_epoch(2026, 5, 1, 10, 0)
  let assert Ok(fires) = schedule.next_fires(spec, base, "UTC", 3, utc)
  fires
  |> should.equal([
    schedule.utc_to_epoch(2026, 5, 1, 10, 15),
    schedule.utc_to_epoch(2026, 5, 1, 10, 30),
    schedule.utc_to_epoch(2026, 5, 1, 10, 45),
  ])

  // Leap year Feb 29 (2026 -> 2028)
  let assert Ok(leap) = schedule.parse_cron("30 8 29 2 *")
  let after_2026 = schedule.utc_to_epoch(2026, 3, 1, 0, 0)
  let assert Ok(next_leap) = schedule.next_fire(leap, after_2026, "UTC", utc)
  next_leap |> should.equal(schedule.utc_to_epoch(2028, 2, 29, 8, 30))

  // Impossible date (Feb 31) returns Error
  let assert Ok(impossible) = schedule.parse_cron("0 0 31 2 *")
  schedule.next_fire(impossible, after_2026, "UTC", utc) |> should.be_error
}

pub fn next_fire_dst_spring_forward_skips_gap_test() {
  // Fake America/New_York spring-forward on 2026-03-08:
  // EST (UTC-5) until 07:00 UTC (= 02:00 local -> jumps to 03:00 EDT = UTC-4).
  // So 2026-03-08 02:30 local does NOT exist!
  let spring_transition_utc = schedule.utc_to_epoch(2026, 3, 8, 7, 0)
  let resolver =
    TzResolver(
      local_parts: fn(epoch_s, _tz) {
        let offset = case epoch_s < spring_transition_utc {
          True -> -5 * 3600
          False -> -4 * 3600
        }
        Ok(schedule.epoch_to_utc(epoch_s + offset))
      },
      resolve_local: fn(y, m, d, h, min, _tz) {
        case y == 2026 && m == 3 && d == 8 && h == 2 {
          True -> Ok(NonExistent)
          False -> {
            let approx_est = schedule.utc_to_epoch(y, m, d, h, min) + 5 * 3600
            let offset = case approx_est < spring_transition_utc {
              True -> -5 * 3600
              False -> -4 * 3600
            }
            Ok(Unique(schedule.utc_to_epoch(y, m, d, h, min) - offset))
          }
        }
      },
    )

  let assert Ok(spec) = schedule.parse_cron("30 2 * * *")
  // 2026-03-08 01:00 EST (= 06:00 UTC)
  let after = schedule.utc_to_epoch(2026, 3, 8, 6, 0)
  let assert Ok(next) =
    schedule.next_fire(spec, after, "America/New_York", resolver)
  // 2026-03-08 02:30 skipped; fires on 2026-03-09 02:30 EDT (= 06:30 UTC)
  next |> should.equal(schedule.utc_to_epoch(2026, 3, 9, 6, 30))
}

pub fn next_fire_dst_fall_back_fires_once_on_first_occurrence_test() {
  // Fake America/New_York fall-back on 2026-11-01:
  // EDT (UTC-4) until 06:00 UTC (= 02:00 EDT -> falls back to 01:00 EST = UTC-5).
  // So 2026-11-01 01:30 occurs TWICE:
  //   first  = 05:30 UTC (EDT)
  //   second = 06:30 UTC (EST)
  let fall_transition_utc = schedule.utc_to_epoch(2026, 11, 1, 6, 0)
  let first_0130 = schedule.utc_to_epoch(2026, 11, 1, 5, 30)
  let second_0130 = schedule.utc_to_epoch(2026, 11, 1, 6, 30)
  let resolver =
    TzResolver(
      local_parts: fn(epoch_s, _tz) {
        let offset = case epoch_s < fall_transition_utc {
          True -> -4 * 3600
          False -> -5 * 3600
        }
        Ok(schedule.epoch_to_utc(epoch_s + offset))
      },
      resolve_local: fn(y, m, d, h, min, _tz) {
        case y == 2026 && m == 11 && d == 1 && h == 1 {
          True -> {
            let first = schedule.utc_to_epoch(y, m, d, h, min) + 4 * 3600
            let second = schedule.utc_to_epoch(y, m, d, h, min) + 5 * 3600
            Ok(Ambiguous(first, second))
          }
          False -> {
            let approx_edt = schedule.utc_to_epoch(y, m, d, h, min) + 4 * 3600
            let offset = case approx_edt < fall_transition_utc {
              True -> -4 * 3600
              False -> -5 * 3600
            }
            Ok(Unique(schedule.utc_to_epoch(y, m, d, h, min) - offset))
          }
        }
      },
    )

  let assert Ok(spec) = schedule.parse_cron("30 1 * * *")
  // Before the fold (2026-11-01 00:30 EDT = 04:30 UTC) -> fires on FIRST occurrence
  let before_fold = schedule.utc_to_epoch(2026, 11, 1, 4, 30)
  let assert Ok(first_fire) =
    schedule.next_fire(spec, before_fold, "America/New_York", resolver)
  first_fire |> should.equal(first_0130)

  // Right after the first occurrence -> must NOT fire on second_0130!
  // Must advance to 2026-11-02 01:30 EST (= 06:30 UTC on Nov 2).
  let assert Ok(next_after_first) =
    schedule.next_fire(spec, first_0130, "America/New_York", resolver)
  next_after_first |> should.not_equal(second_0130)
  next_after_first |> should.equal(schedule.utc_to_epoch(2026, 11, 2, 6, 30))
}

// ---------------------------------------------------------------------------
// Store mock round-trips & bot/project deletion guards
// ---------------------------------------------------------------------------

pub fn store_mock_schedule_roundtrip_and_reconcile_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_bot(seam)

  let sch =
    Schedule(
      id: "sch1",
      name: "Hourly Check",
      bot_id: store_mock.fixture_bot_id,
      project_slug: None,
      prompt: "Check status",
      trigger: Cron("0 * * * *"),
      timezone: "UTC",
      thread_mode: PerRun,
      persistent_thread_id: None,
      auto_archive_after_runs: Some(5),
      enabled: True,
      disabled_reason: None,
      consecutive_failures: 1,
      next_run_at: Some(2000),
      last_run_at: None,
      created_at: 1000,
      updated_at: 1000,
    )
  let assert Ok(True) = seam.insert_schedule(sch)
  let assert Ok(Some(loaded)) = seam.get_schedule("sch1")
  loaded |> should.equal(sch)

  // Claim a running run, then reconcile stale runs at failure_limit = 2
  let run =
    ScheduleRun(
      id: "sr1",
      schedule_id: "sch1",
      thread_id: None,
      trigger: Scheduled,
      status: Running,
      scheduled_at: 2000,
      started_at: 2001,
      finished_at: None,
      error: None,
    )
  let assert Ok(Nil) = seam.claim_schedule_run(None, run)
  let assert Ok(1) = seam.reconcile_stale_schedule_runs(2500, 2)

  // Run marked failed; schedule consecutive_failures 1 + 1 = 2 -> auto-paused
  let assert Ok([reconciled_run]) = seam.list_schedule_runs("sch1", 10)
  reconciled_run.status |> should.equal(Failed)
  reconciled_run.error |> should.equal(Some("interrupted by server restart"))
  reconciled_run.finished_at |> should.equal(Some(2500))

  let assert Ok(Some(paused)) = seam.get_schedule("sch1")
  paused.enabled |> should.be_false
  paused.consecutive_failures |> should.equal(2)
  paused.next_run_at |> should.equal(None)
  paused.disabled_reason
  |> should.equal(Some("paused after 2 consecutive failures"))

  // Deleting schedule cascades runs
  let assert Ok(True) = seam.delete_schedule("sch1")
  let assert Ok([]) = seam.list_schedule_runs("sch1", 10)
}

pub fn bot_and_project_delete_refused_when_referenced_by_schedule_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)

  let bots_name = process.new_name("sch_guard_bots")
  let assert Ok(started_bots) =
    bot_registry.start(
      seam,
      bots_name,
      fn(xs) { Ok(xs) },
      fn(xs) { Ok(xs) },
      fn() { bot_registry.ToolCatalog([]) },
    )
  let bots = started_bots.data

  let projects_name = process.new_name("sch_guard_projects")
  let assert Ok(started_projects) =
    project_registry.start(seam, projects_name, fn(_, _) { Ok([]) })
  let projects = started_projects.data

  let assert Ok(created_bot) =
    bot_registry.create_bot(
      bots,
      bot.BotParams(
        name: "Ops Bot",
        description: "",
        provider_id: store_mock.fixture_provider_id,
        model: "gpt-test",
        system_prompt: None,
        tools: None,
        mcp_servers: [],
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )
  let assert Ok(_) =
    project_registry.create_project(
      projects,
      ProjectParams(slug: "infra", name: "Infra", brief: ""),
    )

  // Insert a DISABLED schedule referencing both bot and project — guards must
  // still refuse deletion regardless of enabled state.
  let sch =
    Schedule(
      id: "sch-guard",
      name: "Nightly Backup",
      bot_id: created_bot.id,
      project_slug: Some("infra"),
      prompt: "Verify backups",
      trigger: Once(9_999_999_999),
      timezone: "UTC",
      thread_mode: Persistent,
      persistent_thread_id: None,
      auto_archive_after_runs: None,
      enabled: False,
      disabled_reason: None,
      consecutive_failures: 0,
      next_run_at: None,
      last_run_at: None,
      created_at: 1000,
      updated_at: 1000,
    )
  let assert Ok(True) = seam.insert_schedule(sch)

  bot_registry.delete_bot(bots, created_bot.id)
  |> should.equal(Error(bot_registry.ReferencedBySchedules(["Nightly Backup"])))

  project_registry.delete_project(projects, "infra")
  |> should.equal(
    Error(project_registry.ReferencedBySchedules(["Nightly Backup"])),
  )

  // Once the schedule is deleted, both deletes succeed.
  let assert Ok(True) = seam.delete_schedule("sch-guard")
  let assert Ok(Nil) = bot_registry.delete_bot(bots, created_bot.id)
  let assert Ok(_) = project_registry.delete_project(projects, "infra")

  // Creating a schedule referencing a soft-deleted project returns Ok(False).
  store_mock.ensure_fixture_bot(seam)
  let assert Ok(False) =
    seam.insert_schedule(
      Schedule(..sch, id: "sch-deleted-proj", bot_id: store_mock.fixture_bot_id),
    )
  Nil
}

fn repeat(s: String, n: Int) -> String {
  list.repeat(s, n) |> list.fold("", fn(acc, x) { acc <> x })
}
