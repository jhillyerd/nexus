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
  type Schedule, type ScheduleRun, Cron, Failed, Manual, Missed, Once, PerRun,
  Persistent, Running, Scheduled, Skipped, Succeeded,
}
import nexus/schedule_registry
import nexus/store.{type Store}
import nexus/support/rescue
import nexus/support/timing

pub const pending_op_watchdog_ms = 10_000

pub const load_error_prefix = "Could not load schedules: "

pub type FormField {
  NameField
  BotField
  PromptField
  TimezoneField
  CronField
  RunAtField
  AutoArchiveField
}

pub type CronPreview {
  PreviewLoading
  PreviewOk(List(String))
  PreviewInvalidTimezone
  PreviewError(String)
}

pub type RunsState {
  RunsLoading
  RunsOk(List(ScheduleRun))
  RunsFailed(String)
}

pub type PendingOp {
  SavingSchedule
  TogglingSchedule(id: String)
  TriggeringSchedule(id: String)
  DeletingSchedule(id: String)
}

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
    cron_preview: CronPreview,
    field_errors: Dict(FormField, String),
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

pub fn is_saving(state: State) -> Bool {
  dict.has_key(state.pending_ops, SavingSchedule)
}

pub fn clear_status(state: State) -> State {
  State(..state, status: None)
}

pub fn dismiss_error(state: State) -> State {
  State(..state, error: None, load_error_dismissed: True)
}

pub fn form_summary(form: ScheduleForm) -> #(String, String) {
  let tz = case string.trim(form.timezone) {
    "" -> "UTC"
    s -> s
  }
  let mode = case string.trim(form.thread_mode) {
    "" -> "per_run"
    s -> s
  }
  case form.trigger_kind {
    "once" -> {
      let local = case string.trim(form.run_at_local) {
        "" -> "unset"
        s -> s
      }
      #("once · " <> local <> " · " <> tz <> " · " <> mode, "once · " <> tz)
    }
    _ -> {
      let expr = case string.trim(form.cron_expr) {
        "" -> "unset"
        s -> s
      }
      #("cron · " <> expr <> " · " <> tz <> " · " <> mode, "cron · " <> tz)
    }
  }
}

