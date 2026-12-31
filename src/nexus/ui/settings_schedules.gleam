//// Settings → Schedules panel (`docs/plans/scheduled-tasks.md`, Phase 3):
//// self-contained Lustre sub-model, update, effects, and Pico-first view for
//// managing cron and one-shot bot schedules and inspecting their run history.
////
//// Hostile-text invariant: every schedule name, prompt, cron expression,
//// disabled_reason, and run error renders strictly as Lustre text nodes —
//// no `innerHTML` anywhere.

import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import lustre/attribute as attr
import lustre/effect.{type Effect}
import lustre/element.{type Element}
import lustre/element/html
import lustre/event
import lustre/server_component
import nexus/bot.{type Bot}
import nexus/project.{type Project}
import nexus/schedule.{
  type Schedule, type ScheduleRun, Cron, Manual, Once, PerRun, Persistent,
  Scheduled, Skipped,
}
import nexus/schedule_registry
import nexus/store.{type Store}
import nexus/support/rescue
import nexus/support/timing

pub type ScheduleForm {
  ScheduleForm(
    editing_id: Option(String),
    name: String,
    bot_id: String,
    project_slug: String,
    prompt: String,
    trigger_kind: String,
    cron_expr: String,
    run_at_local: String,
    timezone: String,
    thread_mode: String,
    auto_archive: String,
    enabled: Bool,
    cron_preview: Result(List(String), String),
    form_error: Option(String),
    dirty: Bool,
  )
}

pub fn is_dirty(state: State) -> Bool {
  case state.form {
    Some(form) -> form.dirty
    None -> False
  }
}

pub type State {
  State(
    schedules: List(Schedule),
    loaded: Bool,
    load_error: Option(String),
    timezones: List(String),
    active_ids: List(String),
    expanded_id: Option(String),
    runs: Dict(String, List(ScheduleRun)),
    form: Option(ScheduleForm),
    confirm_delete: Option(String),
    busy: Bool,
    status: Option(String),
    error: Option(String),
  )
}

pub fn initial() -> State {
  State(
    schedules: [],
    loaded: False,
    load_error: None,
    timezones: ["UTC"],
    active_ids: [],
    expanded_id: None,
    runs: dict.new(),
    form: None,
    confirm_delete: None,
    busy: False,
    status: None,
    error: None,
  )
}

