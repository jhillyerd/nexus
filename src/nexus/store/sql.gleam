//// This module contains the code to run the sql queries defined in
//// `./src/nexus/store/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/option.{type Option}
import pog

/// A row you get from running the `advisory_xact_lock` query
/// defined in `./src/nexus/store/sql/advisory_xact_lock.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type AdvisoryXactLockRow {
  AdvisoryXactLockRow(locked: Int)
}

/// Acquire a transaction-scoped advisory lock as its own statement before a
/// guarded write so the subsequent statement takes a fresh READ COMMITTED
/// snapshot after waiting on the lock.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn advisory_xact_lock(
  db: pog.Connection,
  arg_1: Int,
) -> Result(pog.Returned(AdvisoryXactLockRow), pog.QueryError) {
  let decoder = {
    use locked <- decode.field(0, decode.int)
    decode.success(AdvisoryXactLockRow(locked:))
  }

  "-- Acquire a transaction-scoped advisory lock as its own statement before a
-- guarded write so the subsequent statement takes a fresh READ COMMITTED
-- snapshot after waiting on the lock.
with lock as (
  select pg_advisory_xact_lock($1::bigint)
)
select 1::int4 as locked from lock
"
  |> pog.query
  |> pog.parameter(pog.int(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Append a user or plain-assistant row. Idempotent on replay.
/// reasoning is display-only chain-of-thought; the '' sentinel inserts
/// NULL — Postgres exposes no parameter nullability, so squirrel
/// parameters cannot be nullable and the sentinel is its documented
/// workaround (see insert_provider.sql).
/// created_at is display-only (the chat log's per-message ages); the 0
/// sentinel inserts NULL the same way (to_timestamp(NULL) is NULL), so
/// unstamped rows stay honestly unstamped instead of borrowing the write
/// instant as a fake append time.
/// author is display-only provenance (bots P3b: which bot sent this user
/// message); the '' sentinel inserts NULL the same way — NULL = a human
/// sent it, and an authored row never travels as ''.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn append_plain_message(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
  arg_3: String,
  arg_4: String,
  arg_5: String,
  arg_6: Int,
  arg_7: String,
  arg_8: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Append a user or plain-assistant row. Idempotent on replay.
-- reasoning is display-only chain-of-thought; the '' sentinel inserts
-- NULL — Postgres exposes no parameter nullability, so squirrel
-- parameters cannot be nullable and the sentinel is its documented
-- workaround (see insert_provider.sql).
-- created_at is display-only (the chat log's per-message ages); the 0
-- sentinel inserts NULL the same way (to_timestamp(NULL) is NULL), so
-- unstamped rows stay honestly unstamped instead of borrowing the write
-- instant as a fake append time.
-- author is display-only provenance (bots P3b: which bot sent this user
-- message); the '' sentinel inserts NULL the same way — NULL = a human
-- sent it, and an authored row never travels as ''.
insert into thread_message (thread_id, seq, role, content, reasoning, created_at, author, hop_depth)
values ($1, $2, $3, $4, nullif($5, ''::text), to_timestamp(nullif($6, 0::bigint)), nullif($7, ''::text), $8)
on conflict (thread_id, seq) do nothing
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.text(arg_5))
  |> pog.parameter(pog.int(arg_6))
  |> pog.parameter(pog.text(arg_7))
  |> pog.parameter(pog.int(arg_8))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Append one assistant tool-call row (content = the message text, '' for
/// continuation rows of the same assistant message). The run's FIRST row
/// also carries the message's reasoning; the '' sentinel inserts NULL
/// (Postgres exposes no parameter nullability — see insert_provider.sql).
/// created_at is display-only and follows the same first-row rule as
/// content/reasoning; the 0 sentinel inserts NULL (see
/// append_plain_message.sql).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn append_tool_call(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
  arg_3: String,
  arg_4: String,
  arg_5: String,
  arg_6: String,
  arg_7: String,
  arg_8: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Append one assistant tool-call row (content = the message text, '' for
-- continuation rows of the same assistant message). The run's FIRST row
-- also carries the message's reasoning; the '' sentinel inserts NULL
-- (Postgres exposes no parameter nullability — see insert_provider.sql).
-- created_at is display-only and follows the same first-row rule as
-- content/reasoning; the 0 sentinel inserts NULL (see
-- append_plain_message.sql).
insert into thread_message (thread_id, seq, role, content, tool_call_id, tool_name, tool_args, reasoning, created_at)
values ($1, $2, 'assistant', $3, $4, $5, $6, nullif($7, ''::text), to_timestamp(nullif($8, 0::bigint)))
on conflict (thread_id, seq) do nothing
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.text(arg_5))
  |> pog.parameter(pog.text(arg_6))
  |> pog.parameter(pog.text(arg_7))
  |> pog.parameter(pog.int(arg_8))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Append one tool-result row.
/// created_at is display-only (the chat log's per-message ages); the 0
/// sentinel inserts NULL (see append_plain_message.sql).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn append_tool_result(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
  arg_3: String,
  arg_4: String,
  arg_5: String,
  arg_6: Bool,
  arg_7: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Append one tool-result row.
-- created_at is display-only (the chat log's per-message ages); the 0
-- sentinel inserts NULL (see append_plain_message.sql).
insert into thread_message (thread_id, seq, role, content, tool_call_id, tool_name, tool_ok, created_at)
values ($1, $2, 'tool', $3, $4, $5, $6, to_timestamp(nullif($7, 0::bigint)))
on conflict (thread_id, seq) do nothing
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.text(arg_5))
  |> pog.parameter(pog.bool(arg_6))
  |> pog.parameter(pog.int(arg_7))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Archive ONE thread and CASCADE down its channel subtree (bot-channels
/// plan, #123): parent_thread_id makes channels of channels (hop chains),
/// and an archived parent cannot originate turns, so its whole descendant
/// tree goes quiescent with it. ONE idempotent recursive statement is the
/// authority — the registry syncs memory only from its acknowledged
/// outcome, so a failed write leaves nothing archived (in memory or on
/// disk). Archiving implicitly clears the pin everywhere it lands (the
/// `archived ⇒ ¬pinned` invariant). Retried on a transient failure, the
/// statement converges (already-archived rows just re-stamp).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn archive(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Archive ONE thread and CASCADE down its channel subtree (bot-channels
-- plan, #123): parent_thread_id makes channels of channels (hop chains),
-- and an archived parent cannot originate turns, so its whole descendant
-- tree goes quiescent with it. ONE idempotent recursive statement is the
-- authority — the registry syncs memory only from its acknowledged
-- outcome, so a failed write leaves nothing archived (in memory or on
-- disk). Archiving implicitly clears the pin everywhere it lands (the
-- `archived ⇒ ¬pinned` invariant). Retried on a transient failure, the
-- statement converges (already-archived rows just re-stamp).
with recursive tree as (
  select id from thread where id = $1
  union all
  select t.id from thread t join tree on t.parent_thread_id = tree.id
)
update thread set archived_at = now(), pinned = false
where id in (select id from tree)
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `archive_project` query
/// defined in `./src/nexus/store/sql/archive_project.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ArchiveProjectRow {
  ArchiveProjectRow(slug: String)
}

/// Soft-hide a non-deleted project from compose-new pickers (idempotent).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn archive_project(
  db: pog.Connection,
  slug: String,
  arg_2: Float,
) -> Result(pog.Returned(ArchiveProjectRow), pog.QueryError) {
  let decoder = {
    use slug <- decode.field(0, decode.string)
    decode.success(ArchiveProjectRow(slug:))
  }

  "-- Soft-hide a non-deleted project from compose-new pickers (idempotent).
update project
set
  archived_at = coalesce(archived_at, to_timestamp($2)),
  updated_at = to_timestamp($2)
where slug = $1
  and deleted_at is null
returning slug
"
  |> pog.query
  |> pog.parameter(pog.text(slug))
  |> pog.parameter(pog.float(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `archive_project_threads` query
/// defined in `./src/nexus/store/sql/archive_project_threads.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ArchiveProjectThreadsRow {
  ArchiveProjectThreadsRow(id: String)
}

/// Archive and permanently lock every thread belonging to a deleted project
/// (and any channel subtree beneath them), detaching their shared project
/// workspace reference.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn archive_project_threads(
  db: pog.Connection,
  project_slug: String,
) -> Result(pog.Returned(ArchiveProjectThreadsRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(ArchiveProjectThreadsRow(id:))
  }

  "-- Archive and permanently lock every thread belonging to a deleted project
-- (and any channel subtree beneath them), detaching their shared project
-- workspace reference.
with recursive tree as (
  select id from thread where project_slug = $1
  union
  select t.id from thread t join tree on t.parent_thread_id = tree.id
)
update thread
set
  archived_at = coalesce(archived_at, now()),
  pinned = false,
  read_only = true,
  workspace_id = null
where id in (select id from tree)
returning id
"
  |> pog.query
  |> pog.parameter(pog.text(project_slug))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Model metadata upgrade (utility-tags plan §3.6): ONE update guarded
/// by BOTH provenance columns — it lands only while title_source AND
/// tags_source are 'auto' together. The refusal is whole-update, not
/// per-side: a manual rename OR a manual tag edit each closes the
/// ENTIRE auto path forever (neither column ever returns to 'auto'),
/// and a manual save racing an in-flight apply is refused here
/// atomically. Twin of the registry's in-memory UpgradeAutoTitle guard.
/// Rowcount is the guard outcome.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn auto_meta_upgrade(
  db: pog.Connection,
  arg_1: String,
  id: String,
  tags: List(String),
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Model metadata upgrade (utility-tags plan §3.6): ONE update guarded
-- by BOTH provenance columns — it lands only while title_source AND
-- tags_source are 'auto' together. The refusal is whole-update, not
-- per-side: a manual rename OR a manual tag edit each closes the
-- ENTIRE auto path forever (neither column ever returns to 'auto'),
-- and a manual save racing an in-flight apply is refused here
-- atomically. Twin of the registry's in-memory UpgradeAutoTitle guard.
-- Rowcount is the guard outcome.
update thread set title = $1, tags = $3
where id = $2
  and title_source = 'auto'
  and tags_source = 'auto'
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, tags))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Auto-title only while the title is still the untouched auto default.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn auto_title(
  db: pog.Connection,
  title: String,
  id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Auto-title only while the title is still the untouched auto default.
update thread set title = $1
where id = $2 and title_source = 'auto' and title = ''
"
  |> pog.query
  |> pog.parameter(pog.text(title))
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Turn commit: recency + denormalized count (absolute, idempotent).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn bump_activity(
  db: pog.Connection,
  message_count: Int,
  id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Turn commit: recency + denormalized count (absolute, idempotent).
update thread set last_active_at = now(), message_count = $1
where id = $2
"
  |> pog.query
  |> pog.parameter(pog.int(message_count))
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `bump_schedule_failures_after_restart` query
/// defined in `./src/nexus/store/sql/bump_schedule_failures_after_restart.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type BumpScheduleFailuresAfterRestartRow {
  BumpScheduleFailuresAfterRestartRow(id: String)
}

/// Boot reconciliation step 1b: increment consecutive_failures for a schedule
/// whose running attempt(s) were interrupted by restart, auto-pausing if it hits
/// the configured failure limit.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn bump_schedule_failures_after_restart(
  db: pog.Connection,
  id: String,
  arg_2: Int,
  arg_3: Int,
  arg_4: Int,
) -> Result(pog.Returned(BumpScheduleFailuresAfterRestartRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(BumpScheduleFailuresAfterRestartRow(id:))
  }

  "-- Boot reconciliation step 1b: increment consecutive_failures for a schedule
-- whose running attempt(s) were interrupted by restart, auto-pausing if it hits
-- the configured failure limit.
update schedule
set
  consecutive_failures = consecutive_failures + $2::int,
  enabled = case
    when enabled and consecutive_failures + $2::int >= $3::int then false
    else enabled
  end,
  disabled_reason = case
    when enabled and consecutive_failures + $2::int >= $3::int then
      'paused after ' || $3::text || ' consecutive failures'
    else disabled_reason
  end,
  next_run_at = case
    when enabled and consecutive_failures + $2::int >= $3::int then null
    else next_run_at
  end,
  updated_at = to_timestamp($4::bigint)
where id = $1
returning id
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `count_accounts` query
/// defined in `./src/nexus/store/sql/count_accounts.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CountAccountsRow {
  CountAccountsRow(account_count: Int)
}

/// Total number of user accounts (0 means first-run /setup is still open).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn count_accounts(
  db: pog.Connection,
) -> Result(pog.Returned(CountAccountsRow), pog.QueryError) {
  let decoder = {
    use account_count <- decode.field(0, decode.int)
    decode.success(CountAccountsRow(account_count:))
  }

  "-- Total number of user accounts (0 means first-run /setup is still open).
select count(*)::int8 as account_count
from account
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `count_bots_for_provider` query
/// defined in `./src/nexus/store/sql/count_bots_for_provider.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CountBotsForProviderRow {
  CountBotsForProviderRow(bots: Int)
}

/// How many bots point at this provider — the provider registry's delete
/// guard's bot half (409 while > 0, alongside count_threads_for_provider;
/// prefer disabling). A store COUNT, never a call into the bot registry.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn count_bots_for_provider(
  db: pog.Connection,
  provider_id: String,
) -> Result(pog.Returned(CountBotsForProviderRow), pog.QueryError) {
  let decoder = {
    use bots <- decode.field(0, decode.int)
    decode.success(CountBotsForProviderRow(bots:))
  }

  "-- How many bots point at this provider — the provider registry's delete
-- guard's bot half (409 while > 0, alongside count_threads_for_provider;
-- prefer disabling). A store COUNT, never a call into the bot registry.
select count(*)::int8 as bots
from bot
where provider_id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(provider_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `count_threads_for_provider` query
/// defined in `./src/nexus/store/sql/count_threads_for_provider.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CountThreadsForProviderRow {
  CountThreadsForProviderRow(threads: Int)
}