pub type State {
  State(
    schedules: List(Schedule),
    loaded: Bool,
    retrying: Bool,
    load_error: Option(String),
    load_error_dismissed: Bool,
    timezones: List(String),
    active_ids: List(String),
    expanded_id: Option(String),
    runs: Dict(String, RunsState),
    formatted_stamps: Dict(#(Int, String), String),
    form: Option(ScheduleForm),
    confirm_delete: Option(String),
    pending_ops: Dict(PendingOp, Int),
    pending_op_gen: Int,
    status: Option(String),
    error: Option(String),
  )
}

pub fn initial() -> State {
  State(
    schedules: [],
    loaded: False,
    retrying: False,
    load_error: None,
    load_error_dismissed: False,
    timezones: ["UTC"],
    active_ids: [],
    expanded_id: None,
    runs: dict.new(),
    formatted_stamps: dict.new(),
    form: None,
    confirm_delete: None,
    pending_ops: dict.new(),
    pending_op_gen: 0,
    status: None,
    error: None,
  )
}

pub type Msg {
  LoadRequested
  RegistryChanged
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
  Saved(gen: Int, result: Result(Schedule, String))
  ToggleEnabled(id: String, enabled: Bool)
  Toggled(gen: Int, id: String, result: Result(Schedule, String))
  RunNowClicked(id: String)
  RunNowDone(gen: Int, id: String, result: Result(ScheduleRun, String))
  DeleteArmed(id: String)
  DeleteCancelled
  DeleteConfirmed(id: String)
  Deleted(gen: Int, id: String, result: Result(Nil, String))
  ToggleHistory(id: String)
  RetryRuns(id: String)
  RunsLoaded(id: String, result: Result(List(ScheduleRun), String))
  StampsFormatted(stamps: Dict(#(Int, String), String))
  OpenThreadClicked(thread_id: String)
  GoToBotsClicked
  PendingOpTimedOut(op: PendingOp, gen: Int)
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
  tab_active: Bool,
) -> #(State, Effect(Msg), Option(String)) {
  case msg {
    LoadRequested -> {
      let runs_eff = case state.expanded_id {
        Some(exp_id) -> load_runs_effect(schedules_reg, exp_id)
        None -> effect.none()
      }
      #(
        State(..state, retrying: True, load_error_dismissed: False),
        effect.batch([load_effect(schedules_reg), runs_eff]),
        None,
      )
    }

    RegistryChanged ->
      case tab_active {
        False -> #(state, effect.none(), None)
        True -> {
          let runs_eff = case state.expanded_id {
            Some(exp_id) -> load_runs_effect(schedules_reg, exp_id)
            None -> effect.none()
          }
          #(state, effect.batch([load_effect(schedules_reg), runs_eff]), None)
        }
      }

    Loaded(Ok(#(items, tzs, active))) -> {
      let #(kept_stamps, missing_keys) =
        partition_schedule_stamps(items, state.runs, state.formatted_stamps)
      let stamps_eff = format_stamps_effect(missing_keys, persistence)
      #(
        State(
          ..state,
          schedules: items,
          loaded: True,
          retrying: False,
          load_error: None,
          load_error_dismissed: False,
          timezones: case tzs {
            [] -> ["UTC"]
            xs -> xs
          },
          active_ids: active,
          formatted_stamps: kept_stamps,
        ),
        stamps_eff,
        None,
      )
    }

    Loaded(Error(err)) -> #(
      State(
        ..state,
        loaded: True,
        retrying: False,
        load_error: Some(err),
        load_error_dismissed: False,
      ),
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
          cron_preview: PreviewLoading,
          field_errors: dict.new(),
          form_error: None,
          dirty: False,
        )
      #(
        State(
          ..state,
          form: Some(form),
          confirm_delete: None,
          status: None,
          error: None,
        ),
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
          cron_preview: case tk {
            "once" -> PreviewOk([])
            _ -> PreviewLoading
          },
          field_errors: dict.new(),
          form_error: None,
          dirty: False,
        )
      let preview_eff = case tk {
        "once" -> effect.none()
        _ -> cron_preview_effect(cron_s, sch.timezone, persistence)
      }
      #(
        State(
          ..state,
          form: Some(form),
          confirm_delete: None,
          status: None,
          error: None,
        ),
        preview_eff,
        None,
      )
    }

    CloseForm -> #(State(..state, form: None), effect.none(), None)

    FormNameChanged(v) -> #(
      map_form(state, fn(f) {
        ScheduleForm(
          ..f,
          name: v,
          field_errors: dict.delete(f.field_errors, NameField),
          form_error: None,
          dirty: True,
        )
      }),
      effect.none(),
      None,
    )

    FormBotChanged(v) -> #(
      map_form(state, fn(f) {
        ScheduleForm(
          ..f,
          bot_id: v,
          field_errors: dict.delete(f.field_errors, BotField),
          form_error: None,
          dirty: True,
        )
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
        ScheduleForm(
          ..f,
          prompt: v,
          field_errors: dict.delete(f.field_errors, PromptField),
          form_error: None,
          dirty: True,
        )
      }),
      effect.none(),
      None,
    )

    FormTriggerKindChanged(v) ->
      case state.form {
        None -> #(state, effect.none(), None)
        Some(f) -> {
          let updated =
            ScheduleForm(
              ..f,
              trigger_kind: v,
              field_errors: f.field_errors
                |> dict.delete(CronField)
                |> dict.delete(RunAtField),
              form_error: None,
              dirty: True,
            )
          let #(preview, eff) =
            refresh_cron_preview(updated, state.timezones, persistence)
          #(
            State(
              ..state,
              form: Some(ScheduleForm(..updated, cron_preview: preview)),
            ),
            eff,
            None,
          )
        }
      }

    FormCronChanged(v) ->
      case state.form {
        None -> #(state, effect.none(), None)
        Some(f) -> {
          let updated =
            ScheduleForm(
              ..f,
              cron_expr: v,
              field_errors: dict.delete(f.field_errors, CronField),
              form_error: None,
              dirty: True,
            )
          let #(preview, eff) =
            refresh_cron_preview(updated, state.timezones, persistence)
          #(
            State(
              ..state,
              form: Some(ScheduleForm(..updated, cron_preview: preview)),
            ),
            eff,
            None,
          )
        }
      }

    FormRunAtChanged(v) -> #(
      map_form(state, fn(f) {
        ScheduleForm(
          ..f,
          run_at_local: v,
          field_errors: dict.delete(f.field_errors, RunAtField),
          form_error: None,
          dirty: True,
        )
      }),
      effect.none(),
      None,
    )

    FormTimezoneChanged(v) ->
      case state.form {
        None -> #(state, effect.none(), None)
        Some(f) -> {
          let updated =
            ScheduleForm(
              ..f,
              timezone: v,
              field_errors: f.field_errors
                |> dict.delete(TimezoneField)
                |> dict.delete(RunAtField),
              form_error: None,
              dirty: True,
            )
          let #(preview, eff) =
            refresh_cron_preview(updated, state.timezones, persistence)
          #(
            State(
              ..state,
              form: Some(ScheduleForm(..updated, cron_preview: preview)),
            ),
            eff,
            None,
          )
        }
      }

    CronPreviewLoaded(expr, tz, res) -> #(
      map_form(state, fn(f) {
        case f.cron_expr == expr && string.trim(f.timezone) == tz {
          True ->
            ScheduleForm(..f, cron_preview: case res {
              Ok(times) -> PreviewOk(times)
              Error(err) -> PreviewError(err)
            })
          False -> f
        }
      }),
      effect.none(),
      None,
    )

    FormThreadModeChanged(v) -> #(
      map_form(state, fn(f) {
        ScheduleForm(
          ..f,
          thread_mode: v,
          field_errors: case v {
            "per_run" -> f.field_errors
            _ -> dict.delete(f.field_errors, AutoArchiveField)
          },
          form_error: None,
          dirty: True,
        )
      }),
      effect.none(),
      None,
    )

    FormAutoArchiveChanged(v) -> #(
      map_form(state, fn(f) {
        ScheduleForm(
          ..f,
          auto_archive: v,
          field_errors: dict.delete(f.field_errors, AutoArchiveField),
          form_error: None,
          dirty: True,
        )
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
      case
        dict.has_key(state.pending_ops, SavingSchedule),
        state.form,
        schedules_reg
      {
        True, _, _ | _, None, _ -> #(state, effect.none(), None)
        False, Some(form), maybe_reg ->
          case
            validate_form_submission(form, bots, state.timezones, persistence)
          {
            Error(field_errs) -> #(
              map_form(state, fn(f) {
                ScheduleForm(..f, field_errors: field_errs, form_error: None)
              }),
              effect.none(),
              None,
            )
            Ok(params) ->
              case maybe_reg {
                None -> #(
                  map_form(state, fn(f) {
                    ScheduleForm(
                      ..f,
                      field_errors: dict.new(),
                      form_error: Some("scheduler is not enabled"),
                    )
                  }),
                  effect.none(),
                  None,
                )
                Some(reg) -> {
                  let build_eff = fn(gen) {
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
                      dispatch(Saved(gen, res))
                    })
                  }
                  let cleared =
                    map_form(state, fn(f) {
                      ScheduleForm(
                        ..f,
                        field_errors: dict.new(),
                        form_error: None,
                      )
                    })
                  arm_pending(cleared, SavingSchedule, build_eff)
                }
              }
          }
      }

    Saved(gen, Ok(sch)) ->
      case matches_pending(state, SavingSchedule, gen) {
        True -> #(
          State(
            ..clear_pending(state, SavingSchedule),
            form: None,
            status: Some("Saved schedule \"" <> sch.name <> "\"."),
            error: None,
          ),
          load_effect(schedules_reg),
          None,
        )
        False -> #(state, load_effect(schedules_reg), None)
      }

    Saved(gen, Error(err)) ->
      case matches_pending(state, SavingSchedule, gen) {
        False -> #(state, effect.none(), None)
        True -> {
          let base = clear_pending(state, SavingSchedule)
          let next = case base.form {
            Some(_) ->
              map_form(base, fn(f) {
                case classify_server_error(err, f.trigger_kind) {
                  Some(field) ->
                    ScheduleForm(
                      ..f,
                      field_errors: dict.insert(f.field_errors, field, err),
                      form_error: None,
                    )
                  None -> ScheduleForm(..f, form_error: Some(err))
                }
              })
            None -> State(..base, error: Some(err))
          }
          #(next, effect.none(), None)
        }
      }

    ToggleEnabled(id, enabled) ->
      case
        dict.has_key(state.pending_ops, TogglingSchedule(id)),
        schedules_reg
      {
        True, _ | _, None -> #(state, effect.none(), None)
        False, Some(reg) -> {
          let build_eff = fn(gen) {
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
              dispatch(Toggled(gen, id, res))
            })
          }
          arm_pending(state, TogglingSchedule(id), build_eff)
        }
      }

    Toggled(gen, id, Ok(sch)) ->
      case matches_pending(state, TogglingSchedule(id), gen) {
        True -> {
          let verb = case sch.enabled {
            True -> "Enabled"
            False -> "Disabled"
          }
          #(
            State(
              ..clear_pending(state, TogglingSchedule(id)),
              status: Some(verb <> " schedule \"" <> sch.name <> "\"."),
              error: None,
            ),
            load_effect(schedules_reg),
            None,
          )
        }
        False -> #(state, load_effect(schedules_reg), None)
      }

    Toggled(gen, id, Error(err)) ->
      case matches_pending(state, TogglingSchedule(id), gen) {
        True -> #(
          State(..clear_pending(state, TogglingSchedule(id)), error: Some(err)),
          effect.none(),
          None,
        )
        False -> #(state, effect.none(), None)
      }

    RunNowClicked(id) ->
      case
        dict.has_key(state.pending_ops, TriggeringSchedule(id)),
        schedules_reg
      {
        True, _ | _, None -> #(state, effect.none(), None)
        False, Some(reg) -> {
          let build_eff = fn(gen) {
            effect.from(fn(dispatch) {
              let res = case
                rescue.rescue(fn() { schedule_registry.run_now(reg, id) })
              {
                Ok(Ok(r)) -> Ok(r)
                Ok(Error(e)) -> Error(schedule_registry.describe(e))
                Error(_) -> Error("schedule registry unavailable")
              }
              dispatch(RunNowDone(gen, id, res))
            })
          }
          arm_pending(state, TriggeringSchedule(id), build_eff)
        }
      }

    RunNowDone(gen, id, Ok(run)) ->
      case matches_pending(state, TriggeringSchedule(id), gen) {
        True -> {
          let msg = case run.status, schedule_name_by_id(state.schedules, id) {
            Skipped, Some(name) ->
              "Skipped run for \""
              <> name
              <> "\": "
              <> option.unwrap(run.error, "already running")
            Skipped, None ->
              "Run skipped: " <> option.unwrap(run.error, "already running")
            _, Some(name) -> "Triggered run for \"" <> name <> "\"."
            _, None -> "Triggered schedule run."
          }
          #(
            State(
              ..clear_pending(state, TriggeringSchedule(id)),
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
        False -> #(state, load_effect(schedules_reg), None)
      }

    RunNowDone(gen, id, Error(err)) ->
      case matches_pending(state, TriggeringSchedule(id), gen) {
        True -> #(
          State(
            ..clear_pending(state, TriggeringSchedule(id)),
            error: Some(err),
          ),
          effect.none(),
          None,
        )
        False -> #(state, effect.none(), None)
      }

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
      case
        dict.has_key(state.pending_ops, DeletingSchedule(id)),
        schedules_reg
      {
        True, _ | _, None -> #(state, effect.none(), None)
        False, Some(reg) -> {
          let build_eff = fn(gen) {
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
              dispatch(Deleted(gen, id, res))
            })
          }
          arm_pending(
            State(..state, confirm_delete: None),
            DeletingSchedule(id),
            build_eff,
          )
        }
      }

    Deleted(gen, id, Ok(Nil)) ->
      case matches_pending(state, DeletingSchedule(id), gen) {
        True -> {
          let status_msg = case schedule_name_by_id(state.schedules, id) {
            Some(name) -> "Deleted schedule \"" <> name <> "\"."
            None -> "Deleted schedule."
          }
          #(
            State(
              ..clear_pending(state, DeletingSchedule(id)),
              status: Some(status_msg),
              expanded_id: case state.expanded_id == Some(id) {
                True -> None
                False -> state.expanded_id
              },
            ),
            load_effect(schedules_reg),
            None,
          )
        }
        False -> #(state, load_effect(schedules_reg), None)
      }

    Deleted(gen, id, Error(err)) ->
      case matches_pending(state, DeletingSchedule(id), gen) {
        True -> #(
          State(..clear_pending(state, DeletingSchedule(id)), error: Some(err)),
          effect.none(),
          None,
        )
        False -> #(state, effect.none(), None)
      }

    ToggleHistory(id) ->
      case state.expanded_id == Some(id) {
        True -> #(State(..state, expanded_id: None), effect.none(), None)
        False -> {
          let next_runs = case dict.get(state.runs, id) {
            Ok(RunsOk(_)) -> state.runs
            _ -> dict.insert(state.runs, id, RunsLoading)
          }
          #(
            State(..state, expanded_id: Some(id), runs: next_runs),
            load_runs_effect(schedules_reg, id),
            None,
          )
        }
      }

    RetryRuns(id) -> #(
      State(..state, runs: dict.insert(state.runs, id, RunsLoading)),
      load_runs_effect(schedules_reg, id),
      None,
    )

    RunsLoaded(id, Ok(runs)) -> {
      let missing_keys = case list.find(state.schedules, fn(s) { s.id == id }) {
        Ok(sch) ->
          collect_missing_run_keys(runs, sch.timezone, state.formatted_stamps)
        Error(_) -> []
      }
      #(
        State(..state, runs: dict.insert(state.runs, id, RunsOk(runs))),
        format_stamps_effect(missing_keys, persistence),
        None,
      )
    }

    RunsLoaded(id, Error(err)) -> #(
      State(..state, runs: dict.insert(state.runs, id, RunsFailed(err))),
      effect.none(),
      None,
    )

    StampsFormatted(resolved) -> #(
      State(
        ..state,
        formatted_stamps: dict.merge(state.formatted_stamps, resolved),
      ),
      effect.none(),
      None,
    )

    OpenThreadClicked(tid) -> #(state, effect.none(), Some(tid))

    GoToBotsClicked -> #(state, effect.none(), None)

    PendingOpTimedOut(op, gen) ->
      case matches_pending(state, op, gen) {
        True -> {
          let cleared = clear_pending(state, op)
          let reason = "Operation timed out — please retry."
          case op, cleared.form {
            SavingSchedule, Some(_) -> #(
              map_form(cleared, fn(f) {
                ScheduleForm(..f, form_error: Some(reason))
              }),
              effect.none(),
              None,
            )
            _, _ -> #(
              State(..cleared, error: Some(reason)),
              effect.none(),
              None,
            )
          }
        }
        False -> #(state, effect.none(), None)
      }

    NoticeDismissed -> #(
      State(..state, status: None, error: None, load_error_dismissed: True),
      effect.none(),
      None,
    )
  }
}