pub type Msg {
  LoadRequested
  Loaded(Result(#(List(Schedule), List(String), List(String)), String))
  OpenCreateForm
  OpenEditForm(Schedule)
  CloseForm
  FormNameChanged(String)
  FormBotChanged(String)
  FormProjectChanged(String)
  FormPromptChanged(String)
  FormTriggerKindChanged(String)
  FormCronChanged(String)
  FormRunAtChanged(String)
  FormTimezoneChanged(String)
  FormThreadModeChanged(String)
  FormAutoArchiveChanged(String)
  FormEnabledChanged(Bool)
  CronPreviewLoaded(
    expr: String,
    timezone: String,
    result: Result(List(String), String),
  )
  FormSubmitted
  Saved(Result(Schedule, String))
  ToggleEnabled(id: String, enabled: Bool)
  Toggled(result: Result(Schedule, String))
  RunNowClicked(id: String)
  RunNowDone(id: String, result: Result(ScheduleRun, String))
  DeleteArmed(id: String)
  DeleteCancelled
  DeleteConfirmed(id: String)
  Deleted(id: String, result: Result(Nil, String))
  ToggleHistory(id: String)
  RunsLoaded(id: String, result: Result(List(ScheduleRun), String))
  OpenThreadClicked(thread_id: String)
  NoticeDismissed
}

pub fn load_effect(
  schedules: Option(Subject(schedule_registry.Msg)),
) -> Effect(Msg) {
  case schedules {
    None ->
      effect.from(fn(dispatch) {
        dispatch(Loaded(Error("scheduler is not enabled")))
      })
    Some(reg) ->
      effect.from(fn(dispatch) {
        let res = case
          rescue.rescue(fn() {
            use list_res <- result.try(
              schedule_registry.list_schedules(reg)
              |> result.map_error(schedule_registry.describe),
            )
            let tzs = schedule_registry.list_timezones(reg)
            let active = schedule_registry.active_schedule_ids(reg)
            Ok(#(list_res, tzs, active))
          })
        {
          Ok(r) -> r
          Error(_) -> Error("schedule registry unavailable")
        }
        dispatch(Loaded(res))
      })
  }
}

/// Update `State`, returning `#(next_state, effect, optional_open_thread_id)`.
pub fn update(
  state: State,
  msg: Msg,
  schedules_reg: Option(Subject(schedule_registry.Msg)),
  persistence: Store,
  bots: List(Bot),
  default_timezone: String,
) -> #(State, Effect(Msg), Option(String)) {
  case msg {
    LoadRequested -> #(state, load_effect(schedules_reg), None)

    Loaded(Ok(#(items, tzs, active))) -> {
      let poll_eff = case active {
        [] -> effect.none()
        [_, ..] ->
          effect.from(fn(dispatch) {
            process.sleep(2000)
            dispatch(LoadRequested)
          })
      }
      #(
        State(
          ..state,
          schedules: items,
          loaded: True,
          load_error: None,
          timezones: case tzs {
            [] -> ["UTC"]
            xs -> xs
          },
          active_ids: active,
        ),
        poll_eff,
        None,
      )
    }

    Loaded(Error(err)) -> #(
      State(..state, loaded: True, load_error: Some(err)),
      effect.none(),
      None,
    )

    OpenCreateForm -> {
      let default_bot = case bots {
        [first, ..] -> first.id
        [] -> ""
      }
      let tz = pick_valid_tz(default_timezone, state.timezones)
      let default_cron = "0 9 * * *"
      let form =
        ScheduleForm(
          editing_id: None,
          name: "",
          bot_id: default_bot,
          project_slug: "",
          prompt: "",
          trigger_kind: "cron",
          cron_expr: default_cron,
          run_at_local: format_datetime_local(
            timing.wall_now_s() + 3600,
            tz,
            persistence,
          ),
          timezone: tz,
          thread_mode: "per_run",
          auto_archive: "",
          enabled: True,
          cron_preview: Ok([]),
          form_error: None,
          dirty: False,
        )
      #(
        State(..state, form: Some(form), confirm_delete: None, error: None),
        cron_preview_effect(default_cron, tz, persistence),
        None,
      )
    }

    OpenEditForm(sch) -> {
      let #(tk, cron_s, run_at_s) = case sch.trigger {
        Cron(expr) -> #(
          "cron",
          expr,
          format_datetime_local(
            timing.wall_now_s() + 3600,
            sch.timezone,
            persistence,
          ),
        )
        Once(ts) -> #(
          "once",
          "0 9 * * *",
          format_datetime_local(ts, sch.timezone, persistence),
        )
      }
      let form =
        ScheduleForm(
          editing_id: Some(sch.id),
          name: sch.name,
          bot_id: sch.bot_id,
          project_slug: option.unwrap(sch.project_slug, ""),
          prompt: sch.prompt,
          trigger_kind: tk,
          cron_expr: cron_s,
          run_at_local: run_at_s,
          timezone: sch.timezone,
          thread_mode: schedule.thread_mode_to_string(sch.thread_mode),
          auto_archive: case sch.auto_archive_after_runs {
            Some(n) -> int.to_string(n)
            None -> ""
          },
          enabled: sch.enabled,
          cron_preview: Ok([]),
          form_error: None,
          dirty: False,
        )
      #(
        State(..state, form: Some(form), confirm_delete: None, error: None),
        cron_preview_effect(cron_s, sch.timezone, persistence),
        None,
      )
    }

    CloseForm -> #(State(..state, form: None), effect.none(), None)

    FormNameChanged(v) -> #(
      map_form(state, fn(f) {
        ScheduleForm(..f, name: v, form_error: None, dirty: True)
      }),
      effect.none(),
      None,
    )

    FormBotChanged(v) -> #(
      map_form(state, fn(f) {
        ScheduleForm(..f, bot_id: v, form_error: None, dirty: True)
      }),
      effect.none(),
      None,
    )

    FormProjectChanged(v) -> #(
      map_form(state, fn(f) {
        ScheduleForm(..f, project_slug: v, form_error: None, dirty: True)
      }),
      effect.none(),
      None,
    )

    FormPromptChanged(v) -> #(
      map_form(state, fn(f) {
        ScheduleForm(..f, prompt: v, form_error: None, dirty: True)
      }),
      effect.none(),
      None,
    )

    FormTriggerKindChanged(v) -> #(
      map_form(state, fn(f) {
        ScheduleForm(..f, trigger_kind: v, form_error: None, dirty: True)
      }),
      effect.none(),
      None,
    )

    FormCronChanged(v) -> {
      let next =
        map_form(state, fn(f) {
          ScheduleForm(..f, cron_expr: v, form_error: None, dirty: True)
        })
      let eff = case next.form {
        Some(f) -> cron_preview_effect(v, f.timezone, persistence)
        None -> effect.none()
      }
      #(next, eff, None)
    }

    FormRunAtChanged(v) -> #(
      map_form(state, fn(f) {
        ScheduleForm(..f, run_at_local: v, form_error: None, dirty: True)
      }),
      effect.none(),
      None,
    )

    FormTimezoneChanged(v) -> {
      let next =
        map_form(state, fn(f) {
          ScheduleForm(..f, timezone: v, form_error: None, dirty: True)
        })
      let eff = case next.form {
        Some(f) -> cron_preview_effect(f.cron_expr, v, persistence)
        None -> effect.none()
      }
      #(next, eff, None)
    }

    CronPreviewLoaded(expr, tz, res) -> #(
      map_form(state, fn(f) {
        case f.cron_expr == expr && f.timezone == tz {
          True -> ScheduleForm(..f, cron_preview: res)
          False -> f
        }
      }),
      effect.none(),
      None,
    )

    FormThreadModeChanged(v) -> #(
      map_form(state, fn(f) {
        ScheduleForm(..f, thread_mode: v, form_error: None, dirty: True)
      }),
      effect.none(),
      None,
    )

    FormAutoArchiveChanged(v) -> #(
      map_form(state, fn(f) {
        ScheduleForm(..f, auto_archive: v, form_error: None, dirty: True)
      }),
      effect.none(),
      None,
    )

    FormEnabledChanged(v) -> #(
      map_form(state, fn(f) {
        ScheduleForm(..f, enabled: v, form_error: None, dirty: True)
      }),
      effect.none(),
      None,
    )

    FormSubmitted ->
      case state.busy, state.form, schedules_reg {
        True, _, _ | _, None, _ | _, _, None -> #(state, effect.none(), None)
        False, Some(form), Some(reg) ->
          case parse_form_submission(form, persistence) {
            Error(msg) -> #(
              map_form(state, fn(f) { ScheduleForm(..f, form_error: Some(msg)) }),
              effect.none(),
              None,
            )
            Ok(params) -> {
              let eff =
                effect.from(fn(dispatch) {
                  let res = case form.editing_id {
                    None ->
                      case
                        rescue.rescue(fn() {
                          schedule_registry.create_schedule(reg, params)
                        })
                      {
                        Ok(Ok(s)) -> Ok(s)
                        Ok(Error(e)) -> Error(schedule_registry.describe(e))
                        Error(_) -> Error("schedule registry unavailable")
                      }
                    Some(id) -> {
                      let patch =
                        schedule.ScheduleUpdate(
                          name: Some(params.name),
                          bot_id: Some(params.bot_id),
                          project_slug: Some(params.project_slug),
                          prompt: Some(params.prompt),
                          trigger: Some(params.trigger),
                          timezone: Some(params.timezone),
                          thread_mode: Some(params.thread_mode),
                          auto_archive_after_runs: Some(
                            params.auto_archive_after_runs,
                          ),
                          enabled: Some(params.enabled),
                        )
                      case
                        rescue.rescue(fn() {
                          schedule_registry.update_schedule(reg, id, patch)
                        })
                      {
                        Ok(Ok(s)) -> Ok(s)
                        Ok(Error(e)) -> Error(schedule_registry.describe(e))
                        Error(_) -> Error("schedule registry unavailable")
                      }
                    }
                  }
                  dispatch(Saved(res))
                })
              #(State(..state, busy: True, error: None), eff, None)
            }
          }
      }

    Saved(Ok(sch)) -> #(
      State(
        ..state,
        busy: False,
        form: None,
        status: Some("Saved schedule \"" <> sch.name <> "\"."),
        error: None,
      ),
      load_effect(schedules_reg),
      None,
    )

    Saved(Error(err)) -> {
      let base = State(..state, busy: False)
      let next = case state.form {
        Some(_) ->
          map_form(base, fn(f) { ScheduleForm(..f, form_error: Some(err)) })
        None -> State(..base, error: Some(err))
      }
      #(next, effect.none(), None)
    }

    ToggleEnabled(id, enabled) ->
      case schedules_reg {
        None -> #(state, effect.none(), None)
        Some(reg) -> {
          let eff =
            effect.from(fn(dispatch) {
              let res = case
                rescue.rescue(fn() {
                  schedule_registry.set_enabled(reg, id, enabled)
                })
              {
                Ok(Ok(s)) -> Ok(s)
                Ok(Error(e)) -> Error(schedule_registry.describe(e))
                Error(_) -> Error("schedule registry unavailable")
              }
              dispatch(Toggled(res))
            })
          #(State(..state, busy: True, error: None), eff, None)
        }
      }

    Toggled(Ok(sch)) -> {
      let verb = case sch.enabled {
        True -> "Enabled"
        False -> "Disabled"
      }
      #(
        State(
          ..state,
          busy: False,
          status: Some(verb <> " schedule \"" <> sch.name <> "\"."),
          error: None,
        ),
        load_effect(schedules_reg),
        None,
      )
    }

    Toggled(Error(err)) -> #(
      State(..state, busy: False, error: Some(err)),
      effect.none(),
      None,
    )

    RunNowClicked(id) ->
      case schedules_reg {
        None -> #(state, effect.none(), None)
        Some(reg) -> {
          let eff =
            effect.from(fn(dispatch) {
              let res = case
                rescue.rescue(fn() { schedule_registry.run_now(reg, id) })
              {
                Ok(Ok(r)) -> Ok(r)
                Ok(Error(e)) -> Error(schedule_registry.describe(e))
                Error(_) -> Error("schedule registry unavailable")
              }
              dispatch(RunNowDone(id, res))
            })
          #(State(..state, busy: True, error: None), eff, None)
        }
      }

    RunNowDone(id, Ok(run)) -> {
      let msg = case run.status {
        Skipped ->
          "Run skipped: " <> option.unwrap(run.error, "already running")
        _ -> "Triggered schedule run."
      }
      #(
        State(
          ..state,
          busy: False,
          status: Some(msg),
          error: None,
          expanded_id: Some(id),
        ),
        effect.batch([
          load_effect(schedules_reg),
          load_runs_effect(schedules_reg, id),
        ]),
        None,
      )
    }

    RunNowDone(_id, Error(err)) -> #(
      State(..state, busy: False, error: Some(err)),
      effect.none(),
      None,
    )

    DeleteArmed(id) -> #(
      State(..state, confirm_delete: Some(id)),
      effect.none(),
      None,
    )

    DeleteCancelled -> #(
      State(..state, confirm_delete: None),
      effect.none(),
      None,
    )

    DeleteConfirmed(id) ->
      case schedules_reg {
        None -> #(state, effect.none(), None)
        Some(reg) -> {
          let eff =
            effect.from(fn(dispatch) {
              let res = case
                rescue.rescue(fn() {
                  schedule_registry.delete_schedule(reg, id)
                })
              {
                Ok(Ok(Nil)) -> Ok(Nil)
                Ok(Error(e)) -> Error(schedule_registry.describe(e))
                Error(_) -> Error("schedule registry unavailable")
              }
              dispatch(Deleted(id, res))
            })
          #(
            State(..state, busy: True, confirm_delete: None, error: None),
            eff,
            None,
          )
        }
      }

    Deleted(id, Ok(Nil)) -> #(
      State(
        ..state,
        busy: False,
        status: Some("Deleted schedule."),
        expanded_id: case state.expanded_id == Some(id) {
          True -> None
          False -> state.expanded_id
        },
      ),
      load_effect(schedules_reg),
      None,
    )

    Deleted(_id, Error(err)) -> #(
      State(..state, busy: False, error: Some(err)),
      effect.none(),
      None,
    )

    ToggleHistory(id) ->
      case state.expanded_id == Some(id) {
        True -> #(State(..state, expanded_id: None), effect.none(), None)
        False -> #(
          State(..state, expanded_id: Some(id)),
          load_runs_effect(schedules_reg, id),
          None,
        )
      }

    RunsLoaded(id, Ok(runs)) -> #(
      State(..state, runs: dict.insert(state.runs, id, runs)),
      effect.none(),
      None,
    )

    RunsLoaded(_id, Error(err)) -> #(
      State(..state, error: Some("could not load run history: " <> err)),
      effect.none(),
      None,
    )

    OpenThreadClicked(tid) -> #(state, effect.none(), Some(tid))

    NoticeDismissed -> #(
      State(..state, status: None, error: None),
      effect.none(),
      None,
    )
  }
}