/// How many threads pin this provider — the registry's delete guard
/// (409 while > 0; prefer disabling).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn count_threads_for_provider(
  db: pog.Connection,
  provider_id: String,
) -> Result(pog.Returned(CountThreadsForProviderRow), pog.QueryError) {
  let decoder = {
    use threads <- decode.field(0, decode.int)
    decode.success(CountThreadsForProviderRow(threads:))
  }

  "-- How many threads pin this provider — the registry's delete guard
-- (409 while > 0; prefer disabling).
select count(*)::int8 as threads
from thread
where provider_id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(provider_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `delete_account` query
/// defined in `./src/nexus/store/sql/delete_account.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type DeleteAccountRow {
  DeleteAccountRow(id: String)
}

/// Hard-delete an account (cascades to account_session), refusing to delete
/// the last active admin (returns 0 rows).
/// Must run inside a transaction that acquired advisory lock 783910422 in an
/// earlier statement so this statement sees a fresh post-lock snapshot.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_account(
  db: pog.Connection,
  account_id: String,
) -> Result(pog.Returned(DeleteAccountRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(DeleteAccountRow(id:))
  }

  "-- Hard-delete an account (cascades to account_session), refusing to delete
-- the last active admin (returns 0 rows).
-- Must run inside a transaction that acquired advisory lock 783910422 in an
-- earlier statement so this statement sees a fresh post-lock snapshot.
delete from account
where account.id = $1
  and (
    account.role <> 'admin'
    or account.disabled_at is not null
    or exists (
      select 1 from account other
      where other.role = 'admin'
        and other.disabled_at is null
        and other.id <> $1
    )
  )
returning account.id
"
  |> pog.query
  |> pog.parameter(pog.text(account_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Delete one session by id.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_account_session(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Delete one session by id.
delete from account_session
where id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Delete one session by its SHA-256 token hash (POST /logout).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_account_session_by_token_hash(
  db: pog.Connection,
  token_hash: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Delete one session by its SHA-256 token hash (POST /logout).
delete from account_session
where token_hash = $1
"
  |> pog.query
  |> pog.parameter(pog.text(token_hash))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Delete every session belonging to an account (admin password reset / revoke).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_account_sessions_for_account(
  db: pog.Connection,
  account_id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Delete every session belonging to an account (admin password reset / revoke).
delete from account_session
where account_id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(account_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `delete_api_key` query
/// defined in `./src/nexus/store/sql/delete_api_key.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type DeleteApiKeyRow {
  DeleteApiKeyRow(id: String)
}

/// Revoke (delete) one API key by id (admin action).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_api_key(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(DeleteApiKeyRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(DeleteApiKeyRow(id:))
  }

  "-- Revoke (delete) one API key by id (admin action).
delete from api_key
where id = $1
returning id
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `delete_api_key_for_account` query
/// defined in `./src/nexus/store/sql/delete_api_key_for_account.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type DeleteApiKeyForAccountRow {
  DeleteApiKeyForAccountRow(id: String)
}

/// Revoke (delete) one API key belonging to a specific account (self-service).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_api_key_for_account(
  db: pog.Connection,
  id: String,
  account_id: String,
) -> Result(pog.Returned(DeleteApiKeyForAccountRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(DeleteApiKeyForAccountRow(id:))
  }

  "-- Revoke (delete) one API key belonging to a specific account (self-service).
delete from api_key
where id = $1 and account_id = $2
returning id
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.text(account_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Hard delete. No guard: `thread.bot_id` is ON DELETE SET NULL
/// (provenance only — a bot's threads are self-contained frozen columns),
/// so deleting a bot orphans nothing. The provider RESTRICT is the other
/// direction: `bot.provider_id` is ON DELETE RESTRICT (sql/schema.sql),
/// and delete_provider's 409 pre-check mirrors it.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_bot(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Hard delete. No guard: `thread.bot_id` is ON DELETE SET NULL
-- (provenance only — a bot's threads are self-contained frozen columns),
-- so deleting a bot orphans nothing. The provider RESTRICT is the other
-- direction: `bot.provider_id` is ON DELETE RESTRICT (sql/schema.sql),
-- and delete_provider's 409 pre-check mirrors it.
delete from bot where id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Sweep expired sessions (boot / login hygiene).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_expired_account_sessions(
  db: pog.Connection,
  arg_1: Float,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Sweep expired sessions (boot / login hygiene).
delete from account_session
where expires_at <= to_timestamp($1)
"
  |> pog.query
  |> pog.parameter(pog.float(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Boot sweep (tui-pairing plan Phase D wires the call): expired
/// grants are pure garbage — the plaintext is gone the moment the mint
/// answered, so the row's only remaining purpose was refusing codes.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_expired_node_grants(
  db: pog.Connection,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Boot sweep (tui-pairing plan Phase D wires the call): expired
-- grants are pure garbage — the plaintext is gone the moment the mint
-- answered, so the row's only remaining purpose was refusing codes.
delete from node_grant where expires_at < now()
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `delete_idle_nodes` query
/// defined in `./src/nexus/store/sql/delete_idle_nodes.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type DeleteIdleNodesRow {
  DeleteIdleNodesRow(name: String)
}

/// Boot sweep (tui-pairing plan, hygiene): a node whose credential has
/// gone idle past NEXUS_NODE_IDLE_DAYS is deleted — a crashed TUI has a
/// week (the default) to relaunch and re-stamp last_seen; the env var's
/// 0 disables the sweep entirely (the caller never runs this query then).
///
/// last_seen_at is bumped on every authenticated connect AND at every
/// close mist reports (the route's on_close fires for any shutdown
/// reason, valid or otherwise — clean client close, replace-kill
/// teardown, server shutdown), so last_seen tracks the last OBSERVED
/// activity of a live connection and a daily-driver TUI is never taken
/// mid-use. A hard VM kill can leave connect-time staleness behind; the
/// idle window bounds it (the plan's "a crashed TUI has a week").
/// Sweeping does not rewrite roster history (roster rows are transcript
/// text, not FKs): the target simply stops resolving, and env routing
/// to it fails as the ordinary unknown-target tool error naming the
/// attached list.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_idle_nodes(
  db: pog.Connection,
  arg_1: Int,
) -> Result(pog.Returned(DeleteIdleNodesRow), pog.QueryError) {
  let decoder = {
    use name <- decode.field(0, decode.string)
    decode.success(DeleteIdleNodesRow(name:))
  }

  "-- Boot sweep (tui-pairing plan, hygiene): a node whose credential has
-- gone idle past NEXUS_NODE_IDLE_DAYS is deleted — a crashed TUI has a
-- week (the default) to relaunch and re-stamp last_seen; the env var's
-- 0 disables the sweep entirely (the caller never runs this query then).
--
-- last_seen_at is bumped on every authenticated connect AND at every
-- close mist reports (the route's on_close fires for any shutdown
-- reason, valid or otherwise — clean client close, replace-kill
-- teardown, server shutdown), so last_seen tracks the last OBSERVED
-- activity of a live connection and a daily-driver TUI is never taken
-- mid-use. A hard VM kill can leave connect-time staleness behind; the
-- idle window bounds it (the plan's \"a crashed TUI has a week\").
-- Sweeping does not rewrite roster history (roster rows are transcript
-- text, not FKs): the target simply stops resolving, and env routing
-- to it fails as the ordinary unknown-target tool error naming the
-- attached list.
delete from node
where coalesce(last_seen_at, created_at) < now() - make_interval(days => $1)
returning name
"
  |> pog.query
  |> pog.parameter(pog.int(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Hard delete one MCP server row by name.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_mcp_server(
  db: pog.Connection,
  name: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Hard delete one MCP server row by name.
delete from mcp_server where name = $1
"
  |> pog.query
  |> pog.parameter(pog.text(name))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Hard delete one MCP server OAuth row by server name.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_mcp_server_oauth(
  db: pog.Connection,
  mcp_server_name: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Hard delete one MCP server OAuth row by server name.
delete from mcp_server_oauth where mcp_server_name = $1
"
  |> pog.query
  |> pog.parameter(pog.text(mcp_server_name))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Hard delete (token revoke): removing the row removes the node's
/// authority.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_node(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Hard delete (token revoke): removing the row removes the node's
-- authority.
delete from node where id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Revoke a pairing grant: removing the row removes the code's
/// authority (future exchanges 404 — the merged unknown/expired
/// answer). Idempotent like delete_node.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_node_grant(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Revoke a pairing grant: removing the row removes the code's
-- authority (future exchanges 404 — the merged unknown/expired
-- answer). Idempotent like delete_node.
delete from node_grant where id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Delete all sessions for an account except the current session (self password
/// change / "Sign out other sessions").
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_other_account_sessions(
  db: pog.Connection,
  account_id: String,
  arg_2: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Delete all sessions for an account except the current session (self password
-- change / \"Sign out other sessions\").
delete from account_session
where account_id = $1 and id <> $2
"
  |> pog.query
  |> pog.parameter(pog.text(account_id))
  |> pog.parameter(pog.text(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `delete_project` query
/// defined in `./src/nexus/store/sql/delete_project.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type DeleteProjectRow {
  DeleteProjectRow(slug: String)
}

/// Permanently soft-delete a project, reserving its slug so it can neither
/// collide with a pending workspace tombstone nor inherit old plugin data.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_project(
  db: pog.Connection,
  slug: String,
  arg_2: Float,
) -> Result(pog.Returned(DeleteProjectRow), pog.QueryError) {
  let decoder = {
    use slug <- decode.field(0, decode.string)
    decode.success(DeleteProjectRow(slug:))
  }

  "-- Permanently soft-delete a project, reserving its slug so it can neither
-- collide with a pending workspace tombstone nor inherit old plugin data.
update project
set
  deleted_at = to_timestamp($2),
  updated_at = to_timestamp($2)
where slug = $1
  and deleted_at is null
returning slug
"
  |> pog.query
  |> pog.parameter(pog.text(slug))
  |> pog.parameter(pog.float(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Hard delete of an unreferenced provider. While any thread or bot
/// pins it, the thread_provider_id / bot.provider_id FKs (ON DELETE
/// RESTRICT) refuse the delete — the registry's count-based 409
/// pre-check is the friendly copy of that guard, this is the
/// enforcement.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_provider(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Hard delete of an unreferenced provider. While any thread or bot
-- pins it, the thread_provider_id / bot.provider_id FKs (ON DELETE
-- RESTRICT) refuse the delete — the registry's count-based 409
-- pre-check is the friendly copy of that guard, this is the
-- enforcement.
delete from provider where id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `delete_schedule` query
/// defined in `./src/nexus/store/sql/delete_schedule.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type DeleteScheduleRow {
  DeleteScheduleRow(id: String)
}

/// Delete a schedule row (cascades to schedule_run; SET NULLs thread.schedule_id).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_schedule(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(DeleteScheduleRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(DeleteScheduleRow(id:))
  }

  "-- Delete a schedule row (cascades to schedule_run; SET NULLs thread.schedule_id).
delete from schedule
where id = $1
returning id
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `delete_skill` query
/// defined in `./src/nexus/store/sql/delete_skill.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type DeleteSkillRow {
  DeleteSkillRow(id: String)
}

/// Hard-delete one Postgres-backed skill row. Cascades `bot_skill` and
/// sets `thread_skill.skill_id = NULL` so existing threads degrade cleanly.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_skill(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(DeleteSkillRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(DeleteSkillRow(id:))
  }

  "-- Hard-delete one Postgres-backed skill row. Cascades `bot_skill` and
-- sets `thread_skill.skill_id = NULL` so existing threads degrade cleanly.
delete from skill
where id = $1
returning id
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `delete_skill_file` query
/// defined in `./src/nexus/store/sql/delete_skill_file.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type DeleteSkillFileRow {
  DeleteSkillFileRow(path: String)
}

/// Delete one bundled resource file for a Postgres-backed skill.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_skill_file(
  db: pog.Connection,
  skill_id: String,
  path: String,
) -> Result(pog.Returned(DeleteSkillFileRow), pog.QueryError) {
  let decoder = {
    use path <- decode.field(0, decode.string)
    decode.success(DeleteSkillFileRow(path:))
  }

  "-- Delete one bundled resource file for a Postgres-backed skill.
delete from skill_file
where skill_id = $1 and path = $2
returning path
"
  |> pog.query
  |> pog.parameter(pog.text(skill_id))
  |> pog.parameter(pog.text(path))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Hard-delete a thread (cascading its channel subtree and messages).
/// Run inside a transaction after tombstoning owned workspaces so
/// ON DELETE SET NULL never overlaps with setting deleted_at.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_thread(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Hard-delete a thread (cascading its channel subtree and messages).
-- Run inside a transaction after tombstoning owned workspaces so
-- ON DELETE SET NULL never overlaps with setting deleted_at.
delete from thread where id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Hard-delete one tombstoned workspace row after its directory has been
/// removed on disk (or confirmed absent). Scoped to `deleted_at is not null`
/// so GC can never drop a live workspace row.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_workspace(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Hard-delete one tombstoned workspace row after its directory has been
-- removed on disk (or confirmed absent). Scoped to `deleted_at is not null`
-- so GC can never drop a live workspace row.
delete from workspace
where id = $1
  and deleted_at is not null
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `disable_account` query
/// defined in `./src/nexus/store/sql/disable_account.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type DisableAccountRow {
  DisableAccountRow(id: String)
}

/// Disable an account and immediately delete all of its active sessions.
/// Refuses to disable the last active admin (returns 0 rows).
/// Must run inside a transaction that acquired advisory lock 783910422 in an
/// earlier statement so this statement sees a fresh post-lock snapshot.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn disable_account(
  db: pog.Connection,
  account_id: String,
  arg_2: Float,
) -> Result(pog.Returned(DisableAccountRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(DisableAccountRow(id:))
  }

  "-- Disable an account and immediately delete all of its active sessions.
-- Refuses to disable the last active admin (returns 0 rows).
-- Must run inside a transaction that acquired advisory lock 783910422 in an
-- earlier statement so this statement sees a fresh post-lock snapshot.
with disabled as (
  update account
  set disabled_at = to_timestamp($2), updated_at = to_timestamp($2)
  where account.id = $1
    and (
      account.role <> 'admin'
      or account.disabled_at is not null
      or exists (
        select 1 from account other
        where other.role = 'admin'
          and other.disabled_at is null
          and other.id <> $1
      )
    )
  returning account.id
),
revoked as (
  delete from account_session
  where account_id in (select id from disabled)
)
select id from disabled
"
  |> pog.query
  |> pog.parameter(pog.text(account_id))
  |> pog.parameter(pog.float(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `enable_account` query
/// defined in `./src/nexus/store/sql/enable_account.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type EnableAccountRow {
  EnableAccountRow(id: String)
}

/// Re-enable a disabled account.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn enable_account(
  db: pog.Connection,
  id: String,
  arg_2: Float,
) -> Result(pog.Returned(EnableAccountRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(EnableAccountRow(id:))
  }

  "-- Re-enable a disabled account.
update account
set disabled_at = null, updated_at = to_timestamp($2)
where id = $1
returning id
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.float(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `find_channel` query
/// defined in `./src/nexus/store/sql/find_channel.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type FindChannelRow {
  FindChannelRow(id: String)
}

/// The channel re-derivation lookup (bot-channels plan, #123): find the
/// existing DM channel for one (parent thread, target bot) pair. The
/// registry consults this on a `dm` MAP MISS — a restart lost the map,
/// and blind find-or-create would open a DUPLICATE channel behind the
/// first post-restart delivery. The partial unique index thread_channel
/// guarantees at most one row answers; the caller maps [] to "none, may
/// create" and a row to "repoint the map and deliver". A store ERROR is
/// never a miss: the caller refuses retryably instead of creating.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn find_channel(
  db: pog.Connection,
  parent_thread_id: String,
  bot_id: String,
) -> Result(pog.Returned(FindChannelRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(FindChannelRow(id:))
  }

  "-- The channel re-derivation lookup (bot-channels plan, #123): find the
-- existing DM channel for one (parent thread, target bot) pair. The
-- registry consults this on a `dm` MAP MISS — a restart lost the map,
-- and blind find-or-create would open a DUPLICATE channel behind the
-- first post-restart delivery. The partial unique index thread_channel
-- guarantees at most one row answers; the caller maps [] to \"none, may
-- create\" and a row to \"repoint the map and deliver\". A store ERROR is
-- never a miss: the caller refuses retryably instead of creating.
select id
from thread
where parent_thread_id = $1
  and bot_id = $2
"
  |> pog.query
  |> pog.parameter(pog.text(parent_thread_id))
  |> pog.parameter(pog.text(bot_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Mark a schedule_run finished with its terminal status and optional error.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn finish_schedule_run(
  db: pog.Connection,
  id: String,
  arg_2: String,
  arg_3: Int,
  arg_4: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Mark a schedule_run finished with its terminal status and optional error.
update schedule_run
set
  status = $2,
  finished_at = to_timestamp($3::bigint),
  error = nullif($4, '')
where id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_account` query
/// defined in `./src/nexus/store/sql/get_account.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetAccountRow {
  GetAccountRow(
    id: String,
    username: String,
    password_hash: String,
    role: String,
    disabled_s: Int,
    created_s: Int,
    updated_s: Int,
  )
}

/// Fetch one user account by id.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_account(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(GetAccountRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use username <- decode.field(1, decode.string)
    use password_hash <- decode.field(2, decode.string)
    use role <- decode.field(3, decode.string)
    use disabled_s <- decode.field(4, decode.int)
    use created_s <- decode.field(5, decode.int)
    use updated_s <- decode.field(6, decode.int)
    decode.success(GetAccountRow(
      id:,
      username:,
      password_hash:,
      role:,
      disabled_s:,
      created_s:,
      updated_s:,
    ))
  }

  "-- Fetch one user account by id.
select
  id,
  username,
  password_hash,
  role,
  coalesce(extract(epoch from disabled_at)::int8, 0) as disabled_s,
  extract(epoch from created_at)::int8 as created_s,
  extract(epoch from updated_at)::int8 as updated_s
from account
where id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_account_by_username` query
/// defined in `./src/nexus/store/sql/get_account_by_username.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetAccountByUsernameRow {
  GetAccountByUsernameRow(
    id: String,
    username: String,
    password_hash: String,
    role: String,
    disabled_s: Int,
    created_s: Int,
    updated_s: Int,
  )
}

/// Fetch one user account by case-insensitive username (login lookup).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_account_by_username(
  db: pog.Connection,
  arg_1: String,
) -> Result(pog.Returned(GetAccountByUsernameRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use username <- decode.field(1, decode.string)
    use password_hash <- decode.field(2, decode.string)
    use role <- decode.field(3, decode.string)
    use disabled_s <- decode.field(4, decode.int)
    use created_s <- decode.field(5, decode.int)
    use updated_s <- decode.field(6, decode.int)
    decode.success(GetAccountByUsernameRow(
      id:,
      username:,
      password_hash:,
      role:,
      disabled_s:,
      created_s:,
      updated_s:,
    ))
  }

  "-- Fetch one user account by case-insensitive username (login lookup).
select
  id,
  username,
  password_hash,
  role,
  coalesce(extract(epoch from disabled_at)::int8, 0) as disabled_s,
  extract(epoch from created_at)::int8 as created_s,
  extract(epoch from updated_at)::int8 as updated_s
from account
where lower(username) = lower($1)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_account_session_by_token_hash` query
/// defined in `./src/nexus/store/sql/get_account_session_by_token_hash.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetAccountSessionByTokenHashRow {
  GetAccountSessionByTokenHashRow(
    session_id: String,
    account_id: String,
    token_hash: String,
    session_created_s: Int,
    session_expires_s: Int,
    session_last_seen_s: Int,
    username: String,
    password_hash: String,
    role: String,
    account_disabled_s: Int,
    account_created_s: Int,
    account_updated_s: Int,
  )
}

/// Resolve a browser cookie session by its SHA-256 token hash, joined with
/// its owning account in one round-trip.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_account_session_by_token_hash(
  db: pog.Connection,
  s_token_hash: String,
) -> Result(pog.Returned(GetAccountSessionByTokenHashRow), pog.QueryError) {
  let decoder = {
    use session_id <- decode.field(0, decode.string)
    use account_id <- decode.field(1, decode.string)
    use token_hash <- decode.field(2, decode.string)
    use session_created_s <- decode.field(3, decode.int)
    use session_expires_s <- decode.field(4, decode.int)
    use session_last_seen_s <- decode.field(5, decode.int)
    use username <- decode.field(6, decode.string)
    use password_hash <- decode.field(7, decode.string)
    use role <- decode.field(8, decode.string)
    use account_disabled_s <- decode.field(9, decode.int)
    use account_created_s <- decode.field(10, decode.int)
    use account_updated_s <- decode.field(11, decode.int)
    decode.success(GetAccountSessionByTokenHashRow(
      session_id:,
      account_id:,
      token_hash:,
      session_created_s:,
      session_expires_s:,
      session_last_seen_s:,
      username:,
      password_hash:,
      role:,
      account_disabled_s:,
      account_created_s:,
      account_updated_s:,
    ))
  }

  "-- Resolve a browser cookie session by its SHA-256 token hash, joined with
-- its owning account in one round-trip.
select
  s.id as session_id,
  s.account_id,
  s.token_hash,
  extract(epoch from s.created_at)::int8 as session_created_s,
  extract(epoch from s.expires_at)::int8 as session_expires_s,
  extract(epoch from s.last_seen_at)::int8 as session_last_seen_s,
  a.username,
  a.password_hash,
  a.role,
  coalesce(extract(epoch from a.disabled_at)::int8, 0) as account_disabled_s,
  extract(epoch from a.created_at)::int8 as account_created_s,
  extract(epoch from a.updated_at)::int8 as account_updated_s
from account_session s
join account a on a.id = s.account_id
where s.token_hash = $1
"
  |> pog.query
  |> pog.parameter(pog.text(s_token_hash))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_api_key_by_token_hash` query
/// defined in `./src/nexus/store/sql/get_api_key_by_token_hash.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetApiKeyByTokenHashRow {
  GetApiKeyByTokenHashRow(
    key_id: String,
    account_id: String,
    key_name: String,
    key_prefix: String,
    token_hash: String,
    key_role: String,
    key_created_s: Int,
    key_expires_s: Int,
    key_last_used_s: Int,
    username: String,
    password_hash: String,
    account_role: String,
    account_disabled_s: Int,
    account_created_s: Int,
    account_updated_s: Int,
  )
}

/// Resolve a scoped API key by its SHA-256 token hash, joined with its
/// owning account in one round-trip.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_api_key_by_token_hash(
  db: pog.Connection,
  k_token_hash: String,
) -> Result(pog.Returned(GetApiKeyByTokenHashRow), pog.QueryError) {
  let decoder = {
    use key_id <- decode.field(0, decode.string)
    use account_id <- decode.field(1, decode.string)
    use key_name <- decode.field(2, decode.string)
    use key_prefix <- decode.field(3, decode.string)
    use token_hash <- decode.field(4, decode.string)
    use key_role <- decode.field(5, decode.string)
    use key_created_s <- decode.field(6, decode.int)
    use key_expires_s <- decode.field(7, decode.int)
    use key_last_used_s <- decode.field(8, decode.int)
    use username <- decode.field(9, decode.string)
    use password_hash <- decode.field(10, decode.string)
    use account_role <- decode.field(11, decode.string)
    use account_disabled_s <- decode.field(12, decode.int)
    use account_created_s <- decode.field(13, decode.int)
    use account_updated_s <- decode.field(14, decode.int)
    decode.success(GetApiKeyByTokenHashRow(
      key_id:,
      account_id:,
      key_name:,
      key_prefix:,
      token_hash:,
      key_role:,
      key_created_s:,
      key_expires_s:,
      key_last_used_s:,
      username:,
      password_hash:,
      account_role:,
      account_disabled_s:,
      account_created_s:,
      account_updated_s:,
    ))
  }

  "-- Resolve a scoped API key by its SHA-256 token hash, joined with its
-- owning account in one round-trip.
select
  k.id as key_id,
  k.account_id,
  k.name as key_name,
  k.key_prefix,
  k.token_hash,
  k.role as key_role,
  extract(epoch from k.created_at)::int8 as key_created_s,
  coalesce(extract(epoch from k.expires_at)::int8, 0) as key_expires_s,
  coalesce(extract(epoch from k.last_used_at)::int8, 0) as key_last_used_s,
  a.username,
  a.password_hash,
  a.role as account_role,
  coalesce(extract(epoch from a.disabled_at)::int8, 0) as account_disabled_s,
  extract(epoch from a.created_at)::int8 as account_created_s,
  extract(epoch from a.updated_at)::int8 as account_updated_s
from api_key k
join account a on a.id = k.account_id
where k.token_hash = $1
"
  |> pog.query
  |> pog.parameter(pog.text(k_token_hash))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_bot` query
/// defined in `./src/nexus/store/sql/get_bot.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetBotRow {
  GetBotRow(
    id: String,
    name: String,
    description: String,
    provider_id: String,
    model: String,
    system_prompt: Option(String),
    tools: Option(List(String)),
    mcp_servers: List(String),
    allow_inbound: Bool,
    context_window: Option(Int),
    workspace_mode: String,
    workspace_net: String,
    workspace_domains: List(String),
    skill_mode: String,
    skill_ids: List(String),
    static_skills: String,
    created_s: Int,
    updated_s: Int,
  )
}

/// One bot row by id. `Error` for unknown ids is decided by the caller
/// from the empty result. `tools` (bots plan P2): NULL = the default set
/// at thread-create time, '{}' = chat-only, else the explicit list (see
/// insert_bot.sql). `allow_inbound` (bots plan P3a) is the inbound gate.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_bot(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(GetBotRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use name <- decode.field(1, decode.string)
    use description <- decode.field(2, decode.string)
    use provider_id <- decode.field(3, decode.string)
    use model <- decode.field(4, decode.string)
    use system_prompt <- decode.field(5, decode.optional(decode.string))
    use tools <- decode.field(6, decode.optional(decode.list(decode.string)))
    use mcp_servers <- decode.field(7, decode.list(decode.string))
    use allow_inbound <- decode.field(8, decode.bool)
    use context_window <- decode.field(9, decode.optional(decode.int))
    use workspace_mode <- decode.field(10, decode.string)
    use workspace_net <- decode.field(11, decode.string)
    use workspace_domains <- decode.field(12, decode.list(decode.string))
    use skill_mode <- decode.field(13, decode.string)
    use skill_ids <- decode.field(14, decode.list(decode.string))
    use static_skills <- decode.field(15, decode.string)
    use created_s <- decode.field(16, decode.int)
    use updated_s <- decode.field(17, decode.int)
    decode.success(GetBotRow(
      id:,
      name:,
      description:,
      provider_id:,
      model:,
      system_prompt:,
      tools:,
      mcp_servers:,
      allow_inbound:,
      context_window:,
      workspace_mode:,
      workspace_net:,
      workspace_domains:,
      skill_mode:,
      skill_ids:,
      static_skills:,
      created_s:,
      updated_s:,
    ))
  }

  "-- One bot row by id. `Error` for unknown ids is decided by the caller
-- from the empty result. `tools` (bots plan P2): NULL = the default set
-- at thread-create time, '{}' = chat-only, else the explicit list (see
-- insert_bot.sql). `allow_inbound` (bots plan P3a) is the inbound gate.
select
  id,
  name,
  description,
  provider_id,
  model,
  system_prompt,
  tools,
  mcp_servers,
  allow_inbound,
  context_window,
  workspace_mode,
  workspace_net,
  workspace_domains,
  skill_mode,
  (select coalesce(array_agg(bs.skill_id order by bs.skill_id), '{}'::text[])
     from bot_skill bs
    where bs.bot_id = bot.id) as skill_ids,
  (select coalesce(
      json_agg(
        json_build_object('source', bss.source, 'name', bss.name)
        order by bss.source, bss.name
      ),
      '[]'::json
    )::text
     from bot_static_skill bss
    where bss.bot_id = bot.id) as static_skills,
  extract(epoch from created_at)::int8 as created_s,
  extract(epoch from updated_at)::int8 as updated_s
from bot
where id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_bot_workspace` query
/// defined in `./src/nexus/store/sql/get_bot_workspace.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetBotWorkspaceRow {
  GetBotWorkspaceRow(id: String, root: String, rel_path: String)
}

/// Fetch the single live shared workspace row for a bot.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_bot_workspace(
  db: pog.Connection,
  bot_id: String,
) -> Result(pog.Returned(GetBotWorkspaceRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use root <- decode.field(1, decode.string)
    use rel_path <- decode.field(2, decode.string)
    decode.success(GetBotWorkspaceRow(id:, root:, rel_path:))
  }

  "-- Fetch the single live shared workspace row for a bot.
select
  id,
  root,
  rel_path
from workspace
where kind = 'bot'
  and bot_id = $1
  and deleted_at is null
"
  |> pog.query
  |> pog.parameter(pog.text(bot_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_mcp_server_oauth` query
/// defined in `./src/nexus/store/sql/get_mcp_server_oauth.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetMcpServerOauthRow {
  GetMcpServerOauthRow(
    mcp_server_name: String,
    client_id: Option(String),
    authorization_endpoint: Option(String),
    token_endpoint: Option(String),
    scopes: String,
    secrets_encrypted: Option(BitArray),
    token_expires_s: Int,
    key_version: Int,
    updated_s: Int,
  )
}

/// One stored MCP server OAuth row by server name.
/// Ciphertext rides along untouched: decryption lives in mcp_registry.
/// `token_expires_at` uses the 0 sentinel when NULL (same pattern as
/// get_account.sql / list_api_keys_for_account.sql).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_mcp_server_oauth(
  db: pog.Connection,
  mcp_server_name: String,
) -> Result(pog.Returned(GetMcpServerOauthRow), pog.QueryError) {
  let decoder = {
    use mcp_server_name <- decode.field(0, decode.string)
    use client_id <- decode.field(1, decode.optional(decode.string))
    use authorization_endpoint <- decode.field(
      2,
      decode.optional(decode.string),
    )
    use token_endpoint <- decode.field(3, decode.optional(decode.string))
    use scopes <- decode.field(4, decode.string)
    use secrets_encrypted <- decode.field(5, decode.optional(decode.bit_array))
    use token_expires_s <- decode.field(6, decode.int)
    use key_version <- decode.field(7, decode.int)
    use updated_s <- decode.field(8, decode.int)
    decode.success(GetMcpServerOauthRow(
      mcp_server_name:,
      client_id:,
      authorization_endpoint:,
      token_endpoint:,
      scopes:,
      secrets_encrypted:,
      token_expires_s:,
      key_version:,
      updated_s:,
    ))
  }

  "-- One stored MCP server OAuth row by server name.
-- Ciphertext rides along untouched: decryption lives in mcp_registry.
-- `token_expires_at` uses the 0 sentinel when NULL (same pattern as
-- get_account.sql / list_api_keys_for_account.sql).
select
  mcp_server_name,
  client_id,
  authorization_endpoint,
  token_endpoint,
  scopes,
  secrets_encrypted,
  coalesce(extract(epoch from token_expires_at)::int8, 0) as token_expires_s,
  key_version,
  extract(epoch from updated_at)::int8 as updated_s
from mcp_server_oauth
where mcp_server_name = $1
"
  |> pog.query
  |> pog.parameter(pog.text(mcp_server_name))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_project` query
/// defined in `./src/nexus/store/sql/get_project.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetProjectRow {
  GetProjectRow(
    slug: String,
    name: String,
    brief: String,
    archived_s: Int,
    created_s: Int,
    updated_s: Int,
  )
}

/// Fetch one non-deleted project by immutable slug.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_project(
  db: pog.Connection,
  slug: String,
) -> Result(pog.Returned(GetProjectRow), pog.QueryError) {
  let decoder = {
    use slug <- decode.field(0, decode.string)
    use name <- decode.field(1, decode.string)
    use brief <- decode.field(2, decode.string)
    use archived_s <- decode.field(3, decode.int)
    use created_s <- decode.field(4, decode.int)
    use updated_s <- decode.field(5, decode.int)
    decode.success(GetProjectRow(
      slug:,
      name:,
      brief:,
      archived_s:,
      created_s:,
      updated_s:,
    ))
  }

  "-- Fetch one non-deleted project by immutable slug.
select
  slug,
  name,
  brief,
  coalesce(extract(epoch from archived_at)::int8, 0) as archived_s,
  extract(epoch from created_at)::int8 as created_s,
  extract(epoch from updated_at)::int8 as updated_s
from project
where slug = $1
  and deleted_at is null
"
  |> pog.query
  |> pog.parameter(pog.text(slug))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_project_workspace` query
/// defined in `./src/nexus/store/sql/get_project_workspace.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetProjectWorkspaceRow {
  GetProjectWorkspaceRow(id: String, root: String, rel_path: String)
}

/// Fetch the single live shared workspace row for a non-deleted project.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_project_workspace(
  db: pog.Connection,
  w_project_slug: String,
) -> Result(pog.Returned(GetProjectWorkspaceRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use root <- decode.field(1, decode.string)
    use rel_path <- decode.field(2, decode.string)
    decode.success(GetProjectWorkspaceRow(id:, root:, rel_path:))
  }

  "-- Fetch the single live shared workspace row for a non-deleted project.
select
  w.id,
  w.root,
  w.rel_path
from workspace w
join project p on p.slug = w.project_slug and p.deleted_at is null
where w.kind = 'project'
  and w.project_slug = $1
  and w.deleted_at is null
"
  |> pog.query
  |> pog.parameter(pog.text(w_project_slug))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_provider` query
/// defined in `./src/nexus/store/sql/get_provider.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetProviderRow {
  GetProviderRow(
    id: String,
    name: String,
    base_url: String,
    api_key_encrypted: Option(BitArray),
    key_version: Int,
    dialect: String,
    enabled: Bool,
    created_s: Int,
    updated_s: Int,
  )
}

/// One provider row by id. `Error` for unknown ids is decided by the
/// caller from the empty result; the envelope rides along for the
/// registry to decrypt (AAD = provider id).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_provider(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(GetProviderRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use name <- decode.field(1, decode.string)
    use base_url <- decode.field(2, decode.string)
    use api_key_encrypted <- decode.field(3, decode.optional(decode.bit_array))
    use key_version <- decode.field(4, decode.int)
    use dialect <- decode.field(5, decode.string)
    use enabled <- decode.field(6, decode.bool)
    use created_s <- decode.field(7, decode.int)
    use updated_s <- decode.field(8, decode.int)
    decode.success(GetProviderRow(
      id:,
      name:,
      base_url:,
      api_key_encrypted:,
      key_version:,
      dialect:,
      enabled:,
      created_s:,
      updated_s:,
    ))
  }

  "-- One provider row by id. `Error` for unknown ids is decided by the
-- caller from the empty result; the envelope rides along for the
-- registry to decrypt (AAD = provider id).
select
  id,
  name,
  base_url,
  api_key_encrypted,
  key_version,
  dialect,
  enabled,
  extract(epoch from created_at)::int8 as created_s,
  extract(epoch from updated_at)::int8 as updated_s
from provider
where id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_schedule` query
/// defined in `./src/nexus/store/sql/get_schedule.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetScheduleRow {
  GetScheduleRow(
    id: String,
    name: String,
    bot_id: String,
    project_slug: Option(String),
    prompt: String,
    trigger_kind: String,
    cron_expr: Option(String),
    run_at_s: Int,
    timezone: String,
    thread_mode: String,
    persistent_thread_id: Option(String),
    auto_archive_after_runs: Option(Int),
    enabled: Bool,
    disabled_reason: Option(String),
    consecutive_failures: Int,
    next_run_s: Int,
    last_run_s: Int,
    created_s: Int,
    updated_s: Int,
  )
}

/// One schedule by id.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_schedule(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(GetScheduleRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use name <- decode.field(1, decode.string)
    use bot_id <- decode.field(2, decode.string)
    use project_slug <- decode.field(3, decode.optional(decode.string))
    use prompt <- decode.field(4, decode.string)
    use trigger_kind <- decode.field(5, decode.string)
    use cron_expr <- decode.field(6, decode.optional(decode.string))
    use run_at_s <- decode.field(7, decode.int)
    use timezone <- decode.field(8, decode.string)
    use thread_mode <- decode.field(9, decode.string)
    use persistent_thread_id <- decode.field(10, decode.optional(decode.string))
    use auto_archive_after_runs <- decode.field(11, decode.optional(decode.int))
    use enabled <- decode.field(12, decode.bool)
    use disabled_reason <- decode.field(13, decode.optional(decode.string))
    use consecutive_failures <- decode.field(14, decode.int)
    use next_run_s <- decode.field(15, decode.int)
    use last_run_s <- decode.field(16, decode.int)
    use created_s <- decode.field(17, decode.int)
    use updated_s <- decode.field(18, decode.int)
    decode.success(GetScheduleRow(
      id:,
      name:,
      bot_id:,
      project_slug:,
      prompt:,
      trigger_kind:,
      cron_expr:,
      run_at_s:,
      timezone:,
      thread_mode:,
      persistent_thread_id:,
      auto_archive_after_runs:,
      enabled:,
      disabled_reason:,
      consecutive_failures:,
      next_run_s:,
      last_run_s:,
      created_s:,
      updated_s:,
    ))
  }

  "-- One schedule by id.
select
  id,
  name,
  bot_id,
  project_slug,
  prompt,
  trigger_kind,
  cron_expr,
  coalesce(extract(epoch from run_at)::int8, 0) as run_at_s,
  timezone,
  thread_mode,
  persistent_thread_id,
  auto_archive_after_runs,
  enabled,
  disabled_reason,
  consecutive_failures,
  coalesce(extract(epoch from next_run_at)::int8, 0) as next_run_s,
  coalesce(extract(epoch from last_run_at)::int8, 0) as last_run_s,
  extract(epoch from created_at)::int8 as created_s,
  extract(epoch from updated_at)::int8 as updated_s
from schedule
where id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_skill` query
/// defined in `./src/nexus/store/sql/get_skill.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetSkillRow {
  GetSkillRow(
    id: String,
    name: String,
    description: String,
    body: String,
    bot_count: Int,
    created_s: Int,
    updated_s: Int,
  )
}

/// One Postgres-backed skill row by id, including referencing bot count.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_skill(
  db: pog.Connection,
  skill_id: String,
) -> Result(pog.Returned(GetSkillRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use name <- decode.field(1, decode.string)
    use description <- decode.field(2, decode.string)
    use body <- decode.field(3, decode.string)
    use bot_count <- decode.field(4, decode.int)
    use created_s <- decode.field(5, decode.int)
    use updated_s <- decode.field(6, decode.int)
    decode.success(GetSkillRow(
      id:,
      name:,
      description:,
      body:,
      bot_count:,
      created_s:,
      updated_s:,
    ))
  }

  "-- One Postgres-backed skill row by id, including referencing bot count.
select
  skill.id,
  skill.name,
  skill.description,
  skill.body,
  (select count(*)::int8 from bot_skill bs where bs.skill_id = skill.id) as bot_count,
  extract(epoch from skill.created_at)::int8 as created_s,
  extract(epoch from skill.updated_at)::int8 as updated_s
from skill
where skill.id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(skill_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_skill_file` query
/// defined in `./src/nexus/store/sql/get_skill_file.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetSkillFileRow {
  GetSkillFileRow(
    skill_id: String,
    path: String,
    content: String,
    executable: Bool,
    updated_s: Int,
  )
}

/// One bundled resource file for a Postgres-backed skill by (skill_id, path).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_skill_file(
  db: pog.Connection,
  skill_id: String,
  path: String,
) -> Result(pog.Returned(GetSkillFileRow), pog.QueryError) {
  let decoder = {
    use skill_id <- decode.field(0, decode.string)
    use path <- decode.field(1, decode.string)
    use content <- decode.field(2, decode.string)
    use executable <- decode.field(3, decode.bool)
    use updated_s <- decode.field(4, decode.int)
    decode.success(GetSkillFileRow(
      skill_id:,
      path:,
      content:,
      executable:,
      updated_s:,
    ))
  }

  "-- One bundled resource file for a Postgres-backed skill by (skill_id, path).
select
  skill_id,
  path,
  content,
  executable,
  extract(epoch from updated_at)::int8 as updated_s
from skill_file
where skill_id = $1 and path = $2
"
  |> pog.query
  |> pog.parameter(pog.text(skill_id))
  |> pog.parameter(pog.text(path))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_skill_workspace` query
/// defined in `./src/nexus/store/sql/get_skill_workspace.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetSkillWorkspaceRow {
  GetSkillWorkspaceRow(id: String, root: String, rel_path: String)
}

/// Fetch the single live read-only skill staging workspace row for a thread.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_skill_workspace(
  db: pog.Connection,
  thread_id: String,
) -> Result(pog.Returned(GetSkillWorkspaceRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use root <- decode.field(1, decode.string)
    use rel_path <- decode.field(2, decode.string)
    decode.success(GetSkillWorkspaceRow(id:, root:, rel_path:))
  }

  "-- Fetch the single live read-only skill staging workspace row for a thread.
select
  id,
  root,
  rel_path
from workspace
where kind = 'skill'
  and thread_id = $1
  and deleted_at is null
"
  |> pog.query
  |> pog.parameter(pog.text(thread_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_thread` query
/// defined in `./src/nexus/store/sql/get_thread.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetThreadRow {
  GetThreadRow(
    id: String,
    provider_id: String,
    title: String,
    title_source: String,
    model: String,
    system_prompt: String,
    pinned: Bool,
    archived: Bool,
    tags: List(String),
    tags_manual: List(String),
    tags_source: String,
    toolset: String,
    skills: String,
    bot_id: Option(String),
    workspace_root: Option(String),
    workspace_id: Option(String),
    workspace_rel_path: String,
    tmp_workspace_id: Option(String),
    tmp_rel_path: String,
    workspace_net: String,
    workspace_domains: List(String),
    parent_thread_id: Option(String),
    project_slug: Option(String),
    schedule_id: Option(String),
    read_only: Bool,
    context_window: Option(Int),
    last_context_tokens: Option(Int),
    created_s: Int,
    last_active_s: Int,
    message_count: Int,
  )
}

/// One stored thread row (lazy hydration of a dormant thread). The
/// provenance columns ride along (utility-tags plan §3.5): rehydration
/// must never lack them. bot_id is the bots plan's provenance pointer
/// (NULL = created without a bot; display only, never request bytes).
/// toolset is the frozen toolset manifest (plugin-api plan Phase 2),
/// aggregated in seq order as ONE json text (a transport encoding; the
/// stored columns are TEXT — see thread_toolset in schema.sql): the
/// ordered entries hydration replays through the config-independent
/// catalog ∪ foreign mounts, NEVER contacting the server.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_thread(
  db: pog.Connection,
  thread_id: String,
) -> Result(pog.Returned(GetThreadRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use provider_id <- decode.field(1, decode.string)
    use title <- decode.field(2, decode.string)
    use title_source <- decode.field(3, decode.string)
    use model <- decode.field(4, decode.string)
    use system_prompt <- decode.field(5, decode.string)
    use pinned <- decode.field(6, decode.bool)
    use archived <- decode.field(7, decode.bool)
    use tags <- decode.field(8, decode.list(decode.string))
    use tags_manual <- decode.field(9, decode.list(decode.string))
    use tags_source <- decode.field(10, decode.string)
    use toolset <- decode.field(11, decode.string)
    use skills <- decode.field(12, decode.string)
    use bot_id <- decode.field(13, decode.optional(decode.string))
    use workspace_root <- decode.field(14, decode.optional(decode.string))
    use workspace_id <- decode.field(15, decode.optional(decode.string))
    use workspace_rel_path <- decode.field(16, decode.string)
    use tmp_workspace_id <- decode.field(17, decode.optional(decode.string))
    use tmp_rel_path <- decode.field(18, decode.string)
    use workspace_net <- decode.field(19, decode.string)
    use workspace_domains <- decode.field(20, decode.list(decode.string))
    use parent_thread_id <- decode.field(21, decode.optional(decode.string))
    use project_slug <- decode.field(22, decode.optional(decode.string))
    use schedule_id <- decode.field(23, decode.optional(decode.string))
    use read_only <- decode.field(24, decode.bool)
    use context_window <- decode.field(25, decode.optional(decode.int))
    use last_context_tokens <- decode.field(26, decode.optional(decode.int))
    use created_s <- decode.field(27, decode.int)
    use last_active_s <- decode.field(28, decode.int)
    use message_count <- decode.field(29, decode.int)
    decode.success(GetThreadRow(
      id:,
      provider_id:,
      title:,
      title_source:,
      model:,
      system_prompt:,
      pinned:,
      archived:,
      tags:,
      tags_manual:,
      tags_source:,
      toolset:,
      skills:,
      bot_id:,
      workspace_root:,
      workspace_id:,
      workspace_rel_path:,
      tmp_workspace_id:,
      tmp_rel_path:,
      workspace_net:,
      workspace_domains:,
      parent_thread_id:,
      project_slug:,
      schedule_id:,
      read_only:,
      context_window:,
      last_context_tokens:,
      created_s:,
      last_active_s:,
      message_count:,
    ))
  }

  "-- One stored thread row (lazy hydration of a dormant thread). The
-- provenance columns ride along (utility-tags plan §3.5): rehydration
-- must never lack them. bot_id is the bots plan's provenance pointer
-- (NULL = created without a bot; display only, never request bytes).
-- toolset is the frozen toolset manifest (plugin-api plan Phase 2),
-- aggregated in seq order as ONE json text (a transport encoding; the
-- stored columns are TEXT — see thread_toolset in schema.sql): the
-- ordered entries hydration replays through the config-independent
-- catalog ∪ foreign mounts, NEVER contacting the server.
select
  thread.id,
  thread.provider_id,
  thread.title,
  thread.title_source,
  thread.model,
  thread.system_prompt,
  thread.pinned,
  (thread.archived_at is not null) as archived,
  thread.tags,
  thread.tags_manual,
  thread.tags_source,
  (select coalesce(json_agg(row_to_json(e) order by e.seq), '[]'::json)::text
     from thread_toolset e
    where e.thread_id = thread.id) as toolset,
  (select coalesce(
      json_agg(
        json_build_object('name', s.name, 'source', s.source, 'skill_id', s.skill_id)
        order by s.name
      ),
      '[]'::json
    )::text
     from thread_skill s
    where s.thread_id = thread.id) as skills,
  thread.bot_id,
  thread.workspace_root,
  thread.workspace_id,
  coalesce(w.rel_path, '') as workspace_rel_path,
  thread.tmp_workspace_id,
  coalesce(tw.rel_path, '') as tmp_rel_path,
  thread.workspace_net,
  thread.workspace_domains,
  thread.parent_thread_id,
  thread.project_slug,
  thread.schedule_id,
  thread.read_only,
  thread.context_window,
  thread.last_context_tokens,
  extract(epoch from thread.created_at)::int8 as created_s,
  extract(epoch from thread.last_active_at)::int8 as last_active_s,
  thread.message_count
from thread
left join workspace w on w.id = thread.workspace_id
left join workspace tw on tw.id = thread.tmp_workspace_id
where thread.id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(thread_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_thread_node` query
/// defined in `./src/nexus/store/sql/get_thread_node.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetThreadNodeRow {
  GetThreadNodeRow(
    id: String,
    thread_id: String,
    name: String,
    token_hash: String,
    created_s: Int,
    last_seen_s: Int,
  )
}

/// One node row by (thread, NAME) — the stateless token-verification
/// lookup key (environments 2b-2's per-thread rule): the /node/ws
/// upgrade authenticates the (thread, name) pair, so a row joins ONLY
/// its own thread and the same name under another thread is a
/// DIFFERENT node (node_thread_name UNIQUE).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_thread_node(
  db: pog.Connection,
  thread_id: String,
  name: String,
) -> Result(pog.Returned(GetThreadNodeRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use thread_id <- decode.field(1, decode.string)
    use name <- decode.field(2, decode.string)
    use token_hash <- decode.field(3, decode.string)
    use created_s <- decode.field(4, decode.int)
    use last_seen_s <- decode.field(5, decode.int)
    decode.success(GetThreadNodeRow(
      id:,
      thread_id:,
      name:,
      token_hash:,
      created_s:,
      last_seen_s:,
    ))
  }

  "-- One node row by (thread, NAME) — the stateless token-verification
-- lookup key (environments 2b-2's per-thread rule): the /node/ws
-- upgrade authenticates the (thread, name) pair, so a row joins ONLY
-- its own thread and the same name under another thread is a
-- DIFFERENT node (node_thread_name UNIQUE).
select
  id,
  thread_id,
  name,
  token_hash,
  extract(epoch from created_at)::int8 as created_s,
  coalesce(extract(epoch from last_seen_at)::int8, 0) as last_seen_s
from node
where thread_id = $1 and name = $2
"
  |> pog.query
  |> pog.parameter(pog.text(thread_id))
  |> pog.parameter(pog.text(name))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Insert a new user account (admin creation via Settings -> Users).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn insert_account(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: String,
  arg_5: Float,
  arg_6: Float,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Insert a new user account (admin creation via Settings -> Users).
insert into account (id, username, password_hash, role, created_at, updated_at)
values ($1, $2, $3, $4, to_timestamp($5), to_timestamp($6))
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.float(arg_5))
  |> pog.parameter(pog.float(arg_6))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Insert a new browser cookie session (SHA-256 token hash only).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn insert_account_session(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: Float,
  arg_5: Float,
  arg_6: Float,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Insert a new browser cookie session (SHA-256 token hash only).
insert into account_session (
  id, account_id, token_hash, created_at, expires_at, last_seen_at
)
values (
  $1, $2, $3, to_timestamp($4), to_timestamp($5), to_timestamp($6)
)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.float(arg_4))
  |> pog.parameter(pog.float(arg_5))
  |> pog.parameter(pog.float(arg_6))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Insert a new scoped API key (SHA-256 token hash only).
/// `expires_at` and `last_used_at` use the 0 sentinel -> NULL.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn insert_api_key(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: String,
  arg_5: String,
  arg_6: String,
  arg_7: Float,
  arg_8: Int,
  arg_9: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Insert a new scoped API key (SHA-256 token hash only).
-- `expires_at` and `last_used_at` use the 0 sentinel -> NULL.
insert into api_key (
  id, account_id, name, key_prefix, token_hash, role, created_at, expires_at, last_used_at
)
values (
  $1,
  $2,
  $3,
  $4,
  $5,
  $6,
  to_timestamp($7),
  to_timestamp(nullif($8, 0::bigint)),
  to_timestamp(nullif($9, 0::bigint))
)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.text(arg_5))
  |> pog.parameter(pog.text(arg_6))
  |> pog.parameter(pog.float(arg_7))
  |> pog.parameter(pog.int(arg_8))
  |> pog.parameter(pog.int(arg_9))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `insert_bot` query
/// defined in `./src/nexus/store/sql/insert_bot.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type InsertBotRow {
  InsertBotRow(id: String)
}

/// A new bot row. `system_prompt` is NULL = global default (resolved at
/// thread creation, never at request time); the '' sentinel inserts NULL —
/// Postgres exposes no parameter nullability, so squirrel parameters cannot
/// be nullable and the sentinel is its documented workaround (see
/// insert_provider.sql).
/// `tools` (bots plan P2) has TWO parameters for the same reason: $7 is the
/// explicit name list ('{}' = chat-only — an EMPTY array is meaningful, so
/// no nullif-style value sentinel can express NULL) and $8 is the
/// is-default flag — true inserts NULL = resolve the current default set
/// at thread creation.
/// `allow_inbound` (bots plan P3a) is the row's gate verbatim — creates
/// always carry true (bot.to_row), but the seam writes full rows, so the
/// column is a parameter like every other.
/// `context_window` ($11): optional token budget (>= 4096); the 0 sentinel
/// inserts NULL (unconfigured).
/// `workspace_mode` ($12), `workspace_net` ($13), `workspace_domains` ($14):
/// per-bot workspace sharing and network egress policy.
/// `mcp_servers` ($15): whole MCP server names enabled for this bot.
/// `skill_mode` ($16): 'selected' or 'all'.
/// `db_skill_ids` ($17): DB skill ids (`sk<N>`) linked in `bot_skill`.
/// `static_skills` ($18): JSON array of `{"source":"builtin"|"disk","name":"..."}`
/// linked in `bot_static_skill`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn insert_bot(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: String,
  arg_5: String,
  arg_6: String,
  arg_7: List(String),
  arg_8: Bool,
  arg_9: Float,
  arg_10: Bool,
  arg_11: Int,
  arg_12: String,
  arg_13: String,
  arg_14: List(String),
  arg_15: List(String),
  arg_16: String,
  arg_17: List(String),
  arg_18: Json,
) -> Result(pog.Returned(InsertBotRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(InsertBotRow(id:))
  }

  "-- A new bot row. `system_prompt` is NULL = global default (resolved at
-- thread creation, never at request time); the '' sentinel inserts NULL —
-- Postgres exposes no parameter nullability, so squirrel parameters cannot
-- be nullable and the sentinel is its documented workaround (see
-- insert_provider.sql).
-- `tools` (bots plan P2) has TWO parameters for the same reason: $7 is the
-- explicit name list ('{}' = chat-only — an EMPTY array is meaningful, so
-- no nullif-style value sentinel can express NULL) and $8 is the
-- is-default flag — true inserts NULL = resolve the current default set
-- at thread creation.
-- `allow_inbound` (bots plan P3a) is the row's gate verbatim — creates
-- always carry true (bot.to_row), but the seam writes full rows, so the
-- column is a parameter like every other.
-- `context_window` ($11): optional token budget (>= 4096); the 0 sentinel
-- inserts NULL (unconfigured).
-- `workspace_mode` ($12), `workspace_net` ($13), `workspace_domains` ($14):
-- per-bot workspace sharing and network egress policy.
-- `mcp_servers` ($15): whole MCP server names enabled for this bot.
-- `skill_mode` ($16): 'selected' or 'all'.
-- `db_skill_ids` ($17): DB skill ids (`sk<N>`) linked in `bot_skill`.
-- `static_skills` ($18): JSON array of `{\"source\":\"builtin\"|\"disk\",\"name\":\"...\"}`
-- linked in `bot_static_skill`.
with new_bot as (
  insert into bot (id, name, description, provider_id, model, system_prompt, tools, mcp_servers, allow_inbound, context_window, workspace_mode, workspace_net, workspace_domains, skill_mode, created_at, updated_at)
  values ($1, $2, $3, $4, $5, nullif($6, ''), case when $8::boolean then null else $7::text[] end, $15::text[], $10::boolean, nullif($11::int, 0), $12, $13, $14::text[], $16, to_timestamp($9), to_timestamp($9))
  returning id
),
db_skills as (
  insert into bot_skill (bot_id, skill_id)
  select new_bot.id, s.skill_id
  from new_bot, unnest($17::text[]) as s(skill_id)
),
static_skills as (
  insert into bot_static_skill (bot_id, source, name)
  select new_bot.id, s.source, s.name
  from new_bot,
       json_to_recordset($18::json) as s(source text, name text)
)
select id from new_bot
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.text(arg_5))
  |> pog.parameter(pog.text(arg_6))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_7))
  |> pog.parameter(pog.bool(arg_8))
  |> pog.parameter(pog.float(arg_9))
  |> pog.parameter(pog.bool(arg_10))
  |> pog.parameter(pog.int(arg_11))
  |> pog.parameter(pog.text(arg_12))
  |> pog.parameter(pog.text(arg_13))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_14))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_15))
  |> pog.parameter(pog.text(arg_16))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_17))
  |> pog.parameter(pog.text(json.to_string(arg_18)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Idempotently insert the single live shared workspace row for a bot.
/// Unscoped `on conflict do nothing` suppresses conflicts across
/// `workspace_pkey`, `workspace_path`, and `workspace_bot_live`; the caller
/// immediately re-selects the live row via `get_bot_workspace.sql` in a fresh
/// READ COMMITTED statement so concurrent thread creates share the winner's
/// row race-free and fail closed if no live row exists.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn insert_bot_workspace(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: String,
  arg_5: Float,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Idempotently insert the single live shared workspace row for a bot.
-- Unscoped `on conflict do nothing` suppresses conflicts across
-- `workspace_pkey`, `workspace_path`, and `workspace_bot_live`; the caller
-- immediately re-selects the live row via `get_bot_workspace.sql` in a fresh
-- READ COMMITTED statement so concurrent thread creates share the winner's
-- row race-free and fail closed if no live row exists.
insert into workspace (id, kind, root, rel_path, thread_id, bot_id, created_at)
values ($1, 'bot', $2, $3, null, $4, to_timestamp($5))
on conflict do nothing
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.float(arg_5))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Append one immutable compaction checkpoint for a thread.
/// roster_snapshot and focus use the '' -> NULL sentinel (squirrel has no
/// nullable parameters); before_tokens and after_tokens use the -1 -> NULL
/// sentinel (matching insert_thread.sql's last_context_tokens convention).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn insert_compaction(
  db: pog.Connection,
  arg_1: String,
  arg_2: Int,
  arg_3: String,
  arg_4: String,
  arg_5: String,
  arg_6: String,
  arg_7: Int,
  arg_8: Int,
  arg_9: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Append one immutable compaction checkpoint for a thread.
-- roster_snapshot and focus use the '' -> NULL sentinel (squirrel has no
-- nullable parameters); before_tokens and after_tokens use the -1 -> NULL
-- sentinel (matching insert_thread.sql's last_context_tokens convention).
insert into thread_compaction (
  thread_id,
  cutoff_index,
  summary,
  roster_snapshot,
  focus,
  trigger_kind,
  before_tokens,
  after_tokens,
  created_at
) values (
  $1,
  $2::int,
  $3,
  nullif($4, ''::text),
  nullif($5, ''::text),
  $6,
  case when $7::int < 0 then null else $7::int end,
  case when $8::int < 0 then null else $8::int end,
  to_timestamp($9::bigint)
)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.text(arg_5))
  |> pog.parameter(pog.text(arg_6))
  |> pog.parameter(pog.int(arg_7))
  |> pog.parameter(pog.int(arg_8))
  |> pog.parameter(pog.int(arg_9))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `insert_initial_admin` query
/// defined in `./src/nexus/store/sql/insert_initial_admin.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type InsertInitialAdminRow {
  InsertInitialAdminRow(id: String)
}

/// Insert the first admin account during /setup.
/// Must run inside a transaction that acquired advisory lock 783910421 in an
/// earlier statement so this statement sees a fresh post-lock snapshot.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn insert_initial_admin(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: Float,
) -> Result(pog.Returned(InsertInitialAdminRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(InsertInitialAdminRow(id:))
  }

  "-- Insert the first admin account during /setup.
-- Must run inside a transaction that acquired advisory lock 783910421 in an
-- earlier statement so this statement sees a fresh post-lock snapshot.
insert into account (id, username, password_hash, role, created_at, updated_at)
select $1, $2, $3, 'admin', to_timestamp($4), to_timestamp($4)
where not exists (select 1 from account)
returning id
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.float(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A new node row (environments plan Phase 2b): the remote paired-TUI
/// node entity. Per-thread names: the row is bound to its thread — the
/// roster it serves — and (thread_id, name) is the node identity
/// (node_thread_name UNIQUE). `token_hash` is the SHA-256 digest of the
/// bearer token (nexus/node.gleam) — NEVER the plaintext.
/// `last_seen_at` is to_timestamp(nullif($6, 0)): the 0 sentinel — a
/// fresh pair has never connected, so the column is NULL.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn insert_node(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: String,
  arg_5: Float,
  arg_6: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- A new node row (environments plan Phase 2b): the remote paired-TUI
-- node entity. Per-thread names: the row is bound to its thread — the
-- roster it serves — and (thread_id, name) is the node identity
-- (node_thread_name UNIQUE). `token_hash` is the SHA-256 digest of the
-- bearer token (nexus/node.gleam) — NEVER the plaintext.
-- `last_seen_at` is to_timestamp(nullif($6, 0)): the 0 sentinel — a
-- fresh pair has never connected, so the column is NULL.
insert into node (id, thread_id, name, token_hash, created_at, last_seen_at)
values ($1, $2, $3, $4, to_timestamp($5), to_timestamp(nullif($6, 0::bigint)))
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.float(arg_5))
  |> pog.parameter(pog.int(arg_6))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A new pairing grant row (tui-pairing plan Phase A). `code_hash` is
/// the SHA-256 digest of the pairing code (nexus/node.gleam) — NEVER
/// the plaintext. `thread_id` uses the '' sentinel (the insert_bot /
/// insert_thread nullif pattern): v1 mints always pin a thread, NULL is
/// the reserved future unpinned shape. `last_used_at` rides the same
/// 0-sentinel convention as insert_node's last_seen_at: a fresh grant
/// has never been exchanged.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn insert_node_grant(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: Float,
  arg_5: Float,
  arg_6: Int,
  arg_7: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- A new pairing grant row (tui-pairing plan Phase A). `code_hash` is
-- the SHA-256 digest of the pairing code (nexus/node.gleam) — NEVER
-- the plaintext. `thread_id` uses the '' sentinel (the insert_bot /
-- insert_thread nullif pattern): v1 mints always pin a thread, NULL is
-- the reserved future unpinned shape. `last_used_at` rides the same
-- 0-sentinel convention as insert_node's last_seen_at: a fresh grant
-- has never been exchanged.
insert into node_grant (id, code_hash, thread_id, created_at, expires_at, use_count, last_used_at)
values ($1, $2, nullif($3, ''), to_timestamp($4), to_timestamp($5), $6, to_timestamp(nullif($7, 0::bigint)))
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.float(arg_4))
  |> pog.parameter(pog.float(arg_5))
  |> pog.parameter(pog.int(arg_6))
  |> pog.parameter(pog.int(arg_7))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `insert_project` query
/// defined in `./src/nexus/store/sql/insert_project.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type InsertProjectRow {
  InsertProjectRow(slug: String)
}

/// Insert a new project row. `on conflict (slug) do nothing returning slug`
/// detects both live and soft-deleted (tombstoned) slug collisions atomically
/// across instances.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn insert_project(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: Float,
  arg_5: Float,
) -> Result(pog.Returned(InsertProjectRow), pog.QueryError) {
  let decoder = {
    use slug <- decode.field(0, decode.string)
    decode.success(InsertProjectRow(slug:))
  }

  "-- Insert a new project row. `on conflict (slug) do nothing returning slug`
-- detects both live and soft-deleted (tombstoned) slug collisions atomically
-- across instances.
insert into project (slug, name, brief, created_at, updated_at)
values ($1, $2, $3, to_timestamp($4), to_timestamp($5))
on conflict (slug) do nothing
returning slug
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.float(arg_4))
  |> pog.parameter(pog.float(arg_5))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Idempotently insert the single live shared workspace row for a non-deleted
/// project. `for share` locks the live project row so a concurrent
/// `delete_project` update serializes with provisioning and cannot leave a live
/// workspace orphaned on a deleted project. Unscoped `on conflict do nothing`
/// suppresses conflicts across `workspace_pkey`, `workspace_path`, and
/// `workspace_project_live`; the caller immediately re-selects the live row
/// via `get_project_workspace.sql` in a fresh READ COMMITTED statement.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn insert_project_workspace(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  slug: String,
  arg_5: Float,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Idempotently insert the single live shared workspace row for a non-deleted
-- project. `for share` locks the live project row so a concurrent
-- `delete_project` update serializes with provisioning and cannot leave a live
-- workspace orphaned on a deleted project. Unscoped `on conflict do nothing`
-- suppresses conflicts across `workspace_pkey`, `workspace_path`, and
-- `workspace_project_live`; the caller immediately re-selects the live row
-- via `get_project_workspace.sql` in a fresh READ COMMITTED statement.
with live_project as materialized (
  select slug
  from project
  where slug = $4
    and deleted_at is null
  for share
)
insert into workspace (id, kind, root, rel_path, thread_id, bot_id, project_slug, created_at)
select $1, 'project', $2, $3, null, null, $4, to_timestamp($5)
from live_project
on conflict do nothing
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(slug))
  |> pog.parameter(pog.float(arg_5))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A new provider row. `api_key_encrypted` is the nexus/crypto envelope;
/// the '' sentinel inserts NULL (a keyless provider) — Postgres exposes
/// no parameter nullability, so squirrel parameters cannot be nullable
/// and the sentinel is its documented workaround.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn insert_provider(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: BitArray,
  arg_5: Int,
  arg_6: String,
  arg_7: Bool,
  arg_8: Float,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- A new provider row. `api_key_encrypted` is the nexus/crypto envelope;
-- the '' sentinel inserts NULL (a keyless provider) — Postgres exposes
-- no parameter nullability, so squirrel parameters cannot be nullable
-- and the sentinel is its documented workaround.
insert into provider (id, name, base_url, api_key_encrypted, key_version, dialect, enabled, created_at, updated_at)
values ($1, $2, $3, nullif($4, ''::bytea), $5, $6, $7, to_timestamp($8), to_timestamp($8))
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.bytea(arg_4))
  |> pog.parameter(pog.int(arg_5))
  |> pog.parameter(pog.text(arg_6))
  |> pog.parameter(pog.bool(arg_7))
  |> pog.parameter(pog.float(arg_8))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `insert_schedule` query
/// defined in `./src/nexus/store/sql/insert_schedule.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type InsertScheduleRow {
  InsertScheduleRow(id: String)
}

/// Insert a schedule row. When project_slug ($4) is non-empty, lock the live
/// project row FOR SHARE to serialize against concurrent project soft-delete
/// (FOR UPDATE). Returns 0 rows if the referenced project is missing or deleted.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn insert_schedule(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: String,
  arg_5: String,
  arg_6: String,
  arg_7: String,
  arg_8: Int,
  arg_9: String,
  arg_10: String,
  arg_11: String,
  arg_12: Int,
  arg_13: Bool,
  arg_14: String,
  arg_15: Int,
  arg_16: Int,
  arg_17: Int,
  arg_18: Int,
  arg_19: Int,
) -> Result(pog.Returned(InsertScheduleRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(InsertScheduleRow(id:))
  }

  "-- Insert a schedule row. When project_slug ($4) is non-empty, lock the live
-- project row FOR SHARE to serialize against concurrent project soft-delete
-- (FOR UPDATE). Returns 0 rows if the referenced project is missing or deleted.
with live_project as (
  select slug
  from project
  where slug = nullif($4, '')
    and deleted_at is null
  for share
)
insert into schedule (
  id,
  name,
  bot_id,
  project_slug,
  prompt,
  trigger_kind,
  cron_expr,
  run_at,
  timezone,
  thread_mode,
  persistent_thread_id,
  auto_archive_after_runs,
  enabled,
  disabled_reason,
  consecutive_failures,
  next_run_at,
  last_run_at,
  created_at,
  updated_at
)
select
  $1,
  $2,
  $3,
  nullif($4, ''),
  $5,
  $6,
  nullif($7, ''),
  to_timestamp(nullif($8::bigint, 0)),
  $9,
  $10,
  nullif($11, ''),
  nullif($12::int, 0),
  $13,
  nullif($14, ''),
  $15,
  to_timestamp(nullif($16::bigint, 0)),
  to_timestamp(nullif($17::bigint, 0)),
  to_timestamp($18::bigint),
  to_timestamp($19::bigint)
where $4 = ''
   or exists (select 1 from live_project)
returning id
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.text(arg_5))
  |> pog.parameter(pog.text(arg_6))
  |> pog.parameter(pog.text(arg_7))
  |> pog.parameter(pog.int(arg_8))
  |> pog.parameter(pog.text(arg_9))
  |> pog.parameter(pog.text(arg_10))
  |> pog.parameter(pog.text(arg_11))
  |> pog.parameter(pog.int(arg_12))
  |> pog.parameter(pog.bool(arg_13))
  |> pog.parameter(pog.text(arg_14))
  |> pog.parameter(pog.int(arg_15))
  |> pog.parameter(pog.int(arg_16))
  |> pog.parameter(pog.int(arg_17))
  |> pog.parameter(pog.int(arg_18))
  |> pog.parameter(pog.int(arg_19))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Insert a schedule_run audit row.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn insert_schedule_run(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: String,
  arg_5: String,
  arg_6: Int,
  arg_7: Int,
  arg_8: Int,
  arg_9: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Insert a schedule_run audit row.
insert into schedule_run (
  id,
  schedule_id,
  thread_id,
  trigger,
  status,
  scheduled_at,
  started_at,
  finished_at,
  error
)
values (
  $1,
  $2,
  nullif($3, ''),
  $4,
  $5,
  to_timestamp($6::bigint),
  to_timestamp($7::bigint),
  to_timestamp(nullif($8::bigint, 0)),
  nullif($9, '')
)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.text(arg_5))
  |> pog.parameter(pog.int(arg_6))
  |> pog.parameter(pog.int(arg_7))
  |> pog.parameter(pog.int(arg_8))
  |> pog.parameter(pog.text(arg_9))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Insert a new Postgres-backed skill row.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn insert_skill(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: String,
  arg_5: Float,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Insert a new Postgres-backed skill row.
insert into skill (id, name, description, body, created_at, updated_at)
values ($1, $2, $3, $4, to_timestamp($5), to_timestamp($5))
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.float(arg_5))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `insert_skill_with_files` query
/// defined in `./src/nexus/store/sql/insert_skill_with_files.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type InsertSkillWithFilesRow {
  InsertSkillWithFilesRow(id: String)
}