fn arm_pending(
  state: State,
  op: PendingOp,
  build_eff: fn(Int) -> Effect(Msg),
) -> #(State, Effect(Msg), Option(String)) {
  let gen = state.pending_op_gen + 1
  #(
    State(
      ..state,
      pending_ops: dict.insert(state.pending_ops, op, gen),
      pending_op_gen: gen,
      status: None,
      error: None,
    ),
    effect.batch([build_eff(gen), watchdog_effect(op, gen)]),
    None,
  )
}

fn matches_pending(state: State, op: PendingOp, gen: Int) -> Bool {
  dict.get(state.pending_ops, op) == Ok(gen)
}

fn clear_pending(state: State, op: PendingOp) -> State {
  State(..state, pending_ops: dict.delete(state.pending_ops, op))
}

fn watchdog_effect(op: PendingOp, gen: Int) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      process.sleep(pending_op_watchdog_ms)
      dispatch(PendingOpTimedOut(op, gen))
    })
    Nil
  })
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

fn schedule_name_by_id(
  schedules: List(Schedule),
  id: String,
) -> Option(String) {
  list.find(schedules, fn(s) { s.id == id })
  |> result.map(fn(s) { s.name })
  |> option.from_result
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
    view_list(state, bots, projects),
  )
}

pub fn view_list(
  state: State,
  bots: List(Bot),
  projects: List(Project),
) -> List(Element(Msg)) {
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
      html.button(
        [
          attr.id("add-schedule"),
          attr.type_("button"),
          attr.class("settings-add-btn"),
          attr.disabled(bots == []),
          attr.title(case bots == [] {
            True -> "Create a bot first"
            False -> "Create a new schedule"
          }),
          event.on_click(OpenCreateForm),
        ],
        [html.text("New schedule")],
      ),
    ]),
    case state.schedules, state.loaded, state.retrying, state.load_error {
      [], False, _, _ | [], _, True, _ ->
        html.p([attr.class("muted"), attr.role("status")], [
          html.text("Loading…"),
        ])
      [], True, False, Some(_) ->
        html.div([attr.class("settings-empty-row")], [
          html.p([attr.class("muted")], [
            html.text("Schedules could not be loaded."),
          ]),
          html.button(
            [
              attr.id("retry-schedules-load"),
              attr.type_("button"),
              attr.class("open-settings-btn retry-load-btn"),
              event.on_click(LoadRequested),
            ],
            [html.text("Retry")],
          ),
        ])
      [], True, False, None ->
        case bots {
          [] ->
            html.div([attr.class("settings-empty-row")], [
              html.p([attr.class("muted")], [
                html.text("No bots yet — create a bot before adding schedules."),
              ]),
              html.button(
                [
                  attr.id("go-to-bots"),
                  attr.type_("button"),
                  attr.class("open-settings-btn"),
                  event.on_click(GoToBotsClicked),
                ],
                [html.text("Go to Bots")],
              ),
            ])
          _ ->
            html.p([attr.class("muted")], [
              html.text(
                "No schedules yet. Create one to run a bot automatically on a cron or one-shot trigger.",
              ),
            ])
        }
      rows, _, _, load_err ->
        element.fragment([
          html.div(
            [attr.class("provider-list")],
            list.map(rows, fn(sch) {
              view_schedule_row(state, sch, bots, projects)
            }),
          ),
          case load_err {
            Some(_) ->
              html.div([attr.class("settings-empty-row")], [
                html.p([attr.class("muted")], [
                  html.text(
                    "The last refresh failed — showing the last known list.",
                  ),
                ]),
                html.button(
                  [
                    attr.id("retry-schedules-load"),
                    attr.type_("button"),
                    attr.class("open-settings-btn retry-load-btn"),
                    event.on_click(LoadRequested),
                  ],
                  [html.text("Retry")],
                ),
              ])
            None -> element.none()
          },
        ])
    },
  ]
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
  let is_toggling = dict.has_key(state.pending_ops, TogglingSchedule(sch.id))
  let is_triggering =
    dict.has_key(state.pending_ops, TriggeringSchedule(sch.id))
  let is_deleting = dict.has_key(state.pending_ops, DeletingSchedule(sch.id))
  let #(bot_class, bot_label) = case
    list.find(bots, fn(b) { b.id == sch.bot_id })
  {
    Ok(b) -> #("badge", b.name)
    Error(_) -> #("badge err", "Missing bot (" <> sch.bot_id <> ")")
  }
  let trigger_summary = case sch.trigger {
    Cron(expr) -> expr <> " (" <> sch.timezone <> ")"
    Once(ts) ->
      case dict.get(state.formatted_stamps, #(ts, sch.timezone)) {
        Ok(local_str) -> "Once at " <> local_str <> " (" <> sch.timezone <> ")"
        Error(_) -> "Once at " <> format_utc_stamp(ts)
      }
  }
  let mode_label = case sch.thread_mode {
    PerRun -> "Per run"
    Persistent -> "Persistent"
  }
  let #(status_class, status_label) = case sch.enabled, sch.disabled_reason {
    _, Some(_) -> #("badge err", "Auto-disabled")
    True, None -> #("badge ok", "Enabled")
    False, None -> #("badge", "Paused")
  }
  html.div(
    [
      attr.class("provider-row schedule-row"),
      attr.data("schedule-id", sch.id),
    ],
    [
      html.div([attr.class("provider-main")], [
        html.div([attr.class("provider-head")], [
          html.h3([attr.class("provider-name")], [html.text(sch.name)]),
          html.span([attr.class(bot_class)], [html.text(bot_label)]),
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
          html.span([attr.class(status_class)], [html.text(status_label)]),
        ]),
        html.div([attr.class("provider-sub mono-meta")], [
          html.span([], [html.text(trigger_summary)]),
          case sch.next_run_at {
            Some(ts) ->
              html.span([], [
                html.text(
                  " · Next: "
                  <> lookup_schedule_stamp(
                    state.formatted_stamps,
                    ts,
                    sch.timezone,
                  ),
                ),
              ])
            None -> element.none()
          },
          case sch.last_run_at {
            Some(ts) ->
              html.span([], [
                html.text(
                  " · Last: "
                  <> lookup_schedule_stamp(
                    state.formatted_stamps,
                    ts,
                    sch.timezone,
                  ),
                ),
              ])
            None -> element.none()
          },
        ]),
        html.p([attr.class("provider-sub schedule-prompt")], [
          html.text(sch.prompt),
        ]),
      ]),
      case sch.disabled_reason {
        Some(reason) -> {
          let sep = case
            string.ends_with(reason, ".")
            || string.ends_with(reason, "!")
            || string.ends_with(reason, "?")
          {
            True -> " "
            False -> ". "
          }
          html.div([attr.class("note err"), attr.role("alert")], [
            html.text(
              "Auto-disabled: "
              <> reason
              <> sep
              <> "Fix the issue, then click Enable to resume.",
            ),
          ])
        }
        None -> element.none()
      },
      html.div([attr.class("row-controls")], [
        html.button(
          [
            attr.type_("button"),
            attr.class("ctl"),
            attr.aria("label", case sch.enabled {
              True -> "Disable schedule " <> sch.name
              False -> "Enable schedule " <> sch.name
            }),
            attr.disabled(is_toggling || is_deleting),
            event.on_click(ToggleEnabled(sch.id, !sch.enabled)),
            ..busy_attrs(is_toggling)
          ],
          [
            html.text(case is_toggling, sch.enabled {
              True, _ -> "Updating…"
              False, True -> "Disable"
              False, False -> "Enable"
            }),
          ],
        ),
        html.button(
          [
            attr.type_("button"),
            attr.class("ctl"),
            attr.aria("label", "Run now: " <> sch.name),
            attr.disabled(is_triggering || is_running || is_deleting),
            event.on_click(RunNowClicked(sch.id)),
            ..busy_attrs(is_triggering)
          ],
          [
            html.text(case is_triggering || is_running {
              True -> "Running…"
              False -> "Run now"
            }),
          ],
        ),
        html.button(
          [
            attr.type_("button"),
            attr.class("ctl"),
            attr.aria("label", "Edit schedule " <> sch.name),
            attr.disabled(is_deleting),
            event.on_click(OpenEditForm(sch)),
          ],
          [html.text("Edit")],
        ),
        html.button(
          [
            attr.type_("button"),
            attr.class("ctl danger-quiet"),
            attr.aria("label", "Delete schedule " <> sch.name),
            attr.disabled(is_deleting),
            event.on_click(DeleteArmed(sch.id)),
            ..busy_attrs(is_deleting)
          ],
          [
            html.text(case is_deleting {
              True -> "Deleting…"
              False -> "Delete"
            }),
          ],
        ),
      ]),
      html.div(
        [
          attr.class("confirm-delete"),
          attr.role("status"),
          attr.aria("live", "polite"),
          attr.hidden(!is_confirming_delete),
        ],
        [
          html.span([], [
            html.text(
              "Delete \""
              <> sch.name
              <> "\"? Run history will be removed; existing threads are kept.",
            ),
          ]),
          html.button(
            [
              attr.type_("button"),
              attr.class("danger"),
              attr.aria("label", "Confirm delete " <> sch.name),
              attr.disabled(is_deleting),
              event.on_click(DeleteConfirmed(sch.id)),
              ..busy_attrs(is_deleting)
            ],
            [
              html.text(case is_deleting {
                True -> "Deleting…"
                False -> "Confirm delete"
              }),
            ],
          ),
          html.button(
            [
              attr.type_("button"),
              attr.aria("label", "Cancel deleting " <> sch.name),
              attr.data("confirm-cancel", ""),
              attr.disabled(is_deleting),
              event.on_click(DeleteCancelled),
            ],
            [html.text("Cancel")],
          ),
        ],
      ),
      html.div([attr.class("schedule-footer")], [
        html.button(
          [
            attr.type_("button"),
            attr.class("schedule-history-toggle"),
            attr.aria("expanded", case is_expanded {
              True -> "true"
              False -> "false"
            }),
            attr.aria("controls", "schedule-runs-" <> sch.id),
            attr.aria("label", case is_expanded {
              True -> "Hide history for " <> sch.name
              False -> "History for " <> sch.name
            }),
            attr.disabled(is_deleting),
            event.on_click(ToggleHistory(sch.id)),
          ],
          [
            html.text(case is_expanded {
              True -> "Hide history"
              False -> "History"
            }),
          ],
        ),
        view_run_history(
          sch.id,
          sch.timezone,
          state.formatted_stamps,
          result.unwrap(dict.get(state.runs, sch.id), RunsLoading),
          is_expanded,
        ),
      ]),
    ],
  )
}