fn load_runs_effect(
  schedules_reg: Option(Subject(schedule_registry.Msg)),
  schedule_id: String,
) -> Effect(Msg) {
  case schedules_reg {
    None -> effect.none()
    Some(reg) ->
      effect.from(fn(dispatch) {
        let res = case
          rescue.rescue(fn() {
            schedule_registry.list_runs(reg, schedule_id, 20)
          })
        {
          Ok(Ok(runs)) -> Ok(runs)
          Ok(Error(e)) -> Error(schedule_registry.describe(e))
          Error(_) -> Error("schedule registry unavailable")
        }
        dispatch(RunsLoaded(schedule_id, res))
      })
  }
}

fn map_form(state: State, f: fn(ScheduleForm) -> ScheduleForm) -> State {
  case state.form {
    None -> state
    Some(form) -> State(..state, form: Some(f(form)))
  }
}

// ---------------------------------------------------------------------------
// View (Pico-first, hostile-text safe)
// ---------------------------------------------------------------------------

pub fn view(
  state: State,
  bots: List(Bot),
  projects: List(Project),
  active: Bool,
) -> Element(Msg) {
  html.section(
    [
      attr.id("schedules-panel"),
      attr.class("settings-panel"),
      attr.role("tabpanel"),
      attr.aria("labelledby", "tab-schedules"),
      attr.hidden(!active),
    ],
    [
      html.header([attr.class("settings-sec-head")], [
        html.div([], [
          html.h2([], [html.text("Schedules")]),
          html.p([attr.class("settings-sec-sub")], [
            html.text(
              "Run bots automatically on a 5-field cron schedule or at a one-shot timestamp.",
            ),
          ]),
        ]),
        html.div([attr.class("schedule-sec-actions")], [
          html.button(
            [
              attr.type_("button"),
              attr.class("ctl"),
              attr.disabled(state.busy),
              event.on_click(LoadRequested),
            ],
            [html.text("Refresh")],
          ),
          html.button(
            [
              attr.id("add-schedule"),
              attr.type_("button"),
              attr.class("settings-add-btn"),
              attr.disabled(state.busy || bots == []),
              event.on_click(OpenCreateForm),
            ],
            [html.text("New schedule")],
          ),
        ]),
      ]),
      case state.status {
        Some(msg) ->
          html.div([attr.class("note"), attr.role("status")], [
            html.span([], [html.text(msg)]),
            html.button(
              [
                attr.type_("button"),
                attr.class("ctl"),
                event.on_click(NoticeDismissed),
              ],
              [html.text("Dismiss")],
            ),
          ])
        None -> element.none()
      },
      case state.error {
        Some(msg) ->
          html.div([attr.class("note err"), attr.role("alert")], [
            html.span([], [html.text(msg)]),
            html.button(
              [
                attr.type_("button"),
                attr.class("ctl"),
                event.on_click(NoticeDismissed),
              ],
              [html.text("Dismiss")],
            ),
          ])
        None -> element.none()
      },
      case state.form {
        Some(form) ->
          view_form(form, bots, projects, state.timezones, state.busy)
        None -> element.none()
      },
      case state.load_error {
        Some(err) ->
          html.div([attr.class("note err"), attr.role("alert")], [
            html.text("Could not load schedules: " <> err),
          ])
        None -> element.none()
      },
      case state.loaded, state.load_error, state.schedules {
        False, _, _ ->
          html.p([attr.class("muted")], [html.text("Loading schedules…")])
        True, Some(_), [] -> element.none()
        True, _, [] ->
          html.p([attr.class("muted")], [
            html.text(
              "No schedules yet. Create one to run a bot automatically on a cron or one-shot trigger.",
            ),
          ])
        True, _, rows ->
          html.div(
            [attr.class("provider-list")],
            list.map(rows, fn(sch) {
              view_schedule_row(state, sch, bots, projects)
            }),
          )
      },
    ],
  )
}