/// Atomically insert a Postgres-backed skill row and all its bundled resource
/// files in one statement (used by `skill_registry.import_skill`).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn insert_skill_with_files(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: String,
  arg_5: Float,
  arg_6: Json,
) -> Result(pog.Returned(InsertSkillWithFilesRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(InsertSkillWithFilesRow(id:))
  }

  "-- Atomically insert a Postgres-backed skill row and all its bundled resource
-- files in one statement (used by `skill_registry.import_skill`).
with new_skill as (
  insert into skill (id, name, description, body, created_at, updated_at)
  values ($1, $2, $3, $4, to_timestamp($5), to_timestamp($5))
  returning id
),
new_files as (
  insert into skill_file (skill_id, path, content, executable, updated_at)
  select new_skill.id, f.path, f.content, f.executable, to_timestamp($5)
  from new_skill,
       json_to_recordset($6::json) as f(path text, content text, executable boolean)
)
select id from new_skill
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.float(arg_5))
  |> pog.parameter(pog.text(json.to_string(arg_6)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Idempotently insert the single live read-only skill staging workspace row
/// for a thread. Unscoped `on conflict do nothing` suppresses conflicts across
/// `workspace_pkey`, `workspace_path`, and `workspace_skill_live`; the caller
/// immediately re-selects the live row via `get_skill_workspace.sql` in a fresh
/// READ COMMITTED statement so concurrent first env calls share the winner's
/// row race-free and fail closed if tombstoned or if the thread does not exist
/// (FK violation surfaces as an error).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn insert_skill_workspace(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: String,
  arg_5: Float,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Idempotently insert the single live read-only skill staging workspace row
-- for a thread. Unscoped `on conflict do nothing` suppresses conflicts across
-- `workspace_pkey`, `workspace_path`, and `workspace_skill_live`; the caller
-- immediately re-selects the live row via `get_skill_workspace.sql` in a fresh
-- READ COMMITTED statement so concurrent first env calls share the winner's
-- row race-free and fail closed if tombstoned or if the thread does not exist
-- (FK violation surfaces as an error).
insert into workspace (id, kind, root, rel_path, thread_id, bot_id, created_at)
values ($1, 'skill', $2, $3, $4, null, to_timestamp($5))
on conflict do nothing
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.float(arg_5))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `insert_thread` query
/// defined in `./src/nexus/store/sql/insert_thread.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type InsertThreadRow {
  InsertThreadRow(id: String)
}