fn view_run_history(
  schedule_id: String,
  timezone: String,
  formatted_stamps: Dict(#(Int, String), String),
  runs_state: RunsState,
  expanded: Bool,
) -> Element(Msg) {
  html.div(
    [
      attr.id("schedule-runs-" <> schedule_id),
      attr.class("schedule-runs"),
      attr.hidden(!expanded),
    ],
    case expanded {
      False -> []
      True -> [
        html.h4([], [html.text("Recent runs")]),
        case runs_state {
          RunsLoading ->
            html.p([attr.class("muted"), attr.role("status")], [
              html.text("Loading run history…"),
            ])
          RunsFailed(err) ->
            html.div([attr.class("settings-empty-row")], [
              html.p([attr.class("settings-error"), attr.role("alert")], [
                html.text("Could not load run history: " <> err),
              ]),
              html.button(
                [
                  attr.type_("button"),
                  attr.class("open-settings-btn retry-load-btn"),
                  event.on_click(RetryRuns(schedule_id)),
                ],
                [html.text("Retry")],
              ),
            ])
          RunsOk([]) ->
            html.p([attr.class("muted")], [html.text("No runs recorded yet.")])
          RunsOk(items) ->
            html.div([attr.class("schedule-runs-wrap")], [
              html.table(
                [
                  attr.class("schedule-runs-table"),
                  attr.aria("label", "Recent runs"),
                ],
                [
                  html.thead([], [
                    html.tr([], [
                      html.th([attr.attribute("scope", "col")], [
                        html.text("Status"),
                      ]),
                      html.th([attr.attribute("scope", "col")], [
                        html.text("Trigger"),
                      ]),
                      html.th([attr.attribute("scope", "col")], [
                        html.text("Started"),
                      ]),
                      html.th([attr.attribute("scope", "col")], [
                        html.text("Duration"),
                      ]),
                      html.th([attr.attribute("scope", "col")], [
                        html.text("Thread / Notes"),
                      ]),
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
                      let status_class = case r.status {
                        Succeeded -> "badge ok"
                        Failed -> "badge err"
                        Running | Missed -> "badge warn"
                        Skipped -> "badge"
                      }
                      let started_label = case
                        dict.get(formatted_stamps, #(r.started_at, timezone))
                      {
                        Ok(local_str) -> local_str <> " (" <> timezone <> ")"
                        Error(_) -> format_utc_stamp(r.started_at)
                      }
                      let iso = timing.wall_to_rfc3339(r.started_at)
                      html.tr([], [
                        html.td([], [
                          html.span([attr.class(status_class)], [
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
                          html.time(
                            [
                              attr.class("ts"),
                              attr.attribute("datetime", iso),
                              attr.title(iso),
                            ],
                            [html.text(started_label)],
                          ),
                        ]),
                        html.td([attr.class("mono-meta")], [html.text(dur)]),
                        html.td([], [
                          html.div([attr.class("schedule-run-notes")], [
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
                                html.span(
                                  [
                                    attr.class(
                                      "settings-error schedule-run-err",
                                    ),
                                  ],
                                  [html.text("Error: " <> err)],
                                )
                              None -> element.none()
                            },
                          ]),
                        ]),
                      ])
                    }),
                  ),
                ],
              ),
            ])
        },
      ]
    },
  )
}

pub fn view_form_fields(
  form: ScheduleForm,
  bots: List(Bot),
  projects: List(Project),
  timezones: List(String),
) -> List(#(String, Element(Msg))) {
  let active_projects = list.filter(projects, fn(p) { !project.is_archived(p) })
  let name_err = option.from_result(dict.get(form.field_errors, NameField))
  let bot_err = option.from_result(dict.get(form.field_errors, BotField))
  let prompt_err = option.from_result(dict.get(form.field_errors, PromptField))
  let tz_err = option.from_result(dict.get(form.field_errors, TimezoneField))
  let tz_live_err = case
    tz_err,
    form.dirty && !list.contains(timezones, string.trim(form.timezone))
  {
    None, True ->
      Some("Choose a valid IANA timezone (e.g. UTC or America/New_York).")
    _, _ -> None
  }
  let tz_err_id = case tz_err, tz_live_err {
    Some(_), _ -> Some("schedule-timezone-err")
    None, Some(_) -> Some("schedule-timezone-live-err")
    None, None -> None
  }
  let cron_err = option.from_result(dict.get(form.field_errors, CronField))
  let run_at_err = option.from_result(dict.get(form.field_errors, RunAtField))
  let auto_archive_err =
    option.from_result(dict.get(form.field_errors, AutoArchiveField))
  let cron_err_id = case cron_err, form.cron_preview {
    Some(_), _ -> Some("schedule-cron-err")
    None, PreviewError(_) -> Some("schedule-cron-preview-err")
    _, _ -> None
  }
  [
    #(
      "name",
      html.div([attr.class("form-field")], [
        html.label([attr.for("schedule-name")], [
          html.text("Name"),
          required_mark(),
        ]),
        html.input([
          attr.id("schedule-name"),
          attr.type_("text"),
          attr.name("name"),
          attr.aria("required", "true"),
          attr.data("editor-autofocus", ""),
          attr.value(form.name),
          attr.placeholder("Daily standup digest"),
          on_value_input(FormNameChanged),
          ..invalid_field_attrs(option.is_some(name_err), "schedule-name-err")
        ]),
        field_error("schedule-name-err", name_err),
      ]),
    ),
    #(
      "bot-project",
      html.div([attr.class("form-grid-2")], [
        html.div([attr.class("form-field")], [
          html.label([attr.for("schedule-bot")], [
            html.text("Bot"),
            required_mark(),
          ]),
          html.select(
            [
              attr.id("schedule-bot"),
              attr.name("bot_id"),
              attr.aria("required", "true"),
              on_value_change(FormBotChanged),
              ..invalid_field_attrs(option.is_some(bot_err), "schedule-bot-err")
            ],
            {
              let bot_missing =
                form.bot_id != ""
                && !list.any(bots, fn(b) { b.id == form.bot_id })
              case bot_missing {
                True -> [
                  html.option(
                    [
                      attr.value(form.bot_id),
                      attr.selected(True),
                      attr.disabled(True),
                    ],
                    "Missing bot (" <> form.bot_id <> ") — select a replacement",
                  ),
                  ..list.map(bots, fn(b) {
                    html.option(
                      [attr.value(b.id), attr.selected(False)],
                      b.name,
                    )
                  })
                ]
                False ->
                  list.map(bots, fn(b) {
                    html.option(
                      [attr.value(b.id), attr.selected(b.id == form.bot_id)],
                      b.name,
                    )
                  })
              }
            },
          ),
          field_error("schedule-bot-err", bot_err),
        ]),
        html.div([attr.class("form-field")], [
          html.label([attr.for("schedule-project")], [
            html.text("Project (optional)"),
          ]),
          html.select(
            [
              attr.id("schedule-project"),
              attr.name("project_slug"),
              on_value_change(FormProjectChanged),
            ],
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
    ),
    #(
      "prompt",
      html.div([attr.class("form-field")], [
        html.label([attr.for("schedule-prompt")], [
          html.text("Prompt"),
          required_mark(),
        ]),
        html.textarea(
          [
            attr.id("schedule-prompt"),
            attr.name("prompt"),
            attr.rows(3),
            attr.aria("required", "true"),
            attr.placeholder("Summarize open issues and recent CI runs."),
            on_value_input(FormPromptChanged),
            ..invalid_field_attrs(
              option.is_some(prompt_err),
              "schedule-prompt-err",
            )
          ],
          form.prompt,
        ),
        field_error("schedule-prompt-err", prompt_err),
      ]),
    ),
    #(
      "trigger-tz",
      html.div([attr.class("form-grid-2")], [
        html.div([attr.class("form-field")], [
          html.label([attr.for("schedule-trigger-kind")], [
            html.text("Trigger"),
          ]),
          html.select(
            [
              attr.id("schedule-trigger-kind"),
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
        html.div([attr.class("form-field")], [
          html.label([attr.for("schedule-timezone")], [
            html.text("Timezone"),
            required_mark(),
          ]),
          html.input([
            attr.id("schedule-timezone"),
            attr.type_("text"),
            attr.name("timezone"),
            attr.attribute("list", "schedule-timezone-list"),
            attr.attribute("autocomplete", "off"),
            attr.aria("required", "true"),
            attr.value(form.timezone),
            attr.placeholder("Search IANA timezone (e.g. America/New_York)"),
            on_value_input(FormTimezoneChanged),
            ..case tz_err_id {
              Some(err_id) -> invalid_field_attrs(True, err_id)
              None -> []
            }
          ]),
          html.datalist(
            [attr.id("schedule-timezone-list")],
            list.map(ordered_timezones(form.timezone, timezones), fn(tz) {
              html.option([attr.value(tz)], "")
            }),
          ),
          field_error("schedule-timezone-err", tz_err),
          field_error("schedule-timezone-live-err", tz_live_err),
        ]),
      ]),
    ),
    #("trigger-detail", case form.trigger_kind {
      "once" ->
        html.div([attr.class("form-field")], [
          html.label([attr.for("schedule-run-at")], [
            html.text("Run at (local to selected timezone)"),
            required_mark(),
          ]),
          html.input([
            attr.id("schedule-run-at"),
            attr.type_("datetime-local"),
            attr.name("run_at_local"),
            attr.aria("required", "true"),
            attr.value(form.run_at_local),
            on_value_input(FormRunAtChanged),
            ..invalid_field_attrs(
              option.is_some(run_at_err),
              "schedule-run-at-err",
            )
          ]),
          field_error("schedule-run-at-err", run_at_err),
        ])
      _ ->
        html.div([attr.class("form-field")], [
          html.label([attr.for("schedule-cron")], [
            html.text("Cron expression"),
            required_mark(),
          ]),
          html.div(
            [
              attr.class("schedule-cron-presets"),
              attr.role("group"),
              attr.aria("label", "Cron presets"),
            ],
            list.map(cron_presets(), fn(preset) {
              let #(label, expr) = preset
              let active = string.trim(form.cron_expr) == expr
              html.button(
                [
                  attr.type_("button"),
                  attr.class("ctl schedule-preset-btn"),
                  attr.aria("pressed", case active {
                    True -> "true"
                    False -> "false"
                  }),
                  event.on_click(FormCronChanged(expr)),
                ],
                [html.text(label)],
              )
            }),
          ),
          html.input([
            attr.id("schedule-cron"),
            attr.type_("text"),
            attr.name("cron_expr"),
            attr.class("mono-input"),
            attr.aria("required", "true"),
            attr.value(form.cron_expr),
            attr.placeholder("0 9 * * MON-FRI"),
            on_value_input(FormCronChanged),
            ..case cron_err_id {
              Some(err_id) -> invalid_field_attrs(True, err_id)
              None -> []
            }
          ]),
          html.small([attr.class("muted")], [
            html.text(
              "Format: minute · hour · day-of-month · month · day-of-week",
            ),
          ]),
          field_error("schedule-cron-err", cron_err),
          case cron_err, form.cron_preview {
            Some(_), _ -> element.none()
            None, PreviewLoading ->
              html.small(
                [
                  attr.class("muted mono-meta"),
                  attr.role("status"),
                  attr.aria("live", "polite"),
                ],
                [html.text("Calculating next runs…")],
              )
            None, PreviewOk([]) ->
              html.small(
                [
                  attr.class("muted mono-meta"),
                  attr.role("status"),
                  attr.aria("live", "polite"),
                ],
                [html.text("No upcoming runs found.")],
              )
            None, PreviewOk(times) ->
              html.small(
                [
                  attr.class("muted mono-meta"),
                  attr.role("status"),
                  attr.aria("live", "polite"),
                ],
                [
                  html.text(
                    "Next runs ("
                    <> string.trim(form.timezone)
                    <> "): "
                    <> string.join(times, " · "),
                  ),
                ],
              )
            None, PreviewInvalidTimezone ->
              html.small(
                [
                  attr.class("muted mono-meta"),
                  attr.role("status"),
                  attr.aria("live", "polite"),
                ],
                [html.text("Select a valid timezone to preview next runs.")],
              )
            None, PreviewError(err) ->
              html.small(
                [
                  attr.id("schedule-cron-preview-err"),
                  attr.class("settings-error field-error"),
                  attr.role("alert"),
                ],
                [html.text(err)],
              )
          },
        ])
    }),
    #(
      "thread-mode",
      html.div([attr.class("form-grid-2")], [
        html.div([attr.class("form-field")], [
          html.label([attr.for("schedule-thread-mode")], [
            html.text("Thread mode"),
          ]),
          html.select(
            [
              attr.id("schedule-thread-mode"),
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
          html.small([attr.class("muted")], [
            html.text(
              "Fresh creates a new thread each run; persistent reuses one thread and accumulates context.",
            ),
          ]),
        ]),
        case form.thread_mode {
          "per_run" ->
            html.div([attr.class("form-field")], [
              html.label([attr.for("schedule-auto-archive")], [
                html.text("Keep latest N run threads (optional)"),
              ]),
              html.input([
                attr.id("schedule-auto-archive"),
                attr.type_("number"),
                attr.min("1"),
                attr.name("auto_archive"),
                attr.value(form.auto_archive),
                attr.placeholder("Keep all"),
                on_value_input(FormAutoArchiveChanged),
                ..invalid_field_attrs(
                  option.is_some(auto_archive_err),
                  "schedule-auto-archive-err",
                )
              ]),
              html.small([attr.class("muted")], [
                html.text(
                  "Older threads from this schedule are archived automatically. Leave blank to keep all.",
                ),
              ]),
              field_error("schedule-auto-archive-err", auto_archive_err),
            ])
          _ -> element.none()
        },
      ]),
    ),
    #(
      "enabled",
      html.label([attr.class("checkbox-field")], [
        html.input([
          attr.type_("checkbox"),
          attr.checked(form.enabled),
          on_checked_change(FormEnabledChanged),
        ]),
        html.text(" Enabled"),
      ]),
    ),
    #("form-err", case form.form_error {
      Some(err) ->
        html.p(
          [
            attr.id("schedule-form-err"),
            attr.class("form-error"),
            attr.role("alert"),
          ],
          [html.text(err)],
        )
      None -> element.none()
    }),
  ]
}

fn busy_attrs(busy: Bool) -> List(attr.Attribute(Msg)) {
  case busy {
    True -> [attr.aria("busy", "true")]
    False -> []
  }
}

fn required_mark() -> Element(Msg) {
  html.span([attr.class("req-mark"), attr.aria("hidden", "true")], [
    html.text("*"),
  ])
}

fn invalid_field_attrs(
  invalid: Bool,
  err_id: String,
) -> List(attr.Attribute(Msg)) {
  case invalid {
    True -> [attr.aria("invalid", "true"), attr.aria("describedby", err_id)]
    False -> []
  }
}

fn field_error(err_id: String, reason: Option(String)) -> Element(Msg) {
  case reason {
    Some(text) ->
      html.small(
        [
          attr.id(err_id),
          attr.class("settings-error field-error"),
          attr.role("alert"),
        ],
        [html.text(text)],
      )
    None -> element.none()
  }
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

fn cron_presets() -> List(#(String, String)) {
  [
    #("Hourly", "0 * * * *"),
    #("Daily 9:00", "0 9 * * *"),
    #("Weekdays 9:00", "0 9 * * MON-FRI"),
    #("Weekly Mon 9:00", "0 9 * * MON"),
  ]
}

fn ordered_timezones(current: String, known: List(String)) -> List(String) {
  let trimmed = string.trim(current)
  let pinned = case trimmed != "" && list.contains(known, trimmed) {
    True -> [trimmed, "UTC"]
    False -> ["UTC"]
  }
  list.append(pinned, known) |> list.unique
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

fn refresh_cron_preview(
  form: ScheduleForm,
  known_timezones: List(String),
  persistence: Store,
) -> #(CronPreview, Effect(Msg)) {
  case form.trigger_kind {
    "once" -> #(PreviewOk([]), effect.none())
    _ -> {
      let tz = string.trim(form.timezone)
      case list.contains(known_timezones, tz) {
        True -> #(
          PreviewLoading,
          cron_preview_effect(form.cron_expr, tz, persistence),
        )
        False -> #(PreviewInvalidTimezone, effect.none())
      }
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

fn validate_form_submission(
  form: ScheduleForm,
  bots: List(Bot),
  known_timezones: List(String),
  persistence: Store,
) -> Result(schedule.ScheduleParams, Dict(FormField, String)) {
  let errors = dict.new()
  let #(name_res, errors) = case schedule.validate_name(form.name) {
    Ok(name) -> #(Ok(name), errors)
    Error(e) -> #(
      Error(Nil),
      dict.insert(errors, NameField, schedule.describe(e)),
    )
  }
  let #(bot_res, errors) = case string.trim(form.bot_id) {
    "" -> #(
      Error(Nil),
      dict.insert(errors, BotField, "Select a bot for this schedule."),
    )
    bid ->
      case list.any(bots, fn(b) { b.id == bid }) {
        True -> #(Ok(bid), errors)
        False -> #(
          Error(Nil),
          dict.insert(
            errors,
            BotField,
            "Selected bot no longer exists. Choose a replacement bot.",
          ),
        )
      }
  }
  let #(prompt_res, errors) = case schedule.validate_prompt(form.prompt) {
    Ok(p) -> #(Ok(p), errors)
    Error(e) -> #(
      Error(Nil),
      dict.insert(errors, PromptField, schedule.describe(e)),
    )
  }
  let tz_trimmed = string.trim(form.timezone)
  let #(tz_res, errors) = case
    tz_trimmed != "" && list.contains(known_timezones, tz_trimmed)
  {
    True -> #(Ok(tz_trimmed), errors)
    False -> #(
      Error(Nil),
      dict.insert(
        errors,
        TimezoneField,
        "Choose a valid IANA timezone (e.g. UTC or America/New_York).",
      ),
    )
  }
  let #(trigger_res, errors) = case form.trigger_kind {
    "once" ->
      case tz_res {
        Ok(tz) ->
          case parse_datetime_local(form.run_at_local, tz, persistence) {
            Ok(ts) -> #(Ok(Once(ts)), errors)
            Error(msg) -> #(Error(Nil), dict.insert(errors, RunAtField, msg))
          }
        Error(_) -> #(Error(Nil), errors)
      }
    _ -> {
      let trimmed = string.trim(form.cron_expr)
      case schedule.parse_cron(trimmed) {
        Ok(_) -> #(Ok(Cron(trimmed)), errors)
        Error(msg) -> #(Error(Nil), dict.insert(errors, CronField, msg))
      }
    }
  }
  let thread_mode =
    schedule.thread_mode_from_string(form.thread_mode)
    |> result.unwrap(PerRun)
  let #(auto_archive_res, errors) = case form.thread_mode {
    "per_run" ->
      case string.trim(form.auto_archive) {
        "" -> #(Ok(None), errors)
        raw ->
          case int.parse(raw) {
            Ok(n) if n >= 1 -> #(Ok(Some(n)), errors)
            _ -> #(
              Error(Nil),
              dict.insert(
                errors,
                AutoArchiveField,
                "Auto-archive run count must be a positive integer.",
              ),
            )
          }
      }
    _ -> #(Ok(None), errors)
  }
  let project_slug = case string.trim(form.project_slug) {
    "" -> None
    s -> Some(s)
  }
  case
    dict.is_empty(errors),
    name_res,
    bot_res,
    prompt_res,
    tz_res,
    trigger_res,
    auto_archive_res
  {
    True,
      Ok(name),
      Ok(bot_id),
      Ok(prompt),
      Ok(tz),
      Ok(trigger),
      Ok(auto_archive)
    ->
      Ok(schedule.ScheduleParams(
        name: name,
        bot_id: bot_id,
        project_slug: project_slug,
        prompt: prompt,
        trigger: trigger,
        timezone: tz,
        thread_mode: thread_mode,
        auto_archive_after_runs: auto_archive,
        enabled: form.enabled,
      ))
    _, _, _, _, _, _, _ -> Error(errors)
  }
}