fn view_schedule_row(
  state: State,
  sch: Schedule,
  bots: List(Bot),
  projects: List(Project),
) -> Element(Msg) {
  let is_running = list.contains(state.active_ids, sch.id)
  let is_expanded = state.expanded_id == Some(sch.id)
  let is_confirming_delete = state.confirm_delete == Some(sch.id)
  let bot_label = case list.find(bots, fn(b) { b.id == sch.bot_id }) {
    Ok(b) -> b.name
    Error(_) -> sch.bot_id
  }
  let trigger_summary = case sch.trigger {
    Cron(expr) -> expr <> " (" <> sch.timezone <> ")"
    Once(ts) ->
      "Once at " <> format_utc_stamp(ts) <> " (" <> sch.timezone <> ")"
  }
  let mode_label = case sch.thread_mode {
    PerRun -> "Per run"
    Persistent -> "Persistent"
  }
  html.div(
    [
      attr.class("provider-row schedule-row"),
      attr.data("schedule-id", sch.id),
    ],
    [
      html.div([attr.class("provider-main")], [
        html.div([attr.class("provider-head")], [
          html.strong([attr.class("provider-name")], [html.text(sch.name)]),
          html.span([attr.class("badge")], [html.text(bot_label)]),
          case sch.project_slug {
            Some(slug) -> {
              let proj_name = case
                list.find(projects, fn(p) { p.slug == slug })
              {
                Ok(p) -> p.name
                Error(_) -> slug
              }
              html.span([attr.class("project-badge")], [html.text(proj_name)])
            }
            None -> element.none()
          },
          html.span([attr.class("badge")], [html.text(mode_label)]),
          html.span(
            [
              attr.class(case sch.enabled {
                True -> "badge ok"
                False -> "badge"
              }),
            ],
            [
              html.text(case sch.enabled {
                True -> "Enabled"
                False -> "Paused"
              }),
            ],
          ),
        ]),
        html.div([attr.class("provider-sub mono-meta")], [
          html.span([], [html.text(trigger_summary)]),
          case sch.next_run_at {
            Some(ts) ->
              html.span([], [html.text(" · Next: " <> format_utc_stamp(ts))])
            None -> element.none()
          },
          case sch.last_run_at {
            Some(ts) ->
              html.span([], [html.text(" · Last: " <> format_utc_stamp(ts))])
            None -> element.none()
          },
        ]),
        html.p([attr.class("provider-sub schedule-prompt")], [
          html.text(sch.prompt),
        ]),
      ]),
      case sch.disabled_reason {
        Some(reason) ->
          html.div([attr.class("note err"), attr.role("alert")], [
            html.text("Auto-disabled: " <> reason),
          ])
        None -> element.none()
      },
      html.div([attr.class("row-controls")], [
        html.button(
          [
            attr.type_("button"),
            attr.class("ctl"),
            attr.disabled(state.busy),
            event.on_click(ToggleEnabled(sch.id, !sch.enabled)),
          ],
          [
            html.text(case sch.enabled {
              True -> "Disable"
              False -> "Enable"
            }),
          ],
        ),
        html.button(
          [
            attr.type_("button"),
            attr.class("ctl"),
            attr.disabled(state.busy || is_running),
            event.on_click(RunNowClicked(sch.id)),
          ],
          [
            html.text(case is_running {
              True -> "Running…"
              False -> "Run now"
            }),
          ],
        ),
        html.button(
          [
            attr.type_("button"),
            attr.class("ctl"),
            attr.disabled(state.busy),
            event.on_click(ToggleHistory(sch.id)),
          ],
          [
            html.text(case is_expanded {
              True -> "Hide history"
              False -> "History"
            }),
          ],
        ),
        html.button(
          [
            attr.type_("button"),
            attr.class("ctl"),
            attr.disabled(state.busy),
            event.on_click(OpenEditForm(sch)),
          ],
          [html.text("Edit")],
        ),
        html.button(
          [
            attr.type_("button"),
            attr.class("ctl danger-quiet"),
            attr.disabled(state.busy || is_confirming_delete),
            event.on_click(DeleteArmed(sch.id)),
          ],
          [html.text("Delete")],
        ),
      ]),
      case is_confirming_delete {
        False -> element.none()
        True ->
          html.div([attr.class("confirm-delete")], [
            html.button(
              [
                attr.type_("button"),
                attr.class("danger"),
                attr.disabled(state.busy),
                event.on_click(DeleteConfirmed(sch.id)),
              ],
              [html.text("Confirm delete")],
            ),
            html.button(
              [
                attr.type_("button"),
                event.on_click(DeleteCancelled),
              ],
              [html.text("Cancel")],
            ),
          ])
      },
      case is_expanded {
        False -> element.none()
        True ->
          view_run_history(result.unwrap(dict.get(state.runs, sch.id), []))
      },
    ],
  )
}