/// A new thread row + its frozen toolset manifest in ONE statement
/// (plugin-api plan Phase 2): the manifest rows ride a CTE off the
/// inserted thread's id, so a half-thread (row without manifest) can
/// never exist. Created/last_active from the registry's epoch seconds;
/// message_count is the transcript length (1 = system prompt).
/// provider_id is frozen at creation with the model (contract rule 2).
/// The manifest arrives as ONE json array param ($12) — a transport
/// encoding only; the stored columns stay TEXT (jsonb normalizes, which
/// would break the byte-identical hydration contract). Entries:
/// [{"seq":N,"name":"<qualified>","description":"...","schema_json":...|"null"}]
/// in envelope order; schema_json null = a plain in-process name.
/// bot_id is provenance only (bots plan P1): the '' sentinel inserts
/// NULL (see insert_bot.sql). workspace_root (environments plan Phase 1)
/// is the RESOLVED root frozen at creation for env-carrying threads; the
/// '' sentinel inserts NULL (the same nullif pattern as bot_id).
/// parent_thread_id (bot-channels plan, #123) links a DM channel to its
/// parent thread; the '' sentinel inserts NULL (ordinary threads). The
/// FK + the partial unique index thread_channel enforce the identity.
/// tags_manual is '{}' literally and tags_source is left to its column
/// default 'auto' (utility-tags plan §3.5): a new thread has no tags and
/// an open auto path.
/// workspace_id ($17), tmp_workspace_id ($18), workspace_rel_path ($19),
/// and tmp_rel_path ($20) persist the thread's managed workspace rows
/// atomically with the thread row ('' sentinels insert NULL / skip workspace
/// rows).
/// context_window ($21) freezes the thread's optional token budget (>= 4096;
/// 0 sentinel inserts NULL). last_context_tokens ($22) seeds any known token
/// count (>= 0; -1 sentinel inserts NULL).
/// workspace_net ($23) and workspace_domains ($24) freeze the bot's workspace
/// egress policy onto the thread at creation.
/// project_slug ($25) freezes optional project membership onto the thread at
/// creation ('' sentinel inserts NULL); read_only defaults to false.
/// When $25 is non-empty, `live_project` takes a `FOR SHARE` row lock on the
/// non-deleted project row to serialize with `delete_project` (`FOR NO KEY
/// UPDATE`), preventing a racing insert from landing an unarchived writable
/// thread after soft-deletion. Returning `new_thread.id` lets `persist.gleam`
/// surface a 0-row result as an explicit error.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn insert_thread(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: String,
  arg_5: String,
  arg_6: String,
  arg_7: Bool,
  arg_8: List(String),
  arg_9: Float,
  arg_10: Int,
  arg_11: String,
  arg_12: Json,
  arg_13: String,
  arg_14: String,
  arg_15: Int,
  arg_16: String,
  w_id: String,
  arg_18: String,
  arg_19: String,
  arg_20: String,
  arg_21: Int,
  arg_22: Int,
  arg_23: String,
  arg_24: List(String),
  arg_25: String,
  arg_26: Json,
  arg_27: String,
) -> Result(pog.Returned(InsertThreadRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(InsertThreadRow(id:))
  }

  "-- A new thread row + its frozen toolset manifest in ONE statement
-- (plugin-api plan Phase 2): the manifest rows ride a CTE off the
-- inserted thread's id, so a half-thread (row without manifest) can
-- never exist. Created/last_active from the registry's epoch seconds;
-- message_count is the transcript length (1 = system prompt).
-- provider_id is frozen at creation with the model (contract rule 2).
-- The manifest arrives as ONE json array param ($12) — a transport
-- encoding only; the stored columns stay TEXT (jsonb normalizes, which
-- would break the byte-identical hydration contract). Entries:
-- [{\"seq\":N,\"name\":\"<qualified>\",\"description\":\"...\",\"schema_json\":...|\"null\"}]
-- in envelope order; schema_json null = a plain in-process name.
-- bot_id is provenance only (bots plan P1): the '' sentinel inserts
-- NULL (see insert_bot.sql). workspace_root (environments plan Phase 1)
-- is the RESOLVED root frozen at creation for env-carrying threads; the
-- '' sentinel inserts NULL (the same nullif pattern as bot_id).
-- parent_thread_id (bot-channels plan, #123) links a DM channel to its
-- parent thread; the '' sentinel inserts NULL (ordinary threads). The
-- FK + the partial unique index thread_channel enforce the identity.
-- tags_manual is '{}' literally and tags_source is left to its column
-- default 'auto' (utility-tags plan §3.5): a new thread has no tags and
-- an open auto path.
-- workspace_id ($17), tmp_workspace_id ($18), workspace_rel_path ($19),
-- and tmp_rel_path ($20) persist the thread's managed workspace rows
-- atomically with the thread row ('' sentinels insert NULL / skip workspace
-- rows).
-- context_window ($21) freezes the thread's optional token budget (>= 4096;
-- 0 sentinel inserts NULL). last_context_tokens ($22) seeds any known token
-- count (>= 0; -1 sentinel inserts NULL).
-- workspace_net ($23) and workspace_domains ($24) freeze the bot's workspace
-- egress policy onto the thread at creation.
-- project_slug ($25) freezes optional project membership onto the thread at
-- creation ('' sentinel inserts NULL); read_only defaults to false.
-- When $25 is non-empty, `live_project` takes a `FOR SHARE` row lock on the
-- non-deleted project row to serialize with `delete_project` (`FOR NO KEY
-- UPDATE`), preventing a racing insert from landing an unarchived writable
-- thread after soft-deletion. Returning `new_thread.id` lets `persist.gleam`
-- surface a 0-row result as an explicit error.
with live_project as (
  select slug
  from project
  where slug = nullif($25, '')
    and deleted_at is null
  for share
),
new_thread as (
  insert into thread (id, provider_id, title, title_source, model, system_prompt, pinned, tags, tags_manual, created_at, last_active_at, message_count, bot_id, workspace_root, parent_thread_id, workspace_id, tmp_workspace_id, context_window, last_context_tokens, workspace_net, workspace_domains, project_slug, schedule_id)
  select $1, $2, $3, $4, $5, $6, $7, $8, '{}', to_timestamp($9), to_timestamp($9), $10, nullif($11, ''), nullif($13, ''), nullif($16, ''), nullif($17, ''), nullif($18, ''), nullif($21::int, 0), nullif($22::int, -1), $23, $24::text[], nullif($25, ''), nullif($27, '')
  where $25 = ''
     or exists (select 1 from live_project)
  returning id
),
ws_main as (
  insert into workspace (id, kind, root, rel_path, thread_id, bot_id, created_at)
  select $17, 'thread', $13, $19, new_thread.id, null, to_timestamp($9)
  from new_thread
  where $17 <> ''
    and $13 <> ''
    and $19 <> ''
    -- Linking to an existing live bot workspace (unscoped threads) or matching
    -- live project workspace (project threads) skips inserting a new 'thread'
    -- row while keeping workspace_pkey strict for duplicate thread workspaces,
    -- cross-project mismatches, or tombstoned rows.
    and not exists (
      select 1 from workspace w
      where w.id = $17
        and w.deleted_at is null
        and (
          (w.kind = 'bot' and nullif($25, '') is null)
          or (w.kind = 'project' and w.project_slug = nullif($25, ''))
        )
    )
),
ws_tmp as (
  insert into workspace (id, kind, root, rel_path, thread_id, bot_id, created_at)
  select $18, 'tmp', $13, $20, new_thread.id, null, to_timestamp($9)
  from new_thread
  where $18 <> '' and $13 <> '' and $20 <> ''
),
manifest as (
  insert into thread_toolset (thread_id, seq, name, description, schema_json)
  select
    new_thread.id,
    e.seq,
    e.name,
    e.description,
    e.schema_json
  from new_thread,
       json_to_recordset($12::json)
         as e(seq int, name text, description text, schema_json text)
),
-- Frozen per-thread skill bindings, persisted atomically with the thread row
-- and toolset manifest. Entries:
-- [{\"name\":\"...\",\"source\":\"db\"|\"builtin\"|\"disk\",\"skill_id\":\"sk1\"|null}]
skills as (
  insert into thread_skill (thread_id, name, source, skill_id)
  select
    new_thread.id,
    s.name,
    s.source,
    s.skill_id
  from new_thread,
       json_to_recordset($26::json)
         as s(name text, source text, skill_id text)
),
-- Environments plan Phase 1: the creation-time roster row, persisted
-- in the SAME statement so the write-behind watermark (seeded from
-- message_count, which counts it) matches the stored rows from the
-- first insert — the row is seq 0 under the watermark's
-- transcript-index-to-seq mapping (system prompt rides the column,
-- never a row). ''-sentinel content = no roster row.
roster as (
  insert into thread_message (thread_id, seq, role, content, reasoning, created_at, author, hop_depth)
  select new_thread.id, 0, 'user', $14, NULL, to_timestamp(nullif($15, 0::bigint)), 'system', 0
  from new_thread
  where $14 <> ''
  on conflict (thread_id, seq) do nothing
)
select id from new_thread
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.text(arg_5))
  |> pog.parameter(pog.text(arg_6))
  |> pog.parameter(pog.bool(arg_7))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_8))
  |> pog.parameter(pog.float(arg_9))
  |> pog.parameter(pog.int(arg_10))
  |> pog.parameter(pog.text(arg_11))
  |> pog.parameter(pog.text(json.to_string(arg_12)))
  |> pog.parameter(pog.text(arg_13))
  |> pog.parameter(pog.text(arg_14))
  |> pog.parameter(pog.int(arg_15))
  |> pog.parameter(pog.text(arg_16))
  |> pog.parameter(pog.text(w_id))
  |> pog.parameter(pog.text(arg_18))
  |> pog.parameter(pog.text(arg_19))
  |> pog.parameter(pog.text(arg_20))
  |> pog.parameter(pog.int(arg_21))
  |> pog.parameter(pog.int(arg_22))
  |> pog.parameter(pog.text(arg_23))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_24))
  |> pog.parameter(pog.text(arg_25))
  |> pog.parameter(pog.text(json.to_string(arg_26)))
  |> pog.parameter(pog.text(arg_27))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Insert a managed workspace row directly (used for standalone/shared
/// workspaces and crash-recovery fixtures). Empty-string sentinels for
/// thread_id / bot_id / project_slug insert NULL; 0 sentinels for
/// last_used_at / deleted_at insert NULL.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn insert_workspace(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: String,
  arg_5: String,
  arg_6: String,
  arg_7: String,
  arg_8: Float,
  arg_9: Int,
  arg_10: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Insert a managed workspace row directly (used for standalone/shared
-- workspaces and crash-recovery fixtures). Empty-string sentinels for
-- thread_id / bot_id / project_slug insert NULL; 0 sentinels for
-- last_used_at / deleted_at insert NULL.
insert into workspace (id, kind, root, rel_path, thread_id, bot_id, project_slug, created_at, last_used_at, deleted_at)
values (
  $1,
  $2,
  $3,
  $4,
  nullif($5, ''),
  nullif($6, ''),
  nullif($7, ''),
  to_timestamp($8),
  to_timestamp(nullif($9, 0::bigint)),
  to_timestamp(nullif($10, 0::bigint))
)
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.text(arg_5))
  |> pog.parameter(pog.text(arg_6))
  |> pog.parameter(pog.text(arg_7))
  |> pog.parameter(pog.float(arg_8))
  |> pog.parameter(pog.int(arg_9))
  |> pog.parameter(pog.int(arg_10))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_accounts` query
/// defined in `./src/nexus/store/sql/list_accounts.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListAccountsRow {
  ListAccountsRow(
    id: String,
    username: String,
    password_hash: String,
    role: String,
    disabled_s: Int,
    created_s: Int,
    updated_s: Int,
  )
}

