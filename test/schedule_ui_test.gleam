import gleam/dict
import gleam/dynamic
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/string
import gleeunit/should
import lustre/effect
import lustre/element
import nexus/auth
import nexus/bot
import nexus/schedule.{
  type Schedule, Cron, Failed, Missed, Once, PerRun, Running, Schedule,
  ScheduleRun, Scheduled, Skipped, Succeeded,
}
import nexus/schedule_registry
import nexus/store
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
      runs: dict.from_list([#("sch1", settings_schedules.RunsOk([run]))]),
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
      True,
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
      True,
    )
  let assert Some(form1_stale) = st1_stale.form
  form1_stale.cron_preview |> should.equal(settings_schedules.PreviewLoading)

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
      True,
    )
  let assert Some(form1b) = st1b.form
  form1b.cron_preview
  |> should.equal(settings_schedules.PreviewOk(["2026-05-02 09:00"]))

  // Invalid cron updates preview asynchronously via CronPreviewLoaded
  let #(st2, _, _) =
    settings_schedules.update(
      st1b,
      settings_schedules.FormCronChanged("bad cron"),
      None,
      seam,
      [b],
      "America/New_York",
      True,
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
      True,
    )
  let assert Some(form2) = st2b.form
  form2.cron_preview
  |> should.equal(settings_schedules.PreviewError(
    "expected exactly 5 space-separated fields",
  ))

  // Toggled(Error(_)) matching armed pending op surfaces state.error WITHOUT closing an open form
  let st2b_armed =
    settings_schedules.State(
      ..st2b,
      pending_ops: dict.from_list([
        #(settings_schedules.TogglingSchedule("sch1"), 1),
      ]),
      pending_op_gen: 1,
    )
  let #(st3, _, _) =
    settings_schedules.update(
      st2b_armed,
      settings_schedules.Toggled(1, "sch1", Error("toggle failed")),
      None,
      seam,
      [b],
      "America/New_York",
      True,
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
      True,
    )
  clicked |> should.equal(Some("t-42"))
}

fn fixture_schedule(id: String, name: String) -> Schedule {
  Schedule(
    id: id,
    name: name,
    bot_id: "b1",
    project_slug: None,
    prompt: "Run daily check",
    trigger: Cron("0 9 * * *"),
    timezone: "UTC",
    thread_mode: PerRun,
    persistent_thread_id: None,
    auto_archive_after_runs: None,
    enabled: True,
    disabled_reason: None,
    consecutive_failures: 0,
    next_run_at: Some(2000),
    last_run_at: Some(1000),
    created_at: 1000,
    updated_at: 1000,
  )
}

fn test_admin_principal() -> auth.Principal {
  auth.Principal(
    account_id: Some("acct_test_admin"),
    username: "admin",
    role: auth.Admin,
    method: auth.SessionCookie("sess_test"),
  )
}

fn render_settings(state: ui_settings.State, bots: List(bot.Bot)) -> String {
  ui_settings.view(
    state,
    test_admin_principal(),
    [],
    bots,
    [],
    [],
    [],
    [],
    [],
    [],
    ui_settings.Loaded,
    ui_settings.Loaded,
    ui_settings.Loaded,
    ui_settings.Loaded,
    ui_settings.Loaded,
    ui_settings.Loaded,
    ui_settings.Loaded,
    ui_settings.Loaded,
    None,
  )
  |> element.to_string
}

pub fn schedules_editor_shell_and_dirty_discard_banner_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let b = bot.Bot(..store_mock.fixture_bot(), id: "b1", name: "Ops")

  let st0 =
    settings_schedules.State(..settings_schedules.initial(), loaded: True)
  let #(st1, _, _) =
    settings_schedules.update(
      st0,
      settings_schedules.OpenCreateForm,
      None,
      seam,
      [b],
      "UTC",
      True,
    )
  let #(st2, _, _) =
    settings_schedules.update(
      st1,
      settings_schedules.FormNameChanged("Morning digest"),
      None,
      seam,
      [b],
      "UTC",
      True,
    )
  settings_schedules.is_dirty(st2) |> should.be_true

  let settings_state =
    ui_settings.State(
      ..ui_settings.init(),
      tab: ui_settings.SchedulesTab,
      schedules: st2,
      dialog_dirty: True,
      discard_pending: Some(ui_settings.DiscardSwitchTab(ui_settings.BotsTab)),
    )
  let html_str = render_settings(settings_state, [b])

  // Renders inside settings_editor_shell with autofocus, sticky summary, and discard strip
  string.contains(html_str, "data-settings-editor=\"true\"") |> should.be_true
  string.contains(html_str, "data-editor-autofocus") |> should.be_true
  string.contains(html_str, "Back to Schedules") |> should.be_true
  string.contains(html_str, "cron · 0 9 * * * · UTC · per_run")
  |> should.be_true
  string.contains(html_str, "class=\"discard-confirm\"") |> should.be_true
  string.contains(html_str, "Discard changes?") |> should.be_true
  string.contains(html_str, "Keep editing") |> should.be_true

  // Switching trigger kind to once updates sticky footer summary
  let #(st3, _, _) =
    settings_schedules.update(
      st2,
      settings_schedules.FormTriggerKindChanged("once"),
      None,
      seam,
      [b],
      "UTC",
      True,
    )
  let #(st4, _, _) =
    settings_schedules.update(
      st3,
      settings_schedules.FormRunAtChanged("2027-01-15T08:30"),
      None,
      seam,
      [b],
      "UTC",
      True,
    )
  let assert Some(form4) = st4.form
  let #(summary, compact) = settings_schedules.form_summary(form4)
  summary |> should.equal("once · 2027-01-15T08:30 · UTC · per_run")
  compact |> should.equal("once · UTC")
}