fn view_run_history(runs: List(ScheduleRun)) -> Element(Msg) {
  html.div([attr.class("schedule-runs")], [
    html.h4([], [html.text("Recent runs")]),
    case runs {
      [] -> html.p([attr.class("muted")], [html.text("No runs recorded yet.")])
      items ->
        html.div([attr.class("schedule-runs-wrap")], [
          html.table([attr.class("schedule-runs-table")], [
            html.thead([], [
              html.tr([], [
                html.th([], [html.text("Status")]),
                html.th([], [html.text("Trigger")]),
                html.th([], [html.text("Started")]),
                html.th([], [html.text("Duration")]),
                html.th([], [html.text("Thread / Notes")]),
              ]),
            ]),
            html.tbody(
              [],
              list.map(items, fn(r) {
                let dur = case r.finished_at {
                  Some(fin) ->
                    int.to_string(int.max(0, fin - r.started_at)) <> "s"
                  None -> "running…"
                }
                html.tr([], [
                  html.td([], [
                    html.span([attr.class("badge")], [
                      html.text(schedule.run_status_to_string(r.status)),
                    ]),
                  ]),
                  html.td([], [
                    html.text(case r.trigger {
                      Scheduled -> "scheduled"
                      Manual -> "manual"
                    }),
                  ]),
                  html.td([attr.class("mono-meta")], [
                    html.text(format_utc_stamp(r.started_at)),
                  ]),
                  html.td([attr.class("mono-meta")], [html.text(dur)]),
                  html.td([], [
                    case r.thread_id {
                      Some(tid) ->
                        html.button(
                          [
                            attr.type_("button"),
                            attr.class("ctl mono-meta"),
                            event.on_click(OpenThreadClicked(tid)),
                          ],
                          [html.text("Open thread " <> tid)],
                        )
                      None -> element.none()
                    },
                    case r.error {
                      Some(err) ->
                        html.span([attr.class("muted")], [
                          html.text(" " <> err),
                        ])
                      None -> element.none()
                    },
                  ]),
                ])
              }),
            ),
          ]),
        ])
    },
  ])
}

