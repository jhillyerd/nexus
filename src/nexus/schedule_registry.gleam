//// Supervised actor owning scheduled tasks (`docs/plans/scheduled-tasks.md`,
//// Phase 2): CRUD, single-timer dispatch, boot reconciliation, per-schedule
//// overlap skipping, global concurrency cap + waiting FIFO, run watchers,
//// consecutive-failure auto-pause, and per-run auto-archive retention.
////
//// Placed after `thread_registry` and before `mist` in the `OneForAll` root
//// supervisor (`nexus/boot`). All external calls (thread create/get/archive,
//// bot/project existence checks) arrive as injected closures so offline actor
//// tests stay 100% network- and database-free.

import gleam/bit_array
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/otp/actor
import gleam/result
import gleam/set.{type Set}
import gleam/string
import nexus/config.{type Config}
import nexus/schedule.{
  type RunTrigger, type Schedule, type ScheduleParams, type ScheduleRun,
  type ScheduleUpdate, type TzResolver, Cron, Failed, Manual, Missed, Once,
  PerRun, Persistent, Running, Schedule, ScheduleRun, Scheduled, Skipped,
  Succeeded,
}
import nexus/store.{type Store}
import nexus/support/log
import nexus/support/rescue
import nexus/thread

/// Maximum timer sleep interval (60s) to guard against wall-clock jumps.
const max_timer_sleep_ms = 60_000

/// Closed error vocabulary for schedule CRUD / actions.
pub type RegistryError {
  Unknown
  InvalidName
  InvalidPrompt
  InvalidCron(reason: String)
  InvalidRunAt
  InvalidTimezone
  InvalidAutoArchive
  BotUnknown(id: String)
  ProjectUnknown(slug: String)
  StoreFailed(String)
}

pub fn describe(error: RegistryError) -> String {
  case error {
    Unknown -> "unknown schedule"
    InvalidName -> schedule.describe(schedule.InvalidName)
    InvalidPrompt -> schedule.describe(schedule.InvalidPrompt)
    InvalidCron(reason) -> schedule.describe(schedule.InvalidCron(reason))
    InvalidRunAt -> schedule.describe(schedule.InvalidRunAt)
    InvalidTimezone -> schedule.describe(schedule.InvalidTimezone)
    InvalidAutoArchive -> schedule.describe(schedule.InvalidAutoArchive)
    BotUnknown(id) -> "unknown bot: " <> id
    ProjectUnknown(slug) -> "unknown or deleted project: " <> slug
    StoreFailed(reason) -> reason
  }
}

