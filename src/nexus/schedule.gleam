//// Pure scheduled-tasks domain (`docs/plans/scheduled-tasks.md`, Phase 1):
//// schedule and run types, validation, 5-field Vixie/POSIX cron parser &
//// matcher, DST-aware next-fire calculator behind an injectable `TzResolver`
//// seam, and deterministic title formatting.
////
//// Like `nexus/bot` and `nexus/project`, this module never touches the
//// network, actors, or the store. Everything schedule-sourced (names,
//// prompts, cron expressions, error strings) is hostile text under the UI
//// contract.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Maximum length (in graphemes) of a schedule display name.
pub const max_name_length = 120

/// Maximum PostgreSQL `int4` value for `auto_archive_after_runs`.
pub const max_auto_archive_runs = 2_147_483_647

/// How a schedule triggers.
pub type Trigger {
  /// Standard 5-field cron expression (`minute hour dom month dow`).
  Cron(expr: String)
  /// Single wall-clock execution instant (UTC epoch seconds).
  Once(run_at: Int)
}

/// How scheduled runs map to Nexus threads.
pub type ThreadMode {
  /// Create a fresh thread for every run (`<Schedule Name> — YYYY-MM-DD HH:MM`).
  PerRun
  /// Reuse `schedule.persistent_thread_id` (`<Schedule Name>`), appending each
  /// run's prompt as a new turn.
  Persistent
}

pub fn thread_mode_to_string(mode: ThreadMode) -> String {
  case mode {
    PerRun -> "per_run"
    Persistent -> "persistent"
  }
}

pub fn thread_mode_from_string(raw: String) -> Result(ThreadMode, Nil) {
  case string.trim(raw) |> string.lowercase {
    "per_run" -> Ok(PerRun)
    "persistent" -> Ok(Persistent)
    _ -> Error(Nil)
  }
}

/// What initiated a `ScheduleRun`.
pub type RunTrigger {
  Scheduled
  Manual
}

pub fn run_trigger_to_string(trigger: RunTrigger) -> String {
  case trigger {
    Scheduled -> "scheduled"
    Manual -> "manual"
  }
}

pub fn run_trigger_from_string(raw: String) -> Result(RunTrigger, Nil) {
  case string.trim(raw) |> string.lowercase {
    "scheduled" -> Ok(Scheduled)
    "manual" -> Ok(Manual)
    _ -> Error(Nil)
  }
}

/// Lifecycle status of a `ScheduleRun`.
pub type RunStatus {
  Running
  Succeeded
  Failed
  Skipped
  Missed
}

pub fn run_status_to_string(status: RunStatus) -> String {
  case status {
    Running -> "running"
    Succeeded -> "succeeded"
    Failed -> "failed"
    Skipped -> "skipped"
    Missed -> "missed"
  }
}

pub fn run_status_from_string(raw: String) -> Result(RunStatus, Nil) {
  case string.trim(raw) |> string.lowercase {
    "running" -> Ok(Running)
    "succeeded" -> Ok(Succeeded)
    "failed" -> Ok(Failed)
    "skipped" -> Ok(Skipped)
    "missed" -> Ok(Missed)
    _ -> Error(Nil)
  }
}

/// A persisted schedule — both the stored row and the public shape (no secrets).
pub type Schedule {
  Schedule(
    id: String,
    name: String,
    bot_id: String,
    project_slug: Option(String),
    prompt: String,
    trigger: Trigger,
    timezone: String,
    thread_mode: ThreadMode,
    persistent_thread_id: Option(String),
    auto_archive_after_runs: Option(Int),
    enabled: Bool,
    disabled_reason: Option(String),
    consecutive_failures: Int,
    next_run_at: Option(Int),
    last_run_at: Option(Int),
    created_at: Int,
    updated_at: Int,
  )
}

/// One audit row in `schedule_run`.
pub type ScheduleRun {
  ScheduleRun(
    id: String,
    schedule_id: String,
    thread_id: Option(String),
    trigger: RunTrigger,
    status: RunStatus,
    scheduled_at: Int,
    started_at: Int,
    finished_at: Option(Int),
    error: Option(String),
  )
}