fn view_form(
  form: ScheduleForm,
  bots: List(Bot),
  projects: List(Project),
  timezones: List(String),
  busy: Bool,
) -> Element(Msg) {
  let heading = case form.editing_id {
    None -> "New schedule"
    Some(_) -> "Edit schedule"
  }
  let active_projects = list.filter(projects, fn(p) { !project.is_archived(p) })
  html.div([attr.class("provider-form schedule-form")], [
    html.h3([], [html.text(heading)]),
    case form.form_error {
      Some(err) ->
        html.div([attr.class("note err"), attr.role("alert")], [html.text(err)])
      None -> element.none()
    },
    html.form([event.on_submit(fn(_) { FormSubmitted })], [
      html.label([], [
        html.text("Name"),
        html.input([
          attr.type_("text"),
          attr.name("name"),
          attr.required(True),
          attr.value(form.name),
          attr.placeholder("Daily standup digest"),
          on_value_input(FormNameChanged),
        ]),
      ]),
      html.div([attr.class("form-grid-2")], [
        html.label([], [
          html.text("Bot"),
          html.select(
            [attr.name("bot_id"), on_value_change(FormBotChanged)],
            list.map(bots, fn(b) {
              html.option(
                [attr.value(b.id), attr.selected(b.id == form.bot_id)],
                b.name,
              )
            }),
          ),
        ]),
        html.label([], [
          html.text("Project (optional)"),
          html.select(
            [attr.name("project_slug"), on_value_change(FormProjectChanged)],
            [
              html.option(
                [attr.value(""), attr.selected(form.project_slug == "")],
                "No project",
              ),
              ..list.map(active_projects, fn(p) {
                html.option(
                  [
                    attr.value(p.slug),
                    attr.selected(p.slug == form.project_slug),
                  ],
                  p.name,
                )
              })
            ],
          ),
        ]),
      ]),
      html.label([], [
        html.text("Prompt"),
        html.textarea(
          [
            attr.name("prompt"),
            attr.rows(3),
            attr.required(True),
            attr.placeholder("Summarize open issues and recent CI runs."),
            on_value_input(FormPromptChanged),
          ],
          form.prompt,
        ),
      ]),
      html.div([attr.class("form-grid-2")], [
        html.label([], [
          html.text("Trigger"),
          html.select(
            [
              attr.name("trigger_kind"),
              on_value_change(FormTriggerKindChanged),
            ],
            [
              html.option(
                [attr.value("cron"), attr.selected(form.trigger_kind == "cron")],
                "Cron (recurring)",
              ),
              html.option(
                [attr.value("once"), attr.selected(form.trigger_kind == "once")],
                "One-shot",
              ),
            ],
          ),
        ]),
        html.label([], [
          html.text("Timezone"),
          html.select(
            [attr.name("timezone"), on_value_change(FormTimezoneChanged)],
            list.map(timezones, fn(tz) {
              html.option(
                [attr.value(tz), attr.selected(tz == form.timezone)],
                tz,
              )
            }),
          ),
        ]),
      ]),
      case form.trigger_kind {
        "once" ->
          html.label([], [
            html.text("Run at (local to selected timezone)"),
            html.input([
              attr.type_("datetime-local"),
              attr.name("run_at_local"),
              attr.value(form.run_at_local),
              on_value_input(FormRunAtChanged),
            ]),
          ])
        _ ->
          html.div([], [
            html.label([], [
              html.text("Cron expression (minute hour dom month dow)"),
              html.input([
                attr.type_("text"),
                attr.name("cron_expr"),
                attr.class("mono-input"),
                attr.value(form.cron_expr),
                attr.placeholder("0 9 * * MON-FRI"),
                on_value_input(FormCronChanged),
              ]),
            ]),
            case form.cron_preview {
              Ok(times) ->
                html.small([attr.class("muted mono-meta")], [
                  html.text(
                    "Next runs ("
                    <> form.timezone
                    <> "): "
                    <> string.join(times, " · "),
                  ),
                ])
              Error(err) ->
                html.small([attr.class("field-error")], [html.text(err)])
            },
          ])
      },
      html.div([attr.class("form-grid-2")], [
        html.label([], [
          html.text("Thread mode"),
          html.select(
            [
              attr.name("thread_mode"),
              on_value_change(FormThreadModeChanged),
            ],
            [
              html.option(
                [
                  attr.value("per_run"),
                  attr.selected(form.thread_mode == "per_run"),
                ],
                "Fresh thread per run",
              ),
              html.option(
                [
                  attr.value("persistent"),
                  attr.selected(form.thread_mode == "persistent"),
                ],
                "Persistent thread",
              ),
            ],
          ),
        ]),
        case form.thread_mode {
          "per_run" ->
            html.label([], [
              html.text("Auto-archive after N runs (optional)"),
              html.input([
                attr.type_("number"),
                attr.min("1"),
                attr.name("auto_archive"),
                attr.value(form.auto_archive),
                attr.placeholder("Keep all"),
                on_value_input(FormAutoArchiveChanged),
              ]),
            ])
          _ -> element.none()
        },
      ]),
      html.label([attr.class("checkbox-field")], [
        html.input([
          attr.type_("checkbox"),
          attr.checked(form.enabled),
          on_checked_change(FormEnabledChanged),
        ]),
        html.text(" Enabled"),
      ]),
      html.div([attr.class("provider-form-buttons")], [
        html.button([attr.type_("submit"), attr.disabled(busy)], [
          html.text("Save schedule"),
        ]),
        html.button(
          [
            attr.type_("button"),
            event.on_click(CloseForm),
          ],
          [html.text("Cancel")],
        ),
      ]),
    ]),
  ])
}