/// External hooks injected by `boot.gleam` (or offline test harnesses).
pub type Hooks {
  Hooks(
    /// Resolve IANA local parts / DST transitions.
    tz_resolver: TzResolver,
    /// Wall-clock epoch seconds source (`timing.wall_now_s` in production).
    now_s: fn() -> Int,
    /// Verify `bot_id` exists (`Ok(Nil)` or `Error(reason)`).
    validate_bot: fn(String) -> Result(Nil, String),
    /// Verify `project_slug` exists and is not deleted (archived IS allowed).
    validate_project: fn(String) -> Result(Nil, String),
    /// Create a fresh scheduled thread for `(schedule, deterministic_title)`
    /// and return `#(thread_id, thread_subject)`.
    create_thread: fn(Schedule, String) ->
      Result(#(String, Subject(thread.Msg)), String),
    /// Look up an existing persistent thread by id. Returns
    /// `Ok(Some(#(subject, is_archived)))` if found, `Ok(None)` if deleted.
    get_thread: fn(String) ->
      Result(Option(#(Subject(thread.Msg), Bool)), String),
    /// Archive an old per-run thread (persistence-first cascade).
    archive_thread: fn(String) -> Result(Nil, String),
  )
}

/// Build the production Postgres-backed `TzResolver` over `Store`.
pub fn store_tz_resolver(persistence: Store) -> TzResolver {
  schedule.TzResolver(
    local_parts: fn(epoch_s, tz) { persistence.tz_local_parts(epoch_s, tz) },
    resolve_local: fn(y, m, d, h, min, tz) {
      persistence.tz_resolve_local(y, m, d, h, min, tz)
    },
  )
}

/// Outcome reported by a run watcher back to `schedule_registry`.
pub type RunOutcome {
  RunSucceeded
  RunStopped
  RunSkipped(reason: String)
  RunFailed(reason: String)
}

pub type Msg {
  /// All schedules sorted by case-insensitive display name then id.
  List(reply: Subject(Result(List(Schedule), RegistryError)))
  /// One schedule by id.
  Get(id: String, reply: Subject(Result(Schedule, RegistryError)))
  /// Create a new schedule.
  Create(
    params: ScheduleParams,
    reply: Subject(Result(Schedule, RegistryError)),
  )
  /// Patch an existing schedule.
  Update(
    id: String,
    patch: ScheduleUpdate,
    reply: Subject(Result(Schedule, RegistryError)),
  )
  /// Enable or disable a schedule (clearing `disabled_reason` and recomputing
  /// `next_run_at` when re-enabling).
  SetEnabled(
    id: String,
    enabled: Bool,
    reply: Subject(Result(Schedule, RegistryError)),
  )
  /// Hard-delete a schedule (cascades `schedule_run`, releases any active or
  /// queued slot immediately, preserves existing threads).
  Delete(id: String, reply: Subject(Result(Nil, RegistryError)))
  /// Trigger an immediate manual run (bypasses `next_run_at` and `enabled`,
  /// respects overlap check and global concurrency cap).
  RunNow(id: String, reply: Subject(Result(ScheduleRun, RegistryError)))
  /// Recent `schedule_run` rows for a schedule, newest first.
  ListRuns(
    schedule_id: String,
    limit: Int,
    reply: Subject(Result(List(ScheduleRun), RegistryError)),
  )
  /// Cached IANA timezone names from Postgres `pg_timezone_names`.
  ListTimezones(reply: Subject(List(String)))
  /// Schedule IDs that currently have an active or queued run.
  ActiveScheduleIds(reply: Subject(List(String)))
  /// Subscribe to live schedule/run change notifications. The registry
  /// monitors the subject's owner process and prunes the entry on DOWN.
  Subscribe(sub: Subject(Nil))
  /// Remove a previously registered subscriber and demonitor its owner.
  Unsubscribe(sub: Subject(Nil))
  /// Number of currently registered live subscribers (diagnostic/test helper).
  SubscriberCount(reply: Subject(Int))
  /// Deterministic test/internal hook: run a tick check immediately.
  Tick
  /// Internal: serialize persistent-thread binding with schedule edits.
  BindPersistentThread(
    schedule_id: String,
    thread_id: String,
    reply: Subject(Result(Nil, String)),
  )
  /// Internal: watcher finished a run.
  RunFinished(run_id: String, outcome: RunOutcome)
  /// Internal: retry any terminal run-completion writes that failed on a
  /// transient store outage.
  RetryPendingFinishes
  /// Internal: monitored watcher or subscriber process exited.
  WatcherDown(down: process.Down)
}

type PendingFinish {
  PendingFinish(
    schedule_id: String,
    run_id: String,
    status: schedule.RunStatus,
    finished_at: Int,
    error: Option(String),
    schedule_update: Option(store.ScheduleRunOutcomeUpdate),
  )
}

type ActiveRun {
  ActiveRun(
    schedule_id: String,
    run_id: String,
    scheduled_at: Int,
    watcher_pid: Pid,
    monitor: Monitor,
  )
}

type QueuedRun {
  QueuedRun(schedule_id: String, run_id: String, scheduled_at: Int)
}

type State {
  State(
    cfg: Config,
    store: Store,
    hooks: Hooks,
    self: Subject(Msg),
    schedules: Dict(String, Schedule),
    timezones: Set(String),
    timezone_list: List(String),
    schedule_counter: Int,
    run_counter: Int,
    /// Active in-flight runs keyed by `schedule_id`.
    active: Dict(String, ActiveRun),
    /// Waiting FIFO when `dict.size(active) >= cfg.schedule_max_concurrent`.
    waiting: List(QueuedRun),
    /// Terminal run-completion writes retained for retry after transient store errors.
    pending_finishes: List(PendingFinish),
    /// Currently armed single BEAM timer, cancelled before re-arming.
    timer: Option(process.Timer),
    /// Live UI/client subscribers notified on schedule or run state changes.
    subscribers: Dict(Subject(Nil), Option(Monitor)),
  )
}

/// Start the supervised `schedule_registry` actor.
pub fn start(
  cfg: Config,
  persistence: Store,
  name: process.Name(Msg),
  hooks: Hooks,
) -> actor.StartResult(Subject(Msg)) {
  let builder =
    actor.new_with_initialiser(10_000, fn(self) {
      let now = hooks.now_s()
      use tz_names <- result.try(
        persistence.list_timezone_names()
        |> result.map_error(fn(e) { "timezone lookup failed: " <> e }),
      )
      let tz_list = case tz_names {
        [] -> ["UTC"]
        xs -> xs
      }
      let tz_set = set.from_list(tz_list)
      use Nil <- result.try(
        case set.contains(tz_set, cfg.schedule_default_timezone) {
          True -> Ok(Nil)
          False ->
            Error(
              "invalid NEXUS_SCHEDULE_DEFAULT_TIMEZONE '"
              <> cfg.schedule_default_timezone
              <> "': not a known IANA timezone",
            )
        },
      )
      // Boot reconciliation step 1: mark stale 'running' rows failed,
      // increment consecutive_failures, auto-pause at failure_limit.
      use stale_count <- result.try(
        persistence.reconcile_stale_schedule_runs(
          now,
          cfg.schedule_failure_limit,
        )
        |> result.map_error(fn(e) {
          "schedule boot reconciliation failed: " <> e
        }),
      )
      case stale_count > 0 {
        True ->
          log.warn("schedule_registry", "reconciled interrupted runs on boot", [
            log.int("count", stale_count),
          ])
        False -> Nil
      }
      // Load schedules AFTER step 1 so we see updated failure counts & pauses.
      use loaded <- result.try(
        persistence.list_schedules()
        |> result.map_error(fn(e) { "schedule store unreachable: " <> e }),
      )
      let sch_counter = max_schedule_counter(loaded)
      // Boot reconciliation step 2: overdue enabled schedules.
      use #(reconciled, run_counter, has_due_once) <- result.try(
        reconcile_overdue(loaded, now, cfg, persistence, hooks.tz_resolver, 0)
        |> result.map_error(fn(e) {
          "schedule overdue reconciliation failed: " <> e
        }),
      )
      let state =
        State(
          cfg: cfg,
          store: persistence,
          hooks: hooks,
          self: self,
          schedules: rows_by_id(reconciled),
          timezones: tz_set,
          timezone_list: tz_list,
          schedule_counter: sch_counter,
          run_counter: run_counter,
          active: dict.new(),
          waiting: [],
          pending_finishes: [],
          timer: None,
          subscribers: dict.new(),
        )
      let armed = case has_due_once {
        True -> {
          process.send(self, Tick)
          state
        }
        False -> arm_timer(state)
      }
      let selector =
        process.new_selector()
        |> process.select(self)
        |> process.select_monitors(WatcherDown)
      actor.initialised(armed)
      |> actor.selecting(selector)
      |> actor.returning(self)
      |> Ok
    })
    |> actor.on_message(handle)
    |> actor.named(name)
  actor.start(builder)
}

fn reconcile_overdue(
  rows: List(Schedule),
  now: Int,
  cfg: Config,
  persistence: Store,
  resolver: TzResolver,
  run_counter: Int,
) -> Result(#(List(Schedule), Int, Bool), String) {
  list.try_fold(rows, #([], run_counter, False), fn(acc, sch) {
    let #(out, r_counter, has_due) = acc
    case sch.enabled, sch.next_run_at {
      True, Some(due) if due <= now ->
        case sch.trigger {
          Cron(expr) -> {
            // Skip all missed ticks; advance to next strictly future tick.
            // Propagate parse/timezone errors rather than silently leaving an
            // enabled schedule unarmed with `next_run_at = None`.
            use spec <- result.try(schedule.parse_cron(expr))
            use next_ts <- result.try(schedule.next_fire(
              spec,
              now,
              sch.timezone,
              resolver,
            ))
            let upd =
              store.ScheduleTickUpdate(
                schedule_id: sch.id,
                next_run_at: Some(next_ts),
                enabled: True,
                disabled_reason: None,
                updated_at: now,
              )
            use Nil <- result.try(persistence.update_schedule_after_tick(upd))
            let updated =
              Schedule(..sch, next_run_at: Some(next_ts), updated_at: now)
            Ok(#([updated, ..out], r_counter, has_due))
          }
          Once(run_at) ->
            case now - run_at <= cfg.schedule_once_grace_seconds {
              // Within grace window: keep next_run_at so immediate boot Tick fires it.
              True -> Ok(#([sch, ..out], r_counter, True))
              // Past grace window: atomically record Missed run + disable schedule.
              False -> {
                let next_rc = r_counter + 1
                let run_id = mint_run_id(now, next_rc)
                let upd =
                  store.ScheduleTickUpdate(
                    schedule_id: sch.id,
                    next_run_at: None,
                    enabled: False,
                    disabled_reason: Some("missed during downtime"),
                    updated_at: now,
                  )
                let missed_run =
                  ScheduleRun(
                    id: run_id,
                    schedule_id: sch.id,
                    thread_id: None,
                    trigger: Scheduled,
                    status: Missed,
                    scheduled_at: run_at,
                    started_at: now,
                    finished_at: Some(now),
                    error: Some("missed during downtime (past grace window)"),
                  )
                use Nil <- result.try(persistence.claim_schedule_run(
                  Some(upd),
                  missed_run,
                ))
                let updated =
                  Schedule(
                    ..sch,
                    enabled: False,
                    disabled_reason: Some("missed during downtime"),
                    next_run_at: None,
                    updated_at: now,
                  )
                Ok(#([updated, ..out], next_rc, has_due))
              }
            }
        }
      _, _ -> Ok(#([sch, ..out], r_counter, has_due))
    }
  })
  |> result.map(fn(res) { #(list.reverse(res.0), res.1, res.2) })
}

fn handle(state: State, msg: Msg) -> actor.Next(State, Msg) {
  case msg {
    List(reply) -> {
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

    Get(id, reply) -> {
      case dict.get(state.schedules, id) {
        Ok(sch) -> process.send(reply, Ok(sch))
        Error(_) -> process.send(reply, Error(Unknown))
      }
      actor.continue(state)
    }

    Create(params, reply) -> {
      let now = state.hooks.now_s()
      let next_counter = state.schedule_counter + 1
      let id = "sch" <> int.to_string(next_counter)
      case validate_and_build(state, id, params, now) {
        Error(err) -> {
          process.send(reply, Error(err))
          actor.continue(state)
        }
        Ok(sch) ->
          case state.store.insert_schedule(sch) {
            Error(err) -> {
              process.send(reply, Error(StoreFailed(err)))
              actor.continue(state)
            }
            Ok(False) -> {
              let slug = option.unwrap(sch.project_slug, "")
              process.send(reply, Error(ProjectUnknown(slug)))
              actor.continue(state)
            }
            Ok(True) -> {
              let next_state =
                State(
                  ..state,
                  schedules: dict.insert(state.schedules, sch.id, sch),
                  schedule_counter: next_counter,
                )
                |> arm_timer
              notify_subscribers(next_state)
              process.send(reply, Ok(sch))
              actor.continue(next_state)
            }
          }
      }
    }

    Update(id, patch, reply) -> {
      case dict.get(state.schedules, id) {
        Error(_) -> {
          process.send(reply, Error(Unknown))
          actor.continue(state)
        }
        Ok(existing) -> {
          let now = state.hooks.now_s()
          case validate_and_merge(state, existing, patch, now) {
            Error(err) -> {
              process.send(reply, Error(err))
              actor.continue(state)
            }
            Ok(merged) ->
              case state.store.update_schedule(merged) {
                Error(err) -> {
                  process.send(reply, Error(StoreFailed(err)))
                  actor.continue(state)
                }
                Ok(False) -> {
                  case merged.project_slug {
                    Some(slug) ->
                      process.send(reply, Error(ProjectUnknown(slug)))
                    None -> process.send(reply, Error(Unknown))
                  }
                  actor.continue(state)
                }
                Ok(True) -> {
                  let next_state =
                    State(
                      ..state,
                      schedules: dict.insert(state.schedules, id, merged),
                    )
                    |> arm_timer
                  notify_subscribers(next_state)
                  process.send(reply, Ok(merged))
                  actor.continue(next_state)
                }
              }
          }
        }
      }
    }

    SetEnabled(id, enabled, reply) -> {
      let patch =
        schedule.ScheduleUpdate(
          name: None,
          bot_id: None,
          project_slug: None,
          prompt: None,
          trigger: None,
          timezone: None,
          thread_mode: None,
          auto_archive_after_runs: None,
          enabled: Some(enabled),
        )
      handle(state, Update(id, patch, reply))
    }

    Delete(id, reply) -> {
      case dict.get(state.schedules, id) {
        Error(_) -> {
          process.send(reply, Error(Unknown))
          actor.continue(state)
        }
        Ok(_) ->
          case state.store.delete_schedule(id) {
            Error(err) -> {
              process.send(reply, Error(StoreFailed(err)))
              actor.continue(state)
            }
            Ok(False) -> {
              let next_state =
                State(..state, schedules: dict.delete(state.schedules, id))
                |> arm_timer
              notify_subscribers(next_state)
              process.send(reply, Error(Unknown))
              actor.continue(next_state)
            }
            Ok(True) -> {
              // Remove from waiting queue, demonitor/detach any active watcher,
              // release concurrency slot immediately, and drain waiting queue.
              let next_waiting =
                list.filter(state.waiting, fn(q) { q.schedule_id != id })
              let next_active = case dict.get(state.active, id) {
                Ok(active_run) -> {
                  process.demonitor_process(active_run.monitor)
                  dict.delete(state.active, id)
                }
                Error(_) -> state.active
              }
              let next_pending =
                list.filter(state.pending_finishes, fn(p) {
                  p.schedule_id != id
                })
              let next_state =
                State(
                  ..state,
                  schedules: dict.delete(state.schedules, id),
                  active: next_active,
                  waiting: next_waiting,
                  pending_finishes: next_pending,
                )
                |> drain_waiting
                |> arm_timer
              notify_subscribers(next_state)
              process.send(reply, Ok(Nil))
              actor.continue(next_state)
            }
          }
      }
    }

    RunNow(id, reply) -> {
      case dict.get(state.schedules, id) {
        Error(_) -> {
          process.send(reply, Error(Unknown))
          actor.continue(state)
        }
        Ok(sch) -> {
          let now = state.hooks.now_s()
          case trigger_schedule(state, sch, Manual, now, now) {
            Error(err) -> {
              process.send(reply, Error(StoreFailed(err)))
              actor.continue(state)
            }
            Ok(#(next_state, run)) -> {
              let armed = next_state |> arm_timer
              notify_subscribers(armed)
              process.send(reply, Ok(run))
              actor.continue(armed)
            }
          }
        }
      }
    }

    ListRuns(schedule_id, limit, reply) -> {
      let capped = case limit <= 0 {
        True -> 20
        False -> int.min(limit, 100)
      }
      case state.store.list_schedule_runs(schedule_id, capped) {
        Error(err) -> process.send(reply, Error(StoreFailed(err)))
        Ok(runs) -> process.send(reply, Ok(runs))
      }
      actor.continue(state)
    }

    ListTimezones(reply) -> {
      process.send(reply, state.timezone_list)
      actor.continue(state)
    }

    ActiveScheduleIds(reply) -> {
      let active_ids = dict.keys(state.active)
      let queued_ids = list.map(state.waiting, fn(q) { q.schedule_id })
      let all = list.append(active_ids, queued_ids) |> list.unique
      process.send(reply, all)
      actor.continue(state)
    }

    Subscribe(sub) ->
      case dict.has_key(state.subscribers, sub) {
        True -> actor.continue(state)
        False -> {
          let monitor = case process.subject_owner(sub) {
            Ok(owner) -> Some(process.monitor(owner))
            Error(_) -> None
          }
          actor.continue(
            State(
              ..state,
              subscribers: dict.insert(state.subscribers, sub, monitor),
            ),
          )
        }
      }

    Unsubscribe(sub) ->
      case dict.get(state.subscribers, sub) {
        Error(_) -> actor.continue(state)
        Ok(maybe_mon) -> {
          case maybe_mon {
            Some(mon) -> process.demonitor_process(mon)
            None -> Nil
          }
          actor.continue(
            State(..state, subscribers: dict.delete(state.subscribers, sub)),
          )
        }
      }

    SubscriberCount(reply) -> {
      process.send(reply, dict.size(state.subscribers))
      actor.continue(state)
    }

    Tick -> {
      let now = state.hooks.now_s()
      // Collect all enabled schedules with next_run_at <= now, ordered by due time then id.
      let due =
        state.schedules
        |> dict.values
        |> list.filter_map(fn(sch) {
          case sch.enabled, sch.next_run_at {
            True, Some(ts) if ts <= now -> Ok(#(ts, sch))
            _, _ -> Error(Nil)
          }
        })
        |> list.sort(fn(a, b) {
          case int.compare(a.0, b.0) {
            order.Eq -> string.compare({ a.1 }.id, { b.1 }.id)
            other -> other
          }
        })
      let #(next_state, had_error, had_change) =
        list.fold(due, #(state, False, False), fn(acc, pair) {
          let #(cur_state, errored, changed) = acc
          let #(scheduled_at, sch) = pair
          // Re-read from cur_state.schedules in case an earlier step touched state.
          case dict.get(cur_state.schedules, sch.id) {
            Error(_) -> #(cur_state, errored, changed)
            Ok(fresh) ->
              case
                trigger_schedule(cur_state, fresh, Scheduled, scheduled_at, now)
              {
                Ok(#(updated_state, _)) -> #(updated_state, errored, True)
                Error(err) -> {
                  log.error(
                    "schedule_registry",
                    "failed to trigger due schedule",
                    [log.str("schedule_id", fresh.id), log.str("error", err)],
                  )
                  #(cur_state, True, changed)
                }
              }
          }
        })
      let armed = case had_error {
        True -> arm_timer_with_min_delay(next_state, 5000)
        False -> arm_timer(next_state)
      }
      case had_change {
        True -> notify_subscribers(armed)
        False -> Nil
      }
      actor.continue(armed)
    }

    BindPersistentThread(schedule_id, thread_id, reply) -> {
      case dict.get(state.schedules, schedule_id) {
        Error(_) -> {
          process.send(reply, Error("schedule was deleted"))
          actor.continue(state)
        }
        Ok(sch) ->
          case sch.thread_mode {
            PerRun -> {
              process.send(
                reply,
                Error("schedule is no longer in persistent mode"),
              )
              actor.continue(state)
            }
            Persistent -> {
              let now = state.hooks.now_s()
              case
                retry_once(fn() {
                  state.store.update_schedule_persistent_thread(
                    schedule_id,
                    Some(thread_id),
                    now,
                  )
                })
              {
                Ok(_) -> {
                  let updated =
                    Schedule(
                      ..sch,
                      persistent_thread_id: Some(thread_id),
                      updated_at: now,
                    )
                  let next_state =
                    State(
                      ..state,
                      schedules: dict.insert(
                        state.schedules,
                        schedule_id,
                        updated,
                      ),
                    )
                  notify_subscribers(next_state)
                  process.send(reply, Ok(Nil))
                  actor.continue(next_state)
                }
                Error(err) -> {
                  log.warn(
                    "schedule_registry",
                    "failed to persist schedule persistent_thread_id",
                    [
                      log.str("schedule_id", schedule_id),
                      log.str("thread_id", thread_id),
                      log.str("error", err),
                    ],
                  )
                  process.send(
                    reply,
                    Error("failed to persist persistent thread link: " <> err),
                  )
                  actor.continue(state)
                }
              }
            }
          }
      }
    }

    RunFinished(run_id, outcome) -> {
      let next_state = handle_run_finished(state, run_id, outcome)
      actor.continue(next_state)
    }

    RetryPendingFinishes -> {
      let remaining =
        list.filter(state.pending_finishes, fn(pending) {
          case
            state.store.finish_schedule_run(
              pending.run_id,
              pending.status,
              pending.finished_at,
              pending.error,
              pending.schedule_update,
            )
          {
            Ok(_) -> False
            Error(err) -> {
              log.warn(
                "schedule_registry",
                "retrying schedule_run completion failed",
                [log.str("run_id", pending.run_id), log.str("error", err)],
              )
              True
            }
          }
        })
      case remaining {
        [] -> Nil
        [_, ..] -> {
          let _ = process.send_after(state.self, 5000, RetryPendingFinishes)
          Nil
        }
      }
      let next_state = State(..state, pending_finishes: remaining)
      case list.length(remaining) < list.length(state.pending_finishes) {
        True -> notify_subscribers(next_state)
        False -> Nil
      }
      actor.continue(next_state)
    }

    WatcherDown(down) -> {
      case down {
        process.ProcessDown(monitor: mon, ..) -> {
          let pruned_subs =
            dict.filter(state.subscribers, fn(_sub, maybe_mon) {
              maybe_mon != Some(mon)
            })
          let state = State(..state, subscribers: pruned_subs)
          case find_active_by_monitor(state.active, mon) {
            Error(_) -> actor.continue(state)
            Ok(active_run) -> {
              let next_state =
                handle_run_finished(
                  state,
                  active_run.run_id,
                  RunFailed("run watcher crashed"),
                )
              actor.continue(next_state)
            }
          }
        }
        _ -> actor.continue(state)
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Dispatch, overlap check, concurrency cap & watcher lifecycle
// ---------------------------------------------------------------------------

fn trigger_schedule(
  state: State,
  sch: Schedule,
  trigger: RunTrigger,
  scheduled_at: Int,
  now: Int,
) -> Result(#(State, ScheduleRun), String) {
  let next_rc = state.run_counter + 1
  let run_id = mint_run_id(now, next_rc)

  // Compute the schedule tick advance (for Scheduled ticks only; Manual leaves
  // next_run_at and enabled untouched). Propagate cron/timezone lookup errors
  // rather than clearing `next_run_at` to `None`.
  use #(tick_update, next_sch) <- result.try(case trigger {
    Manual -> Ok(#(None, sch))
    Scheduled ->
      case sch.trigger {
        Cron(expr) -> {
          use spec <- result.try(schedule.parse_cron(expr))
          use next_ts <- result.try(schedule.next_fire(
            spec,
            now,
            sch.timezone,
            state.hooks.tz_resolver,
          ))
          let upd =
            store.ScheduleTickUpdate(
              schedule_id: sch.id,
              next_run_at: Some(next_ts),
              enabled: sch.enabled,
              disabled_reason: sch.disabled_reason,
              updated_at: now,
            )
          Ok(#(
            Some(upd),
            Schedule(..sch, next_run_at: Some(next_ts), updated_at: now),
          ))
        }
        Once(_) -> {
          let upd =
            store.ScheduleTickUpdate(
              schedule_id: sch.id,
              next_run_at: None,
              enabled: False,
              disabled_reason: Some("completed one-shot"),
              updated_at: now,
            )
          Ok(#(
            Some(upd),
            Schedule(
              ..sch,
              enabled: False,
              disabled_reason: Some("completed one-shot"),
              next_run_at: None,
              updated_at: now,
            ),
          ))
        }
      }
  })

  // 1. Per-schedule overlap check (active in-flight or waiting in queue).
  let overlap_reason = case dict.has_key(state.active, sch.id) {
    True -> Some("previous run still in progress")
    False ->
      case list.any(state.waiting, fn(q) { q.schedule_id == sch.id }) {
        True -> Some("queued run still pending")
        False -> None
      }
  }

  case overlap_reason {
    Some(reason) -> {
      let skipped_run =
        ScheduleRun(
          id: run_id,
          schedule_id: sch.id,
          thread_id: None,
          trigger: trigger,
          status: Skipped,
          scheduled_at: scheduled_at,
          started_at: now,
          finished_at: Some(now),
          error: Some(reason),
        )
      use Nil <- result.try(state.store.claim_schedule_run(
        tick_update,
        skipped_run,
      ))
      let next_state =
        State(
          ..state,
          schedules: dict.insert(state.schedules, sch.id, next_sch),
          run_counter: next_rc,
        )
      Ok(#(next_state, skipped_run))
    }
    None -> {
      // 2. Atomically advance tick + claim schedule_run row (status = 'running').
      let running_row =
        ScheduleRun(
          id: run_id,
          schedule_id: sch.id,
          thread_id: None,
          trigger: trigger,
          status: Running,
          scheduled_at: scheduled_at,
          started_at: now,
          finished_at: None,
          error: None,
        )
      use Nil <- result.try(state.store.claim_schedule_run(
        tick_update,
        running_row,
      ))
      let base_state =
        State(
          ..state,
          schedules: dict.insert(state.schedules, sch.id, next_sch),
          run_counter: next_rc,
        )
      // 3. Global concurrency cap check.
      case dict.size(base_state.active) >= state.cfg.schedule_max_concurrent {
        True -> {
          let queued =
            QueuedRun(
              schedule_id: sch.id,
              run_id: run_id,
              scheduled_at: scheduled_at,
            )
          Ok(#(
            State(
              ..base_state,
              waiting: list.append(base_state.waiting, [queued]),
            ),
            running_row,
          ))
        }
        False -> {
          let started_state =
            dispatch_run(base_state, next_sch, run_id, scheduled_at)
          Ok(#(started_state, running_row))
        }
      }
    }
  }
}

fn dispatch_run(
  state: State,
  sch: Schedule,
  run_id: String,
  scheduled_at: Int,
) -> State {
  let self = state.self
  let persistence = state.store
  let hooks = state.hooks
  let pid =
    process.spawn_unlinked(fn() {
      let outcome =
        execute_run(self, sch, run_id, scheduled_at, persistence, hooks)
      process.send(self, RunFinished(run_id, outcome))
    })
  let mon = process.monitor(pid)
  let active_run =
    ActiveRun(
      schedule_id: sch.id,
      run_id: run_id,
      scheduled_at: scheduled_at,
      watcher_pid: pid,
      monitor: mon,
    )
  State(..state, active: dict.insert(state.active, sch.id, active_run))
}

fn drain_waiting(state: State) -> State {
  case
    dict.size(state.active) >= state.cfg.schedule_max_concurrent,
    state.waiting
  {
    True, _ | _, [] -> state
    False, [next, ..rest] -> {
      let state = State(..state, waiting: rest)
      case dict.get(state.schedules, next.schedule_id) {
        Error(_) -> drain_waiting(state)
        Ok(sch) ->
          dispatch_run(state, sch, next.run_id, next.scheduled_at)
          |> drain_waiting
      }
    }
  }
}

fn execute_run(
  registry: Subject(Msg),
  sch: Schedule,
  run_id: String,
  scheduled_at: Int,
  persistence: Store,
  hooks: Hooks,
) -> RunOutcome {
  // Resolve or create target thread.
  let thread_res = case sch.thread_mode {
    PerRun -> {
      let dt = case hooks.tz_resolver.local_parts(scheduled_at, sch.timezone) {
        Ok(parts) -> parts
        Error(_) -> schedule.epoch_to_utc(scheduled_at)
      }
      let title = schedule.format_per_run_title(sch.name, dt)
      hooks.create_thread(sch, title)
    }
    Persistent -> {
      let reuse = case sch.persistent_thread_id {
        Some(tid) ->
          case hooks.get_thread(tid) {
            Ok(Some(#(sub, False))) -> Ok(Some(#(tid, sub)))
            // Missing or archived: silently create a fresh persistent thread.
            Ok(_) -> Ok(None)
            Error(err) -> Error(err)
          }
        None -> Ok(None)
      }
      case reuse {
        Error(err) -> Error(err)
        Ok(Some(#(tid, sub))) -> Ok(#(tid, sub))
        Ok(None) ->
          case hooks.create_thread(sch, sch.name) {
            Error(err) -> Error(err)
            Ok(#(new_tid, sub)) ->
              // Serialize persistent-thread binding through the registry actor
              // so concurrent schedule edits or mode changes cannot overwrite it.
              case
                rescue.rescue(fn() {
                  actor.call(registry, 10_000, fn(reply) {
                    BindPersistentThread(sch.id, new_tid, reply)
                  })
                })
              {
                Ok(Ok(Nil)) -> Ok(#(new_tid, sub))
                Ok(Error(err)) -> Error(err)
                Error(_) -> Error("schedule registry unavailable for bind")
              }
          }
      }
    }
  }

  case thread_res {
    Error(reason) -> RunFailed(reason)
    Ok(#(thread_id, thread_sub)) ->
      case
        retry_once(fn() {
          persistence.update_schedule_run_thread(run_id, thread_id)
        })
      {
        Error(err) -> {
          log.warn(
            "schedule_registry",
            "failed to attach thread_id to schedule_run",
            [
              log.str("run_id", run_id),
              log.str("thread_id", thread_id),
              log.str("error", err),
            ],
          )
          RunFailed("failed to attach thread to run record: " <> err)
        }
        Ok(_) -> {
          // Join, monitor thread actor, deliver prompt with author = Some("schedule"),
          // and wait for terminal event.
          let events_sub = process.new_subject()
          let thread_mon = case process.subject_owner(thread_sub) {
            Ok(owner_pid) -> Some(process.monitor(owner_pid))
            Error(_) -> None
          }
          process.send(thread_sub, thread.Join(events_sub, 1))
          let send_res =
            rescue.rescue(fn() {
              actor.call(thread_sub, 5000, fn(reply) {
                thread.Send(sch.prompt, Some("schedule"), 0, reply)
              })
            })
          let outcome = case send_res {
            Error(_) -> RunFailed("thread actor unavailable")
            Ok(thread.Busy) -> RunSkipped("thread busy with active turn")
            Ok(thread.Refused(reason)) -> RunFailed(reason)
            Ok(thread.Sent) -> wait_for_turn_end(events_sub, thread_mon)
          }
          let _ =
            rescue.rescue(fn() {
              process.send(thread_sub, thread.Leave(events_sub))
            })
          case thread_mon {
            Some(m) -> process.demonitor_process(m)
            None -> Nil
          }
          outcome
        }
      }
  }
}

type WatcherEvent {
  GotThreadEvent(thread.ThreadEvent)
  GotThreadDown(process.Down)
}

fn wait_for_turn_end(
  events_sub: Subject(thread.ThreadEvent),
  thread_mon: Option(Monitor),
) -> RunOutcome {
  let selector =
    process.new_selector()
    |> process.select_map(events_sub, GotThreadEvent)
  let selector = case thread_mon {
    Some(_) -> process.select_monitors(selector, GotThreadDown)
    None -> selector
  }
  wait_loop(selector)
}

fn wait_loop(selector: process.Selector(WatcherEvent)) -> RunOutcome {
  case process.selector_receive_forever(selector) {
    GotThreadDown(_) -> RunFailed("thread actor exited during run")
    GotThreadEvent(thread.ThreadEvent(_, _, kind)) ->
      case kind {
        thread.TurnDone(..) -> RunSucceeded
        thread.TurnStopped(..) -> RunStopped
        thread.TurnFailed(reason, _) -> RunFailed(reason)
        _ -> wait_loop(selector)
      }
  }
}

fn handle_run_finished(
  state: State,
  run_id: String,
  outcome: RunOutcome,
) -> State {
  case find_active_by_run_id(state.active, run_id) {
    // Idempotency guard: schedule deleted mid-run or already released.
    Error(_) -> state
    Ok(active_run) -> {
      process.demonitor_process(active_run.monitor)
      let next_active = dict.delete(state.active, active_run.schedule_id)
      let now = state.hooks.now_s()
      let #(next_schedules, extra_pending) = case
        dict.get(state.schedules, active_run.schedule_id)
      {
        Error(_) -> #(state.schedules, None)
        Ok(sch) ->
          case outcome {
            RunSucceeded -> {
              let upd =
                store.ScheduleRunOutcomeUpdate(
                  schedule_id: sch.id,
                  consecutive_failures: 0,
                  last_run_at: Some(now),
                  enabled: sch.enabled,
                  disabled_reason: sch.disabled_reason,
                  next_run_at: sch.next_run_at,
                  updated_at: now,
                )
              let pending =
                persist_finish(
                  state.store,
                  sch.id,
                  run_id,
                  Succeeded,
                  now,
                  None,
                  Some(upd),
                )
              // Per-run auto-archive retention (async so registry never blocks).
              case sch.thread_mode, sch.auto_archive_after_runs {
                PerRun, Some(keep) ->
                  spawn_auto_archive(
                    sch.id,
                    keep,
                    state.store,
                    state.hooks.archive_thread,
                  )
                _, _ -> Nil
              }
              let updated =
                Schedule(
                  ..sch,
                  consecutive_failures: 0,
                  last_run_at: Some(now),
                  updated_at: now,
                )
              #(dict.insert(state.schedules, sch.id, updated), pending)
            }
            RunStopped -> {
              let pending =
                persist_finish(
                  state.store,
                  sch.id,
                  run_id,
                  Failed,
                  now,
                  Some("stopped by user"),
                  None,
                )
              #(dict.insert(state.schedules, sch.id, sch), pending)
            }
            RunSkipped(reason) -> {
              let pending =
                persist_finish(
                  state.store,
                  sch.id,
                  run_id,
                  Skipped,
                  now,
                  Some(reason),
                  None,
                )
              #(dict.insert(state.schedules, sch.id, sch), pending)
            }
            RunFailed(reason) -> {
              let next_failures = sch.consecutive_failures + 1
              let should_pause =
                sch.enabled && next_failures >= state.cfg.schedule_failure_limit
              let next_enabled = case should_pause {
                True -> False
                False -> sch.enabled
              }
              let next_reason = case should_pause {
                True ->
                  Some(
                    "paused after "
                    <> int.to_string(state.cfg.schedule_failure_limit)
                    <> " consecutive failures",
                  )
                False -> sch.disabled_reason
              }
              let next_run = case should_pause {
                True -> None
                False -> sch.next_run_at
              }
              let upd =
                store.ScheduleRunOutcomeUpdate(
                  schedule_id: sch.id,
                  consecutive_failures: next_failures,
                  last_run_at: None,
                  enabled: next_enabled,
                  disabled_reason: next_reason,
                  next_run_at: next_run,
                  updated_at: now,
                )
              let pending =
                persist_finish(
                  state.store,
                  sch.id,
                  run_id,
                  Failed,
                  now,
                  Some(reason),
                  Some(upd),
                )
              let updated =
                Schedule(
                  ..sch,
                  consecutive_failures: next_failures,
                  enabled: next_enabled,
                  disabled_reason: next_reason,
                  next_run_at: next_run,
                  updated_at: now,
                )
              #(dict.insert(state.schedules, sch.id, updated), pending)
            }
          }
      }
      let next_pending = case extra_pending {
        None -> state.pending_finishes
        Some(p) -> {
          case state.pending_finishes {
            [] -> {
              let _ = process.send_after(state.self, 5000, RetryPendingFinishes)
              Nil
            }
            _ -> Nil
          }
          list.append(state.pending_finishes, [p])
        }
      }
      let next_state =
        State(
          ..state,
          active: next_active,
          schedules: next_schedules,
          pending_finishes: next_pending,
        )
        |> drain_waiting
        |> arm_timer
      notify_subscribers(next_state)
      next_state
    }
  }
}

fn notify_subscribers(state: State) -> Nil {
  dict.each(state.subscribers, fn(sub, _mon) { process.send(sub, Nil) })
}

fn spawn_auto_archive(
  schedule_id: String,
  keep: Int,
  persistence: Store,
  archive_thread: fn(String) -> Result(Nil, String),
) -> Nil {
  let _ =
    process.spawn_unlinked(fn() {
      case persistence.list_schedule_threads_for_archive(schedule_id, keep) {
        Error(_) -> Nil
        Ok(to_archive) ->
          list.each(to_archive, fn(tid) {
            let _ = archive_thread(tid)
            Nil
          })
      }
    })
  Nil
}

fn retry_once(op: fn() -> Result(a, String)) -> Result(a, String) {
  case op() {
    Ok(val) -> Ok(val)
    Error(_) -> op()
  }
}

fn persist_finish(
  persistence: Store,
  schedule_id: String,
  run_id: String,
  status: schedule.RunStatus,
  now: Int,
  error: Option(String),
  schedule_update: Option(store.ScheduleRunOutcomeUpdate),
) -> Option(PendingFinish) {
  case
    retry_once(fn() {
      persistence.finish_schedule_run(
        run_id,
        status,
        now,
        error,
        schedule_update,
      )
    })
  {
    Ok(_) -> None
    Error(err) -> {
      log.error(
        "schedule_registry",
        "failed to persist schedule_run completion; retaining for retry",
        [log.str("run_id", run_id), log.str("error", err)],
      )
      Some(PendingFinish(
        schedule_id: schedule_id,
        run_id: run_id,
        status: status,
        finished_at: now,
        error: error,
        schedule_update: schedule_update,
      ))
    }
  }
}

// ---------------------------------------------------------------------------
// Single-timer arming
// ---------------------------------------------------------------------------

fn arm_timer(state: State) -> State {
  arm_timer_with_min_delay(state, 0)
}

fn arm_timer_with_min_delay(state: State, min_delay_ms: Int) -> State {
  case state.timer {
    Some(t) -> {
      let _ = process.cancel_timer(t)
      Nil
    }
    None -> Nil
  }
  let earliest =
    state.schedules
    |> dict.values
    |> list.filter_map(fn(sch) {
      case sch.enabled, sch.next_run_at {
        True, Some(ts) -> Ok(ts)
        _, _ -> Error(Nil)
      }
    })
    |> list.fold(None, fn(acc, ts) {
      case acc {
        None -> Some(ts)
        Some(prev) -> Some(int.min(prev, ts))
      }
    })
  case earliest {
    None -> State(..state, timer: None)
    Some(ts) -> {
      let now = state.hooks.now_s()
      let delta_ms = int.max(min_delay_ms, int.max(0, ts - now) * 1000)
      let sleep_ms = int.min(delta_ms, max_timer_sleep_ms)
      let t = process.send_after(state.self, sleep_ms, Tick)
      State(..state, timer: Some(t))
    }
  }
}

// ---------------------------------------------------------------------------
// Validation & CRUD builders
// ---------------------------------------------------------------------------

fn validate_and_build(
  state: State,
  id: String,
  params: ScheduleParams,
  now: Int,
) -> Result(Schedule, RegistryError) {
  use name <- result.try(
    schedule.validate_name(params.name) |> result.replace_error(InvalidName),
  )
  use prompt <- result.try(
    schedule.validate_prompt(params.prompt)
    |> result.replace_error(InvalidPrompt),
  )
  use tz <- result.try(validate_timezone(state.timezones, params.timezone))
  use auto_archive <- result.try(
    schedule.validate_auto_archive(params.auto_archive_after_runs)
    |> result.replace_error(InvalidAutoArchive),
  )
  use Nil <- result.try(
    state.hooks.validate_bot(params.bot_id)
    |> result.replace_error(BotUnknown(params.bot_id)),
  )
  let project_slug = normalize_opt_slug(params.project_slug)
  use Nil <- result.try(case project_slug {
    None -> Ok(Nil)
    Some(slug) ->
      state.hooks.validate_project(slug)
      |> result.replace_error(ProjectUnknown(slug))
  })
  use #(trigger, next_run_at) <- result.try(validate_trigger(
    params.trigger,
    params.enabled,
    tz,
    now,
    state.hooks.tz_resolver,
  ))
  let effective_archive = case params.thread_mode {
    PerRun -> auto_archive
    Persistent -> None
  }
  Ok(Schedule(
    id: id,
    name: name,
    bot_id: params.bot_id,
    project_slug: project_slug,
    prompt: prompt,
    trigger: trigger,
    timezone: tz,
    thread_mode: params.thread_mode,
    persistent_thread_id: None,
    auto_archive_after_runs: effective_archive,
    enabled: params.enabled,
    disabled_reason: None,
    consecutive_failures: 0,
    next_run_at: next_run_at,
    last_run_at: None,
    created_at: now,
    updated_at: now,
  ))
}

fn validate_and_merge(
  state: State,
  existing: Schedule,
  patch: ScheduleUpdate,
  now: Int,
) -> Result(Schedule, RegistryError) {
  use name <- result.try(case patch.name {
    None -> Ok(existing.name)
    Some(raw) ->
      schedule.validate_name(raw) |> result.replace_error(InvalidName)
  })
  use prompt <- result.try(case patch.prompt {
    None -> Ok(existing.prompt)
    Some(raw) ->
      schedule.validate_prompt(raw) |> result.replace_error(InvalidPrompt)
  })
  use bot_id <- result.try(case patch.bot_id {
    None -> Ok(existing.bot_id)
    Some(bid) ->
      state.hooks.validate_bot(bid)
      |> result.replace_error(BotUnknown(bid))
      |> result.replace(bid)
  })
  use project_slug <- result.try(case patch.project_slug {
    None -> Ok(existing.project_slug)
    Some(opt_slug) -> {
      let norm = normalize_opt_slug(opt_slug)
      case norm {
        None -> Ok(None)
        Some(slug) ->
          state.hooks.validate_project(slug)
          |> result.replace_error(ProjectUnknown(slug))
          |> result.replace(Some(slug))
      }
    }
  })
  use tz <- result.try(case patch.timezone {
    None -> Ok(existing.timezone)
    Some(raw) -> validate_timezone(state.timezones, raw)
  })
  let thread_mode = option.unwrap(patch.thread_mode, existing.thread_mode)
  use auto_archive <- result.try(case patch.auto_archive_after_runs {
    None -> Ok(existing.auto_archive_after_runs)
    Some(opt_n) ->
      schedule.validate_auto_archive(opt_n)
      |> result.replace_error(InvalidAutoArchive)
  })
  let enabled = option.unwrap(patch.enabled, existing.enabled)
  let raw_trigger = option.unwrap(patch.trigger, existing.trigger)
  use #(trigger, next_run_at) <- result.try(validate_trigger(
    raw_trigger,
    enabled,
    tz,
    now,
    state.hooks.tz_resolver,
  ))
  // Clear persistent_thread_id if switching to PerRun OR if the bot/project
  // changed (existing thread keeps its frozen bot/project as history).
  let persistent_thread_id = case
    thread_mode,
    bot_id == existing.bot_id && project_slug == existing.project_slug
  {
    Persistent, True -> existing.persistent_thread_id
    _, _ -> None
  }
  let effective_archive = case thread_mode {
    PerRun -> auto_archive
    Persistent -> None
  }
  // Re-enabling clears disabled_reason and resets consecutive_failures.
  let #(disabled_reason, consecutive_failures) = case
    existing.enabled,
    enabled
  {
    False, True -> #(None, 0)
    True, False -> #(None, existing.consecutive_failures)
    _, _ -> #(existing.disabled_reason, existing.consecutive_failures)
  }
  Ok(
    Schedule(
      ..existing,
      name: name,
      bot_id: bot_id,
      project_slug: project_slug,
      prompt: prompt,
      trigger: trigger,
      timezone: tz,
      thread_mode: thread_mode,
      persistent_thread_id: persistent_thread_id,
      auto_archive_after_runs: effective_archive,
      enabled: enabled,
      disabled_reason: disabled_reason,
      consecutive_failures: consecutive_failures,
      next_run_at: next_run_at,
      updated_at: now,
    ),
  )
}

fn validate_timezone(
  known: Set(String),
  raw: String,
) -> Result(String, RegistryError) {
  let trimmed = string.trim(raw)
  case set.contains(known, trimmed) {
    True -> Ok(trimmed)
    False -> Error(InvalidTimezone)
  }
}

fn validate_trigger(
  trigger: schedule.Trigger,
  enabled: Bool,
  tz: String,
  now: Int,
  resolver: TzResolver,
) -> Result(#(schedule.Trigger, Option(Int)), RegistryError) {
  case trigger {
    Cron(expr) -> {
      let trimmed = string.trim(expr)
      use spec <- result.try(
        schedule.parse_cron(trimmed) |> result.map_error(InvalidCron),
      )
      case enabled {
        False -> Ok(#(Cron(trimmed), None))
        True -> {
          use next <- result.try(
            schedule.next_fire(spec, now, tz, resolver)
            |> result.map_error(InvalidCron),
          )
          Ok(#(Cron(trimmed), Some(next)))
        }
      }
    }
    Once(run_at) ->
      case enabled {
        False ->
          case run_at > 0 {
            True -> Ok(#(Once(run_at), None))
            False -> Error(InvalidRunAt)
          }
        True -> {
          use valid_ts <- result.try(
            schedule.validate_once_future(run_at, now)
            |> result.replace_error(InvalidRunAt),
          )
          Ok(#(Once(valid_ts), Some(valid_ts)))
        }
      }
  }
}

fn normalize_opt_slug(opt: Option(String)) -> Option(String) {
  case opt {
    None -> None
    Some(raw) ->
      case string.trim(raw) |> string.lowercase {
        "" -> None
        slug -> Some(slug)
      }
  }
}

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------

fn rows_by_id(rows: List(Schedule)) -> Dict(String, Schedule) {
  list.fold(rows, dict.new(), fn(acc, row) { dict.insert(acc, row.id, row) })
}

fn max_schedule_counter(rows: List(Schedule)) -> Int {
  list.fold(rows, 0, fn(acc, row) {
    case string.starts_with(row.id, "sch") {
      True ->
        case int.parse(string.drop_start(row.id, 3)) {
          Ok(n) -> int.max(acc, n)
          Error(_) -> acc
        }
      False -> acc
    }
  })
}

fn mint_run_id(now: Int, counter: Int) -> String {
  let rand =
    crypto.strong_random_bytes(4)
    |> bit_array.base16_encode
    |> string.lowercase
  "sr" <> int.to_string(now) <> "-" <> int.to_string(counter) <> "-" <> rand
}

fn find_active_by_run_id(
  active: Dict(String, ActiveRun),
  run_id: String,
) -> Result(ActiveRun, Nil) {
  active
  |> dict.values
  |> list.find(fn(a) { a.run_id == run_id })
}

fn find_active_by_monitor(
  active: Dict(String, ActiveRun),
  mon: Monitor,
) -> Result(ActiveRun, Nil) {
  active
  |> dict.values
  |> list.find(fn(a) { a.monitor == mon })
}

// ---------------------------------------------------------------------------
// Client helpers
// ---------------------------------------------------------------------------

const crud_call_timeout_ms = 20_000

pub fn list_schedules(
  registry: Subject(Msg),
) -> Result(List(Schedule), RegistryError) {
  actor.call(registry, 5000, List)
}

pub fn get_schedule(
  registry: Subject(Msg),
  id: String,
) -> Result(Schedule, RegistryError) {
  actor.call(registry, 5000, fn(reply) { Get(id, reply) })
}

pub fn create_schedule(
  registry: Subject(Msg),
  params: ScheduleParams,
) -> Result(Schedule, RegistryError) {
  actor.call(registry, crud_call_timeout_ms, fn(reply) { Create(params, reply) })
}

pub fn update_schedule(
  registry: Subject(Msg),
  id: String,
  patch: ScheduleUpdate,
) -> Result(Schedule, RegistryError) {
  actor.call(registry, crud_call_timeout_ms, fn(reply) {
    Update(id, patch, reply)
  })
}

pub fn set_enabled(
  registry: Subject(Msg),
  id: String,
  enabled: Bool,
) -> Result(Schedule, RegistryError) {
  actor.call(registry, crud_call_timeout_ms, fn(reply) {
    SetEnabled(id, enabled, reply)
  })
}

pub fn delete_schedule(
  registry: Subject(Msg),
  id: String,
) -> Result(Nil, RegistryError) {
  actor.call(registry, crud_call_timeout_ms, fn(reply) { Delete(id, reply) })
}

pub fn run_now(
  registry: Subject(Msg),
  id: String,
) -> Result(ScheduleRun, RegistryError) {
  actor.call(registry, crud_call_timeout_ms, fn(reply) { RunNow(id, reply) })
}

pub fn list_runs(
  registry: Subject(Msg),
  schedule_id: String,
  limit: Int,
) -> Result(List(ScheduleRun), RegistryError) {
  actor.call(registry, 5000, fn(reply) { ListRuns(schedule_id, limit, reply) })
}

pub fn list_timezones(registry: Subject(Msg)) -> List(String) {
  actor.call(registry, 5000, ListTimezones)
}

pub fn active_schedule_ids(registry: Subject(Msg)) -> List(String) {
  actor.call(registry, 5000, ActiveScheduleIds)
}

/// Subscribe `sub` to live schedule/run change notifications.
pub fn subscribe(registry: Subject(Msg), sub: Subject(Nil)) -> Nil {
  process.send(registry, Subscribe(sub))
}

/// Unsubscribe `sub` from live schedule/run change notifications.
pub fn unsubscribe(registry: Subject(Msg), sub: Subject(Nil)) -> Nil {
  process.send(registry, Unsubscribe(sub))
}

/// Return the number of active subscribers (diagnostic/test helper).
pub fn subscriber_count(registry: Subject(Msg)) -> Int {
  actor.call(registry, 5000, SubscriberCount)
}

/// Trigger an immediate tick check (deterministic test helper).
pub fn tick_now(registry: Subject(Msg)) -> Nil {
  process.send(registry, Tick)
}