/// Create input for a new schedule.
pub type ScheduleParams {
  ScheduleParams(
    name: String,
    bot_id: String,
    project_slug: Option(String),
    prompt: String,
    trigger: Trigger,
    timezone: String,
    thread_mode: ThreadMode,
    auto_archive_after_runs: Option(Int),
    enabled: Bool,
  )
}

/// Patch input for updating an existing schedule.
/// Present fields replace; absent fields keep the stored value.
pub type ScheduleUpdate {
  ScheduleUpdate(
    name: Option(String),
    bot_id: Option(String),
    project_slug: Option(Option(String)),
    prompt: Option(String),
    trigger: Option(Trigger),
    timezone: Option(String),
    thread_mode: Option(ThreadMode),
    auto_archive_after_runs: Option(Option(Int)),
    enabled: Option(Bool),
  )
}

/// Validation errors for schedule creation and updates.
pub type ScheduleError {
  InvalidName
  InvalidPrompt
  InvalidCron(reason: String)
  InvalidRunAt
  InvalidTimezone
  InvalidAutoArchive
}

pub fn describe(error: ScheduleError) -> String {
  case error {
    InvalidName ->
      "Schedule name must be between 1 and "
      <> int.to_string(max_name_length)
      <> " characters"
    InvalidPrompt -> "Schedule prompt can't be blank"
    InvalidCron(reason) -> "Invalid cron expression: " <> reason
    InvalidRunAt -> "One-shot run time must be in the future"
    InvalidTimezone -> "Unknown IANA timezone"
    InvalidAutoArchive -> "Auto-archive run count must be at least 1 when set"
  }
}

/// Validate a schedule display name: trimmed, 1..120 characters.
pub fn validate_name(name: String) -> Result(String, ScheduleError) {
  let trimmed = string.trim(name)
  let len = string.length(trimmed)
  case len >= 1 && len <= max_name_length {
    True -> Ok(trimmed)
    False -> Error(InvalidName)
  }
}

/// Validate a schedule prompt: trimmed and non-empty.
pub fn validate_prompt(prompt: String) -> Result(String, ScheduleError) {
  case string.trim(prompt) {
    "" -> Error(InvalidPrompt)
    trimmed -> Ok(trimmed)
  }
}

/// Validate an optional auto-archive retention count (`1..2_147_483_647` when set).
pub fn validate_auto_archive(
  runs: Option(Int),
) -> Result(Option(Int), ScheduleError) {
  case runs {
    None -> Ok(None)
    Some(n) if n >= 1 && n <= max_auto_archive_runs -> Ok(Some(n))
    Some(_) -> Error(InvalidAutoArchive)
  }
}

/// Validate that an enabled one-shot schedule's `run_at` is strictly in the future.
pub fn validate_once_future(
  run_at: Int,
  now: Int,
) -> Result(Int, ScheduleError) {
  case run_at > now {
    True -> Ok(run_at)
    False -> Error(InvalidRunAt)
  }
}

// ---------------------------------------------------------------------------
// 5-field cron parser & matcher
// ---------------------------------------------------------------------------

/// Parsed 5-field Vixie/POSIX cron specification.
/// Each field list is sorted ascending and deduplicated.
pub type CronSpec {
  CronSpec(
    minutes: List(Int),
    hours: List(Int),
    doms: List(Int),
    months: List(Int),
    dows: List(Int),
    /// True when the day-of-month field was not bare `*`.
    dom_restricted: Bool,
    /// True when the day-of-week field was not bare `*`.
    dow_restricted: Bool,
  )
}