// ---------------------------------------------------------------------------
// Form parsing, cron preview & timestamp helpers
// ---------------------------------------------------------------------------

fn on_value_input(to_msg: fn(String) -> Msg) -> attr.Attribute(Msg) {
  let decoder =
    decode.at(["target", "value"], decode.string) |> decode.map(to_msg)
  event.on("input", decoder) |> server_component.include(["target.value"])
}

fn on_value_change(to_msg: fn(String) -> Msg) -> attr.Attribute(Msg) {
  let decoder =
    decode.at(["target", "value"], decode.string) |> decode.map(to_msg)
  event.on("change", decoder) |> server_component.include(["target.value"])
}

fn on_checked_change(to_msg: fn(Bool) -> Msg) -> attr.Attribute(Msg) {
  let decoder =
    decode.at(["target", "checked"], decode.bool) |> decode.map(to_msg)
  event.on("change", decoder) |> server_component.include(["target.checked"])
}

fn pick_valid_tz(preferred: String, known: List(String)) -> String {
  case list.contains(known, preferred) {
    True -> preferred
    False ->
      case list.contains(known, "UTC") {
        True -> "UTC"
        False -> result.unwrap(list.first(known), "UTC")
      }
  }
}

fn cron_preview_effect(
  expr: String,
  tz: String,
  persistence: Store,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    dispatch(CronPreviewLoaded(
      expr,
      tz,
      compute_cron_preview(expr, tz, persistence),
    ))
  })
}

