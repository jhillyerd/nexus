import gleam/dict
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import lustre/element
import nexus/bot
import nexus/schedule.{Cron, Failed, PerRun, Schedule, ScheduleRun, Scheduled}
import nexus/thread
import nexus/ui
import nexus/ui/page
import nexus/ui/settings as ui_settings
import nexus/ui/settings_schedules
import store_mock

pub fn parse_schedules_tab_test() {
  ui_settings.parse_tab("schedules")
  |> should.equal(Some(ui_settings.SchedulesTab))
  ui_settings.parse_tab("SCHEDULES")
  |> should.equal(Some(ui_settings.SchedulesTab))
}

pub fn schedules_view_escapes_hostile_text_test() {
  let hostile_name = "<script>alert('name')</script>"
  let hostile_prompt = "<img src=x onerror=alert('prompt')>"
  let hostile_reason = "<svg onload=alert('reason')>"
  let hostile_err = "<script>alert('err')</script>"

  let sch =
    Schedule(
      id: "sch1",
      name: hostile_name,
      bot_id: "b1",
      project_slug: None,
      prompt: hostile_prompt,
      trigger: Cron("0 9 * * *"),
      timezone: "UTC",
      thread_mode: PerRun,
      persistent_thread_id: None,
      auto_archive_after_runs: None,
      enabled: False,
      disabled_reason: Some(hostile_reason),
      consecutive_failures: 5,
      next_run_at: None,
      last_run_at: None,
      created_at: 1000,
      updated_at: 1000,
    )
  let run =
    ScheduleRun(
      id: "sr1",
      schedule_id: "sch1",
      thread_id: Some("t1"),
      trigger: Scheduled,
      status: Failed,
      scheduled_at: 1000,
      started_at: 1001,
      finished_at: Some(1005),
      error: Some(hostile_err),
    )

  let state =
    settings_schedules.State(
      ..settings_schedules.initial(),
      schedules: [sch],
      loaded: True,
      expanded_id: Some("sch1"),
      runs: dict.from_list([#("sch1", [run])]),
    )
  let html_str =
    settings_schedules.view(state, [store_mock.fixture_bot()], [], True)
    |> element.to_string

  // No unescaped hostile HTML tags anywhere
  string.contains(html_str, "<script>") |> should.be_false
  string.contains(html_str, "<img ") |> should.be_false
  string.contains(html_str, "<svg ") |> should.be_false
  // Escaped text content IS present
  string.contains(html_str, "&lt;script&gt;alert(") |> should.be_true
  string.contains(html_str, "Open thread t1") |> should.be_true
}

pub fn schedules_form_defaults_timezone_and_previews_cron_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let b = bot.Bot(..store_mock.fixture_bot(), id: "b1", name: "Ops")

  let st0 =
    settings_schedules.State(
      ..settings_schedules.initial(),
      loaded: True,
      timezones: ["America/New_York", "UTC"],
    )

  // Browser timezone respected when valid
  let #(st1, _, open_tid) =
    settings_schedules.update(
      st0,
      settings_schedules.OpenCreateForm,
      None,
      seam,
      [b],
      "America/New_York",
    )
  open_tid |> should.equal(None)
  let assert Some(form1) = st1.form
  form1.timezone |> should.equal("America/New_York")
  form1.bot_id |> should.equal("b1")

  // Stale preview result for a different expr/tz is ignored
  let #(st1_stale, _, _) =
    settings_schedules.update(
      st1,
      settings_schedules.CronPreviewLoaded(
        "*/5 * * * *",
        "America/New_York",
        Ok(["2026-05-02 00:05"]),
      ),
      None,
      seam,
      [b],
      "America/New_York",
    )
  let assert Some(form1_stale) = st1_stale.form
  form1_stale.cron_preview |> should.equal(Ok([]))

  // Matching preview result updates form
  let #(st1b, _, _) =
    settings_schedules.update(
      st1_stale,
      settings_schedules.CronPreviewLoaded(
        "0 9 * * *",
        "America/New_York",
        Ok(["2026-05-02 09:00"]),
      ),
      None,
      seam,
      [b],
      "America/New_York",
    )
  let assert Some(form1b) = st1b.form
  form1b.cron_preview |> should.equal(Ok(["2026-05-02 09:00"]))

  // Invalid cron updates preview asynchronously via CronPreviewLoaded
  let #(st2, _, _) =
    settings_schedules.update(
      st1b,
      settings_schedules.FormCronChanged("bad cron"),
      None,
      seam,
      [b],
      "America/New_York",
    )
  let #(st2b, _, _) =
    settings_schedules.update(
      st2,
      settings_schedules.CronPreviewLoaded(
        "bad cron",
        "America/New_York",
        Error("expected exactly 5 space-separated fields"),
      ),
      None,
      seam,
      [b],
      "America/New_York",
    )
  let assert Some(form2) = st2b.form
  should.be_error(form2.cron_preview)

  // Toggled(Error(_)) surfaces state.error WITHOUT closing an open form
  let #(st3, _, _) =
    settings_schedules.update(
      st2b,
      settings_schedules.Toggled(Error("toggle failed")),
      None,
      seam,
      [b],
      "America/New_York",
    )
  st3.error |> should.equal(Some("toggle failed"))
  option.is_some(st3.form) |> should.be_true

  // OpenThreadClicked emits thread id
  let #(_, _, clicked) =
    settings_schedules.update(
      st3,
      settings_schedules.OpenThreadClicked("t-42"),
      None,
      seam,
      [b],
      "UTC",
    )
  clicked |> should.equal(Some("t-42"))
}

pub fn sidebar_source_filter_matches_schedule_id_test() {
  let manual =
    thread.ThreadSummary(
      id: "t-manual",
      provider_id: "p1",
      model: "m1",
      title: "Human chat",
      title_source: thread.AutoTitle,
      pinned: False,
      tags: [],
      archived: False,
      bot_id: Some("b1"),
      project_slug: None,
      schedule_id: None,
      read_only: False,
      toolset: [],
      skills: [],
      message_count: 1,
      streaming: False,
      created_at: 1000,
      last_active_at: 1000,
      metrics: [],
    )
  let scheduled =
    thread.ThreadSummary(..manual, id: "t-sch", schedule_id: Some("sch1"))

  ui.matches_source_filter(manual, ui.FilterAllSources) |> should.be_true
  ui.matches_source_filter(scheduled, ui.FilterAllSources) |> should.be_true
  ui.matches_source_filter(manual, ui.FilterManualOnly) |> should.be_true
  ui.matches_source_filter(scheduled, ui.FilterManualOnly) |> should.be_false
  ui.matches_source_filter(manual, ui.FilterScheduledOnly) |> should.be_false
  ui.matches_source_filter(scheduled, ui.FilterScheduledOnly) |> should.be_true
}

pub fn page_shell_passes_browser_timezone_test() {
  let html_str = page.html()
  string.contains(html_str, "Intl.DateTimeFormat().resolvedOptions().timeZone")
  |> should.be_true
  string.contains(html_str, "bootUrl.searchParams.set('tz', tz)")
  |> should.be_true
}