/// Parse a 5-field cron expression (`minute hour dom month dow`).
///
/// Supports `*`, single values, comma lists (`1,15`), ranges (`1-5`),
/// steps (`*/15`, `1-30/5`, `5/10`), and case-insensitive month (`JAN`–`DEC`)
/// and day-of-week (`SUN`–`SAT`) names. Both `0` and `7` mean Sunday.
pub fn parse_cron(expr: String) -> Result(CronSpec, String) {
  let fields =
    expr
    |> string.trim
    |> split_whitespace
  case fields {
    [min_f, hour_f, dom_f, month_f, dow_f] -> {
      use minutes <- result.try(parse_field(min_f, 0, 59, no_names, "minute"))
      use hours <- result.try(parse_field(hour_f, 0, 23, no_names, "hour"))
      use doms <- result.try(parse_field(dom_f, 1, 31, no_names, "day-of-month"))
      use months <- result.try(parse_field(month_f, 1, 12, month_name, "month"))
      use raw_dows <- result.try(parse_field(
        dow_f,
        0,
        7,
        dow_name,
        "day-of-week",
      ))
      let dows =
        raw_dows
        |> list.map(fn(d) {
          case d {
            7 -> 0
            other -> other
          }
        })
        |> list.unique
        |> list.sort(int.compare)
      Ok(CronSpec(
        minutes: minutes,
        hours: hours,
        doms: doms,
        months: months,
        dows: dows,
        // Vixie/cronie semantics: fields beginning with `*` (including stepped
        // wildcards like `*/2`) are wildcard-based (unrestricted for the OR rule).
        dom_restricted: !string.starts_with(dom_f, "*"),
        dow_restricted: !string.starts_with(dow_f, "*"),
      ))
    }
    _ -> Error("expected exactly 5 space-separated fields")
  }
}

fn split_whitespace(text: String) -> List(String) {
  text
  |> string.replace("\t", " ")
  |> string.replace("\n", " ")
  |> string.replace("\r", " ")
  |> string.split(" ")
  |> list.filter(fn(part) { part != "" })
}

fn no_names(_: String) -> Result(Int, Nil) {
  Error(Nil)
}

fn month_name(token: String) -> Result(Int, Nil) {
  case string.uppercase(token) {
    "JAN" -> Ok(1)
    "FEB" -> Ok(2)
    "MAR" -> Ok(3)
    "APR" -> Ok(4)
    "MAY" -> Ok(5)
    "JUN" -> Ok(6)
    "JUL" -> Ok(7)
    "AUG" -> Ok(8)
    "SEP" -> Ok(9)
    "OCT" -> Ok(10)
    "NOV" -> Ok(11)
    "DEC" -> Ok(12)
    _ -> Error(Nil)
  }
}

fn dow_name(token: String) -> Result(Int, Nil) {
  case string.uppercase(token) {
    "SUN" -> Ok(0)
    "MON" -> Ok(1)
    "TUE" -> Ok(2)
    "WED" -> Ok(3)
    "THU" -> Ok(4)
    "FRI" -> Ok(5)
    "SAT" -> Ok(6)
    _ -> Error(Nil)
  }
}

fn parse_field(
  field: String,
  min: Int,
  max: Int,
  lookup: fn(String) -> Result(Int, Nil),
  label: String,
) -> Result(List(Int), String) {
  let parts = string.split(field, ",")
  use lists <- result.try(
    list.try_map(parts, fn(part) { parse_item(part, min, max, lookup, label) }),
  )
  let values =
    lists
    |> list.flatten
    |> list.unique
    |> list.sort(int.compare)
  case values {
    [] -> Error("empty " <> label <> " field")
    _ -> Ok(values)
  }
}