fn compute_cron_preview(
  expr: String,
  tz: String,
  persistence: Store,
) -> Result(List(String), String) {
  use spec <- result.try(schedule.parse_cron(expr))
  let resolver = schedule_registry.store_tz_resolver(persistence)
  let now = timing.wall_now_s()
  use epochs <- result.try(schedule.next_fires(spec, now, tz, 3, resolver))
  Ok(
    list.map(epochs, fn(ts) {
      case resolver.local_parts(ts, tz) {
        Ok(dt) -> format_local_dt(dt)
        Error(_) -> format_utc_stamp(ts)
      }
    }),
  )
}

fn parse_form_submission(
  form: ScheduleForm,
  persistence: Store,
) -> Result(schedule.ScheduleParams, String) {
  use name <- result.try(
    schedule.validate_name(form.name) |> result.map_error(schedule.describe),
  )
  use prompt <- result.try(
    schedule.validate_prompt(form.prompt) |> result.map_error(schedule.describe),
  )
  use trigger <- result.try(case form.trigger_kind {
    "once" -> {
      use ts <- result.try(parse_datetime_local(
        form.run_at_local,
        form.timezone,
        persistence,
      ))
      Ok(Once(ts))
    }
    _ -> {
      let trimmed = string.trim(form.cron_expr)
      use _ <- result.try(schedule.parse_cron(trimmed))
      Ok(Cron(trimmed))
    }
  })
  use thread_mode <- result.try(
    schedule.thread_mode_from_string(form.thread_mode)
    |> result.replace_error("Invalid thread mode"),
  )
  use auto_archive <- result.try(case string.trim(form.auto_archive) {
    "" -> Ok(None)
    raw ->
      case int.parse(raw) {
        Ok(n) if n >= 1 -> Ok(Some(n))
        _ -> Error("Auto-archive run count must be a positive integer")
      }
  })
  let project_slug = case string.trim(form.project_slug) {
    "" -> None
    s -> Some(s)
  }
  Ok(schedule.ScheduleParams(
    name: name,
    bot_id: form.bot_id,
    project_slug: project_slug,
    prompt: prompt,
    trigger: trigger,
    timezone: form.timezone,
    thread_mode: thread_mode,
    auto_archive_after_runs: auto_archive,
    enabled: form.enabled,
  ))
}

fn parse_datetime_local(
  raw: String,
  tz: String,
  persistence: Store,
) -> Result(Int, String) {
  // Format: YYYY-MM-DDTHH:MM
  case string.split(string.trim(raw), "T") {
    [date_part, time_part] ->
      case string.split(date_part, "-"), string.split(time_part, ":") {
        [ys, ms, ds], [hs, mins, ..] ->
          case
            int.parse(ys),
            int.parse(ms),
            int.parse(ds),
            int.parse(hs),
            int.parse(mins)
          {
            Ok(y), Ok(m), Ok(d), Ok(h), Ok(min) ->
              case persistence.tz_resolve_local(y, m, d, h, min, tz) {
                Ok(schedule.Unique(epoch)) -> Ok(epoch)
                Ok(schedule.Ambiguous(first, _)) -> Ok(first)
                Ok(schedule.NonExistent) ->
                  Error("Selected wall-clock time does not exist in " <> tz)
                Error(err) -> Error("Could not resolve local time: " <> err)
              }
            _, _, _, _, _ -> Error("Invalid date/time format")
          }
        _, _ -> Error("Invalid date/time format (expected YYYY-MM-DDTHH:MM)")
      }
    _ -> Error("Invalid date/time format (expected YYYY-MM-DDTHH:MM)")
  }
}

fn format_datetime_local(
  epoch_s: Int,
  tz: String,
  persistence: Store,
) -> String {
  let dt = case persistence.tz_local_parts(epoch_s, tz) {
    Ok(parts) -> parts
    Error(_) -> schedule.epoch_to_utc(epoch_s)
  }
  pad4(dt.year)
  <> "-"
  <> pad2(dt.month)
  <> "-"
  <> pad2(dt.day)
  <> "T"
  <> pad2(dt.hour)
  <> ":"
  <> pad2(dt.minute)
}

fn format_utc_stamp(epoch_s: Int) -> String {
  format_local_dt(schedule.epoch_to_utc(epoch_s)) <> " UTC"
}

fn format_local_dt(dt: schedule.LocalDateTime) -> String {
  pad4(dt.year)
  <> "-"
  <> pad2(dt.month)
  <> "-"
  <> pad2(dt.day)
  <> " "
  <> pad2(dt.hour)
  <> ":"
  <> pad2(dt.minute)
}

fn pad2(n: Int) -> String {
  let s = int.to_string(n)
  case string.length(s) < 2 {
    True -> "0" <> s
    False -> s
  }
}

fn pad4(n: Int) -> String {
  let s = int.to_string(n)
  case string.length(s) {
    1 -> "000" <> s
    2 -> "00" <> s
    3 -> "0" <> s
    _ -> s
  }
}