pub fn schedules_per_field_validation_and_server_error_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)

  // Open form with no bots, empty name/prompt, invalid cron, invalid auto-archive
  let st0 =
    settings_schedules.State(..settings_schedules.initial(), loaded: True)
  let #(st1, _, _) =
    settings_schedules.update(
      st0,
      settings_schedules.OpenCreateForm,
      None,
      seam,
      [],
      "UTC",
      True,
    )
  let #(st2, _, _) =
    settings_schedules.update(
      st1,
      settings_schedules.FormCronChanged("not a cron"),
      None,
      seam,
      [],
      "UTC",
      True,
    )
  let #(st3, _, _) =
    settings_schedules.update(
      st2,
      settings_schedules.FormAutoArchiveChanged("0"),
      None,
      seam,
      [],
      "UTC",
      True,
    )
  let #(st4, eff4, _) =
    settings_schedules.update(
      st3,
      settings_schedules.FormSubmitted,
      None,
      seam,
      [],
      "UTC",
      True,
    )
  eff4 |> should.equal(effect.none())
  let assert Some(form4) = st4.form
  dict.has_key(form4.field_errors, settings_schedules.NameField)
  |> should.be_true
  dict.has_key(form4.field_errors, settings_schedules.BotField)
  |> should.be_true
  dict.has_key(form4.field_errors, settings_schedules.PromptField)
  |> should.be_true
  dict.has_key(form4.field_errors, settings_schedules.CronField)
  |> should.be_true
  dict.has_key(form4.field_errors, settings_schedules.AutoArchiveField)
  |> should.be_true

  let html_str =
    render_settings(
      ui_settings.State(
        ..ui_settings.init(),
        tab: ui_settings.SchedulesTab,
        schedules: st4,
      ),
      [],
    )
  // No native HTML required popup; uses aria-required + per-field aria-invalid/describedby
  string.contains(html_str, " required=") |> should.be_false
  string.contains(html_str, " required>") |> should.be_false
  string.contains(html_str, "aria-required=\"true\"") |> should.be_true
  string.contains(html_str, "aria-invalid=\"true\"") |> should.be_true
  string.contains(html_str, "aria-describedby=\"schedule-name-err\"")
  |> should.be_true
  string.contains(html_str, "aria-describedby=\"schedule-bot-err\"")
  |> should.be_true
  string.contains(html_str, "aria-describedby=\"schedule-prompt-err\"")
  |> should.be_true
  string.contains(html_str, "aria-describedby=\"schedule-cron-err\"")
  |> should.be_true
  string.contains(html_str, "aria-describedby=\"schedule-auto-archive-err\"")
  |> should.be_true
  string.contains(html_str, "field-error") |> should.be_true

  // Editing Name clears only NameField error
  let #(st5, _, _) =
    settings_schedules.update(
      st4,
      settings_schedules.FormNameChanged("Digest"),
      None,
      seam,
      [],
      "UTC",
      True,
    )
  let assert Some(form5) = st5.form
  dict.has_key(form5.field_errors, settings_schedules.NameField)
  |> should.be_false
  dict.has_key(form5.field_errors, settings_schedules.PromptField)
  |> should.be_true

  // Non-field server error (including words containing "bot" like "rebooting")
  // renders top-level form-error banner rather than attaching to BotField
  let st5_saving =
    settings_schedules.State(
      ..st5,
      pending_ops: dict.from_list([#(settings_schedules.SavingSchedule, 1)]),
      pending_op_gen: 1,
    )
  let #(st6, _, _) =
    settings_schedules.update(
      st5_saving,
      settings_schedules.Saved(1, Error("database rebooting")),
      None,
      seam,
      [],
      "UTC",
      True,
    )
  let assert Some(form6) = st6.form
  form6.form_error |> should.equal(Some("database rebooting"))
  {
    dict.get(form6.field_errors, settings_schedules.BotField)
    == Ok("database rebooting")
  }
  |> should.be_false
  let html6 =
    render_settings(
      ui_settings.State(
        ..ui_settings.init(),
        tab: ui_settings.SchedulesTab,
        schedules: st6,
      ),
      [],
    )
  string.contains(html6, "class=\"form-error\"") |> should.be_true
  string.contains(html6, "database rebooting") |> should.be_true

  // Whole-token "bot" error still attaches to BotField
  let st6_saving =
    settings_schedules.State(
      ..st6,
      pending_ops: dict.from_list([#(settings_schedules.SavingSchedule, 2)]),
      pending_op_gen: 2,
    )
  let #(st7, _, _) =
    settings_schedules.update(
      st6_saving,
      settings_schedules.Saved(2, Error("bot not found")),
      None,
      seam,
      [],
      "UTC",
      True,
    )
  let assert Some(form7) = st7.form
  dict.get(form7.field_errors, settings_schedules.BotField)
  |> should.equal(Ok("bot not found"))

  // Late stale Saved reply after timeout does not close editor or wipe newer edits
  let #(st8, _, _) =
    settings_schedules.update(
      st7,
      settings_schedules.Saved(1, Ok(fixture_schedule("sch-late", "Late"))),
      None,
      seam,
      [],
      "UTC",
      True,
    )
  option.is_some(st8.form) |> should.be_true
}

pub fn schedules_banners_and_load_failure_retry_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let b = bot.Bot(..store_mock.fixture_bot(), id: "b1", name: "Ops")
  let sch = fixture_schedule("sch1", "Daily check")

  // Initial load failure renders Retry in panel and in #settings-alert
  let #(st_err, _, _) =
    settings_schedules.update(
      settings_schedules.initial(),
      settings_schedules.Loaded(Error("db down")),
      None,
      seam,
      [b],
      "UTC",
      True,
    )
  let panel_html =
    settings_schedules.view(st_err, [b], [], True) |> element.to_string
  string.contains(panel_html, "id=\"retry-schedules-load\"") |> should.be_true
  string.contains(panel_html, "Schedules could not be loaded.")
  |> should.be_true
  string.contains(panel_html, "class=\"note") |> should.be_false

  let settings_err_html =
    render_settings(
      ui_settings.State(
        ..ui_settings.init(),
        tab: ui_settings.SchedulesTab,
        schedules: st_err,
      ),
      [b],
    )
  string.contains(settings_err_html, "id=\"settings-alert\"") |> should.be_true
  string.contains(settings_err_html, "Could not load schedules: db down")
  |> should.be_true
  string.contains(settings_err_html, "id=\"settings-alert-retry\"")
  |> should.be_true

  // Refresh failure on non-empty list keeps cards visible with stale-refresh Retry strip
  let st_populated =
    settings_schedules.State(
      ..settings_schedules.initial(),
      schedules: [sch],
      loaded: True,
    )
  let #(st_stale, _, _) =
    settings_schedules.update(
      st_populated,
      settings_schedules.Loaded(Error("timeout")),
      None,
      seam,
      [b],
      "UTC",
      True,
    )
  let stale_html =
    settings_schedules.view(st_stale, [b], [], True) |> element.to_string
  string.contains(stale_html, "Daily check") |> should.be_true
  string.contains(
    stale_html,
    "The last refresh failed — showing the last known list.",
  )
  |> should.be_true
  string.contains(stale_html, "id=\"retry-schedules-load\"") |> should.be_true

  // Status notices route through always-mounted #settings-status, not inline .note
  let st_status =
    settings_schedules.State(
      ..st_populated,
      status: Some("Saved schedule \"Daily check\"."),
    )
  let status_panel_html =
    settings_schedules.view(st_status, [b], [], True) |> element.to_string
  string.contains(status_panel_html, "class=\"note") |> should.be_false
  let status_settings_html =
    render_settings(
      ui_settings.State(
        ..ui_settings.init(),
        tab: ui_settings.SchedulesTab,
        schedules: st_status,
      ),
      [b],
    )
  string.contains(status_settings_html, "id=\"settings-status\"")
  |> should.be_true
  string.contains(status_settings_html, "Saved schedule") |> should.be_true
}

pub fn schedules_per_action_pending_watchdog_and_live_runs_refresh_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let b = bot.Bot(..store_mock.fixture_bot(), id: "b1", name: "Ops")
  let sch1 = fixture_schedule("sch1", "First job")
  let sch2 = fixture_schedule("sch2", "Second job")

  // Per-action pending tracks concurrent rows independently without hiding other rows
  let st_toggling =
    settings_schedules.State(
      ..settings_schedules.initial(),
      schedules: [sch1, sch2],
      loaded: True,
      pending_ops: dict.from_list([
        #(settings_schedules.TogglingSchedule("sch1"), 3),
        #(settings_schedules.TriggeringSchedule("sch2"), 4),
      ]),
      pending_op_gen: 4,
    )
  let html_toggling =
    settings_schedules.view(st_toggling, [b], [], True) |> element.to_string
  string.contains(html_toggling, "Updating…") |> should.be_true
  string.contains(html_toggling, "Running…") |> should.be_true
  string.contains(html_toggling, "aria-busy=\"true\"") |> should.be_true
  // Second schedule still has an enabled Disable button while triggering
  string.contains(html_toggling, ">Disable</button>") |> should.be_true

  // Stale watchdog gen is ignored; matching gen clears only that op with retryable error
  let #(st_stale_wd, _, _) =
    settings_schedules.update(
      st_toggling,
      settings_schedules.PendingOpTimedOut(
        settings_schedules.TogglingSchedule("sch1"),
        2,
      ),
      None,
      seam,
      [b],
      "UTC",
      True,
    )
  dict.has_key(
    st_stale_wd.pending_ops,
    settings_schedules.TogglingSchedule("sch1"),
  )
  |> should.be_true
  let #(st_timed_out, _, _) =
    settings_schedules.update(
      st_toggling,
      settings_schedules.PendingOpTimedOut(
        settings_schedules.TogglingSchedule("sch1"),
        3,
      ),
      None,
      seam,
      [b],
      "UTC",
      True,
    )
  dict.has_key(
    st_timed_out.pending_ops,
    settings_schedules.TogglingSchedule("sch1"),
  )
  |> should.be_false
  dict.has_key(
    st_timed_out.pending_ops,
    settings_schedules.TriggeringSchedule("sch2"),
  )
  |> should.be_true
  st_timed_out.error
  |> should.equal(Some("Operation timed out — please retry."))

  // RegistryChanged is gated on tab_active: off-tab is a no-op
  let st_base =
    settings_schedules.State(
      ..settings_schedules.initial(),
      schedules: [sch1],
      loaded: True,
    )
  let dummy_reg = process.new_subject()
  let #(st_off_tab, eff_off_tab, _) =
    settings_schedules.update(
      st_base,
      settings_schedules.RegistryChanged,
      Some(dummy_reg),
      seam,
      [b],
      "UTC",
      False,
    )
  st_off_tab |> should.equal(st_base)
  eff_off_tab |> should.equal(effect.none())

  // On-tab RegistryChanged reloads schedules (and runs when expanded_id is open)
  let assert Ok(reg_started) =
    actor.new(Nil)
    |> actor.on_message(fn(st, msg) {
      case msg {
        schedule_registry.List(reply) -> {
          process.send(reply, Ok([sch1]))
          actor.continue(st)
        }
        schedule_registry.ListTimezones(reply) -> {
          process.send(reply, ["UTC"])
          actor.continue(st)
        }
        schedule_registry.ActiveScheduleIds(reply) -> {
          process.send(reply, [])
          actor.continue(st)
        }
        schedule_registry.ListRuns(_id, _limit, reply) -> {
          process.send(reply, Ok([]))
          actor.continue(st)
        }
        _ -> actor.continue(st)
      }
    })
    |> actor.start
  let reg = reg_started.data
  let run_eff_and_collect = fn(eff) {
    let inbox = process.new_subject()
    effect.perform(
      eff,
      fn(m) { process.send(inbox, m) },
      fn(_, _) { Nil },
      fn(_) { Nil },
      fn() { dynamic.nil() },
      fn(_, _) { Nil },
      fn(_, _) { Nil },
      fn(_) { Nil },
    )
    inbox
  }

  let #(_st_on_tab, eff_on_tab, _) =
    settings_schedules.update(
      st_base,
      settings_schedules.RegistryChanged,
      Some(reg),
      seam,
      [b],
      "UTC",
      True,
    )
  let on_tab_inbox = run_eff_and_collect(eff_on_tab)
  let assert Ok(settings_schedules.Loaded(Ok(_))) =
    process.receive(on_tab_inbox, 500)
  process.receive(on_tab_inbox, 50) |> should.equal(Error(Nil))

  let st_expanded =
    settings_schedules.State(..st_base, expanded_id: Some("sch1"))
  let #(_st_exp_changed, eff_exp_changed, _) =
    settings_schedules.update(
      st_expanded,
      settings_schedules.RegistryChanged,
      Some(reg),
      seam,
      [b],
      "UTC",
      True,
    )
  let exp_inbox = run_eff_and_collect(eff_exp_changed)
  let assert Ok(m1) = process.receive(exp_inbox, 500)
  let assert Ok(m2) = process.receive(exp_inbox, 500)
  let saw_loaded = case m1, m2 {
    settings_schedules.Loaded(Ok(_)), _ | _, settings_schedules.Loaded(Ok(_)) ->
      True
    _, _ -> False
  }
  let saw_runs = case m1, m2 {
    settings_schedules.RunsLoaded("sch1", Ok(_)), _
    | _, settings_schedules.RunsLoaded("sch1", Ok(_))
    -> True
    _, _ -> False
  }
  saw_loaded |> should.be_true
  saw_runs |> should.be_true

  // LoadRequested with expanded_id also refreshes runs when returning to the tab
  let #(_st_reloaded, eff_reloaded, _) =
    settings_schedules.update(
      st_expanded,
      settings_schedules.LoadRequested,
      Some(reg),
      seam,
      [b],
      "UTC",
      True,
    )
  let reload_inbox = run_eff_and_collect(eff_reloaded)
  let assert Ok(r1) = process.receive(reload_inbox, 500)
  let assert Ok(r2) = process.receive(reload_inbox, 500)
  let reload_saw_runs = case r1, r2 {
    settings_schedules.RunsLoaded("sch1", Ok(_)), _
    | _, settings_schedules.RunsLoaded("sch1", Ok(_))
    -> True
    _, _ -> False
  }
  reload_saw_runs |> should.be_true

  // Header renders "New schedule" without a manual "Refresh" button
  let header_html =
    settings_schedules.view(st_base, [b], [], True) |> element.to_string
  string.contains(header_html, ">Refresh</button>") |> should.be_false
  string.contains(header_html, "schedule-sec-actions") |> should.be_false
  string.contains(header_html, ">New schedule</button>") |> should.be_true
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

fn count_substring(haystack: String, needle: String) -> Int {
  case string.split(haystack, needle) {
    [] | [_] -> 0
    parts -> list.length(parts) - 1
  }
}

pub fn schedules_distill_card_controls_footer_aria_and_confirm_delete_test() {
  let b = bot.Bot(..store_mock.fixture_bot(), id: "b1", name: "Ops")
  let sch = fixture_schedule("sch1", "Daily check")

  // Collapsed, unarmed state
  let st_collapsed =
    settings_schedules.State(
      ..settings_schedules.initial(),
      schedules: [sch],
      loaded: True,
    )
  let html_collapsed =
    settings_schedules.view(st_collapsed, [b], [], True) |> element.to_string

  // .row-controls holds exactly 4 buttons and does NOT contain History
  let assert Ok(#(_, after_controls)) =
    string.split_once(html_collapsed, "<div class=\"row-controls\">")
  let assert Ok(#(controls_html, _)) =
    string.split_once(after_controls, "</div>")
  count_substring(controls_html, "<button") |> should.equal(4)
  string.contains(controls_html, "History") |> should.be_false

  // Schedule-scoped aria-labels on every row control
  string.contains(controls_html, "aria-label=\"Disable schedule Daily check\"")
  |> should.be_true
  string.contains(controls_html, "aria-label=\"Run now: Daily check\"")
  |> should.be_true
  string.contains(controls_html, "aria-label=\"Edit schedule Daily check\"")
  |> should.be_true
  string.contains(controls_html, "aria-label=\"Delete schedule Daily check\"")
  |> should.be_true

  // History toggle lives in .schedule-footer with aria-expanded="false" and aria-controls
  let assert Ok(#(_, footer_html)) =
    string.split_once(html_collapsed, "<div class=\"schedule-footer\">")
  string.contains(footer_html, "class=\"schedule-history-toggle\"")
  |> should.be_true
  string.contains(footer_html, "aria-expanded=\"false\"") |> should.be_true
  string.contains(footer_html, "aria-controls=\"schedule-runs-sch1\"")
  |> should.be_true
  string.contains(footer_html, "aria-label=\"History for Daily check\"")
  |> should.be_true
  // Collapsed runs container stays mounted with hidden so aria-controls always resolves
  string.contains(
    footer_html,
    "<div class=\"schedule-runs\" hidden id=\"schedule-runs-sch1\"></div>",
  )
  |> should.be_true

  // Always-mounted .confirm-delete carries role="status", aria-live="polite",
  // hidden when unarmed, clear impact copy, schedule-scoped aria-labels, and
  // data-confirm-cancel for inline_focus_js.
  string.contains(
    html_collapsed,
    "aria-live=\"polite\" class=\"confirm-delete\" hidden role=\"status\"",
  )
  |> should.be_true
  string.contains(
    html_collapsed,
    "Delete &quot;Daily check&quot;? Run history will be removed; existing threads are kept.",
  )
  |> should.be_true
  string.contains(html_collapsed, "aria-label=\"Confirm delete Daily check\"")
  |> should.be_true
  string.contains(html_collapsed, "aria-label=\"Cancel deleting Daily check\"")
  |> should.be_true
  string.contains(html_collapsed, "data-confirm-cancel") |> should.be_true

  // Expanded + armed delete + disabled schedule checks
  let sch_paused = Schedule(..sch, enabled: False)
  let st_expanded_armed =
    settings_schedules.State(
      ..st_collapsed,
      schedules: [sch_paused],
      expanded_id: Some("sch1"),
      confirm_delete: Some("sch1"),
    )
  let html_expanded =
    settings_schedules.view(st_expanded_armed, [b], [], True)
    |> element.to_string
  string.contains(html_expanded, "aria-label=\"Enable schedule Daily check\"")
  |> should.be_true
  string.contains(html_expanded, "aria-expanded=\"true\"") |> should.be_true
  string.contains(html_expanded, "aria-label=\"Hide history for Daily check\"")
  |> should.be_true
  string.contains(
    html_expanded,
    "<div class=\"schedule-runs\" id=\"schedule-runs-sch1\">",
  )
  |> should.be_true
  // Armed confirm-delete is no longer hidden
  string.contains(
    html_expanded,
    "aria-live=\"polite\" class=\"confirm-delete\" role=\"status\"",
  )
  |> should.be_true

  // Page shell wires .schedule-row into inline_focus_js and ships footer CSS
  let doc = page.html()
  string.contains(doc, ".skill-file-item, .schedule-row") |> should.be_true
  string.contains(doc, "#app .schedule-footer {") |> should.be_true
  string.contains(doc, "#app .schedule-history-toggle {") |> should.be_true
}

pub fn schedules_clarify_configured_timezone_stamps_and_fallback_test() {
  let mock = store_mock.start()
  let base_seam = store_mock.seam(mock)
  let b = bot.Bot(..store_mock.fixture_bot(), id: "b1", name: "Ops")

  // 2026-05-02 14:00:00 UTC -> 2026-05-02 10:00 in America/New_York (EDT, UTC-4)
  let once_epoch = schedule.utc_to_epoch(2026, 5, 2, 14, 0)
  // 2026-05-03 13:30:00 UTC -> 2026-05-03 09:30 in America/New_York
  let next_epoch = schedule.utc_to_epoch(2026, 5, 3, 13, 30)
  // 2026-05-01 12:15:00 UTC -> 2026-05-01 08:15 in America/New_York
  let last_epoch = schedule.utc_to_epoch(2026, 5, 1, 12, 15)

  let ny_seam =
    store.Store(..base_seam, tz_local_parts: fn(epoch_s, tz) {
      case tz {
        "America/New_York" -> Ok(schedule.epoch_to_utc(epoch_s - 4 * 3600))
        _ -> Ok(schedule.epoch_to_utc(epoch_s))
      }
    })

  let sch_once =
    Schedule(
      ..fixture_schedule("sch-once", "Release cut"),
      trigger: Once(once_epoch),
      timezone: "America/New_York",
      next_run_at: Some(next_epoch),
      last_run_at: Some(last_epoch),
    )

  let #(st_loaded, load_eff, _) =
    settings_schedules.update(
      settings_schedules.initial(),
      settings_schedules.Loaded(
        Ok(#([sch_once], ["America/New_York", "UTC"], [])),
      ),
      None,
      ny_seam,
      [b],
      "America/New_York",
      True,
    )
  // Timezone formatting runs asynchronously via effect rather than blocking update
  { load_eff == effect.none() } |> should.be_false
  let resolved =
    settings_schedules.resolve_stamps(
      [
        #(once_epoch, "America/New_York"),
        #(next_epoch, "America/New_York"),
        #(last_epoch, "America/New_York"),
      ],
      ny_seam,
    )
  let #(st_formatted, _, _) =
    settings_schedules.update(
      st_loaded,
      settings_schedules.StampsFormatted(resolved),
      None,
      ny_seam,
      [b],
      "America/New_York",
      True,
    )

  // Expand history and load a run to verify <time class="ts"> without data-epoch
  let run =
    ScheduleRun(
      id: "sr-ny",
      schedule_id: "sch-once",
      thread_id: None,
      trigger: Scheduled,
      status: Failed,
      scheduled_at: last_epoch,
      started_at: last_epoch,
      finished_at: Some(last_epoch + 12),
      error: None,
    )
  let st_expanded =
    settings_schedules.State(..st_formatted, expanded_id: Some("sch-once"))
  let #(st_with_runs, _, _) =
    settings_schedules.update(
      st_expanded,
      settings_schedules.RunsLoaded("sch-once", Ok([run])),
      None,
      ny_seam,
      [b],
      "America/New_York",
      True,
    )

  let html_ny =
    settings_schedules.view(st_with_runs, [b], [], True) |> element.to_string

  // Configured timezone stamps — never contradictory "UTC (America/New_York)"
  string.contains(html_ny, "Once at 2026-05-02 10:00 (America/New_York)")
  |> should.be_true
  string.contains(html_ny, " · Next: 2026-05-03 09:30") |> should.be_true
  string.contains(html_ny, " · Last: 2026-05-01 08:15") |> should.be_true
  string.contains(html_ny, "UTC (America/New_York)") |> should.be_false
  string.contains(html_ny, "class=\"provider-sub mono-meta\"") |> should.be_true

  // Run history Started cell uses <time class="ts" datetime=...> WITHOUT data-epoch
  // so timestamps_js does not overwrite the schedule-timezone wall-clock string
  string.contains(html_ny, "<time class=\"ts\"") |> should.be_true
  string.contains(html_ny, "data-epoch=") |> should.be_false
  string.contains(html_ny, "2026-05-01 08:15 (America/New_York)")
  |> should.be_true

  // Error fallback when tz_local_parts fails: clean UTC without contradictory (<LocalTZ>)
  let err_seam =
    store.Store(..base_seam, tz_local_parts: fn(_, _) {
      Error("timezone lookup failed")
    })
  let #(st_fallback, _, _) =
    settings_schedules.update(
      settings_schedules.initial(),
      settings_schedules.Loaded(
        Ok(#([sch_once], ["America/New_York", "UTC"], [])),
      ),
      None,
      err_seam,
      [b],
      "America/New_York",
      True,
    )
  let html_fb =
    settings_schedules.view(st_fallback, [b], [], True) |> element.to_string
  string.contains(html_fb, "Once at 2026-05-02 14:00 UTC") |> should.be_true
  string.contains(html_fb, "UTC (America/New_York)") |> should.be_false
  string.contains(html_fb, " · Next: 2026-05-03 13:30 UTC") |> should.be_true
  string.contains(html_fb, " · Last: 2026-05-01 12:15 UTC") |> should.be_true
}

pub fn schedules_clarify_auto_disabled_vs_paused_and_recovery_guidance_test() {
  let b = bot.Bot(..store_mock.fixture_bot(), id: "b1", name: "Ops")

  let sch_auto =
    Schedule(
      ..fixture_schedule("sch-auto", "Flaky job"),
      enabled: False,
      disabled_reason: Some("5 consecutive failures"),
    )
  let sch_paused =
    Schedule(
      ..fixture_schedule("sch-paused", "Manual pause"),
      enabled: False,
      disabled_reason: None,
    )

  let st_auto =
    settings_schedules.State(
      ..settings_schedules.initial(),
      schedules: [sch_auto],
      loaded: True,
    )
  let html_auto =
    settings_schedules.view(st_auto, [b], [], True) |> element.to_string

  // Auto-disabled renders .badge.err "Auto-disabled", NOT "Paused"
  string.contains(html_auto, "<span class=\"badge err\">Auto-disabled</span>")
  |> should.be_true
  string.contains(html_auto, ">Paused<") |> should.be_false
  // Actionable recovery guidance appended in the alert banner
  string.contains(
    html_auto,
    "Auto-disabled: 5 consecutive failures. Fix the issue, then click Enable to resume.",
  )
  |> should.be_true

  // Manually disabled schedule keeps "Paused" in a normal .badge
  let st_paused =
    settings_schedules.State(
      ..settings_schedules.initial(),
      schedules: [sch_paused],
      loaded: True,
    )
  let html_paused =
    settings_schedules.view(st_paused, [b], [], True) |> element.to_string
  string.contains(html_paused, "<span class=\"badge\">Paused</span>")
  |> should.be_true
  string.contains(html_paused, "Auto-disabled") |> should.be_false
}

pub fn schedules_clarify_deleted_bot_card_badge_and_edit_validation_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let b1 = bot.Bot(..store_mock.fixture_bot(), id: "b1", name: "Ops")
  let b2 = bot.Bot(..store_mock.fixture_bot(), id: "b2", name: "Dev")

  let sch_orphan =
    Schedule(
      ..fixture_schedule("sch-orphan", "Orphan job"),
      bot_id: "bot-deleted-99",
    )

  // Card renders .badge.err "Missing bot (<id>)" instead of bare UUID
  let st_list =
    settings_schedules.State(
      ..settings_schedules.initial(),
      schedules: [sch_orphan],
      loaded: True,
    )
  let html_card =
    settings_schedules.view(st_list, [b1, b2], [], True) |> element.to_string
  string.contains(
    html_card,
    "<span class=\"badge err\">Missing bot (bot-deleted-99)</span>",
  )
  |> should.be_true
  string.contains(html_card, "<span class=\"badge\">bot-deleted-99</span>")
  |> should.be_false

  // Opening Edit form keeps the missing bot selected as a disabled placeholder
  let #(st_edit, _, _) =
    settings_schedules.update(
      st_list,
      settings_schedules.OpenEditForm(sch_orphan),
      None,
      seam,
      [b1, b2],
      "UTC",
      True,
    )
  let assert Some(form_edit) = st_edit.form
  form_edit.bot_id |> should.equal("bot-deleted-99")

  let html_edit =
    render_settings(
      ui_settings.State(
        ..ui_settings.init(),
        tab: ui_settings.SchedulesTab,
        schedules: st_edit,
      ),
      [b1, b2],
    )
  string.contains(
    html_edit,
    "Missing bot (bot-deleted-99) — select a replacement",
  )
  |> should.be_true
  string.contains(html_edit, "disabled selected value=\"bot-deleted-99\"")
  |> should.be_true
  // First valid bot is NOT silently selected
  string.contains(html_edit, "selected value=\"b1\"") |> should.be_false

  // Submitting without choosing a replacement bot is refused with BotField error
  let #(st_refused, eff_refused, _) =
    settings_schedules.update(
      st_edit,
      settings_schedules.FormSubmitted,
      None,
      seam,
      [b1, b2],
      "UTC",
      True,
    )
  eff_refused |> should.equal(effect.none())
  let assert Some(form_refused) = st_refused.form
  dict.get(form_refused.field_errors, settings_schedules.BotField)
  |> should.equal(Ok("Selected bot no longer exists. Choose a replacement bot."))

  // Picking a valid replacement bot clears the error and removes the placeholder
  let #(st_fixed, _, _) =
    settings_schedules.update(
      st_refused,
      settings_schedules.FormBotChanged("b2"),
      None,
      seam,
      [b1, b2],
      "UTC",
      True,
    )
  let assert Some(form_fixed) = st_fixed.form
  dict.has_key(form_fixed.field_errors, settings_schedules.BotField)
  |> should.be_false
  let html_fixed =
    render_settings(
      ui_settings.State(
        ..ui_settings.init(),
        tab: ui_settings.SchedulesTab,
        schedules: st_fixed,
      ),
      [b1, b2],
    )
  string.contains(html_fixed, "Missing bot (bot-deleted-99)") |> should.be_false
  string.contains(html_fixed, "selected value=\"b2\"") |> should.be_true
}

pub fn schedules_polish_heading_table_a11y_notices_and_css_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let b = bot.Bot(..store_mock.fixture_bot(), id: "b1", name: "Ops")
  let sch = fixture_schedule("sch1", "Nightly backup")

  let runs = [
    ScheduleRun(
      id: "sr-ok",
      schedule_id: "sch1",
      thread_id: Some("t1"),
      trigger: Scheduled,
      status: Succeeded,
      scheduled_at: 1000,
      started_at: 1000,
      finished_at: Some(1004),
      error: None,
    ),
    ScheduleRun(
      id: "sr-fail",
      schedule_id: "sch1",
      thread_id: None,
      trigger: Scheduled,
      status: Failed,
      scheduled_at: 1100,
      started_at: 1100,
      finished_at: Some(1102),
      error: Some("provider timeout"),
    ),
    ScheduleRun(
      id: "sr-run",
      schedule_id: "sch1",
      thread_id: None,
      trigger: Scheduled,
      status: Running,
      scheduled_at: 1200,
      started_at: 1200,
      finished_at: None,
      error: None,
    ),
    ScheduleRun(
      id: "sr-miss",
      schedule_id: "sch1",
      thread_id: None,
      trigger: Scheduled,
      status: Missed,
      scheduled_at: 1300,
      started_at: 1300,
      finished_at: Some(1300),
      error: None,
    ),
    ScheduleRun(
      id: "sr-skip",
      schedule_id: "sch1",
      thread_id: None,
      trigger: Scheduled,
      status: Skipped,
      scheduled_at: 1400,
      started_at: 1400,
      finished_at: Some(1400),
      error: Some("already running"),
    ),
  ]

  let st =
    settings_schedules.State(
      ..settings_schedules.initial(),
      schedules: [sch],
      loaded: True,
      expanded_id: Some("sch1"),
      runs: dict.from_list([#("sch1", settings_schedules.RunsOk(runs))]),
    )
  let html_str = settings_schedules.view(st, [b], [], True) |> element.to_string

  // F14: card title is <h3> so heading hierarchy is <h2> -> <h3> -> <h4>
  string.contains(html_str, "<h3 class=\"provider-name\">Nightly backup</h3>")
  |> should.be_true
  string.contains(html_str, "<h4>Recent runs</h4>") |> should.be_true

  // F18: runs table carries aria-label and scope="col" on all 5 headers
  string.contains(
    html_str,
    "<table aria-label=\"Recent runs\" class=\"schedule-runs-table\">",
  )
  |> should.be_true
  count_substring(html_str, "<th scope=\"col\">") |> should.equal(5)

  // Semantic text-paired status badges in runs table
  string.contains(html_str, "<span class=\"badge ok\">succeeded</span>")
  |> should.be_true
  string.contains(html_str, "<span class=\"badge err\">failed</span>")
  |> should.be_true
  string.contains(html_str, "<span class=\"badge warn\">running</span>")
  |> should.be_true
  string.contains(html_str, "<span class=\"badge warn\">missed</span>")
  |> should.be_true
  string.contains(html_str, "<span class=\"badge\">skipped</span>")
  |> should.be_true

  // F17: RunNowDone and Deleted notices include the schedule name (with clean fallback)
  let st_trigger =
    settings_schedules.State(
      ..st,
      pending_ops: dict.from_list([
        #(settings_schedules.TriggeringSchedule("sch1"), 1),
      ]),
      pending_op_gen: 1,
    )
  let assert [first_run, ..] = runs
  let #(st_ran, _, _) =
    settings_schedules.update(
      st_trigger,
      settings_schedules.RunNowDone(1, "sch1", Ok(first_run)),
      None,
      seam,
      [b],
      "UTC",
      True,
    )
  st_ran.status |> should.equal(Some("Triggered run for \"Nightly backup\"."))

  let st_trigger_skip =
    settings_schedules.State(
      ..st,
      pending_ops: dict.from_list([
        #(settings_schedules.TriggeringSchedule("sch1"), 2),
      ]),
      pending_op_gen: 2,
    )
  let skip_run =
    ScheduleRun(
      id: "sr-skip-2",
      schedule_id: "sch1",
      thread_id: None,
      trigger: Scheduled,
      status: Skipped,
      scheduled_at: 1500,
      started_at: 1500,
      finished_at: Some(1500),
      error: Some("already running"),
    )
  let #(st_skipped, _, _) =
    settings_schedules.update(
      st_trigger_skip,
      settings_schedules.RunNowDone(2, "sch1", Ok(skip_run)),
      None,
      seam,
      [b],
      "UTC",
      True,
    )
  st_skipped.status
  |> should.equal(Some("Skipped run for \"Nightly backup\": already running"))

  let st_del =
    settings_schedules.State(
      ..st,
      pending_ops: dict.from_list([
        #(settings_schedules.DeletingSchedule("sch1"), 3),
      ]),
      pending_op_gen: 3,
    )
  let #(st_deleted, _, _) =
    settings_schedules.update(
      st_del,
      settings_schedules.Deleted(3, "sch1", Ok(Nil)),
      None,
      seam,
      [b],
      "UTC",
      True,
    )
  st_deleted.status
  |> should.equal(Some("Deleted schedule \"Nightly backup\"."))

  // Fallback when schedule id is not in state.schedules
  let st_del_unknown =
    settings_schedules.State(
      ..settings_schedules.initial(),
      pending_ops: dict.from_list([
        #(settings_schedules.DeletingSchedule("sch-missing"), 4),
      ]),
      pending_op_gen: 4,
    )
  let #(st_deleted_fb, _, _) =
    settings_schedules.update(
      st_del_unknown,
      settings_schedules.Deleted(4, "sch-missing", Ok(Nil)),
      None,
      seam,
      [b],
      "UTC",
      True,
    )
  st_deleted_fb.status |> should.equal(Some("Deleted schedule."))

  // CSS polish: h3.provider-name reset, hover-gated schedule hover rules,
  // tabular-nums on runs table, and fine-pointer 24px target floor
  let doc = page.html()
  string.contains(doc, "#app .schedule-row h3.provider-name {")
  |> should.be_true
  string.contains(
    doc,
    "@media (hover: hover) {\n  #app #add-schedule.settings-add-btn:hover:not(:disabled)",
  )
  |> should.be_true
  string.contains(
    doc,
    "border-collapse: collapse; font-variant-numeric: tabular-nums;",
  )
  |> should.be_true
  string.contains(doc, "#app .schedule-history-toggle {\n    min-height: 24px;")
  |> should.be_true
}

pub fn schedules_p1_empty_bots_and_history_states_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let b = bot.Bot(..store_mock.fixture_bot(), id: "b1", name: "Ops")
  let sch = fixture_schedule("sch1", "Morning digest")

  // F1: bots == [] shows Create a bot first tooltip and Go to Bots CTA
  let empty_st =
    settings_schedules.State(..settings_schedules.initial(), loaded: True)
  let empty_html =
    settings_schedules.view(empty_st, [], [], True) |> element.to_string
  string.contains(empty_html, "title=\"Create a bot first\"") |> should.be_true
  string.contains(
    empty_html,
    "No bots yet — create a bot before adding schedules.",
  )
  |> should.be_true
  string.contains(empty_html, "id=\"go-to-bots\"") |> should.be_true
  string.contains(empty_html, ">Go to Bots</button>") |> should.be_true

  // F2: ToggleHistory sets RunsLoading and arms load_runs_effect
  let dummy_reg = process.new_subject()
  let with_sch =
    settings_schedules.State(
      ..settings_schedules.initial(),
      schedules: [sch],
      loaded: True,
    )
  let #(loading_st, toggle_eff, _) =
    settings_schedules.update(
      with_sch,
      settings_schedules.ToggleHistory("sch1"),
      Some(dummy_reg),
      seam,
      [b],
      "UTC",
      True,
    )
  { toggle_eff == effect.none() } |> should.be_false
  let loading_html =
    settings_schedules.view(loading_st, [b], [], True) |> element.to_string
  string.contains(loading_html, "Loading run history…") |> should.be_true
  string.contains(loading_html, "No runs recorded yet.") |> should.be_false

  // F2: RunsLoaded(Error) renders inline alert + Retry button without duplicating state.error
  let #(failed_st, _, _) =
    settings_schedules.update(
      loading_st,
      settings_schedules.RunsLoaded("sch1", Error("db unavailable")),
      Some(dummy_reg),
      seam,
      [b],
      "UTC",
      True,
    )
  failed_st.error |> should.equal(None)
  let failed_html =
    settings_schedules.view(failed_st, [b], [], True) |> element.to_string
  string.contains(failed_html, "Could not load run history: db unavailable")
  |> should.be_true
  string.contains(failed_html, ">Retry</button>") |> should.be_true
  string.contains(failed_html, "No runs recorded yet.") |> should.be_false

  // F2: RetryRuns resets back to RunsLoading and re-arms load_runs_effect
  let #(retrying_st, retry_eff, _) =
    settings_schedules.update(
      failed_st,
      settings_schedules.RetryRuns("sch1"),
      Some(dummy_reg),
      seam,
      [b],
      "UTC",
      True,
    )
  { retry_eff == effect.none() } |> should.be_false
  dict.get(retrying_st.runs, "sch1")
  |> should.equal(Ok(settings_schedules.RunsLoading))

  // F6: Run failure renders in .schedule-run-notes with .settings-error + Error: prefix
  let failed_run =
    ScheduleRun(
      id: "sr-err",
      schedule_id: "sch1",
      thread_id: Some("t-9"),
      trigger: Scheduled,
      status: Failed,
      scheduled_at: 1000,
      started_at: 1001,
      finished_at: Some(1005),
      error: Some("provider timeout"),
    )
  let #(err_run_st, _, _) =
    settings_schedules.update(
      retrying_st,
      settings_schedules.RunsLoaded("sch1", Ok([failed_run])),
      None,
      seam,
      [b],
      "UTC",
      True,
    )
  let err_run_html =
    settings_schedules.view(err_run_st, [b], [], True) |> element.to_string
  string.contains(err_run_html, "class=\"schedule-run-notes\"")
  |> should.be_true
  string.contains(
    err_run_html,
    "<span class=\"settings-error schedule-run-err\">Error: provider timeout</span>",
  )
  |> should.be_true
}

pub fn schedules_p1_form_tz_cron_presets_preview_and_hints_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let b = bot.Bot(..store_mock.fixture_bot(), id: "b1", name: "Ops")

  let st0 =
    settings_schedules.State(
      ..settings_schedules.initial(),
      loaded: True,
      timezones: ["America/Chicago", "America/New_York", "Europe/Berlin", "UTC"],
    )
  let #(st1, _, _) =
    settings_schedules.update(
      st0,
      settings_schedules.OpenCreateForm,
      None,
      seam,
      [b],
      "America/Chicago",
      True,
    )
  let assert Some(f1) = st1.form
  let html1 =
    settings_schedules.view_form_fields(f1, [b], [], st1.timezones)
    |> list.map(fn(p) { p.1 })
    |> element.fragment
    |> element.to_string

  // F3: Searchable timezone input + datalist with pinned default + UTC
  string.contains(html1, "id=\"schedule-timezone\"") |> should.be_true
  string.contains(html1, "list=\"schedule-timezone-list\"") |> should.be_true
  string.contains(html1, "<datalist id=\"schedule-timezone-list\">")
  |> should.be_true

  // F4: Plain cron hint (no dom/dow jargon) + 4 presets
  string.contains(html1, "day-of-month") |> should.be_true
  string.contains(html1, "day-of-week") |> should.be_true
  string.contains(html1, "dom month dow") |> should.be_false
  string.contains(html1, ">Hourly</button>") |> should.be_true
  string.contains(html1, ">Daily 9:00</button>") |> should.be_true
  string.contains(html1, ">Weekdays 9:00</button>") |> should.be_true
  string.contains(html1, ">Weekly Mon 9:00</button>") |> should.be_true

  // F5: Loading preview shows Calculating next runs… with aria-live=polite (never blank colon)
  string.contains(html1, "Calculating next runs…") |> should.be_true
  string.contains(html1, "aria-live=\"polite\"") |> should.be_true
  string.contains(html1, "Next runs (America/Chicago): <") |> should.be_false

  // F7: Clearer Auto-archive label + helper hints for Thread mode and Auto-archive
  string.contains(html1, "Keep latest N run threads (optional)")
  |> should.be_true
  string.contains(
    html1,
    "Fresh creates a new thread each run; persistent reuses one thread and accumulates context.",
  )
  |> should.be_true
  string.contains(
    html1,
    "Older threads from this schedule are archived automatically. Leave blank to keep all.",
  )
  |> should.be_true

  // F5: Live cron preview error wires aria-invalid, aria-describedby, and role=alert
  let #(st_bad_cron, _, _) =
    settings_schedules.update(
      st1,
      settings_schedules.CronPreviewLoaded(
        "0 9 * * *",
        "America/Chicago",
        Error("invalid cron field"),
      ),
      None,
      seam,
      [b],
      "America/Chicago",
      True,
    )
  let assert Some(f_bad) = st_bad_cron.form
  let bad_html =
    settings_schedules.view_form_fields(f_bad, [b], [], st_bad_cron.timezones)
    |> list.map(fn(p) { p.1 })
    |> element.fragment
    |> element.to_string
  string.contains(bad_html, "id=\"schedule-cron-preview-err\"")
  |> should.be_true
  string.contains(bad_html, "aria-describedby=\"schedule-cron-preview-err\"")
  |> should.be_true
  string.contains(bad_html, "aria-invalid=\"true\"") |> should.be_true
  string.contains(bad_html, "role=\"alert\"") |> should.be_true

  // F3: Invalid typed timezone attaches live error to #schedule-timezone (not #schedule-cron)
  // and is caught on submit with TimezoneField error
  let #(st_bad_tz, _, _) =
    settings_schedules.update(
      st1,
      settings_schedules.FormTimezoneChanged("Mars/Olympus"),
      None,
      seam,
      [b],
      "America/Chicago",
      True,
    )
  let assert Some(f_bad_tz) = st_bad_tz.form
  f_bad_tz.cron_preview
  |> should.equal(settings_schedules.PreviewInvalidTimezone)
  let bad_tz_html =
    settings_schedules.view_form_fields(f_bad_tz, [b], [], st_bad_tz.timezones)
    |> list.map(fn(p) { p.1 })
    |> element.fragment
    |> element.to_string
  string.contains(bad_tz_html, "id=\"schedule-timezone-live-err\"")
  |> should.be_true
  string.contains(
    bad_tz_html,
    "aria-describedby=\"schedule-timezone-live-err\"",
  )
  |> should.be_true
  string.contains(bad_tz_html, "schedule-cron-preview-err") |> should.be_false
  string.contains(bad_tz_html, "Select a valid timezone to preview next runs.")
  |> should.be_true

  let #(st_sub, _, _) =
    settings_schedules.update(
      st_bad_tz,
      settings_schedules.FormSubmitted,
      None,
      seam,
      [b],
      "America/Chicago",
      True,
    )
  let assert Some(f_sub) = st_sub.form
  dict.has_key(f_sub.field_errors, settings_schedules.TimezoneField)
  |> should.be_true

  // F3/F5: Whitespace-padded timezone trims before cron preview so CronPreviewLoaded resolves
  let #(st_ws_tz, _, _) =
    settings_schedules.update(
      st1,
      settings_schedules.FormTimezoneChanged(" UTC "),
      None,
      seam,
      [b],
      "America/Chicago",
      True,
    )
  let #(st_ws_cron, ws_eff, _) =
    settings_schedules.update(
      st_ws_tz,
      settings_schedules.FormCronChanged("0 10 * * *"),
      None,
      seam,
      [b],
      "America/Chicago",
      True,
    )
  { ws_eff == effect.none() } |> should.be_false
  let #(st_ws_resolved, _, _) =
    settings_schedules.update(
      st_ws_cron,
      settings_schedules.CronPreviewLoaded(
        "0 10 * * *",
        "UTC",
        Ok(["2026-05-02 10:00"]),
      ),
      None,
      seam,
      [b],
      "America/Chicago",
      True,
    )
  let assert Some(f_ws) = st_ws_resolved.form
  f_ws.cron_preview
  |> should.equal(settings_schedules.PreviewOk(["2026-05-02 10:00"]))
}