fn parse_item(
  item: String,
  min: Int,
  max: Int,
  lookup: fn(String) -> Result(Int, Nil),
  label: String,
) -> Result(List(Int), String) {
  case item {
    "" -> Error("empty entry in " <> label <> " field")
    _ -> {
      let #(base, step_opt) = case string.split(item, "/") {
        [b] -> #(b, Ok(None))
        [b, s] ->
          case int.parse(s) {
            Ok(n) if n >= 1 -> #(b, Ok(Some(n)))
            _ -> #(b, Error("invalid step '" <> s <> "' in " <> label))
          }
        _ -> #(item, Error("invalid step syntax '" <> item <> "' in " <> label))
      }
      use step_opt <- result.try(step_opt)
      case base {
        "*" -> {
          let step = option.unwrap(step_opt, 1)
          Ok(stepped_range(min, max, step, []))
        }
        _ ->
          case string.split(base, "-") {
            [single] -> {
              use val <- result.try(parse_atom(single, min, max, lookup, label))
              case step_opt {
                None -> Ok([val])
                Some(step) -> Ok(stepped_range(val, max, step, []))
              }
            }
            [start_s, end_s] -> {
              use start <- result.try(parse_atom(
                start_s,
                min,
                max,
                lookup,
                label,
              ))
              use end <- result.try(parse_atom(end_s, min, max, lookup, label))
              case start <= end {
                True -> {
                  let step = option.unwrap(step_opt, 1)
                  Ok(stepped_range(start, end, step, []))
                }
                False ->
                  Error(
                    "range start exceeds end in "
                    <> label
                    <> " ('"
                    <> base
                    <> "')",
                  )
              }
            }
            _ -> Error("invalid range '" <> base <> "' in " <> label)
          }
      }
    }
  }
}

fn parse_atom(
  token: String,
  min: Int,
  max: Int,
  lookup: fn(String) -> Result(Int, Nil),
  label: String,
) -> Result(Int, String) {
  let parsed = case int.parse(token) {
    Ok(n) -> Ok(n)
    Error(_) -> lookup(token)
  }
  case parsed {
    Ok(n) if n >= min && n <= max -> Ok(n)
    Ok(_) ->
      Error(
        "value '"
        <> token
        <> "' out of range "
        <> int.to_string(min)
        <> ".."
        <> int.to_string(max)
        <> " in "
        <> label,
      )
    Error(_) -> Error("invalid value '" <> token <> "' in " <> label)
  }
}

fn stepped_range(
  current: Int,
  end: Int,
  step: Int,
  acc: List(Int),
) -> List(Int) {
  case current > end {
    True -> list.reverse(acc)
    False -> stepped_range(current + step, end, step, [current, ..acc])
  }
}

// ---------------------------------------------------------------------------
// Wall-clock local date/time & injectable TzResolver seam
// ---------------------------------------------------------------------------

/// Decomposed wall-clock local date/time in an IANA timezone.
/// `dow` uses 0 = Sunday .. 6 = Saturday.
pub type LocalDateTime {
  LocalDateTime(
    year: Int,
    month: Int,
    day: Int,
    hour: Int,
    minute: Int,
    dow: Int,
  )
}

/// Resolution of a wall-clock local `(year, month, day, hour, minute)` in an
/// IANA timezone to UTC epoch seconds.
pub type LocalResolution {
  /// Normal wall-clock time: maps to one UTC instant.
  Unique(epoch_s: Int)
  /// DST fall-back fold: maps to two UTC instants (`first_epoch_s < second_epoch_s`).
  Ambiguous(first_epoch_s: Int, second_epoch_s: Int)
  /// DST spring-forward gap: wall-clock time does not exist in this timezone.
  NonExistent
}

/// Injectable timezone seam: Postgres `AT TIME ZONE` in production,
/// deterministic fake resolvers in offline unit tests.
pub type TzResolver {
  TzResolver(
    local_parts: fn(Int, String) -> Result(LocalDateTime, String),
    resolve_local: fn(Int, Int, Int, Int, Int, String) ->
      Result(LocalResolution, String),
  )
}

/// Pure UTC `TzResolver` (no DB or external dependencies).
pub fn utc_resolver() -> TzResolver {
  TzResolver(
    local_parts: fn(epoch_s, _tz) { Ok(epoch_to_utc(epoch_s)) },
    resolve_local: fn(y, m, d, h, min, _tz) {
      Ok(Unique(utc_to_epoch(y, m, d, h, min)))
    },
  )
}

/// Test whether a wall-clock `LocalDateTime` satisfies `spec` using standard
/// Vixie/POSIX DOM/DOW semantics: if both DOM and DOW are restricted, either
/// matching satisfies the day constraint.
pub fn matches_local(spec: CronSpec, dt: LocalDateTime) -> Bool {
  let month_ok = list.contains(spec.months, dt.month)
  let hour_ok = list.contains(spec.hours, dt.hour)
  let min_ok = list.contains(spec.minutes, dt.minute)
  month_ok && hour_ok && min_ok && day_matches(spec, dt.day, dt.dow)
}