fn classify_server_error(
  err: String,
  trigger_kind: String,
) -> Option(FormField) {
  let lower = string.lowercase(err)
  case contains_word(lower, "bot") || contains_word(lower, "bots") {
    True -> Some(BotField)
    False ->
      case string.contains(lower, "name") {
        True -> Some(NameField)
        False ->
          case string.contains(lower, "prompt") {
            True -> Some(PromptField)
            False ->
              case string.contains(lower, "timezone") {
                True -> Some(TimezoneField)
                False ->
                  case string.contains(lower, "cron expression") {
                    True -> Some(CronField)
                    False ->
                      case
                        string.contains(lower, "auto-archive")
                        || string.contains(lower, "auto_archive")
                      {
                        True -> Some(AutoArchiveField)
                        False ->
                          case
                            trigger_kind == "once"
                            && {
                              string.contains(lower, "timestamp")
                              || string.contains(lower, "wall-clock")
                              || string.contains(lower, "date/time")
                            }
                          {
                            True -> Some(RunAtField)
                            False -> None
                          }
                      }
                  }
              }
          }
      }
  }
}

fn contains_word(haystack: String, word: String) -> Bool {
  haystack
  |> string.to_graphemes
  |> list.map(fn(ch) {
    case is_alnum_ascii(ch) {
      True -> ch
      False -> " "
    }
  })
  |> string.concat
  |> string.split(" ")
  |> list.any(fn(tok) { tok == word })
}