/// Every stored user account, oldest first (Settings -> Users).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_accounts(
  db: pog.Connection,
) -> Result(pog.Returned(ListAccountsRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use username <- decode.field(1, decode.string)
    use password_hash <- decode.field(2, decode.string)
    use role <- decode.field(3, decode.string)
    use disabled_s <- decode.field(4, decode.int)
    use created_s <- decode.field(5, decode.int)
    use updated_s <- decode.field(6, decode.int)
    decode.success(ListAccountsRow(
      id:,
      username:,
      password_hash:,
      role:,
      disabled_s:,
      created_s:,
      updated_s:,
    ))
  }

  "-- Every stored user account, oldest first (Settings -> Users).
select
  id,
  username,
  password_hash,
  role,
  coalesce(extract(epoch from disabled_at)::int8, 0) as disabled_s,
  extract(epoch from created_at)::int8 as created_s,
  extract(epoch from updated_at)::int8 as updated_s
from account
order by created_at asc, id asc
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_all_api_keys` query
/// defined in `./src/nexus/store/sql/list_all_api_keys.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListAllApiKeysRow {
  ListAllApiKeysRow(
    id: String,
    account_id: String,
    name: String,
    key_prefix: String,
    token_hash: String,
    role: String,
    created_s: Int,
    expires_s: Int,
    last_used_s: Int,
  )
}

/// List all API keys across all accounts, newest first.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_all_api_keys(
  db: pog.Connection,
) -> Result(pog.Returned(ListAllApiKeysRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use account_id <- decode.field(1, decode.string)
    use name <- decode.field(2, decode.string)
    use key_prefix <- decode.field(3, decode.string)
    use token_hash <- decode.field(4, decode.string)
    use role <- decode.field(5, decode.string)
    use created_s <- decode.field(6, decode.int)
    use expires_s <- decode.field(7, decode.int)
    use last_used_s <- decode.field(8, decode.int)
    decode.success(ListAllApiKeysRow(
      id:,
      account_id:,
      name:,
      key_prefix:,
      token_hash:,
      role:,
      created_s:,
      expires_s:,
      last_used_s:,
    ))
  }

  "-- List all API keys across all accounts, newest first.
select
  id,
  account_id,
  name,
  key_prefix,
  token_hash,
  role,
  extract(epoch from created_at)::int8 as created_s,
  coalesce(extract(epoch from expires_at)::int8, 0) as expires_s,
  coalesce(extract(epoch from last_used_at)::int8, 0) as last_used_s
from api_key
order by created_at desc, id asc
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_api_keys_for_account` query
/// defined in `./src/nexus/store/sql/list_api_keys_for_account.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListApiKeysForAccountRow {
  ListApiKeysForAccountRow(
    id: String,
    account_id: String,
    name: String,
    key_prefix: String,
    token_hash: String,
    role: String,
    created_s: Int,
    expires_s: Int,
    last_used_s: Int,
  )
}

/// List all API keys belonging to one account, newest first.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_api_keys_for_account(
  db: pog.Connection,
  account_id: String,
) -> Result(pog.Returned(ListApiKeysForAccountRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use account_id <- decode.field(1, decode.string)
    use name <- decode.field(2, decode.string)
    use key_prefix <- decode.field(3, decode.string)
    use token_hash <- decode.field(4, decode.string)
    use role <- decode.field(5, decode.string)
    use created_s <- decode.field(6, decode.int)
    use expires_s <- decode.field(7, decode.int)
    use last_used_s <- decode.field(8, decode.int)
    decode.success(ListApiKeysForAccountRow(
      id:,
      account_id:,
      name:,
      key_prefix:,
      token_hash:,
      role:,
      created_s:,
      expires_s:,
      last_used_s:,
    ))
  }

  "-- List all API keys belonging to one account, newest first.
select
  id,
  account_id,
  name,
  key_prefix,
  token_hash,
  role,
  extract(epoch from created_at)::int8 as created_s,
  coalesce(extract(epoch from expires_at)::int8, 0) as expires_s,
  coalesce(extract(epoch from last_used_at)::int8, 0) as last_used_s
from api_key
where account_id = $1
order by created_at desc, id asc
"
  |> pog.query
  |> pog.parameter(pog.text(account_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_bots` query
/// defined in `./src/nexus/store/sql/list_bots.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListBotsRow {
  ListBotsRow(
    id: String,
    name: String,
    description: String,
    provider_id: String,
    model: String,
    system_prompt: Option(String),
    tools: Option(List(String)),
    mcp_servers: List(String),
    allow_inbound: Bool,
    context_window: Option(Int),
    workspace_mode: String,
    workspace_net: String,
    workspace_domains: List(String),
    skill_mode: String,
    skill_ids: List(String),
    static_skills: String,
    created_s: Int,
    updated_s: Int,
  )
}

/// All bot rows (registry boot load), ordered by id (the registry
/// re-sorts). Bots carry no secrets — the row IS the public shape.
/// `tools` (bots plan P2): NULL = the default set at thread-create time,
/// '{}' = chat-only, else the explicit list (see insert_bot.sql).
/// `allow_inbound` (bots plan P3a) is the inbound gate.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_bots(
  db: pog.Connection,
) -> Result(pog.Returned(ListBotsRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use name <- decode.field(1, decode.string)
    use description <- decode.field(2, decode.string)
    use provider_id <- decode.field(3, decode.string)
    use model <- decode.field(4, decode.string)
    use system_prompt <- decode.field(5, decode.optional(decode.string))
    use tools <- decode.field(6, decode.optional(decode.list(decode.string)))
    use mcp_servers <- decode.field(7, decode.list(decode.string))
    use allow_inbound <- decode.field(8, decode.bool)
    use context_window <- decode.field(9, decode.optional(decode.int))
    use workspace_mode <- decode.field(10, decode.string)
    use workspace_net <- decode.field(11, decode.string)
    use workspace_domains <- decode.field(12, decode.list(decode.string))
    use skill_mode <- decode.field(13, decode.string)
    use skill_ids <- decode.field(14, decode.list(decode.string))
    use static_skills <- decode.field(15, decode.string)
    use created_s <- decode.field(16, decode.int)
    use updated_s <- decode.field(17, decode.int)
    decode.success(ListBotsRow(
      id:,
      name:,
      description:,
      provider_id:,
      model:,
      system_prompt:,
      tools:,
      mcp_servers:,
      allow_inbound:,
      context_window:,
      workspace_mode:,
      workspace_net:,
      workspace_domains:,
      skill_mode:,
      skill_ids:,
      static_skills:,
      created_s:,
      updated_s:,
    ))
  }

  "-- All bot rows (registry boot load), ordered by id (the registry
-- re-sorts). Bots carry no secrets — the row IS the public shape.
-- `tools` (bots plan P2): NULL = the default set at thread-create time,
-- '{}' = chat-only, else the explicit list (see insert_bot.sql).
-- `allow_inbound` (bots plan P3a) is the inbound gate.
select
  id,
  name,
  description,
  provider_id,
  model,
  system_prompt,
  tools,
  mcp_servers,
  allow_inbound,
  context_window,
  workspace_mode,
  workspace_net,
  workspace_domains,
  skill_mode,
  (select coalesce(array_agg(bs.skill_id order by bs.skill_id), '{}'::text[])
     from bot_skill bs
    where bs.bot_id = bot.id) as skill_ids,
  (select coalesce(
      json_agg(
        json_build_object('source', bss.source, 'name', bss.name)
        order by bss.source, bss.name
      ),
      '[]'::json
    )::text
     from bot_static_skill bss
    where bss.bot_id = bot.id) as static_skills,
  extract(epoch from created_at)::int8 as created_s,
  extract(epoch from updated_at)::int8 as updated_s
from bot
order by id
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_deleted_workspaces` query
/// defined in `./src/nexus/store/sql/list_deleted_workspaces.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListDeletedWorkspacesRow {
  ListDeletedWorkspacesRow(id: String, root: String, rel_path: String)
}

/// Pending disk GC rows: every tombstoned workspace awaiting guarded recursive
/// removal on disk, oldest tombstone first.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_deleted_workspaces(
  db: pog.Connection,
) -> Result(pog.Returned(ListDeletedWorkspacesRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use root <- decode.field(1, decode.string)
    use rel_path <- decode.field(2, decode.string)
    decode.success(ListDeletedWorkspacesRow(id:, root:, rel_path:))
  }

  "-- Pending disk GC rows: every tombstoned workspace awaiting guarded recursive
-- removal on disk, oldest tombstone first.
select
  id,
  root,
  rel_path
from workspace
where deleted_at is not null
order by deleted_at asc, id asc
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_mcp_servers` query
/// defined in `./src/nexus/store/sql/list_mcp_servers.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListMcpServersRow {
  ListMcpServersRow(
    name: String,
    enabled: Bool,
    transport: String,
    auth_mode: String,
    command: Option(String),
    args_json: String,
    env_encrypted: Option(BitArray),
    url: Option(String),
    headers_encrypted: Option(BitArray),
    timeout_ms: Option(Int),
    key_version: Int,
    created_s: Int,
    updated_s: Int,
  )
}

/// All configured MCP server rows (boot load), ordered by name.
/// Ciphertext rides along untouched: decryption lives in mcp_registry.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_mcp_servers(
  db: pog.Connection,
) -> Result(pog.Returned(ListMcpServersRow), pog.QueryError) {
  let decoder = {
    use name <- decode.field(0, decode.string)
    use enabled <- decode.field(1, decode.bool)
    use transport <- decode.field(2, decode.string)
    use auth_mode <- decode.field(3, decode.string)
    use command <- decode.field(4, decode.optional(decode.string))
    use args_json <- decode.field(5, decode.string)
    use env_encrypted <- decode.field(6, decode.optional(decode.bit_array))
    use url <- decode.field(7, decode.optional(decode.string))
    use headers_encrypted <- decode.field(8, decode.optional(decode.bit_array))
    use timeout_ms <- decode.field(9, decode.optional(decode.int))
    use key_version <- decode.field(10, decode.int)
    use created_s <- decode.field(11, decode.int)
    use updated_s <- decode.field(12, decode.int)
    decode.success(ListMcpServersRow(
      name:,
      enabled:,
      transport:,
      auth_mode:,
      command:,
      args_json:,
      env_encrypted:,
      url:,
      headers_encrypted:,
      timeout_ms:,
      key_version:,
      created_s:,
      updated_s:,
    ))
  }

  "-- All configured MCP server rows (boot load), ordered by name.
-- Ciphertext rides along untouched: decryption lives in mcp_registry.
select
  name,
  enabled,
  transport,
  auth_mode,
  command,
  args_json,
  env_encrypted,
  url,
  headers_encrypted,
  timeout_ms,
  key_version,
  extract(epoch from created_at)::int8 as created_s,
  extract(epoch from updated_at)::int8 as updated_s
from mcp_server
order by name
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_node_grants` query
/// defined in `./src/nexus/store/sql/list_node_grants.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListNodeGrantsRow {
  ListNodeGrantsRow(
    id: String,
    code_hash: String,
    thread_id: Option(String),
    created_s: Int,
    expires_s: Int,
    use_count: Int,
    last_used_s: Int,
  )
}

/// All pairing grant rows (id-ordered, the list_nodes shape). The
/// exchange scans these against a presented code with the constant-time
/// verify (grants are few — one-hour rows), and the info pane / e2e
/// read the same list. No secrets ride the select: the code HASH is
/// public by nature, the plaintext never rests.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_node_grants(
  db: pog.Connection,
) -> Result(pog.Returned(ListNodeGrantsRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use code_hash <- decode.field(1, decode.string)
    use thread_id <- decode.field(2, decode.optional(decode.string))
    use created_s <- decode.field(3, decode.int)
    use expires_s <- decode.field(4, decode.int)
    use use_count <- decode.field(5, decode.int)
    use last_used_s <- decode.field(6, decode.int)
    decode.success(ListNodeGrantsRow(
      id:,
      code_hash:,
      thread_id:,
      created_s:,
      expires_s:,
      use_count:,
      last_used_s:,
    ))
  }

  "-- All pairing grant rows (id-ordered, the list_nodes shape). The
-- exchange scans these against a presented code with the constant-time
-- verify (grants are few — one-hour rows), and the info pane / e2e
-- read the same list. No secrets ride the select: the code HASH is
-- public by nature, the plaintext never rests.
select
  id,
  code_hash,
  thread_id,
  extract(epoch from created_at)::int8 as created_s,
  extract(epoch from expires_at)::int8 as expires_s,
  use_count,
  coalesce(extract(epoch from last_used_at)::int8, 0) as last_used_s
from node_grant
order by id
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_nodes` query
/// defined in `./src/nexus/store/sql/list_nodes.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListNodesRow {
  ListNodesRow(
    id: String,
    thread_id: String,
    name: String,
    token_hash: String,
    created_s: Int,
    last_seen_s: Int,
  )
}

/// All node rows (the pane's store read + GET /nodes), ordered by id.
/// Rows carry their thread: a node credential is bound to ONE thread
/// (per-thread node names, environments 2b-2) — consumers scope by it
/// (the info pane renders only the selected thread's rows).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_nodes(
  db: pog.Connection,
) -> Result(pog.Returned(ListNodesRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use thread_id <- decode.field(1, decode.string)
    use name <- decode.field(2, decode.string)
    use token_hash <- decode.field(3, decode.string)
    use created_s <- decode.field(4, decode.int)
    use last_seen_s <- decode.field(5, decode.int)
    decode.success(ListNodesRow(
      id:,
      thread_id:,
      name:,
      token_hash:,
      created_s:,
      last_seen_s:,
    ))
  }

  "-- All node rows (the pane's store read + GET /nodes), ordered by id.
-- Rows carry their thread: a node credential is bound to ONE thread
-- (per-thread node names, environments 2b-2) — consumers scope by it
-- (the info pane renders only the selected thread's rows).
select
  id,
  thread_id,
  name,
  token_hash,
  extract(epoch from created_at)::int8 as created_s,
  coalesce(extract(epoch from last_seen_at)::int8, 0) as last_seen_s
from node
order by id
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_plugins` query
/// defined in `./src/nexus/store/sql/list_plugins.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListPluginsRow {
  ListPluginsRow(
    name: String,
    enabled: Bool,
    settings_json: String,
    secrets_encrypted: Option(BitArray),
    key_version: Int,
    created_s: Int,
    updated_s: Int,
  )
}

/// All configured plugin rows (boot load), ordered by name.
/// Ciphertext rides along untouched: decryption lives in plugin_registry.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_plugins(
  db: pog.Connection,
) -> Result(pog.Returned(ListPluginsRow), pog.QueryError) {
  let decoder = {
    use name <- decode.field(0, decode.string)
    use enabled <- decode.field(1, decode.bool)
    use settings_json <- decode.field(2, decode.string)
    use secrets_encrypted <- decode.field(3, decode.optional(decode.bit_array))
    use key_version <- decode.field(4, decode.int)
    use created_s <- decode.field(5, decode.int)
    use updated_s <- decode.field(6, decode.int)
    decode.success(ListPluginsRow(
      name:,
      enabled:,
      settings_json:,
      secrets_encrypted:,
      key_version:,
      created_s:,
      updated_s:,
    ))
  }

  "-- All configured plugin rows (boot load), ordered by name.
-- Ciphertext rides along untouched: decryption lives in plugin_registry.
select
  name,
  enabled,
  settings_json,
  secrets_encrypted,
  key_version,
  extract(epoch from created_at)::int8 as created_s,
  extract(epoch from updated_at)::int8 as updated_s
from plugin
order by name
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_projects` query
/// defined in `./src/nexus/store/sql/list_projects.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListProjectsRow {
  ListProjectsRow(
    slug: String,
    name: String,
    brief: String,
    archived_s: Int,
    created_s: Int,
    updated_s: Int,
  )
}

/// Every non-deleted project, ordered by case-insensitive display name then slug.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_projects(
  db: pog.Connection,
) -> Result(pog.Returned(ListProjectsRow), pog.QueryError) {
  let decoder = {
    use slug <- decode.field(0, decode.string)
    use name <- decode.field(1, decode.string)
    use brief <- decode.field(2, decode.string)
    use archived_s <- decode.field(3, decode.int)
    use created_s <- decode.field(4, decode.int)
    use updated_s <- decode.field(5, decode.int)
    decode.success(ListProjectsRow(
      slug:,
      name:,
      brief:,
      archived_s:,
      created_s:,
      updated_s:,
    ))
  }

  "-- Every non-deleted project, ordered by case-insensitive display name then slug.
select
  slug,
  name,
  brief,
  coalesce(extract(epoch from archived_at)::int8, 0) as archived_s,
  extract(epoch from created_at)::int8 as created_s,
  extract(epoch from updated_at)::int8 as updated_s
from project
where deleted_at is null
order by lower(name) asc, slug asc
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_providers` query
/// defined in `./src/nexus/store/sql/list_providers.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListProvidersRow {
  ListProvidersRow(
    id: String,
    name: String,
    base_url: String,
    api_key_encrypted: Option(BitArray),
    key_version: Int,
    dialect: String,
    enabled: Bool,
    created_s: Int,
    updated_s: Int,
  )
}

/// All provider rows (boot load / registry cache refresh), ordered by id
/// (the registry re-sorts). The store hands CIPHERTEXT to the registry —
/// decryption lives there, never here.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_providers(
  db: pog.Connection,
) -> Result(pog.Returned(ListProvidersRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use name <- decode.field(1, decode.string)
    use base_url <- decode.field(2, decode.string)
    use api_key_encrypted <- decode.field(3, decode.optional(decode.bit_array))
    use key_version <- decode.field(4, decode.int)
    use dialect <- decode.field(5, decode.string)
    use enabled <- decode.field(6, decode.bool)
    use created_s <- decode.field(7, decode.int)
    use updated_s <- decode.field(8, decode.int)
    decode.success(ListProvidersRow(
      id:,
      name:,
      base_url:,
      api_key_encrypted:,
      key_version:,
      dialect:,
      enabled:,
      created_s:,
      updated_s:,
    ))
  }

  "-- All provider rows (boot load / registry cache refresh), ordered by id
-- (the registry re-sorts). The store hands CIPHERTEXT to the registry —
-- decryption lives there, never here.
select
  id,
  name,
  base_url,
  api_key_encrypted,
  key_version,
  dialect,
  enabled,
  extract(epoch from created_at)::int8 as created_s,
  extract(epoch from updated_at)::int8 as updated_s
from provider
order by id
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_schedule_names_for_bot` query
/// defined in `./src/nexus/store/sql/list_schedule_names_for_bot.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListScheduleNamesForBotRow {
  ListScheduleNamesForBotRow(name: String)
}

/// Names of all schedules (enabled or disabled) referencing a bot.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_schedule_names_for_bot(
  db: pog.Connection,
  bot_id: String,
) -> Result(pog.Returned(ListScheduleNamesForBotRow), pog.QueryError) {
  let decoder = {
    use name <- decode.field(0, decode.string)
    decode.success(ListScheduleNamesForBotRow(name:))
  }

  "-- Names of all schedules (enabled or disabled) referencing a bot.
select name
from schedule
where bot_id = $1
order by lower(name), id
"
  |> pog.query
  |> pog.parameter(pog.text(bot_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_schedule_names_for_project` query
/// defined in `./src/nexus/store/sql/list_schedule_names_for_project.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListScheduleNamesForProjectRow {
  ListScheduleNamesForProjectRow(name: String)
}

/// Names of all schedules (enabled or disabled) referencing a project.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_schedule_names_for_project(
  db: pog.Connection,
  project_slug: String,
) -> Result(pog.Returned(ListScheduleNamesForProjectRow), pog.QueryError) {
  let decoder = {
    use name <- decode.field(0, decode.string)
    decode.success(ListScheduleNamesForProjectRow(name:))
  }

  "-- Names of all schedules (enabled or disabled) referencing a project.
select name
from schedule
where project_slug = $1
order by lower(name), id
"
  |> pog.query
  |> pog.parameter(pog.text(project_slug))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_schedule_runs` query
/// defined in `./src/nexus/store/sql/list_schedule_runs.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListScheduleRunsRow {
  ListScheduleRunsRow(
    id: String,
    schedule_id: String,
    thread_id: Option(String),
    trigger: String,
    status: String,
    scheduled_s: Int,
    started_s: Int,
    finished_s: Int,
    error: Option(String),
  )
}

/// Recent runs for a schedule, newest first.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_schedule_runs(
  db: pog.Connection,
  schedule_id: String,
  arg_2: Int,
) -> Result(pog.Returned(ListScheduleRunsRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use schedule_id <- decode.field(1, decode.string)
    use thread_id <- decode.field(2, decode.optional(decode.string))
    use trigger <- decode.field(3, decode.string)
    use status <- decode.field(4, decode.string)
    use scheduled_s <- decode.field(5, decode.int)
    use started_s <- decode.field(6, decode.int)
    use finished_s <- decode.field(7, decode.int)
    use error <- decode.field(8, decode.optional(decode.string))
    decode.success(ListScheduleRunsRow(
      id:,
      schedule_id:,
      thread_id:,
      trigger:,
      status:,
      scheduled_s:,
      started_s:,
      finished_s:,
      error:,
    ))
  }

  "-- Recent runs for a schedule, newest first.
select
  id,
  schedule_id,
  thread_id,
  trigger,
  status,
  extract(epoch from scheduled_at)::int8 as scheduled_s,
  extract(epoch from started_at)::int8 as started_s,
  coalesce(extract(epoch from finished_at)::int8, 0) as finished_s,
  error
from schedule_run
where schedule_id = $1
order by started_at desc, id desc
limit $2
"
  |> pog.query
  |> pog.parameter(pog.text(schedule_id))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_schedule_threads_for_archive` query
/// defined in `./src/nexus/store/sql/list_schedule_threads_for_archive.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListScheduleThreadsForArchiveRow {
  ListScheduleThreadsForArchiveRow(id: String)
}

/// Non-archived threads created by a schedule beyond the newest $2 retained
/// runs, bounded to a batch of 100 rows per pass (for auto-archive retention).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_schedule_threads_for_archive(
  db: pog.Connection,
  schedule_id: String,
  arg_2: Int,
) -> Result(pog.Returned(ListScheduleThreadsForArchiveRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(ListScheduleThreadsForArchiveRow(id:))
  }

  "-- Non-archived threads created by a schedule beyond the newest $2 retained
-- runs, bounded to a batch of 100 rows per pass (for auto-archive retention).
select id
from thread
where schedule_id = $1
  and archived_at is null
order by created_at desc, id desc
offset $2::int
limit 100
"
  |> pog.query
  |> pog.parameter(pog.text(schedule_id))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_schedules` query
/// defined in `./src/nexus/store/sql/list_schedules.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListSchedulesRow {
  ListSchedulesRow(
    id: String,
    name: String,
    bot_id: String,
    project_slug: Option(String),
    prompt: String,
    trigger_kind: String,
    cron_expr: Option(String),
    run_at_s: Int,
    timezone: String,
    thread_mode: String,
    persistent_thread_id: Option(String),
    auto_archive_after_runs: Option(Int),
    enabled: Bool,
    disabled_reason: Option(String),
    consecutive_failures: Int,
    next_run_s: Int,
    last_run_s: Int,
    created_s: Int,
    updated_s: Int,
  )
}

/// All schedules ordered by case-insensitive display name then id.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_schedules(
  db: pog.Connection,
) -> Result(pog.Returned(ListSchedulesRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use name <- decode.field(1, decode.string)
    use bot_id <- decode.field(2, decode.string)
    use project_slug <- decode.field(3, decode.optional(decode.string))
    use prompt <- decode.field(4, decode.string)
    use trigger_kind <- decode.field(5, decode.string)
    use cron_expr <- decode.field(6, decode.optional(decode.string))
    use run_at_s <- decode.field(7, decode.int)
    use timezone <- decode.field(8, decode.string)
    use thread_mode <- decode.field(9, decode.string)
    use persistent_thread_id <- decode.field(10, decode.optional(decode.string))
    use auto_archive_after_runs <- decode.field(11, decode.optional(decode.int))
    use enabled <- decode.field(12, decode.bool)
    use disabled_reason <- decode.field(13, decode.optional(decode.string))
    use consecutive_failures <- decode.field(14, decode.int)
    use next_run_s <- decode.field(15, decode.int)
    use last_run_s <- decode.field(16, decode.int)
    use created_s <- decode.field(17, decode.int)
    use updated_s <- decode.field(18, decode.int)
    decode.success(ListSchedulesRow(
      id:,
      name:,
      bot_id:,
      project_slug:,
      prompt:,
      trigger_kind:,
      cron_expr:,
      run_at_s:,
      timezone:,
      thread_mode:,
      persistent_thread_id:,
      auto_archive_after_runs:,
      enabled:,
      disabled_reason:,
      consecutive_failures:,
      next_run_s:,
      last_run_s:,
      created_s:,
      updated_s:,
    ))
  }

  "-- All schedules ordered by case-insensitive display name then id.
select
  id,
  name,
  bot_id,
  project_slug,
  prompt,
  trigger_kind,
  cron_expr,
  coalesce(extract(epoch from run_at)::int8, 0) as run_at_s,
  timezone,
  thread_mode,
  persistent_thread_id,
  auto_archive_after_runs,
  enabled,
  disabled_reason,
  consecutive_failures,
  coalesce(extract(epoch from next_run_at)::int8, 0) as next_run_s,
  coalesce(extract(epoch from last_run_at)::int8, 0) as last_run_s,
  extract(epoch from created_at)::int8 as created_s,
  extract(epoch from updated_at)::int8 as updated_s
from schedule
order by lower(name), id
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_skill_file_paths` query
/// defined in `./src/nexus/store/sql/list_skill_file_paths.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListSkillFilePathsRow {
  ListSkillFilePathsRow(path: String)
}

/// Bundled resource file paths for one Postgres-backed skill, ordered by path.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_skill_file_paths(
  db: pog.Connection,
  skill_id: String,
) -> Result(pog.Returned(ListSkillFilePathsRow), pog.QueryError) {
  let decoder = {
    use path <- decode.field(0, decode.string)
    decode.success(ListSkillFilePathsRow(path:))
  }

  "-- Bundled resource file paths for one Postgres-backed skill, ordered by path.
select path
from skill_file
where skill_id = $1
order by path asc
"
  |> pog.query
  |> pog.parameter(pog.text(skill_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_skill_files` query
/// defined in `./src/nexus/store/sql/list_skill_files.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListSkillFilesRow {
  ListSkillFilesRow(
    skill_id: String,
    path: String,
    content: String,
    executable: Bool,
    updated_s: Int,
  )
}

/// All bundled resource files for one Postgres-backed skill, ordered by path.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_skill_files(
  db: pog.Connection,
  skill_id: String,
) -> Result(pog.Returned(ListSkillFilesRow), pog.QueryError) {
  let decoder = {
    use skill_id <- decode.field(0, decode.string)
    use path <- decode.field(1, decode.string)
    use content <- decode.field(2, decode.string)
    use executable <- decode.field(3, decode.bool)
    use updated_s <- decode.field(4, decode.int)
    decode.success(ListSkillFilesRow(
      skill_id:,
      path:,
      content:,
      executable:,
      updated_s:,
    ))
  }

  "-- All bundled resource files for one Postgres-backed skill, ordered by path.
select
  skill_id,
  path,
  content,
  executable,
  extract(epoch from updated_at)::int8 as updated_s
from skill_file
where skill_id = $1
order by path asc
"
  |> pog.query
  |> pog.parameter(pog.text(skill_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_skills` query
/// defined in `./src/nexus/store/sql/list_skills.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListSkillsRow {
  ListSkillsRow(
    id: String,
    name: String,
    description: String,
    body: String,
    bot_count: Int,
    created_s: Int,
    updated_s: Int,
  )
}

/// All Postgres-backed skill rows, ordered by name then id, including the
/// number of bots explicitly referencing each skill in `bot_skill`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_skills(
  db: pog.Connection,
) -> Result(pog.Returned(ListSkillsRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use name <- decode.field(1, decode.string)
    use description <- decode.field(2, decode.string)
    use body <- decode.field(3, decode.string)
    use bot_count <- decode.field(4, decode.int)
    use created_s <- decode.field(5, decode.int)
    use updated_s <- decode.field(6, decode.int)
    decode.success(ListSkillsRow(
      id:,
      name:,
      description:,
      body:,
      bot_count:,
      created_s:,
      updated_s:,
    ))
  }

  "-- All Postgres-backed skill rows, ordered by name then id, including the
-- number of bots explicitly referencing each skill in `bot_skill`.
select
  skill.id,
  skill.name,
  skill.description,
  skill.body,
  (select count(*)::int8 from bot_skill bs where bs.skill_id = skill.id) as bot_count,
  extract(epoch from skill.created_at)::int8 as created_s,
  extract(epoch from skill.updated_at)::int8 as updated_s
from skill
order by skill.name asc, skill.id asc
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_static_skill_bot_counts` query
/// defined in `./src/nexus/store/sql/list_static_skill_bot_counts.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListStaticSkillBotCountsRow {
  ListStaticSkillBotCountsRow(source: String, name: String, bot_count: Int)
}

/// Referencing bot counts for static (non-DB) skills in `bot_static_skill`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_static_skill_bot_counts(
  db: pog.Connection,
) -> Result(pog.Returned(ListStaticSkillBotCountsRow), pog.QueryError) {
  let decoder = {
    use source <- decode.field(0, decode.string)
    use name <- decode.field(1, decode.string)
    use bot_count <- decode.field(2, decode.int)
    decode.success(ListStaticSkillBotCountsRow(source:, name:, bot_count:))
  }

  "-- Referencing bot counts for static (non-DB) skills in `bot_static_skill`.
select
  source,
  name,
  count(*)::int8 as bot_count
from bot_static_skill
group by source, name
order by source asc, name asc
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_summaries` query
/// defined in `./src/nexus/store/sql/list_summaries.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListSummariesRow {
  ListSummariesRow(
    id: String,
    provider_id: String,
    title: String,
    title_source: String,
    model: String,
    pinned: Bool,
    archived: Bool,
    tags: List(String),
    tags_manual: List(String),
    tags_source: String,
    toolset: String,
    skills: String,
    bot_id: Option(String),
    workspace_root: Option(String),
    workspace_id: Option(String),
    workspace_rel_path: String,
    tmp_workspace_id: Option(String),
    tmp_rel_path: String,
    workspace_net: String,
    workspace_domains: List(String),
    parent_thread_id: Option(String),
    project_slug: Option(String),
    schedule_id: Option(String),
    read_only: Bool,
    context_window: Option(Int),
    last_context_tokens: Option(Int),
    created_s: Int,
    last_active_s: Int,
    message_count: Int,
  )
}

/// All stored thread summaries, ordered by id (the registry re-sorts).
/// The provenance columns ride along (utility-tags plan §3.5): the boot
/// load must never lack them. bot_id is the bots plan's provenance
/// pointer (NULL = created without a bot); toolset is the frozen
/// toolset manifest (plugin-api plan Phase 2), aggregated in seq order
/// as ONE json text — the entries a dormant thread rehydrates its
/// runner bundle from, without contacting any server.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_summaries(
  db: pog.Connection,
) -> Result(pog.Returned(ListSummariesRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use provider_id <- decode.field(1, decode.string)
    use title <- decode.field(2, decode.string)
    use title_source <- decode.field(3, decode.string)
    use model <- decode.field(4, decode.string)
    use pinned <- decode.field(5, decode.bool)
    use archived <- decode.field(6, decode.bool)
    use tags <- decode.field(7, decode.list(decode.string))
    use tags_manual <- decode.field(8, decode.list(decode.string))
    use tags_source <- decode.field(9, decode.string)
    use toolset <- decode.field(10, decode.string)
    use skills <- decode.field(11, decode.string)
    use bot_id <- decode.field(12, decode.optional(decode.string))
    use workspace_root <- decode.field(13, decode.optional(decode.string))
    use workspace_id <- decode.field(14, decode.optional(decode.string))
    use workspace_rel_path <- decode.field(15, decode.string)
    use tmp_workspace_id <- decode.field(16, decode.optional(decode.string))
    use tmp_rel_path <- decode.field(17, decode.string)
    use workspace_net <- decode.field(18, decode.string)
    use workspace_domains <- decode.field(19, decode.list(decode.string))
    use parent_thread_id <- decode.field(20, decode.optional(decode.string))
    use project_slug <- decode.field(21, decode.optional(decode.string))
    use schedule_id <- decode.field(22, decode.optional(decode.string))
    use read_only <- decode.field(23, decode.bool)
    use context_window <- decode.field(24, decode.optional(decode.int))
    use last_context_tokens <- decode.field(25, decode.optional(decode.int))
    use created_s <- decode.field(26, decode.int)
    use last_active_s <- decode.field(27, decode.int)
    use message_count <- decode.field(28, decode.int)
    decode.success(ListSummariesRow(
      id:,
      provider_id:,
      title:,
      title_source:,
      model:,
      pinned:,
      archived:,
      tags:,
      tags_manual:,
      tags_source:,
      toolset:,
      skills:,
      bot_id:,
      workspace_root:,
      workspace_id:,
      workspace_rel_path:,
      tmp_workspace_id:,
      tmp_rel_path:,
      workspace_net:,
      workspace_domains:,
      parent_thread_id:,
      project_slug:,
      schedule_id:,
      read_only:,
      context_window:,
      last_context_tokens:,
      created_s:,
      last_active_s:,
      message_count:,
    ))
  }

  "-- All stored thread summaries, ordered by id (the registry re-sorts).
-- The provenance columns ride along (utility-tags plan §3.5): the boot
-- load must never lack them. bot_id is the bots plan's provenance
-- pointer (NULL = created without a bot); toolset is the frozen
-- toolset manifest (plugin-api plan Phase 2), aggregated in seq order
-- as ONE json text — the entries a dormant thread rehydrates its
-- runner bundle from, without contacting any server.
select
  thread.id,
  thread.provider_id,
  thread.title,
  thread.title_source,
  thread.model,
  thread.pinned,
  (thread.archived_at is not null) as archived,
  thread.tags,
  thread.tags_manual,
  thread.tags_source,
  (select coalesce(json_agg(row_to_json(e) order by e.seq), '[]'::json)::text
     from thread_toolset e
    where e.thread_id = thread.id) as toolset,
  (select coalesce(
      json_agg(
        json_build_object('name', s.name, 'source', s.source, 'skill_id', s.skill_id)
        order by s.name
      ),
      '[]'::json
    )::text
     from thread_skill s
    where s.thread_id = thread.id) as skills,
  thread.bot_id,
  thread.workspace_root,
  thread.workspace_id,
  coalesce(w.rel_path, '') as workspace_rel_path,
  thread.tmp_workspace_id,
  coalesce(tw.rel_path, '') as tmp_rel_path,
  thread.workspace_net,
  thread.workspace_domains,
  thread.parent_thread_id,
  thread.project_slug,
  thread.schedule_id,
  thread.read_only,
  thread.context_window,
  thread.last_context_tokens,
  extract(epoch from thread.created_at)::int8 as created_s,
  extract(epoch from thread.last_active_at)::int8 as last_active_s,
  thread.message_count
from thread
left join workspace w on w.id = thread.workspace_id
left join workspace tw on tw.id = thread.tmp_workspace_id
order by thread.id
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_thread_skills` query
/// defined in `./src/nexus/store/sql/list_thread_skills.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListThreadSkillsRow {
  ListThreadSkillsRow(name: String, source: String, skill_id: Option(String))
}

/// All frozen skill bindings for one thread, ordered by frozen name.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_thread_skills(
  db: pog.Connection,
  thread_id: String,
) -> Result(pog.Returned(ListThreadSkillsRow), pog.QueryError) {
  let decoder = {
    use name <- decode.field(0, decode.string)
    use source <- decode.field(1, decode.string)
    use skill_id <- decode.field(2, decode.optional(decode.string))
    decode.success(ListThreadSkillsRow(name:, source:, skill_id:))
  }

  "-- All frozen skill bindings for one thread, ordered by frozen name.
select
  name,
  source,
  skill_id
from thread_skill
where thread_id = $1
order by name asc
"
  |> pog.query
  |> pog.parameter(pog.text(thread_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_timezone_names` query
/// defined in `./src/nexus/store/sql/list_timezone_names.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListTimezoneNamesRow {
  ListTimezoneNamesRow(name: Option(String))
}

/// Valid IANA timezone names known to Postgres (cached by schedule_registry at boot).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_timezone_names(
  db: pog.Connection,
) -> Result(pog.Returned(ListTimezoneNamesRow), pog.QueryError) {
  let decoder = {
    use name <- decode.field(0, decode.optional(decode.string))
    decode.success(ListTimezoneNamesRow(name:))
  }

  "-- Valid IANA timezone names known to Postgres (cached by schedule_registry at boot).
select name
from pg_timezone_names
order by name
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `load_compactions` query
/// defined in `./src/nexus/store/sql/load_compactions.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type LoadCompactionsRow {
  LoadCompactionsRow(
    id: Int,
    cutoff_index: Int,
    summary: String,
    roster_snapshot: Option(String),
    focus: Option(String),
    trigger_kind: String,
    before_tokens: Option(Int),
    after_tokens: Option(Int),
    created_s: Int,
  )
}

/// All compaction checkpoints for one thread in chronological order (oldest
/// first, by insertion id) so hydration replays them through
/// `transcript.apply_compaction` in exact order.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn load_compactions(
  db: pog.Connection,
  thread_id: String,
) -> Result(pog.Returned(LoadCompactionsRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.int)
    use cutoff_index <- decode.field(1, decode.int)
    use summary <- decode.field(2, decode.string)
    use roster_snapshot <- decode.field(3, decode.optional(decode.string))
    use focus <- decode.field(4, decode.optional(decode.string))
    use trigger_kind <- decode.field(5, decode.string)
    use before_tokens <- decode.field(6, decode.optional(decode.int))
    use after_tokens <- decode.field(7, decode.optional(decode.int))
    use created_s <- decode.field(8, decode.int)
    decode.success(LoadCompactionsRow(
      id:,
      cutoff_index:,
      summary:,
      roster_snapshot:,
      focus:,
      trigger_kind:,
      before_tokens:,
      after_tokens:,
      created_s:,
    ))
  }

  "-- All compaction checkpoints for one thread in chronological order (oldest
-- first, by insertion id) so hydration replays them through
-- `transcript.apply_compaction` in exact order.
select
  id,
  cutoff_index,
  summary,
  roster_snapshot,
  focus,
  trigger_kind,
  before_tokens,
  after_tokens,
  extract(epoch from created_at)::int8 as created_s
from thread_compaction
where thread_id = $1
order by id asc
"
  |> pog.query
  |> pog.parameter(pog.text(thread_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `load_messages` query
/// defined in `./src/nexus/store/sql/load_messages.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type LoadMessagesRow {
  LoadMessagesRow(
    seq: Int,
    role: String,
    content: String,
    tool_call_id: Option(String),
    tool_name: Option(String),
    tool_args: Option(String),
    tool_ok: Option(Bool),
    reasoning: Option(String),
    created_s: Int,
    author: Option(String),
    hop_depth: Int,
    message_count: Int,
  )
}

/// One thread's messages in append-only order, with the thread's
/// denormalized message_count (the authoritative persisted transcript
/// length, including the system prompt — a multi-call assistant message is
/// one message but several rows, so rows alone would undercount).
/// created_at is the display-only wall-clock stamp (NULL for unstamped
/// rows: a multi-call assistant message's continuation rows carry no
/// stamp of their own — the stamp rides the message's first row).
/// author/hop_depth are the display-only provenance columns (bots P3b):
/// author is a plain nullable column (wire nullability is visible for
/// plain references, unlike expressions), hop_depth is NOT NULL DEFAULT
/// 0 so human rows read as 0 without a sentinel.
/// It reads through the 0 sentinel (0 = unstamped) rather than relying on
/// NULL: Postgres reports expression results as NOT NULL in the wire
/// protocol's row description, so squirrel would generate a non-optional
/// decoder for a bare extract(...) and crash on NULL rows — the same
/// sentinel workaround as the '' text sentinel (insert_provider.sql).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn load_messages(
  db: pog.Connection,
  m_thread_id: String,
) -> Result(pog.Returned(LoadMessagesRow), pog.QueryError) {
  let decoder = {
    use seq <- decode.field(0, decode.int)
    use role <- decode.field(1, decode.string)
    use content <- decode.field(2, decode.string)
    use tool_call_id <- decode.field(3, decode.optional(decode.string))
    use tool_name <- decode.field(4, decode.optional(decode.string))
    use tool_args <- decode.field(5, decode.optional(decode.string))
    use tool_ok <- decode.field(6, decode.optional(decode.bool))
    use reasoning <- decode.field(7, decode.optional(decode.string))
    use created_s <- decode.field(8, decode.int)
    use author <- decode.field(9, decode.optional(decode.string))
    use hop_depth <- decode.field(10, decode.int)
    use message_count <- decode.field(11, decode.int)
    decode.success(LoadMessagesRow(
      seq:,
      role:,
      content:,
      tool_call_id:,
      tool_name:,
      tool_args:,
      tool_ok:,
      reasoning:,
      created_s:,
      author:,
      hop_depth:,
      message_count:,
    ))
  }

  "-- One thread's messages in append-only order, with the thread's
-- denormalized message_count (the authoritative persisted transcript
-- length, including the system prompt — a multi-call assistant message is
-- one message but several rows, so rows alone would undercount).
-- created_at is the display-only wall-clock stamp (NULL for unstamped
-- rows: a multi-call assistant message's continuation rows carry no
-- stamp of their own — the stamp rides the message's first row).
-- author/hop_depth are the display-only provenance columns (bots P3b):
-- author is a plain nullable column (wire nullability is visible for
-- plain references, unlike expressions), hop_depth is NOT NULL DEFAULT
-- 0 so human rows read as 0 without a sentinel.
-- It reads through the 0 sentinel (0 = unstamped) rather than relying on
-- NULL: Postgres reports expression results as NOT NULL in the wire
-- protocol's row description, so squirrel would generate a non-optional
-- decoder for a bare extract(...) and crash on NULL rows — the same
-- sentinel workaround as the '' text sentinel (insert_provider.sql).
select m.seq, m.role, m.content, m.tool_call_id, m.tool_name, m.tool_args, m.tool_ok, m.reasoning, coalesce(extract(epoch from m.created_at)::int8, 0) as created_s, m.author, m.hop_depth, s.message_count
from thread_message m
join thread s on s.id = m.thread_id
where m.thread_id = $1
order by m.seq
"
  |> pog.query
  |> pog.parameter(pog.text(m_thread_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `lock_live_project` query
/// defined in `./src/nexus/store/sql/lock_live_project.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type LockLiveProjectRow {
  LockLiveProjectRow(slug: String)
}

/// Lock a live (non-deleted) project row FOR UPDATE inside a delete transaction,
/// serializing against concurrent schedule/thread inserts (FOR SHARE).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn lock_live_project(
  db: pog.Connection,
  slug: String,
) -> Result(pog.Returned(LockLiveProjectRow), pog.QueryError) {
  let decoder = {
    use slug <- decode.field(0, decode.string)
    decode.success(LockLiveProjectRow(slug:))
  }

  "-- Lock a live (non-deleted) project row FOR UPDATE inside a delete transaction,
-- serializing against concurrent schedule/thread inserts (FOR SHARE).
select slug
from project
where slug = $1
  and deleted_at is null
for update
"
  |> pog.query
  |> pog.parameter(pog.text(slug))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `prune_never_used` query
/// defined in `./src/nexus/store/sql/prune_never_used.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type PruneNeverUsedRow {
  PruneNeverUsedRow(id: String)
}

/// Delete locked never-used candidate thread ids inside the boot-prune
/// transaction, after their workspaces have been tombstoned.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn prune_never_used(
  db: pog.Connection,
  arg_1: List(String),
) -> Result(pog.Returned(PruneNeverUsedRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(PruneNeverUsedRow(id:))
  }

  "-- Delete locked never-used candidate thread ids inside the boot-prune
-- transaction, after their workspaces have been tombstoned.
delete from thread
where id = any($1::text[])
returning id
"
  |> pog.query
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `reconcile_stale_schedule_runs` query
/// defined in `./src/nexus/store/sql/reconcile_stale_schedule_runs.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ReconcileStaleScheduleRunsRow {
  ReconcileStaleScheduleRunsRow(id: String, schedule_id: String)
}

/// Boot reconciliation step 1: mark every stale 'running' row as failed.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn reconcile_stale_schedule_runs(
  db: pog.Connection,
  arg_1: Int,
) -> Result(pog.Returned(ReconcileStaleScheduleRunsRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use schedule_id <- decode.field(1, decode.string)
    decode.success(ReconcileStaleScheduleRunsRow(id:, schedule_id:))
  }

  "-- Boot reconciliation step 1: mark every stale 'running' row as failed.
update schedule_run
set
  status = 'failed',
  finished_at = to_timestamp($1::bigint),
  error = 'interrupted by server restart'
where status = 'running'
returning id, schedule_id
"
  |> pog.query
  |> pog.parameter(pog.int(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `select_never_used_threads` query
/// defined in `./src/nexus/store/sql/select_never_used_threads.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type SelectNeverUsedThreadsRow {
  SelectNeverUsedThreadsRow(id: String)
}

/// Select never-used threads older than the 15-minute grace window for boot
/// pruning, locking matching rows for update inside the caller's transaction.
/// Parents with channel children are excluded so CASCADE cannot take a
/// child's committed history.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn select_never_used_threads(
  db: pog.Connection,
) -> Result(pog.Returned(SelectNeverUsedThreadsRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(SelectNeverUsedThreadsRow(id:))
  }

  "-- Select never-used threads older than the 15-minute grace window for boot
-- pruning, locking matching rows for update inside the caller's transaction.
-- Parents with channel children are excluded so CASCADE cannot take a
-- child's committed history.
select id
from thread
where (message_count <= 1 or (workspace_root is not null and message_count <= 2))
  and title_source = 'auto'
  and pinned = false
  and schedule_id is null
  and last_active_at < now() - interval '15 minutes'
  and not exists (
    select 1 from thread c where c.parent_thread_id = thread.id
  )
order by id
for update
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `select_thread_subtree` query
/// defined in `./src/nexus/store/sql/select_thread_subtree.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type SelectThreadSubtreeRow {
  SelectThreadSubtreeRow(id: String)
}

/// Return a thread and all of its cascaded channel descendants, ordered by id.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn select_thread_subtree(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(SelectThreadSubtreeRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(SelectThreadSubtreeRow(id:))
  }

  "-- Return a thread and all of its cascaded channel descendants, ordered by id.
with recursive subtree as (
  select id
  from thread
  where id = $1
  union all
  select child.id
  from thread child
  join subtree s on child.parent_thread_id = s.id
)
select id
from subtree
order by id
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Persist the latest context token count (measured or estimated) for a
/// thread so the UI usage pill seeds immediately after restart/hydration.
/// Display/budget metadata only — never enters request bytes.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn set_last_context_tokens(
  db: pog.Connection,
  arg_1: Int,
  id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Persist the latest context token count (measured or estimated) for a
-- thread so the UI usage pill seeds immediately after restart/hydration.
-- Display/budget metadata only — never enters request bytes.
update thread
set last_context_tokens = $1::int
where id = $2
"
  |> pog.query
  |> pog.parameter(pog.int(arg_1))
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `set_pinned` query
/// defined in `./src/nexus/store/sql/set_pinned.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn set_pinned(
  db: pog.Connection,
  pinned: Bool,
  id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "update thread set pinned = $1
where id = $2
"
  |> pog.query
  |> pog.parameter(pog.bool(pinned))
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// The manual tags save (utility-tags plan §3.5): the user's exact set
/// becomes the display set AND the manual set, and the row's auto path
/// closes — one statement, so the freeze itself is atomic (all three
/// fields or nothing; the tags_source flip is what auto_meta_upgrade's
/// guard reads).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn set_tags(
  db: pog.Connection,
  arg_1: List(String),
  id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- The manual tags save (utility-tags plan §3.5): the user's exact set
-- becomes the display set AND the manual set, and the row's auto path
-- closes — one statement, so the freeze itself is atomic (all three
-- fields or nothing; the tags_source flip is what auto_meta_upgrade's
-- guard reads).
update thread set tags = $1, tags_manual = $1, tags_source = 'manual'
where id = $2
"
  |> pog.query
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_1))
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Runs the `set_title` query
/// defined in `./src/nexus/store/sql/set_title.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn set_title(
  db: pog.Connection,
  arg_1: String,
  id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "update thread set title = $1, title_source = 'manual'
where id = $2
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `tombstone_bot_workspaces` query
/// defined in `./src/nexus/store/sql/tombstone_bot_workspaces.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type TombstoneBotWorkspacesRow {
  TombstoneBotWorkspacesRow(id: String, root: String, rel_path: String)
}

/// Tombstone any live shared bot workspace owned by this bot that no thread
/// currently references, clearing bot_id = NULL so the subsequent DELETE FROM
/// bot triggers no overlapping ON DELETE SET NULL update. Bot workspaces
/// still referenced by any thread remain live so deleting the bot clears
/// bot_id and lets the last referencing thread's delete tombstone them.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn tombstone_bot_workspaces(
  db: pog.Connection,
  w_bot_id: String,
) -> Result(pog.Returned(TombstoneBotWorkspacesRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use root <- decode.field(1, decode.string)
    use rel_path <- decode.field(2, decode.string)
    decode.success(TombstoneBotWorkspacesRow(id:, root:, rel_path:))
  }

  "-- Tombstone any live shared bot workspace owned by this bot that no thread
-- currently references, clearing bot_id = NULL so the subsequent DELETE FROM
-- bot triggers no overlapping ON DELETE SET NULL update. Bot workspaces
-- still referenced by any thread remain live so deleting the bot clears
-- bot_id and lets the last referencing thread's delete tombstone them.
update workspace w
set deleted_at = now(),
    bot_id = null
where w.kind = 'bot'
  and w.bot_id = $1
  and w.deleted_at is null
  and not exists (
    select 1 from thread t
    where t.workspace_id = w.id
  )
returning w.id, w.root, w.rel_path
"
  |> pog.query
  |> pog.parameter(pog.text(w_bot_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `tombstone_project_workspace` query
/// defined in `./src/nexus/store/sql/tombstone_project_workspace.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type TombstoneProjectWorkspaceRow {
  TombstoneProjectWorkspaceRow(id: String, root: String, rel_path: String)
}

/// Tombstone the live shared workspace row for a deleted project, clearing
/// project_slug = NULL and returning its path metadata for guarded disk GC.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn tombstone_project_workspace(
  db: pog.Connection,
  project_slug: String,
) -> Result(pog.Returned(TombstoneProjectWorkspaceRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use root <- decode.field(1, decode.string)
    use rel_path <- decode.field(2, decode.string)
    decode.success(TombstoneProjectWorkspaceRow(id:, root:, rel_path:))
  }

  "-- Tombstone the live shared workspace row for a deleted project, clearing
-- project_slug = NULL and returning its path metadata for guarded disk GC.
update workspace
set
  deleted_at = now(),
  project_slug = null
where kind = 'project'
  and project_slug = $1
  and deleted_at is null
returning id, root, rel_path
"
  |> pog.query
  |> pog.parameter(pog.text(project_slug))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `tombstone_workspaces_for_threads` query
/// defined in `./src/nexus/store/sql/tombstone_workspaces_for_threads.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type TombstoneWorkspacesForThreadsRow {
  TombstoneWorkspacesForThreadsRow(id: String, root: String, rel_path: String)
}

/// Tombstone every owned workspace ('thread', 'tmp', 'skill') belonging to the
/// given thread ids, plus any orphaned ('bot', bot_id IS NULL) workspace whose
/// only remaining referencing threads are in the same set. Clears
/// thread_id = NULL on owned rows so a subsequent DELETE FROM thread triggers
/// no overlapping ON DELETE SET NULL update on those rows.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn tombstone_workspaces_for_threads(
  db: pog.Connection,
  arg_1: List(String),
) -> Result(pog.Returned(TombstoneWorkspacesForThreadsRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    use root <- decode.field(1, decode.string)
    use rel_path <- decode.field(2, decode.string)
    decode.success(TombstoneWorkspacesForThreadsRow(id:, root:, rel_path:))
  }

  "-- Tombstone every owned workspace ('thread', 'tmp', 'skill') belonging to the
-- given thread ids, plus any orphaned ('bot', bot_id IS NULL) workspace whose
-- only remaining referencing threads are in the same set. Clears
-- thread_id = NULL on owned rows so a subsequent DELETE FROM thread triggers
-- no overlapping ON DELETE SET NULL update on those rows.
update workspace w
set deleted_at = now(),
    thread_id = case when w.kind in ('thread', 'tmp', 'skill') then null else w.thread_id end
where w.deleted_at is null
  and (
    (
      w.kind in ('thread', 'tmp', 'skill')
      and (
        w.thread_id = any($1::text[])
        or w.id in (
          select workspace_id from thread where id = any($1::text[]) and workspace_id is not null
        )
        or w.id in (
          select tmp_workspace_id from thread where id = any($1::text[]) and tmp_workspace_id is not null
        )
      )
    )
    or (
      w.kind = 'bot'
      and w.bot_id is null
      and w.id in (
        select workspace_id from thread where id = any($1::text[]) and workspace_id is not null
      )
      and not exists (
        select 1 from thread t
        where t.workspace_id = w.id
          and not (t.id = any($1::text[]))
      )
    )
  )
returning w.id, w.root, w.rel_path
"
  |> pog.query
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Update a session's last_seen_at timestamp (throttled by caller).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn touch_account_session(
  db: pog.Connection,
  id: String,
  arg_2: Float,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Update a session's last_seen_at timestamp (throttled by caller).
update account_session
set last_seen_at = to_timestamp($2)
where id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.float(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Record API key usage (throttled by caller to avoid per-request writes).
/// `greatest` prevents an out-of-order older request from moving `last_used_at` backwards.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn touch_api_key(
  db: pog.Connection,
  id: String,
  arg_2: Float,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Record API key usage (throttled by caller to avoid per-request writes).
-- `greatest` prevents an out-of-order older request from moving `last_used_at` backwards.
update api_key
set last_used_at = greatest(last_used_at, to_timestamp($2))
where id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.float(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Bump a node's last-seen stamp on an authenticated connect.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn touch_node(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Bump a node's last-seen stamp on an authenticated connect.
update node set last_seen_at = now() where id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Record a successful exchange under this grant (best-effort at the
/// route, like touch_node): diagnostics for the info pane — how many
/// TUIs paired, when last. use_count is server-side increment, so two
/// concurrent exchanges cannot lose a count.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn touch_node_grant(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Record a successful exchange under this grant (best-effort at the
-- route, like touch_node): diagnostics for the info pane — how many
-- TUIs paired, when last. use_count is server-side increment, so two
-- concurrent exchanges cannot lose a count.
update node_grant
set use_count = use_count + 1, last_used_at = now()
where id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `tz_local_parts` query
/// defined in `./src/nexus/store/sql/tz_local_parts.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type TzLocalPartsRow {
  TzLocalPartsRow(
    year: Int,
    month: Int,
    day: Int,
    hour: Int,
    minute: Int,
    dow: Int,
  )
}

/// Decompose a UTC epoch second into wall-clock local date/time parts in an IANA timezone.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn tz_local_parts(
  db: pog.Connection,
  arg_1: Int,
  arg_2: String,
) -> Result(pog.Returned(TzLocalPartsRow), pog.QueryError) {
  let decoder = {
    use year <- decode.field(0, decode.int)
    use month <- decode.field(1, decode.int)
    use day <- decode.field(2, decode.int)
    use hour <- decode.field(3, decode.int)
    use minute <- decode.field(4, decode.int)
    use dow <- decode.field(5, decode.int)
    decode.success(TzLocalPartsRow(year:, month:, day:, hour:, minute:, dow:))
  }

  "-- Decompose a UTC epoch second into wall-clock local date/time parts in an IANA timezone.
select
  extract(year from local_ts)::int4 as year,
  extract(month from local_ts)::int4 as month,
  extract(day from local_ts)::int4 as day,
  extract(hour from local_ts)::int4 as hour,
  extract(minute from local_ts)::int4 as minute,
  extract(dow from local_ts)::int4 as dow
from (
  select (to_timestamp($1::bigint) at time zone $2) as local_ts
) t
"
  |> pog.query
  |> pog.parameter(pog.int(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `tz_resolve_local` query
/// defined in `./src/nexus/store/sql/tz_resolve_local.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type TzResolveLocalRow {
  TzResolveLocalRow(
    exists_locally: Bool,
    first_epoch_s: Int,
    second_epoch_s: Int,
  )
}

/// Resolve a wall-clock local (year, month, day, hour, minute) in an IANA
/// timezone into its UTC epoch second(s), detecting spring-forward gaps
/// (exists_locally = false) and fall-back folds (second_epoch_s > 0).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn tz_resolve_local(
  db: pog.Connection,
  arg_1: Int,
  arg_2: Int,
  arg_3: Int,
  arg_4: Int,
  arg_5: Int,
  arg_6: String,
) -> Result(pog.Returned(TzResolveLocalRow), pog.QueryError) {
  let decoder = {
    use exists_locally <- decode.field(0, decode.bool)
    use first_epoch_s <- decode.field(1, decode.int)
    use second_epoch_s <- decode.field(2, decode.int)
    decode.success(TzResolveLocalRow(
      exists_locally:,
      first_epoch_s:,
      second_epoch_s:,
    ))
  }

  "-- Resolve a wall-clock local (year, month, day, hour, minute) in an IANA
-- timezone into its UTC epoch second(s), detecting spring-forward gaps
-- (exists_locally = false) and fall-back folds (second_epoch_s > 0).
with target as (
  select make_timestamp($1::int, $2::int, $3::int, $4::int, $5::int, 0) as ts
),
base as (
  select
    ts,
    (ts at time zone $6) as e1
  from target
),
roundtrip as (
  select
    ts,
    e1,
    ((e1 at time zone $6) = ts) as exists_locally
  from base
),
alt as (
  select
    e2
  from roundtrip,
       unnest(array[-7200, -5400, -3600, -1800, 1800, 3600, 5400, 7200]) as delta(sec),
       lateral (select e1 + make_interval(secs => delta.sec) as e2) c
  where exists_locally
    and (e2 at time zone $6) = ts
  limit 1
)
select
  r.exists_locally,
  case
    when not r.exists_locally then 0::int8
    when a.e2 is not null then extract(epoch from least(r.e1, a.e2))::int8
    else extract(epoch from r.e1)::int8
  end as first_epoch_s,
  case
    when not r.exists_locally or a.e2 is null then 0::int8
    else extract(epoch from greatest(r.e1, a.e2))::int8
  end as second_epoch_s
from roundtrip r
left join alt a on true
"
  |> pog.query
  |> pog.parameter(pog.int(arg_1))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.parameter(pog.int(arg_5))
  |> pog.parameter(pog.text(arg_6))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Unarchive ONE thread and its channel subtree (bot-channels plan,
/// #123) — the symmetric twin of archive.sql: restoring a parent restores
/// everything that cascade-archived with it (unambiguous today because
/// channels have no individual archive affordance). ONE idempotent
/// recursive statement, the same authority rule as archive.sql.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn unarchive(
  db: pog.Connection,
  id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Unarchive ONE thread and its channel subtree (bot-channels plan,
-- #123) — the symmetric twin of archive.sql: restoring a parent restores
-- everything that cascade-archived with it (unambiguous today because
-- channels have no individual archive affordance). ONE idempotent
-- recursive statement, the same authority rule as archive.sql.
with recursive tree as (
  select id from thread where id = $1
  union all
  select t.id from thread t join tree on t.parent_thread_id = tree.id
)
update thread set archived_at = null
where id in (select id from tree)
  and not read_only
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `unarchive_project` query
/// defined in `./src/nexus/store/sql/unarchive_project.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type UnarchiveProjectRow {
  UnarchiveProjectRow(slug: String)
}

/// Restore an archived non-deleted project back to active status.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn unarchive_project(
  db: pog.Connection,
  slug: String,
  arg_2: Float,
) -> Result(pog.Returned(UnarchiveProjectRow), pog.QueryError) {
  let decoder = {
    use slug <- decode.field(0, decode.string)
    decode.success(UnarchiveProjectRow(slug:))
  }

  "-- Restore an archived non-deleted project back to active status.
update project
set
  archived_at = null,
  updated_at = to_timestamp($2)
where slug = $1
  and deleted_at is null
returning slug
"
  |> pog.query
  |> pog.parameter(pog.text(slug))
  |> pog.parameter(pog.float(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `update_account_password` query
/// defined in `./src/nexus/store/sql/update_account_password.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type UpdateAccountPasswordRow {
  UpdateAccountPasswordRow(id: String)
}

/// Update an account's password hash.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn update_account_password(
  db: pog.Connection,
  id: String,
  arg_2: String,
  arg_3: Float,
) -> Result(pog.Returned(UpdateAccountPasswordRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(UpdateAccountPasswordRow(id:))
  }

  "-- Update an account's password hash.
update account
set password_hash = $2, updated_at = to_timestamp($3)
where id = $1
returning id
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.float(arg_3))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `update_account_role` query
/// defined in `./src/nexus/store/sql/update_account_role.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type UpdateAccountRoleRow {
  UpdateAccountRoleRow(id: String)
}

/// Update an account's role, refusing to demote the last active admin.
/// Must run inside a transaction that acquired advisory lock 783910422 in an
/// earlier statement so this statement sees a fresh post-lock snapshot.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn update_account_role(
  db: pog.Connection,
  account_id: String,
  arg_2: String,
  arg_3: Float,
) -> Result(pog.Returned(UpdateAccountRoleRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(UpdateAccountRoleRow(id:))
  }

  "-- Update an account's role, refusing to demote the last active admin.
-- Must run inside a transaction that acquired advisory lock 783910422 in an
-- earlier statement so this statement sees a fresh post-lock snapshot.
update account
set role = $2, updated_at = to_timestamp($3)
where account.id = $1
  and (
    $2 = 'admin'
    or account.role <> 'admin'
    or account.disabled_at is not null
    or exists (
      select 1 from account other
      where other.role = 'admin'
        and other.disabled_at is null
        and other.id <> $1
    )
  )
returning account.id
"
  |> pog.query
  |> pog.parameter(pog.text(account_id))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.float(arg_3))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `update_bot` query
/// defined in `./src/nexus/store/sql/update_bot.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type UpdateBotRow {
  UpdateBotRow(id: String)
}

/// Full-metadata bot update (the registry merges the PATCH onto the row
/// first, so this is a plain replace). `system_prompt` rides the ''
/// sentinel for NULL = global default (see insert_bot.sql). `tools` rides
/// the same two-parameter scheme as the insert: $7 is the explicit list
/// ('{}' = chat-only), $8 the is-default flag (true = NULL = the current
/// default set). `allow_inbound` (bots plan P3a) is the merged row's gate.
/// `context_window` ($10): optional token budget (>= 4096); 0 sentinel
/// clears to NULL.
/// `workspace_mode` ($11), `workspace_net` ($12), `workspace_domains` ($13):
/// per-bot workspace sharing and network egress policy.
/// `mcp_servers` ($14): whole MCP server names enabled for this bot.
/// `skill_mode` ($15): 'selected' or 'all'.
/// `db_skill_ids` ($16): DB skill ids (`sk<N>`) linked in `bot_skill`.
/// `static_skills` ($17): JSON array of `{"source":"builtin"|"disk","name":"..."}`
/// linked in `bot_static_skill`.
/// `updated_at` is server-side now(), like the provider/thread metadata
/// writes.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn update_bot(
  db: pog.Connection,
  id: String,
  arg_2: String,
  arg_3: String,
  arg_4: String,
  arg_5: String,
  arg_6: String,
  arg_7: List(String),
  arg_8: Bool,
  arg_9: Bool,
  arg_10: Int,
  arg_11: String,
  arg_12: String,
  arg_13: List(String),
  arg_14: List(String),
  arg_15: String,
  arg_16: List(String),
  arg_17: Json,
) -> Result(pog.Returned(UpdateBotRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(UpdateBotRow(id:))
  }

  "-- Full-metadata bot update (the registry merges the PATCH onto the row
-- first, so this is a plain replace). `system_prompt` rides the ''
-- sentinel for NULL = global default (see insert_bot.sql). `tools` rides
-- the same two-parameter scheme as the insert: $7 is the explicit list
-- ('{}' = chat-only), $8 the is-default flag (true = NULL = the current
-- default set). `allow_inbound` (bots plan P3a) is the merged row's gate.
-- `context_window` ($10): optional token budget (>= 4096); 0 sentinel
-- clears to NULL.
-- `workspace_mode` ($11), `workspace_net` ($12), `workspace_domains` ($13):
-- per-bot workspace sharing and network egress policy.
-- `mcp_servers` ($14): whole MCP server names enabled for this bot.
-- `skill_mode` ($15): 'selected' or 'all'.
-- `db_skill_ids` ($16): DB skill ids (`sk<N>`) linked in `bot_skill`.
-- `static_skills` ($17): JSON array of `{\"source\":\"builtin\"|\"disk\",\"name\":\"...\"}`
-- linked in `bot_static_skill`.
-- `updated_at` is server-side now(), like the provider/thread metadata
-- writes.
with updated as (
  update bot set
    name = $2,
    description = $3,
    provider_id = $4,
    model = $5,
    system_prompt = nullif($6, ''),
    tools = case when $8::boolean then null else $7::text[] end,
    mcp_servers = $14::text[],
    allow_inbound = $9::boolean,
    context_window = nullif($10::int, 0),
    workspace_mode = $11,
    workspace_net = $12,
    workspace_domains = $13::text[],
    skill_mode = $15,
    updated_at = now()
  where id = $1
  returning id
),
del_db as (
  delete from bot_skill
  where bot_id in (select id from updated)
    and not (skill_id = any($16::text[]))
),
del_static as (
  delete from bot_static_skill
  where bot_id in (select id from updated)
    and (source, name) not in (
      select s.source, s.name
      from json_to_recordset($17::json) as s(source text, name text)
    )
),
ins_db as (
  insert into bot_skill (bot_id, skill_id)
  select updated.id, s.skill_id
  from updated, unnest($16::text[]) as s(skill_id)
  on conflict (bot_id, skill_id) do nothing
),
ins_static as (
  insert into bot_static_skill (bot_id, source, name)
  select updated.id, s.source, s.name
  from updated,
       json_to_recordset($17::json) as s(source text, name text)
  on conflict (bot_id, source, name) do nothing
)
select id from updated
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.text(arg_5))
  |> pog.parameter(pog.text(arg_6))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_7))
  |> pog.parameter(pog.bool(arg_8))
  |> pog.parameter(pog.bool(arg_9))
  |> pog.parameter(pog.int(arg_10))
  |> pog.parameter(pog.text(arg_11))
  |> pog.parameter(pog.text(arg_12))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_13))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_14))
  |> pog.parameter(pog.text(arg_15))
  |> pog.parameter(pog.array(fn(value) { pog.text(value) }, arg_16))
  |> pog.parameter(pog.text(json.to_string(arg_17)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `update_project` query
/// defined in `./src/nexus/store/sql/update_project.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type UpdateProjectRow {
  UpdateProjectRow(slug: String)
}

/// Update a non-deleted project's mutable display name and brief.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn update_project(
  db: pog.Connection,
  slug: String,
  arg_2: String,
  arg_3: String,
  arg_4: Float,
) -> Result(pog.Returned(UpdateProjectRow), pog.QueryError) {
  let decoder = {
    use slug <- decode.field(0, decode.string)
    decode.success(UpdateProjectRow(slug:))
  }

  "-- Update a non-deleted project's mutable display name and brief.
update project
set
  name = $2,
  brief = $3,
  updated_at = to_timestamp($4)
where slug = $1
  and deleted_at is null
returning slug
"
  |> pog.query
  |> pog.parameter(pog.text(slug))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.float(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Full-metadata provider update. `replace_key` ($4) decides the key
/// envelope's fate so a PATCH without an api_key keeps the stored
/// ciphertext instead of nulling it:
/// false → envelope and key_version untouched (key param ignored);
/// true  → envelope := nullif($5, ''::bytea) — a real value replaces
/// it, the '' sentinel goes keyless (NULL) — and key_version
/// := $6. (Sentinel for the same reason as insert_provider.)
/// updated_at is server-side now(), like the thread metadata writes.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn update_provider(
  db: pog.Connection,
  id: String,
  arg_2: String,
  arg_3: String,
  arg_4: Bool,
  arg_5: BitArray,
  arg_6: Int,
  arg_7: Bool,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Full-metadata provider update. `replace_key` ($4) decides the key
-- envelope's fate so a PATCH without an api_key keeps the stored
-- ciphertext instead of nulling it:
--   false → envelope and key_version untouched (key param ignored);
--   true  → envelope := nullif($5, ''::bytea) — a real value replaces
--           it, the '' sentinel goes keyless (NULL) — and key_version
--           := $6. (Sentinel for the same reason as insert_provider.)
-- updated_at is server-side now(), like the thread metadata writes.
update provider set
  name = $2,
  base_url = $3,
  api_key_encrypted = case when $4 then nullif($5, ''::bytea) else api_key_encrypted end,
  key_version = case when $4 then $6 else key_version end,
  enabled = $7,
  updated_at = now()
where id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.bool(arg_4))
  |> pog.parameter(pog.bytea(arg_5))
  |> pog.parameter(pog.int(arg_6))
  |> pog.parameter(pog.bool(arg_7))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `update_schedule` query
/// defined in `./src/nexus/store/sql/update_schedule.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type UpdateScheduleRow {
  UpdateScheduleRow(id: String)
}