fn day_matches(spec: CronSpec, day: Int, dow: Int) -> Bool {
  let dom_ok = list.contains(spec.doms, day)
  let dow_ok = list.contains(spec.dows, dow)
  case spec.dom_restricted, spec.dow_restricted {
    // Neither field is wildcard-based: Vixie OR semantics.
    True, True -> dom_ok || dow_ok
    // At least one field is wildcard-based (`*` or `*/n`): intersect both sets.
    _, _ -> dom_ok && dow_ok
  }
}

/// Compute the earliest UTC epoch second strictly after `after_epoch_s` that
/// matches `spec` in `tz`.
///
/// DST rules:
/// - Spring-forward gaps (`NonExistent`): skipped; advances to the next valid
///   matching wall-clock tick.
/// - Fall-back folds (`Ambiguous(first, _second)`): fires once on the first
///   occurrence (`first > after_epoch_s`), never a second time.
pub fn next_fire(
  spec: CronSpec,
  after_epoch_s: Int,
  tz: String,
  resolver: TzResolver,
) -> Result(Int, String) {
  // Start at the next whole minute strictly after `after_epoch_s`.
  let start_epoch = floor_div(after_epoch_s, 60) * 60 + 60
  use start_local <- result.try(resolver.local_parts(start_epoch, tz))
  let max_year = start_local.year + 8
  search_next(
    spec,
    after_epoch_s,
    tz,
    resolver,
    start_local.year,
    start_local.month,
    start_local.day,
    start_local.hour,
    start_local.minute,
    max_year,
    0,
  )
}

/// Compute up to `count` consecutive future fire times strictly after
/// `after_epoch_s` (used by the Settings UI to preview upcoming runs).
pub fn next_fires(
  spec: CronSpec,
  after_epoch_s: Int,
  tz: String,
  count: Int,
  resolver: TzResolver,
) -> Result(List(Int), String) {
  collect_fires(spec, after_epoch_s, tz, count, resolver, [])
}

fn collect_fires(
  spec: CronSpec,
  cursor: Int,
  tz: String,
  remaining: Int,
  resolver: TzResolver,
  acc: List(Int),
) -> Result(List(Int), String) {
  case remaining <= 0 {
    True -> Ok(list.reverse(acc))
    False -> {
      use next <- result.try(next_fire(spec, cursor, tz, resolver))
      collect_fires(spec, next, tz, remaining - 1, resolver, [next, ..acc])
    }
  }
}

const max_search_steps = 4096