fn is_alnum_ascii(ch: String) -> Bool {
  case ch {
    "a"
    | "b"
    | "c"
    | "d"
    | "e"
    | "f"
    | "g"
    | "h"
    | "i"
    | "j"
    | "k"
    | "l"
    | "m"
    | "n"
    | "o"
    | "p"
    | "q"
    | "r"
    | "s"
    | "t"
    | "u"
    | "v"
    | "w"
    | "x"
    | "y"
    | "z"
    | "0"
    | "1"
    | "2"
    | "3"
    | "4"
    | "5"
    | "6"
    | "7"
    | "8"
    | "9" -> True
    _ -> False
  }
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

fn partition_schedule_stamps(
  items: List(Schedule),
  runs: Dict(String, RunsState),
  prev: Dict(#(Int, String), String),
) -> #(Dict(#(Int, String), String), List(#(Int, String))) {
  let needed =
    list.fold(items, [], fn(acc, sch) {
      let acc = case sch.trigger {
        Once(ts) -> [#(ts, sch.timezone), ..acc]
        Cron(_) -> acc
      }
      let acc = case sch.next_run_at {
        Some(ts) -> [#(ts, sch.timezone), ..acc]
        None -> acc
      }
      let acc = case sch.last_run_at {
        Some(ts) -> [#(ts, sch.timezone), ..acc]
        None -> acc
      }
      case dict.get(runs, sch.id) {
        Ok(RunsOk(sch_runs)) ->
          list.fold(sch_runs, acc, fn(a, r) {
            [#(r.started_at, sch.timezone), ..a]
          })
        _ -> acc
      }
    })
    |> list.unique
  list.fold(needed, #(dict.new(), []), fn(pair, key) {
    let #(kept, missing) = pair
    let #(epoch_s, timezone) = key
    case dict.get(prev, key) {
      Ok(cached) -> #(dict.insert(kept, key, cached), missing)
      Error(_) ->
        case timezone {
          "UTC" -> #(
            dict.insert(
              kept,
              key,
              format_local_dt(schedule.epoch_to_utc(epoch_s)),
            ),
            missing,
          )
          _ -> #(kept, [key, ..missing])
        }
    }
  })
}

fn collect_missing_run_keys(
  runs: List(ScheduleRun),
  timezone: String,
  prev: Dict(#(Int, String), String),
) -> List(#(Int, String)) {
  case timezone {
    "UTC" -> []
    _ ->
      runs
      |> list.map(fn(r) { #(r.started_at, timezone) })
      |> list.unique
      |> list.filter(fn(key) { !dict.has_key(prev, key) })
  }
}

pub fn resolve_stamps(
  keys: List(#(Int, String)),
  persistence: Store,
) -> Dict(#(Int, String), String) {
  list.fold(keys, dict.new(), fn(acc, key) {
    let #(epoch_s, timezone) = key
    case persistence.tz_local_parts(epoch_s, timezone) {
      Ok(dt) -> dict.insert(acc, key, format_local_dt(dt))
      Error(_) -> acc
    }
  })
}

fn format_stamps_effect(
  keys: List(#(Int, String)),
  persistence: Store,
) -> Effect(Msg) {
  case keys {
    [] -> effect.none()
    _ ->
      effect.from(fn(dispatch) {
        process.spawn_unlinked(fn() {
          let resolved = resolve_stamps(keys, persistence)
          case dict.size(resolved) {
            0 -> Nil
            _ -> dispatch(StampsFormatted(resolved))
          }
        })
        Nil
      })
  }
}

fn lookup_schedule_stamp(
  formatted_stamps: Dict(#(Int, String), String),
  epoch_s: Int,
  timezone: String,
) -> String {
  case dict.get(formatted_stamps, #(epoch_s, timezone)) {
    Ok(local_str) -> local_str
    Error(_) -> format_utc_stamp(epoch_s)
  }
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