/// Update a schedule row. When project_slug ($4) is non-empty, lock the live
/// project row FOR SHARE to serialize against concurrent project soft-delete.
/// Returns 0 rows if the schedule is missing or the project is missing/deleted.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn update_schedule(
  db: pog.Connection,
  id: String,
  arg_2: String,
  arg_3: String,
  arg_4: String,
  arg_5: String,
  arg_6: String,
  arg_7: String,
  arg_8: Int,
  arg_9: String,
  arg_10: String,
  arg_11: String,
  arg_12: Int,
  arg_13: Bool,
  arg_14: String,
  arg_15: Int,
  arg_16: Int,
  arg_17: Int,
  arg_18: Int,
) -> Result(pog.Returned(UpdateScheduleRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(UpdateScheduleRow(id:))
  }

  "-- Update a schedule row. When project_slug ($4) is non-empty, lock the live
-- project row FOR SHARE to serialize against concurrent project soft-delete.
-- Returns 0 rows if the schedule is missing or the project is missing/deleted.
with live_project as (
  select slug
  from project
  where slug = nullif($4, '')
    and deleted_at is null
  for share
)
update schedule
set
  name = $2,
  bot_id = $3,
  project_slug = nullif($4, ''),
  prompt = $5,
  trigger_kind = $6,
  cron_expr = nullif($7, ''),
  run_at = to_timestamp(nullif($8::bigint, 0)),
  timezone = $9,
  thread_mode = $10,
  persistent_thread_id = nullif($11, ''),
  auto_archive_after_runs = nullif($12::int, 0),
  enabled = $13,
  disabled_reason = nullif($14, ''),
  consecutive_failures = $15,
  next_run_at = to_timestamp(nullif($16::bigint, 0)),
  last_run_at = to_timestamp(nullif($17::bigint, 0)),
  updated_at = to_timestamp($18::bigint)
where id = $1
  and ($4 = '' or exists (select 1 from live_project))
returning id
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.text(arg_5))
  |> pog.parameter(pog.text(arg_6))
  |> pog.parameter(pog.text(arg_7))
  |> pog.parameter(pog.int(arg_8))
  |> pog.parameter(pog.text(arg_9))
  |> pog.parameter(pog.text(arg_10))
  |> pog.parameter(pog.text(arg_11))
  |> pog.parameter(pog.int(arg_12))
  |> pog.parameter(pog.bool(arg_13))
  |> pog.parameter(pog.text(arg_14))
  |> pog.parameter(pog.int(arg_15))
  |> pog.parameter(pog.int(arg_16))
  |> pog.parameter(pog.int(arg_17))
  |> pog.parameter(pog.int(arg_18))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Update schedule failure counter, last_run_at, and optional auto-pause state after run completion.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn update_schedule_after_run(
  db: pog.Connection,
  id: String,
  arg_2: Int,
  arg_3: Int,
  arg_4: Bool,
  arg_5: String,
  arg_6: Int,
  arg_7: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Update schedule failure counter, last_run_at, and optional auto-pause state after run completion.
update schedule
set
  consecutive_failures = $2,
  last_run_at = coalesce(to_timestamp(nullif($3::bigint, 0)), last_run_at),
  enabled = $4,
  disabled_reason = nullif($5, ''),
  next_run_at = to_timestamp(nullif($6::bigint, 0)),
  updated_at = to_timestamp($7::bigint)
where id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.parameter(pog.bool(arg_4))
  |> pog.parameter(pog.text(arg_5))
  |> pog.parameter(pog.int(arg_6))
  |> pog.parameter(pog.int(arg_7))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Update schedule timing/enabled state after a tick advance, skip, or missed one-shot.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn update_schedule_after_tick(
  db: pog.Connection,
  id: String,
  arg_2: Int,
  arg_3: Bool,
  arg_4: String,
  arg_5: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Update schedule timing/enabled state after a tick advance, skip, or missed one-shot.
update schedule
set
  next_run_at = to_timestamp(nullif($2::bigint, 0)),
  enabled = $3,
  disabled_reason = nullif($4, ''),
  updated_at = to_timestamp($5::bigint)
where id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.bool(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.int(arg_5))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Rebind a persistent schedule's thread pointer.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn update_schedule_persistent_thread(
  db: pog.Connection,
  id: String,
  arg_2: String,
  arg_3: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Rebind a persistent schedule's thread pointer.
update schedule
set
  persistent_thread_id = nullif($2, ''),
  updated_at = to_timestamp($3::bigint)
where id = $1
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Attach a created/resolved thread_id to an active schedule_run row.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn update_schedule_run_thread(
  db: pog.Connection,
  id: String,
  thread_id: String,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Attach a created/resolved thread_id to an active schedule_run row.
update schedule_run
set thread_id = $2
where id = $1
  and status = 'running'
  and thread_id is null
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.text(thread_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `update_skill` query
/// defined in `./src/nexus/store/sql/update_skill.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type UpdateSkillRow {
  UpdateSkillRow(id: String)
}

/// Full-metadata skill update (the registry merges the PATCH first).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn update_skill(
  db: pog.Connection,
  id: String,
  arg_2: String,
  arg_3: String,
  arg_4: String,
) -> Result(pog.Returned(UpdateSkillRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, decode.string)
    decode.success(UpdateSkillRow(id:))
  }

  "-- Full-metadata skill update (the registry merges the PATCH first).
update skill set
  name = $2,
  description = $3,
  body = $4,
  updated_at = now()
where id = $1
returning id
"
  |> pog.query
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Insert or update an MCP server configuration row.
/// Nullable columns use empty sentinels (`''` for text, `''::bytea` for bytea,
/// `0` for int) because squirrel parameters cannot be nullable (same pattern
/// as upsert_plugin.sql).
/// `created_at` is set on insert and preserved on conflict; `updated_at` is
/// server-side now() on update.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn upsert_mcp_server(
  db: pog.Connection,
  arg_1: String,
  arg_2: Bool,
  arg_3: String,
  arg_4: String,
  arg_5: String,
  arg_6: String,
  arg_7: BitArray,
  arg_8: String,
  arg_9: BitArray,
  arg_10: Int,
  arg_11: Int,
  arg_12: Float,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Insert or update an MCP server configuration row.
-- Nullable columns use empty sentinels (`''` for text, `''::bytea` for bytea,
-- `0` for int) because squirrel parameters cannot be nullable (same pattern
-- as upsert_plugin.sql).
-- `created_at` is set on insert and preserved on conflict; `updated_at` is
-- server-side now() on update.
insert into mcp_server (
  name,
  enabled,
  transport,
  auth_mode,
  command,
  args_json,
  env_encrypted,
  url,
  headers_encrypted,
  timeout_ms,
  key_version,
  created_at,
  updated_at
)
values (
  $1,
  $2,
  $3,
  $4,
  nullif($5, ''),
  $6,
  nullif($7, ''::bytea),
  nullif($8, ''),
  nullif($9, ''::bytea),
  nullif($10, 0),
  $11,
  to_timestamp($12),
  to_timestamp($12)
)
on conflict (name) do update set
  enabled = excluded.enabled,
  transport = excluded.transport,
  auth_mode = excluded.auth_mode,
  command = excluded.command,
  args_json = excluded.args_json,
  env_encrypted = excluded.env_encrypted,
  url = excluded.url,
  headers_encrypted = excluded.headers_encrypted,
  timeout_ms = excluded.timeout_ms,
  key_version = excluded.key_version,
  updated_at = now()
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.bool(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.text(arg_5))
  |> pog.parameter(pog.text(arg_6))
  |> pog.parameter(pog.bytea(arg_7))
  |> pog.parameter(pog.text(arg_8))
  |> pog.parameter(pog.bytea(arg_9))
  |> pog.parameter(pog.int(arg_10))
  |> pog.parameter(pog.int(arg_11))
  |> pog.parameter(pog.float(arg_12))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Insert or update an MCP server's OAuth 2.1 metadata and encrypted secrets.
/// Nullable columns use empty sentinels (`''` for text, `''::bytea` for bytea,
/// `0::bigint` for epoch seconds) because squirrel parameters cannot be
/// nullable (same pattern as upsert_mcp_server.sql / insert_api_key.sql).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn upsert_mcp_server_oauth(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: String,
  arg_5: String,
  arg_6: BitArray,
  arg_7: Int,
  arg_8: Int,
  arg_9: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Insert or update an MCP server's OAuth 2.1 metadata and encrypted secrets.
-- Nullable columns use empty sentinels (`''` for text, `''::bytea` for bytea,
-- `0::bigint` for epoch seconds) because squirrel parameters cannot be
-- nullable (same pattern as upsert_mcp_server.sql / insert_api_key.sql).
insert into mcp_server_oauth (
  mcp_server_name,
  client_id,
  authorization_endpoint,
  token_endpoint,
  scopes,
  secrets_encrypted,
  token_expires_at,
  key_version,
  updated_at
)
values (
  $1,
  nullif($2, ''),
  nullif($3, ''),
  nullif($4, ''),
  $5,
  nullif($6, ''::bytea),
  to_timestamp(nullif($7, 0::bigint)),
  $8,
  to_timestamp($9::bigint)
)
on conflict (mcp_server_name) do update set
  client_id = excluded.client_id,
  authorization_endpoint = excluded.authorization_endpoint,
  token_endpoint = excluded.token_endpoint,
  scopes = excluded.scopes,
  secrets_encrypted = excluded.secrets_encrypted,
  token_expires_at = excluded.token_expires_at,
  key_version = excluded.key_version,
  updated_at = excluded.updated_at
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.text(arg_5))
  |> pog.parameter(pog.bytea(arg_6))
  |> pog.parameter(pog.int(arg_7))
  |> pog.parameter(pog.int(arg_8))
  |> pog.parameter(pog.int(arg_9))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Insert or update a plugin's configuration row.
/// `secrets_encrypted` uses the '' bytea sentinel to write NULL (squirrel
/// parameters cannot be nullable — same pattern as insert_provider.sql).
/// `created_at` is set on insert and preserved on conflict; `updated_at` is
/// server-side now() on update.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn upsert_plugin(
  db: pog.Connection,
  arg_1: String,
  arg_2: Bool,
  arg_3: String,
  arg_4: BitArray,
  arg_5: Int,
  arg_6: Float,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Insert or update a plugin's configuration row.
-- `secrets_encrypted` uses the '' bytea sentinel to write NULL (squirrel
-- parameters cannot be nullable — same pattern as insert_provider.sql).
-- `created_at` is set on insert and preserved on conflict; `updated_at` is
-- server-side now() on update.
insert into plugin (
  name,
  enabled,
  settings_json,
  secrets_encrypted,
  key_version,
  created_at,
  updated_at
)
values (
  $1,
  $2,
  $3,
  nullif($4, ''::bytea),
  $5,
  to_timestamp($6),
  to_timestamp($6)
)
on conflict (name) do update set
  enabled = excluded.enabled,
  settings_json = excluded.settings_json,
  secrets_encrypted = excluded.secrets_encrypted,
  key_version = excluded.key_version,
  updated_at = now()
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.bool(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.bytea(arg_4))
  |> pog.parameter(pog.int(arg_5))
  |> pog.parameter(pog.float(arg_6))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Insert or replace one bundled resource file for a Postgres-backed skill.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn upsert_skill_file(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: Bool,
  arg_5: Float,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Insert or replace one bundled resource file for a Postgres-backed skill.
insert into skill_file (skill_id, path, content, executable, updated_at)
values ($1, $2, $3, $4, to_timestamp($5))
on conflict (skill_id, path) do update set
  content    = excluded.content,
  executable = excluded.executable,
  updated_at = excluded.updated_at
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.bool(arg_4))
  |> pog.parameter(pog.float(arg_5))
  |> pog.returning(decoder)
  |> pog.execute(db)
}