fn search_next(
  spec: CronSpec,
  after_epoch_s: Int,
  tz: String,
  resolver: TzResolver,
  year: Int,
  month: Int,
  day: Int,
  hour: Int,
  minute: Int,
  max_year: Int,
  steps: Int,
) -> Result(Int, String) {
  case year > max_year || steps >= max_search_steps {
    True -> Error("cron expression never matches a valid calendar date")
    False ->
      // 1. Find next matching month >= `month`
      case first_gte(spec.months, month) {
        None ->
          search_next(
            spec,
            after_epoch_s,
            tz,
            resolver,
            year + 1,
            1,
            1,
            0,
            0,
            max_year,
            steps + 1,
          )
        Some(m) if m > month ->
          search_next(
            spec,
            after_epoch_s,
            tz,
            resolver,
            year,
            m,
            1,
            0,
            0,
            max_year,
            steps + 1,
          )
        Some(_) -> {
          // 2. Find next matching day >= `day` within (year, month)
          let max_day = days_in_month(year, month)
          case find_matching_day(spec, year, month, day, max_day) {
            None -> {
              let #(ny, nm) = next_month(year, month)
              search_next(
                spec,
                after_epoch_s,
                tz,
                resolver,
                ny,
                nm,
                1,
                0,
                0,
                max_year,
                steps + 1,
              )
            }
            Some(d) if d > day ->
              search_next(
                spec,
                after_epoch_s,
                tz,
                resolver,
                year,
                month,
                d,
                0,
                0,
                max_year,
                steps + 1,
              )
            Some(_) ->
              // 3. Find next matching hour >= `hour`
              case first_gte(spec.hours, hour) {
                None -> {
                  let #(ny, nm, nd) = next_day(year, month, day)
                  search_next(
                    spec,
                    after_epoch_s,
                    tz,
                    resolver,
                    ny,
                    nm,
                    nd,
                    0,
                    0,
                    max_year,
                    steps + 1,
                  )
                }
                Some(h) if h > hour ->
                  search_next(
                    spec,
                    after_epoch_s,
                    tz,
                    resolver,
                    year,
                    month,
                    day,
                    h,
                    0,
                    max_year,
                    steps + 1,
                  )
                Some(_) ->
                  // 4. Find next matching minute >= `minute`
                  case first_gte(spec.minutes, minute) {
                    None -> {
                      let #(ny, nm, nd, nh) = next_hour(year, month, day, hour)
                      search_next(
                        spec,
                        after_epoch_s,
                        tz,
                        resolver,
                        ny,
                        nm,
                        nd,
                        nh,
                        0,
                        max_year,
                        steps + 1,
                      )
                    }
                    Some(min) -> {
                      use resolved <- result.try(resolver.resolve_local(
                        year,
                        month,
                        day,
                        hour,
                        min,
                        tz,
                      ))
                      case resolved {
                        Unique(epoch_s) if epoch_s > after_epoch_s -> Ok(epoch_s)
                        Ambiguous(first_epoch_s, _)
                          if first_epoch_s > after_epoch_s
                        -> Ok(first_epoch_s)
                        // NonExistent (spring-forward gap), or already-fired
                        // first occurrence of a fall-back fold: advance 1 min.
                        _ -> {
                          let #(ny, nm, nd, nh, nmin) =
                            next_minute(year, month, day, hour, min)
                          search_next(
                            spec,
                            after_epoch_s,
                            tz,
                            resolver,
                            ny,
                            nm,
                            nd,
                            nh,
                            nmin,
                            max_year,
                            steps + 1,
                          )
                        }
                      }
                    }
                  }
              }
          }
        }
      }
  }
}

fn first_gte(sorted: List(Int), target: Int) -> Option(Int) {
  case sorted {
    [] -> None
    [x, ..rest] ->
      case x >= target {
        True -> Some(x)
        False -> first_gte(rest, target)
      }
  }
}

fn find_matching_day(
  spec: CronSpec,
  year: Int,
  month: Int,
  day: Int,
  max_day: Int,
) -> Option(Int) {
  case day > max_day {
    True -> None
    False ->
      case day_matches(spec, day, day_of_week(year, month, day)) {
        True -> Some(day)
        False -> find_matching_day(spec, year, month, day + 1, max_day)
      }
  }
}

fn next_month(year: Int, month: Int) -> #(Int, Int) {
  case month >= 12 {
    True -> #(year + 1, 1)
    False -> #(year, month + 1)
  }
}

fn next_day(year: Int, month: Int, day: Int) -> #(Int, Int, Int) {
  case day >= days_in_month(year, month) {
    True -> {
      let #(ny, nm) = next_month(year, month)
      #(ny, nm, 1)
    }
    False -> #(year, month, day + 1)
  }
}

fn next_hour(
  year: Int,
  month: Int,
  day: Int,
  hour: Int,
) -> #(Int, Int, Int, Int) {
  case hour >= 23 {
    True -> {
      let #(ny, nm, nd) = next_day(year, month, day)
      #(ny, nm, nd, 0)
    }
    False -> #(year, month, day, hour + 1)
  }
}

fn next_minute(
  year: Int,
  month: Int,
  day: Int,
  hour: Int,
  minute: Int,
) -> #(Int, Int, Int, Int, Int) {
  case minute >= 59 {
    True -> {
      let #(ny, nm, nd, nh) = next_hour(year, month, day, hour)
      #(ny, nm, nd, nh, 0)
    }
    False -> #(year, month, day, hour, minute + 1)
  }
}

// ---------------------------------------------------------------------------
// Formatting
// ---------------------------------------------------------------------------

/// Format the deterministic title for a `per_run` scheduled thread:
/// `<Schedule Name> — <YYYY-MM-DD HH:MM>` in the schedule's timezone.
pub fn format_per_run_title(
  schedule_name: String,
  dt: LocalDateTime,
) -> String {
  schedule_name
  <> " — "
  <> pad4(dt.year)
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

// ---------------------------------------------------------------------------
// Pure Gregorian calendar math (Howard Hinnant's civil/days algorithms)
// ---------------------------------------------------------------------------

pub fn is_leap_year(year: Int) -> Bool {
  { year % 4 == 0 && year % 100 != 0 } || year % 400 == 0
}

pub fn days_in_month(year: Int, month: Int) -> Int {
  case month {
    1 | 3 | 5 | 7 | 8 | 10 | 12 -> 31
    4 | 6 | 9 | 11 -> 30
    2 ->
      case is_leap_year(year) {
        True -> 29
        False -> 28
      }
    _ -> 30
  }
}

/// Day of week for a Gregorian calendar date: 0 = Sunday .. 6 = Saturday.
pub fn day_of_week(year: Int, month: Int, day: Int) -> Int {
  let days = days_from_civil(year, month, day)
  // 1970-01-01 (days = 0) was a Thursday (4).
  floor_mod(days + 4, 7)
}

/// Convert UTC epoch seconds to `LocalDateTime` in UTC.
pub fn epoch_to_utc(epoch_s: Int) -> LocalDateTime {
  let days = floor_div(epoch_s, 86_400)
  let rem = floor_mod(epoch_s, 86_400)
  let hour = rem / 3600
  let minute = { rem % 3600 } / 60
  let #(year, month, day) = civil_from_days(days)
  let dow = floor_mod(days + 4, 7)
  LocalDateTime(
    year: year,
    month: month,
    day: day,
    hour: hour,
    minute: minute,
    dow: dow,
  )
}

/// Convert a UTC date/time (seconds = 0) to UTC epoch seconds.
pub fn utc_to_epoch(
  year: Int,
  month: Int,
  day: Int,
  hour: Int,
  minute: Int,
) -> Int {
  days_from_civil(year, month, day) * 86_400 + hour * 3600 + minute * 60
}

/// Days since 1970-01-01 (Howard Hinnant's `days_from_civil`).
fn days_from_civil(year: Int, month: Int, day: Int) -> Int {
  let y = case month <= 2 {
    True -> year - 1
    False -> year
  }
  let era = case y >= 0 {
    True -> y / 400
    False -> { y - 399 } / 400
  }
  let yoe = y - era * 400
  let m_adj = case month > 2 {
    True -> month - 3
    False -> month + 9
  }
  let doy = { 153 * m_adj + 2 } / 5 + day - 1
  let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
  era * 146_097 + doe - 719_468
}

/// Inverse of `days_from_civil` (Howard Hinnant's `civil_from_days`).
fn civil_from_days(z: Int) -> #(Int, Int, Int) {
  let z = z + 719_468
  let era = case z >= 0 {
    True -> z / 146_097
    False -> { z - 146_096 } / 146_097
  }
  let doe = z - era * 146_097
  let yoe = { doe - doe / 1460 + doe / 36_524 - doe / 146_096 } / 365
  let y = yoe + era * 400
  let doy = doe - { 365 * yoe + yoe / 4 - yoe / 100 }
  let mp = { 5 * doy + 2 } / 153
  let d = doy - { 153 * mp + 2 } / 5 + 1
  let m = case mp < 10 {
    True -> mp + 3
    False -> mp - 9
  }
  let year = case m <= 2 {
    True -> y + 1
    False -> y
  }
  #(year, m, d)
}

fn floor_div(a: Int, b: Int) -> Int {
  let q = a / b
  let r = a % b
  case r < 0 {
    True -> q - 1
    False -> q
  }
}

fn floor_mod(a: Int, b: Int) -> Int {
  let r = a % b
  case r < 0 {
    True -> r + b
    False -> r
  }
}
