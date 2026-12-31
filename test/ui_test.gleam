//// Offline tests for the M3 Lustre server-component UI: init/update
//// behaviour (selection, token assembly, turn terminal states, reconnect)
//// and view rendering (element/text APIs only, no innerHTML).

import gleam/dict
import gleam/dynamic
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/factory_supervisor
import gleam/string
import gleeunit/should
import lustre
import lustre/effect
import lustre/element
import lustre/server_component
import nexus/auth
import nexus/bot
import nexus/bot_registry
import nexus/config
import nexus/llm/openai
import nexus/llm/provider
import nexus/llm/provider_registry
import nexus/node
import nexus/project
import nexus/project_registry
import nexus/skill
import nexus/skill_registry
import nexus/store
import nexus/support/log
import nexus/support/timing
import nexus/thread
import nexus/thread/loop
import nexus/thread/thread_registry
import nexus/thread/transcript
import nexus/tools
import nexus/tools/mcp_registry
import nexus/tools/plugin_registry
import nexus/tools/tool_provider
import nexus/ui
import nexus/ui/page
import nexus/ui/runtime as ui_runtime
import nexus/ui/settings as ui_settings
import nexus/ui/settings_schedules
import nexus/workspace
import store_mock

fn stub_plugins() -> process.Subject(plugin_registry.Msg) {
  let assert Ok(started) =
    actor.new(Nil)
    |> actor.on_message(fn(state, msg) {
      case msg {
        plugin_registry.List(reply) -> process.send(reply, [])
        plugin_registry.ProviderTable(reply) -> process.send(reply, dict.new())
        _ -> Nil
      }
      actor.continue(state)
    })
    |> actor.start
  started.data
}

fn stub_mcp() -> process.Subject(mcp_registry.Msg) {
  let assert Ok(started) =
    actor.new(Nil)
    |> actor.on_message(fn(state, msg) {
      case msg {
        mcp_registry.List(reply) -> process.send(reply, [])
        mcp_registry.ForeignServers(reply) -> process.send(reply, dict.new())
        _ -> Nil
      }
      actor.continue(state)
    })
    |> actor.start
  started.data
}

fn stub_projects() -> process.Subject(project_registry.Msg) {
  let assert Ok(started) =
    actor.new(Nil)
    |> actor.on_message(fn(state, msg) {
      case msg {
        project_registry.List(reply) -> process.send(reply, Ok([]))
        project_registry.Get(_, reply) ->
          process.send(reply, Error(project_registry.Unknown))
        _ -> Nil
      }
      actor.continue(state)
    })
    |> actor.start
  started.data
}

fn stub_skills() -> process.Subject(skill_registry.Msg) {
  let assert Ok(started) =
    actor.new(Nil)
    |> actor.on_message(fn(state, msg) {
      case msg {
        skill_registry.List(reply) -> process.send(reply, Ok([]))
        skill_registry.Get(_, reply) ->
          process.send(reply, Error(skill_registry.Unknown))
        _ -> Nil
      }
      actor.continue(state)
    })
    |> actor.start
  started.data
}

fn test_admin_principal() -> auth.Principal {
  auth.Principal(
    account_id: Some("acct_test_admin"),
    username: "admin",
    role: auth.Admin,
    method: auth.SessionCookie("sess_test"),
  )
}

fn new_model() -> ui.Model {
  let #(model, _effect) =
    ui.init(ui.Flags(
      principal: test_admin_principal(),
      registry: process.new_subject(),
      providers: process.new_subject(),
      bots: process.new_subject(),
      plugins: process.new_subject(),
      mcp: process.new_subject(),
      projects: process.new_subject(),
      skills: process.new_subject(),
      schedules: None,
      default_timezone: "UTC",
      models_timeout_ms: 60_000,
      thread: None,
      settings_tab: None,
      store: store_mock.seam(store_mock.start()),
      pair_base: "http://127.0.0.1:8080",
    ))
  model
}

/// A model whose connection supplied a last-selected thread (the /ws
/// route's `thread` parameter, persisted by the page shell).
fn new_model_with_thread(id: Option(String)) -> ui.Model {
  let #(model, _effect) =
    ui.init(ui.Flags(
      principal: test_admin_principal(),
      registry: process.new_subject(),
      providers: process.new_subject(),
      bots: process.new_subject(),
      plugins: process.new_subject(),
      mcp: process.new_subject(),
      projects: process.new_subject(),
      skills: process.new_subject(),
      schedules: None,
      default_timezone: "UTC",
      models_timeout_ms: 60_000,
      thread: id,
      settings_tab: None,
      store: store_mock.seam(store_mock.start()),
      pair_base: "http://127.0.0.1:8080",
    ))
  model
}

fn step(model: ui.Model, msg: ui.Msg) -> ui.Model {
  let #(next, _effect) = ui.update(model, msg)
  next
}

fn summary(id: String, streaming: Bool) -> thread.ThreadSummary {
  thread.ThreadSummary(
    id: id,
    provider_id: "p1",
    model: "smart",
    title: "",
    title_source: thread.AutoTitle,
    pinned: False,
    tags: [],
    archived: False,
    bot_id: None,
    project_slug: None,
    schedule_id: None,
    read_only: False,
    toolset: [],
    skills: [],
    message_count: 0,
    streaming: streaming,
    created_at: 0,
    last_active_at: 0,
    metrics: [],
  )
}

// ---------------------------------------------------------------------------
// init
// ---------------------------------------------------------------------------

pub fn init_starts_empty_test() {
  let model = new_model()
  model.threads |> should.equal([])
  model.provider_list |> should.equal([])
  model.selected |> should.equal(None)
  model.bubble |> should.equal(None)
  model.streaming |> should.be_false
  model.log |> should.equal([])
  model.model_label |> should.equal("")
}

// ---------------------------------------------------------------------------
// Thread list / selection
// ---------------------------------------------------------------------------

pub fn threads_auto_select_first_test() {
  let model = new_model() |> step(ui.ThreadsLoaded([summary("s-1", False)]))
  model.selected |> should.equal(Some("s-1"))
}

/// The auto-selection fires a join carrying a NEW visit generation, and
/// that generation must land on the RETURNED model: a delivery only
/// applies when the model's generation matches, so a bump that lives only
/// in the join effect leaves the model one generation behind — deaf to
/// the whole Hello + replay. That was the blank-chat-on-boot bug: the
/// top-most thread showed selected while the pane stayed empty until the
/// user switched away and back (#58 regression).
pub fn threads_loaded_auto_select_bumps_visit_test() {
  let model = new_model() |> step(ui.ThreadsLoaded([summary("s-1", False)]))
  let visit = model.visit
  // The fresh harness model sits at generation 0 (its GotEvents effect is
  // dropped), so the auto-switch must have bumped to 1 — the same value
  // the join carried.
  visit |> should.equal(1)
  // A replay delivery stamped with the join's generation APPLIES — this
  // is the assertion that failed while the bump was shadowed.
  let model = step(model, ui.ThreadScoped("s-1", visit, ui.Token("kept")))
  model.bubble |> should.equal(Some("kept"))
}

/// Archiving the OPEN thread ends the visit: the selection clears and
/// the chat pane goes blank (the row is soft-hidden, so keeping the
/// selection highlighted nothing while the pane still showed the archived
/// content — the ghost-selection bug). The refresh that the registry
/// write triggers must not auto-select a replacement, and an explicit
/// pick works normally afterwards.
pub fn archive_of_selection_clears_selection_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False), summary("s-2", False)]))
    |> step(ui.Select("s-1"))
    |> step(ui.UserEcho("hi", None, None))
    |> step(ui.Archived("s-1", True))
  model.selected |> should.equal(None)
  model.log |> should.equal([])
  model.model_label |> should.equal("no thread selected")
  // The post-write refresh (active threads available) must NOT
  // auto-select: the empty state is deliberate.
  let model =
    step(
      model,
      ui.ThreadsLoaded([summary("s-1", False), summary("s-2", False)]),
    )
  model.selected |> should.equal(None)
  // An explicit pick re-arms normal selection behaviour.
  let model = step(model, ui.Select("s-2"))
  model.selected |> should.equal(Some("s-2"))
}

/// The New button can be clicked BEFORE the first thread list arrives
/// (the sidebar renders immediately on a fresh connection). The click
/// must mark the no-selection state as deliberate, or the arriving list
/// auto-selects right over the compose-new state.
pub fn new_thread_before_first_load_suppresses_autoselect_test() {
  let model = new_model() |> step(ui.NewThreadToggled)
  model.selected |> should.equal(None)
  model.suppress_autoselect |> should.be_true
  // The first (or any later) list load must not auto-select over the
  // compose-new state.
  let model = step(model, ui.ThreadsLoaded([summary("s-1", False)]))
  model.selected |> should.equal(None)
  // A row pick recovers normally.
  let model = step(model, ui.Select("s-1"))
  model.selected |> should.equal(Some("s-1"))
}

/// Archiving a thread that is NOT the open one leaves the selection
/// alone — the pane keeps showing what the user is reading.
pub fn archive_of_other_thread_keeps_selection_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False), summary("s-2", False)]))
    |> step(ui.Select("s-1"))
    |> step(ui.Archived("s-2", True))
  model.selected |> should.equal(Some("s-1"))
  model.log |> should.equal([])
}

/// The New-thread button enters COMPOSE-NEW, the same deliberate
/// no-selection state: the open thread's view clears, and the composer
/// grows its bot picker (the bot the first send starts the thread from).
/// The state holds across refreshes until a row is picked; pressing New
/// again while already composing stays there (there is no panel to
/// close — the composer is the compose surface).
pub fn new_thread_button_clears_selection_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False)]))
    |> step(ui.Select("s-1"))
    |> step(ui.UserEcho("hi", None, None))
    |> step(ui.NewThreadToggled)
  model.selected |> should.equal(None)
  model.log |> should.equal([])
  model.model_label |> should.equal("new thread")
  // A refresh (title upgrade from any thread) keeps the state: no
  // auto-select, still composing.
  let model = step(model, ui.ThreadsLoaded([summary("s-1", False)]))
  model.selected |> should.equal(None)
  // A second press while composing stays composing.
  let again = step(model, ui.NewThreadToggled)
  again.selected |> should.equal(None)
  // A row pick recovers.
  let model = step(again, ui.Select("s-1"))
  model.selected |> should.equal(Some("s-1"))
}

pub fn threads_empty_leaves_compose_new_test() {
  let model = new_model() |> step(ui.ThreadsLoaded([]))
  // Nothing to select: the composer sits in its compose-new shape (the
  // bot picker is visible — see the view tests below).
  model.selected |> should.equal(None)
  model.suppress_autoselect |> should.be_false
}

pub fn select_resets_log_and_streams_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False), summary("s-2", False)]))
    |> step(ui.Hello("smart", empty_usage()))
    |> step(ui.UserEcho("hi", None, None))
    |> step(ui.Select("s-2"))
  model.selected |> should.equal(Some("s-2"))
  model.log |> should.equal([])
  model.bubble |> should.equal(None)
  model.streaming |> should.be_false
  model.model_label |> should.equal("")
}

/// Every fan-out delivery carries the emitting thread's id AND the
/// subscriber's visit generation (`thread.ThreadEvent`), and the update
/// applies a delivery only when BOTH match: the id drops deliveries from
/// other threads; the generation drops leftovers from an EARLIER visit
/// to the same thread (rapid A→B→A). `Leave` cannot stop broadcasts
/// already in the mailbox when it lands, so without these filters a
/// thread that kept streaming after being switched away from rendered
/// into the OTHER thread's view, and stale same-thread events
/// duplicated history on top of the second visit's replay.
pub fn events_from_other_thread_are_dropped_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False), summary("s-2", False)]))
    |> step(ui.Select("s-2"))
  let visit = model.visit

  // The selected thread's CURRENT-visit events flow normally.
  let model = step(model, ui.ThreadScoped("s-2", visit, ui.Token("kept")))
  model.bubble |> should.equal(Some("kept"))
  model.streaming |> should.be_true

  // The same payload from the thread this connection LEFT is dropped
  // whole: no bubble growth, no streaming flag, no log lines.
  let model =
    model
    |> step(ui.ThreadScoped("s-1", visit, ui.Token("dropped")))
    |> step(ui.ThreadScoped(
      "s-1",
      visit,
      ui.ToolCallAssembled("c1", "web_search", "{}", None),
    ))
    |> step(ui.ThreadScoped("s-1", visit, ui.TurnDone(None)))
  model.bubble |> should.equal(Some("kept"))
  model.log |> should.equal([])
  model.pending |> should.equal([])
  model.streaming |> should.be_true

  // So are SAME-thread deliveries from an earlier visit (the id now
  // matches; only the stale generation saves us).
  let model =
    step(model, ui.ThreadScoped("s-2", visit - 1, ui.Token("stale visit")))
  model.bubble |> should.equal(Some("kept"))
  model.streaming |> should.be_true
}

pub fn select_same_thread_is_noop_test() {
  let model = new_model() |> step(ui.Select("s-1"))
  let again = step(model, ui.Select("s-1"))
  again.log |> should.equal(model.log)
  again.model_label |> should.equal(model.model_label)
}

pub fn vanished_selection_ends_thread_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False)]))
    |> step(ui.Hello("smart", empty_usage()))
    |> step(ui.UserEcho("hi", None, None))
    |> step(ui.Token("par"))
  let model = model |> step(ui.ThreadsLoaded([]))
  model.selected |> should.equal(None)
  model.log |> should.equal([])
  model.bubble |> should.equal(None)
  model.streaming |> should.be_false
  model.model_label |> should.equal("thread ended")
  // The hidden flag resets with the bubble it belonged to: a stale False
  // (the ended thread's bubble was visible) would let the NEXT thread's
  // first streamed token — even whitespace-only — render, bypassing the
  // render-empty rule.
  model.bubble_hidden |> should.equal(True)
  let model = model |> step(ui.Token("\n\n"))
  model.bubble_hidden |> should.equal(True)
  let html = model |> view_string
  should_not_contain(html, "turn assistant")
}

pub fn hello_sets_label_and_busy_state_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", True)]))
    |> step(ui.Hello("smart", empty_usage()))
  model.model_label |> should.equal("smart")
  model.streaming |> should.be_true
}

// ---------------------------------------------------------------------------
// Token assembly / turn terminal states
// ---------------------------------------------------------------------------

pub fn tokens_assemble_into_bubble_test() {
  let model =
    new_model()
    |> step(ui.Token("Hel"))
    |> step(ui.Token("lo "))
    |> step(ui.Token("world"))
  model.bubble |> should.equal(Some("Hello world"))
  model.streaming |> should.be_true
}

pub fn turn_done_commits_bubble_test() {
  let model =
    new_model()
    |> step(ui.UserEcho("hi", None, None))
    |> step(ui.Token("Hel"))
    |> step(ui.Token("lo"))
    |> step(ui.TurnDone(None))
  model.bubble |> should.equal(None)
  model.streaming |> should.be_false
  model.log
  |> list.reverse
  |> log_shapes
  |> should.equal([
    ui.UserLine("hi", None, None),
    ui.AssistantLine("Hello", None),
  ])
}

pub fn turn_stopped_commits_partial_test() {
  let model = new_model() |> step(ui.Token("par")) |> step(ui.TurnStopped(None))
  model.bubble |> should.equal(None)
  model.log |> log_shapes |> should.equal([ui.AssistantLine("par", None)])
}

pub fn turn_failed_discards_partial_test() {
  let model =
    new_model()
    |> step(ui.Token("par"))
    |> step(ui.TurnFailed("boom", None))
  model.bubble |> should.equal(None)
  model.streaming |> should.be_false
  model.log
  |> should.equal([
    ui.AlertLine(
      text: "turn failed: boom",
      detail: Some("Partial output was rolled back."),
      actions: [],
    ),
  ])
}

pub fn replay_events_render_in_order_test() {
  let model =
    new_model()
    |> step(ui.AssistantFull("old answer", None))
    |> step(ui.UserEcho("hi", None, None))
  model.log
  |> list.reverse
  |> should.equal([
    ui.AssistantLine("old answer", None),
    ui.UserLine("hi", None, None),
  ])
}

// ---------------------------------------------------------------------------
// Composer / stop / send state
// ---------------------------------------------------------------------------

pub fn send_rejected_busy_note_test() {
  let model = new_model() |> step(ui.SendRejected("busy"))
  model.log
  |> should.equal([
    ui.NoteLine(err: True, text: "a reply is already streaming — stop it first"),
  ])
}

pub fn send_accepted_rotates_composer_and_streams_test() {
  let model = new_model() |> step(ui.SendAccepted)
  model.composer |> should.equal(1)
  model.streaming |> should.be_true
}

pub fn send_requested_with_blank_text_is_noop_test() {
  let model = new_model() |> step(ui.SendRequested("   "))
  model.composer |> should.equal(0)
  model.streaming |> should.be_false
}

pub fn stop_keeps_state_until_terminal_event_test() {
  let model = new_model() |> step(ui.StopRequested)
  model.streaming |> should.be_false
  model.log |> should.equal([])
}

/// Stop mounts only while a turn streams — idle it is `hidden` (Pico's
/// global `[hidden] { display: none !important }` hides it), so the
/// composer no longer shows a permanently-disabled control (F8).
pub fn stop_visible_only_while_streaming_test() {
  let idle = new_model() |> view_string
  // SSR sorts attributes; the bare `hidden` lands right before the id.
  should_contain(idle, "hidden id=\"stop\"")
  let streaming = new_model() |> step(ui.SendAccepted) |> view_string
  should_contain(streaming, "id=\"stop\"")
  should_not_contain(streaming, "hidden id=\"stop\"")
}

// ---------------------------------------------------------------------------
// Per-client connect (the runtime break)
// ---------------------------------------------------------------------------

/// A reload supplies the client's last-selected thread: the fresh
/// per-connection model re-opens exactly that one.
pub fn init_with_client_thread_preselects_it_test() {
  new_model_with_thread(Some("s1")).selected
  |> should.equal(Some("s1"))
}

/// The supplied thread survives the thread-list load: the auto-selection
/// rule (first active) must not clobber it.
pub fn threads_loaded_keeps_client_thread_test() {
  let model =
    new_model_with_thread(Some("s2"))
    |> step(ui.ThreadsLoaded([summary("s1", False), summary("s2", False)]))
  model.selected |> should.equal(Some("s2"))
}

/// A stale supplied thread (deleted server-side while the tab was away)
/// drops out and the auto-selection rules take over — same as any other
/// vanished selection.
pub fn threads_loaded_drops_stale_client_thread_test() {
  let model =
    new_model_with_thread(Some("gone"))
    |> step(ui.ThreadsLoaded([summary("s1", False), summary("s2", False)]))
  model.selected |> should.equal(Some("s1"))
}

/// A fresh model can see Hello (replay) before the summaries land; Hello
/// then finds an empty thread list and reports `streaming: False`. The
/// loaded summary must reconcile the busy state — otherwise the composer
/// looks idle and a send is rejected with "busy" mid-stream.
pub fn threads_loaded_reconciles_streaming_after_hello_test() {
  let model =
    new_model_with_thread(Some("s1"))
    |> step(ui.Hello("smart", empty_usage()))
    |> step(ui.ThreadsLoaded([summary("s1", True)]))
  model.streaming |> should.be_true
}

/// The reconcile only fires for the unchanged selection: a vanished or
/// switched selection keeps the state `after_threads` computed.
pub fn threads_loaded_reconcile_skips_changed_selection_test() {
  let model =
    new_model_with_thread(Some("gone"))
    |> step(ui.Hello("smart", empty_usage()))
    |> step(ui.ThreadsLoaded([summary("s1", True)]))
  model.selected |> should.equal(Some("s1"))
  model.streaming |> should.be_false
}

// ---------------------------------------------------------------------------
// Event translation
// ---------------------------------------------------------------------------

pub fn event_translation_test() {
  ui.from_thread_event(thread.Hello("smart", 3, [], empty_usage()))
  |> should.equal(ui.Hello("smart", empty_usage()))
  ui.from_thread_event(thread.UserEcho("hi", Some(1_700_000_000), None))
  |> should.equal(ui.UserEcho("hi", Some(1_700_000_000), None))
  // Bot-authored shape carries through too — a mapping that dropped the
  // author would silently strip every badge.
  ui.from_thread_event(thread.UserEcho(
    "status",
    Some(1_700_000_000),
    Some("Hermes"),
  ))
  |> should.equal(ui.UserEcho("status", Some(1_700_000_000), Some("Hermes")))
  ui.from_thread_event(thread.AssistantFull("full", None))
  |> should.equal(ui.AssistantFull("full", None))
  ui.from_thread_event(thread.Token("t"))
  |> should.equal(ui.Token("t"))
  ui.from_thread_event(thread.TurnStopped(4, Some(1_700_000_000)))
  |> should.equal(ui.TurnStopped(Some(1_700_000_000)))
  ui.from_thread_event(thread.TurnFailed("x", None))
  |> should.equal(ui.TurnFailed("x", None))
}

// ---------------------------------------------------------------------------
// Tool calls: live assembly, statuses, results
// ---------------------------------------------------------------------------

pub fn tool_deltas_accumulate_into_pending_test() {
  let model =
    new_model()
    |> step(ui.ToolCallDelta(0, Some("call_1"), Some("web_search"), "{\"que"))
    |> step(ui.ToolCallDelta(0, None, None, "ry\":\"cats\"}"))
  model.pending
  |> should.equal([
    ui.PendingCall(
      0,
      Some("call_1"),
      Some("web_search"),
      "{\"query\":\"cats\"}",
    ),
  ])
  model.streaming |> should.be_true
}

pub fn tool_delta_keeps_parallel_calls_separate_test() {
  let model =
    new_model()
    |> step(ui.ToolCallDelta(1, Some("call_b"), Some("http_fetch"), "{\"b"))
    |> step(ui.ToolCallDelta(0, Some("call_a"), Some("web_search"), "{\"a"))
    |> step(ui.ToolCallDelta(1, None, None, "\":1}"))
  model.pending
  |> should.equal([
    ui.PendingCall(0, Some("call_a"), Some("web_search"), "{\"a"),
    ui.PendingCall(1, Some("call_b"), Some("http_fetch"), "{\"b\":1}"),
  ])
}

pub fn tool_delta_commits_bubble_first_test() {
  let model =
    new_model()
    |> step(ui.UserEcho("look this up", None, None))
    |> step(ui.Token("checking"))
    |> step(ui.ToolCallDelta(0, Some("call_1"), Some("web_search"), "{}"))
  model.log
  |> list.reverse
  |> log_shapes
  |> should.equal([
    ui.UserLine("look this up", None, None),
    ui.AssistantLine("checking", None),
  ])
  model.bubble |> should.equal(None)
}

pub fn tool_assembled_replaces_pending_with_running_card_test() {
  let model =
    new_model()
    |> step(ui.ToolCallDelta(0, Some("call_1"), Some("web_search"), "{\"q"))
    |> step(ui.ToolCallAssembled(
      "call_1",
      "web_search",
      "{\"query\":\"cats\"}",
      None,
    ))
  model.pending |> should.equal([])
  model.log
  |> should.equal([
    ui.ToolLine(
      "call_1",
      "web_search",
      "{\"query\":\"cats\"}",
      ui.ToolRunning,
      None,
    ),
  ])
}

pub fn tools_phase_clears_stale_pending_test() {
  let model =
    new_model()
    |> step(ui.ToolCallDelta(0, Some("call_1"), Some("web_search"), "{\"q"))
    |> step(ui.LoopStatus(1, 8, "tools"))
  model.pending |> should.equal([])
  model.loop
  |> should.equal(Some(ui.LoopState(1, 8, "tools")))
}

pub fn tool_result_completes_matching_card_test() {
  let model =
    new_model()
    |> step(ui.ToolCallAssembled(
      "call_1",
      "web_search",
      "{\"query\":\"cats\"}",
      None,
    ))
    |> step(ui.ToolResult(
      "call_1",
      "web_search",
      True,
      "[{\"title\":\"cats\"}]",
    ))
  model.log
  |> should.equal([
    ui.ToolLine(
      "call_1",
      "web_search",
      "{\"query\":\"cats\"}",
      ui.ToolDone(True),
      Some("[{\"title\":\"cats\"}]"),
    ),
  ])
}

pub fn tool_result_failure_marks_card_failed_test() {
  let model =
    new_model()
    |> step(ui.ToolCallAssembled("call_9", "http_fetch", "{}", None))
    |> step(ui.ToolResult("call_9", "http_fetch", False, "{\"error\":\"ssrf\"}"))
  let assert [ui.ToolLine(_, _, _, status, result), ..] = model.log
  status |> should.equal(ui.ToolDone(False))
  result |> should.equal(Some("{\"error\":\"ssrf\"}"))
}

pub fn unmatched_tool_result_becomes_completed_card_test() {
  let model =
    new_model()
    |> step(ui.ToolResult("call_x", "web_search", True, "[]"))
  model.log
  |> should.equal([
    ui.ToolLine("call_x", "web_search", "", ui.ToolDone(True), Some("[]")),
  ])
}

pub fn turn_done_commits_tool_round_and_clears_loop_test() {
  let model =
    new_model()
    |> step(ui.UserEcho("search", None, None))
    |> step(ui.Token("looking"))
    |> step(ui.ToolCallAssembled("call_1", "web_search", "{}", None))
    |> step(ui.ToolResult("call_1", "web_search", True, "[]"))
    |> step(ui.LoopStatus(2, 8, "request"))
    |> step(ui.Token("found it"))
    |> step(ui.TurnDone(None))
  model.loop |> should.equal(None)
  model.streaming |> should.be_false
  model.log
  |> list.reverse
  |> log_shapes
  |> should.equal([
    ui.UserLine("search", None, None),
    ui.AssistantLine("looking", None),
    ui.ToolLine("call_1", "web_search", "{}", ui.ToolDone(True), Some("[]")),
    ui.AssistantLine("found it", None),
  ])
}

pub fn turn_stopped_drops_pending_keeps_completed_rounds_test() {
  let model =
    new_model()
    |> step(ui.ToolCallAssembled("call_1", "http_fetch", "{}", None))
    |> step(ui.ToolResult("call_1", "http_fetch", True, "ok"))
    |> step(ui.ToolCallDelta(0, Some("call_2"), Some("web_search"), "{\"q"))
    |> step(ui.Token("partial"))
    |> step(ui.TurnStopped(None))
  model.pending |> should.equal([])
  model.log
  |> list.reverse
  |> log_shapes
  |> should.equal([
    ui.ToolLine("call_1", "http_fetch", "{}", ui.ToolDone(True), Some("ok")),
    ui.AssistantLine("partial", None),
  ])
}

pub fn turn_failed_rolls_back_uncommitted_turn_test() {
  let model =
    new_model()
    |> step(ui.AssistantFull("previous answer", None))
    |> step(ui.UserEcho("search", None, None))
    |> step(ui.Token("looking"))
    |> step(ui.ToolCallAssembled("call_1", "web_search", "{}", None))
    |> step(ui.ToolResult("call_1", "web_search", True, "[]"))
    |> step(ui.LoopStatus(2, 8, "request"))
    |> step(ui.Token("more"))
    |> step(ui.TurnFailed("transport error: boom", None))
  // Nothing from the failed turn survives except the user line and alert.
  model.log
  |> list.reverse
  |> should.equal([
    ui.AssistantLine("previous answer", None),
    ui.UserLine("search", None, None),
    ui.AlertLine(
      text: "turn failed: transport error: boom",
      detail: Some("Partial output was rolled back."),
      actions: [
        ui.AlertRetrySend("search"),
        ui.AlertOpenSettings(Some(ui_settings.ProvidersTab)),
      ],
    ),
  ])
  model.bubble |> should.equal(None)
  model.pending |> should.equal([])
  model.loop |> should.equal(None)
  model.streaming |> should.be_false
}

pub fn guard_failure_keeps_committed_rounds_test() {
  let model =
    new_model()
    |> step(ui.UserEcho("keep searching", None, None))
    |> step(ui.Token("partial text"))
    |> step(ui.ToolCallAssembled("call_1", "web_search", "{}", None))
    |> step(ui.ToolResult("call_1", "web_search", True, "[]"))
    |> step(ui.LoopStatus(8, 8, "guard"))
    |> step(ui.TurnFailed(
      "iteration guard: reached max 8 model round-trips",
      None,
    ))
  // The guard commits final text + completed rounds; only the never-run
  // trailing call is absent.
  model.log
  |> list.reverse
  |> log_shapes
  |> should.equal([
    ui.UserLine("keep searching", None, None),
    ui.AssistantLine("partial text", None),
    ui.ToolLine("call_1", "web_search", "{}", ui.ToolDone(True), Some("[]")),
    ui.AlertLine(
      text: "turn failed: iteration guard: reached max 8 model round-trips",
      detail: None,
      actions: [],
    ),
  ])
  model.guard |> should.be_false
}

// ---------------------------------------------------------------------------
// Replay reconstruction
// ---------------------------------------------------------------------------

/// Hello replay order: user echo, assistant text, assembled calls, results.
/// The component must rebuild the same card structure live events produce.
pub fn replay_reconstructs_complete_tool_history_test() {
  let model =
    new_model()
    |> step(ui.Hello("smart", empty_usage()))
    |> step(ui.UserEcho("search for cats", None, None))
    |> step(ui.AssistantFull("checking", None))
    |> step(ui.ToolCallAssembled(
      "call_1",
      "web_search",
      "{\"query\":\"cats\"}",
      None,
    ))
    |> step(ui.ToolResult(
      "call_1",
      "web_search",
      True,
      "[{\"title\":\"cats\"}]",
    ))
    |> step(ui.AssistantFull("cats are great", None))
  model.log
  |> list.reverse
  |> should.equal([
    ui.UserLine("search for cats", None, None),
    ui.AssistantLine("checking", None),
    ui.ToolLine(
      "call_1",
      "web_search",
      "{\"query\":\"cats\"}",
      ui.ToolDone(True),
      Some("[{\"title\":\"cats\"}]"),
    ),
    ui.AssistantLine("cats are great", None),
  ])
  model.pending |> should.equal([])
}

// ---------------------------------------------------------------------------
// Tool view rendering
// ---------------------------------------------------------------------------

pub fn view_renders_tool_card_test() {
  let model =
    new_model()
    |> step(ui.ToolCallAssembled(
      "call_1",
      "web_search",
      "{\"query\":\"cats\"}",
      None,
    ))
    |> step(ui.ToolResult(
      "call_1",
      "web_search",
      True,
      "[{\"title\":\"cats\"}]",
    ))
  let html = view_string(model)
  // A completed call renders as ONE compact clickable chip — the whole
  // chip is the popup opener (no separate affordance, no inline body).
  // The status rides the aria-label so the collapsed state is never
  // color-only.
  should_contain(
    html,
    "<button aria-label=\"web_search (completed)\" class=\"turn tool done\" data-call-id=\"call_1\" data-tool=\"web_search\" title=\"View full call\" type=\"button\"><span aria-hidden=\"true\" class=\"tool-glyph\">✓</span><strong class=\"tool-name\">web_search</strong></button>",
  )
  // The full call text lives in the popup only — nothing renders inline.
  should_not_contain(html, "{&quot;query&quot;:&quot;cats&quot;}")
  should_not_contain(html, "[{&quot;title&quot;:&quot;cats&quot;}]")
}

pub fn view_renders_running_and_failed_states_test() {
  let running =
    new_model()
    |> step(ui.ToolCallAssembled("call_1", "http_fetch", "{}", None))
  running |> view_string |> should_contain("turn tool running")
  // The status is legible without color: it rides the aria-label.
  running
  |> view_string
  |> should_contain("aria-label=\"http_fetch (running)\"")
  let failed =
    new_model()
    |> step(ui.ToolCallAssembled("call_2", "http_fetch", "{}", None))
    |> step(ui.ToolResult("call_2", "http_fetch", False, "{\"error\":\"no\"}"))
  failed |> view_string |> should_contain("turn tool failed")
  failed
  |> view_string
  |> should_contain("aria-label=\"http_fetch (failed)\"")
}

// The full-call popup: before opening, the chip shows the tool name only
// (no inline argument/result preview); clicking the chip opens a <dialog>
// with the COMPLETE argument and result text.
pub fn view_popup_shows_full_call_test() {
  let long_args = string.repeat("a", 500)
  let long_result = string.repeat("r", 500)
  let closed =
    new_model()
    |> step(ui.ToolCallAssembled("call_1", "http_fetch", long_args, None))
    |> step(ui.ToolResult("call_1", "http_fetch", True, long_result))
  let closed_html = view_string(closed)
  should.be_false(string.contains(closed_html, long_args))
  should.be_false(string.contains(closed_html, long_result))
  // The result line is stored with the full content only; the earlier
  // assembled log line carries the arguments.
  let model = step(closed, ui.ToolViewOpened(ui.CallPop("call_1")))
  let html = view_string(model)
  should_contain(
    html,
    "<dialog aria-labelledby=\"tool-pop-title\" aria-modal=\"true\" open>",
  )
  // The backdrop click-catcher renders as the dialog's first child, so
  // clicking outside the card dismisses the popup (see the .tool-pop-hit
  // CSS note; server components cannot stop an event's bubble, so the
  // card simply paints above the catcher).
  should_contain(
    html,
    "<dialog aria-labelledby=\"tool-pop-title\" aria-modal=\"true\" open><div aria-hidden=\"true\" class=\"tool-pop-hit\"></div><article class=\"tool-pop done\"",
  )
  should.be_true(string.contains(html, ">http_fetch</h2>"))
  // Full text, not the truncated preview.
  should.be_true(string.contains(html, string.repeat("a", 500)))
  should.be_true(string.contains(html, string.repeat("r", 500)))
}

pub fn view_popup_closed_test() {
  let model =
    new_model()
    |> step(ui.ToolCallAssembled("call_1", "http_fetch", "{}", None))
    |> step(ui.ToolResult("call_1", "http_fetch", True, "[]"))
    |> step(ui.ToolViewOpened(ui.CallPop("call_1")))
    |> step(ui.ToolViewClosed)
  let html = view_string(model)
  should_not_contain(html, "<dialog")
  // The chip stays; only the popup closed.
  should_contain(
    html,
    "<button aria-label=\"http_fetch (completed)\" class=\"turn tool done\"",
  )
}

pub fn view_popup_defaults_closed_test() {
  let model =
    new_model()
    |> step(ui.ToolCallAssembled("call_1", "http_fetch", "{}", None))
  view_string(model) |> should_not_contain("<dialog")
}

// A popup whose call no longer resolves — a rolled-back turn's card, or a
// pending call whose fragments cleared — renders nothing rather than going
// stale over content that is gone.
pub fn view_popup_rolled_back_call_renders_nothing_test() {
  let model =
    new_model()
    |> step(ui.Hello("test-model", empty_usage()))
    |> step(ui.UserEcho("hi", None, None))
    |> step(ui.ToolCallAssembled("call_1", "http_fetch", "{}", None))
    |> step(ui.ToolViewOpened(ui.CallPop("call_1")))
  should_contain(
    view_string(model),
    "<dialog aria-labelledby=\"tool-pop-title\" aria-modal=\"true\" open>",
  )
  // TurnFailed with nothing committed rolls the whole turn back; the
  // popup goes with it.
  let failed = step(model, ui.TurnFailed("boom", None))
  view_string(failed) |> should_not_contain("<dialog")
}

pub fn view_popup_unknown_call_renders_nothing_test() {
  let model =
    new_model()
    |> step(ui.ToolCallAssembled("call_1", "http_fetch", "{}", None))
    |> step(ui.ToolViewOpened(ui.CallPop("call_nope")))
  view_string(model) |> should_not_contain("<dialog")
}

// Selecting a different thread drops the popup with the rest of the
// per-thread display state.
pub fn view_popup_cleared_on_thread_switch_test() {
  let model =
    new_model()
    |> step(ui.ToolCallAssembled("call_1", "http_fetch", "{}", None))
    |> step(ui.ToolViewOpened(ui.CallPop("call_1")))
  should_contain(
    view_string(model),
    "<dialog aria-labelledby=\"tool-pop-title\" aria-modal=\"true\" open>",
  )
  let switched = step(model, ui.Select("other-thread"))
  view_string(switched) |> should_not_contain("<dialog")
}

// A pending (still-streaming) call's popup resolves against the pending
// list and live-updates as further fragments arrive.
pub fn view_popup_pending_call_test() {
  let model =
    new_model()
    |> step(ui.ToolCallDelta(0, Some("call_1"), Some("http_fetch"), "start"))
    |> step(ui.ToolViewOpened(ui.PendingPop(0)))
  let html = view_string(model)
  should_contain(
    html,
    "<dialog aria-labelledby=\"tool-pop-title\" aria-modal=\"true\" open>",
  )
  should.be_true(string.contains(html, "class=\"tool-pop running\""))
  should.be_true(string.contains(html, "<pre>start"))
  // The next fragment updates the open popup in place.
  let grown = step(model, ui.ToolCallDelta(0, Some("call_1"), None, "-more"))
  should.be_true(string.contains(view_string(grown), "<pre>start-more"))
}

// Codemode arguments are JSON {"code": "<lua source>"} with every
// newline escaped — one unreadable line as raw JSON. The popup decodes
// the string field and renders the script under a "Script" label.
pub fn view_popup_decodes_codemode_script_test() {
  let args = "{\"code\":\"-- init\\nlocal x = 1\"}"
  let model =
    new_model()
    |> step(ui.ToolCallAssembled("call_1", "codemode", args, None))
    |> step(ui.ToolResult("call_1", "codemode", True, "ok"))
    |> step(ui.ToolViewOpened(ui.CallPop("call_1")))
  let html = view_string(model)
  should_contain(html, ">Script</h3>")
  // The decoded source with its REAL newline, not the \\n escape.
  should.be_true(string.contains(html, "<pre>-- init\nlocal x = 1</pre>"))
  should_not_contain(html, "{&quot;code&quot;")
}

// Any other argument shape renders the raw argument text under
// "Arguments" — non-JSON text, malformed JSON, non-string `code`, and
// objects with EXTRA keys (a single-key {"code": string} is codemode's
// exact schema; extra-key objects would silently hide the other
// arguments if decoded).
pub fn view_popup_raw_arguments_fallback_test() {
  let model =
    new_model()
    |> step(ui.ToolCallAssembled(
      "call_1",
      "web_search",
      "{\"query\":\"cats\"}",
      None,
    ))
    |> step(ui.ToolViewOpened(ui.CallPop("call_1")))
  let html = view_string(model)
  should_contain(html, ">Arguments</h3>")
  should_not_contain(html, ">Script</h3>")
  should.be_true(string.contains(html, "{&quot;query&quot;:&quot;cats&quot;}"))
  // A code field with extra keys is NOT a codemode call: decoding it
  // would drop the sibling arguments.
  let extra =
    step(
      model,
      ui.ToolCallAssembled(
        "call_2",
        "codemode",
        "{\"code\":\"return 1\",\"note\":\"hi\"}",
        None,
      ),
    )
    |> step(ui.ToolViewOpened(ui.CallPop("call_2")))
  let extra_html = view_string(extra)
  should_contain(extra_html, ">Arguments</h3>")
  should_not_contain(extra_html, ">Script</h3>")
  // A non-string code field is not a script either.
  let typed =
    new_model()
    |> step(ui.ToolCallAssembled("call_1", "codemode", "{\"code\":1}", None))
    |> step(ui.ToolViewOpened(ui.CallPop("call_1")))
  view_string(typed) |> should_contain(">Arguments</h3>")
}

// An open pending popup survives assembly: when the matching call
// commits under its stable id, the selection migrates from the chunk
// index to the id so the popup stays live through execution and
// completion.
pub fn view_popup_pending_survives_assembly_test() {
  let model =
    new_model()
    |> step(ui.ToolCallDelta(0, Some("call_1"), Some("http_fetch"), "{\"u"))
    |> step(ui.ToolViewOpened(ui.PendingPop(0)))
  should_contain(
    view_string(model),
    "<dialog aria-labelledby=\"tool-pop-title\" aria-modal=\"true\" open>",
  )
  let assembled =
    step(
      model,
      ui.ToolCallAssembled("call_1", "http_fetch", "{\"url\":\"x\"}", None),
    )
  let html = view_string(assembled)
  should_contain(
    html,
    "<dialog aria-labelledby=\"tool-pop-title\" aria-modal=\"true\" open>",
  )
  // The migrated popup resolves against the committed line and shows the
  // complete assembled arguments.
  should.be_true(string.contains(html, "{&quot;url&quot;:&quot;x&quot;}"))
  // A DIFFERENT pending index does not migrate (its call has not
  // assembled) and stays resolvable against the pending list.
  let sibling =
    new_model()
    |> step(ui.ToolCallDelta(0, Some("call_1"), Some("web_search"), "{}"))
    |> step(ui.ToolCallDelta(1, Some("call_2"), Some("http_fetch"), "{\"u"))
    |> step(ui.ToolViewOpened(ui.PendingPop(1)))
  let assembled_sibling =
    step(sibling, ui.ToolCallAssembled("call_1", "web_search", "{}", None))
  should_contain(
    view_string(assembled_sibling),
    "<dialog aria-labelledby=\"tool-pop-title\" aria-modal=\"true\" open>",
  )
}

// A new turn's user echo drops an open popup: call ids are only unique
// WITHIN a turn (fallback ids are `call_<index>`, restarting at 0 every
// turn), so a popup left open across turns could silently switch to the
// new turn's same-named call.
pub fn view_popup_cleared_when_turn_begins_test() {
  let model =
    new_model()
    |> step(ui.ToolCallAssembled("call_0", "http_fetch", "{}", None))
    |> step(ui.ToolViewOpened(ui.CallPop("call_0")))
  should_contain(
    view_string(model),
    "<dialog aria-labelledby=\"tool-pop-title\" aria-modal=\"true\" open>",
  )
  let next_turn = step(model, ui.UserEcho("run it again", None, None))
  view_string(next_turn) |> should_not_contain("<dialog")
}

// Popup content is hostile text: a script payload in a tool result renders
// as escaped text inside the dialog — never as an element.
pub fn view_popup_escapes_hostile_content_test() {
  let model =
    new_model()
    |> step(ui.ToolCallAssembled("call_1", "http_fetch", "{}", None))
    |> step(ui.ToolResult(
      "call_1",
      "http_fetch",
      True,
      "<script>alert(1)</script>",
    ))
    |> step(ui.ToolViewOpened(ui.CallPop("call_1")))
  let html = view_string(model)
  should.be_true(string.contains(html, "&lt;script&gt;alert(1)&lt;/script&gt;"))
  should_not_contain(html, "<script>")
}

pub fn view_renders_pending_card_test() {
  let model =
    new_model()
    |> step(ui.ToolCallDelta(0, Some("call_1"), Some("web_search"), "{\"que"))
  let html = view_string(model)
  // A streaming call renders as the same compact clickable chip; its
  // popup resolves against the pending list, keyed by chunk index.
  should_contain(
    html,
    "<button aria-label=\"web_search (running)\" class=\"turn tool running pending\" data-call-index=\"0\" title=\"View full call\" type=\"button\"><span aria-hidden=\"true\" class=\"tool-glyph\">⋯</span><strong class=\"tool-name\">web_search</strong></button>",
  )
  should_not_contain(html, "{&quot;que")
}

pub fn view_escapes_tool_content_test() {
  let model =
    new_model()
    |> step(ui.ToolCallAssembled("<x>", "web_search", "{}", None))
    |> step(ui.ToolResult(
      "<x>",
      "web_search",
      True,
      "<script>alert(1)</script>",
    ))
  let html = view_string(model)
  // The call id rides the chip as a data attribute — escaped like any
  // attribute value — and the result text does not render inline at all
  // (the popup render is pinned by view_popup_escapes_hostile_content_test).
  should.be_true(string.contains(html, "data-call-id=\"&lt;x&gt;\""))
  should_not_contain(html, "<script>alert")
}

pub fn view_renders_loop_chip_test() {
  let model = new_model() |> step(ui.LoopStatus(2, 8, "tools"))
  let html = view_string(model)
  should.be_true(string.contains(html, "id=\"loop-status\""))
  should.be_true(string.contains(html, "Step 2/8 · Running tools"))
}

// Message timestamps: relative age as the label, absolute instant on
// hover (`title`) and as the machine datetime, epoch for timestamps_js.
pub fn view_renders_message_timestamps_test() {
  // Five minutes ago — the label is deterministic ("5m ago") with no
  // unit-boundary anywhere near.
  let stamp = timing.wall_now_s() - 300
  let model =
    new_model()
    |> step(ui.UserEcho("hello", Some(stamp), None))
    |> step(ui.AssistantFull("hi there", Some(stamp)))
  let html = view_string(model)
  should_contain(html, "5m ago")
  let instant = timing.wall_to_rfc3339(stamp)
  should.be_true(string.contains(html, "title=\"" <> instant <> "\""))
  should.be_true(string.contains(html, "datetime=\"" <> instant <> "\""))
  should.be_true(string.contains(
    html,
    "data-epoch=\"" <> int.to_string(stamp) <> "\"",
  ))
}

pub fn view_omits_timestamps_for_unstamped_lines_test() {
  // Legacy history persisted before created_at replays with None stamps:
  // no <time> element at all, not a bogus epoch.
  let model =
    new_model()
    |> step(ui.UserEcho("legacy", None, None))
    |> step(ui.AssistantFull("legacy reply", None))
  let html = view_string(model)
  should_not_contain(html, "data-epoch")
  should_not_contain(html, "<time")
}

pub fn turn_done_stamps_committed_bubble_test() {
  // The terminal event carries the thread's committed stamp
  // (`transcript.last_text_stamp`, sourced by the actor) — the live
  // bubble before TurnDone renders no timestamp at all, and the commit
  // carries EXACTLY the event's value: one clock, no UI-side read.
  let stamp = timing.wall_now_s() - 300
  let live = new_model() |> step(ui.Token("stream"))
  live |> view_string |> should_not_contain("data-epoch")
  let committed = live |> step(ui.TurnDone(Some(stamp)))
  let html = view_string(committed)
  should_contain(html, "5m ago")
  let instant = timing.wall_to_rfc3339(stamp)
  should.be_true(string.contains(html, "title=\"" <> instant <> "\""))
  should.be_true(string.contains(
    html,
    "data-epoch=\"" <> int.to_string(stamp) <> "\"",
  ))
  // Unstamped terminal (legacy / nothing committed) renders no time.
  new_model()
  |> step(ui.Token("raw"))
  |> step(ui.TurnDone(None))
  |> view_string
  |> should_not_contain("data-epoch")
}

/// The delta arm commits the flushed round's text ahead of the worker's
/// append (display-order rule, pinned since the MVP) with NO stamp — the
/// authoritative value does not exist yet. The round's ToolCallAssembled
/// carries the loop's flush stamp and restamps exactly that line.
pub fn assembled_restamps_flushed_line_test() {
  let model =
    new_model()
    |> step(ui.UserEcho("look this up", None, None))
    |> step(ui.Token("checking"))
    |> step(ui.ToolCallDelta(0, Some("call_1"), Some("web_search"), "{}"))
  // Committed at fragment time, unstamped: no UI clock read.
  let assert [ui.AssistantLine("checking", None), ..] = model.log
  let model =
    step(
      model,
      ui.ToolCallAssembled("call_1", "web_search", "{}", Some(1_700_000_000)),
    )
  // Assembly restamps by the committed text and prepends the call card.
  let assert [
    ui.ToolLine("call_1", "web_search", "{}", ui.ToolRunning, None),
    ui.AssistantLine("checking", Some(1_700_000_000)),
    ui.UserLine("look this up", None, None),
  ] = model.log
}

/// A Stop landing between the fragment commit and its round's assembly
/// restamps the flushed line from the terminal event instead (the loop
/// commits the partial text on stop, so `last_text_stamp` is its value).
pub fn turn_stopped_restamps_flushed_line_test() {
  let model =
    new_model()
    |> step(ui.UserEcho("q", None, None))
    |> step(ui.Token("partial"))
    |> step(ui.ToolCallDelta(0, Some("c1"), Some("echo"), "{}"))
    |> step(ui.TurnStopped(Some(5_000_000)))
  let assert [
    ui.AssistantLine("partial", Some(5_000_000)),
    ui.UserLine("q", None, None),
  ] = model.log
}

pub fn age_label_units_test() {
  let now = 1_000_000
  ui.age_label(now, now) |> should.equal("just now")
  ui.age_label(now, now - 30) |> should.equal("just now")
  ui.age_label(now, now - 60) |> should.equal("1m ago")
  ui.age_label(now, now - 300) |> should.equal("5m ago")
  ui.age_label(now, now - 7200) |> should.equal("2h ago")
  ui.age_label(now, now - 3 * 86_400) |> should.equal("3d ago")
  ui.age_label(now, now - 14 * 86_400) |> should.equal("2w ago")
  ui.age_label(now, now - 400 * 86_400) |> should.equal("1y ago")
  // Future stamps (clock skew) clamp to "just now", never negative.
  ui.age_label(now, now + 100) |> should.equal("just now")
}

pub fn view_renders_guard_chip_terminal_test() {
  let model = new_model() |> step(ui.LoopStatus(8, 8, "guard"))
  model |> view_string |> should_contain("Step 8/8 · Limit reached")
  let terminal =
    model |> step(ui.TurnFailed("iteration guard: reached max 8", None))
  terminal |> view_string |> should_contain("turn failed: iteration guard")
}

fn should_contain(haystack: String, needle: String) {
  should.be_true(string.contains(haystack, needle))
}

fn should_not_contain(haystack: String, needle: String) {
  should.be_false(string.contains(haystack, needle))
}

/// Commit stamps are the wall-clock commit instant (see
/// `commit_bubble`), so commit-shape assertions compare with stamps
/// stripped; `turn_done_stamps_committed_bubble_test` pins that the
/// stamp is actually there, and the timestamp rendering tests pin its
/// value end-to-end.
fn log_shapes(log: List(ui.Line)) -> List(ui.Line) {
  list.map(log, fn(line) {
    case line {
      // Only the stamp is stripped: the author is display provenance the
      // commit-shape assertions must still see.
      ui.UserLine(text, author, _) -> ui.UserLine(text, author, None)
      ui.AssistantLine(text, _) -> ui.AssistantLine(text, None)
      other -> other
    }
  })
}

// ---------------------------------------------------------------------------
// View strings
// ---------------------------------------------------------------------------

fn view_string(model: ui.Model) -> String {
  element.to_string(ui.view(model))
}

pub fn view_new_button_precedes_thread_list_test() {
  // The New button keeps its spot (the section head above the list), and
  // the browser suite still drives it by `#new-thread`. The create panel
  // is gone — the bot picker lives beside the composer.
  let html =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False)]))
    |> view_string
  let assert Ok(#(before_list, _)) =
    string.split_once(html, "id=\"thread-list\"")
  should.be_true(string.contains(before_list, "id=\"new-thread\""))
  should.be_false(string.contains(html, "create-panel"))
}

pub fn view_renders_shell_and_sidebar_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False)]))
  let html = view_string(model)
  should.be_true(string.contains(html, "id=\"app\""))
  should.be_true(string.contains(html, "id=\"thread-list\""))
  // M3 organization: the row carries the thread id; the title falls back
  // to "Untitled thread" until auto-titled (#107: the alias left the
  // chrome with the subtitle; provenance is bot-or-nothing, then the age).
  should.be_true(string.contains(html, "data-thread-id=\"s-1\""))
  should.be_true(string.contains(html, "Untitled thread"))
  should.be_false(string.contains(html, "smart · "))
  should.be_true(string.contains(html, "class=\"thread-sub\""))
  should.be_true(string.contains(html, "aria-current=\"true\""))
  // With a thread selected the compose-new picker is not mounted at all.
  should.be_false(string.contains(html, "bot-picker"))
  should.be_true(string.contains(html, "id=\"tag-filter\""))
  should.be_true(string.contains(html, "Show archived"))
  // No raw HTML injection: dynamic text is escaped by Lustre text nodes.
  should.be_false(string.contains(html, "innerHTML"))
}

pub fn view_renders_empty_states_test() {
  let html = new_model() |> view_string
  should.be_true(string.contains(html, "No threads yet."))
  should.be_true(string.contains(html, "disabled"))
}

// ui-polish F5: an empty transcript renders an intentional muted hint, not
// a blank void; the hint disappears the moment there is anything to show.
pub fn view_empty_transcript_note_test() {
  // Compose-new with bots available: the hint names the flow — pick the
  // bot above the composer and send (the composer is live).
  let html =
    new_model()
    |> step(ui.BotsLoaded([bot_row("b1", "Writer", "", None)]))
    |> view_string
  should.be_true(string.contains(
    html,
    "Pick a bot above the composer, type a message, and send",
  ))
  // Compose-new with NO bots: the composer stands down; the hint points
  // at Settings and the bar renders an inline Open Settings button.
  let html = new_model() |> view_string
  should.be_true(string.contains(
    html,
    "No bots yet — open Settings to add a bot",
  ))
  // With a selection and an empty transcript the hint invites a send.
  let html =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False)]))
    |> step(ui.Select("s-1"))
    |> view_string
  should.be_true(string.contains(
    html,
    "Send a message to start — tool calls and reasoning will render here",
  ))
  // A committed user line displaces the hint (streaming or committed
  // alike: both make log_lines non-empty).
  let html =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False)]))
    |> step(ui.Select("s-1"))
    |> step(ui.UserEcho("hi", None, None))
    |> view_string
  should.be_false(string.contains(html, "Send a message to start"))
}

// ui-polish F8: the header's context span shows the selected thread's
// title, not the bare model alias. The alias stays as the untitled
// fallback (the row-title rule); with nothing selected the fallback
// span is BLANK until there is something to say ("thread ended") — the
// old "connecting…" placeholder claimed a connection state the conn
// indicator already owns.
pub fn view_header_shows_thread_title_test() {
  let titled =
    thread.ThreadSummary(..summary("s-1", False), title: "Renamed thread")
  let html =
    new_model()
    |> step(ui.ThreadsLoaded([titled]))
    |> step(ui.Select("s-1"))
    |> view_string
  should.be_true(string.contains(html, "id=\"model\""))
  should.be_true(string.contains(html, "Renamed thread"))

  // Untitled thread: a plain placeholder, in the header and the row —
  // the alias fallback left the chrome with the subtitle (#107).
  let html =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False)]))
    |> step(ui.Select("s-1"))
    |> view_string
  should.be_true(string.contains(html, ">Untitled thread<"))
  should.be_false(string.contains(html, ">smart<"))
}

pub fn view_header_fallback_labels_test() {
  // No selection yet: the context span renders EMPTY — no placeholder
  // text — while the span itself stays for the title to land in. The
  // exact empty-span fragment pins the blank: any non-empty fallback
  // (a placeholder reintroduced, stray text) fails here.
  let html = new_model() |> view_string
  should.be_true(string.contains(html, "id=\"model\"></span>"))
  // Selection dropped (thread vanished): the terminal label.
  let html =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False)]))
    |> step(ui.Select("s-1"))
    |> step(ui.ThreadsLoaded([]))
    |> view_string
  should.be_true(string.contains(html, "thread ended"))
}

// ui-polish F8: the connection state is a labelled group — the dot plus
// a text twin the static indicator script flips on transport events.
pub fn view_header_connection_label_test() {
  let html = new_model() |> view_string
  should.be_true(string.contains(html, "id=\"status\""))
  should.be_true(string.contains(html, "id=\"status-label\""))
  should.be_true(string.contains(html, "class=\"conn\""))
  should.be_true(string.contains(html, "connected"))
}

/// The composer must be an uncontrolled textarea inside a keyed form: the
/// key (invisible in HTML) rotates on every accepted send so the client
/// runtime replaces — and thereby clears — the element.
pub fn view_renders_keyed_composer_form_test() {
  let html = new_model() |> view_string
  // Lustre SSR sorts attributes, so `action` precedes `id` on the form.
  should.be_true(string.contains(html, "<form action=\"#\" id=\"composer\""))
  should.be_true(string.contains(html, "<textarea"))
  should.be_true(string.contains(html, "name=\"text\""))
  // Submit (not click) carries the field value; Stop must opt out of it.
  should.be_true(string.contains(html, "type=\"submit\""))
  should.be_true(string.contains(html, "type=\"button\""))
  // No draft text is ever rendered into the element: it stays uncontrolled.
  should.be_false(string.contains(html, ">hello</textarea>"))
}

pub fn composer_key_rotates_after_send_test() {
  let before = new_model() |> view_string
  let after = new_model() |> step(ui.SendAccepted) |> view_string
  should.be_true(string.contains(before, "autofocus"))
  should.be_true(string.contains(after, "autofocus"))
  // The generation counter lives in the (virtual) key, not the HTML; the
  // observable contract is that the model rotates it exactly once.
  let model = new_model() |> step(ui.SendAccepted)
  model.composer |> should.equal(1)
}

pub fn view_escapes_markup_test() {
  let model =
    new_model()
    |> step(ui.UserEcho("<script>alert(1)</script>", None, None))
  let html = view_string(model)
  should.be_true(string.contains(html, "&lt;script&gt;"))
  should.be_false(string.contains(html, "<script>alert"))
}

// Bots P3b / issue #122: bot-delivered user lines fold up as a chip —
// the collapsed summary names the sender, and the line no longer reads
// as the user's own bubble. A human line beside it stays a plain user
// bubble. Bot text renders as inert content; only the chip wraps it, and
// only when an author exists.
pub fn view_renders_bot_message_chip_test() {
  let model =
    new_model()
    |> step(ui.UserEcho("hello", None, Some("Hermes")))
    |> step(ui.UserEcho("mine", None, None))
  let html = view_string(model)
  should.be_true(string.contains(html, "<details class=\"turn bot\">"))
  should.be_true(string.contains(html, ">Hermes<"))
  should.be_true(string.contains(html, ">mine<"))
  // The chip carries the delivery provenance on hover, like the
  // timestamp's absolute instant.
  should.be_true(string.contains(html, "delivered by Hermes"))
  // The bot payload must NOT read as the user's own bubble: the human
  // line beside it keeps the plain user-bubble shape, and the bot text
  // appears nowhere in one (the same class="turn user" probe on its own
  // would pass off the human line alone).
  should.be_true(string.contains(
    html,
    "<div class=\"turn user\"><span>mine</span>",
  ))
  should.be_false(string.contains(
    html,
    "<div class=\"turn user\"><span>hello</span>",
  ))
}

// Environments plan Phase 1: roster messages (author sidecar `system`)
// render as muted status lines — never chat bubbles, never badges.
pub fn view_renders_roster_status_line_test() {
  let model =
    new_model()
    |> step(ui.UserEcho("attached targets: workspace.", None, Some("system")))
  let html = view_string(model)
  should.be_true(string.contains(html, "turn status"))
  should.be_true(string.contains(html, "attached targets: workspace."))
  // Not a chat bubble: no user pill, no origin badge.
  should.be_false(string.contains(html, "turn user"))
  should.be_false(string.contains(html, "class=\"origin\""))
}

// A roster message's bytes are external content under the hostile-text
// rules — a node could report anything in its metadata.
pub fn roster_status_line_hostile_text_test() {
  let model =
    new_model()
    |> step(ui.UserEcho("<script>x</script>", None, Some("system")))
  let html = view_string(model)
  should.be_true(string.contains(html, "&lt;script&gt;"))
  should.be_false(string.contains(html, "<script>x"))
}

pub fn view_escapes_author_names_test() {
  // The author name is bot-sourced display text frozen at send time —
  // hostile-text rules apply to it exactly like message content: it is a
  // text node in the chip summary and an escaped attribute value on its
  // hover title, never markup.
  let model =
    new_model()
    |> step(ui.UserEcho("hi", None, Some("<img src=x onerror=alert(1)>")))
  let html = view_string(model)
  should.be_true(string.contains(html, "&lt;img"))
  should.be_false(string.contains(html, "<img "))
}

pub fn view_bot_message_renders_markdown_safely_test() {
  // The chip body renders the sender's text through the same
  // security-safe markdown renderer as assistant turns (issue #122):
  // markdown structures render, hostile raw HTML stays inert escaped
  // text. A HUMAN send carrying the same bytes keeps verbatim plain
  // text — markdown is never applied to the user's own lane.
  let model =
    new_model()
    |> step(ui.UserEcho(
      "**bold** forecast\n\n- 12°C\n\n<script>alert(1)</script>",
      None,
      Some("researcher"),
    ))
  let html = view_string(model)
  should.be_true(string.contains(html, "<strong>bold</strong>"))
  should.be_true(string.contains(html, "&lt;script&gt;"))
  should.be_false(string.contains(html, "<script>alert"))
  let plain =
    new_model()
    |> step(ui.UserEcho("**bold**", None, None))
    |> view_string
  // The verbatim bytes survive untouched (a dropped or altered human
  // message must not pass this probe), and markdown never applied.
  should.be_true(string.contains(plain, "<span>**bold**</span>"))
  should.be_false(string.contains(plain, "<strong>"))
}

pub fn view_renders_streaming_bubble_test() {
  let model = new_model() |> step(ui.Token("Hel")) |> step(ui.Token("lo"))
  let html = view_string(model)
  should.be_true(string.contains(html, "Hello"))
  should.be_true(string.contains(html, "turn assistant"))
}

// ---------------------------------------------------------------------------
// M3 thread organization: buckets, relative time, filter, update flows
// ---------------------------------------------------------------------------

/// 1970-01-03T00:00:10Z — a frozen "now" so bucket edges are exact.
const bucket_now = 172_810

pub fn bucket_boundaries_test() {
  // Same UTC day (and future skew): Today.
  ui.bucket(bucket_now, bucket_now) |> should.equal(ui.Today)
  ui.bucket(bucket_now, 172_800) |> should.equal(ui.Today)
  ui.bucket(bucket_now, bucket_now + 500) |> should.equal(ui.Today)
  // One second before the day boundary: yesterday.
  ui.bucket(bucket_now, 172_799) |> should.equal(ui.Yesterday)
  ui.bucket(bucket_now, 86_400) |> should.equal(ui.Yesterday)
  // Two to seven days back: the previous-7-days bucket. (Pre-epoch
  // values are exact multiples so integer truncation stays predictable.)
  ui.bucket(bucket_now, 86_399) |> should.equal(ui.Previous7Days)
  ui.bucket(bucket_now, 0) |> should.equal(ui.Previous7Days)
  ui.bucket(bucket_now, -5 * 86_400) |> should.equal(ui.Previous7Days)
  // Eight days back and older: Older.
  ui.bucket(bucket_now, -9 * 86_400) |> should.equal(ui.Older)
  ui.bucket(bucket_now, -30 * 86_400) |> should.equal(ui.Older)
  // Labels are the rendered group headings.
  ui.bucket_label(ui.Today) |> should.equal("Today")
  ui.bucket_label(ui.Yesterday) |> should.equal("Yesterday")
  ui.bucket_label(ui.Previous7Days) |> should.equal("Previous 7 days")
  ui.bucket_label(ui.Older) |> should.equal("Older")
}

pub fn rel_time_buckets_test() {
  ui.rel_time(1000, 1000) |> should.equal("just now")
  ui.rel_time(1059, 1000) |> should.equal("just now")
  ui.rel_time(1060, 1000) |> should.equal("1m")
  ui.rel_time(1000 + 3599, 1000) |> should.equal("59m")
  ui.rel_time(1000 + 3600, 1000) |> should.equal("1h")
  ui.rel_time(1000 + 86_399, 1000) |> should.equal("23h")
  ui.rel_time(1000 + 86_400, 1000) |> should.equal("1d")
  ui.rel_time(1000 + 6 * 86_400, 1000) |> should.equal("6d")
  ui.rel_time(1000 + 7 * 86_400, 1000) |> should.equal("1w")
  ui.rel_time(1000 + 364 * 86_400, 1000) |> should.equal("52w")
  ui.rel_time(1000 + 365 * 86_400, 1000) |> should.equal("1y")
  // Clock skew reads as "just now", never a negative age.
  ui.rel_time(1000, 2000) |> should.equal("just now")
}

pub fn parse_tags_test() {
  ui.parse_tags("work, notes ,, work,GPT ")
  |> should.equal(["work", "notes", "GPT"])
  ui.parse_tags("  ") |> should.equal([])
  ui.parse_tags("") |> should.equal([])
  ui.parse_tags("single") |> should.equal(["single"])
}

pub fn matches_filter_test() {
  let s = meta_summary("s-1", "Deploy notes", False, ["Ops", "infra"], False, 0)
  // Empty filter matches everything.
  ui.matches_filter(s, "") |> should.be_true
  ui.matches_filter(s, "   ") |> should.be_true
  // Title and tags, case-insensitively.
  ui.matches_filter(s, "deploy") |> should.be_true
  ui.matches_filter(s, "DEPLOY") |> should.be_true
  ui.matches_filter(s, "ops") |> should.be_true
  ui.matches_filter(s, "INFRA") |> should.be_true
  ui.matches_filter(s, "notes") |> should.be_true
  // No match on unrelated text.
  ui.matches_filter(s, "cooking") |> should.be_false
}

/// A summary with explicit organization metadata for the tests below.
fn meta_summary(
  id: String,
  title: String,
  pinned: Bool,
  tags: List(String),
  archived: Bool,
  last_active_at: Int,
) -> thread.ThreadSummary {
  thread.ThreadSummary(
    id: id,
    provider_id: "p1",
    model: "smart",
    title: title,
    title_source: thread.AutoTitle,
    pinned: pinned,
    tags: tags,
    archived: archived,
    bot_id: None,
    project_slug: None,
    schedule_id: None,
    read_only: False,
    toolset: [],
    skills: [],
    message_count: 2,
    streaming: False,
    created_at: last_active_at,
    last_active_at: last_active_at,
    metrics: [],
  )
}

pub fn threads_auto_select_first_active_test() {
  let archived = meta_summary("s-1", "Old", False, [], True, 0)
  let active = meta_summary("s-2", "New", False, [], False, 0)
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([archived, active]))
  // The archived row is soft-hidden, so auto-selection skips it.
  model.selected |> should.equal(Some("s-2"))
}

pub fn archived_selection_survives_refresh_test() {
  let archived = meta_summary("s-1", "Old", False, [], True, 0)
  let model =
    new_model()
    |> step(ui.Select("s-1"))
    |> step(ui.ThreadsLoaded([archived]))
  // A selection POINTING at an archived thread (e.g. the user re-opened
  // the row via Show archived) survives a refresh — only a real
  // disappearance ends it. (Archiving the open thread is different: the
  // `Archived` arm clears the selection itself — see
  // archive_of_selection_clears_selection_test.)
  model.selected |> should.equal(Some("s-1"))
  // The fallback label is blank — a not-yet-resolved selection renders
  // nothing, never a connection state.
  model.model_label |> should.equal("")
}

pub fn all_archived_leaves_compose_new_test() {
  let archived = meta_summary("s-1", "Old", False, [], True, 0)
  let model = new_model() |> step(ui.ThreadsLoaded([archived]))
  model.selected |> should.equal(None)
  // No active thread to select: the composer sits in its compose-new
  // shape (bot picker beside the entry field) so the sidebar is never a
  // dead end.
}

pub fn delete_of_selection_reselects_first_active_test() {
  let a = meta_summary("s-1", "A", False, [], False, 0)
  let b = meta_summary("s-2", "B", False, [], False, 0)
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([a, b]))
    |> step(ui.Select("s-2"))
    |> step(ui.ThreadsLoaded([a]))
  model.selected |> should.equal(Some("s-1"))
  model.log |> should.equal([])
}

// ---------------------------------------------------------------------------
// Organization update flows
// ---------------------------------------------------------------------------

pub fn tag_filter_update_test() {
  let model = new_model() |> step(ui.TagFilterChanged("op"))
  model.tag_filter |> should.equal("op")
  // Typing never rotates the keyed input.
  model.filter_gen |> should.equal(0)
  // Programmatic sets do (chip click / clear).
  let set = step(model, ui.TagFilterSet("ops"))
  set.tag_filter |> should.equal("ops")
  set.filter_gen |> should.equal(1)
  let cleared = step(set, ui.TagFilterSet(""))
  cleared.tag_filter |> should.equal("")
  cleared.filter_gen |> should.equal(2)
}

pub fn archived_toggle_and_row_editors_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False)]))
    |> step(ui.ArchivedToggled)
  model.show_archived |> should.be_true

  // Editors open one at a time and close on a second click.
  let model = step(model, ui.RenameToggled("s-1"))
  model.rename_open |> should.equal(Some("s-1"))
  let model = step(model, ui.TagsToggled("s-1"))
  model.rename_open |> should.equal(None)
  model.tags_open |> should.equal(Some("s-1"))
  let model = step(model, ui.TagsToggled("s-1"))
  model.tags_open |> should.equal(None)

  // Two-step delete: arm, keep calm, cancel.
  let model = step(model, ui.DeleteRequested("s-1"))
  model.confirm_delete |> should.equal(Some("s-1"))
  let model = step(model, ui.DeleteCancelled)
  model.confirm_delete |> should.equal(None)
  // Arming the confirm closes any open editor.
  let model = step(model, ui.RenameToggled("s-1"))
  let model = step(model, ui.DeleteRequested("s-1"))
  model.rename_open |> should.equal(None)
  model.confirm_delete |> should.equal(Some("s-1"))
}

// ---------------------------------------------------------------------------
// Organization view rendering
// ---------------------------------------------------------------------------

pub fn view_renders_pinned_and_buckets_test() {
  let now = 1_700_000_000
  let pinned = meta_summary("s-1", "Pinned one", True, [], False, now)
  let today = meta_summary("s-2", "Today chat", False, ["ops"], False, now)
  let older =
    meta_summary("s-3", "Old chat", False, [], False, now - 30 * 86_400)
  let html =
    new_model()
    |> step(ui.ThreadsLoaded([pinned, today, older]))
    |> view_string
  should.be_true(string.contains(html, "Pinned"))
  should.be_true(string.contains(html, "Pinned one"))
  should.be_true(string.contains(html, "Today"))
  should.be_true(string.contains(html, "Today chat"))
  should.be_true(string.contains(html, "Older"))
  should.be_true(string.contains(html, "Old chat"))
  // No yesterday / previous-7 groups: empty buckets render nothing.
  should.be_false(string.contains(html, "Yesterday"))
  should.be_false(string.contains(html, "Previous 7 days"))
  // Tag chips render; clicking one sets the filter (server-side handler).
  should.be_true(string.contains(html, "tag-chip"))
  should.be_true(string.contains(html, "ops"))
  // Compact controls are all present.
  should.be_true(string.contains(html, "Unpin"))
  should.be_true(string.contains(html, "Pin"))
  should.be_true(string.contains(html, "Rename"))
  should.be_true(string.contains(html, "Archive"))
  should.be_true(string.contains(html, "Delete"))
}

pub fn view_renders_archived_only_when_shown_test() {
  let archived = meta_summary("s-9", "Shelved", False, [], True, 1_700_000_000)
  let hidden =
    new_model()
    |> step(ui.ThreadsLoaded([archived]))
    |> view_string
  // Soft-hidden by default: the row is absent, the empty state shows.
  should.be_false(string.contains(hidden, "Shelved"))
  should.be_true(string.contains(hidden, "No threads yet."))

  let shown =
    new_model()
    |> step(ui.ThreadsLoaded([archived]))
    |> step(ui.ArchivedToggled)
    |> view_string
  should.be_true(string.contains(shown, "Archived"))
  should.be_true(string.contains(shown, "Shelved"))
  should.be_true(string.contains(shown, "Restore"))
  // The archive group uses semantic <ul role="list">/<li> paired with its
  // heading via aria-labelledby (Wave 3 F18; explicit role="list" preserves
  // VoiceOver list announcements when list-style: none is applied).
  should.be_true(string.contains(
    shown,
    "id=\"group-archived\">Archived</h3><ul aria-labelledby=\"group-archived\" class=\"thread-group-list\" role=\"list\"><li class=\"thread-row\"",
  ))
  // Invariant: archived rows carry no pin control (archiving unpins;
  // the registry refuses pins on archived threads).
  should.be_false(string.contains(shown, ">Pin<"))
  should.be_false(string.contains(shown, ">Unpin<"))

  // A filter that matches only archived rows must not print "no
  // matches" above the matching rows: the active section's empty line
  // steps aside while the group below carries the results.
  let filtered =
    new_model()
    |> step(ui.ThreadsLoaded([archived]))
    |> step(ui.ArchivedToggled)
    |> step(ui.TagFilterChanged("shel"))
    |> view_string
  should.be_true(string.contains(filtered, "Shelved"))
  should.be_false(string.contains(filtered, "No threads match the filter."))

  // No archived match under the filter: the honest empty text returns.
  let none_match =
    new_model()
    |> step(ui.ThreadsLoaded([archived]))
    |> step(ui.ArchivedToggled)
    |> step(ui.TagFilterChanged("zzz"))
    |> view_string
  should.be_false(string.contains(none_match, "Shelved"))
  should.be_true(string.contains(none_match, "No threads match the filter."))
}

pub fn view_hides_rows_failing_the_filter_test() {
  let a =
    meta_summary("s-1", "Deploy notes", False, ["ops"], False, 1_700_000_000)
  let b = meta_summary("s-2", "Cooking", False, [], False, 1_700_000_000)
  let html =
    new_model()
    |> step(ui.ThreadsLoaded([a, b]))
    |> step(ui.TagFilterChanged("dep"))
    |> view_string
  should.be_true(string.contains(html, "Deploy notes"))
  should.be_false(string.contains(html, "Cooking"))
  // And the clear affordance appears with a non-empty filter.
  should.be_true(string.contains(html, "filter-clear"))
}

pub fn view_inline_editors_hidden_until_opened_test() {
  let a =
    meta_summary("s-1", "Deploy notes", False, ["ops"], False, 1_700_000_000)
  let base =
    new_model()
    |> step(ui.ThreadsLoaded([a]))
    |> view_string
  // Editors and the delete confirm render but are hidden (attr.hidden).
  should.be_true(string.contains(base, "inline-editor"))
  should.be_true(string.contains(base, "confirm-delete"))
  let opened =
    new_model()
    |> step(ui.ThreadsLoaded([a]))
    |> step(ui.RenameToggled("s-1"))
    |> view_string
  // The rename input carries the current title as its starting value.
  should.be_true(string.contains(opened, "value=\"Deploy notes\""))
  let tags_open =
    new_model()
    |> step(ui.ThreadsLoaded([a]))
    |> step(ui.TagsToggled("s-1"))
    |> view_string
  should.be_true(string.contains(tags_open, "value=\"ops\""))
}

// ---------------------------------------------------------------------------
// Providers panel + provider-scoped picker (multi-provider P5)
// ---------------------------------------------------------------------------

fn prov(
  id: String,
  name: String,
  enabled: Bool,
  has_key: Bool,
) -> provider.Provider {
  provider.Provider(
    id: id,
    name: name,
    base_url: "http://127.0.0.1:9999/v1",
    dialect: "openai",
    enabled: enabled,
    has_key: has_key,
    created_at: 0,
    updated_at: 0,
  )
}

pub fn providers_loaded_keeps_masked_metadata_test() {
  let model =
    new_model()
    |> step(
      ui.ProvidersLoaded([
        prov("p1", "bifrost", False, True),
        prov("p2", "ollama", True, False),
      ]),
    )
  list.length(model.provider_list) |> should.equal(2)
  // has_key is the only key fact that reaches the UI model.
  list.map(model.provider_list, fn(p) { p.has_key })
  |> should.equal([True, False])
}

pub fn providers_loaded_notes_only_when_load_concludes_empty_test() {
  // The "no provider configured" note fires only when a provider LOAD
  // concludes no enabled provider exists — never from a mere "nothing
  // selected yet" (the pre-load state of every fresh connection, which
  // the old connect-time alias effect misread as "none exist" and
  // logged the bogus note for).
  let empty =
    new_model()
    |> step(ui.ProvidersLoaded([]))
  note_count(empty.log) |> should.equal(1)

  // A load with an enabled provider — the fresh-start path that used to
  // be defamed by the bug — notes nothing.
  let offered =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
  offered.log |> should.equal([])

  // All-disabled is "none exist" too: same note.
  let disabled =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", False, True)]))
  note_count(disabled.log) |> should.equal(1)

  // Repeated refreshes that STAY empty add nothing: the note fires on
  // the first load and on transitions, never per refresh — ordinary
  // Settings reloads while nothing is enabled must not stack duplicate
  // notes in the log.
  let refreshed =
    new_model()
    |> step(ui.ProvidersLoaded([]))
    |> step(ui.ProvidersLoaded([]))
    |> step(ui.ProvidersLoaded([]))
  note_count(refreshed.log) |> should.equal(1)

  // Losing the last enabled provider mid-thread still notes: the
  // Some -> None transition is new information, not a repeat.
  let lost =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.ProvidersLoaded([]))
  note_count(lost.log) |> should.equal(1)
}

/// How many "no provider configured" note/alert lines the log carries.
fn note_count(log: List(ui.Line)) -> Int {
  log
  |> list.filter(fn(line) {
    case line {
      ui.NoteLine(_, text) | ui.AlertLine(text, _, _) ->
        string.contains(text, "no provider configured")
      _ -> False
    }
  })
  |> list.length
}

pub fn provider_created_stays_in_settings_test() {
  // Adding a provider never exits Settings — including on the first-run
  // auto-opened settings view (where the user still needs to add bots or
  // more providers before returning to chat).
  let opened = new_model() |> step(ui.ProvidersLoaded([]))
  opened.view |> should.equal(ui.SettingsView)
  let model =
    opened
    |> step(ui.Settings(ui_settings.Created(prov("p3", "new", True, True))))
  model.view |> should.equal(ui.SettingsView)
  // A manually opened settings visit also stays put.
  let kept =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p2", "ollama", True, False)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.Created(prov("p3", "new", True, True))))
  kept.view |> should.equal(ui.SettingsView)
}

pub fn provider_editors_toggle_one_at_a_time_test() {
  let model =
    new_model() |> step(ui.ProvidersLoaded([prov("p1", "a", True, True)]))
  let model = step(model, ui.Settings(ui_settings.AddToggled))
  model.settings.open |> should.be_true
  // Opening a row editor closes the add form, and vice versa; delete
  // confirm closes both.
  let model =
    step(
      model,
      ui.Settings(ui_settings.EditToggled("p1", "https://bifrost/v1", True)),
    )
  model.settings.edit |> should.equal(Some("p1"))
  model.settings.open |> should.be_false
  let model = step(model, ui.Settings(ui_settings.DeleteRequested("p1")))
  model.settings.confirm |> should.equal(Some("p1"))
  model.settings.edit |> should.equal(None)
  let model = step(model, ui.Settings(ui_settings.DeleteCancelled))
  model.settings.confirm |> should.equal(None)
}

pub fn view_renders_providers_panel_test() {
  let html =
    new_model()
    |> step(
      ui.ProvidersLoaded([
        prov("p1", "bifrost", True, True),
        prov("p2", "ollama", False, False),
      ]),
    )
    |> step(ui.SettingsToggled)
    |> view_string
  should.be_true(string.contains(html, "Providers"))
  should.be_true(string.contains(html, "bifrost"))
  should.be_true(string.contains(html, "ollama"))
  should.be_true(string.contains(html, "http://127.0.0.1:9999/v1"))
  // Badges: key/keyless state, never key material.
  should.be_true(string.contains(html, ">key<"))
  should.be_true(string.contains(html, ">keyless<"))
  should.be_true(string.contains(html, ">disabled<"))
  // Controls mirror the thread rows' compact pattern — plus the
  // on-demand connection test.
  should.be_true(string.contains(html, ">Disable<"))
  should.be_true(string.contains(html, ">Enable<"))
  should.be_true(string.contains(html, ">Edit<"))
  should.be_true(string.contains(html, ">Test<"))
  should.be_true(string.contains(html, ">Delete<"))
  // Empty state: the auto-opened settings page on a fresh database.
  let empty = new_model() |> step(ui.ProvidersLoaded([])) |> view_string
  should.be_true(string.contains(empty, "No providers yet."))
}

pub fn view_settings_page_structured_test() {
  // ui-polish F7 markup: one header row (title left, Add right), provider
  // rows with the badge in a .provider-head next to the name, and form
  // cards that carry a heading. (The card LOOK — borders, centering — is
  // CSS pinned in web_test; this pins the markup that carries it.)
  let html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, False)]))
    |> step(ui.SettingsToggled)
    |> view_string
  // Header row: the section head names only its category — the header
  // button's Settings/Back-to-chat toggle is the page context.
  should.be_true(string.contains(html, "section-head"))
  should.be_true(string.contains(html, ">Providers<"))
  should.be_false(string.contains(html, "Settings · Providers"))
  // Badge lives in the row head beside the name, not on its own line.
  let head_at = position_of(html, "provider-head")
  let name_at = position_of(html, "class=\"provider-name\"")
  // The row badge specifically: the provider dialogs' compact summaries
  // (F13) also render ">keyless<" earlier in the DOM.
  let badge_at = position_of(html, "class=\"badge\">keyless<")
  // Presence first: position_of is -1 on a miss, and a -1 would make the
  // ordering comparisons below pass vacuously.
  should.be_true(head_at >= 0)
  should.be_true(name_at >= 0)
  should.be_true(badge_at >= 0)
  should.be_true(head_at < name_at && name_at < badge_at)
  let sub_at = position_of(html, "provider-sub")
  // The base URL follows the head (the head wraps name + badges).
  should.be_true(sub_at >= 0)
  should.be_true(badge_at < sub_at)
  // Editors are unmounted until opened; opening Add/Edit renders the
  // full-screen editor shell with an <h2> heading.
  should_not_contain(html, "id=\"add-provider-editor\"")
  let adding =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, False)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.AddToggled))
    |> view_string
  should.be_true(string.contains(adding, "<h2"))
  should.be_true(string.contains(adding, ">Add provider<"))
  let editing =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, False)]))
    |> step(ui.SettingsToggled)
    |> step(
      ui.Settings(ui_settings.EditToggled("p1", "https://bifrost/v1", True)),
    )
    |> view_string
  should.be_true(string.contains(editing, ">Edit provider<"))
}

pub fn view_provider_forms_hidden_until_opened_test() {
  let base =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> view_string
  // Editors stay unmounted until opened (no hidden <dialog> per row).
  should_not_contain(base, "add-provider-form")
  should_not_contain(base, "provider-form")
  let adding =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.AddToggled))
    |> view_string
  should.be_true(string.contains(adding, "API key (optional)"))
  let editing =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> step(
      ui.Settings(ui_settings.EditToggled("p1", "https://bifrost/v1", True)),
    )
    |> view_string
  // The key field is write-only: it starts EMPTY (blank = keep) even for
  // a provider that HAS a key — has_key is the only key fact rendered.
  // Wave 7 re-critique R7: label carries "(optional)", placeholder drops the
  // duplicated stored-key sentence, and the persistent key-hint carries the
  // blank-keeps / text-replaces explanation.
  should.be_true(string.contains(editing, "API key (optional)"))
  should.be_true(string.contains(editing, "Enter a new API key"))
  should.be_true(string.contains(editing, "A key is stored (encrypted at rest)"))
  should.be_true(string.contains(editing, "value=\"bifrost\""))
  should.be_false(string.contains(editing, "value=\"sk-"))
}

/// The rendered text of the first `.thread-sub` span in a view string —
/// empty when no row subtitle rendered. Subtitle assertions compare it
/// whole, so a subtitle that silently dropped its age (or grew a
/// provider/model prefix back) fails loudly instead of merely not
/// matching a negative contains.
fn first_thread_sub(html: String) -> String {
  case string.split_once(html, "class=\"thread-sub\">") {
    Error(_) -> ""
    Ok(#(_, rest)) ->
      case string.split_once(rest, "</span>") {
        Error(_) -> ""
        Ok(#(text, _)) -> text
      }
  }
}

pub fn view_thread_subtitle_omits_provider_model_test() {
  let html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.ThreadsLoaded([summary("s-1", False)]))
    |> view_string
  let expected_time =
    "<time class=\"ts-compact\" data-compact=\"true\" data-epoch=\"0\" datetime=\"1970-01-01T00:00:00Z\" title=\"1970-01-01T00:00:00Z\">"
    <> ui.rel_time(timing.wall_now_s(), 0)
    <> "</time>"
  // #107 + Wave 3 F28: the bot-less subtitle IS the live-aging compact <time>
  // alone — compared whole against rel_time at (nearly) the same instant.
  should.equal(first_thread_sub(html), expected_time)
  let lagging =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False)]))
    |> view_string
  should.equal(first_thread_sub(lagging), expected_time)
}

// ---------------------------------------------------------------------------
// Settings view (relocation from the sidebar; per-client)
// ---------------------------------------------------------------------------

pub fn settings_closed_by_default_test() {
  let model = new_model()
  model.view |> should.equal(ui.ChatView)
  model.settings_manual |> should.be_false
  // The chat shell renders the header toggle but no provider surface.
  let html = model |> view_string
  should.be_true(string.contains(html, "id=\"settings\""))
  should.be_false(string.contains(html, "providers-panel"))
  should.be_false(string.contains(html, "provider-row"))
}

pub fn settings_auto_opens_on_empty_provider_list_test() {
  // Fresh database: the empty provider list opens the settings view by
  // itself — the guided first-run path the always-visible sidebar panel
  // used to provide. Idempotent on repeated empty refreshes.
  let model = new_model() |> step(ui.ProvidersLoaded([]))
  model.view |> should.equal(ui.SettingsView)
  let again = step(model, ui.ProvidersLoaded([]))
  again.view |> should.equal(ui.SettingsView)
}

pub fn view_jump_latest_button_test() {
  // The "jump to latest" control is server-rendered structure only, and
  // inert by construction: hidden up front (a fresh view opens at the
  // bottom; Lustre SSR sorts attributes), no event handler, and none of
  // the old repo's inline `onclick` script. It is a sibling AFTER #log,
  // inside #log-wrap, so it never lands in the log's aria-live region
  // (with a thread selected and an empty transcript the log renders the
  // F5 empty-state note inside the centered `.conversation` column F6
  // puts in #log, which is why the log is no longer bare).
  new_model()
  |> step(ui.ThreadsLoaded([summary("s-1", False)]))
  |> step(ui.Select("s-1"))
  |> view_string
  |> should_contain(
    "<div id=\"log-wrap\"><div id=\"log\">"
    <> "<div class=\"conversation\"><div class=\"note empty-state\">Send a message to "
    <> "start — tool calls and reasoning will render here</div></div></div>"
    <> "<button aria-label=\"Jump to latest\" hidden id=\"jump-latest\" "
    <> "type=\"button\">↓</button></div>",
  )
  should.be_false(string.contains(new_model() |> view_string, "onclick"))
}

pub fn settings_manual_close_beats_auto_open_test() {
  // A user who deliberately closes the settings page is not pulled back
  // on the next (still empty) refresh — the create_auto latch pattern.
  let model =
    new_model()
    |> step(ui.ProvidersLoaded([]))
    |> step(ui.SettingsToggled)
  model.view |> should.equal(ui.ChatView)
  model.settings_manual |> should.be_true
  let again = step(model, ui.ProvidersLoaded([]))
  again.view |> should.equal(ui.ChatView)
}

pub fn settings_header_button_flips_label_test() {
  let chat = new_model() |> view_string
  should.be_true(string.contains(chat, ">Settings<"))
  let open = new_model() |> step(ui.SettingsToggled) |> view_string
  should.be_true(string.contains(open, ">Back to chat<"))
  // The settings page renders — and the chat subtree STAYS MOUNTED
  // (hidden via CSS): the composer's uncontrolled textarea must survive
  // the view swap, or an unsent draft would be destroyed by a settings
  // peek (the element keeps its value while merely hidden).
  should.be_true(string.contains(open, "id=\"settings-page\""))
  should.be_true(string.contains(open, "id=\"composer\""))
  should.be_true(string.contains(open, "settings-mode"))
}

pub fn settings_tabs_render_bots_first_by_default_test() {
  // The page is a left tab rail (Bots / Providers) beside the category
  // sections. BOTH sections stay in the DOM — the inactive one carries
  // `hidden`, mirroring the forms — so uncontrolled inputs keep typed
  // values across tab switches. Bots comes first and is the default tab
  // once providers exist; first-run empty-provider auto-open routes to
  // Providers directly.
  let html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> view_string
  should.be_true(string.contains(html, "id=\"settings-nav\""))
  should.be_true(string.contains(html, "id=\"tab-bots\""))
  should.be_true(string.contains(html, "id=\"tab-providers\""))
  // Bots precedes Providers in the settings nav list.
  let assert Ok(#(_, after_bots)) = string.split_once(html, "id=\"tab-bots\"")
  should.be_true(string.contains(after_bots, "id=\"tab-providers\""))
  // The pressed state and the `.on` class name the default tab (Bots),
  // and the sections' visibility follows it.
  should.be_true(string.contains(
    html,
    "class=\"settings-tab on\" id=\"tab-bots\"",
  ))
  should.be_false(string.contains(html, "hidden id=\"bots-panel\""))
  should.be_true(string.contains(html, "hidden id=\"providers-panel\""))

  // First-run auto-open (no providers yet) lands on Providers instead.
  let first_run = new_model() |> step(ui.ProvidersLoaded([]))
  first_run.view |> should.equal(ui.SettingsView)
  first_run.settings.tab |> should.equal(ui_settings.ProvidersTab)
  let first_run_html = view_string(first_run)
  should.be_true(string.contains(
    first_run_html,
    "class=\"settings-tab on\" id=\"tab-providers\"",
  ))
  should.be_false(string.contains(
    first_run_html,
    "hidden id=\"providers-panel\"",
  ))
  should.be_true(string.contains(first_run_html, "hidden id=\"bots-panel\""))
}

pub fn settings_tab_switch_flips_visibility_test() {
  let html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.ProvidersTab)))
    |> view_string
  // The sections swap visibility; both stay mounted.
  should.be_true(string.contains(html, "hidden id=\"bots-panel\""))
  should.be_false(string.contains(html, "hidden id=\"providers-panel\""))
  should.be_true(string.contains(
    html,
    "class=\"settings-tab on\" id=\"tab-providers\"",
  ))
}

pub fn settings_tab_switch_stands_forms_down_test() {
  // Switching tabs stands every open form/editor/confirm down. The
  // update rules only ever let ONE transient be active at a time (the
  // one-form-per-page mutual exclusion), so a single setup cannot arm
  // all six at once — the switch is exercised once from EACH state,
  // with a precondition assert that the setup actually armed it, so a
  // mutual-exclusion change that breaks reachability fails here
  // instead of passing vacuously.
  let base =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
  let providers = ui.Settings(ui_settings.TabSelected(ui_settings.ProvidersTab))

  let with_add = step(base, ui.Settings(ui_settings.AddToggled))
  with_add.settings.open |> should.be_true
  assert_settings_transients_down(step(with_add, providers))

  let with_edit =
    step(
      base,
      ui.Settings(ui_settings.EditToggled("p1", "https://bifrost/v1", True)),
    )
  with_edit.settings.edit |> should.equal(Some("p1"))
  assert_settings_transients_down(step(with_edit, providers))

  let with_confirm = step(base, ui.Settings(ui_settings.DeleteRequested("p1")))
  with_confirm.settings.confirm |> should.equal(Some("p1"))
  assert_settings_transients_down(step(with_confirm, providers))

  let with_bot_add =
    step(base, ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
  with_bot_add.settings.bots_open |> should.be_true
  assert_settings_transients_down(step(with_bot_add, providers))

  let with_bot_edit =
    step(
      base,
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
  with_bot_edit.settings.bot_edit |> should.equal(Some("b1"))
  assert_settings_transients_down(step(with_bot_edit, providers))

  let with_bot_confirm =
    step(base, ui.Settings(ui_settings.BotDeleteRequested("b1")))
  with_bot_confirm.settings.bot_confirm |> should.equal(Some("b1"))
  assert_settings_transients_down(step(with_bot_confirm, providers))
}

/// Every settings transient (both sections) is down after a tab
/// switch, and the tab landed on Providers.
fn assert_settings_transients_down(m: ui.Model) -> Nil {
  m.settings.tab |> should.equal(ui_settings.ProvidersTab)
  m.settings.open |> should.be_false
  m.settings.edit |> should.be_none
  m.settings.confirm |> should.be_none
  m.settings.bots_open |> should.be_false
  m.settings.bot_edit |> should.be_none
  m.settings.bot_confirm |> should.be_none
  // The combobox slot goes down with the forms.
  m.settings.bot_alias_provider |> should.be_none
  // The discard guard (Wave 6 F1) and the delete confirm's reference
  // ask (F5) are dialog transients too.
  m.settings.dialog_dirty |> should.be_false
  m.settings.discard_pending |> should.be_none
  m.settings.confirm_refs_for |> should.be_none
}

pub fn settings_tab_reclick_is_noop_test() {
  // Clicking the tab you are already on does nothing: a stray double
  // click must not close a form you are mid-way through.
  let model =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
  let same =
    step(model, ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
  same.settings.tab |> should.equal(ui_settings.BotsTab)
  same.settings.bots_open |> should.be_true
  same.settings.bot_edit |> should.be_none
}

pub fn provider_test_button_state_machine_test() {
  let base =
    new_model() |> step(ui.ProvidersLoaded([prov("p1", "a", True, True)]))
  let requested = step(base, ui.Settings(ui_settings.TestRequested("p1")))
  requested.settings.models
  |> should.equal(one_test("p1", ui_settings.ModelsLoading("p1")))
  let ok =
    step(
      requested,
      ui.Settings(ui_settings.ModelsLoaded("p1", ["smart", "fast"])),
    )
  ok.settings.models
  |> should.equal(one_test("p1", ui_settings.ModelsOk("p1", ["smart", "fast"])))
  // A failed test keeps the registry's fixed reason text.
  let failed =
    step(
      requested,
      ui.Settings(ui_settings.TestFailed("p1", "provider is disabled")),
    )
  failed.settings.models
  |> should.equal(one_test(
    "p1",
    ui_settings.ModelsFailed("p1", "provider is disabled"),
  ))
  // A LATE reply for a superseded request cannot clobber the newer
  // result: only the request that is still loading accepts its reply.
  let stale =
    step(ok, ui.Settings(ui_settings.TestFailed("p2", "late failure")))
  stale.settings.models
  |> should.equal(one_test("p1", ui_settings.ModelsOk("p1", ["smart", "fast"])))
}

/// The per-provider test state (`F14`) as a single-entry dict: the
/// assertions above only pin one row's slot.
fn one_test(
  id: String,
  state: ui_settings.ModelsState,
) -> dict.Dict(String, ui_settings.ModelsState) {
  dict.from_list([#(id, state)])
}

pub fn view_renders_models_status_under_its_row_test() {
  let html =
    new_model()
    |> step(
      ui.ProvidersLoaded([
        prov("p1", "first", True, True),
        prov("p2", "second", True, False),
      ]),
    )
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TestRequested("p2")))
    |> step(ui.Settings(ui_settings.TestRequested("p1")))
    |> step(ui.Settings(ui_settings.ModelsLoaded("p1", ["smart", "fast"])))
    // p2's superseded request replies late — it must be ignored.
    |> step(ui.Settings(ui_settings.TestFailed("p2", "late failure")))
    |> view_string
  // The settled result renders under its own row (Lustre sorts attrs,
  // so data-provider-id precedes class on the row div) — between p1's
  // row start and p2's row.
  let first_at = position_of(html, "data-provider-id=\"p1\"")
  let second_at = position_of(html, "data-provider-id=\"p2\"")
  let ok_at = position_of(html, "OK · models: smart, fast")
  should.be_true(first_at < ok_at && ok_at < second_at)
  // With per-row slots (`F14`), p2's failure is its OWN request's
  // settled reply — it renders under p2's row instead of being
  // discarded as "superseded", and no loading marker remains.
  let failed_at = position_of(html, "Failed · late failure")
  should.be_true(second_at < failed_at)
  should.be_false(string.contains(html, "models-status loading"))
}

pub fn provider_tests_run_in_parallel_test() {
  // `F14`: independent rows test in parallel — the second Test no
  // longer displaces the first's loading marker (the old single slot
  // rendered only the most recent request).
  let html =
    new_model()
    |> step(
      ui.ProvidersLoaded([
        prov("p1", "first", True, True),
        prov("p2", "second", True, False),
      ]),
    )
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TestRequested("p1")))
    |> step(ui.Settings(ui_settings.TestRequested("p2")))
    |> view_string
  should.equal(
    count_occurrences(
      html,
      "class=\"models-status loading\" role=\"status\">Testing…</div>",
    ),
    2,
  )
}

pub fn provider_mutation_failure_shows_in_settings_test() {
  // The user is ON the settings page when a mutation fails, so the
  // reason must render there — the chat-log note (OpFailed signal) is
  // the transcript copy, not the only feedback.
  let model =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(
      ui.Settings(ui_settings.MutateFailed(
        "provider name already exists",
        Some(ui_settings.ProviderNameField),
      )),
    )
  model.settings.last_error
  |> should.equal(Some("provider name already exists"))
  model
  |> view_string
  |> should_contain("provider operation failed: provider name already exists")
  // The next successful mutation clears it (the chat-log transcript
  // note stays by design; the settings-page element is what clears).
  let cleared = step(model, ui.Settings(ui_settings.Mutated("bifrost")))
  cleared.settings.last_error |> should.equal(None)
  cleared |> view_string |> should_not_contain("settings-error")
}

pub fn providers_emptied_later_does_not_reopen_settings_test() {
  // The auto-open fires on the connection's FIRST provider load only:
  // a list that becomes empty later (external deletes + refresh) must
  // not hijack an in-progress chat view into settings.
  let model =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "a", True, True)]))
    |> step(ui.ProvidersLoaded([]))
  model.view |> should.equal(ui.ChatView)
  // The first-run rule still holds when the first load IS empty.
  let fresh = new_model() |> step(ui.ProvidersLoaded([]))
  fresh.view |> should.equal(ui.SettingsView)
}

fn position_of(haystack: String, needle: String) -> Int {
  case string.split_once(haystack, needle) {
    Ok(#(before, _)) -> string.length(before)
    Error(_) -> -1
  }
}

pub fn settings_view_escapes_hostile_text_test() {
  // Provider names and model aliases are hostile text: everything the
  // settings page renders is an inert Lustre text node.
  let html =
    new_model()
    |> step(
      ui.ProvidersLoaded([
        prov("p1", "<script>alert(1)</script>", True, True),
      ]),
    )
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TestRequested("p1")))
    |> step(
      ui.Settings(
        ui_settings.ModelsLoaded("p1", ["<img src=x onerror=alert(2)>"]),
      ),
    )
    |> view_string
  should.be_true(string.contains(html, "&lt;script&gt;"))
  should.be_false(string.contains(html, "<script>alert"))
  should.be_true(string.contains(html, "&lt;img"))
  should.be_false(string.contains(html, "<img src="))
}

// ---------------------------------------------------------------------------
// Bot model combobox (Settings → Bots): live aliases suggest over free entry
// ---------------------------------------------------------------------------

pub fn bot_model_combobox_scopes_and_lists_test() {
  // Opening the add form scopes the combobox to the first provider and
  // fetches its live list; the reply settles the per-provider cache and
  // renders as a suggestion list anchored inside the field's wrap.
  let model =
    new_model()
    |> step(
      ui.ProvidersLoaded([
        prov("p1", "bifrost", True, True),
        prov("p2", "other", True, True),
      ]),
    )
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
  model.settings.bot_alias_provider |> should.equal(option.Some("p1"))
  model.settings.bot_aliases
  |> dict.get("p1")
  |> should.equal(Ok(ui_settings.AliasLoading))

  let loaded =
    step(
      model,
      ui.Settings(
        ui_settings.BotAliasesLoaded("p1", [
          openai.ModelInfo("smart", None),
          openai.ModelInfo("fast", None),
        ]),
      ),
    )
  loaded.settings.bot_aliases
  |> dict.get("p1")
  |> should.equal(
    Ok(
      ui_settings.AliasOk([
        openai.ModelInfo("smart", None),
        openai.ModelInfo("fast", None),
      ]),
    ),
  )

  let html = view_string(loaded)
  // The decoration: a select-style chevron class, the browser's own
  // history/autofill popup suppressed, and a hint naming the source —
  // the popup reads as our data, not the browser's suggestions.
  should.be_true(string.contains(html, "class=\"combo\""))
  should.be_true(string.contains(html, "autocomplete=\"off\""))
  should.be_true(string.contains(html, "Live suggestions: bifrost model list"))
  // The suggestions are OUR list (no native datalist): server-rendered
  // options inside the field's wrap, carrying the alias in data-value
  // for the combobox script to fill on pick.
  should.be_true(string.contains(html, "class=\"combo-wrap\""))
  should.be_true(string.contains(html, "class=\"combo-list\""))
  should.be_true(string.contains(html, "data-value=\"smart\""))
  should.be_true(string.contains(html, "data-value=\"fast\""))
  // No editor is open, so the page renders exactly one list (the add
  // form's): split on the class and count the pieces.
  string.split(html, "class=\"combo-list\"")
  |> list.length
  |> should.equal(2)
}

pub fn bot_alias_cache_invalidated_on_provider_mutation_test() {
  // A provider edit/disable lands through the same connection that
  // cached its alias list: the cache must not outlive the mutation, or
  // re-selecting the provider would show the pre-edit list forever.
  let model =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
    |> step(
      ui.Settings(
        ui_settings.BotAliasesLoaded("p1", [openai.ModelInfo("smart", None)]),
      ),
    )
  model.settings.bot_aliases
  |> dict.get("p1")
  |> should.equal(Ok(ui_settings.AliasOk([openai.ModelInfo("smart", None)])))

  let mutated = step(model, ui.Settings(ui_settings.Mutated("bifrost")))
  mutated.settings.bot_aliases |> dict.size |> should.equal(0)
  mutated.settings.bot_alias_provider |> should.be_none

  // Re-selecting refetches instead of trusting the dropped entry.
  let repicked =
    step(mutated, ui.Settings(ui_settings.BotAddProviderPicked("p1")))
  repicked.settings.bot_aliases
  |> dict.get("p1")
  |> should.equal(Ok(ui_settings.AliasLoading))
}

pub fn bot_model_combobox_provider_switch_rescopes_test() {
  // Switching the open form's provider re-scopes the combobox and
  // fetches the new provider; the old list must not survive into it.
  let model =
    new_model()
    |> step(
      ui.ProvidersLoaded([
        prov("p1", "bifrost", True, True),
        prov("p2", "other", True, True),
      ]),
    )
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
    |> step(
      ui.Settings(
        ui_settings.BotAliasesLoaded("p1", [openai.ModelInfo("smart", None)]),
      ),
    )

  let switched =
    step(model, ui.Settings(ui_settings.BotAddProviderPicked("p2")))
  switched.settings.bot_alias_provider |> should.equal(option.Some("p2"))
  switched.settings.bot_aliases
  |> dict.get("p2")
  |> should.equal(Ok(ui_settings.AliasLoading))

  // A late reply for the superseded provider is dropped (its cache
  // entry already settled) — the Test control's stale-reply rule.
  let late =
    step(
      switched,
      ui.Settings(
        ui_settings.BotAliasesLoaded("p1", [openai.ModelInfo("late", None)]),
      ),
    )
  late.settings.bot_aliases
  |> dict.get("p1")
  |> should.equal(Ok(ui_settings.AliasOk([openai.ModelInfo("smart", None)])))

  // The new provider's reply lands and is the only thing suggested.
  let settled =
    step(
      late,
      ui.Settings(
        ui_settings.BotAliasesLoaded("p2", [openai.ModelInfo("fast", None)]),
      ),
    )
  let html = view_string(settled)
  should.be_true(string.contains(html, "data-value=\"fast\""))
  should_not_contain(html, "data-value=\"smart\"")
  should_not_contain(html, "data-value=\"late\"")
}

pub fn bot_model_combobox_failure_note_test() {
  // A failed fetch degrades to a chevron-less plain field (`F3`): the
  // hint names the fixed reason and offers Retry; a later re-selection
  // retries (a fresh Loading entry).
  let model =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
    |> step(
      ui.Settings(ui_settings.BotAliasesFailed("p1", "provider is disabled")),
    )
  let html = view_string(model)
  should.be_true(string.contains(
    html,
    "Could not load the model list (provider is disabled) — type the model manually.",
  ))
  should.be_true(string.contains(
    html,
    "aria-label=\"Retry fetching the model list\"",
  ))
  // No dropdown affordance on a dead scope: chevron-less class, no
  // combobox role, no aria-controls pointing at a list that never
  // renders, and no suggestion popup.
  should.be_true(string.contains(html, "class=\"combo combo-plain\""))
  should.be_false(string.contains(html, "role=\"combobox\""))
  should.be_false(string.contains(html, "add-bot-model-list"))
  model.settings.bot_aliases
  |> dict.get("p1")
  |> should.equal(Ok(ui_settings.AliasFailed("provider is disabled")))

  let retried = step(model, ui.Settings(ui_settings.BotAddProviderPicked("p1")))
  retried.settings.bot_aliases
  |> dict.get("p1")
  |> should.equal(Ok(ui_settings.AliasLoading))

  // The dedicated Retry action (`F3`) refetches the scoped provider
  // without touching the form: the cache entry goes back to Loading.
  let retried_again = step(model, ui.Settings(ui_settings.BotAliasesRetry))
  retried_again.settings.bot_aliases
  |> dict.get("p1")
  |> should.equal(Ok(ui_settings.AliasLoading))
  // Retry with NO scoped provider is a no-op: close the form first (the
  // Cancel clears the slot), then Retry must leave the cached entry
  // untouched — there is nothing to re-scope (cubic PR review).
  let closed = step(retried_again, ui.Settings(ui_settings.BotAddCancelled))
  closed.settings.bot_alias_provider |> should.be_none
  let no_scope = step(closed, ui.Settings(ui_settings.BotAliasesRetry))
  no_scope.settings.bot_alias_provider |> should.be_none
  no_scope.settings.bot_aliases
  |> dict.get("p1")
  |> should.equal(Ok(ui_settings.AliasLoading))
}

pub fn bot_model_combobox_empty_list_drops_affordance_test() {
  // A settled EMPTY list is a success, not a failure: no Retry, but the
  // dropdown affordance still drops — an empty popup can never open.
  let html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
    |> step(ui.Settings(ui_settings.BotAliasesLoaded("p1", [])))
    |> view_string
  should.be_true(string.contains(
    html,
    "The provider reports no models — type the model manually.",
  ))
  should.be_false(string.contains(html, "class=\"combo\""))
  should.be_false(string.contains(html, "role=\"combobox\""))
  should.be_false(string.contains(html, "Retry"))
}

pub fn bot_edit_model_combobox_scopes_to_bot_provider_test() {
  // The inline editor scopes the combobox to the bot's own provider
  // (the select's preselected value), rendering the list inside that
  // row's wrap.
  let model =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Writer", "", None)]))
    |> step(ui.SettingsToggled)
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
  model.settings.bot_alias_provider |> should.equal(option.Some("p1"))

  let html =
    step(
      model,
      ui.Settings(
        ui_settings.BotAliasesLoaded("p1", [openai.ModelInfo("smart", None)]),
      ),
    )
    |> view_string
  should.be_true(string.contains(html, "data-value=\"smart\""))
  should.be_true(string.contains(html, "Live suggestions: bifrost"))
}

pub fn bot_model_combobox_hostile_aliases_escape_test() {
  // Model aliases come from the provider (hostile by contract): the
  // suggestion list's labels are inert Lustre text nodes AND the
  // data-value attribute the combobox script reads on pick is an
  // escaped attribute value — the script does getAttribute (no HTML
  // parsing), so a quote-bearing alias must arrive escaped in both
  // places or not at all.
  let html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
    |> step(
      ui.Settings(
        ui_settings.BotAliasesLoaded("p1", [
          openai.ModelInfo("<img src=x onerror=alert(2)>", None),
          openai.ModelInfo("x\" onmouseover=\"alert(1)", None),
        ]),
      ),
    )
    |> view_string
  should.be_true(string.contains(html, "&lt;img src=x onerror=alert(2)&gt;"))
  should.be_true(string.contains(html, "x&quot; onmouseover=&quot;alert(1)"))
  should.be_true(string.contains(
    html,
    "data-value=\"x&quot; onmouseover=&quot;alert(1)\"",
  ))
  should_not_contain(html, "<img src=x")
  should_not_contain(html, "onmouseover=\"alert(1)\"")
}

// ---------------------------------------------------------------------------
// Reasoning (chain of thought)
// ---------------------------------------------------------------------------

pub fn reasoning_streams_into_thinking_block_test() {
  let model =
    new_model()
    |> step(ui.UserEcho("hi", None, None))
    |> step(ui.Reasoning("step "))
    |> step(ui.Reasoning("one"))
  model.thinking |> should.equal(Some("step one"))
  model.streaming |> should.be_true
  let html = model |> view_string
  should_contain(html, "turn reasoning live")
  // The live block is open, right in the serialized markup (a boolean
  // True attribute renders bare; False renders nothing).
  should_contain(html, "turn reasoning live\" open>")
  should_contain(html, "thinking…")
  should_contain(html, "step one")
  // The body's class under the live details is the page shell's follow
  // hook (`autoscroll_js` in nexus/page tracks
  // `details.turn.reasoning.live > .reasoning-body`, its own 40vh scroll
  // container): a rename here silently stops the live trace following
  // itself, so the whole element is pinned.
  should_contain(
    html,
    "<details class=\"turn reasoning live\" open><summary class=\"reasoning-label\">thinking…</summary><div class=\"reasoning-body\">step one</div></details>",
  )
}

pub fn first_token_commits_reasoning_above_text_test() {
  let model =
    new_model()
    |> step(ui.UserEcho("hi", None, None))
    |> step(ui.Reasoning("chain"))
    |> step(ui.Token("answer"))
    |> step(ui.TurnDone(None))
  model.thinking |> should.equal(None)
  model.bubble |> should.equal(None)
  // ReasoningLine was pushed before AssistantLine, so it renders above it.
  model.log
  |> log_shapes
  |> should.equal([
    ui.AssistantLine("answer", None),
    ui.ReasoningLine("chain"),
    ui.UserLine("hi", None, None),
  ])
  // …and the rendered log agrees: the collapsed reasoning block sits
  // above the assistant turn it preceded, not just first in the list.
  let html = model |> view_string
  let assert [before_assistant, ..] = string.split(html, "turn assistant")
  should_contain(before_assistant, "<details class=\"turn reasoning\">")
  // One label in both states: the committed chip says "thinking" too
  // (F8) — the chevrons around it are the summary marker and Pico's
  // details::after, never authored text.
  should_contain(before_assistant, "reasoning-label\">thinking</summary>")
}

pub fn reasoning_commits_before_tool_call_test() {
  let model =
    new_model()
    |> step(ui.UserEcho("hi", None, None))
    |> step(ui.Reasoning("need a tool"))
    |> step(ui.ToolCallAssembled("call_1", "echo", "{}", None))
  model.log
  |> should.equal([
    ui.ToolLine("call_1", "echo", "{}", ui.ToolRunning, None),
    ui.ReasoningLine("need a tool"),
    ui.UserLine("hi", None, None),
  ])
  model.thinking |> should.equal(None)
}

pub fn tool_call_fragment_without_text_defers_reasoning_test() {
  // Reasoning, then a tool-call fragment, then a stop before assembly:
  // the loop's stop path commits only non-empty text, so with no text
  // the server commits nothing — the display must not commit the
  // thinking buffer either (it defers to the assembly commit).
  let model =
    new_model()
    |> step(ui.UserEcho("hi", None, None))
    |> step(ui.Reasoning("reached for a tool"))
    |> step(ui.ToolCallDelta(0, Some("call_1"), Some("echo"), "{\"x\""))
    |> step(ui.TurnStopped(None))
  model.thinking |> should.equal(None)
  model.log |> should.equal([ui.UserLine("hi", None, None)])
}

pub fn tool_call_fragment_with_text_commits_reasoning_test() {
  // Text ahead of the fragments commits both immediately: a stop then
  // commits text + reasoning server-side, exactly like this display.
  let model =
    new_model()
    |> step(ui.UserEcho("hi", None, None))
    |> step(ui.Reasoning("reached for a tool"))
    |> step(ui.Token("partial"))
    |> step(ui.ToolCallDelta(0, Some("call_1"), Some("echo"), "{\"x\""))
    |> step(ui.TurnStopped(None))
  model.log
  |> log_shapes
  |> should.equal([
    ui.AssistantLine("partial", None),
    ui.ReasoningLine("reached for a tool"),
    ui.UserLine("hi", None, None),
  ])
  model.thinking |> should.equal(None)
}

pub fn replayed_reasoning_renders_collapsed_test() {
  let model =
    new_model()
    |> step(ui.ReasoningFull("the chain of thought"))
    |> step(ui.AssistantFull("the answer", None))
  let html = model |> view_string
  should_contain(html, "turn reasoning\"")
  should_not_contain(html, "thinking…")
  should_contain(html, "the chain of thought")
  // Collapsed in the markup itself: a live block carries a bare `open`
  // attribute, a replayed one must carry none at all.
  should_not_contain(html, "<details open")
  should_not_contain(html, "reasoning\" open")
}

pub fn view_groups_consecutive_chips_into_one_row_test() {
  // Collapsed chips flow like spans, not stacked blocks: committed
  // reasoning + tool cards share one .chip-row inside a collapsible
  // <details class="chip-group">, and an assistant turn ends the run.
  // Each chip keeps its exact card markup inside the row — the compaction
  // is the wrapper + CSS, not the chip itself.
  let model =
    new_model()
    |> step(ui.ReasoningFull("the chain"))
    |> step(ui.ToolCallAssembled("call_1", "web_search", "{}", None))
    |> step(ui.ToolResult("call_1", "web_search", True, "[]"))
    |> step(ui.AssistantFull("done", None))
  let html = model |> view_string
  // Multi-chip completed round wraps in a collapsed .chip-group with its
  // summary label and the shared .chip-row inside.
  should_contain(
    html,
    "<details class=\"chip-group\"><summary class=\"chip-group-label\">1 thinking · 1 tool</summary><div class=\"chip-row\"><details class=\"turn reasoning\">",
  )
  should_contain(
    html,
    "</details><button aria-label=\"web_search (completed)\" class=\"turn tool done\"",
  )
  // The assistant turn breaks the run: the group closes right before it.
  // Committed assistant turns render markdown (nexus/ui/markdown) and
  // carry the .md class that switches the bubble to block flow.
  should_contain(html, "</div></details><div class=\"turn assistant md\">")
}

pub fn view_chip_group_open_while_running_and_collapses_on_response_test() {
  // While the turn is streaming and before response text begins rendering,
  // the trailing multi-chip round stays open so every chip is visible.
  let running =
    new_model()
    |> step(ui.UserEcho("check it", None, None))
    |> step(ui.Reasoning("step 1"))
    |> step(ui.ToolCallAssembled("call_1", "web_search", "{}", None))
  let running_html = running |> view_string
  should_contain(
    running_html,
    "<details class=\"chip-group has-running\" open><summary class=\"chip-group-label\">1 thinking · 1 tool</summary><div class=\"chip-row\">",
  )

  // Invisible whitespace tokens do not collapse the round yet.
  let ws_only =
    running
    |> step(ui.ToolResult("call_1", "web_search", True, "[]"))
    |> step(ui.Token("  \n"))
  should_contain(ws_only |> view_string, "<details class=\"chip-group\" open>")

  // As soon as visible response text starts rendering, the round collapses
  // into a single expandable summary chip.
  let responding = ws_only |> step(ui.Token("Here is the answer"))
  let responding_html = responding |> view_string
  should_contain(
    responding_html,
    "<details class=\"chip-group\"><summary class=\"chip-group-label\">1 thinking · 1 tool</summary><div class=\"chip-row\">",
  )
  should_not_contain(responding_html, "chip-group\" open")
  should_contain(
    responding_html,
    "</div></details><div class=\"turn assistant\">",
  )

  // After TurnDone, the round remains collapsed ahead of the committed turn.
  let done_html = responding |> step(ui.TurnDone(None)) |> view_string
  should_contain(done_html, "<details class=\"chip-group\"><summary")
  should_not_contain(done_html, "chip-group\" open")
}

pub fn view_single_chip_stays_bare_chip_row_test() {
  // Wrapping a single chip in another expandable chip adds a tap for zero
  // space saved: single-chip runs stay a bare .chip-row.
  let model =
    new_model()
    |> step(ui.ToolCallAssembled("call_1", "web_search", "{}", None))
    |> step(ui.ToolResult("call_1", "web_search", True, "[]"))
    |> step(ui.AssistantFull("done", None))
  let html = model |> view_string
  should_not_contain(html, "chip-group")
  should_contain(
    html,
    "<div class=\"chip-row\"><button aria-label=\"web_search (completed)\"",
  )
}

pub fn view_earlier_chip_group_stays_collapsed_while_later_round_runs_test() {
  // An earlier multi-chip round followed by an assistant message stays
  // collapsed even while a later round in the same thread is running.
  let model =
    new_model()
    |> step(ui.ReasoningFull("round 1"))
    |> step(ui.ToolCallAssembled("call_1", "web_search", "{}", None))
    |> step(ui.ToolResult("call_1", "web_search", True, "[]"))
    |> step(ui.AssistantFull("intermediate", None))
    |> step(ui.Reasoning("round 2"))
    |> step(ui.ToolCallAssembled("call_2", "web_fetch", "{}", None))
  let html = model |> view_string
  // Round 1 is collapsed; round 2 is open and marked has-running.
  should_contain(
    html,
    "<details class=\"chip-group\"><summary class=\"chip-group-label\">1 thinking · 1 tool</summary>",
  )
  should_contain(
    html,
    "<details class=\"chip-group has-running\" open><summary class=\"chip-group-label\">1 thinking · 1 tool</summary>",
  )
}

pub fn chip_group_summary_and_failed_class_test() {
  let model =
    new_model()
    |> step(ui.ToolCallAssembled("call_1", "web_search", "{}", None))
    |> step(ui.ToolResult("call_1", "web_search", True, "ok"))
    |> step(ui.ToolCallAssembled("call_2", "web_fetch", "{}", None))
    |> step(ui.ToolResult("call_2", "web_fetch", False, "boom"))
    |> step(ui.AssistantFull("sorry", None))
  let html = model |> view_string
  should_contain(
    html,
    "<details class=\"chip-group has-failed\"><summary class=\"chip-group-label\">2 tools · 1 failed</summary>",
  )
  ui.chip_group_summary([
    ui.ReasoningLine("a"),
    ui.ReasoningLine("b"),
  ])
  |> should.equal("2 thinking")
}

pub fn view_keeps_live_thinking_outside_chip_rows_test() {
  // The live thinking block renders open and full-width — it must stay a
  // bare element after the committed chips' row, never folded in as a
  // collapsed chip.
  let model =
    new_model()
    |> step(ui.ReasoningFull("committed chain"))
    |> step(ui.Reasoning(" still streaming"))
  let html = model |> view_string
  should_contain(
    html,
    "<div class=\"chip-row\"><details class=\"turn reasoning\">",
  )
  // The row closes and the live block follows OUTSIDE it.
  should_contain(html, "</div><details class=\"turn reasoning live\" open>")
  should_not_contain(html, "chip-row\"><details class=\"turn reasoning live\"")
  should_contain(html, "thinking…")
}

pub fn reasoning_only_turn_discards_thinking_on_done_test() {
  let model =
    new_model()
    |> step(ui.UserEcho("hi", None, None))
    |> step(ui.Reasoning("never finished"))
    |> step(ui.TurnDone(None))
  // The server committed nothing (no empty assistant messages), so the
  // display rolls the uncommitted thinking back with the turn.
  model.thinking |> should.equal(None)
  model.log |> should.equal([ui.UserLine("hi", None, None)])
}

pub fn whitespace_assistant_commit_renders_no_pill_test() {
  // The live commit path: a model streams bare newlines as its text
  // beside tool calls. The loop commits that text server-side (it is not
  // empty), but markdown renders it to nothing — an AssistantLine for it
  // would be an empty tinted pill (the "empty response bubble" glitch).
  // The reasoning it preceded still commits, exactly as the transcript
  // carries it, and no pill renders live.
  let model =
    new_model()
    |> step(ui.UserEcho("hi", None, None))
    |> step(ui.Reasoning("thinking out loud"))
    |> step(ui.Token("\n\n"))
    |> step(ui.ToolCallDelta(0, Some("call_1"), Some("http_fetch"), "{}"))
  // The bubble committed (and was skipped) at the tool-call boundary.
  model.bubble |> should.equal(None)
  let model = step(model, ui.TurnDone(None))
  model.log
  |> should.equal([
    ui.ReasoningLine("thinking out loud"),
    ui.UserLine("hi", None, None),
  ])
  let html = model |> view_string
  should_contain(html, "turn reasoning")
  should_not_contain(html, "turn assistant md\"></div>")
}

pub fn whitespace_assistant_replay_renders_no_pill_test() {
  // Replay must skip the same shapes the live commit skips, so a reload
  // cannot resurrect the pill (and cannot drop a real line either).
  let model =
    new_model()
    |> step(ui.AssistantFull("\n\n", None))
    |> step(ui.AssistantFull("the real answer", None))
  model.log |> should.equal([ui.AssistantLine("the real answer", None)])
  let html = model |> view_string
  should_contain(html, "the real answer")
  should_not_contain(html, "turn assistant md\"></div>")
}

pub fn live_bubble_waits_for_visible_text_test() {
  // The streaming bubble stays hidden while its text renders to nothing,
  // decided by the SAME rule the commit path applies (see
  // live_bubble_follows_the_commit_render_rule_test for the
  // whitespace-vs-render distinction).
  let model =
    new_model()
    |> step(ui.UserEcho("hi", None, None))
    |> step(ui.Token("  \n"))
  model.bubble_hidden |> should.equal(True)
  let html = model |> view_string
  should_not_contain(html, "turn assistant")
  let model = step(model, ui.Token("Hello"))
  model.bubble_hidden |> should.equal(False)
  let html = model |> view_string
  should_contain(html, "turn assistant")
  should_contain(html, "Hello")
}

pub fn live_bubble_follows_the_commit_render_rule_test() {
  // The live bubble's visibility uses the SAME render-empty decision as
  // the commit and replay paths — not a whitespace approximation. A lone
  // footnote definition is trim-NONEMPTY but renders to nothing, so it
  // must stay hidden live (a whitespace check would show it, then the
  // commit would drop it — the exact live/replay divergence this fix
  // closes). Once visible, the decision never flips back: the bubble
  // only grows, and a text that already renders blocks keeps them.
  let model =
    new_model()
    |> step(ui.UserEcho("hi", None, None))
    |> step(ui.Token("[^1]: note"))
  model.bubble_hidden |> should.equal(True)
  let html = model |> view_string
  should_not_contain(html, "turn assistant")
  let model = step(model, ui.Token("\n\nanswer body"))
  model.bubble_hidden |> should.equal(False)
  let html = model |> view_string
  should_contain(html, "turn assistant")
  // And the commit path drops the same shapes on the replay side.
  let model = step(model, ui.TurnDone(None))
  model.log
  |> log_shapes
  |> should.equal([
    ui.AssistantLine("[^1]: note\n\nanswer body", None),
    ui.UserLine("hi", None, None),
  ])
}

pub fn failed_turn_rolls_back_reasoning_test() {
  let model =
    new_model()
    |> step(ui.UserEcho("hi", None, None))
    |> step(ui.Reasoning("doomed"))
    |> step(ui.Token("partial"))
    // The reason shape the loop actually emits (OCR Wave 6 classification
    // reads the structured prefix).
    |> step(ui.TurnFailed("non-200 response: 500: upstream exploded", None))
  model.log
  |> should.equal([
    ui.AlertLine(
      text: "turn failed: non-200 response: 500: upstream exploded",
      detail: Some("Partial output was rolled back."),
      actions: [
        ui.AlertRetrySend("hi"),
        ui.AlertOpenSettings(Some(ui_settings.ProvidersTab)),
      ],
    ),
    ui.UserLine("hi", None, None),
  ])
  model.thinking |> should.equal(None)
  model.bubble |> should.equal(None)
}

pub fn view_escapes_reasoning_content_test() {
  let model =
    new_model()
    |> step(ui.ReasoningFull("<script>alert(1)</script>"))
  let html = model |> view_string
  should_not_contain(html, "<script>alert(1)</script>")
  should_contain(html, "&lt;script&gt;")
}

pub fn from_thread_event_maps_reasoning_test() {
  ui.from_thread_event(thread.Reasoning("bit"))
  |> should.equal(ui.Reasoning("bit"))
  ui.from_thread_event(thread.ReasoningFull("whole"))
  |> should.equal(ui.ReasoningFull("whole"))
}

// ---------------------------------------------------------------------------
// Utility-titles P3 (§6): MetaUpdated → sidebar refresh, hostile title inert
// ---------------------------------------------------------------------------

/// A model-generated title is hostile model output: it renders as a
/// Lustre TEXT node in the sidebar row — escaped, never markup.
pub fn view_escapes_hostile_title_test() {
  let hostile =
    thread.ThreadSummary(
      ..summary("s-1", False),
      title: "<script>alert(1)</script>",
    )
  let html =
    new_model()
    |> step(ui.ThreadsLoaded([hostile]))
    |> view_string
  should_contain(html, "&lt;script&gt;")
  should_not_contain(html, "<script>alert")
  // The payload reaches the DOM as inert data — the full escaped text.
  should_contain(html, "&lt;script&gt;alert(1)&lt;/script&gt;")
}

/// A model-generated TAG is hostile model output too (utility-tags
/// plan §5): chips render it as a Lustre TEXT node — escaped, inert,
/// never markup — in both the button label and its `title` attribute.
/// The `MetaUpdated` payload itself never reaches the DOM at all: the
/// refresh re-reads the registry, so the summary's tags are what render.
pub fn view_escapes_hostile_model_tags_in_chips_test() {
  let hostile =
    thread.ThreadSummary(..summary("s-1", False), title: "ok title", tags: [
      "<script>alert(1)</script>",
      "work",
    ])
  let html =
    new_model()
    |> step(ui.ThreadsLoaded([hostile]))
    |> step(
      ui.MetaUpdated(Some("<b>ignored</b>"), ["<script>payload</script>"]),
    )
    |> view_string
  // The chip payload reaches the DOM as inert data — the full escaped
  // text, in the label and the escaped `title` attribute both.
  should_contain(html, "&lt;script&gt;alert(1)&lt;/script&gt;")
  should_contain(html, "Filter by &lt;script&gt;")
  should_not_contain(html, "<script>alert")
  // The MetaUpdated event's own payload never renders anywhere.
  should_not_contain(html, "ignored")
  should_not_contain(html, "payload")
  // A benign chip renders beside the hostile one, unharmed.
  should_contain(html, "Filter by work")
}

/// `MetaUpdated` nudges the sidebar through the SAME threads_effect a
/// `TurnDone` uses — asserted against a REAL Lustre server-component
/// runtime over REAL (offline) registries: after the nudge, a reconcile
/// carrying the registry's CURRENT title reaches the socket. The event's
/// own payload is deliberately NOT the real title — the refresh must
/// re-read the registry, never trust the broadcast.
pub fn meta_updated_refreshes_sidebar_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)

  // Real registries over the offline seams — the refresh effect calls
  // both, so a dead subject would crash the runtime's actor.
  let assert Ok(started_providers) =
    provider_registry.start_with_model_fetcher(
      test_config(),
      seam,
      process.new_name("nexus_ui_providers"),
      fn(_endpoint) { Error(openai.Transport("offline test")) },
    )
  let bots_name = process.new_name("nexus_ui_bots")
  let assert Ok(started_bots) =
    bot_registry.start(
      seam,
      bots_name,
      fn(names) { Ok(names) },
      fn(servers) { Ok(servers) },
      fn() { bot_registry.ToolCatalog([]) },
    )
  let bots = started_bots.data
  let providers = started_providers.data
  let factory_name = process.new_name("nexus_ui_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(started_registry) =
    thread_registry.start_with_toolset(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_ui_registry"),
      seam,
      toolset(unused_turn_runner),
      // The corpus seam: never asked here (the fake runner refuses), pure
      // so the boot stays offline.
      fn() { [] },
      fixture_resolver(),
      // Bots P3c: the delivery wrapper's sender-name ask resolves this
      // name at ask time — the SAME name this harness started the bot
      // registry under.
      bots_name,
      dict.new(),
      dict.new(),
    )
  let registry = started_registry.data

  // A titled thread, so the sidebar has something to refresh.
  let assert Ok(record) =
    thread_registry.create_with_toolset(
      registry,
      new_thread(store_mock.fixture_provider_id, "alias-1"),
      toolset(unused_turn_runner),
    )
  should.be_true(thread_registry.auto_title(registry, record.id, "Before"))

  // One per-connection runtime, started exactly like the /ws socket
  // handler does, with a test-owned client subject as the socket.
  let assert Ok(runtime) =
    lustre.start_server_component(
      ui_runtime.app(),
      ui.Flags(
        principal: test_admin_principal(),
        registry: registry,
        providers: providers,
        bots: bots,
        plugins: stub_plugins(),
        mcp: stub_mcp(),
        projects: stub_projects(),
        skills: stub_skills(),
        schedules: None,
        default_timezone: "UTC",
        models_timeout_ms: 60_000,
        thread: None,
        settings_tab: None,
        store: seam,
        pair_base: "http://127.0.0.1:8080",
      ),
    )
  let client = process.new_subject()
  server_component.register_subject(client)
  |> lustre.send(to: runtime)

  // The sidebar first renders the current title (init's effects landed).
  let _ = wait_for_patch(client, "Before", 40)

  // The title changes server-side, BEHIND this client's back.
  should.be_true(thread_registry.set_title(registry, record.id, "After"))

  lustre.send(
    to: runtime,
    message: lustre.dispatch(ui.MetaUpdated(Some("EVENT-PAYLOAD"), [])),
  )

  // A reconcile carrying the re-read title reaches the socket — and the
  // event's payload never does.
  let seen = wait_for_patch(client, "After", 40)
  should.be_false(string.contains(seen, "EVENT-PAYLOAD"))
}

/// A send into a previous-day conversation must move its sidebar row up
/// to Today the MOMENT the message lands — not when the reply finishes.
/// The thread bumps its activity at the send itself (the user message
/// commits on append, even if the turn later fails), and the send path
/// refreshes the sidebar from the registry, so the row re-buckets while
/// the turn is still running. Pinned over a REAL runtime and registries:
/// the turn's runner parks until long after the test ends, so no
/// TurnDone refresh can produce the observed signal — with the refresh
/// gone from the send path, the row sits under Yesterday until the
/// (never-arriving) reply.
pub fn send_moves_previous_day_row_into_today_immediately_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)

  // Seed the previous-day conversation through the store seam: the row
  // first, then one committed user message — so the send below is NOT
  // the first message (the auto-title branch always refreshed; this pins
  // the path that did not) — then age the row back to yesterday (Commit
  // stamps recency with the wall clock). Exactly 86_400, never more: the
  // bucket is calendar-day arithmetic (day_index = epoch / 86_400), so a
  // longer offset crosses a second UTC day boundary whenever the test
  // runs within that excess after midnight UTC — 86_400 lands exactly one
  // boundary back at any wall-clock time and still renders "1d".
  let yesterday = timing.wall_now_s() - 86_400
  let assert Ok(Nil) =
    seam.insert_thread(
      store.StoredSummary(
        id: "s-old",
        provider_id: store_mock.fixture_provider_id,
        model: "alias-1",
        meta: thread.ThreadMeta(
          title: "Resumed chat",
          title_source: thread.ManualTitle,
          pinned: False,
          archived: False,
          tags: [],
          tags_manual: [],
          tags_source: thread.AutoTags,
          bot_id: None,
          parent_thread_id: None,
          project_slug: None,
          schedule_id: None,
          read_only: False,
          created_at: yesterday,
        ),
        toolset: thread_registry.plain_entries(
          tools.default_names(test_config()),
        ),
        skills: [],
        workspace_root: None,
        workspaces: None,
        roster: None,
        last_active_at: yesterday,
        message_count: 1,
        context_window: None,
        last_context_tokens: None,
        workspace_net: bot.NetNone,
        workspace_domains: [],
      ),
      "test system prompt",
    )
  seam.commit(
    "s-old",
    transcript.new("alias-1", "test system prompt")
      |> transcript.append_user("yesterday's question"),
  )
  store_mock.set_last_active(mock, "s-old", yesterday)

  // Real registries over the offline seams — the refresh effect calls
  // both, so a dead subject would crash the runtime's actor. The turn
  // runner parks on its cancel subject: the reply never finishes here.
  let assert Ok(started_providers) =
    provider_registry.start_with_model_fetcher(
      test_config(),
      seam,
      process.new_name("nexus_ui_providers_row"),
      fn(_endpoint) { Error(openai.Transport("offline test")) },
    )
  let bots_name = process.new_name("nexus_ui_bots")
  let assert Ok(started_bots) =
    bot_registry.start(
      seam,
      bots_name,
      fn(names) { Ok(names) },
      fn(servers) { Ok(servers) },
      fn() { bot_registry.ToolCatalog([]) },
    )
  let bots = started_bots.data
  let providers = started_providers.data
  let factory_name = process.new_name("nexus_ui_factory_row")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(started_registry) =
    thread_registry.start_with_toolset(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_ui_registry_row"),
      seam,
      toolset(parked_runner),
      // The corpus seam: never asked here (the fake runner refuses), pure
      // so the boot stays offline.
      fn() { [] },
      fixture_resolver(),
      // Bots P3c: the delivery wrapper's sender-name ask resolves this
      // name at ask time — the SAME name this harness started the bot
      // registry under.
      bots_name,
      dict.new(),
      dict.new(),
    )
  let registry = started_registry.data

  // A today thread, so the Today bucket exists before the send: the old
  // row must move INTO it, jumping above it by recency.
  let assert Ok(_today) =
    thread_registry.create(
      registry,
      new_thread(store_mock.fixture_provider_id, "alias-1"),
    )

  // The connection re-opens the previous-day thread (the /ws route's
  // persisted selection).
  let assert Ok(runtime) =
    lustre.start_server_component(
      ui_runtime.app(),
      ui.Flags(
        principal: test_admin_principal(),
        registry: registry,
        providers: providers,
        bots: bots,
        plugins: stub_plugins(),
        mcp: stub_mcp(),
        projects: stub_projects(),
        skills: stub_skills(),
        schedules: None,
        default_timezone: "UTC",
        models_timeout_ms: 60_000,
        thread: Some("s-old"),
        settings_tab: None,
        store: seam,
        pair_base: "http://127.0.0.1:8080",
      ),
    )
  let client = process.new_subject()
  server_component.register_subject(client)
  |> lustre.send(to: runtime)

  // The connect cascade settles with the old row under Yesterday — its
  // subtitle age reads "1d" inside a compact `<time class="ts-compact">`
  // child of `.thread-sub` (Wave 3 F28).
  let before = collect_until_quiet(client, 10, 10, "")
  should.be_true(string.contains(before, "Yesterday"))
  should.be_true(string.contains(
    before,
    "\"1d\",\"kind\":2}],\"attributes\":[{\"value\":\"ts-compact\"",
  ))

  lustre.send(
    to: runtime,
    message: lustre.dispatch(ui.SendRequested("hello again")),
  )

  // While the reply is still parked, the row re-buckets into Today: its
  // subtitle age flips to "just now" inside `<time class="ts-compact">`
  // beside the bot provenance prefix.
  let after = collect_until_quiet(client, 10, 10, "")
  should.be_true(string.contains(after, "hello again"))
  should.be_true(string.contains(after, "\"Fixture · \""))
  should.be_true(string.contains(
    after,
    "\"just now\",\"kind\":2}],\"attributes\":[{\"value\":\"ts-compact\"",
  ))
}

/// Regression (bogus "no provider configured" note): the connect-time
/// alias effect used to dispatch `NoProviders` whenever the model had no
/// *selected* provider — always true before the first provider load
/// lands — so EVERY fresh connection logged "no provider configured —
/// add one in Settings" even with a provider configured, and nothing
/// ever removed the line. The note must fire only when a provider LOAD
/// concludes no enabled provider exists. Asserted against a REAL
/// per-connection runtime over REAL (offline) registries, so the whole
/// connect cascade runs: the create panel must offer the fixture
/// provider, and the note must never reach the client.
pub fn connect_with_configured_provider_never_notes_no_provider_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)

  let assert Ok(started_providers) =
    provider_registry.start_with_model_fetcher(
      test_config(),
      seam,
      process.new_name("nexus_ui_providers"),
      fn(_endpoint) { Error(openai.Transport("offline test")) },
    )
  let bots_name = process.new_name("nexus_ui_bots")
  let assert Ok(started_bots) =
    bot_registry.start(
      seam,
      bots_name,
      fn(names) { Ok(names) },
      fn(servers) { Ok(servers) },
      fn() { bot_registry.ToolCatalog([]) },
    )
  let bots = started_bots.data
  let providers = started_providers.data
  let factory_name = process.new_name("nexus_ui_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(started_registry) =
    thread_registry.start_with_toolset(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_ui_registry"),
      seam,
      toolset(unused_turn_runner),
      // The corpus seam: never asked here (the fake runner refuses), pure
      // so the boot stays offline.
      fn() { [] },
      fixture_resolver(),
      // Bots P3c: the delivery wrapper's sender-name ask resolves this
      // name at ask time — the SAME name this harness started the bot
      // registry under.
      bots_name,
      dict.new(),
      dict.new(),
    )
  let registry = started_registry.data

  // One per-connection runtime, started exactly like the /ws socket
  // handler does: the connect-time effect batch runs for real against
  // the registries above.
  let assert Ok(runtime) =
    lustre.start_server_component(
      ui_runtime.app(),
      ui.Flags(
        principal: test_admin_principal(),
        registry: registry,
        providers: providers,
        bots: bots,
        plugins: stub_plugins(),
        mcp: stub_mcp(),
        projects: stub_projects(),
        skills: stub_skills(),
        schedules: None,
        default_timezone: "UTC",
        models_timeout_ms: 60_000,
        thread: None,
        settings_tab: None,
        store: seam,
        pair_base: "http://127.0.0.1:8080",
      ),
    )
  let client = process.new_subject()
  server_component.register_subject(client)
  |> lustre.send(to: runtime)

  // The whole connect cascade (provider load, thread load) settles
  // before anything is asserted. The provider's masked metadata is
  // rendered by the SETTINGS page only, so the view flip proves
  // `ProvidersLoaded` landed: open Settings, collect again, and the
  // fixture row in the SAME stream is the verdict anchor — the note's
  // absence across the whole stream is a verdict, not a stall.
  lustre.send(to: runtime, message: lustre.dispatch(ui.SettingsToggled))
  let seen = collect_until_quiet(client, 10, 10, "")

  // The configured provider is offered (its row + the keyless badge;
  // patches are element JSON, so plain substrings are the anchors)…
  should.be_true(string.contains(seen, "fixture"))
  should.be_true(string.contains(seen, "keyless"))
  // …and the bogus note never reached the client.
  should.be_false(string.contains(seen, "no provider configured"))
}

fn unused_turn_runner(
  _endpoint,
  _tr,
  _cancel,
  _delivery,
  _environment,
  _call_context,
  _skills,
  _on_event,
) -> thread.TurnOutcome {
  thread.StreamErrored("no turn expected in this test")
}

/// Parks on the thread's cancel subject until long after any test ends —
/// the stand-in for a reply that is still streaming. Whatever a test
/// observes while a turn runs this runner cannot have come from the
/// turn's own commit.
fn parked_runner(
  _endpoint,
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
  let _ = process.selector_receive(selector, 60_000)
  thread.StreamStopped(tr, None)
}

/// Emits one distinctive token delta then completes. The stream the
/// thread-switch regression test must prove never reaches the client
/// after the client switched away from its thread.
fn leak_runner(
  _endpoint,
  tr,
  _cancel,
  _delivery,
  _environment,
  _call_context,
  _skills,
  on_event: fn(loop.LoopEvent) -> Nil,
) -> thread.TurnOutcome {
  on_event(loop.StreamEvent(openai.TokenDelta("LEAK-TOKEN")))
  thread.StreamDone(
    stream_stats(),
    transcript.append_assistant(tr, "LEAK-TOKEN"),
  )
}

fn stream_stats() -> openai.StreamStats {
  openai.StreamStats(
    ttft_ms: Some(12),
    duration_ms: 345,
    token_deltas: 1,
    reasoning_deltas: 0,
    tool_call_deltas: 0,
    events_parsed: 3,
    decode_errors: 0,
    saw_done: True,
    usage: None,
  )
}

/// Poll until the thread's turn is over, so a "never reached the client"
/// assertion is a verdict on the whole turn rather than a race.
fn wait_until_idle(subject: process.Subject(thread.Msg), attempts: Int) -> Nil {
  case thread.describe(subject).streaming {
    False -> Nil
    True if attempts <= 0 -> Nil
    True -> {
      process.sleep(50)
      wait_until_idle(subject, attempts - 1)
    }
  }
}

/// Regression (cross-thread stream contamination): the component keeps
/// ONE thread-event subject per connection, and a thread switch used to
/// Join that subject to the new thread WITHOUT detaching it from the old
/// one — so a turn streamed into the old thread kept fanning out to the
/// shared subject and rendered its tokens into the new thread's view.
/// Asserted against a REAL per-connection runtime over REAL (offline)
/// registries: switch A -> B, then stream a whole turn into A and prove
/// nothing of it reaches the client.
pub fn thread_switch_drops_left_thread_stream_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)

  let assert Ok(started_providers) =
    provider_registry.start_with_model_fetcher(
      test_config(),
      seam,
      process.new_name("nexus_ui_providers_leak"),
      fn(_endpoint) { Error(openai.Transport("offline test")) },
    )
  let bots_name = process.new_name("nexus_ui_bots")
  let assert Ok(started_bots) =
    bot_registry.start(
      seam,
      bots_name,
      fn(names) { Ok(names) },
      fn(servers) { Ok(servers) },
      fn() { bot_registry.ToolCatalog([]) },
    )
  let bots = started_bots.data
  let providers = started_providers.data
  let factory_name = process.new_name("nexus_ui_factory_leak")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(started_registry) =
    thread_registry.start_with_toolset(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_ui_registry_leak"),
      seam,
      toolset(leak_runner),
      fn() { [] },
      fixture_resolver(),
      // Bots P3c: the delivery wrapper's sender-name ask resolves this
      // name at ask time — the SAME name this harness started the bot
      // registry under.
      bots_name,
      dict.new(),
      dict.new(),
    )
  let registry = started_registry.data

  let assert Ok(a) =
    thread_registry.create(
      registry,
      new_thread(store_mock.fixture_provider_id, "smart"),
    )
  let assert Ok(b) =
    thread_registry.create(
      registry,
      new_thread(store_mock.fixture_provider_id, "smart"),
    )

  // The connection boots bound to thread A (the /ws route's persisted
  // selection), exactly like a reload into a streaming thread.
  let assert Ok(runtime) =
    lustre.start_server_component(
      ui_runtime.app(),
      ui.Flags(
        principal: test_admin_principal(),
        registry: registry,
        providers: providers,
        bots: bots,
        plugins: stub_plugins(),
        mcp: stub_mcp(),
        projects: stub_projects(),
        skills: stub_skills(),
        schedules: None,
        default_timezone: "UTC",
        models_timeout_ms: 60_000,
        thread: Some(a.id),
        settings_tab: None,
        store: seam,
        pair_base: "http://127.0.0.1:8080",
      ),
    )
  let client = process.new_subject()
  server_component.register_subject(client)
  |> lustre.send(to: runtime)

  // Let the connect cascade (join A + loads) settle.
  let _ = collect_until_quiet(client, 4, 4, "")

  // Switch to B: the Leave detaches the subject from A (fan-out hygiene);
  // the per-event id filter carries the correctness half.
  lustre.send(to: runtime, message: lustre.dispatch(ui.Select(b.id)))
  let _ = collect_until_quiet(client, 4, 4, "")

  // Stream a whole turn into A — the thread the client just left.
  let assert Ok(subject_a) = thread_registry.get(registry, a.id)
  should.equal(thread.send_message(subject_a, "leak"), thread.Sent)
  wait_until_idle(subject_a, 40)

  // Nothing of A's stream reaches the client: with the bug, A's UserEcho
  // and Token events rendered straight into B's view.
  let seen = collect_until_quiet(client, 10, 10, "")
  should.be_false(string.contains(seen, "leak"))
  should.be_false(string.contains(seen, "LEAK-TOKEN"))
}

/// The `MetaUpdated` pass-through, end to end. A delivery from a foreign
/// thread (id AND generation foreign to the current visit) must reach
/// the update and trigger the sidebar refresh. The refresh is observable
/// because the registry's truth changed WITHOUT any broadcast first — a
/// registry rename fans nothing out (the acting client refreshes via its
/// own reply path) — so the only way "FRESH-TITLE" can reach the client
/// is the foreign delivery's refresh. The event's own decoy title must
/// never appear: the arm re-fetches truth, it does not trust payloads.
pub fn meta_updated_from_other_thread_refreshes_sidebar_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)

  let assert Ok(started_providers) =
    provider_registry.start_with_model_fetcher(
      test_config(),
      seam,
      process.new_name("nexus_ui_providers_meta"),
      fn(_endpoint) { Error(openai.Transport("offline test")) },
    )
  let bots_name = process.new_name("nexus_ui_bots")
  let assert Ok(started_bots) =
    bot_registry.start(
      seam,
      bots_name,
      fn(names) { Ok(names) },
      fn(servers) { Ok(servers) },
      fn() { bot_registry.ToolCatalog([]) },
    )
  let bots = started_bots.data
  let providers = started_providers.data
  let factory_name = process.new_name("nexus_ui_factory_meta")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(started_registry) =
    thread_registry.start_with_toolset(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_ui_registry_meta"),
      seam,
      toolset(unused_turn_runner),
      fn() { [] },
      fixture_resolver(),
      // Bots P3c: the delivery wrapper's sender-name ask resolves this
      // name at ask time — the SAME name this harness started the bot
      // registry under.
      bots_name,
      dict.new(),
      dict.new(),
    )
  let registry = started_registry.data

  let assert Ok(a) =
    thread_registry.create(
      registry,
      new_thread(store_mock.fixture_provider_id, "smart"),
    )

  let assert Ok(runtime) =
    lustre.start_server_component(
      ui_runtime.app(),
      ui.Flags(
        principal: test_admin_principal(),
        registry: registry,
        providers: providers,
        bots: bots,
        plugins: stub_plugins(),
        mcp: stub_mcp(),
        projects: stub_projects(),
        skills: stub_skills(),
        schedules: None,
        default_timezone: "UTC",
        models_timeout_ms: 60_000,
        thread: Some(a.id),
        settings_tab: None,
        store: seam,
        pair_base: "http://127.0.0.1:8080",
      ),
    )
  let client = process.new_subject()
  server_component.register_subject(client)
  |> lustre.send(to: runtime)

  // Let the connect cascade settle, then change the sidebar's truth
  // silently: no refresh has run, so the client still shows the old view.
  let _ = collect_until_quiet(client, 4, 4, "")
  should.be_true(thread_registry.set_title(registry, a.id, "FRESH-TITLE"))

  // A foreign thread's MetaUpdated passes the filter and triggers the
  // refresh that carries the new truth to the client.
  lustre.send(
    to: runtime,
    message: lustre.dispatch(ui.ThreadScoped(
      "s-other",
      999,
      ui.MetaUpdated(Some("HACKED"), []),
    )),
  )
  let seen = wait_for_patch(client, "FRESH-TITLE", 40)
  should.be_true(string.contains(seen, "FRESH-TITLE"))

  // The foreign payload's own title is decoy data — never rendered.
  let rest = collect_until_quiet(client, 5, 5, "")
  should.be_false(string.contains(seen <> rest, "HACKED"))
}

/// The offline stand-in for the boot resolver (same as the golden suite).
fn fixture_resolver() -> thread_registry.ResolveProvider {
  fn(id) {
    case id == store_mock.fixture_provider_id {
      True ->
        Ok(openai.Endpoint(
          base_url: "https://provider.example/v1",
          api_key: None,
          sse_first_response_timeout_ms: 1000,
          stream_idle_timeout_ms: 1000,
        ))
      False -> Error(thread_registry.ProviderUnknown)
    }
  }
}

/// The common creation request shape: a bot-sourced pin (every thread is
/// bot-sourced now — the id is provenance only here), config-default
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

/// Config for the real registries: valid key material (the provider
/// registry decrypt-validates at boot), otherwise test defaults.
/// Wrap a fake turn runner in the toolset bundle the registry seams now
/// carry (#76): the default specs of the test config, named by their own
/// wire names. The utility side refuses — these tests drive turns through
/// the turn runner only.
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
    utility_enabled: True,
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

/// Receive client messages until `limit` consecutive 200 ms quiet
/// intervals pass with no traffic, returning the concatenated JSON —
/// for NEGATIVE assertions ("this string never reaches the client"):
/// unlike `wait_for_patch`, which stops at the first match, this keeps
/// every patch so an assertion can rule a string out across the whole
/// stream. Every received patch RESETS the quiet budget to `limit`:
/// quiet gaps between a cascade's patches must not erode the budget,
/// or collection could stop while the cascade is still producing.
fn collect_until_quiet(
  client: process.Subject(server_component.ClientMessage(ui.Msg)),
  limit: Int,
  remaining: Int,
  acc: String,
) -> String {
  case process.receive(client, 200) {
    Error(_) ->
      case remaining {
        0 -> acc
        _ -> collect_until_quiet(client, limit, remaining - 1, acc)
      }
    Ok(message) -> {
      let text =
        server_component.client_message_to_json(message)
        |> json.to_string
      collect_until_quiet(client, limit, limit, acc <> text)
    }
  }
}

/// Receive client messages until one carries `needle`, returning its JSON.
/// A quiet 200 ms interval retries — renders land asynchronously — and
/// only `attempts` exhausted quiet intervals is the failure under test.
fn wait_for_patch(
  client: process.Subject(server_component.ClientMessage(ui.Msg)),
  needle: String,
  attempts: Int,
) -> String {
  case attempts {
    0 -> panic as { "patch never arrived: " <> needle }
    _ ->
      case process.receive(client, 200) {
        Error(_) -> wait_for_patch(client, needle, attempts - 1)
        Ok(message) -> {
          let text =
            server_component.client_message_to_json(message)
            |> json.to_string
          case string.contains(text, needle) {
            True -> text
            False -> wait_for_patch(client, needle, attempts - 1)
          }
        }
      }
  }
}

// ---------------------------------------------------------------------------
// Bots plan P1: settings Bots section, start-from-bot picker, provenance
// ---------------------------------------------------------------------------

fn bot_row(
  id: String,
  name: String,
  description: String,
  prompt: option.Option(String),
) -> bot.Bot {
  bot.Bot(
    id: id,
    name: name,
    description: description,
    provider_id: "p1",
    model: "smart",
    system_prompt: prompt,
    tools: None,
    mcp_servers: [],
    allow_inbound: True,
    created_at: 0,
    updated_at: 0,
    context_window: None,
    workspace_mode: bot.WorkspaceThread,
    workspace_net: bot.NetNone,
    workspace_domains: [],
    skill_mode: bot.SkillsSelected,
    skill_ids: [],
  )
}

/// Same row shape with an explicit toolset (bots plan P2's display).
fn bot_row_with_tools(
  id: String,
  name: String,
  description: String,
  prompt: option.Option(String),
  tools: option.Option(List(String)),
) -> bot.Bot {
  bot.Bot(..bot_row(id, name, description, prompt), tools: tools)
}

/// Same row shape with the inbound gate set (bots plan P3a's display).
fn bot_row_inbound(
  id: String,
  name: String,
  description: String,
  prompt: option.Option(String),
  allow_inbound: Bool,
) -> bot.Bot {
  bot.Bot(
    ..bot_row(id, name, description, prompt),
    allow_inbound: allow_inbound,
  )
}

/// The Bots section renders beside Providers, mirroring the provider
/// rows — and everything bot-fed is HOSTILE TEXT: names, descriptions,
/// and prompt previews escape as Lustre text nodes, never innerHTML.
pub fn view_settings_bots_section_test() {
  let html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(
      ui.BotsLoaded([
        bot_row(
          "b1",
          "<script>alert(1)</script>",
          "desc with \"quotes\"",
          Some("prompt <b>bold</b>"),
        ),
      ]),
    )
    |> step(ui.SettingsToggled)
    |> view_string
  should.be_true(string.contains(html, ">Bots<"))
  should.be_true(string.contains(html, "bot-row"))
  // The hostile name and prompt preview are ESCAPED text nodes.
  should.be_true(string.contains(html, "&lt;script&gt;alert(1)&lt;/script&gt;"))
  should.be_true(string.contains(html, "prompt &lt;b&gt;bold&lt;/b&gt;"))
  should_not_contain(html, "<script>alert(1)</script>")
  // Add/Edit editors stay unmounted until opened; opening renders them inline.
  should_not_contain(html, "add-bot-form")
  let adding =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Writer", "", Some("be terse"))]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
    |> view_string
  should.be_true(string.contains(adding, "add-bot-form"))
  should.be_true(string.contains(adding, ">Add bot<"))
  let editing =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Writer", "", Some("be terse"))]))
    |> step(ui.SettingsToggled)
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> view_string
  should.be_true(string.contains(editing, ">Edit bot<"))
  should.be_true(string.contains(editing, "value=\"Writer\""))
  should.be_true(string.contains(editing, "be terse"))
}

/// The inbound gate toggle's two shapes (bots plan P3a's display): the
/// open gate renders the "Block" affordance, the closed one the "Allow"
/// affordance plus the "inbound off" badge, and the hostile name still
/// escapes as text.
pub fn view_settings_bots_inbound_toggle_test() {
  let html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(
      ui.BotsLoaded([
        bot_row("b1", "<script>alert(3)</script>", "", None),
        bot_row_inbound("b2", "quiet", "", None, False),
      ]),
    )
    |> step(ui.SettingsToggled)
    |> view_string
  // Both toggle shapes are in the list, one per row.
  should.be_true(string.contains(html, ">Block bot DMs<"))
  should.be_true(string.contains(html, ">Allow bot DMs<"))
  // The blocked gate's badge, mirroring the provider row's "off".
  should.be_true(string.contains(html, "bot DMs off"))
  // The hostile name is escaped text, never markup.
  should.be_true(string.contains(html, "&lt;script&gt;alert(3)&lt;/script&gt;"))
  should_not_contain(html, "<script>alert(3)</script>")
}

/// The toolset display (bots plan P2): the three states read distinctly
/// — default, chat-only, explicit list — and a payload-laden "tool name"
/// (reachable only through an unvalidated store seed, exactly the
/// hostile-text threat model) escapes as inert text.
pub fn view_settings_bots_tools_display_test() {
  let html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(
      ui.BotsLoaded([
        bot_row("b1", "default tools bot", "", None),
        bot_row_with_tools("b2", "chat only bot", "", None, Some([])),
        bot_row_with_tools(
          "b3",
          "tooled bot",
          "",
          None,
          Some([
            "http_fetch",
            "codemode",
          ]),
        ),
        bot_row_with_tools(
          "b4",
          "hostile tools bot",
          "",
          None,
          Some([
            "<script>alert(2)</script>",
          ]),
        ),
      ]),
    )
    |> step(ui.SettingsToggled)
    |> view_string
  should.be_true(string.contains(html, "default tools"))
  should.be_true(string.contains(html, "chat-only (no tools)"))
  // Wave 5 (F14): a custom toolset renders its names as tool chips in
  // the row (the Thread Info pane's chip language), not a joined line.
  should.be_true(string.contains(html, "class=\"info-tools\""))
  should.be_true(string.contains(html, "class=\"tool-chip\">http_fetch</span>"))
  should.be_true(string.contains(html, "class=\"tool-chip\">codemode</span>"))
  // The legacy joined line is gone, not merely unasserted (cubic PR
  // review: a renderer emitting both representations must fail here).
  should_not_contain(html, "tools: http_fetch, codemode")
  // The hostile "name" is escaped text, never markup.
  should.be_true(string.contains(html, "&lt;script&gt;alert(2)&lt;/script&gt;"))
  should_not_contain(html, "<script>alert(2)</script>")

  // The edit form prefills the comma-separated field and checks the
  // chat-only box for an empty set.
  let editing =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(
      ui.BotsLoaded([
        bot_row_with_tools(
          "b3",
          "tooled",
          "",
          None,
          Some([
            "http_fetch",
          ]),
        ),
      ]),
    )
    |> step(ui.SettingsToggled)
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b3",
          "p1",
          "smart",
          Some(["http_fetch"]),
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> view_string
  // The picker seeds the stored toolset: http_fetch renders as a
  // ticked box (the catalog has not landed in this offline view, so
  // the seeded ticks render alone over the loading note).
  should.be_true(string.contains(editing, "type=\"checkbox\""))
  should.be_true(string.contains(editing, "checked"))
  should.be_true(string.contains(editing, ">http_fetch<"))

  // Chat-only (Some([])) now seeds the Custom switch ON over an empty
  // grid — the retired chat-only checkbox is gone from the form.
  let editing_chat_only =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(
      ui.BotsLoaded([bot_row_with_tools("b2", "quiet", "", None, Some([]))]),
    )
    |> step(ui.SettingsToggled)
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b2",
          "p1",
          "smart",
          Some([]),
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> view_string
  should.be_true(string.contains(editing_chat_only, ">Custom tools<"))
  should.be_true(string.contains(editing_chat_only, "checked"))
  should_not_contain(editing_chat_only, "Chat only (no tools)")
}

/// The tool picker (issue #121): the settled catalog renders as
/// checkboxes under All/None toggles; ticks seed from the edited bot
/// and flip per box; All/None set/clear the whole selection; a kept
/// unknown name renders as a ticked "(not in catalog)" box with
/// hostile names as inert text; a failed fetch degrades to the
/// free-text field.
pub fn view_settings_bots_tool_picker_test() {
  let catalog =
    bot_registry.ToolCatalog([
      bot_registry.CatalogTool(
        name: "bot_message",
        title: "Send an async message to another bot",
        description: "Full bot_message LLM prompt",
        source: bot_registry.Builtin,
        is_default: True,
      ),
      bot_registry.CatalogTool(
        name: "codemode",
        title: "Run sandboxed Lua scripts",
        description: "Full codemode LLM prompt",
        source: bot_registry.Builtin,
        is_default: False,
      ),
      bot_registry.CatalogTool(
        name: "http_fetch",
        title: "Make raw HTTP requests",
        description: "Full http_fetch LLM prompt",
        source: bot_registry.Builtin,
        is_default: False,
      ),
      bot_registry.CatalogTool(
        name: "web_search",
        title: "Search the web via SearxNG",
        description: "Full web_search LLM prompt",
        source: bot_registry.Builtin,
        is_default: True,
      ),
    ])
  let base =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(
      ui.BotsLoaded([
        bot_row_with_tools("b1", "tooled", "", None, Some(["http_fetch"])),
        bot_row_with_tools(
          "b2",
          "stale",
          "",
          None,
          Some(["http_fetch", "<script>alert(2)</script>"]),
        ),
      ]),
    )
    |> step(ui.SettingsToggled)
  let open_b1 =
    ui.Settings(
      ui_settings.BotEditToggled(
        "b1",
        "p1",
        "smart",
        Some(["http_fetch"]),
        [],
        bot.SkillsSelected,
        [],
      ),
    )

  // The settled picker: four catalog boxes, the Custom switch (ON —
  // the edit seeded an explicit set), All/None controls, the seeded
  // tick the only ticked box.
  let settled =
    base
    |> step(open_b1)
    |> step(ui.Settings(ui_settings.BotToolsLoaded(catalog)))
    |> view_string
  should.be_true(string.contains(settled, ">Tools<"))
  should.be_true(string.contains(settled, ">All<"))
  should.be_true(string.contains(settled, ">None<"))
  should.be_true(string.contains(settled, ">bot_message<"))
  should.be_true(string.contains(settled, ">web_search<"))
  // Tool titles render beside names, full descriptions ride title= tooltips,
  // and built-in-only catalogs omit redundant group headings.
  should.be_true(string.contains(
    settled,
    ">Send an async message to another bot<",
  ))
  should.be_true(string.contains(settled, "title=\"Full codemode LLM prompt\""))
  should_not_contain(settled, ">Built-in<")
  // Only the active editor renders its picker (no hidden dialogs per row):
  // 1 ON switch + 1 ticked http_fetch = 2 checked attributes.
  should.equal(count_occurrences(settled, "checked"), 2)

  // All ticks everything, None clears back to the default-set state,
  // a single flip re-ticks one box.
  let all =
    base
    |> step(open_b1)
    |> step(ui.Settings(ui_settings.BotToolsLoaded(catalog)))
    |> step(ui.Settings(ui_settings.BotToolsAll))
    |> view_string
  should.equal(count_occurrences(all, "checked"), 5)

  let none_then_one =
    base
    |> step(open_b1)
    |> step(ui.Settings(ui_settings.BotToolsLoaded(catalog)))
    |> step(ui.Settings(ui_settings.BotToolsNone))
    |> step(ui.Settings(ui_settings.BotToolToggled("web_search")))
    |> view_string
  should.equal(count_occurrences(none_then_one, "checked"), 2)
  should.be_true(string.contains(none_then_one, ">web_search<"))

  // A kept stored-but-unknown name renders as a ticked "(not in
  // catalog)" box beside the catalog boxes; a hostile "name" is
  // escaped text, never markup.
  let stale =
    base
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b2",
          "p1",
          "smart",
          Some(["http_fetch", "<script>alert(2)</script>"]),
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> step(ui.Settings(ui_settings.BotToolsLoaded(catalog)))
    |> view_string
  should.equal(count_occurrences(stale, "checked"), 3)
  should.be_true(string.contains(stale, "(not in catalog)"))
  should.be_true(string.contains(stale, "&lt;script&gt;alert(2)&lt;/script&gt;"))
  should_not_contain(stale, "<script>alert(2)</script>")

  // Flipping the Custom switch OFF folds the grid: no boxes, no
  // All/None, just the default-set promise; the switch itself unticks.
  let folded =
    base
    |> step(open_b1)
    |> step(ui.Settings(ui_settings.BotToolsLoaded(catalog)))
    |> step(ui.Settings(ui_settings.BotToolsCustomToggled))
    |> view_string
  should.be_true(string.contains(folded, ">Custom tools<"))
  // The default-set hint names the living semantics (`F2`): it follows
  // the deployment and auto-includes later tools.
  should.be_true(string.contains(
    folded,
    "Follows this deployment&#39;s defaults: every built-in tool",
  ))
  // The collapsed preview (`F2`): the default set's names are readable
  // without flipping Custom — inert chips, zero checkboxes.
  should.be_true(string.contains(folded, "tool-defaults-preview"))
  should.be_true(string.contains(folded, "Preview the default set"))
  should_not_contain(folded, ">All<")
  // The picker's option grid is gone when folded. (The row's own tool
  // chip may still name http_fetch — Wave 5 F14 renders the bot's
  // toolset as chips in the card — so the picker-scoped selector, not
  // the bare name, is the assertion.)
  should_not_contain(folded, "tool-option-name")
  should.equal(count_occurrences(folded, "checked"), 0)

  // A failed fetch degrades to the free-text field (the combobox's
  // graceful-degradation rule), prefilled with the stored list.
  let degraded =
    base
    |> step(open_b1)
    |> step(ui.Settings(ui_settings.BotToolsFetchFailed))
    |> view_string
  should.be_true(string.contains(
    degraded,
    "Tool list unavailable — enter names, comma-separated.",
  ))
  should.be_true(string.contains(degraded, "value=\"http_fetch\""))
}

/// Issue #162: when plugins or MCP servers are present in the catalog,
/// the picker groups options by source (`Built-in`, `Plugin: <name>`,
/// `MCP: <server>`), renders each tool's title + full-description
/// tooltip, omits the title span cleanly when a tool has no title, and
/// escapes hostile payloads in titles, descriptions, and server names.
pub fn view_settings_bots_tool_picker_groups_and_escapes_test() {
  let huge_desc = string.repeat("z", 400)
  let catalog =
    bot_registry.ToolCatalog([
      bot_registry.CatalogTool(
        name: "example__echo",
        title: "Echo text back",
        description: huge_desc,
        source: bot_registry.Plugin("example"),
        is_default: False,
      ),
      bot_registry.CatalogTool(
        name: "example__xss",
        title: "<script>alert('title')</script>",
        description: "\"><img onerror=alert(1)>",
        source: bot_registry.Plugin("example"),
        is_default: False,
      ),
      bot_registry.CatalogTool(
        name: "example__silent",
        title: "",
        description: "",
        source: bot_registry.Plugin("example"),
        is_default: False,
      ),
      bot_registry.CatalogTool(
        name: "hostile__probe",
        title: "Probe",
        description: "",
        source: bot_registry.Plugin("</div><script>alert(3)</script>"),
        is_default: False,
      ),
      bot_registry.CatalogTool(
        name: "web_fetch",
        title: "Fetch a web page",
        description: "Full web_fetch description",
        source: bot_registry.Builtin,
        is_default: True,
      ),
    ])
  let rendered =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(
      ui.BotsLoaded([
        bot_row_with_tools(
          "b1",
          "tooled",
          "",
          None,
          Some(["web_fetch", "removed__tool"]),
        ),
      ]),
    )
    |> step(ui.SettingsToggled)
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          Some(["web_fetch", "removed__tool"]),
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> step(ui.Settings(ui_settings.BotToolsLoaded(catalog)))
    |> view_string

  should.be_true(string.contains(rendered, ">Built-in<"))
  should.be_true(string.contains(rendered, ">Plugin: example<"))
  should.be_true(string.contains(rendered, ">Not in catalog<"))
  should.be_true(string.contains(rendered, ">removed__tool<"))
  should.be_true(string.contains(rendered, ">Echo text back<"))
  should.be_true(string.contains(rendered, ">example__silent</span></span>"))
  // Hostile title, description (including double-quote attribute breakout),
  // and provider name are inert escaped text/attributes.
  should.be_true(string.contains(
    rendered,
    "&lt;script&gt;alert(&#39;title&#39;)&lt;/script&gt;",
  ))
  should.be_true(string.contains(
    rendered,
    "title=\"&quot;&gt;&lt;img onerror=alert(1)&gt;\"",
  ))
  should.be_true(string.contains(
    rendered,
    ">Plugin: &lt;/div&gt;&lt;script&gt;alert(3)&lt;/script&gt;<",
  ))
  should_not_contain(rendered, "<script>alert('title')</script>")
  should_not_contain(rendered, "\"><img onerror=alert(1)>")
  should_not_contain(rendered, "</div><script>alert(3)</script>")
  // Long descriptions are truncated in the DOM title= attribute so full
  // LLM prompts do not bloat every mounted form instance.
  should_not_contain(rendered, huge_desc)
  should.be_true(string.contains(
    rendered,
    "title=\"" <> string.repeat("z", 300) <> "…\"",
  ))
}

/// Occurrences of `needle` in `haystack` — the picker assertions count
/// `checked` attributes (lustre omits the false-boolean entirely, so
/// the count is exactly the ticked boxes).
fn count_occurrences(haystack: String, needle: String) -> Int {
  list.length(string.split(haystack, needle)) - 1
}

/// The picker's submit channel (issue #121, toggle edition), pinned
/// end-to-end over a REAL runtime and a REAL bot registry: flipping
/// the Custom switch ON unfolds the fetched catalog, ticking two boxes
/// and submitting creates a bot whose stored toolset is the TICKS in
/// catalog order; the switch ON with nothing ticked saves chat-only
/// (Some([])); the switch OFF saves the default set (None) regardless
/// of any stale ticks. The degraded free-text channel is the view
/// test's concern — this pins the three switch states landing in the
/// store.
pub fn bot_picker_submit_roundtrip_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)

  // Real registries over the offline seams — the add form's open
  // effect asks both (the alias fetch fails offline; the catalog
  // fetch settles from the canned closure).
  let assert Ok(started_providers) =
    provider_registry.start_with_model_fetcher(
      test_config(),
      seam,
      process.new_name("nexus_ui_providers"),
      fn(_endpoint) { Error(openai.Transport("offline test")) },
    )
  let bots_name = process.new_name("nexus_ui_bots")
  let assert Ok(started_bots) =
    bot_registry.start(
      seam,
      bots_name,
      fn(names) { Ok(names) },
      fn(servers) { Ok(servers) },
      fn() {
        bot_registry.ToolCatalog([
          bot_registry.CatalogTool(
            "bot_message",
            "Send an async message",
            "",
            bot_registry.Builtin,
            False,
          ),
          bot_registry.CatalogTool(
            "codemode",
            "Run Lua scripts",
            "",
            bot_registry.Builtin,
            False,
          ),
          bot_registry.CatalogTool(
            "http_fetch",
            "Raw HTTP requests",
            "",
            bot_registry.Builtin,
            False,
          ),
          bot_registry.CatalogTool(
            "web_search",
            "Search the web",
            "",
            bot_registry.Builtin,
            False,
          ),
        ])
      },
    )
  let bots = started_bots.data
  let providers = started_providers.data
  let factory_name = process.new_name("nexus_ui_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(started_registry) =
    thread_registry.start_with_toolset(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_ui_registry"),
      seam,
      toolset(unused_turn_runner),
      fn() { [] },
      fixture_resolver(),
      bots_name,
      dict.new(),
      dict.new(),
    )
  let registry = started_registry.data

  let assert Ok(runtime) =
    lustre.start_server_component(
      ui_runtime.app(),
      ui.Flags(
        principal: test_admin_principal(),
        registry: registry,
        providers: providers,
        bots: bots,
        plugins: stub_plugins(),
        mcp: stub_mcp(),
        projects: stub_projects(),
        skills: stub_skills(),
        schedules: None,
        default_timezone: "UTC",
        models_timeout_ms: 60_000,
        thread: None,
        settings_tab: None,
        store: seam,
        pair_base: "http://127.0.0.1:8080",
      ),
    )
  let client = process.new_subject()
  server_component.register_subject(client)
  |> lustre.send(to: runtime)

  // Open the settings page, then the add form: the catalog fetch
  // settles from the canned closure and the picker renders the four
  // names.
  lustre.send(to: runtime, message: lustre.dispatch(ui.SettingsToggled))
  lustre.send(
    to: runtime,
    message: lustre.dispatch(
      ui.Settings(
        ui_settings.BotAddToggled(Some(store_mock.fixture_provider_id)),
      ),
    ),
  )
  // OFF only the switch renders, so flip the Custom switch ON before
  // waiting for the unfolded picker.
  lustre.send(
    to: runtime,
    message: lustre.dispatch(ui.Settings(ui_settings.BotToolsCustomToggled)),
  )
  let _ = wait_for_patch(client, "bot_message", 40)

  // Tick http_fetch + codemode and submit — the stored toolset is the
  // ticks in CATALOG order (the envelope order of the resolved
  // schemas), not tick order.
  lustre.send(
    to: runtime,
    message: lustre.dispatch(
      ui.Settings(ui_settings.BotToolToggled("http_fetch")),
    ),
  )
  lustre.send(
    to: runtime,
    message: lustre.dispatch(
      ui.Settings(ui_settings.BotToolToggled("codemode")),
    ),
  )
  lustre.send(
    to: runtime,
    message: lustre.dispatch(
      ui.Settings(ui_settings.BotSubmitted(
        "Picker A",
        "",
        store_mock.fixture_provider_id,
        "smart",
        "",
        "",
        "",
        "thread",
        "none",
        "",
      )),
    ),
  )
  let _ = wait_for_patch(client, "Picker A", 40)

  // B: the switch still ON — None clears every tick, and saving with
  // nothing ticked is chat-only, Some([]).
  lustre.send(
    to: runtime,
    message: lustre.dispatch(
      ui.Settings(ui_settings.BotToolToggled("web_search")),
    ),
  )
  lustre.send(
    to: runtime,
    message: lustre.dispatch(ui.Settings(ui_settings.BotToolsNone)),
  )
  lustre.send(
    to: runtime,
    message: lustre.dispatch(
      ui.Settings(ui_settings.BotSubmitted(
        "Picker B",
        "",
        store_mock.fixture_provider_id,
        "smart",
        "",
        "",
        "",
        "thread",
        "none",
        "",
      )),
    ),
  )
  let _ = wait_for_patch(client, "Picker B", 40)
  // C: the switch flips OFF — the default set, regardless of any ticks
  // the folded picker still holds.
  lustre.send(
    to: runtime,
    message: lustre.dispatch(ui.Settings(ui_settings.BotToolsCustomToggled)),
  )
  lustre.send(
    to: runtime,
    message: lustre.dispatch(
      ui.Settings(ui_settings.BotSubmitted(
        "Picker C",
        "",
        store_mock.fixture_provider_id,
        "smart",
        "",
        "",
        "",
        "thread",
        "none",
        "",
      )),
    ),
  )
  let _ = wait_for_patch(client, "Picker C", 40)

  let rows = poll_bots(bots, 40)
  let assert [a, b, c] =
    list.filter(rows, fn(b) { b.id != store_mock.fixture_bot_id })
  a.name |> should.equal("Picker A")
  a.tools |> should.equal(Some(["codemode", "http_fetch"]))
  b.tools |> should.equal(Some([]))
  c.tools |> should.equal(None)
}

/// The inbound gate toggle, end to end over the real runtime (bots plan
/// P3a, issue #95): the click patches the gate closed through the bot
/// registry, and the mutation reply's reload re-renders the blocked
/// badge with the name still escaped. The harness's fixture bot is
/// filtered out of the exact-row assertions (seeding setup, not the row
/// under test).
pub fn settings_inbound_toggle_runtime_round_trip_test() {
  let #(registry, providers, bots) =
    start_offline_registries(
      fn(seam) {
        seam.insert_bot(
          bot.Bot(
            id: "b1",
            name: "<script>alert(3)</script>",
            description: "",
            provider_id: store_mock.fixture_provider_id,
            model: "alias-1",
            system_prompt: None,
            tools: None,
            mcp_servers: [],
            allow_inbound: True,
            created_at: 0,
            updated_at: 0,
            context_window: None,
            workspace_mode: bot.WorkspaceThread,
            workspace_net: bot.NetNone,
            workspace_domains: [],
            skill_mode: bot.SkillsSelected,
            skill_ids: [],
          ),
        )
      },
      fn(_endpoint) { Error(openai.Transport("offline test")) },
    )
  let #(runtime, client) = boot_create_runtime(registry, providers, bots)

  // The connect cascade loads providers, bots, and threads.
  let _connected = collect_until_quiet(client, 10, 10, "")

  // Open the settings panel so the Bots section is in the rendered tree.
  lustre.send(to: runtime, message: lustre.dispatch(ui.SettingsToggled))
  let _panel = collect_until_quiet(client, 10, 10, "")

  // The click: patch the gate closed through the registry.
  lustre.send(
    to: runtime,
    message: lustre.dispatch(
      ui.Settings(ui_settings.BotInboundToggled("b1", False)),
    ),
  )
  wait_for_registry_gate(bots, "b1", False, 20)
  let assert Ok(closed) = bot_registry.get_bot(bots, "b1")
  should.be_false(closed.allow_inbound)

  // The mutation reply reloads the bot list; the re-render shows the
  // blocked badge with the name still escaped.
  wait_for_patch(client, "bot DMs off", 20)
  let assert [stored] =
    bot_registry_rows(bots)
    |> list.filter(fn(b) { b.id != store_mock.fixture_bot_id })
  should.equal(stored.name, "<script>alert(3)</script>")
}

/// The registry's current rows (its in-state mirror post-write-through).
fn bot_registry_rows(bots: process.Subject(bot_registry.Msg)) -> List(bot.Bot) {
  let assert Ok(all) = bot_registry.list_bots(bots)
  all
}

/// Poll the registry until bot `id`'s gate reads `want` (the PATCH
/// round-trips through the actor asynchronously). Panics on timeout —
/// the caller asserts the gate off the registry read that follows.
fn wait_for_registry_gate(
  bots: process.Subject(bot_registry.Msg),
  id: String,
  want: Bool,
  attempts: Int,
) -> Nil {
  case bot_registry.get_bot(bots, id) {
    Ok(row) if row.allow_inbound == want -> Nil
    _ ->
      case attempts <= 0 {
        True -> panic as "inbound gate patch never landed"
        False -> {
          process.sleep(100)
          wait_for_registry_gate(bots, id, want, attempts - 1)
        }
      }
  }
}

/// Poll the bot registry until the THREE non-fixture bots this test's
/// UI submissions create appear (the runtime's effects cross process
/// boundaries) or the attempts run out. The count is the single
/// caller's expectation, hardcoded here.
fn poll_bots(
  bots: process.Subject(bot_registry.Msg),
  attempts: Int,
) -> List(store.StoredBot) {
  poll_bots_for(bots, 3, attempts)
}

fn poll_bots_for(
  bots: process.Subject(bot_registry.Msg),
  want: Int,
  attempts: Int,
) -> List(store.StoredBot) {
  let rows = case bot_registry.list_bots(bots) {
    Ok(rows) -> rows
    Error(_) -> []
  }
  let relevant = list.filter(rows, fn(b) { b.id != store_mock.fixture_bot_id })
  case list.length(relevant) >= want || attempts <= 0 {
    True -> relevant
    False -> {
      process.sleep(25)
      poll_bots_for(bots, want, attempts - 1)
    }
  }
}

/// Without bots the section says so; without PROVIDERS it explains the
/// dependency (there is nothing to template yet).
pub fn view_settings_bots_empty_states_test() {
  let no_bots =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([]))
    |> step(ui.SettingsToggled)
    |> view_string
  should.be_true(string.contains(no_bots, "No bots yet."))
  let no_providers =
    new_model()
    |> step(ui.ProvidersLoaded([]))
    |> view_string
  should.be_true(string.contains(
    no_providers,
    "No providers yet — add one before creating bots.",
  ))
  // `F11`: before the FIRST load settles, an empty list is not known to
  // be empty — loading, never false-empty copy.
  let not_yet =
    new_model()
    |> step(ui.SettingsToggled)
    |> view_string
  should.be_true(string.contains(not_yet, "Loading…"))
  should.be_false(string.contains(not_yet, "No bots yet."))
  should.be_false(string.contains(not_yet, "No providers yet."))
}

/// Re-critique R1: a FAILED first provider load settles the Providers
/// section into its failed-settled state — never the false-empty "No
/// providers yet." copy — and the `#settings-alert` banner carries a
/// Retry for load failures. The Retry re-enters loading and drops the
/// banner; the retry's success lands the real empty state.
pub fn r1_failed_provider_load_retries_from_banner_and_section_test() {
  let failed =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.ProvidersFailed("store offline"))
  failed.providers_seen |> should.equal(ui_settings.LoadFailed)
  let failed_html = view_string(failed)
  should_contain(failed_html, "could not load providers: store offline")
  should_contain(failed_html, "id=\"settings-alert-retry\"")
  should_contain(failed_html, "Providers could not be loaded.")
  should_contain(failed_html, "id=\"retry-providers-load\"")
  should.be_false(string.contains(failed_html, "No providers yet."))

  // Banner Retry: the seen flag re-enters Retrying (the section shows
  // loading… again — without re-arming the shell's first-load rules,
  // which match `Loading` alone) and the matching surface banner drops.
  let retrying = step(failed, ui.Settings(ui_settings.LoadRetryProviders))
  retrying.providers_seen |> should.equal(ui_settings.Retrying)
  retrying.settings_error |> should.equal(None)
  let retry_html = view_string(retrying)
  should_not_contain(retry_html, "id=\"settings-alert\"")
  should_contain(retry_html, "Loading…")

  // The retry's outcome re-arms both: failure re-renders banner + failed
  // state; success lands the real (and only then honest) empty copy.
  let re_failed = step(retrying, ui.ProvidersFailed("still offline"))
  re_failed.providers_seen |> should.equal(ui_settings.LoadFailed)
  let re_failed_html = view_string(re_failed)
  should_contain(re_failed_html, "could not load providers: still offline")
  should_contain(re_failed_html, "id=\"retry-providers-load\"")
  should.be_false(string.contains(re_failed_html, "No providers yet."))
  let settled = step(retrying, ui.ProvidersLoaded([]))
  settled.providers_seen |> should.equal(ui_settings.Loaded)
  settled.settings_error |> should.equal(None)
  should_contain(view_string(settled), "No providers yet.")

  // Dismissing the banner keeps the section's own Retry — recovery
  // survives the dismissal.
  let dismissed = step(failed, ui.Settings(ui_settings.ErrorDismissed))
  dismissed.settings_error |> should.equal(None)
  let dismissed_html = view_string(dismissed)
  should_not_contain(dismissed_html, "id=\"settings-alert\"")
  should_contain(dismissed_html, "Providers could not be loaded.")
  should_contain(dismissed_html, "id=\"retry-providers-load\"")
}

/// Re-critique R1, bots arm: with providers loaded, a failed bots load
/// settles the Bots section into its failed state (with Retry), never
/// the false-empty "No bots yet." copy. Mutation failures keep the
/// banner text-only — their remedy is re-running the operation, not a
/// reload.
pub fn r1_failed_bots_load_renders_failed_state_test() {
  let failed =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsFailed("registry down"))
    |> step(ui.SettingsToggled)
  failed.bots_seen |> should.equal(ui_settings.LoadFailed)
  let failed_html = view_string(failed)
  should_contain(failed_html, "could not load bots: registry down")
  should_contain(failed_html, "Bots could not be loaded.")
  should_contain(failed_html, "id=\"retry-bots-load\"")
  should.be_false(string.contains(failed_html, "No bots yet."))

  let retrying = step(failed, ui.Settings(ui_settings.LoadRetryBots))
  retrying.bots_seen |> should.equal(ui_settings.Retrying)
  retrying.settings_error |> should.equal(None)
  should_contain(view_string(retrying), "Loading…")
  // A failed retry re-settles the section: LoadFailed, its Retry row,
  // the banner, and no false-empty copy (cubic review of #234).
  let re_failed = step(retrying, ui.BotsFailed("still down"))
  re_failed.bots_seen |> should.equal(ui_settings.LoadFailed)
  let re_failed_html = view_string(re_failed)
  should_contain(re_failed_html, "could not load bots: still down")
  should_contain(re_failed_html, "id=\"retry-bots-load\"")
  should.be_false(string.contains(re_failed_html, "No bots yet."))
  let settled = step(retrying, ui.BotsLoaded([]))
  settled.bots_seen |> should.equal(ui_settings.Loaded)
  should_contain(view_string(settled), "No bots yet.")
}

/// Re-critique R1: the banner Retry renders for LOAD failures only, and
/// when both loads have failed the provider row leads on the Bots tab —
/// nothing there is actionable until providers answer.
pub fn r1_retry_scopes_and_both_failed_lead_test() {
  // Mutation failure: banner without Retry.
  let op_failed =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(
      ui.Settings(ui_settings.MutateFailed("provider name already exists", None)),
    )
  should_contain(view_string(op_failed), "id=\"settings-alert\"")
  should_not_contain(view_string(op_failed), "id=\"settings-alert-retry\"")

  // Both loads failed: the provider failed-settled row leads everywhere;
  // no false-empty copy anywhere.
  let both =
    new_model()
    |> step(ui.ProvidersFailed("store offline"))
    |> step(ui.BotsFailed("registry down"))
    |> step(ui.SettingsToggled)
  let html = view_string(both)
  should_contain(html, "Providers could not be loaded.")
  // The Bots tab's copy of the provider-failed row carries a distinct
  // id: both sections stay mounted (the inactive one attr.hidden), so
  // reusing the Providers panel's id would render it twice (R1 review).
  should_contain(html, "id=\"retry-providers-load-bots\"")
  should.be_false(string.contains(html, "No providers yet"))
  should.be_false(string.contains(html, "No bots yet"))
}

/// Re-critique R1 (cubic review of #234): a failed REFRESH keeps the
/// stale cards AND carries its own retry strip, so dismissing the
/// banner never strands recovery. The strip's ids are shared with the
/// failed-settled rows safely — the empty and stale states are mutually
/// exclusive within a section.
pub fn r1_failed_refresh_keeps_stale_cards_with_retry_test() {
  let providers_stale =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> step(ui.ProvidersFailed("store offline"))
  let providers_html = view_string(providers_stale)
  should_contain(providers_html, "bifrost")
  should_contain(
    providers_html,
    "The last refresh failed — showing the last known list.",
  )
  should_contain(providers_html, "id=\"retry-providers-load\"")

  let bots_stale =
    providers_stale
    |> step(ui.BotsFailed("registry down"))
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "", None)]))
    |> step(ui.BotsFailed("registry down"))
  let bots_html = view_string(bots_stale)
  should_contain(bots_html, "Helper")
  should_contain(bots_html, "id=\"retry-bots-load\"")
  // The empty-list failed row and the stale strip are mutually
  // exclusive: exactly one retry-providers-load row can exist.
  should_contain(bots_html, "id=\"retry-providers-load\"")
  should.be_false(string.contains(bots_html, "No bots yet."))
}

/// The composer's compose-new bot picker: rendered (above the entry
/// field) whenever no thread is selected, listing the bots with the
/// DEFAULT selection on the first one — changing your mind is a select
/// away, and the draft never moves.
pub fn view_composer_bot_picker_test() {
  // Compose-new with bots: the picker rides the composer, first bot
  // pre-selected (a send is always one Enter away).
  let with_bots =
    new_model()
    |> step(
      ui.BotsLoaded([
        bot_row("b1", "Writer", "", None),
        bot_row("b2", "Coder", "", None),
      ]),
    )
    |> view_string
  should.be_true(string.contains(with_bots, "bot-picker"))
  should.be_true(string.contains(with_bots, ">Writer<"))
  should.be_true(string.contains(with_bots, ">Coder<"))
  should.be_true(string.contains(with_bots, "selected value=\"b1\""))
  should.be_true(string.contains(with_bots, "id=\"composer-bot\""))

  // Changing the pick is a pure model write: the selection moves, the
  // composer textarea is NOT re-keyed (same key = same element = the
  // draft survives the change of mind).
  let picked =
    new_model()
    |> step(
      ui.BotsLoaded([
        bot_row("b1", "Writer", "", None),
        bot_row("b2", "Coder", "", None),
      ]),
    )
    |> step(ui.CreateBotChanged("b2"))
    |> view_string
  should.be_true(string.contains(picked, "selected value=\"b2\""))
  should.be_false(string.contains(picked, "selected value=\"b1\""))

  // With a thread selected the picker is not mounted at all (the
  // thread's bot is frozen — there is nothing to pick).
  let selected =
    new_model()
    |> step(ui.BotsLoaded([bot_row("b1", "Writer", "", None)]))
    |> step(ui.ThreadsLoaded([summary("s-1", False)]))
    |> step(ui.Select("s-1"))
    |> view_string
  should.be_false(string.contains(selected, "bot-picker"))

  // Hostile bot names are escaped in the options (hostile-text rules).
  let hostile =
    new_model()
    |> step(ui.BotsLoaded([bot_row("b1", "<i>x</i>", "", None)]))
    |> view_string
  should.be_true(string.contains(hostile, "&lt;i&gt;x&lt;/i&gt;"))
  should_not_contain(hostile, "<i>x</i>")
}

/// No bots and no thread: the composer stands down entirely (textarea
/// and Send disabled) — and `#composer-bot` renders an inline Open Settings
/// button instead of a fake `<select>` option (Wave 4 F27).
pub fn view_composer_disabled_without_bots_test() {
  let html = new_model() |> view_string
  should.be_true(string.contains(html, "disabled id=\"input\""))
  should.be_true(string.contains(html, "disabled id=\"send\""))
  should.be_false(string.contains(html, "id=\"bot-picker\""))
  should.be_true(string.contains(html, "id=\"open-settings-empty\""))
  should.be_true(string.contains(html, ">Open Settings</button>"))
}

/// A bot-sourced thread's subtitle leads with the bot's name
/// (provenance — the one identity #107 keeps). A hostile bot name is
/// escaped; a bot deleted since (unresolvable id) shows nothing, and the
/// age-only subtitle never resurrects provider/model.
pub fn view_thread_subtitle_shows_bot_provenance_test() {
  let html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "<b>Writer</b>", "", None)]))
    |> step(
      ui.ThreadsLoaded([
        thread.ThreadSummary(..summary("s-1", False), bot_id: Some("b1")),
      ]),
    )
    |> view_string
  let expected_time =
    "<time class=\"ts-compact\" data-compact=\"true\" data-epoch=\"0\" datetime=\"1970-01-01T00:00:00Z\" title=\"1970-01-01T00:00:00Z\">"
    <> ui.rel_time(timing.wall_now_s(), 0)
    <> "</time>"
  // Subtitle compared whole: bot name (escaped) + middot + live-aging <time>,
  // nothing else — provider/model has no way back in.
  should.equal(
    first_thread_sub(html),
    "&lt;b&gt;Writer&lt;/b&gt; · " <> expected_time,
  )
  // The escaped name is what rendered: raw markup never reaches the DOM.
  should_not_contain(html, "<b>Writer</b>")

  // Deleted bot: the pointer resolves to nothing, the subtitle is
  // age-only (self-heals on rehydrate, which NULLs the column).
  let gone =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(
      ui.ThreadsLoaded([
        thread.ThreadSummary(..summary("s-1", False), bot_id: Some("b-gone")),
      ]),
    )
    |> view_string
  // Deleted bot: the pointer resolves to nothing, the subtitle is
  // age-only — no `b-gone · ` echo, no provider/model rescue.
  should.equal(first_thread_sub(gone), expected_time)
}

/// The composer picker re-aims on load (the pick_provider rule, bot
/// edition): a fresh picker falls to the FIRST bot, a selection whose
/// bot was deleted falls back to the first survivor, and an empty bot
/// list leaves nothing selected (the composer stands down).
pub fn bots_load_defaults_and_reaims_selection_test() {
  // No prior selection: the first bot.
  let fresh =
    new_model() |> step(ui.BotsLoaded([bot_row("b1", "Writer", "", None)]))
  should.equal(fresh.create_bot, Some("b1"))

  // A live selection survives a reload.
  let picked =
    fresh
    |> step(ui.CreateBotChanged("b2"))
    |> step(
      ui.BotsLoaded([
        bot_row("b1", "Writer", "", None),
        bot_row("b2", "Coder", "", None),
      ]),
    )
  should.equal(picked.create_bot, Some("b2"))

  // A deleted selection falls to the first survivor — never stuck None
  // while bots exist.
  let reloaded =
    step(picked, ui.BotsLoaded([bot_row("b1", "Writer", "", None)]))
  should.equal(reloaded.create_bot, Some("b1"))

  // Bots gone entirely: nothing selected.
  let empty = step(reloaded, ui.BotsLoaded([]))
  should.equal(empty.create_bot, None)
}

// ---------------------------------------------------------------------------
// #88: creation runs in unlinked workers behind the shared pending guard;
// the compose-new send (no selection) IS the create trigger.
// ---------------------------------------------------------------------------

/// A model ready to compose a new thread: bots loaded (the picker
/// defaults to the first), nothing selected.
fn compose_ready_model() -> ui.Model {
  new_model()
  |> step(
    ui.BotsLoaded([
      bot_row("b1", "Writer", "", None),
      bot_row("b2", "Coder", "", None),
    ]),
  )
}

/// The compose-new send latches the shared pending guard AND stashes the
/// draft; a duplicate send while the create is in flight is rejected
/// wholesale. The textarea is untouched (the composer key holds), so the
/// visible draft and the stash stay the same text.
pub fn compose_send_stashes_draft_and_guards_test() {
  let model = compose_ready_model()
  model.create_pending |> should.be_false
  model.pending_send |> should.equal(None)

  let pending = step(model, ui.SendRequested("hello there"))
  pending.create_pending |> should.be_true
  pending.pending_send |> should.equal(Some("hello there"))
  // The draft survives in the untouched textarea: the key did not move.
  pending.composer |> should.equal(model.composer)

  // A duplicate send starts nothing: the guard rejects it wholesale.
  let rejected = step(pending, ui.SendRequested("hello there"))
  rejected |> should.equal(pending)
}

/// Picking a different bot while a create is in flight is allowed (it is
/// a pure model write); it does not start a second create.
pub fn compose_send_pending_bot_change_is_harmless_test() {
  let pending = compose_ready_model() |> step(ui.SendRequested("hi"))
  let switched = step(pending, ui.CreateBotChanged("b2"))
  switched.create_pending |> should.be_true
  switched.create_bot |> should.equal(Some("b2"))
  switched.pending_send |> should.equal(Some("hi"))
}

/// The worker's success reply clears the guard, selects the fresh
/// thread, and dispatches the stashed draft as its first message (the
/// send effect rides the same update — the harness drops effects, so
/// the model-level contract is what's pinned here).
pub fn created_selects_and_releases_draft_test() {
  let pending = compose_ready_model() |> step(ui.SendRequested("hello"))
  let done = step(pending, ui.Created(summary("s-new", False)))
  done.create_pending |> should.be_false
  done.pending_send |> should.equal(None)
  done.selected |> should.equal(Some("s-new"))
  list.map(done.threads, fn(t) { t.id }) |> should.equal(["s-new"])
}

/// Regression: during compose-new, `SendAccepted` can arrive before the fresh
/// thread's `Hello` replay (whose pre-send summary still has `streaming: False`).
/// `Hello` must preserve `streaming: True` instead of re-enabling Send mid-turn.
pub fn hello_preserves_streaming_after_send_accepted_test() {
  let model =
    compose_ready_model()
    |> step(ui.SendRequested("hello"))
    |> step(ui.Created(summary("s-new", False)))
    |> step(ui.SendAccepted)
    |> step(ui.Hello("smart", empty_usage()))
  model.streaming |> should.be_true
}

/// Regression: compose-new `Created` MUST deliver `thread.Join` to the fresh
/// thread actor strictly BEFORE `thread.Describe` / `thread.Send`. Batching
/// `join_effect` with `send_effect` via `effect.batch` reversed execution order
/// and dropped initial tokens streamed before Join landed.
pub fn created_with_draft_joins_before_sending_test() {
  let order = process.new_subject()
  // Minimal fake thread actor that records the exact order of Join / Describe /
  // Send messages it receives.
  let assert Ok(fake_thread) =
    actor.new(Nil)
    |> actor.on_message(fn(state, msg: thread.Msg) {
      case msg {
        thread.Join(_, _) -> {
          process.send(order, "join")
          actor.continue(state)
        }
        thread.Describe(reply) -> {
          process.send(order, "describe")
          process.send(
            reply,
            thread.ThreadStatus(
              model: "smart",
              message_count: 1,
              streaming: False,
              metrics: [],
              last_commit_at: 0,
            ),
          )
          actor.continue(state)
        }
        thread.Send(_, _, _, reply) -> {
          process.send(order, "send")
          process.send(reply, thread.Sent)
          actor.continue(state)
        }
        _ -> actor.continue(state)
      }
    })
    |> actor.start

  // Minimal fake registry serving `Get("s-new")` with `fake_thread`.
  let assert Ok(fake_registry) =
    actor.new(Nil)
    |> actor.on_message(fn(state, msg: thread_registry.Msg) {
      case msg {
        thread_registry.Get(id, reply) if id == "s-new" -> {
          process.send(reply, Ok(fake_thread.data))
          actor.continue(state)
        }
        thread_registry.List(reply) -> {
          process.send(reply, [summary("s-new", True)])
          actor.continue(state)
        }
        thread_registry.AutoTitle(_, _, reply) -> {
          process.send(reply, True)
          actor.continue(state)
        }
        thread_registry.Channels(_, reply) -> {
          process.send(reply, [])
          actor.continue(state)
        }
        thread_registry.ChannelOf(_, reply) -> {
          process.send(reply, Error(Nil))
          actor.continue(state)
        }
        _ -> actor.continue(state)
      }
    })
    |> actor.start

  let events = process.new_subject()
  let pending =
    ui.Model(
      ..compose_ready_model(),
      registry: fake_registry.data,
      events: Some(events),
    )
    |> step(ui.SendRequested("first draft"))
  let #(_done, eff) = ui.update(pending, ui.Created(summary("s-new", False)))
  // Perform the returned synchronous effects in Lustre's exact runtime order.
  effect.perform(
    eff,
    fn(_) { Nil },
    fn(_, _) { Nil },
    fn(_) { Nil },
    fn() { dynamic.nil() },
    fn(_, _) { Nil },
    fn(_, _) { Nil },
    fn(_) { Nil },
  )

  let assert Ok(first) = process.receive(order, 1000)
  let assert Ok(second) = process.receive(order, 1000)
  let assert Ok(third) = process.receive(order, 1000)
  [first, second, third] |> should.equal(["join", "describe", "send"])
}

/// Regression (CodeRabbit PR review): if a sidebar refresh lists the newly
/// created thread and the user selects it before `Created` arrives, `Created`
/// must send the stashed draft on the existing visit without resetting it or
/// emitting `thread.Leave` for the same thread.
pub fn created_with_draft_already_selected_preserves_subscription_test() {
  let order = process.new_subject()
  let assert Ok(fake_thread) =
    actor.new(Nil)
    |> actor.on_message(fn(state, msg: thread.Msg) {
      case msg {
        thread.Join(_, _) -> {
          process.send(order, "join")
          actor.continue(state)
        }
        thread.Leave(_) -> {
          process.send(order, "leave")
          actor.continue(state)
        }
        thread.Describe(reply) -> {
          process.send(order, "describe")
          process.send(
            reply,
            thread.ThreadStatus(
              model: "smart",
              message_count: 1,
              streaming: False,
              metrics: [],
              last_commit_at: 0,
            ),
          )
          actor.continue(state)
        }
        thread.Send(_, _, _, reply) -> {
          process.send(order, "send")
          process.send(reply, thread.Sent)
          actor.continue(state)
        }
        _ -> actor.continue(state)
      }
    })
    |> actor.start

  let assert Ok(fake_registry) =
    actor.new(Nil)
    |> actor.on_message(fn(state, msg: thread_registry.Msg) {
      case msg {
        thread_registry.Get(id, reply) if id == "s-new" -> {
          process.send(reply, Ok(fake_thread.data))
          actor.continue(state)
        }
        thread_registry.List(reply) -> {
          process.send(reply, [summary("s-new", True)])
          actor.continue(state)
        }
        thread_registry.AutoTitle(_, _, reply) -> {
          process.send(reply, True)
          actor.continue(state)
        }
        thread_registry.Channels(_, reply) -> {
          process.send(reply, [])
          actor.continue(state)
        }
        thread_registry.ChannelOf(_, reply) -> {
          process.send(reply, Error(Nil))
          actor.continue(state)
        }
        _ -> actor.continue(state)
      }
    })
    |> actor.start

  let events = process.new_subject()
  let selected =
    ui.Model(
      ..compose_ready_model(),
      registry: fake_registry.data,
      events: Some(events),
    )
    |> step(ui.SendRequested("first draft"))
    // Simulate a sidebar refresh listing s-new and the user clicking it before
    // the create worker dispatches `Created`.
    |> step(ui.ThreadsLoaded([summary("s-new", False)]))
    |> step(ui.Select("s-new"))
  let visit_before = selected.visit

  let #(done, eff) = ui.update(selected, ui.Created(summary("s-new", False)))
  done.selected |> should.equal(Some("s-new"))
  done.visit |> should.equal(visit_before)
  done.create_pending |> should.be_false
  done.pending_send |> should.equal(None)

  effect.perform(
    eff,
    fn(_) { Nil },
    fn(_, _) { Nil },
    fn(_) { Nil },
    fn() { dynamic.nil() },
    fn(_, _) { Nil },
    fn(_, _) { Nil },
    fn(_) { Nil },
  )

  let assert Ok(first) = process.receive(order, 1000)
  let assert Ok(second) = process.receive(order, 1000)
  [first, second] |> should.equal(["describe", "send"])
  // Neither a redundant Join nor a destructive Leave may be sent.
  process.receive(order, 100) |> should.equal(Error(Nil))
}

/// The worker's failure reply clears the guard and the stash — a
/// refused create must not lock the composer — while the VISIBLE draft
/// survives (no re-key happened) and a later send can proceed.
pub fn create_failed_clears_guard_and_allows_retry_test() {
  let pending = compose_ready_model() |> step(ui.SendRequested("hello"))
  let failed = step(pending, ui.CreateFailed("provider became unusable"))
  failed.create_pending |> should.be_false
  failed.pending_send |> should.equal(None)
  failed.composer |> should.equal(pending.composer)
  let assert [
    ui.AlertLine(
      text: "could not create thread: provider became unusable",
      detail: Some("Your draft was kept in the composer."),
      actions: [ui.AlertOpenSettings(Some(ui_settings.ProvidersTab))],
    ),
    ..
  ] = failed.log

  let retried = step(failed, ui.SendRequested("hello"))
  retried.create_pending |> should.be_true
}

/// A send into a SELECTED thread never stashes or creates.
pub fn selected_send_does_not_compose_test() {
  let model =
    compose_ready_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False)]))
    |> step(ui.Select("s-1"))
  let sent = step(model, ui.SendRequested("hi"))
  sent.pending_send |> should.equal(None)
  sent.create_pending |> should.be_false
}

/// Compose-new with NO bot picked: the send is a no-op (the composer is
/// disabled in this state; the arm is the defensive twin).
pub fn compose_send_without_bot_is_noop_test() {
  let model = compose_ready_model() |> step(ui.BotsLoaded([]))
  let sent = step(model, ui.SendRequested("hi"))
  sent.composer |> should.equal(0)
  sent.streaming |> should.be_false
  sent.pending_send |> should.equal(None)
  sent.create_pending |> should.be_false
}

/// The Send button stays honest with the guard: disabled while a
/// compose-new create is in flight, and enabled when idle with a bot to
/// start from.
pub fn view_send_button_disabled_while_pending_test() {
  let ready = compose_ready_model() |> view_string
  should.be_false(string.contains(ready, "disabled id=\"send\""))

  let pending = compose_ready_model() |> step(ui.SendRequested("hi"))
  let html = pending |> view_string
  should.be_true(string.contains(html, "disabled id=\"send\""))
}

// --- the worker harness: real runtime over real (offline) registries ---

/// Boot the real per-connection runtime over real registries backed by
/// the offline store mock, seeding the store first and injecting the
/// provider registry's live model-list fetch.
fn start_offline_registries(
  seed: fn(store.Store) -> Result(Nil, String),
  fetch: fn(openai.Endpoint) -> Result(List(String), openai.StreamError),
) -> #(
  process.Subject(thread_registry.Msg),
  process.Subject(provider_registry.Msg),
  process.Subject(bot_registry.Msg),
) {
  start_offline_registries_with_resolver(seed, fetch, fixture_resolver())
}

/// The same harness with an explicit provider seam: the compose-send
/// tests pass the DEAD loopback resolver so the draft's follow-up turn
/// fails fast at stream time, fully offline (connection refused — no
/// DNS, no TLS).
fn start_offline_registries_with_resolver(
  seed: fn(store.Store) -> Result(Nil, String),
  fetch: fn(openai.Endpoint) -> Result(List(String), openai.StreamError),
  resolve: thread_registry.ResolveProvider,
) -> #(
  process.Subject(thread_registry.Msg),
  process.Subject(provider_registry.Msg),
  process.Subject(bot_registry.Msg),
) {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  store_mock.ensure_fixture_provider(seam)
  store_mock.ensure_fixture_bot(seam)
  let _ = seed(seam)

  let assert Ok(started_providers) =
    provider_registry.start_with_model_fetcher(
      test_config(),
      seam,
      process.new_name("nexus_ui_create_providers"),
      fetch,
    )
  let bots_name = process.new_name("nexus_ui_create_bots")
  let assert Ok(started_bots) =
    bot_registry.start(
      seam,
      bots_name,
      fn(names) { Ok(names) },
      fn(servers) { Ok(servers) },
      fn() { bot_registry.ToolCatalog([]) },
    )
  let factory_name = process.new_name("nexus_ui_create_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(started_registry) =
    thread_registry.start_with_toolset(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_ui_create_registry"),
      seam,
      toolset(unused_turn_runner),
      fn() { [] },
      resolve,
      // Bots P3c: the delivery wrapper's sender-name ask resolves this
      // name at ask time — the SAME name this harness started the bot
      // registry under.
      bots_name,
      dict.new(),
      dict.new(),
    )
  #(started_registry.data, started_providers.data, started_bots.data)
}

/// A resolver whose endpoint is a CLOSED LOOPBACK port: creates freeze
/// it, and any turn that runs against it fails immediately at stream
/// time — fully offline (connection refused; no DNS, no TLS).
fn dead_resolver() -> thread_registry.ResolveProvider {
  fn(_id) {
    Ok(openai.Endpoint(
      base_url: "http://127.0.0.1:1/v1",
      api_key: None,
      sse_first_response_timeout_ms: 100,
      stream_idle_timeout_ms: 100,
    ))
  }
}

/// Start the runtime exactly like the /ws socket handler does, with a
/// test-owned client subject as the socket.
fn boot_create_runtime(
  registry: process.Subject(thread_registry.Msg),
  providers: process.Subject(provider_registry.Msg),
  bots: process.Subject(bot_registry.Msg),
) -> #(
  lustre.Runtime(ui.Msg),
  process.Subject(server_component.ClientMessage(ui.Msg)),
) {
  let assert Ok(runtime) =
    lustre.start_server_component(
      ui_runtime.app(),
      ui.Flags(
        principal: test_admin_principal(),
        registry: registry,
        providers: providers,
        bots: bots,
        plugins: stub_plugins(),
        mcp: stub_mcp(),
        projects: stub_projects(),
        skills: stub_skills(),
        schedules: None,
        default_timezone: "UTC",
        models_timeout_ms: 60_000,
        thread: None,
        settings_tab: None,
        store: store_mock.seam(store_mock.start()),
        pair_base: "http://127.0.0.1:8080",
      ),
    )
  let client = process.new_subject()
  server_component.register_subject(client)
  |> lustre.send(to: runtime)
  #(runtime, client)
}

/// Poll the registry until exactly `want` threads exist (the create
/// lands from the worker asynchronously).
fn wait_for_thread_count(
  registry: process.Subject(thread_registry.Msg),
  want: Int,
  attempts: Int,
) -> List(thread.ThreadSummary) {
  let threads = thread_registry.list_threads(registry)
  case list.length(threads) == want || attempts <= 0 {
    True -> threads
    False -> {
      process.sleep(100)
      wait_for_thread_count(registry, want, attempts - 1)
    }
  }
}

/// The create worker over the real runtime, pinning the no-preflight
/// contract end to end: a bot pinned to an alias OFF the provider's live
/// list lands as a thread (proxies like Bifrost accept aliases their
/// /v1/models may not carry — see `nexus/thread_create`), and the create
/// path fetches no model list at all. The compose-new send IS the create
/// trigger; the view-patch check below only EXERCISES runtime liveness —
/// with the preflight gone, nothing on the create path can block (that
/// guarantee is structural: the worker is spawned unlinked;
/// duplicates-while-pending stay pinned at the unit level,
/// `compose_send_stashes_draft_and_guards_test`). The dead-loopback
/// resolver keeps the draft's follow-up turn offline: the turn fails at
/// stream time, exactly the dead-alias semantics.
pub fn create_worker_lands_off_list_alias_and_runtime_stays_live_test() {
  // The gate protocol doubles as the settle barrier: the boot alias load
  // is the ONLY fetch this test answers — receiving its signal proves
  // the provider load has landed (the fetch is fired BY `ProvidersLoaded`)
  // before anything below is dispatched.
  let started = process.new_subject()
  let #(registry, providers, bots) =
    start_offline_registries_with_resolver(
      fn(seam) {
        seam.insert_bot(
          bot.Bot(
            id: "b-off",
            name: "Writer",
            description: "",
            provider_id: store_mock.fixture_provider_id,
            model: "alias-gone",
            system_prompt: None,
            tools: None,
            mcp_servers: [],
            allow_inbound: True,
            created_at: 0,
            updated_at: 0,
            context_window: None,
            workspace_mode: bot.WorkspaceThread,
            workspace_net: bot.NetNone,
            workspace_domains: [],
            skill_mode: bot.SkillsSelected,
            skill_ids: [],
          ),
        )
      },
      fn(_endpoint) {
        let gate = process.new_subject()
        process.send(started, gate)
        let assert Ok(answer) = process.receive(gate, 60_000)
        answer
      },
      dead_resolver(),
    )
  let #(runtime, client) = boot_create_runtime(registry, providers, bots)

  // The settle barrier is a VIEW PATCH now: the boot cascade no longer
  // fetches a model list at all, so the old fetch-gate protocol has
  // nothing to gate on. The compose-new hint flipping to "pick a bot"
  // proves BotsLoaded landed — and the providers load (the batch's
  // first effect) completed before it.
  let _ = wait_for_patch(client, "Pick a bot above the composer", 40)

  // Compose a new thread from the bot (an explicit pick — no ordering
  // dependency on the boot bots load) and immediately flip the view: the
  // runtime must serve the patch while the create worker runs. The send
  // carries the draft that becomes the fresh thread's first message.
  lustre.send(
    to: runtime,
    message: lustre.dispatch(ui.CreateBotChanged("b-off")),
  )
  lustre.send(to: runtime, message: lustre.dispatch(ui.SendRequested("hello")))
  lustre.send(to: runtime, message: lustre.dispatch(ui.SettingsToggled))
  let _ = wait_for_patch(client, "Back to chat", 20)

  // The thread LANDED — an off-list alias is a valid pin, not a refusal,
  // and the bot is its required provenance.
  let threads = wait_for_thread_count(registry, 1, 40)
  let assert [only] = threads
  only.model |> should.equal("alias-gone")
  only.bot_id |> should.equal(Some("b-off"))

  // And the create path fetched NO model list: the boot load was the
  // only call (the old preflight is gone, not merely permissive).
  process.receive(started, 300) |> should.equal(Error(Nil))
}

/// The bot-sourced path through the real worker: resolve the bot, freeze
/// its values, land the thread with its `bot_id` provenance intact.
pub fn create_from_bot_worker_lands_provenance_test() {
  let started = process.new_subject()
  let #(registry, providers, bots) =
    start_offline_registries_with_resolver(
      fn(seam) {
        seam.insert_bot(
          bot.Bot(
            id: "b7",
            name: "Writer",
            description: "",
            provider_id: store_mock.fixture_provider_id,
            model: "alias-1",
            system_prompt: Some("be terse"),
            tools: None,
            mcp_servers: [],
            allow_inbound: True,
            created_at: 0,
            updated_at: 0,
            context_window: None,
            workspace_mode: bot.WorkspaceThread,
            workspace_net: bot.NetNone,
            workspace_domains: [],
            skill_mode: bot.SkillsSelected,
            skill_ids: [],
          ),
        )
      },
      fn(_endpoint) {
        let gate = process.new_subject()
        process.send(started, gate)
        let assert Ok(answer) = process.receive(gate, 60_000)
        answer
      },
      dead_resolver(),
    )
  let #(runtime, _client) = boot_create_runtime(registry, providers, bots)

  // Compose-from-bot: the worker resolves the bot and creates directly —
  // no live-list fetch anywhere on the create path (the fetch closure
  // below is never called; the final receive asserts that). The explicit
  // CreateBotChanged pick carries no ordering dependency on the boot
  // bots load, and the dead-loopback resolver keeps the draft's
  // follow-up turn offline (it fails at stream time — the dead-alias
  // semantics).
  lustre.send(to: runtime, message: lustre.dispatch(ui.CreateBotChanged("b7")))
  lustre.send(to: runtime, message: lustre.dispatch(ui.SendRequested("hello")))

  let threads = wait_for_thread_count(registry, 1, 40)
  let assert [only] = threads
  only.bot_id |> should.equal(Some("b7"))
  only.model |> should.equal("alias-1")
}

/// A worker CRASH (not a refusal) must still release the pending guard:
/// with the provider registry dead, the create's first registry call
/// panics inside the unlinked worker — the rescue maps that crash onto
/// the create-failure path (note reaches the client, nothing lands
/// server-side) instead of leaving `create_pending` True and Create
/// disabled for the connection until a reload (#90 review).
pub fn create_worker_crash_releases_guard_test() {
  let started = process.new_subject()
  let #(registry, providers, bots) =
    start_offline_registries(
      fn(seam) {
        seam.insert_bot(
          bot.Bot(
            id: "b7",
            name: "Writer",
            description: "",
            provider_id: store_mock.fixture_provider_id,
            model: "alias-1",
            system_prompt: None,
            tools: None,
            mcp_servers: [],
            allow_inbound: True,
            created_at: 0,
            updated_at: 0,
            context_window: None,
            workspace_mode: bot.WorkspaceThread,
            workspace_net: bot.NetNone,
            workspace_domains: [],
            skill_mode: bot.SkillsSelected,
            skill_ids: [],
          ),
        )
      },
      fn(_endpoint) {
        let gate = process.new_subject()
        process.send(started, gate)
        let assert Ok(answer) = process.receive(gate, 60_000)
        answer
      },
    )
  let #(runtime, client) = boot_create_runtime(registry, providers, bots)

  // Let the boot cascade drain BEFORE the kill (the connect effect asks
  // the provider registry; a mid-cascade kill would crash the runtime
  // instead of exercising the worker). The patch barrier is the same
  // one the landing test uses.
  let _ = wait_for_patch(client, "Pick a bot above the composer", 40)

  // Kill the provider registry (unlinked first: it is linked to this
  // test process). The worker's very next registry call now panics.
  let assert Ok(pid) = process.subject_owner(providers)
  process.unlink(pid)
  process.kill(pid)
  // process.kill is asynchronous: wait until the registry is provably
  // gone (the signal processed) so the worker's registry call is
  // guaranteed to panic — otherwise the call could beat the kill and
  // this test would exercise the success path instead of the crash path.
  wait_until_dead(pid, 100)

  // The compose-new send starts the create (the bot pick is explicit —
  // no ordering dependency on the boot bots load). The crash surfaces
  // as a create-failure note (the guard clears with it — pinned offline
  // by create_failed_clears_guard_and_allows_retry); the draft never
  // sends because nothing landed.
  lustre.send(to: runtime, message: lustre.dispatch(ui.CreateBotChanged("b7")))
  lustre.send(to: runtime, message: lustre.dispatch(ui.SendRequested("hello")))

  let _ = wait_for_patch_prefix(client, "could not create thread: ", 40)
  thread_registry.list_threads(registry) |> should.equal([])
}

/// Like `wait_for_patch`, but matching a PREFIX — the crash note's
/// reason is the rescued crash term, not fixed vocabulary.
fn wait_for_patch_prefix(
  client: process.Subject(server_component.ClientMessage(ui.Msg)),
  prefix: String,
  attempts: Int,
) -> String {
  case attempts {
    0 -> panic as { "patch never arrived: " <> prefix }
    _ ->
      case process.receive(client, 200) {
        Error(_) -> wait_for_patch_prefix(client, prefix, attempts - 1)
        Ok(message) -> {
          let text =
            server_component.client_message_to_json(message)
            |> json.to_string
          case string.contains(text, prefix) {
            True -> text
            False -> wait_for_patch_prefix(client, prefix, attempts - 1)
          }
        }
      }
  }
}

/// Poll until the pid is provably gone, so a call to it is guaranteed
/// to panic. Bounded; a still-alive pid past the budget proceeds (the
/// test then fails loudly instead of hanging).
fn wait_until_dead(pid: process.Pid, attempts: Int) -> Nil {
  case process.is_alive(pid) && attempts > 0 {
    False -> Nil
    True -> {
      process.sleep(10)
      wait_until_dead(pid, attempts - 1)
    }
  }
}

// ---------------------------------------------------------------------------
// Thread info pane (bot-channels plan Phase 2, #123)
// ---------------------------------------------------------------------------

/// One pane row (the `Channels` ask's reply shape, registry-side).
fn channel_info(
  thread_id: String,
  bot_name: Option(String),
  running: Bool,
  archived: Bool,
) -> thread_registry.ChannelInfo {
  thread_registry.ChannelInfo(
    thread_id: thread_id,
    bot_id: option.map(bot_name, fn(_) { "bot-1" }),
    bot_name: bot_name,
    title: "RelayBeta",
    running: running,
    archived: archived,
    last_active_s: timing.wall_now_s() - 3600,
  )
}

/// The channel-context a selection carries once the pane's reverse
/// lookup (or a row click) has landed: parent `s-parent`.
fn with_ctx(model: ui.Model) -> ui.Model {
  step(
    model,
    ui.ChannelResolved(
      option.unwrap(model.selected, ""),
      Ok(thread_registry.ChannelContext(
        parent_id: "s-parent",
        bot_id: Some("bot-1"),
        title: "RelayBeta",
        archived: False,
      )),
    ),
  )
}

/// A pane row click resolves against the viewed parent: the channel
/// becomes the selection through the ordinary Join machinery, the
/// clicked row SEEDS the context (no ask in the loop — the next refresh
/// re-derives the same truth), the pane closes, and the view resets
/// (visit bump, log clear) like any selection change.
pub fn channel_row_selection_seeds_context_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-parent", False)]))
    |> step(ui.Select("s-parent"))
    |> step(ui.UserEcho("hello", None, None))
  let info = channel_info("s-channel", Some("RelayBeta"), False, False)
  let model = step(model, ui.PaneToggled)
  model.pane_open |> should.be_true
  let model = step(model, ui.ChannelRowSelected(info))
  model.selected |> should.equal(Some("s-channel"))
  model.pane_open |> should.be_false
  model.log |> should.equal([])
  let assert Some(ctx) = model.channel_ctx
  ctx.parent_id |> should.equal("s-parent")
  ctx.bot_id |> should.equal(Some("bot-1"))
  ctx.title |> should.equal("RelayBeta")
  ctx.archived |> should.be_false
}

/// Selection-without-listing: a channel is never a sidebar row (the
/// registry projection hides channels from the list), and the PARENT's
/// row carries the highlight instead — exactly one row selected either
/// way, `aria-current` included. The channel is selected through the
/// PANE (row click), so the highlight can only come from the
/// `channel_ctx_of` mapping: `model.selected` names the channel, which
/// matches no listed row.
pub fn channel_selection_highlights_parent_row_test() {
  let info = channel_info("s-channel", Some("RelayBeta"), False, False)
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-parent", False)]))
    |> step(ui.Select("s-parent"))
    |> step(ui.ChannelsLoaded("s-parent", [info]))
    |> step(ui.ChannelRowSelected(info))
  model.selected |> should.equal(Some("s-channel"))
  let html = view_string(model)
  should_contain(html, "thread-row selected")
  should_contain(html, "aria-current=\"true\"")
  should_not_contain(html, "data-thread-id=\"s-channel\"")
}

/// The crumb race: a list refresh queued BEFORE a selection change
/// lands after it, and a channel is absent from every list. The pending
/// marker holds the selection for that window; the stamped reply
/// settles it — Error (the id is ordinary or deleted) clears pending,
/// and the NEXT refresh drops the selection into the ordinary
/// auto-select path: a bounded one-refresh grace, never a permanent
/// ghost.
pub fn pending_resolution_holds_channel_selection_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-parent", False)]))
    |> step(ui.Select("s-parent"))
    // The crumb: Select a channel id (not in any list).
    |> step(ui.Select("s-channel"))
    |> step(ui.ThreadsLoaded([summary("s-parent", False)]))
  model.selected |> should.equal(Some("s-channel"))
  model.channel_pending |> should.equal(Some("s-channel"))
  // The resolution lands and refuses: not a channel (or deleted).
  let model = step(model, ui.ChannelResolved("s-channel", Error(Nil)))
  model.channel_pending |> should.equal(None)
  model.channel_ctx |> should.equal(None)
  // Held no longer — the next refresh drops it (auto-select replaces).
  let model = step(model, ui.ThreadsLoaded([summary("s-parent", False)]))
  model.selected |> should.equal(Some("s-parent"))
  model.channel_pending |> should.equal(None)
}

/// The same window, resolved Ok: the context pins the selection and
/// pending clears — the selection is now held the ordinary way.
pub fn pending_resolution_ok_pins_context_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-parent", False)]))
    |> step(ui.Select("s-parent"))
    |> step(ui.Select("s-channel"))
    |> step(ui.ThreadsLoaded([summary("s-parent", False)]))
    |> step(ui.ChannelResolved(
      "s-channel",
      Ok(thread_registry.ChannelContext(
        parent_id: "s-parent",
        bot_id: Some("bot-1"),
        title: "RelayBeta",
        archived: False,
      )),
    ))
  model.channel_pending |> should.equal(None)
  let assert Some(ctx) = model.channel_ctx
  ctx.parent_id |> should.equal("s-parent")
  // Held by the context now: a further refresh keeps the selection.
  let model = step(model, ui.ThreadsLoaded([summary("s-parent", False)]))
  model.selected |> should.equal(Some("s-channel"))
}

/// The pane renders one row per channel: dot state, `↳ <bot name>`,
/// relative age, chevron — all text nodes. The running channel pulses
/// (class), the idle one does not.
pub fn pane_renders_channel_rows_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-parent", False)]))
    |> step(ui.Select("s-parent"))
    |> step(
      ui.ChannelsLoaded("s-parent", [
        channel_info("s-ch-1", Some("RelayBeta"), True, False),
        channel_info("s-ch-2", Some("Scout"), False, False),
      ]),
    )
    |> step(ui.PaneToggled)
  let html = view_string(model)
  should_contain(html, "↳ RelayBeta")
  should_contain(html, "↳ Scout")
  should_contain(html, "ch-dot run")
  should_contain(html, "ch-dot idle")
  should_contain(html, "1h")
  should_contain(html, "›")
  // Rows navigate: each carries its thread id for the click.
  should_contain(html, "data-thread-id=\"s-ch-1\"")
  should_contain(html, "data-thread-id=\"s-ch-2\"")
}

/// The header `Info` button surfaces idle channel count quietly at rest
/// (`<span class="n idle">N</span>`) and shifts to the live Signal Blue
/// badge (`<span class="n">R</span>` + `info-dot live`) while any channel
/// is running. Zero channels omit both the count chip and "— 0 running".
pub fn badge_counts_running_channels_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-parent", False)]))
    |> step(ui.Select("s-parent"))
  // No channels: the button renders (reachability), capitalized "Info",
  // no count chip, no live dot, and clean aria-label without "0 running".
  let idle_html = view_string(model)
  should_contain(idle_html, "id=\"info-btn\"")
  should_contain(idle_html, ">Info<")
  should_contain(idle_html, "aria-label=\"Thread info\"")
  should_not_contain(idle_html, "0 running")
  should_not_contain(idle_html, "class=\"n\"")
  should_not_contain(idle_html, "class=\"n idle\"")
  should_not_contain(idle_html, "info-dot live")
  let with_idle =
    model
    |> step(
      ui.ChannelsLoaded("s-parent", [
        channel_info("s-ch-1", Some("RelayBeta"), False, False),
      ]),
    )
  let idle_rows_html = view_string(with_idle)
  should_contain(idle_rows_html, "id=\"info-btn\"")
  should_contain(idle_rows_html, "<span class=\"n idle\">1</span>")
  should_contain(idle_rows_html, "aria-label=\"Thread info — 1 channel\"")
  should_not_contain(idle_rows_html, "0 running")
  should_not_contain(idle_rows_html, "info-dot live")
  let running =
    model
    |> step(
      ui.ChannelsLoaded("s-parent", [
        channel_info("s-ch-1", Some("RelayBeta"), False, False),
        channel_info("s-ch-2", Some("Scout"), True, False),
      ]),
    )
  let running_html = view_string(running)
  should_contain(running_html, "<span class=\"n\">1</span>")
  should_contain(running_html, "aria-label=\"Thread info — 1 running\"")
  should_contain(running_html, "info-dot live")
}

/// Viewing a channel swaps the header to `‹ <parent title>` plus the
/// channel's label (the bot's name; the frozen title when the bot row
/// is gone), with the archive chip when archived. All text nodes.
pub fn channel_breadcrumb_renders_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-parent", False)]))
    |> with_ctx
  let html = view_string(model)
  should_contain(html, "id=\"crumb\"")
  should_contain(html, "‹ ")
  should_contain(html, "RelayBeta")
  should_not_contain(html, "ch-archived-chip")
  let archived =
    step(
      model,
      // The stamp must name the SELECTION (the guard drops replies for
      // other ids): the archived chip is a ctx flip on the viewed
      // channel, not a selection change.
      ui.ChannelResolved(
        "s-parent",
        Ok(thread_registry.ChannelContext(
          parent_id: "s-parent",
          bot_id: None,
          title: "OldHat",
          archived: True,
        )),
      ),
    )
  let archived_html = view_string(archived)
  should_contain(archived_html, "ch-archived-chip")
  // Deleted bot: the frozen creation title stands in for the name.
  should_contain(archived_html, "OldHat")
}

/// Pane rows are hostile text: a bot name carrying markup renders as
/// inert text — the same pin the roster lines and turn lines carry.
pub fn pane_rows_escape_hostile_labels_test() {
  let payload = "<script>alert(1)</script>"
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-parent", False)]))
    |> step(ui.Select("s-parent"))
    |> step(
      ui.ChannelsLoaded("s-parent", [
        thread_registry.ChannelInfo(
          thread_id: "s-ch-1",
          bot_id: Some("bot-1"),
          bot_name: Some(payload),
          title: payload,
          running: False,
          archived: False,
          last_active_s: timing.wall_now_s(),
        ),
      ]),
    )
    |> step(ui.PaneToggled)
  let html = view_string(model)
  should_not_contain(html, "<script>")
  should_contain(html, "&lt;script&gt;alert(1)&lt;/script&gt;")
}

// ---- Environments section (tui-pairing plan Phase C) ----

fn env_node(thread: String, name: String, last_seen: Option(Int)) -> node.Node {
  node.Node(
    id: "n-" <> name,
    thread_id: thread,
    name: name,
    token_hash: "aabbcc",
    created_at: timing.wall_now_s() - 3600,
    last_seen_at: last_seen,
  )
}

fn env_grant(thread_id: String, use_count: Int, expires_in: Int) -> node.Grant {
  let now = timing.wall_now_s()
  node.Grant(
    id: "g-" <> thread_id,
    code_hash: node.hash_token("unused"),
    thread_id: Some(thread_id),
    created_at: now,
    expires_at: now + expires_in,
    use_count: use_count,
    last_used_at: None,
  )
}

fn load_env(
  model: ui.Model,
  nodes: List(node.Node),
  grants: List(node.Grant),
) -> ui.Model {
  step(model, ui.EnvLoaded(model.env_generation, model.selected, nodes, grants))
}

/// An env-carrying thread (a roster row in the log) renders the roster
/// with the joined node rows: last-seen ages and revokes. Everything is
/// a text node — target names are transcript text.
pub fn env_section_renders_roster_test() {
  let now = timing.wall_now_s()
  let roster_text =
    workspace.roster_attach_text("proxmox-2", ["workspace", "proxmox-2"])
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s1", False)]))
    |> step(ui.Select("s1"))
    |> step(ui.UserEcho(roster_text, Some(now), Some("system")))
    |> step(ui.PaneToggled)
    |> load_env([env_node("s1", "proxmox-2", Some(now - 120))], [])
  let html = view_string(model)
  should_contain(html, "workspace")
  should_contain(html, "local workspace")
  should_contain(html, "proxmox-2")
  should_contain(html, "last seen <time class=\"ts\" data-epoch=\"")
  should_contain(html, ">2m ago</time>")
  should_contain(html, "data-revoke-node=\"n-proxmox-2\"")
  should_contain(html, "Pair a TUI")
  // Every stored row is rostered here: no unattached group.
  should_not_contain(html, "Paired (disconnected)")
}

/// A rostered target with NO stored row renders without revoke (no
/// credential to revoke); a never-connected node reads "never
/// connected".
pub fn env_section_unpaired_and_never_connected_test() {
  let now = timing.wall_now_s()
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s1", False)]))
    |> step(ui.Select("s1"))
    |> step(ui.UserEcho(
      workspace.roster_attach_text("ghost", ["workspace", "ghost", "fresh"]),
      Some(now),
      Some("system"),
    ))
    |> step(ui.PaneToggled)
    |> load_env([env_node("s1", "fresh", None)], [])
  let html = view_string(model)
  should_contain(html, "Credentials revoked")
  should_not_contain(html, "data-revoke-node=\"n-ghost\"")
  should_contain(html, "never connected")
  should_contain(html, "data-revoke-node=\"n-fresh\"")
}

/// A stored node row NOT on this thread's roster — a disconnected TUI's
/// row awaiting the idle sweep — renders as a "Paired (disconnected)" group
/// with a Revoke button: the pairing exchange's 409 advice ("revoke it in
/// the thread info pane") must stay reachable for exactly the ghost row
/// it names. A rostered row is NOT duplicated into the group, and a
/// row of ANOTHER thread never renders here at all (names are
/// per-thread; cross-thread rows are different nodes).
pub fn env_section_unattached_ghost_rows_test() {
  let now = timing.wall_now_s()
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s1", False)]))
    |> step(ui.Select("s1"))
    |> step(ui.UserEcho(
      workspace.roster_attach_text("proxmox-2", ["workspace", "proxmox-2"]),
      Some(now),
      Some("system"),
    ))
    |> step(ui.PaneToggled)
    |> load_env(
      [
        env_node("s1", "proxmox-2", Some(now - 120)),
        env_node("s1", "plastic", Some(now - 60)),
        // Another thread's 'laptop' row: a DIFFERENT node (per-thread
        // names) — invisible here, revocable from its own thread's pane.
        env_node("s-other", "laptop", Some(now)),
      ],
      [],
    )
  let html = view_string(model)
  should_contain(html, "Paired (disconnected)")
  should_contain(html, "data-revoke-node=\"n-plastic\"")
  should_contain(html, "last seen <time class=\"ts\" data-epoch=\"")
  should_contain(html, ">1m ago</time>")
  should_not_contain(html, "data-revoke-node=\"n-laptop\"")
  // Exactly one row for the rostered node (split-and-count idiom).
  string.split(html, "data-revoke-node=\"n-proxmox-2\"")
  |> list.length
  |> should.equal(2)
}

/// A thread created without a workspace has NO roster row: the section
/// reads "no environment" and the mint button does not render (a TUI
/// could not serve it). A node row can still be bound to it (POST
/// /nodes only asks that the thread exist), and it renders as an
/// unattached row with its Revoke.
pub fn env_plain_thread_has_no_mint_test() {
  let now = timing.wall_now_s()
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s1", False)]))
    |> step(ui.Select("s1"))
    |> step(ui.PaneToggled)
    |> load_env([env_node("s1", "ghost-pair", Some(now - 30))], [])
  let html = view_string(model)
  should_contain(html, "no environment")
  should_not_contain(html, "id=\"pair-tui\"")
  // No roster → every stored row of the thread is unattached, and its
  // revoke stays reachable (the 409's advice holds on roster-less
  // threads too).
  should_contain(html, "Paired (disconnected)")
  should_contain(html, "data-revoke-node=\"n-ghost-pair\"")
}

/// The mint flow: the guard arms on request, the ONE-TIME URL display
/// takes the plaintext code (server-side only the hash is stored), and
/// the grant list renders the new row's state line.
pub fn env_mint_shows_url_once_test() {
  let roster_text =
    workspace.roster_attach_text("proxmox-2", ["workspace", "proxmox-2"])
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s1", False)]))
    |> step(ui.Select("s1"))
    |> step(ui.UserEcho(roster_text, Some(0), Some("system")))
    |> step(ui.PaneToggled)
    |> load_env([], [])
  let pending = step(model, ui.GrantMintRequested)
  pending.grant_minting |> should.be_true
  let grant = env_grant("s1", 0, 3540)
  let minted = step(pending, ui.GrantMinted("CODE123", grant))
  minted.grant_minting |> should.be_false
  let html = view_string(minted)
  should_contain(html, "http://127.0.0.1:8080/pair/CODE123")
  should_contain(html, "data-pair-url=\"CODE123\"")
  should_contain(html, "data-pair-copy=\"CODE123\"")
  should_contain(html, ">Copy</button>")
  // Wall-clock live (fixture and renderer read the clock separately):
  // pin the stable shape, not the exact minute — the exact labels are
  // the pure fn's contract (expires_in_label_test).
  should_contain(html, "expires in")
  should_not_contain(html, "expired")
  should_contain(html, "active")
  should_contain(html, "paired 0 TUIs")
}

/// "Shown once" is literal: the server-component model outlives the
/// pane, so CLOSING it retires the mint display — otherwise the live
/// credential would re-render on every reopen for the whole /ws
/// connection (Settings entering closes the pane with the same rule),
/// and a mint landing on an already-closed pane is dropped — the row
/// still lands (the write-through succeeded), the plaintext does not.
pub fn env_mint_url_retired_when_pane_closes_test() {
  let roster_text =
    workspace.roster_attach_text("proxmox-2", ["workspace", "proxmox-2"])
  let minted =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s1", False)]))
    |> step(ui.Select("s1"))
    |> step(ui.UserEcho(roster_text, Some(0), Some("system")))
    |> step(ui.PaneToggled)
    |> load_env([], [])
    |> step(ui.GrantMintRequested)
    |> step(ui.GrantMinted("CODE123", env_grant("s1", 0, 3540)))
  view_string(minted) |> should_contain("CODE123")
  // The toggle close (× button, click-outside, the badge — all ride
  // PaneToggled): the display is gone and reopening answers with the
  // mint button, never the stale URL.
  let closed = step(minted, ui.PaneToggled)
  closed.grant_minted |> should.equal(None)
  let reopened =
    closed
    |> step(ui.PaneToggled)
    |> load_env([], [])
  reopened.grant_minted |> should.equal(None)
  let html = view_string(reopened)
  should_not_contain(html, "CODE123")
  should_contain(html, "id=\"pair-tui\"")
  // Entering Settings closes the pane: the same retirement.
  let again =
    reopened
    |> step(ui.GrantMintRequested)
    |> step(ui.GrantMinted("CODE456", env_grant("s1", 0, 3540)))
  view_string(again) |> should_contain("CODE456")
  let settings = step(again, ui.SettingsToggled)
  settings.grant_minted |> should.equal(None)
  view_string(settings) |> should_not_contain("CODE456")
  // A mint landing on a closed pane: the guard releases, the row
  // lands, the code does not. (Back to the chat view first; the pane
  // stays closed — no toggle.)
  let pending =
    settings
    |> step(ui.SettingsToggled)
    |> step(ui.GrantMintRequested)
  let landed =
    step(pending, ui.GrantMinted("CODE999", env_grant("s1", 0, 3540)))
  landed.grant_minting |> should.be_false
  landed.grant_minted |> should.equal(None)
  landed.env_grants
  |> list.any(fn(g) { g.thread_id == Some("s1") })
  |> should.be_true
  view_string(landed) |> should_not_contain("CODE999")
}

/// The mint display is stamped: a mint answering for a SUPERSEDED
/// selection is dropped (the guard still releases).
pub fn env_mint_stamps_to_selection_test() {
  // The delayed-mint scenario: a mint STARTED on s1 lands after the
  // user moved to s2 — the display must be dropped (stamped with the
  // minting thread, not applied to whoever is selected now).
  let roster_text =
    workspace.roster_attach_text("proxmox-2", ["workspace", "proxmox-2"])
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s1", False), summary("s2", False)]))
    |> step(ui.Select("s1"))
    |> step(ui.UserEcho(roster_text, Some(0), Some("system")))
    |> step(ui.PaneToggled)
    |> load_env([], [])
  let pending = step(model, ui.GrantMintRequested)
  let switched = step(pending, ui.Select("s2"))
  switched.selected |> should.equal(Some("s2"))
  let minted_late =
    step(switched, ui.GrantMinted("CODE123", env_grant("s1", 0, 3540)))
  minted_late.grant_minting |> should.be_false
  minted_late.grant_minted |> should.equal(None)
  let html = view_string(minted_late)
  should_not_contain(html, "CODE123")
}

/// The grants list filters to the SELECTED thread's rows; expired-
/// but-unswept rows stay listed, labelled.
pub fn env_grants_filter_and_expire_label_test() {
  let roster_text = workspace.roster_attach_text("proxmox-2", ["workspace"])
  let now = timing.wall_now_s()
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s1", False), summary("s2", False)]))
    |> step(ui.Select("s1"))
    |> step(ui.UserEcho(roster_text, Some(now), Some("system")))
    |> step(ui.PaneToggled)
    |> load_env([], [
      env_grant("s1", 2, 1800),
      env_grant("s2", 1, 1800),
      env_grant("s1", 0, -60),
    ])
  let html = view_string(model)
  // The active row's minute count is wall-clock live (fixture and
  // renderer read the clock separately), so pin the stable parts: the
  // state word, the use-count diagnostic, and the fact it is NOT
  // expired. The exact labels are the pure fn's contract
  // (expires_in_label_test).
  should_contain(html, "active")
  should_contain(html, "paired 2 TUIs")
  should_contain(html, "expires in")
  // The past-due row is drift-safe: any wall time after the fixture
  // reads expired.
  should_contain(html, "expired · expired · paired 0 TUIs")
  // The other thread's grant never renders here.
  should_not_contain(html, "paired 1 TUI")
}

/// A revoke self-refreshes: the revoke worker re-reads and dispatches
/// the stamped EnvLoaded; here, the reply path — the revoked grant's
/// row is gone from the list, and the one-time display drops when ITS
/// grant is the one revoked.
pub fn env_revoke_reply_clears_display_test() {
  let roster_text = workspace.roster_attach_text("proxmox-2", ["workspace"])
  let grant = env_grant("s1", 0, 3540)
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s1", False)]))
    |> step(ui.Select("s1"))
    |> step(ui.UserEcho(roster_text, Some(0), Some("system")))
    |> step(ui.PaneToggled)
    |> load_env([], [grant])
    |> step(ui.GrantMintRequested)
    |> step(ui.GrantMinted("CODE123", grant))
  // A re-read lands WITHOUT the revoked grant: the display drops with
  // it (a revoked URL must not linger). The re-read carries the mint
  // request's generation (the bump proves the drop is CONTENT-based,
  // not a generation mismatch).
  let refreshed = load_env(model, [], [])
  refreshed.grant_minted |> should.equal(None)
  let html = view_string(refreshed)
  should_not_contain(html, "CODE123")
  should_not_contain(html, "data-revoke-grant")
}

/// Selection change clears the section's per-selection state (the pane
/// rule the channel rows already follow) and bumps `env_generation` so a
/// delayed read from an earlier visit to the same thread is dropped.
pub fn env_state_is_per_selection_test() {
  let roster_text = workspace.roster_attach_text("proxmox-2", ["workspace"])
  let now = timing.wall_now_s()
  let opened =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s1", False), summary("s2", False)]))
    |> step(ui.Select("s1"))
    |> step(ui.UserEcho(roster_text, Some(now), Some("system")))
    |> step(ui.PaneToggled)
  let visit1_gen = opened.env_generation
  let model =
    opened
    |> load_env([env_node("s1", "proxmox-2", Some(now))], [])
    |> step(ui.GrantMinted("CODE123", env_grant("s1", 0, 3540)))
    |> step(ui.Select("s2"))
  model.env_nodes |> should.equal([])
  model.env_grants |> should.equal([])
  model.grant_minted |> should.equal(None)
  model.env_error |> should.equal(None)
  // Revisiting s1 drops a delayed EnvLoaded from visit 1.
  let revisited = step(model, ui.Select("s1"))
  let after_stale =
    step(
      revisited,
      ui.EnvLoaded(
        visit1_gen,
        Some("s1"),
        [env_node("s1", "stale-node", Some(now))],
        [],
      ),
    )
  after_stale.env_nodes |> should.equal([])
}

/// Hostile text: a crafted roster row (transcript text — a hostile
/// payload can ride a persisted roster line) renders inert; the parsed
/// "target" is a text node like any other.
pub fn env_roster_row_is_hostile_text_test() {
  let payload =
    workspace.roster_prefix <> "workspace, <script>alert(1)</script>img."
  let now = timing.wall_now_s()
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s1", False)]))
    |> step(ui.Select("s1"))
    |> step(ui.UserEcho(payload, Some(now), Some("system")))
    |> step(ui.PaneToggled)
    |> load_env([], [])
  let html = view_string(model)
  should_not_contain(html, "<script>")
  should_contain(html, "&lt;script&gt;alert(1)&lt;/script&gt;")
}

/// The pure expiry label: minute granularity, sub-minute and past-due
/// arms (the timestamps script's ticking twin uses the same
/// thresholds).
pub fn expires_in_label_test() {
  ui.expires_in_label(1000, 1600) |> should.equal("expires in 10m")
  ui.expires_in_label(1000, 1060) |> should.equal("expires in 1m")
  ui.expires_in_label(1000, 1059) |> should.equal("expires <1m")
  ui.expires_in_label(1000, 1000) |> should.equal("expired")
  ui.expires_in_label(1000, 999) |> should.equal("expired")
}

/// The deleted-bot fallback is the frozen creation title (the as-built
/// amended the plan's "falls back to the id" — `create_dm` titled the
/// channel with the bot's name, so the fallback still reads as a name).
/// The row and the header label both use it.
pub fn deleted_bot_label_falls_back_to_title_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-parent", False)]))
    |> step(ui.Select("s-parent"))
    |> step(
      ui.ChannelsLoaded("s-parent", [
        channel_info("s-ch-1", None, False, False),
      ]),
    )
    |> step(ui.PaneToggled)
  let html = view_string(model)
  should_contain(html, "↳ RelayBeta")
  // The header badge's aria label never shows a raw bot pointer or "0 running".
  should_contain(html, "aria-label=\"Thread info — 1 channel\"")
  should_not_contain(html, "0 running")
}

/// An archived channel renders dimmed WITH its archive badge and stays
/// navigable: the row still selects it (read-only transcript, the actor
/// refuses Sends — never hidden).
pub fn archived_channel_row_stays_navigable_test() {
  let info = channel_info("s-ch-1", Some("OldHat"), False, True)
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-parent", False)]))
    |> step(ui.Select("s-parent"))
    |> step(ui.ChannelsLoaded("s-parent", [info]))
    |> step(ui.PaneToggled)
  let html = view_string(model)
  should_contain(html, "ch archived")
  should_contain(html, ">archived</span>")
  let model = step(model, ui.ChannelRowSelected(info))
  model.selected |> should.equal(Some("s-ch-1"))
  let assert Some(ctx) = model.channel_ctx
  ctx.archived |> should.be_true
}

/// A channel selection survives a list refresh on the context's word:
/// channels are absent from the (channel-free) list, so the
/// list-only rule would drop the selection — and its transcript — on
/// the very first refresh after a reload (`Flags.thread` naming a
/// channel is a supported state). The resolution rides the same effect
/// as the list and lands first; this is the update half of that order.
pub fn threads_loaded_keeps_channel_selection_test() {
  let model =
    new_model_with_thread(Some("s-channel"))
    |> step(ui.ChannelResolved(
      "s-channel",
      Ok(thread_registry.ChannelContext(
        parent_id: "s-parent",
        bot_id: Some("bot-1"),
        title: "RelayBeta",
        archived: False,
      )),
    ))
    |> step(ui.ThreadsLoaded([summary("s-parent", False)]))
  model.selected |> should.equal(Some("s-channel"))
  model.model_label |> should.equal("")
  // Once the context is gone (the channel was deleted — CASCADE), the
  // next refresh drops the selection and the ordinary auto-select picks
  // a replacement; the dropped channel's pane state goes with it (the
  // `switched` rule), so the replacement is never dressed in it.
  let model =
    step(model, ui.ChannelResolved("s-channel", Error(Nil)))
    |> step(ui.ThreadsLoaded([summary("s-parent", False)]))
  model.selected |> should.equal(Some("s-parent"))
  model.channel_ctx |> should.equal(None)
  model.channels |> should.equal([])
}

/// The context reply is stamped with the id it was asked for: a
/// selection change while the ask ran must not dress the new selection
/// in the old thread's context.
pub fn channel_resolved_drops_stale_stamp_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False)]))
    |> step(ui.Select("s-1"))
    |> step(ui.ChannelResolved(
      "s-other",
      Ok(thread_registry.ChannelContext(
        parent_id: "s-parent",
        bot_id: Some("bot-1"),
        title: "RelayBeta",
        archived: False,
      )),
    ))
  model.channel_ctx |> should.equal(None)
}

/// The rows reply is stamped with the parent it was asked for: rows for
/// a thread that is no longer selected never render.
pub fn channels_loaded_drops_stale_parent_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False)]))
    |> step(ui.Select("s-1"))
    |> step(
      ui.ChannelsLoaded("s-other", [
        channel_info("s-ch-1", Some("RelayBeta"), False, False),
      ]),
    )
  model.channels |> should.equal([])
}

/// Pane state is per-selection: any selection change (and entering
/// Settings) closes the popover and clears the rows, like `pop`.
pub fn pane_closes_on_selection_change_and_settings_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False)]))
    |> step(ui.Select("s-1"))
    |> step(
      ui.ChannelsLoaded("s-1", [
        channel_info("s-ch-1", Some("RelayBeta"), False, False),
      ]),
    )
    |> step(ui.PaneToggled)
  model.pane_open |> should.be_true
  // A DIFFERENT selection closes it; the same-id Select is a deliberate
  // no-op (the guard exists so a stray re-click cannot reset the view).
  let model =
    model
    |> step(
      ui.ThreadsLoaded([
        summary("s-1", False),
        summary("s-2", False),
      ]),
    )
    |> step(ui.Select("s-2"))
  model.pane_open |> should.be_false
  model.channels |> should.equal([])
  model.channel_ctx |> should.equal(None)
  let model =
    model
    |> step(
      ui.ChannelsLoaded("s-1", [
        channel_info("s-ch-1", Some("RelayBeta"), False, False),
      ]),
    )
    |> step(ui.PaneToggled)
    |> step(ui.SettingsToggled)
  model.pane_open |> should.be_false
}

/// The composer contextual hint renders only while viewing a child bot
/// channel; parent threads surface their channel count on `#info-btn`
/// instead of repeating permanent boilerplate under the composer (F24).
pub fn composer_hints_follow_context_test() {
  let plain =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-parent", False)]))
    |> step(ui.Select("s-parent"))
  view_string(plain) |> should_not_contain("hint-child")
  view_string(plain) |> should_not_contain("hint-parent")
  let with_rows =
    plain
    |> step(
      ui.ChannelsLoaded("s-parent", [
        channel_info("s-ch-1", Some("RelayBeta"), False, False),
      ]),
    )
  view_string(with_rows) |> should_not_contain("hint-parent")
  view_string(with_rows) |> should_not_contain("hint-child")
  view_string(with_rows) |> should_contain("<span class=\"n idle\">1</span>")
  let in_channel = with_rows |> with_ctx
  let html = view_string(in_channel)
  should_contain(html, "hint-child")
  // Text nodes are HTML-escaped (the apostrophe rides as &#39;): the
  // assert stops before the quoted title.
  should_contain(html, "bot channel of")
}

/// Mobile sidebar drawer state (Wave 2, F7): `#drawer-toggle` toggles
/// `drawer-open` on `#layout`, backdrop/close button dismisses it, and
/// thread selection (even re-selecting the open thread), `New`, `Settings`,
/// and `Info` auto-close it while sidebar filtering/toggling keeps it open.
pub fn mobile_sidebar_drawer_lifecycle_test() {
  let base =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s1", False), summary("s2", False)]))
    |> step(ui.Select("s1"))
  base.drawer_open |> should.equal(False)
  view_string(base) |> should_contain("id=\"drawer-toggle\"")
  view_string(base)
  |> should_contain("aria-controls=\"sidebar\" aria-expanded=\"false\"")
  view_string(base) |> should_not_contain("class=\"drawer-open\"")

  // Open the drawer
  let opened = step(base, ui.DrawerToggled)
  opened.drawer_open |> should.equal(True)
  view_string(opened) |> should_contain("class=\"drawer-open\"")
  view_string(opened)
  |> should_contain("aria-controls=\"sidebar\" aria-expanded=\"true\"")

  // Sidebar controls (archived toggle, tag filter) keep the drawer open
  let toggled_arch = step(opened, ui.ArchivedToggled)
  toggled_arch.drawer_open |> should.equal(True)
  let filtered = step(opened, ui.TagFilterChanged("nix"))
  filtered.drawer_open |> should.equal(True)

  // Selecting another thread auto-closes the drawer
  let switched = step(opened, ui.Select("s2"))
  switched.drawer_open |> should.equal(False)
  switched.selected |> should.equal(Some("s2"))

  // Re-selecting the already-selected thread still closes the drawer
  let reopened = step(switched, ui.DrawerToggled)
  let same_pick = step(reopened, ui.Select("s2"))
  same_pick.drawer_open |> should.equal(False)

  // Clicking New auto-closes the drawer (both from selected and from compose-new)
  let after_new = step(step(base, ui.DrawerToggled), ui.NewThreadToggled)
  after_new.drawer_open |> should.equal(False)
  after_new.selected |> should.equal(None)
  let after_new_again =
    step(step(after_new, ui.DrawerToggled), ui.NewThreadToggled)
  after_new_again.drawer_open |> should.equal(False)

  // Backdrop/close button, Settings, and Info pane all close the drawer
  step(opened, ui.DrawerClosed).drawer_open |> should.equal(False)
  step(opened, ui.PaneToggled).drawer_open |> should.equal(False)
  let in_settings = step(opened, ui.SettingsToggled)
  in_settings.drawer_open |> should.equal(False)
  view_string(in_settings) |> should_not_contain("id=\"drawer-toggle\"")
}

/// The Details section renders the selected thread's metadata: an
/// ordinary selection reads the summary (bot, provider·model, created
/// age); a channel selection reads the context (bot, parent). Text
/// nodes throughout.
pub fn pane_details_render_from_summary_and_ctx_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-parent", False)]))
    |> step(ui.Select("s-parent"))
    |> step(ui.PaneToggled)
  let html = view_string(model)
  should_contain(html, "Provider / model")
  should_contain(html, "Created")
  // created_at 0 renders as years-ago; the shape is what is pinned.
  should_contain(html, "ago")
  let in_channel = model |> with_ctx
  let html = view_string(in_channel)
  should_contain(html, ">Parent</span>")
  // The parent's DISPLAY title (the untitled fallback), not the id.
  should_contain(html, "Untitled thread")
  should_not_contain(html, "Provider / model")
}

/// A replaced selection (a dropped thread auto-replaced by the first
/// active one — e.g. a viewed channel whose parent was deleted: the
/// CASCADE takes the channel) resets the TRANSCRIPT state too, not
/// just the pane fields: the replacement's Join replay appends to the
/// log, so the vanished thread's lines would bleed into it. Ended
/// alone covers only the no-replacement drop; `switched` covers this
/// path (the CodeRabbit review finding).
pub fn replacement_auto_select_resets_vanished_channel_test() {
  let info = channel_info("s-channel", Some("RelayBeta"), False, False)
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-parent", False)]))
    |> step(ui.Select("s-parent"))
    |> step(ui.ChannelsLoaded("s-parent", [info]))
    |> step(ui.ChannelRowSelected(info))
    // The viewed channel's transcript has content.
    |> step(ui.UserEcho("channel line", None, None))
  // The channel is gone (deleted directly — its resolution refuses),
  // while the parent remains listed: the next refresh drops the
  // selection and auto-selects the parent as the replacement.
  let model = step(model, ui.ChannelResolved("s-channel", Error(Nil)))
  let model = step(model, ui.ThreadsLoaded([summary("s-parent", False)]))
  model.selected |> should.equal(Some("s-parent"))
  // The vanished channel's transcript did not survive the switch.
  model.log |> should.equal([])
  model.streaming |> should.be_false
  model.channel_ctx |> should.equal(None)
  model.channels |> should.equal([])
}

/// Toggling the pane open re-asks for fresh rows (the effect carries
/// the ask; here we pin the update half: opening on a selection with
/// rows keeps them, and the badge's aria state follows).
pub fn pane_toggle_aria_tracks_open_state_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-parent", False)]))
    |> step(ui.Select("s-parent"))
    |> step(
      ui.ChannelsLoaded("s-parent", [
        channel_info("s-ch-1", Some("RelayBeta"), False, False),
      ]),
    )
  let closed_html = view_string(model)
  should_contain(closed_html, "aria-expanded=\"false\"")
  should_not_contain(closed_html, ">Thread info<")
  let open_html = model |> step(ui.PaneToggled) |> view_string
  should_contain(open_html, "aria-expanded=\"true\"")
  should_contain(open_html, "Thread info")
}

// ---------------------------------------------------------------------------
// Multi-session settings sync
// ---------------------------------------------------------------------------

/// Regression: two live sessions sharing one server. Session A stays on
/// Settings after adding a provider; Session B adds a bot for that provider
/// and starts a chat with it; when Session A exits Settings, the sidebar
/// must reflect the new thread (and bot provenance) instead of staying
/// empty.
pub fn settings_exit_syncs_threads_and_bots_from_other_session_test() {
  let #(registry, providers, bots) =
    start_offline_registries_with_resolver(
      fn(_) { Ok(Nil) },
      fn(_endpoint) { Error(openai.Transport("offline test")) },
      dead_resolver(),
    )
  let #(session_a, client_a) = boot_create_runtime(registry, providers, bots)
  let #(session_b, client_b) = boot_create_runtime(registry, providers, bots)

  let _ = collect_until_quiet(client_a, 10, 10, "")
  let _ = collect_until_quiet(client_b, 10, 10, "")

  // Session A opens Settings and adds a new provider.
  lustre.send(to: session_a, message: lustre.dispatch(ui.SettingsToggled))
  let _ = wait_for_patch(client_a, "Back to chat", 20)
  lustre.send(
    to: session_a,
    message: lustre.dispatch(
      ui.Settings(ui_settings.Submitted(
        "second-prov",
        "http://127.0.0.1:9999/v1",
        "",
      )),
    ),
  )
  let _ = wait_for_patch(client_a, "second-prov", 40)

  let assert Ok(all_providers) = provider_registry.list_providers(providers)
  let assert Ok(second_prov) =
    list.find(all_providers, fn(p) { p.name == "second-prov" })

  // Session B opens Settings -> Bots tab and adds a bot for that provider.
  lustre.send(to: session_b, message: lustre.dispatch(ui.SettingsToggled))
  lustre.send(
    to: session_b,
    message: lustre.dispatch(
      ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)),
    ),
  )
  lustre.send(
    to: session_b,
    message: lustre.dispatch(
      ui.Settings(ui_settings.BotSubmitted(
        "SessionB Bot",
        "",
        second_prov.id,
        "smart",
        "",
        "",
        "",
        "thread",
        "none",
        "",
      )),
    ),
  )
  let _ = wait_for_patch(client_b, "SessionB Bot", 40)

  let assert Ok(all_bots) = bot_registry.list_bots(bots)
  let assert Ok(new_bot) =
    list.find(all_bots, fn(b) { b.name == "SessionB Bot" })

  // Session B exits Settings and starts a chat with the new bot.
  lustre.send(to: session_b, message: lustre.dispatch(ui.SettingsToggled))
  lustre.send(
    to: session_b,
    message: lustre.dispatch(ui.CreateBotChanged(new_bot.id)),
  )
  lustre.send(
    to: session_b,
    message: lustre.dispatch(ui.SendRequested("hello from session b")),
  )
  let _ = wait_for_thread_count(registry, 1, 40)
  let _ = wait_for_patch(client_b, "hello from session b", 40)

  // Session A exits Settings: the chat list must refresh and show Session B's
  // thread (plus its bot name in the subtitle).
  let _ = collect_until_quiet(client_a, 5, 5, "")
  lustre.send(to: session_a, message: lustre.dispatch(ui.SettingsToggled))
  let after_exit = collect_until_quiet(client_a, 20, 10, "")
  should_contain(after_exit, "hello from session b")
  should_contain(after_exit, "SessionB Bot")
}

/// Entering Settings and switching Settings tabs both refresh providers and
/// bots so additions from another session appear without a page reload.
pub fn settings_enter_and_tab_switch_sync_other_session_changes_test() {
  let #(registry, providers, bots) =
    start_offline_registries(fn(_) { Ok(Nil) }, fn(_endpoint) {
      Error(openai.Transport("offline test"))
    })
  let #(session_a, client_a) = boot_create_runtime(registry, providers, bots)
  let _ = collect_until_quiet(client_a, 10, 10, "")

  // Another session adds a provider while Session A is in ChatView.
  let assert Ok(added_prov) =
    provider_registry.create(
      providers,
      provider.ProviderParams(
        name: "later-prov",
        base_url: "http://127.0.0.1:9999/v1",
        api_key: None,
      ),
    )

  // Opening Settings must pick up the new provider.
  lustre.send(to: session_a, message: lustre.dispatch(ui.SettingsToggled))
  let _ = wait_for_patch(client_a, "later-prov", 40)

  // Another session adds a bot while Session A sits on the default Bots tab.
  let assert Ok(_) =
    bot_registry.create_bot(
      bots,
      bot.BotParams(
        name: "TabSwitch Bot",
        description: "",
        provider_id: added_prov.id,
        model: "smart",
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

  // Switching to the Providers tab refreshes both lists, picking up the new bot.
  lustre.send(
    to: session_a,
    message: lustre.dispatch(
      ui.Settings(ui_settings.TabSelected(ui_settings.ProvidersTab)),
    ),
  )
  let _ = wait_for_patch(client_a, "TabSwitch Bot", 40)
}

/// Fresh-database first-run scenario: Session A auto-opens Settings, adds
/// the first provider (staying on Settings per #187), Session B adds a bot
/// for that provider and starts a chat, then Session A exits Settings and
/// sees the new chat and bot immediately.
pub fn first_run_settings_exit_syncs_other_session_chat_test() {
  let mock = store_mock.start()
  let seam = store_mock.seam(mock)
  let assert Ok(started_providers) =
    provider_registry.start_with_model_fetcher(
      test_config(),
      seam,
      process.new_name("nexus_ui_first_prov_providers"),
      fn(_endpoint) { Error(openai.Transport("offline test")) },
    )
  let bots_name = process.new_name("nexus_ui_first_prov_bots")
  let assert Ok(started_bots) =
    bot_registry.start(
      seam,
      bots_name,
      fn(names) { Ok(names) },
      fn(servers) { Ok(servers) },
      fn() { bot_registry.ToolCatalog([]) },
    )
  let factory_name = process.new_name("nexus_ui_first_prov_factory")
  let assert Ok(_factory) =
    factory_supervisor.start(thread_registry.factory_builder(factory_name))
  let assert Ok(started_registry) =
    thread_registry.start_with_toolset(
      test_config(),
      factory_supervisor.get_by_name(factory_name),
      process.new_name("nexus_ui_first_prov_registry"),
      seam,
      toolset(unused_turn_runner),
      fn() { [] },
      dead_resolver(),
      bots_name,
      dict.new(),
      dict.new(),
    )
  let registry = started_registry.data
  let providers = started_providers.data
  let bots = started_bots.data

  // Session A connects to a fresh empty database -> auto-opens Settings.
  let #(session_a, client_a) = boot_create_runtime(registry, providers, bots)
  let _ = wait_for_patch(client_a, "No providers yet.", 40)

  // Session A adds the first provider and remains on Settings.
  lustre.send(
    to: session_a,
    message: lustre.dispatch(
      ui.Settings(ui_settings.Submitted(
        "first-prov",
        "http://127.0.0.1:9999/v1",
        "",
      )),
    ),
  )
  let _ = wait_for_patch(client_a, "first-prov", 40)
  let assert Ok([first_prov]) = provider_registry.list_providers(providers)

  // Session B adds a bot for that provider and starts a chat.
  let assert Ok(other_bot) =
    bot_registry.create_bot(
      bots,
      bot.BotParams(
        name: "Other Bot",
        description: "",
        provider_id: first_prov.id,
        model: "smart",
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
    thread_registry.create(
      registry,
      thread_registry.NewThread(
        provider_id: first_prov.id,
        model: "smart",
        system_prompt: None,
        bot_id: other_bot.id,
        toolset: None,
        mcp_servers: [],
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "created while away",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )

  // Session A exits Settings and must see the chat list and bot immediately.
  let _ = collect_until_quiet(client_a, 5, 5, "")
  lustre.send(to: session_a, message: lustre.dispatch(ui.SettingsToggled))
  let seen = collect_until_quiet(client_a, 20, 10, "")
  should_contain(seen, "created while away")
  should_contain(seen, "Other Bot")
}

/// If a refresh already listed the fresh thread before the create worker's
/// `Created` reply lands, `Created` deduplicates instead of duplicating the
/// row in the sidebar.
pub fn created_deduplicates_already_listed_thread_test() {
  let s = summary("s-1", False)
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([s]))
    |> step(ui.Created(s))
  list.length(model.threads) |> should.equal(1)
}

/// A stale `ThreadsRefreshed` snapshot captured BEFORE `Created` (older
/// `threads_gen`) must not drop or deselect the just-created thread; a
/// post-create refresh carrying the current generation applies normally.
pub fn stale_threads_refresh_after_created_keeps_new_thread_test() {
  let old = summary("s-old", False)
  let fresh = summary("s-new", False)
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([old]))
    |> step(ui.NewThreadToggled)
    |> step(ui.Created(fresh))
    |> step(ui.UserEcho("draft", None, None))
  let post_gen = model.threads_gen
  should.be_true(post_gen > 0)
  model.selected |> should.equal(Some("s-new"))

  // Stale snapshot predating `Created`: dropped, selection and log stay.
  let after_stale = step(model, ui.ThreadsRefreshed(post_gen - 1, [old]))
  after_stale.selected |> should.equal(Some("s-new"))
  list.any(after_stale.threads, fn(t) { t.id == "s-new" }) |> should.be_true
  list.length(after_stale.log) |> should.equal(1)

  // Current-generation snapshot (e.g. after external delete): applies.
  let after_current = step(after_stale, ui.ThreadsRefreshed(post_gen, [old]))
  after_current.selected |> should.equal(Some("s-old"))
  list.any(after_current.threads, fn(t) { t.id == "s-new" }) |> should.be_false
}

/// Opening the bot inline editor refreshes `bot_list` so edits made in
/// another session while this session sat on the Bots tab appear in the
/// editor instead of stale prefilled values.
pub fn bot_edit_toggle_refreshes_bots_from_other_session_test() {
  let #(registry, providers, bots) =
    start_offline_registries(fn(_) { Ok(Nil) }, fn(_endpoint) {
      Error(openai.Transport("offline test"))
    })
  let #(session_a, client_a) = boot_create_runtime(registry, providers, bots)
  let _ = collect_until_quiet(client_a, 10, 10, "")

  // Session A opens Settings -> Bots tab.
  lustre.send(to: session_a, message: lustre.dispatch(ui.SettingsToggled))
  lustre.send(
    to: session_a,
    message: lustre.dispatch(
      ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)),
    ),
  )
  let _ = collect_until_quiet(client_a, 10, 10, "")

  // Another session renames, re-models, and changes the toolset of the
  // fixture bot while Session A sits on the Bots tab.
  let assert Ok(_) =
    bot_registry.update_bot(
      bots,
      store_mock.fixture_bot_id,
      bot.BotUpdate(
        name: Some("Renamed Elsewhere"),
        description: None,
        provider_id: None,
        model: Some("fast-updated"),
        system_prompt: None,
        tools: Some(Some(["codemode"])),
        mcp_servers: None,
        allow_inbound: None,
        context_window: None,
        workspace_mode: None,
        workspace_net: None,
        workspace_domains: None,
        skill_mode: option.None,
        skill_ids: option.None,
      ),
    )

  // Session A clicks Edit on the bot with its stale row args (tools: None):
  // opening the editor must reload bots AND reconcile tool-picker state so
  // saving the untouched form preserves the remote toolset change.
  lustre.send(
    to: session_a,
    message: lustre.dispatch(
      ui.Settings(
        ui_settings.BotEditToggled(
          store_mock.fixture_bot_id,
          store_mock.fixture_provider_id,
          "alias-1",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    ),
  )
  let seen = collect_until_quiet(client_a, 20, 10, "")
  should_contain(seen, "Renamed Elsewhere")
  should_contain(seen, "fast-updated")

  // Submit the edit form without touching tools: the remote toolset must
  // survive instead of being reset back to None (default tools).
  lustre.send(
    to: session_a,
    message: lustre.dispatch(
      ui.Settings(ui_settings.BotEditSubmitted(
        store_mock.fixture_bot_id,
        "Renamed Elsewhere",
        "",
        store_mock.fixture_provider_id,
        "fast-updated",
        "",
        "",
        "",
        "thread",
        "none",
        "",
      )),
    ),
  )
  let _ = collect_until_quiet(client_a, 20, 10, "")
  let assert Ok(saved) = bot_registry.get_bot(bots, store_mock.fixture_bot_id)
  saved.tools |> should.equal(Some(["codemode"]))
}

/// Pure reconciliation checks for `sync_edited_bot`:
/// 1. User tool-picker clicks disarm pending sync so a late `BotsLoaded`
///    cannot overwrite local edits.
/// 2. If the edited bot was deleted in another session, `BotsLoaded` closes
///    the inline editor cleanly.
pub fn bot_edit_sync_respects_local_edits_and_remote_delete_test() {
  let remote_bot =
    bot.Bot(
      id: "b1",
      name: "Bot",
      description: "",
      provider_id: "p1",
      model: "smart",
      system_prompt: None,
      tools: Some(["codemode"]),
      mcp_servers: [],
      allow_inbound: True,
      created_at: 0,
      updated_at: 0,
      context_window: None,
      workspace_mode: bot.WorkspaceThread,
      workspace_net: bot.NetNone,
      workspace_domains: [],
      skill_mode: bot.SkillsSelected,
      skill_ids: [],
    )
  // Opening arms sync, then user flips Custom ON and ticks `http_fetch`
  // before `BotsLoaded` arrives -> local choice must win.
  let edited =
    new_model()
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> step(ui.Settings(ui_settings.BotToolsCustomToggled))
    |> step(ui.Settings(ui_settings.BotToolToggled("http_fetch")))
    |> step(ui.BotsLoaded([remote_bot]))
  edited.settings.bot_tools_custom |> should.be_true
  edited.settings.bot_tools_picked |> should.equal(["http_fetch"])

  // Opening with a bot that was deleted elsewhere -> `BotsLoaded([])` closes
  // the editor cleanly.
  let vanished =
    new_model()
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> step(ui.BotsLoaded([]))
  vanished.settings.bot_edit |> should.equal(None)
  vanished.settings.bot_alias_provider |> should.equal(None)
}

fn empty_usage() -> thread.ContextUsage {
  thread.ContextUsage(
    tokens: 0,
    source: thread.Estimated,
    context_window: None,
    last_prompt_tokens: None,
    last_cached_tokens: None,
    bytes_per_token: thread.default_bytes_per_token,
  )
}

// ---------------------------------------------------------------------------
// Context monitoring (Phase 1): usage pill, tooltip, bot context_window form
// ---------------------------------------------------------------------------

pub fn usage_pill_formatting_and_warn_threshold_test() {
  ui.format_tokens_compact(0) |> should.equal("0")
  ui.format_tokens_compact(850) |> should.equal("850")
  ui.format_tokens_compact(1500) |> should.equal("1.5k")
  ui.format_tokens_compact(42_180) |> should.equal("42k")
  ui.format_tokens_compact(128_000) |> should.equal("128k")
  ui.format_tokens_compact(1_000_000) |> should.equal("1M")
  ui.format_tokens_compact(1_500_000) |> should.equal("1.5M")

  let measured =
    thread.ContextUsage(
      tokens: 42_180,
      source: thread.Measured,
      context_window: Some(128_000),
      last_prompt_tokens: Some(42_180),
      last_cached_tokens: Some(39_400),
      bytes_per_token: 4.0,
    )
  ui.usage_pill_label(measured) |> should.equal("42k / 128k (32%)")
  ui.usage_pill_warn(measured) |> should.be_false
  let tip = ui.usage_pill_tooltip(measured)
  should_contain(tip, "42,180 / 128,000 tokens")
  should_contain(tip, "Prompt: 42,180 · Cached: 39,400 (93%)")

  let estimated_no_cap =
    thread.ContextUsage(
      tokens: 4200,
      source: thread.Estimated,
      context_window: None,
      last_prompt_tokens: None,
      last_cached_tokens: None,
      bytes_per_token: 4.0,
    )
  ui.usage_pill_label(estimated_no_cap) |> should.equal("~4.2k tok")
  ui.usage_pill_warn(estimated_no_cap) |> should.be_false
  should_contain(ui.usage_pill_tooltip(estimated_no_cap), "~4,200 tokens")
  should_contain(ui.usage_pill_tooltip(estimated_no_cap), "(estimated)")

  let high =
    thread.ContextUsage(
      ..measured,
      tokens: 102_400,
      context_window: Some(128_000),
    )
  ui.usage_pill_warn(high) |> should.be_true
}

pub fn view_renders_context_usage_pill_and_resets_on_switch_test() {
  let usage =
    thread.ContextUsage(
      tokens: 105_000,
      source: thread.Measured,
      context_window: Some(128_000),
      last_prompt_tokens: Some(104_000),
      last_cached_tokens: Some(90_000),
      bytes_per_token: 3.8,
    )
  // Unconfigured zero-token thread hides the pill cleanly.
  let quiet =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False), summary("s-2", False)]))
    |> step(ui.Hello("smart", empty_usage()))
  quiet |> view_string |> should_not_contain("id=\"context-usage\"")

  // UsageUpdated renders the pill with warn class and tooltip.
  let active = step(quiet, ui.UsageUpdated(usage))
  let html = view_string(active)
  should_contain(html, "id=\"context-usage\"")
  should_contain(html, "class=\"usage-pill warn\"")
  should_contain(html, "105k / 128k (82%)")
  should_contain(html, "Prompt: 104,000 · Cached: 90,000 (86%)")

  // Switching threads clears stale usage until the new thread's Hello lands.
  let switched = step(active, ui.Select("s-2"))
  switched.usage |> should.equal(None)
  switched |> view_string |> should_not_contain("id=\"context-usage\"")
}

pub fn bot_settings_form_shows_provider_context_hint_and_validates_int_test() {
  let model =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
    |> step(
      ui.Settings(
        ui_settings.BotAliasesLoaded("p1", [
          openai.ModelInfo("qwen-32b", Some(131_072)),
          openai.ModelInfo("plain", None),
        ]),
      ),
    )
    |> step(ui.Settings(ui_settings.BotModelChanged("qwen-32b")))

  let html = view_string(model)
  should_contain(html, "name=\"context_window\"")
  should_contain(html, "Provider reports 131,072 tokens")

  // Switching tabs stands down the open Add Bot dialog and resets its
  // generation key + draft so reopening starts clean (Settings Wave 2 F2).
  let reopened =
    model
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.ProvidersTab)))
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
  reopened.settings.add_bot_form_gen |> should.equal(1)
  reopened |> view_string |> should_not_contain("Provider reports")

  // Model with no reported context length hides the helper text.
  let no_hint =
    step(model, ui.Settings(ui_settings.BotModelChanged("plain")))
    |> view_string
  should_not_contain(no_hint, "Provider reports")

  // Non-integer context_window keeps the add form open and records an error.
  let invalid =
    step(
      model,
      ui.Settings(ui_settings.BotSubmitted(
        "MyBot",
        "",
        "p1",
        "qwen-32b",
        "",
        "",
        "128k",
        "thread",
        "none",
        "",
      )),
    )
  invalid.settings.bots_open |> should.be_true
  invalid.settings.bot_last_error
  |> should.equal(Some("context window must be a whole number of tokens"))
}

// ---------------------------------------------------------------------------
// Context compaction (Phase 2): `/compact [focus]` & inline `<details>` divider
// ---------------------------------------------------------------------------

pub fn compact_slash_command_routes_and_handles_edge_cases_test() {
  // Compose-new (no selected thread): `/compact` refuses with a clear note
  // and preserves the composer draft (no re-key).
  let initial = new_model()
  let compose_new =
    initial
    |> step(ui.SendRequested("/compact"))
  compose_new.compacting |> should.be_false
  compose_new.composer |> should.equal(initial.composer)
  compose_new
  |> view_string
  |> should_contain("Nothing to compact in a new thread")

  // `/etc/hosts` is NOT swallowed by `/compact` parsing (dispatches as normal message).
  let selected =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False)]))
    |> step(ui.Hello("smart", empty_usage()))
  let path_send =
    selected
    |> step(ui.SendRequested("/etc/hosts"))
  path_send.compacting |> should.be_false
  path_send |> view_string |> should_not_contain("Nothing to compact")

  // Over-long focus preserves the composer draft so the user can trim and retry.
  let over_focus =
    selected
    |> step(ui.SendRequested("/compact " <> string.repeat("a", 1001)))
  over_focus.composer |> should.equal(selected.composer)
  over_focus |> view_string |> should_contain("at most 1000 characters")

  // Valid `/compact` arms `compacting`, re-keys composer on `CompactAccepted`,
  // disables Send, enables Stop, and shows "Compacting context…".
  let submitted =
    selected
    |> step(ui.SendRequested("/compact preserve paths"))
  submitted.compacting |> should.be_true
  let accepted = step(submitted, ui.CompactAccepted)
  accepted.composer |> should.equal(selected.composer + 1)
  let running =
    accepted
    |> step(ui.CompactionStarted(transcript.ManualCompact))
  running.compacting |> should.be_true
  let running_html = view_string(running)
  should_contain(running_html, "Compacting context")
  should_contain(running_html, "id=\"stop\"")
  should_not_contain(running_html, "id=\"stop\" disabled")

  // Ordering safety: if a fast compaction finishes before `CompactAccepted`
  // arrives, `CompactAccepted` rotates the composer without re-locking `compacting`.
  let fast_done =
    submitted
    |> step(ui.CompactionFinished(transcript.ManualCompact, None))
    |> step(ui.CompactAccepted)
  fast_done.compacting |> should.be_false
  fast_done.composer |> should.equal(selected.composer + 1)

  // Real dispatch rejection codes map to their user-facing notes and clear `compacting`.
  let busy_note = step(running, ui.CompactRejected("busy"))
  busy_note.compacting |> should.be_false
  busy_note
  |> view_string
  |> should_contain("a reply or compaction is already in progress")

  let nothing_note = step(selected, ui.CompactRejected("nothing_to_compact"))
  nothing_note
  |> view_string
  |> should_contain("Not enough conversation history to compact yet")

  let focus_note = step(selected, ui.CompactRejected("focus_too_long"))
  focus_note
  |> view_string
  |> should_contain("Compact instructions must be at most 1000 characters")

  let gone_note = step(selected, ui.CompactRejected("gone"))
  gone_note |> view_string |> should_contain("thread ended")

  let refused_note = step(selected, ui.CompactRejected("channel archived"))
  refused_note
  |> view_string
  |> should_contain("compact failed: channel archived")
}

pub fn compaction_divider_renders_hostile_text_safely_and_matches_replay_test() {
  let cp =
    transcript.Compaction(
      cutoff_index: 3,
      summary: "## Goal & Constraints\nDo not run <script>alert('xss')</script>.",
      roster_snapshot: None,
      focus: Some("keep <script>bad()</script> escaped"),
      trigger: transcript.ManualCompact,
      before_tokens: Some(4200),
      after_tokens: Some(900),
      created_at: 1_700_000_000,
    )

  // Live compaction after 2 turns with 1 kept tail user message places the
  // divider chronologically between turn 1 and turn 2.
  let live =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False)]))
    |> step(ui.Hello("smart", empty_usage()))
    |> step(ui.UserEcho("turn 1", None, None))
    |> step(ui.AssistantFull("answer 1", None))
    |> step(ui.UserEcho("turn 2", None, None))
    |> step(ui.AssistantFull("answer 2", None))
    |> step(ui.CompactionStarted(transcript.ManualCompact))
    |> step(ui.Compacted(cp, 1))
    |> step(ui.CompactionFinished(transcript.ManualCompact, None))

  live.compacting |> should.be_false

  // Reload replay sends events in chronological order with kept_user_messages = 0.
  let replayed =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False)]))
    |> step(ui.Hello("smart", empty_usage()))
    |> step(ui.UserEcho("turn 1", None, None))
    |> step(ui.AssistantFull("answer 1", None))
    |> step(ui.Compacted(cp, 0))
    |> step(ui.UserEcho("turn 2", None, None))
    |> step(ui.AssistantFull("answer 2", None))

  // Live log placement is IDENTICAL to reload replay!
  live.log |> should.equal(replayed.log)

  let html = view_string(live)
  should_contain(html, "class=\"turn compaction\"")
  should_contain(html, "<details")
  should_contain(html, "<summary class=\"compaction-label\">")
  should_contain(html, "4.2k")
  should_contain(html, "900 tokens")
  should_contain(html, "Focus:")
  // Hostile text in both summary and focus is rendered as escaped text nodes, never raw HTML.
  should_not_contain(html, "<script>")
  should_contain(html, "&lt;script&gt;")
}

pub fn archived_ordinary_thread_disables_composer_and_shows_restore_bar_test() {
  let archived = meta_summary("s-arch", "Old", False, [], True, 1_700_000_000)
  let model =
    new_model()
    |> step(ui.Select("s-arch"))
    |> step(ui.ThreadsLoaded([archived]))

  let html = view_string(model)
  should_contain(html, "ch-archived-chip")
  should_contain(html, "id=\"archived-bar\"")
  should_contain(html, "This thread is archived.")
  should_contain(html, "id=\"restore-thread\"")
  should_contain(html, ">Restore</button>")
  should_contain(html, "Archived — restore to send messages")
  should_not_contain(html, "data-mobile-placeholder")
  // Both textarea and Send button are disabled while archived.
  should_contain(html, "disabled id=\"input\"")
  should_contain(html, "disabled id=\"send\"")

  // SendRequested and /compact are ignored while archived (no compacting lock,
  // no composer rotation, no note appended).
  let after_send = step(model, ui.SendRequested("hello"))
  after_send.composer |> should.equal(model.composer)
  after_send.streaming |> should.be_false
  after_send.log |> should.equal(model.log)

  let after_compact = step(model, ui.SendRequested("/compact"))
  after_compact.compacting |> should.be_false
  after_compact.composer |> should.equal(model.composer)

  // Clicking Restore keeps the thread selected, and once the refreshed summary
  // lands, the archived chip and bar disappear and the composer wakes.
  let restored_pending = step(model, ui.Archived("s-arch", False))
  restored_pending.selected |> should.equal(Some("s-arch"))
  let restored = meta_summary("s-arch", "Old", False, [], False, 1_700_000_000)
  let active_html =
    restored_pending
    |> step(ui.ThreadsLoaded([restored]))
    |> view_string
  should_not_contain(active_html, "ch-archived-chip")
  should_not_contain(active_html, "id=\"archived-bar\"")
  should_not_contain(active_html, "id=\"restore-thread\"")
  should_not_contain(active_html, "disabled id=\"input\"")
  should_not_contain(active_html, "disabled id=\"send\"")
  should_contain(
    active_html,
    "Send a message… (Enter · Shift+Enter for a new line)",
  )
  should_contain(active_html, "data-mobile-placeholder=\"Send a message…\"")
}

pub fn archived_channel_shows_appropriate_restore_bar_test() {
  let archived_parent =
    meta_summary("s-parent", "Parent", False, [], True, 1_700_000_000)
  let active_parent =
    meta_summary("s-parent", "Parent", False, [], False, 1_700_000_000)
  let archived_ctx =
    thread_registry.ChannelContext(
      parent_id: "s-parent",
      bot_id: None,
      title: "RelayBeta",
      archived: True,
    )

  // Channel archived with its parent -> offers "Restore parent".
  let with_archived_parent =
    new_model()
    |> step(ui.Select("s-ch"))
    |> step(ui.ChannelResolved("s-ch", Ok(archived_ctx)))
    |> step(ui.ThreadsLoaded([archived_parent]))
    |> view_string
  should_contain(with_archived_parent, "id=\"archived-bar\"")
  should_contain(
    with_archived_parent,
    "This channel is archived with its parent thread.",
  )
  should_contain(with_archived_parent, ">Restore parent</button>")
  should_contain(with_archived_parent, "Archived — restore to send messages")
  should_contain(with_archived_parent, "disabled id=\"input\"")
  should_contain(with_archived_parent, "disabled id=\"send\"")

  // Channel archived individually while parent is active -> offers "Restore".
  let with_active_parent =
    new_model()
    |> step(ui.Select("s-ch"))
    |> step(ui.ChannelResolved("s-ch", Ok(archived_ctx)))
    |> step(ui.ThreadsLoaded([active_parent]))
    |> view_string
  should_contain(with_active_parent, "This channel is archived.")
  should_contain(with_active_parent, ">Restore</button>")

  // Nested grandchild channel (parent not in top-level threads) -> offers "Go to parent".
  let nested_ctx =
    thread_registry.ChannelContext(
      parent_id: "s-ch-parent",
      bot_id: None,
      title: "RelayGamma",
      archived: True,
    )
  let nested_html =
    new_model()
    |> step(ui.Select("s-grandchild"))
    |> step(ui.ChannelResolved("s-grandchild", Ok(nested_ctx)))
    |> step(ui.ThreadsLoaded([archived_parent]))
    |> view_string
  should_contain(nested_html, "id=\"archived-bar\"")
  should_contain(nested_html, ">Go to parent</button>")
}

pub fn compose_new_with_only_archived_threads_stays_enabled_test() {
  let archived = meta_summary("s-arch", "Old", False, [], True, 1_700_000_000)
  let html =
    new_model()
    |> step(ui.BotsLoaded([bot_row("b1", "Writer", "", None)]))
    |> step(ui.ThreadsLoaded([archived]))
    |> view_string
  // Compose-new (`selected: None`) is never treated as archived: with a bot
  // available, both the input and Send button stay enabled.
  should_not_contain(html, "ch-archived-chip")
  should_not_contain(html, "id=\"archived-bar\"")
  should_not_contain(html, "disabled id=\"input\"")
  should_not_contain(html, "disabled id=\"send\"")
}

pub fn bot_settings_workspace_policy_fields_summary_and_validation_test() {
  let shared_proxy_bot =
    bot.Bot(
      ..bot_row("b-net", "Researcher", "", None),
      workspace_mode: bot.WorkspaceBot,
      workspace_net: bot.NetProxy,
      workspace_domains: ["api.github.com", "*.pypi.org"],
      skill_mode: bot.SkillsSelected,
      skill_ids: [],
    )
  let list_model =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([shared_proxy_bot]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))

  should_contain(
    view_string(list_model),
    "workspace: shared per bot · network: proxy (api.github.com, *.pypi.org)",
  )

  let model =
    list_model
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))

  let html = view_string(model)
  should_contain(html, "name=\"workspace_mode\"")
  should_contain(html, "name=\"workspace_net\"")
  should_contain(html, "name=\"workspace_domains\"")

  // Parsing newline/comma-separated domains trims and drops blank entries.
  ui_settings.parse_workspace_domains_field(
    "api.github.com, *.pypi.org\n\n  docs.rs  ",
  )
  |> should.equal(["api.github.com", "*.pypi.org", "docs.rs"])

  // Invalid workspace_net keeps form open and surfaces clear error.
  let invalid =
    step(
      model,
      ui.Settings(ui_settings.BotSubmitted(
        "BadBot",
        "",
        "p1",
        "smart",
        "",
        "",
        "",
        "thread",
        "bogus",
        "",
      )),
    )
  invalid.settings.bots_open |> should.be_true
  invalid.settings.bot_last_error
  |> should.equal(Some("workspace network must be 'none', 'proxy', or 'host'"))

  // Invalid workspace_mode keeps form open and surfaces clear error.
  let invalid_mode =
    step(
      model,
      ui.Settings(ui_settings.BotSubmitted(
        "BadModeBot",
        "",
        "p1",
        "smart",
        "",
        "",
        "",
        "bogus",
        "none",
        "",
      )),
    )
  invalid_mode.settings.bots_open |> should.be_true
  invalid_mode.settings.bot_last_error
  |> should.equal(Some("workspace mode must be 'thread' or 'bot'"))
  invalid_mode.settings.bot_invalid_field
  |> should.equal(Some(ui_settings.BotWorkspaceModeField))
}

pub fn provider_add_and_edit_forms_stay_open_and_highlight_invalid_field_test() {
  // Issue #194: submitting an add-provider form must NOT close it before
  // `Created` lands; on validation failure, the form stays open with the
  // offending input marked `aria-invalid="true"` and inline error text.
  let base =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.AddToggled))
  base.settings.open |> should.be_true
  base.settings.add_provider_form_gen |> should.equal(0)

  let submitted =
    step(
      base,
      ui.Settings(ui_settings.Submitted(
        "ollama",
        "http://127.0.0.1:11434",
        "secret",
      )),
    )
  // Still open while mutation is in flight; generation untouched so inputs
  // keep their DOM values.
  submitted.settings.open |> should.be_true
  submitted.settings.add_provider_form_gen |> should.equal(0)

  let failed =
    step(
      submitted,
      ui.Settings(ui_settings.MutateFailed(
        "Provider base URL can't be blank (should be the OpenAI-compatible base ending in /v1)",
        Some(ui_settings.ProviderBaseUrlField),
      )),
    )
  failed.settings.open |> should.be_true
  failed.settings.add_provider_form_gen |> should.equal(0)
  failed.settings.provider_invalid_field
  |> should.equal(Some(ui_settings.ProviderBaseUrlField))

  let failed_html = view_string(failed)
  // Add form stays visible (no `hidden` attribute on #add-provider-form).
  should_not_contain(failed_html, "hidden id=\"add-provider-form\"")
  // Base URL input carries aria-describedby → aria-invalid="true"
  // (Lustre sorts attributes alphabetically, so the Wave 4 F13 error link
  // precedes aria-invalid, which precedes aria-label).
  should_contain(
    failed_html,
    "aria-describedby=\"add-provider-url-err\" aria-invalid=\"true\" aria-label=\"New provider base URL\"",
  )
  // Unrelated inputs are NOT marked invalid.
  should_not_contain(
    failed_html,
    "aria-invalid=\"true\" aria-label=\"New provider name\"",
  )
  should_not_contain(
    failed_html,
    "aria-invalid=\"true\" aria-label=\"New provider API key\"",
  )
  // Inline error text renders inside the form without duplicating the
  // section-level `<p class="settings-error">` banner (the chat-log
  // `.note.err` still records the OpFailed transcript copy).
  should_contain(
    failed_html,
    "class=\"settings-error field-error\" id=\"add-provider-url-err\" role=\"alert\">Provider base URL can&#39;t be blank (should be the OpenAI-compatible base ending in /v1)</small>",
  )
  should_not_contain(failed_html, "<p class=\"settings-error\"")

  // Successful create closes the form, clears the error/highlight, and bumps
  // the input key generation so the next open starts blank.
  let created =
    step(
      failed,
      ui.Settings(ui_settings.Created(prov("p2", "ollama", True, True))),
    )
  created.settings.open |> should.be_false
  created.settings.last_error |> should.be_none
  created.settings.provider_invalid_field |> should.be_none
  created.settings.add_provider_form_gen |> should.equal(1)

  // Provider inline edit follows the same rule: stays open on failure and
  // highlights the offending field on THAT row's editor only.
  let editing =
    step(
      base,
      ui.Settings(ui_settings.EditToggled("p1", "https://bifrost/v1", True)),
    )
    |> step(
      ui.Settings(ui_settings.EditSubmitted(
        "p1",
        "bifrost",
        "http://bad-url",
        "",
      )),
    )
  editing.settings.edit |> should.equal(Some("p1"))

  let edit_failed =
    step(
      editing,
      ui.Settings(ui_settings.MutateFailed(
        "Provider base URL can't be blank (should be the OpenAI-compatible base ending in /v1)",
        Some(ui_settings.ProviderBaseUrlField),
      )),
    )
  edit_failed.settings.edit |> should.equal(Some("p1"))
  let edit_html = view_string(edit_failed)
  should_contain(
    edit_html,
    "aria-describedby=\"edit-provider-p1-url-err\" aria-invalid=\"true\" aria-label=\"Base URL for bifrost\"",
  )
  should_not_contain(
    edit_html,
    "aria-invalid=\"true\" aria-label=\"New provider base URL\"",
  )

  // Unrelated row-level mutations (`Mutated`, or `ProviderEdited` for a
  // different id) must NOT close the currently open editor.
  let unrelated = step(edit_failed, ui.Settings(ui_settings.Mutated("bifrost")))
  unrelated.settings.edit |> should.equal(Some("p1"))
  let other_id =
    step(edit_failed, ui.Settings(ui_settings.ProviderEdited("p2", "other")))
  other_id.settings.edit |> should.equal(Some("p1"))

  // Successful edit (`ProviderEdited("p1", "bifrost")`) closes the editor and clears
  // the error.
  let edit_ok =
    step(edit_failed, ui.Settings(ui_settings.ProviderEdited("p1", "bifrost")))
  edit_ok.settings.edit |> should.be_none
  edit_ok.settings.last_error |> should.be_none
  edit_ok.settings.provider_invalid_field |> should.be_none

  // A blank REQUIRED field refuses on edit (re-critique Q1): the editor
  // stays open with the field error instead of silently keeping the
  // stored value. The password key field is the exception — blank keeps
  // the stored key — so a filled name/url with blank key still saves.
  let blank_edit =
    step(
      base,
      ui.Settings(ui_settings.EditToggled("p1", "https://bifrost/v1", True)),
    )
    |> step(ui.Settings(ui_settings.EditSubmitted("p1", "  ", "", "")))
  blank_edit.settings.edit |> should.equal(Some("p1"))
  blank_edit.settings.provider_invalid_field
  |> should.equal(Some(ui_settings.ProviderNameField))
  blank_edit.settings.last_error
  |> should.equal(Some(
    "Provider name can't be blank (must be non-empty after trimming)",
  ))

  // A blank base URL refuses the same way, targeting its own field.
  let blank_url =
    step(
      blank_edit,
      ui.Settings(ui_settings.EditSubmitted("p1", "ok", " ", "")),
    )
  blank_url.settings.provider_invalid_field
  |> should.equal(Some(ui_settings.ProviderBaseUrlField))
  blank_url.settings.last_error
  |> should.equal(Some(
    "Provider base URL can't be blank (should be the OpenAI-compatible base ending in /v1)",
  ))
}

pub fn provider_add_runtime_validation_error_keeps_form_open_test() {
  // End-to-end offline runtime test for issue #194: submitting an add-provider
  // form with a base URL missing `/v1` hits the real provider_registry, keeps
  // the form open with `aria-invalid="true"` on the base URL field, and then
  // succeeds and closes the form once corrected.
  let #(registry, providers, bots) =
    start_offline_registries_with_resolver(
      fn(_) { Ok(Nil) },
      fn(_endpoint) { Error(openai.Transport("offline test")) },
      dead_resolver(),
    )

  let #(runtime, client) = boot_create_runtime(registry, providers, bots)
  let _ = collect_until_quiet(client, 10, 10, "")

  lustre.send(to: runtime, message: lustre.dispatch(ui.SettingsToggled))
  lustre.send(
    to: runtime,
    message: lustre.dispatch(ui.Settings(ui_settings.AddToggled)),
  )
  let _ = collect_until_quiet(client, 10, 10, "")

  // Submit missing `/v1`: must stay open and highlight `base_url`.
  lustre.send(
    to: runtime,
    message: lustre.dispatch(
      ui.Settings(ui_settings.Submitted(
        "bad-url-prov",
        "http://127.0.0.1:11434",
        "",
      )),
    ),
  )
  let err_patch =
    wait_for_patch(
      client,
      "Provider base URL can't be blank (should be the OpenAI-compatible base ending in /v1)",
      40,
    )
  should_contain(err_patch, "aria-invalid")

  // Provider was NOT created.
  let assert Ok(after_fail) = provider_registry.list_providers(providers)
  list.any(after_fail, fn(p) { p.name == "bad-url-prov" }) |> should.be_false

  // Correct the URL and re-submit: creates the provider, unmounts the editor,
  // and returns to the list view showing the new provider.
  lustre.send(
    to: runtime,
    message: lustre.dispatch(
      ui.Settings(ui_settings.Submitted(
        "bad-url-prov",
        "http://127.0.0.1:11434/v1",
        "",
      )),
    ),
  )
  let _ = wait_for_patch(client, "bad-url-prov", 40)
  let assert Ok(after_ok) = provider_registry.list_providers(providers)
  list.any(after_ok, fn(p) { p.name == "bad-url-prov" }) |> should.be_true
}

pub fn bot_forms_stay_open_and_highlight_invalid_field_test() {
  let model =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "", None)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))

  // Submitting add-bot keeps it open until BotCreated lands.
  let submitted =
    step(
      model,
      ui.Settings(ui_settings.BotSubmitted(
        "",
        "",
        "p1",
        "smart",
        "",
        "",
        "",
        "thread",
        "none",
        "",
      )),
    )
  submitted.settings.bots_open |> should.be_true

  let failed =
    step(
      submitted,
      ui.Settings(ui_settings.BotMutateFailed(
        "bot name must be non-empty after trimming",
        Some(ui_settings.BotNameField),
      )),
    )
  failed.settings.bots_open |> should.be_true
  failed.settings.bot_invalid_field
  |> should.equal(Some(ui_settings.BotNameField))
  let failed_html = view_string(failed)
  should_not_contain(failed_html, "hidden id=\"add-bot-form\"")
  should_contain(
    failed_html,
    "aria-describedby=\"add-bot-name-err\" aria-invalid=\"true\" aria-label=\"New bot name\"",
  )
  should_contain(
    failed_html,
    "class=\"settings-error field-error\" id=\"add-bot-name-err\" role=\"alert\">bot name must be non-empty after trimming</small>",
  )

  // BotCreated closes the form, clears error, and bumps add_bot_form_gen.
  let created =
    step(
      failed,
      ui.Settings(ui_settings.BotCreated(bot_row("b2", "NewBot", "", None))),
    )
  created.settings.bots_open |> should.be_false
  created.settings.bot_last_error |> should.be_none
  created.settings.bot_invalid_field |> should.be_none
  created.settings.add_bot_form_gen |> should.equal(1)

  // Bot inline edit stays open on registry failure and highlights the field.
  let editing =
    step(
      model,
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> step(
      ui.Settings(ui_settings.BotEditSubmitted(
        "b1",
        "Helper",
        "",
        "p1",
        "smart",
        "",
        "",
        "100",
        "thread",
        "none",
        "",
      )),
    )
  editing.settings.bot_edit |> should.equal(Some("b1"))

  let edit_failed =
    step(
      editing,
      ui.Settings(ui_settings.BotMutateFailed(
        "context window must be at least 4096 tokens",
        Some(ui_settings.BotContextWindowField),
      )),
    )
  edit_failed.settings.bot_edit |> should.equal(Some("b1"))
  let edit_html = view_string(edit_failed)
  should_contain(
    edit_html,
    "aria-describedby=\"bot-b1-cw-err\" aria-invalid=\"true\" aria-label=\"Context window in tokens for Helper\"",
  )

  // Unrelated row-level bot mutations (`BotMutated`, or `BotEdited` for
  // another id) must NOT close the currently open bot editor.
  let unrelated_bot =
    step(edit_failed, ui.Settings(ui_settings.BotMutated("Helper")))
  unrelated_bot.settings.bot_edit |> should.equal(Some("b1"))
  let other_bot =
    step(edit_failed, ui.Settings(ui_settings.BotEdited("b2", "Other")))
  other_bot.settings.bot_edit |> should.equal(Some("b1"))

  let edit_ok =
    step(edit_failed, ui.Settings(ui_settings.BotEdited("b1", "Helper")))
  edit_ok.settings.bot_edit |> should.be_none
  edit_ok.settings.bot_last_error |> should.be_none
  edit_ok.settings.bot_invalid_field |> should.be_none
}

// ---------------------------------------------------------------------------
// UI Wave 3 (nexus-82s7): sidebar cards, row controls, hover stability,
// archive Undo, CASCADE delete warning, ARIA list semantics, and live ages
// ---------------------------------------------------------------------------

pub fn wave3_sidebar_list_aria_and_labels_test() {
  let now = timing.wall_now_s()
  let pinned = meta_summary("s-pin", "Deploy notes", True, ["ops"], False, now)
  let xss =
    meta_summary(
      "s-xss",
      "<script>alert(1)</script>",
      False,
      [],
      False,
      now - 30 * 86_400,
    )
  let html =
    new_model()
    |> step(ui.ThreadsLoaded([pinned, xss]))
    |> view_string

  // F18: outer #thread-list is NOT a broken role="list" over group divs;
  // each bucket pairs a heading id with a semantic <ul role="list">/<li> list
  // (explicit role="list" keeps Safari VoiceOver list semantics under list-style: none).
  should_not_contain(html, "id=\"thread-list\" role=\"list\"")
  should_contain(
    html,
    "id=\"group-pinned\">Pinned</h3><ul aria-labelledby=\"group-pinned\" class=\"thread-group-list\" role=\"list\"><li class=\"thread-row selected\"",
  )
  should_contain(
    html,
    "id=\"group-older\">Older</h3><ul aria-labelledby=\"group-older\" class=\"thread-group-list\" role=\"list\"><li class=\"thread-row\"",
  )

  // F18: decorative pin glyph is hidden from assistive technology.
  should_contain(
    html,
    "<span aria-hidden=\"true\" class=\"pin-glyph\">📌 </span>",
  )

  // F18: inline Rename/Tags inputs and controls use the thread title, never
  // raw thread IDs like "s-pin".
  should_contain(html, "aria-label=\"New title for Deploy notes\"")
  should_contain(html, "aria-label=\"Tags for Deploy notes\"")
  should_contain(html, "aria-label=\"Unpin Deploy notes\"")
  should_contain(html, "aria-label=\"Rename Deploy notes\"")
  should_contain(html, "aria-label=\"Archive Deploy notes\"")
  should_contain(html, "aria-label=\"More actions for Deploy notes\"")
  should_contain(html, "aria-label=\"Edit tags for Deploy notes\"")
  should_contain(html, "aria-label=\"Delete Deploy notes\"")
  should_not_contain(html, "New title for s-pin")
  should_not_contain(html, "Tags for s-pin")

  // Hostile title text stays escaped in text nodes and attributes alike.
  should_not_contain(html, "<script>alert(1)</script>")
  should_contain(html, "&lt;script&gt;alert(1)&lt;/script&gt;")
}

pub fn wave3_row_overflow_menu_and_danger_delete_test() {
  let now = timing.wall_now_s()
  let active = meta_summary("s-1", "Ops runbook", False, [], False, now)
  let archived = meta_summary("s-2", "Old log", False, [], True, now)
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([active, archived]))
    |> step(ui.ArchivedToggled)

  let closed_html = view_string(model)
  // F16: primary .row-controls has <=4 buttons (Pin, Rename, Archive, More);
  // Tags and Delete live in the hidden .row-menu overflow container.
  should_contain(
    closed_html,
    "aria-controls=\"row-menu-s-1\" aria-expanded=\"false\"",
  )
  should_contain(closed_html, "class=\"row-menu\" hidden id=\"row-menu-s-1\"")
  // Delete carries `.ctl.danger` on thread rows.
  should_contain(
    closed_html,
    "aria-label=\"Delete Ops runbook\" class=\"ctl danger\"",
  )

  // Opening More sets menu_open, marks row-active, expands aria-expanded,
  // and un-hides #row-menu-s-1.
  let opened = step(model, ui.MenuToggled("s-1"))
  opened.menu_open |> should.equal(Some("s-1"))
  let opened_html = view_string(opened)
  should_contain(opened_html, "thread-row selected row-active")
  should_contain(opened_html, "class=\"ctl row-more-btn on\"")
  should_contain(
    opened_html,
    "aria-controls=\"row-menu-s-1\" aria-expanded=\"true\"",
  )
  should_contain(opened_html, "class=\"row-menu\" id=\"row-menu-s-1\"")

  // Opening Tags, Rename, or Delete closes the overflow menu cleanly.
  let tags = step(opened, ui.TagsToggled("s-1"))
  tags.menu_open |> should.be_none
  tags.tags_open |> should.equal(Some("s-1"))

  let del = step(opened, ui.DeleteRequested("s-1"))
  del.menu_open |> should.be_none
  del.confirm_delete |> should.equal(Some("s-1"))

  // Settings bot and provider Delete triggers carry the `F6b` quiet
  // chrome — ink until hover/focus; the confirm's button keeps
  // `.danger` itself.
  let settings_html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "", None)]))
    |> step(ui.SettingsToggled)
    |> view_string
  should_contain(
    settings_html,
    "class=\"ctl danger-quiet\" title=\"Delete this bot forever\"",
  )
  should_contain(
    settings_html,
    "class=\"ctl danger-quiet\" title=\"Delete this provider forever\"",
  )
  should_contain(
    settings_html,
    "aria-label=\"Delete forever — Helper\" class=\"danger\"",
  )
}

pub fn wave3_archive_undo_banner_and_restore_flow_test() {
  let now = timing.wall_now_s()
  let a = meta_summary("s-1", "<b>Release</b>", False, [], False, now)
  let b = meta_summary("s-2", "Other", False, [], False, now)
  let base =
    new_model()
    |> step(ui.ThreadsLoaded([a, b]))
    |> step(ui.DrawerToggled)
  base.selected |> should.equal(Some("s-1"))

  // Archiving an UNSELECTED thread does not open the Undo banner.
  let arch_other = step(base, ui.Archived("s-2", True))
  arch_other.archived_undo |> should.be_none
  should_not_contain(view_string(arch_other), "id=\"archive-undo\"")

  // Archiving the OPEN thread deselects, closes the mobile drawer, and
  // shows the inline "Thread archived — [Undo]" banner with escaped title.
  let archived = step(base, ui.Archived("s-1", True))
  archived.selected |> should.be_none
  archived.drawer_open |> should.be_false
  archived.archived_undo |> should.equal(Some(#("s-1", "<b>Release</b>")))
  let html = view_string(archived)
  should_contain(html, "id=\"archive-undo\"")
  should_contain(html, "Thread archived — &lt;b&gt;Release&lt;/b&gt;")
  should_not_contain(html, "<b>Release</b>")
  should_contain(html, "id=\"archive-undo-btn\"")
  should_contain(html, "id=\"archive-undo-dismiss\"")

  // Dismissing clears the banner without selecting anything.
  let dismissed = step(archived, ui.ArchiveUndoDismissed)
  dismissed.archived_undo |> should.be_none
  dismissed.selected |> should.be_none
  should_not_contain(view_string(dismissed), "id=\"archive-undo\"")

  // Clicking Undo keeps the banner armed until ArchiveUndoRestored lands,
  // then clears it and re-selects the thread.
  let undoing = step(archived, ui.ArchiveUndoRequested("s-1"))
  undoing.archived_undo |> should.equal(Some(#("s-1", "<b>Release</b>")))
  let restored = step(undoing, ui.ArchiveUndoRestored("s-1"))
  restored.archived_undo |> should.be_none
  restored.selected |> should.equal(Some("s-1"))

  // If the user clicks New (entering deliberate compose-new) or dismisses
  // before ArchiveUndoRestored lands, the reply must NOT hijack compose-new.
  let clicked_new = step(undoing, ui.NewThreadToggled)
  clicked_new.archived_undo |> should.be_none
  let late_after_new = step(clicked_new, ui.ArchiveUndoRestored("s-1"))
  late_after_new.selected |> should.be_none

  // If the user already selected another thread before ArchiveUndoRestored
  // lands, keep their newer selection.
  let switched = step(undoing, ui.Select("s-2"))
  let late_restore = step(switched, ui.ArchiveUndoRestored("s-1"))
  late_restore.selected |> should.equal(Some("s-2"))

  // If Undo fails in the registry, clear the banner and log the failure.
  let failed =
    step(undoing, ui.ArchiveUndoFailed("s-1", "thread could not be restored"))
  failed.archived_undo |> should.be_none
  should_contain(view_string(failed), "thread could not be restored")

  // A FAILED archive of the open thread must reconcile the optimistic
  // state: the Undo banner claimed an archive that never happened, and
  // the selection was cleared for nothing. ArchiveFailed clears the
  // banner, logs the note, and re-opens the still-active row.
  let failed_arch =
    step(archived, ui.ArchiveFailed("s-1", "thread could not be archived"))
  failed_arch.archived_undo |> should.be_none
  failed_arch.selected |> should.equal(Some("s-1"))
  should_contain(view_string(failed_arch), "thread could not be archived")
  should_not_contain(view_string(failed_arch), "id=\"archive-undo\"")

  // The re-open is guarded like ArchiveUndoRestored: a thread the user
  // selected while the mutation was in flight is never hijacked, and a
  // banner armed for a DIFFERENT id survives a foreign ArchiveFailed.
  let switched_arch = step(archived, ui.Select("s-2"))
  let late_arch_fail =
    step(switched_arch, ui.ArchiveFailed("s-1", "thread could not be archived"))
  late_arch_fail.selected |> should.equal(Some("s-2"))
  let foreign =
    step(archived, ui.ArchiveFailed("s-2", "thread could not be archived"))
  foreign.archived_undo |> should.equal(Some(#("s-1", "<b>Release</b>")))
  foreign.selected |> should.be_none
}

pub fn wave3_archive_undo_restores_in_real_registry_test() {
  let #(registry, providers, bots) =
    start_offline_registries_with_resolver(
      fn(_) { Ok(Nil) },
      fn(_endpoint) { Error(openai.Transport("offline test")) },
      dead_resolver(),
    )
  let assert Ok(created) =
    thread_registry.create(
      registry,
      new_thread(store_mock.fixture_provider_id, "smart"),
    )
  let _ = thread_registry.set_title(registry, created.id, "Keep me")

  let #(runtime, client) = boot_create_runtime(registry, providers, bots)
  let _ = wait_for_patch(client, "Keep me", 40)

  // Archive the open thread: Undo banner appears and registry marks archived.
  lustre.send(
    to: runtime,
    message: lustre.dispatch(ui.Archived(created.id, True)),
  )
  let undo_patch = wait_for_patch(client, "archive-undo", 40)
  should_contain(undo_patch, "Thread archived — Keep me")
  let assert Ok(after_arch) = thread_registry.summary_of(registry, created.id)
  after_arch.archived |> should.be_true

  // Click Undo: restores in registry and re-selects the thread.
  lustre.send(
    to: runtime,
    message: lustre.dispatch(ui.ArchiveUndoRequested(created.id)),
  )
  let restored_patch = wait_for_patch(client, "data-selected", 40)
  should_contain(restored_patch, created.id)
  let assert Ok(after_undo) = thread_registry.summary_of(registry, created.id)
  after_undo.archived |> should.be_false
}

pub fn wave3_delete_cascade_channel_warning_test() {
  let now = timing.wall_now_s()
  let parent = meta_summary("s-parent", "Coordinator", False, [], False, now)
  let other = meta_summary("s-other", "Standalone", False, [], False, now)
  let ch1 =
    thread_registry.ChannelInfo(
      thread_id: "ch-1",
      bot_id: Some("b1"),
      bot_name: Some("Coder"),
      title: "Coder",
      running: False,
      archived: False,
      last_active_s: now,
    )
  let ch2 =
    thread_registry.ChannelInfo(
      thread_id: "ch-2",
      bot_id: Some("b2"),
      bot_name: Some("Reviewer"),
      title: "Reviewer",
      running: False,
      archived: False,
      last_active_s: now,
    )

  // Open parent with 2 channels: DeleteRequested seeds count immediately.
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([parent, other]))
    |> step(ui.ChannelsLoaded("s-parent", [ch1, ch2]))
    |> step(ui.DeleteRequested("s-parent"))
  model.confirm_delete_channels |> should.equal(Some(2))
  should_contain(
    view_string(model),
    "Delete this thread and its 2 bot channels? This cannot be undone.",
  )

  // Singular channel count reads grammatically ("1 bot channel").
  let one = step(model, ui.DeleteChannelsLoaded("s-parent", 1))
  should_contain(
    view_string(one),
    "Delete this thread and its 1 bot channel? This cannot be undone.",
  )

  // Stale reply for another thread is ignored.
  let stale = step(one, ui.DeleteChannelsLoaded("s-other", 5))
  stale.confirm_delete_channels |> should.equal(Some(1))

  // Zero channels falls back to the standard delete prompt.
  let zero = step(one, ui.DeleteChannelsLoaded("s-parent", 0))
  should_contain(
    view_string(zero),
    "Delete this thread? This cannot be undone.",
  )
  should_not_contain(view_string(zero), "bot channel")

  // Cancelling clears both confirm_delete and confirm_delete_channels.
  let cancelled = step(model, ui.DeleteCancelled)
  cancelled.confirm_delete |> should.be_none
  cancelled.confirm_delete_channels |> should.be_none
}

pub fn wave3_inline_editor_autofocus_and_live_age_time_test() {
  let ts = 1_700_000_000
  let row = meta_summary("s-1", "Deploy notes", False, ["ops"], False, ts)
  let base = new_model() |> step(ui.ThreadsLoaded([row]))
  let base_html = view_string(base)

  // F28: sidebar .thread-sub renders `<time data-epoch data-compact="true">`.
  should_contain(
    base_html,
    "<time class=\"ts-compact\" data-compact=\"true\" data-epoch=\"1700000000\" datetime=\"2023-11-14T22:13:20Z\" title=\"2023-11-14T22:13:20Z\">",
  )

  // F28: inline editor inputs carry autofocus ONLY when opened.
  should_not_contain(
    base_html,
    "aria-label=\"New title for Deploy notes\" autofocus",
  )
  should_not_contain(
    base_html,
    "aria-label=\"Tags for Deploy notes\" autofocus",
  )

  let rename_html = base |> step(ui.RenameToggled("s-1")) |> view_string
  should_contain(
    rename_html,
    "aria-label=\"New title for Deploy notes\" autofocus",
  )
  should_not_contain(
    rename_html,
    "aria-label=\"Tags for Deploy notes\" autofocus",
  )

  let tags_html = base |> step(ui.TagsToggled("s-1")) |> view_string
  should_contain(tags_html, "aria-label=\"Tags for Deploy notes\" autofocus")
  should_not_contain(
    tags_html,
    "aria-label=\"New title for Deploy notes\" autofocus",
  )
}

// ---------------------------------------------------------------------------
// Wave 4 (nexus-o384): Chat transcript, markdown, ARIA, loop copy, composer
// ---------------------------------------------------------------------------

pub fn wave4_tool_chip_status_glyphs_and_failure_text_test() {
  let running =
    new_model()
    |> step(ui.ToolCallAssembled("c1", "http_fetch", "{}", None))
    |> view_string
  should_contain(
    running,
    "<span aria-hidden=\"true\" class=\"tool-glyph\">⋯</span><strong class=\"tool-name\">http_fetch</strong></button>",
  )
  should_not_contain(running, "class=\"tool-err\"")

  let done =
    new_model()
    |> step(ui.ToolCallAssembled("c2", "web_search", "{}", None))
    |> step(ui.ToolResult("c2", "web_search", True, "ok"))
    |> view_string
  should_contain(
    done,
    "<span aria-hidden=\"true\" class=\"tool-glyph\">✓</span><strong class=\"tool-name\">web_search</strong></button>",
  )
  should_not_contain(done, "class=\"tool-err\"")

  let failed =
    new_model()
    |> step(ui.ToolCallAssembled("c3", "bash", "{}", None))
    |> step(ui.ToolResult("c3", "bash", False, "exit 1"))
    |> view_string
  should_contain(
    failed,
    "<span aria-hidden=\"true\" class=\"tool-glyph\">✕</span><strong class=\"tool-name\">bash</strong><span aria-hidden=\"true\" class=\"tool-err\">failed</span></button>",
  )

  // Hostile tool name stays escaped alongside the status glyph.
  let hostile =
    new_model()
    |> step(ui.ToolCallAssembled("c4", "<script>x</script>", "{}", None))
    |> step(ui.ToolResult("c4", "<script>x</script>", False, "boom"))
    |> view_string
  should_not_contain(hostile, "<script>")
  should_contain(hostile, "&lt;script&gt;x&lt;/script&gt;")
}

pub fn wave4_aria_live_scoping_and_composer_label_test() {
  let base = new_model()
  let html = view_string(base)

  // F10: #log omits aria-live so token deltas never flood screen readers.
  should_contain(html, "<div id=\"log\">")
  should_not_contain(html, "aria-live=\"polite\" id=\"log\"")

  // F10: .conn carries role="status" aria-live="polite" (matching role="status"'s
  // implicit politeness without conflicting with assertive).
  should_contain(
    html,
    "<span aria-live=\"polite\" class=\"conn\" role=\"status\">",
  )

  // F10: #loop-status stays exposed in every state (`.sr-only` when idle or
  // completed instead of `hidden`/`display: none`) with role="status" and
  // aria-live="polite", and announces turn completion politely.
  should_contain(
    html,
    "<div aria-live=\"polite\" class=\"loop-status sr-only\" id=\"loop-status\" role=\"status\"></div>",
  )
  let running =
    base
    |> step(ui.SendAccepted)
    |> step(ui.LoopStatus(1, 8, "request"))
  let running_html = view_string(running)
  should_contain(
    running_html,
    "aria-label=\"Agent loop status\" aria-live=\"polite\" class=\"loop-status request\" id=\"loop-status\" role=\"status\">Step 1/8 · Waiting for model</div>",
  )
  let done_html = running |> step(ui.TurnDone(None)) |> view_string
  should_contain(
    done_html,
    "<div aria-live=\"polite\" class=\"loop-status sr-only\" id=\"loop-status\" role=\"status\">Reply complete</div>",
  )
  let stopped_html = running |> step(ui.TurnStopped(None)) |> view_string
  should_contain(
    stopped_html,
    "<div aria-live=\"polite\" class=\"loop-status sr-only\" id=\"loop-status\" role=\"status\">Reply stopped</div>",
  )
  let next_turn_html =
    running |> step(ui.TurnDone(None)) |> step(ui.SendAccepted) |> view_string
  should_not_contain(next_turn_html, "Reply complete")
  should_contain(
    next_turn_html,
    "aria-label=\"Agent loop status\" aria-live=\"polite\" class=\"loop-status prefill\" id=\"loop-status\" role=\"status\">Waiting for model…</div>",
  )
  let compacting_html =
    base |> step(ui.CompactionStarted(transcript.ManualCompact)) |> view_string
  should_contain(
    compacting_html,
    "aria-label=\"Compaction status\" aria-live=\"polite\" class=\"loop-status compacting\" id=\"loop-status\" role=\"status\">Compacting context…</div>",
  )

  // F10 + Wave 6 F12: error alerts carry role="alert" with leading glyph; ordinary notes do not.
  let err_html = base |> step(ui.SendRejected("busy")) |> view_string
  should_contain(
    err_html,
    "<div class=\"note err\" role=\"alert\"><div class=\"note-err-head\"><span aria-hidden=\"true\" class=\"note-err-glyph\">✕</span><span class=\"note-err-msg\">a reply is already streaming — stop it first</span></div></div>",
  )
  let ok_note =
    ui.Model(..base, log: [ui.NoteLine(False, "saved")]) |> view_string
  should_contain(ok_note, "<div class=\"note\">saved</div>")
  should_not_contain(ok_note, "class=\"note\" role=\"alert\"")

  // F18: composer textarea carries aria-label="Message".
  should_contain(html, "aria-label=\"Message\"")
}

pub fn wave4_loop_status_label_humanized_test() {
  ui.loop_status_label(1, 8, "request")
  |> should.equal("Step 1/8 · Waiting for model")
  ui.loop_status_label(2, 8, "tools")
  |> should.equal("Step 2/8 · Running tools")
  ui.loop_status_label(8, 8, "guard")
  |> should.equal("Step 8/8 · Limit reached")
  ui.loop_status_label(3, 8, "custom")
  |> should.equal("Step 3/8 · Working")
}

pub fn wave4_compose_new_empty_state_open_settings_test() {
  // No bots: inline Open Settings button replaces fake <select> option,
  // and clicking SettingsToggled opens SettingsView.
  let empty = new_model()
  let html = view_string(empty)
  should_contain(html, "class=\"note empty-state\"")
  should_contain(html, "id=\"open-settings-empty\"")
  should_not_contain(html, "<select")

  let opened = step(empty, ui.SettingsToggled)
  opened.view |> should.equal(ui.SettingsView)
}

// ---------------------------------------------------------------------------
// Wave 5 (nexus-yv21): Dialog ARIA/order/Copy, Thread Info telemetry,
// compaction, Revoke 2-step safety, channel indicators, env_loading
// ---------------------------------------------------------------------------

pub fn wave5_dialog_modal_aria_header_order_and_copy_buttons_test() {
  // tool_pop: modal ARIA, <h2> before .close, delegated Copy buttons for
  // Script/Arguments and Result, and hostile text escaping.
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-1", False)]))
    |> step(ui.Select("s-1"))
    |> step(ui.ToolCallAssembled(
      "call_1",
      "codemode",
      "{\"code\":\"return 42\"}",
      None,
    ))
    |> step(ui.ToolResult("call_1", "codemode", True, "42"))
    |> step(ui.ToolViewOpened(ui.CallPop("call_1")))
  let html = view_string(model)
  should_contain(
    html,
    "<dialog aria-labelledby=\"tool-pop-title\" aria-modal=\"true\" open>",
  )
  // F28: <h2> precedes .close inside tool_pop header (matching info_pane).
  should_contain(
    html,
    "<header><h2 id=\"tool-pop-title\">codemode</h2><button aria-label=\"Close\" class=\"close\" title=\"Close\" type=\"button\">×</button></header>",
  )
  // F22: delegated Copy buttons beside Script and Result headings.
  should_contain(
    html,
    "<div class=\"tool-pop-sec-head\"><h3>Script</h3><button aria-label=\"Copy script\" class=\"code-copy\" data-tool-copy=\"true\" type=\"button\">Copy</button></div>",
  )
  should_contain(
    html,
    "<div class=\"tool-pop-sec-head\"><h3>Result</h3><button aria-label=\"Copy result\" class=\"code-copy\" data-tool-copy=\"true\" type=\"button\">Copy</button></div>",
  )

  // info_pane: modal ARIA, labelledby, and mutual exclusivity with tool_pop.
  let info_open = step(model, ui.PaneToggled)
  info_open.pane_open |> should.be_true
  info_open.pop |> should.equal(None)
  let info_html = view_string(info_open)
  should_contain(
    info_html,
    "<dialog aria-labelledby=\"info-pop-title\" aria-modal=\"true\" open><div aria-hidden=\"true\" class=\"info-pop-hit\"></div>",
  )
  should_contain(info_html, "<h2 id=\"info-pop-title\">Thread info</h2>")

  // Opening tool_pop while info_pane is open closes info_pane.
  let reopened_tool = step(info_open, ui.ToolViewOpened(ui.CallPop("call_1")))
  reopened_tool.pane_open |> should.be_false
  reopened_tool.pop |> should.equal(Some(ui.CallPop("call_1")))
}

pub fn wave5_context_usage_interactive_telemetry_tags_and_compact_test() {
  let healthy =
    thread.ContextUsage(
      tokens: 42_180,
      source: thread.Measured,
      context_window: Some(128_000),
      last_prompt_tokens: Some(42_180),
      last_cached_tokens: Some(38_400),
      bytes_per_token: 4.0,
    )
  ui.context_usage_detail(healthy)
  |> should.equal("42,180 / 128,000 tokens (32%)")
  ui.cache_telemetry_detail(healthy)
  |> should.equal(Some("Last prompt: 42,180 · KV cache: 38,400 (91% hit)"))

  let uncached =
    thread.ContextUsage(
      tokens: 1200,
      source: thread.Estimated,
      context_window: None,
      last_prompt_tokens: Some(1200),
      last_cached_tokens: None,
      bytes_per_token: 4.0,
    )
  ui.context_usage_detail(uncached)
  |> should.equal("~1,200 tokens (estimated)")
  ui.cache_telemetry_detail(uncached)
  |> should.equal(Some("Last prompt: 1,200 · KV cache: not reported"))

  let tagged =
    meta_summary(
      "s-1",
      "Deploy",
      False,
      ["ops", "<script>bad</script>"],
      False,
      timing.wall_now_s(),
    )
  let base =
    new_model()
    |> step(ui.ThreadsLoaded([tagged]))
    |> step(ui.Select("s-1"))
    |> step(ui.Hello("gpt-5", healthy))

  // F5: #context-usage is an interactive <button> that opens Thread Info.
  let closed_html = view_string(base)
  should_contain(
    closed_html,
    "<button aria-expanded=\"false\" aria-label=\"Context usage: 42k / 128k (32%) — open thread info\" class=\"usage-pill\" id=\"context-usage\"",
  )
  should_not_contain(closed_html, "id=\"hint-compact\"")

  // Opening Thread Info shows tags (escaped), Context & Cache telemetry, and Compact context button.
  let open_pane = step(base, ui.PaneToggled)
  let pane_html = view_string(open_pane)
  should_contain(pane_html, "aria-expanded=\"true\"")
  should_contain(pane_html, "Context &amp; Cache")
  should_contain(pane_html, "42,180 / 128,000 tokens (32%)")
  should_contain(pane_html, "Last prompt: 42,180 · KV cache: 38,400 (91% hit)")
  let estimated_pane_html =
    open_pane
    |> step(ui.UsageUpdated(uncached))
    |> view_string
  should_contain(
    estimated_pane_html,
    "<span class=\"telemetry-line\">~1,200 tokens (estimated)</span>",
  )
  should_contain(pane_html, "<span class=\"badge\">ops</span>")
  should_contain(
    pane_html,
    "<span class=\"badge\">&lt;script&gt;bad&lt;/script&gt;</span>",
  )
  should_not_contain(pane_html, "<script>")
  should_contain(pane_html, "id=\"compact-context\"")
  should_contain(pane_html, ">Compact context</button>")
  should_not_contain(pane_html, "class=\"context-tip\"")

  // F25: >=80% warning surfaces concise /compact [focus] tip in both Thread Info and composer hints.
  let near_limit = thread.ContextUsage(..healthy, tokens: 105_000)
  let warned = step(open_pane, ui.UsageUpdated(near_limit))
  let warned_html = view_string(warned)
  should_contain(warned_html, "class=\"telemetry-line warn\"")
  should_contain(warned_html, "class=\"context-tip\"")
  should_contain(warned_html, "/compact [focus]")
  should_contain(warned_html, "id=\"hint-compact\"")

  // Clicking Compact context arms compacting, closes pane, and PaneCompactAccepted
  // preserves the uncontrolled composer draft (no composer key rotation).
  let prev_composer = warned.composer
  let started = step(warned, ui.PaneCompactRequested)
  started.compacting |> should.be_true
  started.pane_open |> should.be_false
  let accepted = step(started, ui.PaneCompactAccepted)
  accepted.composer |> should.equal(prev_composer)

  // Archived thread disables Compact context and suppresses warning tip.
  let archived_row =
    meta_summary("s-arch", "Old", False, [], True, timing.wall_now_s())
  let archived_open =
    new_model()
    |> step(ui.ThreadsLoaded([archived_row]))
    |> step(ui.Select("s-arch"))
    |> step(ui.Hello("gpt-5", near_limit))
    |> step(ui.PaneToggled)
  let archived_html = view_string(archived_open)
  should_not_contain(archived_html, "id=\"hint-compact\"")
  should_not_contain(archived_html, "class=\"context-tip\"")
  should_contain(archived_html, "disabled id=\"compact-context\"")
  let ignored = step(archived_open, ui.PaneCompactRequested)
  ignored.compacting |> should.be_false
}

pub fn wave5_revoke_two_step_confirmation_and_pending_state_test() {
  let now = timing.wall_now_s()
  let grant = env_grant("s1", 1, 1800)
  let base =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s1", False)]))
    |> step(ui.Select("s1"))
    |> step(ui.Hello("gpt-5", empty_usage()))
    |> step(ui.UserEcho(
      workspace.roster_attach_text("proxmox-2", ["workspace", "proxmox-2"]),
      Some(now),
      Some("system"),
    ))
    |> step(ui.PaneToggled)
    |> load_env(
      [
        env_node("s1", "proxmox-2", Some(now - 120)),
        env_node("s1", "laptop", Some(now - 60)),
      ],
      [grant],
    )

  // Idle: Revoke buttons carry .danger styling.
  let idle_html = view_string(base)
  should_contain(
    idle_html,
    "aria-label=\"Revoke proxmox-2\" class=\"mini danger\" data-revoke-node=\"n-proxmox-2\"",
  )
  should_contain(
    idle_html,
    "aria-label=\"Revoke pairing link\" class=\"mini danger\" data-revoke-grant=\"g-s1\"",
  )

  // Unarmed revoke requests cannot bypass 2-step confirmation.
  let unarmed_node = step(base, ui.NodeRevokeRequested("n-proxmox-2"))
  unarmed_node.env_revoking |> should.equal(None)
  unarmed_node.env_generation |> should.equal(base.env_generation)
  let unarmed_grant = step(base, ui.GrantRevokeRequested("g-s1"))
  unarmed_grant.env_revoking |> should.equal(None)
  unarmed_grant.env_generation |> should.equal(base.env_generation)

  // While Pairing… is in flight, both Revoke and Compact context are disabled
  // and rejected so mutations cannot race or drop the one-time pairing URL.
  let minting = step(base, ui.GrantMintRequested)
  minting.grant_minting |> should.be_true
  let minting_html = view_string(minting)
  should_contain(minting_html, "disabled id=\"compact-context\"")
  should_contain(
    minting_html,
    "aria-label=\"Revoke proxmox-2\" class=\"mini danger\" data-revoke-node=\"n-proxmox-2\" disabled",
  )
  let compact_during_mint = step(minting, ui.PaneCompactRequested)
  compact_during_mint.compacting |> should.be_false
  compact_during_mint.pane_open |> should.be_true
  let arm_during_mint = step(minting, ui.NodeRevokeArmed("n-proxmox-2"))
  arm_during_mint.confirm_revoke |> should.equal(None)

  // Step 1 on active rostered node: inline confirm + "Takes effect on next disconnect".
  let armed_active = step(base, ui.NodeRevokeArmed("n-proxmox-2"))
  let active_html = view_string(armed_active)
  should_contain(active_html, "class=\"confirm-revoke\"")
  should_contain(active_html, "Revoke?")
  should_contain(active_html, "Takes effect on next disconnect")
  should_contain(active_html, ">Revoke now</button>")
  should_contain(active_html, ">Cancel</button>")

  // Cancel disarms cleanly.
  let cancelled = step(armed_active, ui.RevokeCancelled)
  cancelled.confirm_revoke |> should.equal(None)
  view_string(cancelled) |> should_not_contain("class=\"confirm-revoke\"")

  // Step 1 on disconnected node omits "Takes effect on next disconnect".
  let armed_disconnected = step(base, ui.NodeRevokeArmed("n-laptop"))
  let disc_html = view_string(armed_disconnected)
  should_contain(disc_html, "Revoke?")
  should_contain(disc_html, ">Revoke now</button>")
  should_not_contain(disc_html, "Takes effect on next disconnect")

  // Step 1 on grant shows inline confirmation without disconnect note.
  let armed_grant = step(base, ui.GrantRevokeArmed("g-s1"))
  let grant_html = view_string(armed_grant)
  should_contain(grant_html, "Revoke?")
  should_contain(grant_html, "Confirm revoke pairing link")
  should_not_contain(grant_html, "Takes effect on next disconnect")

  // Step 2 confirm enters in-flight "Revoking…" disabled state and blocks
  // concurrent revokes and mints until the self-refresh settles.
  let revoking = step(armed_active, ui.NodeRevokeRequested("n-proxmox-2"))
  revoking.confirm_revoke |> should.equal(None)
  revoking.env_revoking |> should.equal(Some(ui.RevokeNode("n-proxmox-2")))
  let revoking_html = view_string(revoking)
  should_contain(revoking_html, "aria-busy=\"true\"")
  should_contain(revoking_html, ">Revoking…</button>")
  should_contain(revoking_html, "disabled id=\"pair-tui\"")
  // Other rows' Revoke buttons stay disabled while a revoke is in flight.
  should_contain(
    revoking_html,
    "aria-label=\"Revoke laptop\" class=\"mini danger\" data-revoke-node=\"n-laptop\" disabled",
  )

  // Closing and reopening the pane while revoking skips spawning a competing
  // env load so the in-flight revoke guard cannot be cleared prematurely.
  let reopened_mid_revoke =
    revoking |> step(ui.PaneToggled) |> step(ui.PaneToggled)
  reopened_mid_revoke.env_revoking
  |> should.equal(Some(ui.RevokeNode("n-proxmox-2")))
  reopened_mid_revoke.env_loading |> should.be_false
  reopened_mid_revoke.env_generation |> should.equal(revoking.env_generation)

  // Duplicate/concurrent revoke, arm, or mint while revoking is a no-op.
  let dup = step(revoking, ui.NodeRevokeRequested("n-proxmox-2"))
  dup.env_generation |> should.equal(revoking.env_generation)
  let other_arm = step(revoking, ui.NodeRevokeArmed("n-laptop"))
  other_arm.confirm_revoke |> should.equal(None)
  let other_grant_arm = step(revoking, ui.GrantRevokeArmed("g-s1"))
  other_grant_arm.confirm_revoke |> should.equal(None)
  let other_req = step(revoking, ui.NodeRevokeRequested("n-laptop"))
  other_req.env_generation |> should.equal(revoking.env_generation)
  let other_grant_req = step(revoking, ui.GrantRevokeRequested("g-s1"))
  other_grant_req.env_generation |> should.equal(revoking.env_generation)
  let blocked_mint = step(revoking, ui.GrantMintRequested)
  blocked_mint.grant_minting |> should.be_false

  // Matching EnvLoaded clears env_revoking.
  let settled = load_env(revoking, [], [])
  settled.env_revoking |> should.equal(None)
  view_string(settled) |> should_not_contain("Revoking…")
}

pub fn wave5_channel_running_glyphs_pill_aria_and_live_age_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s-parent", False)]))
    |> step(ui.Select("s-parent"))
    |> step(
      ui.ChannelsLoaded("s-parent", [
        channel_info("s-ch-run", Some("RelayBeta"), True, False),
        channel_info("s-ch-idle", Some("Scout"), False, False),
        channel_info("s-ch-both", Some("OldHat"), True, True),
      ]),
    )
    |> step(ui.PaneToggled)
  let html = view_string(model)

  // Distinct ● / ○ glyphs with aria-hidden="true" and decorative chevron aria-hidden.
  should_contain(
    html,
    "<span aria-hidden=\"true\" class=\"ch-dot run\">●</span>",
  )
  should_contain(
    html,
    "<span aria-hidden=\"true\" class=\"ch-dot idle\">○</span>",
  )
  should_contain(html, "<span aria-hidden=\"true\" class=\"chev\">›</span>")

  // Visible "running" pill when active, and full status in channel button aria-labels.
  should_contain(html, "<span class=\"badge running\">running</span>")
  should_contain(html, "aria-label=\"Open channel RelayBeta (running)\"")
  should_contain(html, "aria-label=\"Open channel Scout\"")
  should_contain(html, "aria-label=\"Open channel OldHat (running, archived)\"")

  // F28: channel ages use live-aging <time class="age" data-compact="true" data-epoch=...>.
  should_contain(
    html,
    "<time class=\"age\" data-compact=\"true\" data-epoch=\"",
  )
}

pub fn wave5_details_created_just_now_and_env_loading_copy_test() {
  let now = timing.wall_now_s()
  let fresh_summary =
    thread.ThreadSummary(..summary("s1", False), created_at: now)
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([fresh_summary]))
    |> step(ui.Select("s1"))
    |> step(ui.UserEcho(
      workspace.roster_attach_text("ghost", ["workspace", "ghost"]),
      Some(now),
      Some("system"),
    ))
    |> step(ui.PaneToggled)

  // F23: Created uses time_stamp -> "just now" (never "just now ago").
  let loading_html = view_string(model)
  should_contain(loading_html, "<time class=\"ts\" data-epoch=\"")
  should_contain(loading_html, ">just now</time>")
  should_not_contain(loading_html, "just now ago")

  // F20: opening pane sets env_loading: True so unresolved targets show "Loading…"
  // instead of flashing "Credentials revoked", and #pair-tui stays disabled
  // until the pane-open load settles so its EnvLoaded is never dropped as stale.
  model.env_loading |> should.be_true
  should_contain(loading_html, "Loading environments…")
  should_contain(loading_html, ">Loading…</span>")
  should_not_contain(loading_html, "Credentials revoked")
  should_contain(loading_html, "disabled id=\"pair-tui\"")
  let blocked_mint = step(model, ui.GrantMintRequested)
  blocked_mint.grant_minting |> should.be_false
  blocked_mint.env_loading |> should.be_true
  blocked_mint.env_generation |> should.equal(model.env_generation)

  // Once EnvLoaded arrives, env_loading clears and normalized copy renders.
  let loaded = load_env(model, [], [])
  loaded.env_loading |> should.be_false
  let loaded_html = view_string(loaded)
  should_not_contain(loaded_html, "Loading environments…")
  should_contain(loaded_html, "Credentials revoked")

  // F23: minting button uses capitalized "Pairing…".
  let minting = step(loaded, ui.GrantMintRequested)
  view_string(minting) |> should_contain(">Pairing…</button>")

  // EnvFailed also clears env_loading so loading state never wedges.
  let reopened = step(step(loaded, ui.PaneToggled), ui.PaneToggled)
  reopened.env_loading |> should.be_true
  let failed =
    step(reopened, ui.EnvFailed(reopened.env_generation, Some("s1"), "db down"))
  failed.env_loading |> should.be_false
  view_string(failed) |> should_contain("environments: db down")
}

// ---------------------------------------------------------------------------
// Wave 6 (nexus-c7ln): Offline banner, actionable alerts, Settings OpFailed,
// in-flight turn lifecycle states, and global shortcuts legend
// ---------------------------------------------------------------------------

pub fn wave6_offline_banner_above_composer_test() {
  let html = new_model() |> view_string
  let assert Ok(#(before_composer, _)) =
    string.split_once(html, "<form action=\"#\" id=\"composer\"")
  should_contain(
    before_composer,
    "aria-live=\"assertive\" class=\"offline-banner\" id=\"offline-banner\" role=\"alert\"",
  )
  should_contain(
    before_composer,
    "Disconnected from nexus — reconnecting… Sends are paused.",
  )
  should_contain(
    before_composer,
    "<a class=\"offline-reload\" data-offline-reload=\"true\" href id=\"offline-reload\">Reload</a>",
  )
}

pub fn wave6_turn_failed_actionable_alerts_rollback_and_recovery_test() {
  // Partial output rolled back + provider error: states rollback, offers Retry
  // and Open Settings, and keeps hostile text escaped.
  let base =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s1", False)]))
    |> step(ui.Select("s1"))
  let with_rollback =
    base
    |> step(ui.UserEcho("explain caches", None, None))
    |> step(ui.Token("partial"))
    |> step(ui.TurnFailed("non-200 response: 401: <script>bad</script>", None))
  let rollback_html = view_string(with_rollback)
  should_contain(rollback_html, "class=\"note err\" role=\"alert\"")
  should_contain(
    rollback_html,
    "turn failed: non-200 response: 401: &lt;script&gt;bad&lt;/script&gt;",
  )
  should_not_contain(rollback_html, "<script>")
  should_contain(rollback_html, "Partial output was rolled back.")
  should_contain(rollback_html, ">Retry</button>")
  should_contain(rollback_html, ">Open Settings</button>")

  // Immediate failure before any partial output: omits rollback claim, still
  // offers Retry + Open Settings on provider error.
  let no_partial =
    base
    |> step(ui.UserEcho("ping", None, None))
    |> step(ui.TurnFailed("transport error: Econnrefused", None))
  let no_partial_html = view_string(no_partial)
  should_contain(no_partial_html, "turn failed: transport error: Econnrefused")
  should_not_contain(no_partial_html, "Partial output was rolled back.")
  should_contain(no_partial_html, ">Retry</button>")
  should_contain(no_partial_html, ">Open Settings</button>")

  // Retry button disables while a turn is busy (or when archived).
  let busy_retry = step(no_partial, ui.SendAccepted) |> view_string
  should_contain(
    busy_retry,
    "class=\"note-action retry-btn\" disabled type=\"button\">Retry</button>",
  )

  // Clicking OpenSettings(Some(ProvidersTab)) enters SettingsView on ProvidersTab.
  let opened = step(no_partial, ui.OpenSettings(Some(ui_settings.ProvidersTab)))
  opened.view |> should.equal(ui.SettingsView)
  opened.settings.tab |> should.equal(ui_settings.ProvidersTab)

  // Guard-tripped TurnFailed: no rollback claim, no Open Settings, no Retry.
  let guarded =
    base
    |> step(ui.UserEcho("loop", None, None))
    |> step(ui.Token("partial"))
    |> step(ui.LoopStatus(8, 8, "guard"))
    |> step(ui.TurnFailed("iteration guard: reached max 8", None))
  let guard_html = view_string(guarded)
  should_contain(guard_html, "turn failed: iteration guard: reached max 8")
  should_not_contain(guard_html, "Partial output was rolled back.")
  should_not_contain(guard_html, ">Open Settings</button>")
  should_not_contain(guard_html, ">Retry</button>")

  // Operational load failures in ChatView include Retry / Open Settings actions,
  // and clear automatically when the corresponding load succeeds.
  let load_err_model =
    base
    |> step(ui.ProvidersFailed("timeout"))
    |> step(ui.BotsFailed("db down"))
    |> step(ui.ThreadsFailed("rpc error"))
  let load_err = view_string(load_err_model)
  should_contain(load_err, "could not load providers: timeout")
  should_contain(load_err, "could not load bots: db down")
  should_contain(load_err, "could not load threads: rpc error")
  should_contain(load_err, ">Retry</button>")
  should_contain(load_err, ">Open Settings</button>")

  let recovered =
    load_err_model
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([]))
    |> step(ui.ThreadsLoaded([summary("s1", False)]))
  let recovered_html = view_string(recovered)
  should_not_contain(recovered_html, "could not load providers:")
  should_not_contain(recovered_html, "could not load bots:")
  should_not_contain(recovered_html, "could not load threads:")

  // First-run "no provider configured" alert clears once an enabled provider loads.
  let first_run = new_model() |> step(ui.ProvidersLoaded([]))
  view_string(first_run) |> should_contain("no provider configured")
  let fixed_first_run =
    step(first_run, ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
  view_string(fixed_first_run) |> should_not_contain("no provider configured")
}

pub fn wave6_settings_op_failed_banner_and_dismiss_test() {
  // F13: OpFailed surfaces inside SettingsView (#settings-alert), never in
  // hidden chat #log.
  let in_settings =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
  let failed =
    step(
      in_settings,
      ui.Settings(ui_settings.MutateFailed(
        "provider is still pinned by threads <script>x</script>",
        None,
      )),
    )
  failed.log |> should.equal([])
  failed.settings_error
  |> should.equal(Some(
    "provider operation failed: provider is still pinned by threads <script>x</script>",
  ))
  let failed_html = view_string(failed)
  should_contain(
    failed_html,
    "class=\"settings-alert settings-error\" id=\"settings-alert\" role=\"alert\"",
  )
  should_contain(
    failed_html,
    "provider is still pinned by threads &lt;script&gt;x&lt;/script&gt;",
  )
  should_not_contain(failed_html, "<script>")
  should_contain(failed_html, "id=\"settings-alert-dismiss\"")

  // Dismiss button clears both settings_error and sub-component error state.
  let dismissed = step(failed, ui.Settings(ui_settings.ErrorDismissed))
  dismissed.settings_error |> should.equal(None)
  dismissed.settings.last_error |> should.equal(None)
  view_string(dismissed) |> should_not_contain("id=\"settings-alert\"")

  // ProvidersFailed / BotsFailed while in SettingsView surface in
  // #settings-alert instead of hidden chat #log, and clear on successful load.
  let prov_err = step(in_settings, ui.ProvidersFailed("store offline"))
  prov_err.log |> should.equal([])
  prov_err.settings_error
  |> should.equal(Some("could not load providers: store offline"))
  view_string(prov_err)
  |> should_contain("could not load providers: store offline")
  let prov_ok =
    step(prov_err, ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
  prov_ok.settings_error |> should.equal(None)

  let bot_err = step(in_settings, ui.BotsFailed("bots down"))
  bot_err.log |> should.equal([])
  bot_err.settings_error |> should.equal(Some("could not load bots: bots down"))
  let bot_ok = step(bot_err, ui.BotsLoaded([]))
  bot_ok.settings_error |> should.equal(None)

  // Returning to ChatView clears any stale settings_error.
  let back = step(failed, ui.SettingsToggled)
  back.view |> should.equal(ui.ChatView)
  back.settings_error |> should.equal(None)
}

pub fn wave6_in_flight_prefill_starting_and_stopping_states_test() {
  // F20: Starting… on #send during create_pending.
  let starting = compose_ready_model() |> step(ui.SendRequested("hello"))
  starting.create_pending |> should.be_true
  let starting_html = view_string(starting)
  should_contain(
    starting_html,
    "aria-busy=\"true\" disabled id=\"send\" type=\"submit\">Starting…</button>",
  )
  let failed_create = step(starting, ui.CreateFailed("provider disabled"))
  view_string(failed_create) |> should_contain(">Send</button>")
  view_string(failed_create) |> should_not_contain(">Starting…</button>")

  // F20: Waiting for model… during prefill (streaming && loop == None &&
  // bubble == None && thinking == None).
  let prefill =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s1", False)]))
    |> step(ui.Select("s1"))
    |> step(ui.SendAccepted)
  let prefill_html = view_string(prefill)
  should_contain(
    prefill_html,
    "class=\"loop-status prefill\" id=\"loop-status\" role=\"status\">Waiting for model…</div>",
  )

  // Once tokens arrive (with no LoopStatus), prefill clears cleanly.
  let tokenized = step(prefill, ui.Token("Hi"))
  view_string(tokenized) |> should_not_contain("Waiting for model…")

  // Once Reasoning arrives, prefill clears cleanly.
  let thinking = step(prefill, ui.Reasoning("Hmm"))
  view_string(thinking) |> should_not_contain("Waiting for model…")

  // F20: Stopping… while awaiting worker cancellation.
  let stopping = step(prefill, ui.StopRequested)
  stopping.stopping |> should.be_true
  let stopping_html = view_string(stopping)
  should_contain(
    stopping_html,
    "aria-busy=\"true\" disabled id=\"stop\" title=\"Stop generating (Esc)\" type=\"button\">Stopping…</button>",
  )
  should_contain(
    stopping_html,
    "class=\"loop-status stopping\" id=\"loop-status\" role=\"status\">Stopping…</div>",
  )

  // Terminal events and StopSettled clear stopping cleanly.
  step(stopping, ui.TurnStopped(None)).stopping |> should.be_false
  step(stopping, ui.TurnDone(None)).stopping |> should.be_false
  step(stopping, ui.TurnFailed("boom", None)).stopping |> should.be_false
  step(stopping, ui.StopSettled(1)).stopping |> should.be_false
  step(stopping, ui.Select("s2")).stopping |> should.be_false

  // Stopping during manual compaction also shows Stopping… and clears on finish.
  let compact_stopping =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s1", False)]))
    |> step(ui.Select("s1"))
    |> step(ui.CompactionStarted(transcript.ManualCompact))
    |> step(ui.StopRequested)
  compact_stopping.stopping |> should.be_true
  view_string(compact_stopping) |> should_contain(">Stopping…</button>")
  let compact_done =
    step(
      compact_stopping,
      ui.CompactionFinished(transcript.ManualCompact, Some("cancelled")),
    )
  compact_done.stopping |> should.be_false
  compact_done.compacting |> should.be_false

  // StopRequested while idle never arms stopping.
  let idle_stop = new_model() |> step(ui.StopRequested)
  idle_stop.stopping |> should.be_false
}

pub fn wave6_shortcuts_legend_and_discoverability_test() {
  let model =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s1", False)]))
    |> step(ui.Select("s1"))
  let html = view_string(model)
  should_contain(html, "class=\"shortcuts-legend\" id=\"shortcuts-legend\"")
  should_contain(html, "<kbd>/</kbd>")
  should_contain(html, "<kbd>Ctrl/⌘+K</kbd>")
  should_contain(html, "<kbd>n</kbd>")
  should_contain(html, "<kbd>i</kbd>")
  should_contain(html, "<kbd>Esc</kbd>")
  should_contain(html, "Filter by title or tag… (/)")
  should_contain(html, "Start a new thread (n)")
  should_contain(html, "title=\"Thread info (i)\"")
  should_contain(html, "title=\"Stop generating (Esc)\"")
}

/// OCR Wave 6 review fixes: the stop settlement is generation-guarded so a
/// stale watchdog/missed-lookup settlement can never clear a LATER stop's
/// `stopping` flag, and the load-failure alerts dedupe per surface with
/// busy-guarded Retry buttons.
pub fn wave6_stop_settled_generation_guard_test() {
  let base =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s1", False)]))
    |> step(ui.Select("s1"))
    |> step(ui.SendAccepted)
  let armed = step(base, ui.StopRequested)
  armed.stopping |> should.be_true
  // A settlement from BEFORE this arm (gen 0) is ignored…
  step(armed, ui.StopSettled(0)).stopping |> should.be_true
  // …and the matching generation settles it.
  let settled = step(armed, ui.StopSettled(1))
  settled.stopping |> should.be_false
  // A re-arm bumps the generation: only the newest settlement counts.
  let rearmed = step(settled, ui.StopRequested)
  rearmed.stopping |> should.be_true
  step(rearmed, ui.StopSettled(1)).stopping |> should.be_true
  step(rearmed, ui.StopSettled(2)).stopping |> should.be_false
}

pub fn wave6_load_failure_alerts_dedupe_and_retry_guard_test() {
  let base =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s1", False)]))
    |> step(ui.Select("s1"))
  // Repeated failures for one surface refresh the single card instead of
  // stacking duplicates while a retry is in flight (OCR Wave 6).
  let twice =
    base
    |> step(ui.ProvidersFailed("timeout"))
    |> step(ui.ProvidersFailed("still down"))
    |> step(ui.BotsFailed("db down"))
    |> step(ui.ThreadsFailed("rpc one"))
    |> step(ui.ThreadsFailed("rpc two"))
  let html = view_string(twice)
  should_contain(html, "could not load providers: still down")
  should_not_contain(html, "could not load providers: timeout")
  should_contain(html, "could not load threads: rpc two")
  should_not_contain(html, "could not load threads: rpc one")
  // Exactly one Retry button per failed surface — three alerts, three Retry
  // buttons (plus no extra from the actionable chat alerts in this model).
  should.equal(count_occurrences(html, ">Retry</button>"), 3)

  // The load retries stay ENABLED while a turn is busy (cubic PR review):
  // provider/bot/thread reloads are independent of turn state — the shared
  // busy guard applies only to `AlertRetrySend`, and `replace_alert` already
  // keeps repeated failures to one card.
  let busy = step(twice, ui.SendAccepted)
  let busy_html = view_string(busy)
  should.equal(count_occurrences(busy_html, ">Retry</button>"), 3)
  should.equal(
    count_occurrences(
      busy_html,
      "class=\"note-action retry-btn\" disabled type=\"button\">Retry</button>",
    ),
    0,
  )
}

/// OCR Wave 6: `is_provider_or_bot_error` matches the STRUCTURED prefixes the
/// loop actually emits (including `decode error:`, the classic misconfigured
/// endpoint) — never free-text body tokens like "model"/"404", which must not
/// silently misroute operators to Settings when an emitter format drifts.
pub fn wave6_provider_error_structured_classification_test() {
  ui.is_provider_or_bot_error("non-200 response: 401: bad api key")
  |> should.be_true
  ui.is_provider_or_bot_error(
    "transport error: failed to start stream: Other(Econnrefused)",
  )
  |> should.be_true
  ui.is_provider_or_bot_error("decode error: unexpected content type")
  |> should.be_true
  ui.is_provider_or_bot_error("provider registry unavailable")
  |> should.be_true
  ui.is_provider_or_bot_error("bot required")
  |> should.be_true
  // The provider/bot mentions are WHOLE tokens: "both" and "bottleneck"
  // never read as a bot mention (cubic PR review).
  ui.is_provider_or_bot_error("both bands saturated")
  |> should.be_false
  ui.is_provider_or_bot_error("bottleneck exceeded upstream")
  |> should.be_false
  ui.is_provider_or_bot_error("custom failure mentioning model 404 http quota")
  |> should.be_false
  ui.is_provider_or_bot_error("iteration guard: reached max 8")
  |> should.be_false

  // The classification drives the alert's affordance: decode errors surface
  // Open Settings, free-text body tokens do not.
  let base =
    new_model()
    |> step(ui.ThreadsLoaded([summary("s1", False)]))
    |> step(ui.Select("s1"))
  view_string(step(base, ui.TurnFailed("decode error: not openai", None)))
  |> should_contain(">Open Settings</button>")
  view_string(step(base, ui.TurnFailed("model quota exhausted (404)", None)))
  |> should_not_contain(">Open Settings</button>")
}

/// OCR Wave 6: surface-scoped error clearing — a successful provider
/// mutation must not wipe a still-relevant bots banner.
pub fn wave6_clear_surface_error_scopes_to_surface_test() {
  ui.clear_surface_error(
    Some("could not load providers: x"),
    "could not load providers:",
  )
  |> should.equal(None)
  ui.clear_surface_error(
    Some("could not load bots: x"),
    "could not load providers:",
  )
  |> should.equal(Some("could not load bots: x"))
  ui.clear_surface_error(None, "could not load providers:")
  |> should.equal(None)
}

/// nexus-vrba: Thread Info Details surfaces the frozen thread toolset as
/// read-only monospace chips (escaped as inert text nodes), or "None (chat
/// only)" for chat-only threads with an empty toolset.
pub fn info_details_displays_frozen_toolset_chips_test() {
  let with_tools =
    thread.ThreadSummary(..summary("s-tools", False), title: "Coding", toolset: [
      "bash",
      "read_file",
      "<script>evil</script>",
    ])
  let chat_only =
    thread.ThreadSummary(..summary("s-chat", False), title: "Chat", toolset: [])
  let base =
    new_model()
    |> step(ui.ThreadsLoaded([with_tools, chat_only]))
    |> step(ui.Select("s-tools"))
    |> step(ui.PaneToggled)
  let html = view_string(base)
  should_contain(html, "<span class=\"k\">Tools</span>")
  should_contain(html, "<div class=\"info-tools\">")
  should_contain(html, "<span class=\"tool-chip\">bash</span>")
  should_contain(html, "<span class=\"tool-chip\">read_file</span>")
  should_contain(
    html,
    "<span class=\"tool-chip\">&lt;script&gt;evil&lt;/script&gt;</span>",
  )
  should_not_contain(html, "<script>evil</script>")
  should_not_contain(html, "None (chat only)")

  // Chat-only thread (empty frozen toolset) renders muted "None (chat only)".
  let chat_open =
    base
    |> step(ui.Select("s-chat"))
    |> step(ui.PaneToggled)
  let chat_html = view_string(chat_open)
  should_contain(chat_html, "<span class=\"k\">Tools</span>")
  should_contain(chat_html, "<span class=\"muted\">None (chat only)</span>")
  should_not_contain(chat_html, "class=\"info-tools\"")
  should_not_contain(chat_html, "class=\"tool-chip\"")
}

/// Settings Wave 1 (nexus-nb9x): Add/Edit Bot render in a tabbed `<dialog open>`
/// (`General` · `Tools` · `Workspace`), auto-switch to the invalid field's tab,
/// and conditionally show `Allowed domains` only for `Proxy` + warning for `Host`.
pub fn settings_wave1_bot_tabbed_dialog_and_workspace_fields_test() {
  let base =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "daily", None)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))

  let closed_html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "daily", None)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
    |> view_string
  // No hidden <dialog> elements mounted when closed.
  should_not_contain(closed_html, "id=\"add-bot-editor\"")
  should_not_contain(closed_html, "id=\"edit-bot-b1-editor\"")
  should_not_contain(closed_html, "<dialog")

  let general_html = view_string(base)
  should_contain(
    general_html,
    "class=\"settings-editor bot-editor\" data-settings-editor=\"true\" data-tab=\"general\" id=\"add-bot-editor\"",
  )
  should_contain(general_html, "Back to Bots")
  should_contain(general_html, "role=\"tablist\"")
  should_contain(general_html, "id=\"add-bot-tab-general\"")
  should_contain(general_html, "id=\"add-bot-tab-tools\"")
  should_contain(general_html, "id=\"add-bot-tab-workspace\"")
  should_contain(
    general_html,
    "aria-selected=\"true\" class=\"editor-tab\" id=\"add-bot-tab-general\" role=\"tab\" tabindex=\"0\"",
  )
  should_contain(
    general_html,
    "aria-selected=\"false\" class=\"editor-tab\" id=\"add-bot-tab-tools\" role=\"tab\" tabindex=\"-1\"",
  )
  should_contain(general_html, "bifrost · default tools · isolated offline")
  // Inactive panels stay mounted under `hidden` so FormData carries every tab.
  should_not_contain(general_html, "hidden id=\"add-bot-panel-general\"")
  should_contain(general_html, "hidden id=\"add-bot-panel-tools\"")
  should_contain(general_html, "hidden id=\"add-bot-panel-workspace\"")

  // Switching to Workspace tab reveals Workspace and hides General/Tools.
  let ws_open =
    step(
      base,
      ui.Settings(ui_settings.BotDialogTabSelected(ui_settings.BotWorkspaceTab)),
    )
  let ws_html = view_string(ws_open)
  should_contain(ws_html, "hidden id=\"add-bot-panel-general\"")
  should_not_contain(ws_html, "hidden id=\"add-bot-panel-workspace\"")
  should_contain(ws_html, "<legend>Workspace</legend>")
  // Under default Offline (`NetNone`), Allowed domains stays mounted-hidden
  // and no Host warning renders.
  should_contain(
    ws_html,
    "class=\"workspace-field workspace-domains-wrap\" hidden><label for=\"add-bot-ws-domains\">",
  )
  should_not_contain(ws_html, "workspace-host-warn")

  // Switching network to Proxy reveals Allowed domains and updates summary.
  let proxy_open =
    step(ws_open, ui.Settings(ui_settings.BotWorkspaceNetPicked(bot.NetProxy)))
  let proxy_html = view_string(proxy_open)
  should_contain(
    proxy_html,
    "class=\"workspace-field workspace-domains-wrap\"><label for=\"add-bot-ws-domains\">",
  )
  should_contain(proxy_html, "bifrost · default tools · isolated proxy")

  // Switching network to Host re-hides Allowed domains and shows warning.
  let host_open =
    step(
      proxy_open,
      ui.Settings(ui_settings.BotWorkspaceNetPicked(bot.NetHost)),
    )
  let host_html = view_string(host_open)
  should_contain(
    host_html,
    "class=\"workspace-field workspace-domains-wrap\" hidden><label for=\"add-bot-ws-domains\">",
  )
  should_contain(host_html, "workspace-host-warn")
  should_contain(host_html, "bifrost · default tools · isolated host")

  // Validation error on Tools field auto-switches from Workspace to Tools tab
  // and marks the Tools tab with `has-error`.
  let tools_failed =
    step(
      host_open,
      ui.Settings(ui_settings.BotMutateFailed(
        "unknown tool: nope",
        Some(ui_settings.BotToolsField),
      )),
    )
  tools_failed.settings.bot_dialog_tab |> should.equal(ui_settings.BotToolsTab)
  let err_html = view_string(tools_failed)
  should_not_contain(err_html, "hidden id=\"add-bot-panel-tools\"")
  should_contain(err_html, "class=\"editor-tab has-error\"")

  // Closing the Add editor unmounts it and returns to the Bots list. The
  // editor is dirty here (workspace picks bumped it in Wave 6 F1), so
  // footer Cancel arms the discard guard (`F9`) and DiscardConfirmed closes it.
  let after_close =
    step(tools_failed, ui.Settings(ui_settings.BotAddCancelled))
    |> step(ui.Settings(ui_settings.DiscardConfirmed))
    |> view_string
  should_not_contain(after_close, "id=\"add-bot-editor\"")
  should_contain(after_close, "id=\"add-bot\"")

  // Edit Bot editor: opens inline, switches tabs, toggles Proxy/Host
  // workspace controls, and auto-switches to the invalid field's tab.
  let edit_open =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "daily", None)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
  let edit_html = view_string(edit_open)
  should_contain(
    edit_html,
    "class=\"settings-editor bot-editor\" data-settings-editor=\"true\" data-tab=\"general\" id=\"edit-bot-b1-editor\"",
  )
  should_contain(
    edit_html,
    "<span class=\"settings-editor-entity\">Helper</span>",
  )
  should_not_contain(edit_html, "hidden id=\"edit-bot-b1-panel-general\"")
  should_contain(edit_html, "hidden id=\"edit-bot-b1-panel-workspace\"")

  let edit_ws =
    edit_open
    |> step(
      ui.Settings(ui_settings.BotDialogTabSelected(ui_settings.BotWorkspaceTab)),
    )
    |> step(ui.Settings(ui_settings.BotWorkspaceNetPicked(bot.NetProxy)))
  let edit_ws_html = view_string(edit_ws)
  should_not_contain(edit_ws_html, "hidden id=\"edit-bot-b1-panel-workspace\"")
  should_contain(
    edit_ws_html,
    "class=\"workspace-field workspace-domains-wrap\"><label for=\"bot-ws-b1-domains\">",
  )
  should_contain(edit_ws_html, "bifrost · default tools · isolated proxy")

  let edit_err =
    step(
      edit_ws,
      ui.Settings(ui_settings.BotMutateFailed(
        "bot name must be non-empty",
        Some(ui_settings.BotNameField),
      )),
    )
  edit_err.settings.bot_dialog_tab |> should.equal(ui_settings.BotGeneralTab)
  let edit_err_html = view_string(edit_err)
  should_not_contain(edit_err_html, "hidden id=\"edit-bot-b1-panel-general\"")
  should_contain(
    edit_err_html,
    "aria-selected=\"true\" class=\"editor-tab has-error\" id=\"edit-bot-b1-tab-general\"",
  )
}

/// Settings Wave 1 (nexus-nb9x): Add/Edit Provider render in `<dialog open>`
/// and Bots tab with 0 providers disables `#add-bot` and provides a direct
/// `#go-to-providers` CTA.
pub fn settings_wave1_provider_dialogs_and_zero_provider_bots_cta_test() {
  // Zero providers on Bots tab: `#add-bot` disabled, `#go-to-providers` shown.
  // Before the FIRST load settles (`F11`) the tab says loading instead —
  // an empty list is not yet known to be empty.
  let not_loaded =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
  should_contain(view_string(not_loaded), "Loading…")
  let empty_bots =
    not_loaded
    |> step(ui.ProvidersLoaded([]))
  let empty_html = view_string(empty_bots)
  should_contain(empty_html, "disabled id=\"add-bot\"")
  should_contain(empty_html, "title=\"Add a provider first\"")
  should_contain(empty_html, "id=\"go-to-providers\"")
  should_contain(empty_html, ">Go to Providers<")

  // Provider Add and Edit open in the shared full-screen inline editor,
  // and stay unmounted when closed (no hidden <dialog> per row).
  let with_prov =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.ProvidersTab)))
  let closed_prov_html = view_string(with_prov)
  should_not_contain(closed_prov_html, "id=\"add-provider-editor\"")
  should_not_contain(closed_prov_html, "id=\"edit-provider-p1-editor\"")
  should_not_contain(closed_prov_html, "<dialog")

  let add_open = step(with_prov, ui.Settings(ui_settings.AddToggled))
  let add_html = view_string(add_open)
  should_contain(
    add_html,
    "class=\"settings-editor\" data-settings-editor=\"true\" id=\"add-provider-editor\"",
  )
  should_contain(add_html, "Back to Providers")
  should_contain(add_html, "class=\"settings-editor-foot\"")
  let add_closed_html =
    step(add_open, ui.Settings(ui_settings.AddToggled))
    |> view_string
  should_not_contain(add_closed_html, "id=\"add-provider-editor\"")

  let edit_open =
    step(
      with_prov,
      ui.Settings(ui_settings.EditToggled("p1", "https://bifrost/v1", True)),
    )
  let edit_html = view_string(edit_open)
  should_contain(
    edit_html,
    "class=\"settings-editor\" data-settings-editor=\"true\" id=\"edit-provider-p1-editor\"",
  )
  should_contain(
    edit_html,
    "<span class=\"settings-editor-entity\">bifrost</span>",
  )
  let edit_closed_html =
    step(
      edit_open,
      ui.Settings(ui_settings.EditToggled("p1", "https://bifrost/v1", True)),
    )
    |> view_string
  should_not_contain(edit_closed_html, "id=\"edit-provider-p1-editor\"")
}

/// Settings Wave 2 (nexus-3cw0, F2): generation keys (`edit_provider_gen`,
/// `edit_bot_gen`, plus Add dialog gens) bump on dialog cancel/close/save/
/// tab-switch so Cancel guarantees a clean DOM reset while validation failures
/// preserve typed inputs.
pub fn settings_wave2_generation_keys_reset_on_cancel_save_and_tab_switch_test() {
  let base =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "daily", None)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.ProvidersTab)))

  // Edit Provider: open keeps gen 0; failed submit keeps gen 0; Cancel bumps
  // gen to 1; Save bumps gen to 2; a blank required field REFUSES (gen
  // stays, editor open); tab-switch while open bumps gen to 3.
  let p_open =
    step(
      base,
      ui.Settings(ui_settings.EditToggled("p1", "https://bifrost/v1", True)),
    )
  p_open.settings.edit_provider_gen |> should.equal(0)
  let p_failed =
    p_open
    |> step(
      ui.Settings(ui_settings.EditSubmitted("p1", "bad", "http://bad", "")),
    )
    |> step(
      ui.Settings(ui_settings.MutateFailed(
        "invalid url",
        Some(ui_settings.ProviderBaseUrlField),
      )),
    )
  p_failed.settings.edit_provider_gen |> should.equal(0)
  let p_cancelled =
    step(
      p_failed,
      ui.Settings(ui_settings.EditToggled("p1", "https://bifrost/v1", True)),
    )
  p_cancelled.settings.edit |> should.be_none
  p_cancelled.settings.edit_provider_gen |> should.equal(1)

  let p_saved =
    p_cancelled
    |> step(
      ui.Settings(ui_settings.EditToggled("p1", "https://bifrost/v1", True)),
    )
    |> step(
      ui.Settings(ui_settings.EditSubmitted(
        "p1",
        "bifrost-2",
        "http://x/v1",
        "",
      )),
    )
    |> step(ui.Settings(ui_settings.ProviderEdited("p1", "bifrost-2")))
  p_saved.settings.edit_provider_gen |> should.equal(2)

  // A blank required field REFUSES on edit (re-critique Q1): gen stays,
  // the editor stays open with the field error, and the stored values
  // are NOT silently kept.
  let p_noop =
    p_saved
    |> step(
      ui.Settings(ui_settings.EditToggled("p1", "https://bifrost/v1", True)),
    )
    |> step(ui.Settings(ui_settings.EditSubmitted("p1", "  ", "", "")))
  p_noop.settings.edit |> should.equal(Some("p1"))
  p_noop.settings.edit_provider_gen |> should.equal(2)
  p_noop.settings.provider_invalid_field
  |> should.equal(Some(ui_settings.ProviderNameField))

  // Tab-switch while open stands the refused editor down and bumps gen.
  let p_tabbed =
    p_noop
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
  p_tabbed.settings.edit |> should.be_none
  p_tabbed.settings.edit_provider_gen |> should.equal(3)

  // Add Provider: Cancel bumps add_provider_form_gen too.
  let add_p_cancelled =
    base
    |> step(ui.Settings(ui_settings.AddToggled))
    |> step(ui.Settings(ui_settings.AddToggled))
  add_p_cancelled.settings.open |> should.be_false
  add_p_cancelled.settings.add_provider_form_gen |> should.equal(1)

  // Edit Bot: open keeps gen 0; model draft + failed submit keeps gen 0;
  // Cancel bumps gen to 1 and drops the cancelled model draft; Save bumps
  // gen to 2; tab-switch while open bumps gen to 3 and drops draft.
  let b_open =
    p_tabbed
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> step(ui.Settings(ui_settings.BotModelChanged("draft-model")))
  b_open.settings.edit_bot_gen |> should.equal(0)
  dict.get(b_open.settings.bot_edit_model_drafts, "b1")
  |> should.equal(Ok("draft-model"))
  let b_failed =
    b_open
    |> step(
      ui.Settings(ui_settings.BotEditSubmitted(
        "b1",
        "Helper",
        "",
        "p1",
        "draft-model",
        "",
        "",
        "100",
        "thread",
        "none",
        "",
      )),
    )
    |> step(
      ui.Settings(ui_settings.BotMutateFailed(
        "context window too small",
        Some(ui_settings.BotContextWindowField),
      )),
    )
  b_failed.settings.edit_bot_gen |> should.equal(0)
  let b_cancelled =
    step(
      b_failed,
      // The dialog is dirty (the model draft), so footer Cancel arms the
      // discard guard (`F9`) and DiscardConfirmed closes it.
      ui.Settings(ui_settings.BotEditCancelled("b1")),
    )
    |> step(ui.Settings(ui_settings.DiscardConfirmed))
  b_cancelled.settings.bot_edit |> should.be_none
  b_cancelled.settings.edit_bot_gen |> should.equal(1)
  dict.get(b_cancelled.settings.bot_edit_model_drafts, "b1")
  |> should.be_error

  let b_saved =
    b_cancelled
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> step(
      ui.Settings(ui_settings.BotEditSubmitted(
        "b1",
        "Helper",
        "",
        "p1",
        "smart",
        "",
        "",
        "",
        "thread",
        "none",
        "",
      )),
    )
    |> step(ui.Settings(ui_settings.BotEdited("b1", "Helper")))
  b_saved.settings.edit_bot_gen |> should.equal(2)

  let b_tabbed =
    b_saved
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> step(ui.Settings(ui_settings.BotModelChanged("abandoned")))
    // Dirty dialog: the switch arms the discard confirm (Wave 6 F1);
    // Discard completes it — same stand-down, same gen bump, same
    // dropped draft as an unguarded switch.
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.ProvidersTab)))
    |> step(ui.Settings(ui_settings.DiscardConfirmed))
  b_tabbed.settings.bot_edit |> should.be_none
  b_tabbed.settings.edit_bot_gen |> should.equal(3)
  dict.get(b_tabbed.settings.bot_edit_model_drafts, "b1")
  |> should.be_error

  // Add Bot: Cancel bumps add_bot_form_gen and clears bot_add_model_draft.
  let add_b_cancelled =
    p_tabbed
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
    |> step(ui.Settings(ui_settings.BotModelChanged("unsaved")))
    |> step(
      ui.Settings(ui_settings.BotDialogTabSelected(ui_settings.BotWorkspaceTab)),
    )
    |> step(ui.Settings(ui_settings.BotWorkspaceNetPicked(bot.NetHost)))
    // Dirty dialog: footer Cancel arms discard guard (`F9`); DiscardConfirmed closes it.
    |> step(ui.Settings(ui_settings.BotAddCancelled))
    |> step(ui.Settings(ui_settings.DiscardConfirmed))
  add_b_cancelled.settings.bots_open |> should.be_false
  add_b_cancelled.settings.add_bot_form_gen |> should.equal(1)
  add_b_cancelled.settings.bot_add_model_draft |> should.equal("")
  add_b_cancelled.settings.bot_dialog_tab
  |> should.equal(ui_settings.BotGeneralTab)
  add_b_cancelled.settings.bot_workspace_net_draft |> should.be_none

  // Shared stand_down_forms resets bot_dialog_tab & workspace drafts even when
  // standing down via another dialog/confirm (e.g. DeleteRequested).
  let stood_down =
    p_tabbed
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> step(
      ui.Settings(ui_settings.BotDialogTabSelected(ui_settings.BotWorkspaceTab)),
    )
    |> step(ui.Settings(ui_settings.BotWorkspaceNetPicked(bot.NetProxy)))
    |> step(ui.Settings(ui_settings.BotDeleteRequested("b1")))
  stood_down.settings.bot_edit |> should.be_none
  stood_down.settings.bot_dialog_tab |> should.equal(ui_settings.BotGeneralTab)
  stood_down.settings.bot_workspace_net_draft |> should.be_none
}

/// Settings Wave 2 (nexus-3cw0, F5): `pending_op` disables duplicate submits
/// with `aria-busy="true"` and `"Saving…"` / `"Deleting…"`, and successful
/// CRUD replies render a dismissible polite `role="status"` notice (hostile-text
/// escaped).
pub fn settings_wave2_pending_op_and_status_notices_test() {
  let base =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "daily", None)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.ProvidersTab)))

  // Always-mounted polite live region is present even before any notice lands.
  should_contain(
    view_string(base),
    "aria-atomic=\"true\" aria-live=\"polite\" class=\"settings-status-region\" role=\"status\"></div>",
  )

  // Add Provider in-flight: disabled, aria-busy="true", "Saving…", and
  // duplicate submit / dialog close while saving are ignored.
  let adding_p =
    base
    |> step(ui.Settings(ui_settings.AddToggled))
    |> step(ui.Settings(ui_settings.Submitted("new", "http://x/v1", "")))
  adding_p.settings.pending_op |> should.equal(Some(ui_settings.AddingProvider))
  let adding_p_html = view_string(adding_p)
  should_contain(
    adding_p_html,
    "aria-busy=\"true\" disabled type=\"submit\">Saving…</button>",
  )
  // Full-screen editor replaces the list while adding; Back/close while saving is ignored.
  step(adding_p, ui.Settings(ui_settings.AddToggled)).settings.open
  |> should.be_true

  // Created settles pending_op and shows polite status notice (XSS-escaped).
  let created_p =
    step(
      adding_p,
      ui.Settings(
        ui_settings.Created(prov("p2", "<script>x</script>", True, False)),
      ),
    )
  created_p.settings.pending_op |> should.be_none
  let created_p_html = view_string(created_p)
  should_contain(
    created_p_html,
    "aria-atomic=\"true\" aria-live=\"polite\" class=\"settings-status-region\" role=\"status\"><div class=\"settings-status\" id=\"settings-status\">",
  )
  should_contain(
    created_p_html,
    "Provider &quot;&lt;script&gt;x&lt;/script&gt;&quot; added.",
  )
  should_not_contain(created_p_html, "<script>x</script>")

  // StatusDismissed clears the polite status notice while keeping the live region mounted.
  let dismissed_html =
    step(created_p, ui.Settings(ui_settings.StatusDismissed))
    |> view_string
  should_not_contain(dismissed_html, "id=\"settings-status\"")
  should_contain(
    dismissed_html,
    "class=\"settings-status-region\" role=\"status\"></div>",
  )

  // Provider delete in-flight keeps confirm-delete open with "Deleting…",
  // marks the row Delete button aria-busy="true", ignores DeleteCancelled
  // while deleting, and settles with "Provider deleted.".
  let deleting_p =
    base
    |> step(ui.Settings(ui_settings.DeleteRequested("p1")))
    |> step(ui.Settings(ui_settings.DeleteConfirmed("p1", "bifrost")))
  deleting_p.settings.confirm |> should.equal(Some("p1"))
  deleting_p.settings.pending_op
  |> should.equal(Some(ui_settings.DeletingProvider("p1")))
  let deleting_p_html = view_string(deleting_p)
  should_contain(
    deleting_p_html,
    "aria-busy=\"true\" aria-label=\"Delete provider bifrost forever\" class=\"ctl danger-quiet\" disabled title=\"Delete this provider forever\" type=\"button\">Delete</button>",
  )
  should_contain(
    deleting_p_html,
    "aria-busy=\"true\" aria-label=\"Delete forever — bifrost\" class=\"danger\" disabled type=\"button\">Deleting…</button>",
  )
  step(deleting_p, ui.Settings(ui_settings.DeleteCancelled)).settings.confirm
  |> should.equal(Some("p1"))

  // Watchdog: stale gen is ignored; matching gen releases pending_op & confirm
  // and surfaces a retryable error.
  let stale_timeout =
    step(
      deleting_p,
      ui.Settings(ui_settings.PendingOpTimedOut(
        deleting_p.settings.pending_op_gen - 1,
      )),
    )
  stale_timeout.settings.pending_op
  |> should.equal(Some(ui_settings.DeletingProvider("p1")))
  let timed_out =
    step(
      deleting_p,
      ui.Settings(ui_settings.PendingOpTimedOut(
        deleting_p.settings.pending_op_gen,
      )),
    )
  timed_out.settings.pending_op |> should.be_none
  timed_out.settings.confirm |> should.be_none
  timed_out.settings.last_error
  |> should.equal(Some("operation timed out — please retry"))

  // Late Settled reply from the timed-out op must NOT clear a newer armed op.
  let rearmed =
    timed_out
    |> step(ui.Settings(ui_settings.AddToggled))
    |> step(ui.Settings(ui_settings.Submitted("retry", "http://x/v1", "")))
  let after_stale_reply =
    step(
      rearmed,
      ui.Settings(ui_settings.Settled(
        deleting_p.settings.pending_op_gen,
        ui_settings.Mutated("bifrost"),
      )),
    )
  after_stale_reply.settings.pending_op
  |> should.equal(Some(ui_settings.AddingProvider))
  after_stale_reply.settings.open |> should.be_true
  after_stale_reply.settings.status_notice |> should.be_none

  let deleted_p = step(deleting_p, ui.Settings(ui_settings.Mutated("bifrost")))
  deleted_p.settings.pending_op |> should.be_none
  deleted_p.settings.confirm |> should.be_none
  view_string(deleted_p)
  |> should_contain("Provider &quot;bifrost&quot; deleted.")

  // Failed delete clears confirm + pending_op + status_notice.
  let failed_del_p =
    step(deleting_p, ui.Settings(ui_settings.MutateFailed("pinned", None)))
  failed_del_p.settings.pending_op |> should.be_none
  failed_del_p.settings.confirm |> should.be_none
  failed_del_p.settings.status_notice |> should.be_none

  // Bot edit / inbound toggle / delete follow the same pending + status rules.
  let bots_tab =
    step(base, ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
  let toggling_b =
    step(bots_tab, ui.Settings(ui_settings.BotInboundToggled("b1", False)))
  toggling_b.settings.pending_op
  |> should.equal(Some(ui_settings.TogglingBotInbound("b1")))
  view_string(toggling_b)
  // The Block/Allow toggle's entity-qualified aria-label rides the
  // in-flight render too (Wave 4, F4).
  |> should_contain(
    "aria-busy=\"true\" aria-label=\"Block bot DMs for Helper\" class=\"ctl\" disabled",
  )
  view_string(toggling_b) |> should_contain(">Saving…</button>")
  let toggled_b =
    step(toggling_b, ui.Settings(ui_settings.BotMutated("Helper")))
  toggled_b.settings.pending_op |> should.be_none
  view_string(toggled_b) |> should_contain("Bot &quot;Helper&quot; updated.")

  // Duplicate (nexus-twxl): one click, no confirm — the same pending +
  // status rules, with the clone's minted name riding the notice.
  let duplicating_b =
    step(bots_tab, ui.Settings(ui_settings.BotDuplicateRequested("b1")))
  duplicating_b.settings.pending_op
  |> should.equal(Some(ui_settings.DuplicatingBot("b1")))
  view_string(duplicating_b)
  |> should_contain(
    "aria-busy=\"true\" aria-label=\"Duplicate bot Helper\" class=\"ctl\" disabled",
  )
  view_string(duplicating_b) |> should_contain(">Duplicating…</button>")
  let duplicated_b =
    step(
      duplicating_b,
      ui.Settings(
        ui_settings.BotDuplicated(bot_row("b2", "Helper copy", "", None)),
      ),
    )
  duplicated_b.settings.pending_op |> should.be_none
  view_string(duplicated_b)
  |> should_contain("Bot &quot;Helper copy&quot; duplicated.")

  let deleting_b =
    bots_tab
    |> step(ui.Settings(ui_settings.BotDeleteRequested("b1")))
    |> step(ui.Settings(ui_settings.BotDeleteConfirmed("b1", "Helper")))
  deleting_b.settings.bot_confirm |> should.equal(Some("b1"))
  deleting_b.settings.pending_op
  |> should.equal(Some(ui_settings.DeletingBot("b1")))
  view_string(deleting_b)
  |> should_contain(
    "aria-busy=\"true\" aria-label=\"Delete forever — Helper\" class=\"danger\" disabled type=\"button\">Deleting…</button>",
  )
  let deleted_b =
    step(deleting_b, ui.Settings(ui_settings.BotDeletedOk("b1", "Helper")))
  deleted_b.settings.pending_op |> should.be_none
  deleted_b.settings.bot_confirm |> should.be_none
  view_string(deleted_b) |> should_contain("Bot &quot;Helper&quot; deleted.")

  // Leaving SettingsView clears the transient status notice, AND entering
  // SettingsView (via SettingsToggled or OpenSettings) also clears any notice
  // that arrived late while in ChatView so it cannot leak into the next visit.
  let back_to_chat = step(deleted_b, ui.SettingsToggled)
  back_to_chat.settings.status_notice |> should.be_none
  let late_reply_in_chat =
    step(back_to_chat, ui.Settings(ui_settings.BotMutated("Helper")))
  late_reply_in_chat.settings.status_notice
  |> should.equal(Some("Bot \"Helper\" updated."))
  step(late_reply_in_chat, ui.SettingsToggled).settings.status_notice
  |> should.be_none
  step(late_reply_in_chat, ui.OpenSettings(None)).settings.status_notice
  |> should.be_none
}

/// Settings Wave 2 (nexus-3cw0, F7 & F11): `#offline-banner-settings` renders
/// in-flow inside `.settings-body` with Settings-specific copy, and inline
/// `.confirm-delete` Keep buttons carry `data-confirm-cancel` for focus/Escape.
pub fn settings_wave2_inflow_offline_banner_and_confirm_delete_test() {
  let html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "daily", None)]))
    |> step(ui.SettingsToggled)
    |> view_string

  // `#offline-banner-settings` sits directly at the top of `.settings-body`
  // with Settings-specific copy (distinct from chat's "Sends are paused.").
  should_contain(
    html,
    "<div class=\"settings-body\"><div aria-live=\"assertive\" class=\"offline-banner settings-offline-banner\" id=\"offline-banner-settings\" role=\"alert\">",
  )
  should_contain(
    html,
    "Disconnected from nexus — reconnecting… Settings changes are paused.",
  )
  // Chat's `#offline-reload` remains unique; both copies keep `data-offline-reload`.
  should.equal(count_occurrences(html, "id=\"offline-reload\""), 1)
  should.equal(count_occurrences(html, "data-offline-reload=\"true\""), 2)
  // Bot, provider, and Account sign-out-other-sessions inline `.confirm-delete`
  // Keep buttons all carry `data-confirm-cancel` so `inline_focus_js` targets
  // the safe action.
  should.equal(count_occurrences(html, "data-confirm-cancel"), 3)
  // Chat view renders only the original banner (no Settings copy).
  let chat_html = new_model() |> view_string
  should_not_contain(chat_html, "offline-banner-settings")
}

/// Settings Wave 3 (nexus-67q9, F3): Custom tools picker shows live selection
/// count, warns loudly at 0 selected ("saves as chat-only (no tools)"), badges
/// `(default)` tools, pre-checks deployment defaults when flipping Custom
/// OFF → ON (both immediate and deferred while loading), and offers a
/// `Defaults` button without disturbing saved chat-only bots on open.
pub fn settings_wave3_custom_tools_safety_test() {
  let catalog =
    bot_registry.ToolCatalog([
      bot_registry.CatalogTool(
        name: "bot_message",
        title: "Send an async message",
        description: "",
        source: bot_registry.Builtin,
        is_default: True,
      ),
      bot_registry.CatalogTool(
        name: "codemode",
        title: "Run Lua scripts",
        description: "",
        source: bot_registry.Builtin,
        is_default: False,
      ),
      bot_registry.CatalogTool(
        name: "http_fetch",
        title: "Raw HTTP requests",
        description: "",
        source: bot_registry.Builtin,
        is_default: False,
      ),
      bot_registry.CatalogTool(
        name: "web_fetch",
        title: "Fetch web pages",
        description: "",
        source: bot_registry.Builtin,
        is_default: True,
      ),
    ])
  let base =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(
      ui.BotsLoaded([
        bot_row("b-def", "DefaultBot", "", None),
        bot.Bot(..bot_row("b-chat", "ChatOnlyBot", "", None), tools: Some([])),
        bot.Bot(
          ..bot_row("b-unk", "LegacyBot", "", None),
          tools: Some(["web_fetch", "retired_tool"]),
        ),
      ]),
    )
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))

  // Case 1: Add Bot with settled catalog — flipping Custom OFF → ON pre-checks
  // deployment defaults (never 0), shows live count + `(default)` badges + Defaults button.
  let add_custom =
    base
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
    |> step(ui.Settings(ui_settings.BotToolsLoaded(catalog)))
    |> step(ui.Settings(ui_settings.BotToolsCustomToggled))
  add_custom.settings.bot_tools_custom |> should.be_true
  add_custom.settings.bot_tools_picked
  |> should.equal(["bot_message", "web_fetch"])
  let add_custom_html = view_string(add_custom)
  should_contain(add_custom_html, "2 of 4 selected")
  should_contain(add_custom_html, ">Defaults</button>")
  should_contain(
    add_custom_html,
    "class=\"badge tool-default-badge\">(default)</span>",
  )
  should_not_contain(add_custom_html, "0 selected — saves as chat-only")

  // Case 2: Clicking None shows the explicit 0-selected chat-only warning;
  // clicking Defaults restores the deployment default set.
  let cleared = step(add_custom, ui.Settings(ui_settings.BotToolsNone))
  cleared.settings.bot_tools_picked |> should.equal([])
  let cleared_html = view_string(cleared)
  should_contain(
    cleared_html,
    "class=\"tool-picker-warn\" role=\"status\">0 selected — saves as chat-only (no tools)</div>",
  )

  let restored = step(cleared, ui.Settings(ui_settings.BotToolsDefaults))
  restored.settings.bot_tools_picked
  |> should.equal(["bot_message", "web_fetch"])
  restored |> view_string |> should_contain("2 of 4 selected")
  restored |> view_string |> should_not_contain("tool-picker-warn")

  // Case 3: Flipping Custom OFF → ON while catalog is STILL loading arms
  // deferred default seeding, disables/guards Save until the catalog settles
  // (preventing accidental chat-only saves), suppresses the 0-selected
  // warning while loading, and seeds defaults once BotToolsLoaded lands.
  let loading_custom =
    base
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
    |> step(ui.Settings(ui_settings.BotToolsCustomToggled))
  loading_custom.settings.bot_tools_seed_defaults |> should.be_true
  let loading_html = view_string(loading_custom)
  should_contain(
    loading_html,
    "disabled title=\"Waiting for tool list to load…\" type=\"submit\">Add bot</button>",
  )
  should_not_contain(loading_html, "0 selected — saves as chat-only")
  let blocked_submit =
    step(
      loading_custom,
      ui.Settings(ui_settings.BotSubmitted(
        "RaceBot",
        "",
        "p1",
        "smart",
        "",
        "",
        "",
        "thread",
        "none",
        "",
      )),
    )
  blocked_submit.settings.pending_op |> should.be_none

  let deferred =
    step(loading_custom, ui.Settings(ui_settings.BotToolsLoaded(catalog)))
  deferred.settings.bot_tools_seed_defaults |> should.be_false
  deferred.settings.bot_tools_picked
  |> should.equal(["bot_message", "web_fetch"])
  deferred
  |> view_string
  |> should_not_contain("Waiting for tool list to load…")

  // Case 4: Editing an already chat-only bot (`Some([])`) opens with Custom ON
  // and 0 selected (does NOT overwrite its saved chat-only state with defaults).
  let edit_chat_only =
    base
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b-chat",
          "p1",
          "smart",
          Some([]),
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> step(ui.Settings(ui_settings.BotToolsLoaded(catalog)))
  edit_chat_only.settings.bot_tools_custom |> should.be_true
  edit_chat_only.settings.bot_tools_picked |> should.equal([])
  edit_chat_only
  |> view_string
  |> should_contain("0 selected — saves as chat-only (no tools)")

  // Case 5: Editing a bot with an unknown stored tool reports unknown count.
  let edit_unknown =
    base
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b-unk",
          "p1",
          "smart",
          Some(["web_fetch", "retired_tool"]),
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> step(ui.Settings(ui_settings.BotToolsLoaded(catalog)))
  edit_unknown
  |> view_string
  |> should_contain("2 selected (1 not in catalog)")
}

/// Settings Wave 3 (nexus-67q9, F9): every Provider and Bot input/select/
/// textarea has an explicit visible `<label for="...">` matched to its `id`.
pub fn settings_wave3_visible_labels_for_all_inputs_test() {
  let base =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(
      ui.BotsLoaded([
        bot.Bot(..bot_row("b1", "Helper", "daily", None), tools: Some([])),
      ]),
    )
    |> step(ui.SettingsToggled)

  // Add Provider
  let add_prov_html =
    base
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.ProvidersTab)))
    |> step(ui.Settings(ui_settings.AddToggled))
    |> view_string
  should_contain(
    add_prov_html,
    "for=\"add-provider-name\">Name<span class=\"req-mark\"> (required)</span></label>",
  )
  should_contain(add_prov_html, "id=\"add-provider-name\"")
  should_contain(
    add_prov_html,
    "for=\"add-provider-base-url\">Base URL<span class=\"req-mark\"> (required)</span></label>",
  )
  should_contain(add_prov_html, "id=\"add-provider-base-url\"")
  should_contain(
    add_prov_html,
    "for=\"add-provider-api-key\">API key (optional)</label>",
  )
  should_contain(add_prov_html, "id=\"add-provider-api-key\"")

  // Edit Provider
  let edit_prov_html =
    base
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.ProvidersTab)))
    |> step(
      ui.Settings(ui_settings.EditToggled("p1", "https://bifrost/v1", True)),
    )
    |> view_string
  should_contain(
    edit_prov_html,
    "for=\"edit-provider-p1-name\">Name<span class=\"req-mark\"> (required)</span></label>",
  )
  should_contain(edit_prov_html, "id=\"edit-provider-p1-name\"")
  should_contain(
    edit_prov_html,
    "for=\"edit-provider-p1-base-url\">Base URL<span class=\"req-mark\"> (required)</span></label>",
  )
  should_contain(edit_prov_html, "id=\"edit-provider-p1-base-url\"")
  should_contain(
    edit_prov_html,
    "for=\"edit-provider-p1-api-key\">API key (optional)</label>",
  )
  should_contain(edit_prov_html, "id=\"edit-provider-p1-api-key\"")

  // Add Bot
  let add_bot_html =
    base
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
    |> step(ui.Settings(ui_settings.BotToolsFetchFailed))
    |> step(ui.Settings(ui_settings.BotToolsCustomToggled))
    |> view_string
  should_contain(
    add_bot_html,
    "for=\"add-bot-name\">Name<span class=\"req-mark\"> (required)</span></label>",
  )
  should_contain(add_bot_html, "id=\"add-bot-name\"")
  should_contain(
    add_bot_html,
    "for=\"add-bot-description\">Description (optional)</label>",
  )
  should_contain(add_bot_html, "id=\"add-bot-description\"")
  should_contain(add_bot_html, "for=\"add-bot-provider\">Provider</label>")
  should_contain(add_bot_html, "id=\"add-bot-provider\"")
  should_contain(
    add_bot_html,
    "for=\"add-bot-model\">Model<span class=\"req-mark\"> (required)</span></label>",
  )
  should_contain(add_bot_html, "id=\"add-bot-model\"")
  should_contain(
    add_bot_html,
    "for=\"add-bot-context-window\">Context window (tokens, optional)</label>",
  )
  should_contain(add_bot_html, "id=\"add-bot-context-window\"")
  should_contain(
    add_bot_html,
    "for=\"add-bot-system-prompt\">System prompt (optional)</label>",
  )
  should_contain(add_bot_html, "id=\"add-bot-system-prompt\"")
  should_contain(
    add_bot_html,
    "for=\"add-bot-tools-raw\">Tools (comma-separated)</label>",
  )
  should_contain(add_bot_html, "id=\"add-bot-tools-raw\"")
  should_contain(add_bot_html, "for=\"add-bot-ws-mode\">Workspace mode</label>")
  should_contain(add_bot_html, "id=\"add-bot-ws-mode\"")
  should_contain(
    add_bot_html,
    "for=\"add-bot-ws-net\">Workspace network</label>",
  )
  should_contain(add_bot_html, "id=\"add-bot-ws-net\"")
  should_contain(
    add_bot_html,
    "for=\"add-bot-ws-domains\">Allowed domains (proxy mode, optional)</label>",
  )
  should_contain(add_bot_html, "id=\"add-bot-ws-domains\"")

  // Edit Bot
  let html =
    base
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          Some([]),
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> step(ui.Settings(ui_settings.BotToolsFetchFailed))
    |> view_string
  should_contain(
    html,
    "for=\"bot-name-b1\">Name<span class=\"req-mark\"> (required)</span></label>",
  )
  should_contain(html, "id=\"bot-name-b1\"")
  should_contain(
    html,
    "for=\"bot-description-b1\">Description (optional)</label>",
  )
  should_contain(html, "id=\"bot-description-b1\"")
  should_contain(html, "for=\"bot-provider-b1\">Provider</label>")
  should_contain(html, "id=\"bot-provider-b1\"")
  should_contain(
    html,
    "for=\"bot-model-b1\">Model<span class=\"req-mark\"> (required)</span></label>",
  )
  should_contain(html, "id=\"bot-model-b1\"")
  should_contain(
    html,
    "for=\"bot-context-window-b1\">Context window (tokens, optional)</label>",
  )
  should_contain(html, "id=\"bot-context-window-b1\"")
  should_contain(
    html,
    "for=\"bot-system-prompt-b1\">System prompt (optional)</label>",
  )
  should_contain(html, "id=\"bot-system-prompt-b1\"")
  should_contain(
    html,
    "for=\"bot-tools-raw-b1\">Tools (comma-separated)</label>",
  )
  should_contain(html, "id=\"bot-tools-raw-b1\"")
  should_contain(html, "for=\"bot-ws-b1-mode\">Workspace mode</label>")
  should_contain(html, "id=\"bot-ws-b1-mode\"")
  should_contain(html, "for=\"bot-ws-b1-net\">Workspace network</label>")
  should_contain(html, "id=\"bot-ws-b1-net\"")
  should_contain(
    html,
    "for=\"bot-ws-b1-domains\">Allowed domains (proxy mode, optional)</label>",
  )
  should_contain(html, "id=\"bot-ws-b1-domains\"")
  should_contain(html, "id=\"bot-tools-raw-b1\"")
}

/// Settings Wave 3 (nexus-67q9, F12): Bot selects mark disabled providers as
/// "(disabled)" with an inline warning when selected, and Provider delete
/// confirmations surface the known count of pinning bots.
pub fn settings_wave3_disabled_provider_and_pinning_bot_count_test() {
  let base =
    new_model()
    |> step(
      ui.ProvidersLoaded([
        prov("p1", "bifrost", True, True),
        prov("p2", "retired-gw", False, False),
        prov("p3", "unused-gw", True, False),
      ]),
    )
    |> step(
      ui.BotsLoaded([
        bot.Bot(..bot_row("b1", "Alpha", "", None), provider_id: "p1"),
        bot.Bot(..bot_row("b2", "Beta", "", None), provider_id: "p1"),
        bot.Bot(..bot_row("b3", "Gamma", "", None), provider_id: "p2"),
      ]),
    )
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))

  // Add Bot starts on p1 (enabled): option list marks p2 "(disabled)", no warning yet.
  let add_enabled =
    step(base, ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
  let add_enabled_html = view_string(add_enabled)
  should_contain(add_enabled_html, ">bifrost</option>")
  should_contain(add_enabled_html, ">retired-gw (disabled)</option>")
  // Note: b3's hidden edit dialog points at p2 (disabled), so verify Add Bot
  // picking p2 adds another inline warning compared to p1.
  let warn_before =
    count_occurrences(add_enabled_html, "class=\"settings-warn-inline\"")
  let add_disabled =
    step(add_enabled, ui.Settings(ui_settings.BotAddProviderPicked("p2")))
  let add_disabled_html = view_string(add_disabled)
  count_occurrences(add_disabled_html, "class=\"settings-warn-inline\"")
  |> should.equal(warn_before + 1)
  should_contain(
    add_disabled_html,
    "This provider is disabled — new threads using this bot cannot start until it is re-enabled.",
  )

  // Provider delete confirmations report exact pinning-bot counts: 2 for p1, 1 for p2, 0 for p3.
  let prov_html =
    step(base, ui.Settings(ui_settings.TabSelected(ui_settings.ProvidersTab)))
    |> view_string
  should_contain(
    prov_html,
    "Delete bifrost? 2 bots pin this provider (switch them to another provider or delete them first, or disable this provider instead). Threads pinning it also block deletion.",
  )
  should_contain(
    prov_html,
    "Delete retired-gw? 1 bot pins this provider (switch it to another provider or delete it first, or disable this provider instead). Threads pinning it also block deletion.",
  )
  should_contain(
    prov_html,
    "Delete unused-gw? Threads pinning it block the delete.",
  )
}

/// Settings Wave 3 (nexus-67q9, F16): Provider Test button shows "Testing…"
/// on the active row, 0 models renders cleanly, `>5` models collapse inside
/// `<details>`, and Edit Provider key hint branches on `p.has_key`.
pub fn settings_wave3_provider_test_models_and_key_hint_test() {
  let base =
    new_model()
    |> step(
      ui.ProvidersLoaded([
        prov("p1", "keyed", True, True),
        prov("p2", "keyless", True, False),
      ]),
    )
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.ProvidersTab)))

  // Edit Provider key hint branches cleanly on `p.has_key`.
  let edit_keyed_html =
    step(
      base,
      ui.Settings(ui_settings.EditToggled(
        "p1",
        "http://127.0.0.1:9999/v1",
        True,
      )),
    )
    |> view_string
  should_contain(edit_keyed_html, "Enter a new API key")
  should_contain(
    edit_keyed_html,
    "A key is stored (encrypted at rest). Leave blank to keep it, or enter a new key to replace it.",
  )
  let edit_keyless_html =
    step(
      base,
      ui.Settings(ui_settings.EditToggled(
        "p2",
        "http://127.0.0.1:9999/v1",
        False,
      )),
    )
    |> view_string
  should_contain(edit_keyless_html, "Enter an API key")
  should_contain(
    edit_keyless_html,
    "No key is stored (keyless). Enter a key to add authentication, or leave blank to stay keyless.",
  )

  // Active Test button shows "Testing…" + aria-busy="true"; the inactive
  // sibling stays "Test" and ENABLED (`F14` — independent rows may test
  // in parallel).
  let testing = step(base, ui.Settings(ui_settings.TestRequested("p1")))
  let testing_html = view_string(testing)
  should_contain(
    testing_html,
    "aria-busy=\"true\" aria-label=\"Test provider keyed\" class=\"ctl\" disabled title=\"Test this provider (fetch its live model list)\" type=\"button\">Testing…</button>",
  )
  should_contain(
    testing_html,
    "class=\"ctl\" title=\"Test this provider (fetch its live model list)\" type=\"button\">Test</button>",
  )

  // 0 models advertised renders cleanly without a trailing colon.
  let zero_html =
    step(testing, ui.Settings(ui_settings.ModelsLoaded("p1", [])))
    |> view_string
  should_contain(zero_html, "OK · connected (0 models advertised)")
  should_not_contain(zero_html, "OK · models:")

  // 5 models stay inline (boundary check).
  let five_html =
    step(
      testing,
      ui.Settings(
        ui_settings.ModelsLoaded("p1", ["m1", "m2", "m3", "m4", "m5"]),
      ),
    )
    |> view_string
  should_contain(five_html, "OK · models: m1, m2, m3, m4, m5")
  should_not_contain(five_html, "models-details")

  // >5 models collapse inside `<details class="models-details">` with hostile text escaped.
  let six_html =
    step(
      testing,
      ui.Settings(
        ui_settings.ModelsLoaded("p1", [
          "m1",
          "m2",
          "m3",
          "m4",
          "m5",
          "<script>bad</script>",
        ]),
      ),
    )
    |> view_string
  should_contain(
    six_html,
    "<details class=\"models-details\"><summary>OK · 6 models</summary><div class=\"models-details-list\">m1, m2, m3, m4, m5, &lt;script&gt;bad&lt;/script&gt;</div></details>",
  )
  should_not_contain(six_html, "<script>bad</script>")
}

/// Settings Wave 3 (nexus-67q9, F17/F20/F24): "Block bot DMs"/"bot DMs off",
/// standardized "Model", `·` bot card separator, 1-click "Use X" context-window
/// button, and `WorkspaceBot` GC note on bot delete confirmation.
pub fn settings_wave3_copy_clarity_use_context_window_and_workspace_gc_test() {
  let shared_bot =
    bot.Bot(
      ..bot_row("b-shared", "Shared", "research", None),
      model: "openai/gpt-4o",
      workspace_mode: bot.WorkspaceBot,
      allow_inbound: False,
    )
  let isolated_bot =
    bot.Bot(
      ..bot_row("b-iso", "Iso", "", None),
      model: "qwen-32b",
      workspace_mode: bot.WorkspaceThread,
      allow_inbound: True,
    )
  let base =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([shared_bot, isolated_bot]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))

  let base_html = view_string(base)
  // F17: bot DMs copy + no legacy "inbound" labels.
  should_contain(base_html, "bot DMs off")
  should_contain(base_html, ">Allow bot DMs<")
  should_contain(base_html, ">Block bot DMs<")
  should_not_contain(base_html, "Block inbound")
  should_not_contain(base_html, "Allow inbound")
  should_not_contain(base_html, "inbound off")
  // F17: standardized "Model" (no "Model alias").
  should_not_contain(base_html, "Model alias")
  // F24: `·` bot card separator cleanly separates provider from slash-bearing model name.
  // Wave 5 (F14): the identity line is mono-meta (`provider · model`) and
  // the description rides its own prose line beneath it.
  should_contain(base_html, "bifrost · openai/gpt-4o")
  should_contain(
    base_html,
    "provider-sub mono-meta\">bifrost · openai/gpt-4o</span>",
  )
  should_contain(base_html, "provider-sub\">research</span>")
  should_contain(base_html, "bifrost · qwen-32b")
  // F24: WorkspaceBot delete confirmation warns about shared-workspace GC; WorkspaceThread keeps standard copy.
  should_contain(
    base_html,
    "Delete Shared? Existing threads keep their settings. Its shared workspace will be cleaned up once no threads use it.",
  )
  should_contain(
    base_html,
    "Delete Iso? Threads already created from it keep their settings.",
  )

  // F20: 1-click "Use X" context-window button populates the input and bumps bot_cw_gen.
  let with_hint =
    base
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
    |> step(
      ui.Settings(
        ui_settings.BotAliasesLoaded("p1", [
          openai.ModelInfo("qwen-32b", Some(131_072)),
          openai.ModelInfo("tiny-bad", Some(512)),
        ]),
      ),
    )
    |> step(ui.Settings(ui_settings.BotModelChanged("qwen-32b")))
  let hint_html = view_string(with_hint)
  should_contain(hint_html, "Provider reports 131,072 tokens")
  should_contain(hint_html, ">Use 131,072</button>")

  let applied =
    step(with_hint, ui.Settings(ui_settings.BotContextWindowApplied(131_072)))
  applied.settings.bot_cw_draft |> should.equal(Some("131072"))
  applied.settings.bot_cw_gen |> should.equal(1)
  applied
  |> view_string
  |> should_contain("id=\"add-bot-context-window\"")
  applied
  |> view_string
  |> should_contain("value=\"131072\"")

  // Cancelling clears bot_cw_draft so reopening starts blank. The
  // dialog is dirty (the Use-X fill bumped it, Wave 6 F1), so footer
  // Cancel arms the discard guard (`F9`) and DiscardConfirmed closes it.
  let cancelled =
    step(applied, ui.Settings(ui_settings.BotAddCancelled))
    |> step(ui.Settings(ui_settings.DiscardConfirmed))
  cancelled.settings.bot_cw_draft |> should.be_none

  // Out-of-range provider-reported context length keeps text hint without a broken Use button.
  let tiny_html =
    step(with_hint, ui.Settings(ui_settings.BotModelChanged("tiny-bad")))
    |> view_string
  should_contain(tiny_html, "Provider reports 512 tokens")
  should_not_contain(tiny_html, ">Use 512</button>")

  // Clicking "Use X" in an Edit Bot dialog before post-open `BotsLoaded` lands
  // must NOT disarm `bot_edit_sync_pending`: the refresh still reconciles
  // stored tools/provider while keeping `bot_cw_draft` intact.
  let refreshed_bot =
    bot.Bot(..isolated_bot, provider_id: "p1", tools: Some(["web_fetch"]))
  let edit_applied =
    base
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b-iso",
          "p1",
          "qwen-32b",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> step(ui.Settings(ui_settings.BotContextWindowApplied(131_072)))
  edit_applied.settings.bot_edit_sync_pending |> should.be_true
  let edit_reconciled =
    step(edit_applied, ui.BotsLoaded([shared_bot, refreshed_bot]))
  edit_reconciled.settings.bot_edit_sync_pending |> should.be_false
  edit_reconciled.settings.bot_tools_custom |> should.be_true
  edit_reconciled.settings.bot_tools_picked |> should.equal(["web_fetch"])
  edit_reconciled.settings.bot_cw_draft |> should.equal(Some("131072"))
}

// ---------------------------------------------------------------------------
// Settings Wave 4 (nexus-mjmr): focus contrast, labeled row ARIA, tablist
// nav, combobox semantics, live regions, and error links.
// ---------------------------------------------------------------------------

/// F21 + F4: the section rail is an ARIA `tablist` with a roving
/// tabindex and labelled panels, and every Bot/Provider row button plus
/// the confirm actions carry entity-qualified accessible names.
pub fn settings_wave4_tablist_aria_and_entity_labels_test() {
  let html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "daily", None)]))
    |> step(ui.SettingsToggled)
    |> view_string

  // The rail: role=tablist with aria-label (attrs alphabetical).
  should_contain(
    html,
    "<div aria-label=\"Settings sections\" class=\"settings-nav\" id=\"settings-nav\" role=\"tablist\">",
  )
  // Active tab: aria-selected=true, aria-controls, tabindex=0.
  should_contain(
    html,
    "aria-controls=\"bots-panel\" aria-selected=\"true\" class=\"settings-tab on\" id=\"tab-bots\" role=\"tab\" tabindex=\"0\" type=\"button\"",
  )
  // Inactive tab: aria-selected=false, roving tabindex moved off it.
  should_contain(
    html,
    "aria-controls=\"providers-panel\" aria-selected=\"false\" class=\"settings-tab\" id=\"tab-providers\" role=\"tab\" tabindex=\"-1\" type=\"button\"",
  )
  // Panels: role=tabpanel labelled by their tabs (both stay mounted).
  should_contain(
    html,
    // The bots panel is the ACTIVE tab here — no `hidden` attr.
    "aria-labelledby=\"tab-bots\" id=\"bots-panel\" role=\"tabpanel\"",
  )
  should_contain(
    html,
    "aria-labelledby=\"tab-providers\" hidden id=\"providers-panel\" role=\"tabpanel\"",
  )
  // The old aria-pressed pair is gone from the rail — scoped to the nav
  // region because the sidebar's "Show archived" toggle elsewhere on the
  // page still uses aria-pressed legitimately.
  let assert Ok(#(_, after_nav)) =
    string.split_once(html, "id=\"settings-nav\"")
  let assert Ok(#(nav_region, _)) =
    string.split_once(after_nav, "settings-body")
  should.be_true(string.contains(nav_region, "aria-selected"))
  should.be_false(string.contains(nav_region, "aria-pressed"))

  // F4: bot row buttons name their entity.
  should.equal(
    count_occurrences(html, "aria-label=\"Block bot DMs for Helper\""),
    1,
  )
  should.equal(count_occurrences(html, "aria-label=\"Edit bot Helper\""), 1)
  should.equal(
    count_occurrences(html, "aria-label=\"Duplicate bot Helper\""),
    1,
  )
  should.equal(
    count_occurrences(html, "aria-label=\"Delete bot Helper forever\""),
    1,
  )
  // Provider row buttons name their entity. The Test button is idle here
  // (no in-flight test), so it carries no `disabled`.
  should.equal(
    count_occurrences(html, "aria-label=\"Disable provider bifrost\""),
    1,
  )
  should.equal(
    count_occurrences(html, "aria-label=\"Edit provider bifrost\""),
    1,
  )
  should.equal(
    count_occurrences(html, "aria-label=\"Test provider bifrost\""),
    1,
  )
  should.equal(
    count_occurrences(html, "aria-label=\"Delete provider bifrost forever\""),
    1,
  )
  // Two-step confirm actions name their entity on BOTH rows (the blocks
  // stay mounted hidden until confirm, so the labels are always present).
  should.equal(
    count_occurrences(html, "aria-label=\"Delete forever — Helper\""),
    1,
  )
  should.equal(count_occurrences(html, "aria-label=\"Keep Helper\""), 1)
  should.equal(
    count_occurrences(html, "aria-label=\"Delete forever — bifrost\""),
    1,
  )
  should.equal(count_occurrences(html, "aria-label=\"Keep bifrost\""), 1)
}

/// F13: the bot model field announces the ARIA combobox pattern —
/// role=combobox with aria-expanded/aria-controls/aria-autocomplete on
/// the input, role=listbox + role=option + aria-selected in the popup —
/// and both the provider Test status and the two-step delete confirms
/// render inside polite live regions.
pub fn settings_wave4_combobox_aria_and_live_regions_test() {
  // Open the edit dialog and land the scoped alias list so the popup
  // renders with its options.
  let html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Writer", "", None)]))
    |> step(ui.SettingsToggled)
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> step(
      ui.Settings(
        ui_settings.BotAliasesLoaded("p1", [
          openai.ModelInfo("smart", None),
        ]),
      ),
    )
    |> view_string

  // The field: role=combobox, list-typed, collapsed, owning the popup by
  // id (aria-expanded is CONSTANT "false" in the VDOM — combobox_js
  // manages the live value; a constant attribute is never clobbered by
  // a re-render diff).
  should_contain(
    html,
    "aria-autocomplete=\"list\" aria-controls=\"bot-model-b1-list\" aria-expanded=\"false\"",
  )
  // The popup: role=listbox, id matching aria-controls, collapsed
  // (aria-hidden=true until combobox_js opens it).
  should_contain(
    html,
    "aria-hidden=\"true\" aria-label=\"Model suggestions\" class=\"combo-list\" id=\"bot-model-b1-list\" role=\"listbox\"",
  )
  // Options: role=option with aria-selected=false (combobox_js marks the
  // focus-walked one true).
  should_contain(
    html,
    "aria-selected=\"false\" class=\"combo-opt\" data-value=\"smart\" role=\"option\"",
  )

  // F13: provider Test results render inside a polite live region (the
  // outcome lands in a DIFFERENT row's subtree — the region must speak).
  let testing =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.ProvidersTab)))
    |> step(ui.Settings(ui_settings.TestRequested("p1")))
    |> step(ui.Settings(ui_settings.ModelsLoaded("p1", ["smart", "fast"])))
    |> view_string
  should_contain(
    testing,
    "aria-live=\"polite\" class=\"models-status ok\" role=\"status\">OK · models: smart, fast</div>",
  )

  // The two-step delete confirms are polite live regions too (both rows
  // render them hidden until confirm).
  let confirms =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "daily", None)]))
    |> step(ui.SettingsToggled)
    |> view_string
  should.equal(
    count_occurrences(
      confirms,
      "aria-live=\"polite\" class=\"confirm-delete\" hidden role=\"status\"",
    ),
    2,
  )
}

/// F13: valid forms carry NO aria-describedby — the error slot renders
/// `element.none()` while valid, so the link only ever exists alongside
/// the element it points at (never dangling). The invalid pairing
/// itself is pinned by the field-highlight tests above.
pub fn settings_wave4_valid_forms_have_no_error_links_test() {
  let html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> view_string
  should_not_contain(html, "aria-describedby")
  // And the error slots carry their ids only while an error renders.
  should_not_contain(html, "id=\"add-bot-name-err\"")
  should_not_contain(html, "id=\"add-provider-url-err\"")
}

/// Wave 5 (F19/F23/F10/F8): the rail carries quiet per-tab counts, the
/// section-head Add buttons and the row Edit buttons hold the disclosure
/// contract (aria-expanded + aria-controls + the `.on` state), and the
/// header names the Settings surface instead of the stale chat context.
pub fn settings_wave5_nav_counts_disclosure_and_header_test() {
  let base =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "", None)]))
    |> step(ui.SettingsToggled)
    |> view_string

  // F19: quiet mono counts beside the rail labels (1 provider, 1 bot).
  should_contain(
    base,
    "type=\"button\">Bots<span class=\"settings-tab-count\">1</span></button>",
  )
  should_contain(
    base,
    "type=\"button\">Providers<span class=\"settings-tab-count\">1</span></button>",
  )

  // F10/F23: the Add buttons carry the shared compact `.settings-add-btn`
  // class and navigate to full-screen editors (no misleading `aria-expanded`
  // or dangling `aria-controls`).
  should_contain(
    base,
    "class=\"settings-add-btn\" id=\"add-provider\" type=\"button\">Add provider</button>",
  )
  should_contain(
    base,
    "class=\"settings-add-btn\" id=\"add-bot\" title=\"Add a new bot\" type=\"button\">Add bot</button>",
  )
  // Without a provider #add-bot is disabled.
  let no_provider_bot =
    new_model()
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "", None)]))
    |> step(ui.SettingsToggled)
    |> view_string
  let assert Ok(#(_, bots_panel)) =
    string.split_once(no_provider_bot, "id=\"bots-panel\"")
  let assert Ok(#(_, add_fragment)) =
    string.split_once(bots_panel, "id=\"add-bot\"")
  should.be_false(string.contains(add_fragment, "aria-expanded=\"false\""))
  // Row Edit buttons do not carry dangling `aria-controls` while closed.
  should_contain(base, "aria-label=\"Edit bot Helper\"")
  should_contain(base, "aria-label=\"Edit provider bifrost\"")
  // The plain switches stay non-disclosures.
  should_not_contain(
    base,
    "aria-label=\"Disable provider bifrost\" aria-expanded",
  )

  // F8: in the Settings view the header names the surface and carries
  // the settings-mode class the mobile stylesheet targets.
  should_contain(base, "<header class=\"settings-mode\">")
  should_contain(base, "<span class=\"muted\" id=\"model\">Settings</span>")

  // Open the add-provider editor: replaces the Providers list view with the
  // full-screen editor shell while Bots tab remains untouched.
  let adding =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "", None)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.AddToggled))
    |> view_string
  should_contain(adding, "id=\"add-provider-editor\"")
  should_contain(adding, "Back to Providers")
  should_contain(
    adding,
    "class=\"settings-add-btn\" id=\"add-bot\" title=\"Add a new bot\" type=\"button\">Add bot</button>",
  )

  // F8 (chat side): the header goes back to plain — no class, thread
  // title context, exactly as before the wave.
  let chat = new_model() |> view_string
  should_not_contain(chat, "<header class=")
  should.be_true(string.contains(chat, "<header>"))
}

/// Wave 5 (F14/F28): row facts read as data — mono-meta identity lines,
/// tool chips, the Ochre host-network badge — and every required form
/// field carries aria-required (including the closed, still-mounted
/// dialogs).
pub fn settings_wave5_mono_meta_chips_badge_and_required_test() {
  let host_bot =
    bot.Bot(
      ..bot_row("b-host", "Host bot", "", None),
      workspace_net: bot.NetHost,
    )
  let proxied_bot =
    bot.Bot(
      ..bot_row("b-px", "Proxied bot", "", None),
      workspace_net: bot.NetProxy,
      workspace_domains: ["api.github.com"],
      skill_mode: bot.SkillsSelected,
      skill_ids: [],
    )
  let windowed_bot =
    bot.Bot(
      ..bot_row("b-cw", "Windowed bot", "drafts", None),
      context_window: Some(128_000),
    )
  let html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([host_bot, proxied_bot, windowed_bot]))
    |> step(ui.SettingsToggled)
    |> view_string

  // F14: the provider URL is mono-meta.
  should_contain(
    html,
    "provider-sub mono-meta\">http://127.0.0.1:9999/v1</span>",
  )
  // F14: bot identity (provider · model) is mono-meta; the description
  // keeps its own prose line.
  should_contain(html, "provider-sub mono-meta\">bifrost · smart</span>")
  should_contain(html, "provider-sub\">drafts</span>")
  // F14: token counts are mono-meta too.
  should_contain(
    html,
    "provider-sub mono-meta\">context window: 128,000 tokens</span>",
  )
  // F14: unrestricted host network is an Ochre warning badge; the proxy
  // tier stays quiet meta text. (Lustre escapes the apostrophe in the
  // title — houdini's `&#39;` — so the pin carries the entity.)
  should_contain(
    html,
    "class=\"badge warn\" title=\"This bot&#39;s workspace commands run with unrestricted host network access\">network: host</span>",
  )
  should_contain(html, "network: proxy (api.github.com)")
  should_not_contain(html, "network: host (unrestricted)")

  // F28: every required field announces itself when its editor opens; optional
  // fields never do.
  let model_base =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([host_bot, proxied_bot, windowed_bot]))
    |> step(ui.SettingsToggled)
  let add_prov_html =
    model_base |> step(ui.Settings(ui_settings.AddToggled)) |> view_string
  required_field(add_prov_html, "add-provider-name") |> should.be_true
  required_field(add_prov_html, "add-provider-base-url") |> should.be_true
  required_field(add_prov_html, "add-provider-api-key") |> should.be_false
  let edit_prov_html =
    model_base
    |> step(
      ui.Settings(ui_settings.EditToggled(
        "p1",
        "http://127.0.0.1:9999/v1",
        True,
      )),
    )
    |> view_string
  required_field(edit_prov_html, "edit-provider-p1-name") |> should.be_true
  required_field(edit_prov_html, "edit-provider-p1-base-url") |> should.be_true
  required_field(edit_prov_html, "edit-provider-p1-api-key") |> should.be_false
  let add_bot_html =
    model_base
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
    |> view_string
  required_field(add_bot_html, "add-bot-name") |> should.be_true
  required_field(add_bot_html, "add-bot-model") |> should.be_true
  required_field(add_bot_html, "add-bot-context-window") |> should.be_false
  let edit_bot_html =
    model_base
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b-cw",
          "p1",
          "smart",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> view_string
  required_field(edit_bot_html, "bot-name-b-cw") |> should.be_true
  required_field(edit_bot_html, "bot-model-b-cw") |> should.be_true
  required_field(edit_bot_html, "bot-context-window-b-cw") |> should.be_false

  // F28: the Providers intro binds its last two words with a no-break
  // space so phone widths cannot orphan the final word.
  should_contain(html, "never shown\u{a0}back.")
}

/// Whether the input with the given id carries `aria-required="true"`:
/// the attribute renders just before the input's id (alphabetical
/// attr order, ≤ ~50 chars back within one tag), so a 100-char tail of
/// the markup before the id is that tag's own attribute run — never
/// reaching the previous field's attributes.
fn required_field(html: String, id: String) -> Bool {
  case string.split_once(html, "id=\"" <> id <> "\"") {
    Error(_) -> False
    Ok(#(before, _)) -> {
      let size = string.length(before)
      let tail = case size > 100 {
        True -> string.slice(before, size - 100, 100)
        False -> before
      }
      string.contains(tail, "aria-required=\"true\"")
    }
  }
}

// ---------------------------------------------------------------------------
// Settings Wave 6 (nexus-95ta): dialog safety, combobox recovery, confirm
// honesty
// ---------------------------------------------------------------------------

/// F1: any edit inside an open dialog bumps `dialog_dirty`; the first
/// close attempt (Esc/✕/backdrop arrive as the same toggle Msg) arms the
/// one-step discard confirm and keeps the dialog open; a SECOND attempt
/// proceeds and discards. The footer Cancel stays unconditional.
pub fn settings_wave6_discard_guard_add_dialog_test() {
  let base =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)

  let open = step(base, ui.Settings(ui_settings.AddToggled))
  open.settings.open |> should.be_true
  open.settings.dialog_dirty |> should.be_false
  open.settings.discard_pending |> should.be_none

  // Typing marks the dialog dirty (the value stays uncontrolled).
  let touched = step(open, ui.Settings(ui_settings.DialogTouched))
  touched.settings.dialog_dirty |> should.be_true

  // First close attempt arms the confirm, dialog stays open.
  let armed = step(touched, ui.Settings(ui_settings.AddToggled))
  armed.settings.open |> should.be_true
  armed.settings.dialog_dirty |> should.be_true
  armed.settings.discard_pending
  |> should.equal(Some(ui_settings.DiscardClose(ui_settings.AddToggled)))

  // Second close attempt (Esc twice / another ✕) discards and closes.
  let closed = step(armed, ui.Settings(ui_settings.AddToggled))
  closed.settings.open |> should.be_false
  closed.settings.dialog_dirty |> should.be_false
  closed.settings.discard_pending |> should.be_none
  closed.settings.add_provider_form_gen
  |> should.equal(armed.settings.add_provider_form_gen + 1)

  // Footer Cancel routes through `guard_close` when dirty (`F9`): first click
  // arms the discard confirm, and DiscardConfirmed (or a second Cancel) closes.
  let open2 = step(base, ui.Settings(ui_settings.AddToggled))
  let dirty2 = step(open2, ui.Settings(ui_settings.DialogTouched))
  let cancel_armed = step(dirty2, ui.Settings(ui_settings.AddCancelled))
  cancel_armed.settings.open |> should.be_true
  cancel_armed.settings.dialog_dirty |> should.be_true
  cancel_armed.settings.discard_pending
  |> should.equal(Some(ui_settings.DiscardClose(ui_settings.AddCancelled)))
  let cancelled = step(cancel_armed, ui.Settings(ui_settings.DiscardConfirmed))
  cancelled.settings.open |> should.be_false
  cancelled.settings.dialog_dirty |> should.be_false
  cancelled.settings.discard_pending |> should.be_none
}

/// F1: the strip renders inside the armed dialog with the fixed copy,
/// and Keep editing disarms without losing the dirty flag.
pub fn settings_wave6_discard_strip_renders_test() {
  let model =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.AddToggled))
    |> step(ui.Settings(ui_settings.DialogTouched))
    |> step(ui.Settings(ui_settings.AddToggled))
  let html = view_string(model)
  should_contain(html, "role=\"alert\"")
  should_contain(html, "Discard changes?")
  should_contain(html, "Discard</button>")
  should_contain(html, "Keep editing</button>")
  // wave7-recritique R3: Discard carries the shared danger tint (both
  // buttons used to render as identical ghost buttons) and Keep editing
  // is marked as the safe action for `inline_focus_js`.
  should_contain(html, "class=\"discard-confirm-discard danger\"")
  should_contain(html, "class=\"discard-confirm-keep\" data-confirm-cancel")
  // Disarmed dialogs render no strip.
  let clean =
    view_string(model |> step(ui.Settings(ui_settings.DiscardCancelled)))
  should_not_contain(clean, "Discard changes?")
}

/// F1: a rail tab switch with a dirty dialog arms the confirm and stays
/// on the tab; Discard completes the switch (forms stood down), Keep
/// editing returns to editing on the same tab.
pub fn settings_wave6_tab_switch_discard_guard_test() {
  let base =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.AddToggled))
    |> step(ui.Settings(ui_settings.DialogTouched))

  let armed =
    step(base, ui.Settings(ui_settings.TabSelected(ui_settings.ProvidersTab)))
  armed.settings.tab |> should.equal(ui_settings.BotsTab)
  armed.settings.open |> should.be_true
  armed.settings.discard_pending
  |> should.equal(Some(ui_settings.DiscardSwitchTab(ui_settings.ProvidersTab)))

  // Keep editing: nothing moves, the dialog stays open and dirty.
  let kept = step(armed, ui.Settings(ui_settings.DiscardCancelled))
  kept.settings.tab |> should.equal(ui_settings.BotsTab)
  kept.settings.open |> should.be_true
  kept.settings.dialog_dirty |> should.be_true
  kept.settings.discard_pending |> should.be_none

  // Discard: the switch completes with every transient down.
  let switched = step(armed, ui.Settings(ui_settings.DiscardConfirmed))
  switched.settings.tab |> should.equal(ui_settings.ProvidersTab)
  assert_settings_transients_down(switched)
}

/// F1: the bot edit dialog's close replay — arming stores the close
/// toggle, DiscardConfirmed re-dispatches it, and the close lands
/// (the stored payloads are ignored on the close path).
pub fn settings_wave6_bot_edit_discard_replay_test() {
  let base =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "", None)]))
    |> step(ui.SettingsToggled)
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> step(ui.Settings(ui_settings.DialogTouched))

  let armed =
    step(
      base,
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
  armed.settings.bot_edit |> should.equal(Some("b1"))
  let replayed = step(armed, ui.Settings(ui_settings.DiscardConfirmed))
  replayed.settings.bot_edit |> should.be_none
  replayed.settings.edit_bot_gen
  |> should.equal(base.settings.edit_bot_gen + 1)

  // Opening ANOTHER bot's editor while dirty proceeds like Cancel —
  // explicit navigation, not an accidental close.
  let armed2 =
    step(
      new_model()
        |> step(
          ui.ProvidersLoaded([
            prov("p1", "bifrost", True, True),
            prov("p2", "second", True, False),
          ]),
        )
        |> step(
          ui.BotsLoaded([
            bot_row("b1", "Helper", "", None),
            bot.Bot(..bot_row("b2", "Other", "", None), provider_id: "p2"),
          ]),
        )
        |> step(ui.SettingsToggled)
        |> step(
          ui.Settings(
            ui_settings.BotEditToggled(
              "b1",
              "p1",
              "smart",
              None,
              [],
              bot.SkillsSelected,
              [],
            ),
          ),
        )
        |> step(ui.Settings(ui_settings.DialogTouched)),
      ui.Settings(
        ui_settings.BotEditToggled(
          "b2",
          "p2",
          "fast",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
  armed2.settings.bot_edit |> should.equal(Some("b2"))
  armed2.settings.discard_pending |> should.be_none
}

/// F5: arming the provider delete confirm asks the registry what still
/// pins the provider. While checking there is no destructive action; a
/// referenced answer restructures the confirm (Disable instead primary,
/// delete withheld); a clean answer keeps the guarded delete; a failed
/// ask falls back to the guarded delete (the 409 is the backstop).
pub fn settings_wave6_delete_confirm_honesty_test() {
  let base =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.ProvidersTab)))

  // Arming starts the ask.
  let armed = step(base, ui.Settings(ui_settings.DeleteRequested("p1")))
  armed.settings.confirm |> should.equal(Some("p1"))
  armed.settings.confirm_refs |> should.equal(ui_settings.RefsLoading)
  armed.settings.confirm_refs_for |> should.equal(Some("p1"))
  let checking_html = view_string(armed)
  should_contain(checking_html, "Checking what still uses bifrost…")
  should_not_contain(checking_html, "Delete forever")

  // Referenced: precise counts, Disable instead is the primary, the
  // delete is withheld. (Arming bumped the ask generation to 1.)
  let referenced =
    step(armed, ui.Settings(ui_settings.ProviderRefsLoaded("p1", 1, 2, 1)))
  let referenced_html = view_string(referenced)
  should_contain(
    referenced_html,
    "bifrost is in use — 2 threads and 1 bot pin it, so deleting it now is refused.",
  )
  should_contain(referenced_html, ">Disable instead</button>")
  should_not_contain(referenced_html, "Delete forever")

  // Singular forms read naturally.
  let singular =
    step(armed, ui.Settings(ui_settings.ProviderRefsLoaded("p1", 1, 1, 0)))
  should_contain(
    view_string(singular),
    "bifrost is in use — 1 thread pins it, so deleting it now is refused.",
  )

  // Disable instead rides the ordinary toggle; when it lands for the
  // confirmed provider the confirm closes with it.
  let disabled =
    step(referenced, ui.Settings(ui_settings.EnabledToggled("p1", False)))
  disabled.settings.pending_op
  |> should.equal(Some(ui_settings.TogglingProvider("p1")))
  let landed = step(disabled, ui.Settings(ui_settings.Mutated("bifrost")))
  landed.settings.confirm |> should.be_none
  landed.settings.pending_op |> should.be_none

  // Unreferenced: the delete stays available, with the honest copy.
  // (Each arm builds from a clean model, so this is generation 1.)
  let armed2 = step(base, ui.Settings(ui_settings.DeleteRequested("p1")))
  let clear =
    step(armed2, ui.Settings(ui_settings.ProviderRefsLoaded("p1", 1, 0, 0)))
  let clear_html = view_string(clear)
  should_contain(clear_html, "Delete bifrost? Nothing references it.")
  should_contain(clear_html, "Delete forever")

  // Ask failed: fall back to the guarded delete (the 409 backstop).
  let armed3 = step(base, ui.Settings(ui_settings.DeleteRequested("p1")))
  let failed =
    step(armed3, ui.Settings(ui_settings.ProviderRefsFailed("p1", 1)))
  let failed_html = view_string(failed)
  should_contain(
    failed_html,
    "Delete bifrost? Threads pinning it block the delete.",
  )
  should_contain(failed_html, "Delete forever")

  // A late reply for a superseded confirm never paints a newer state:
  // after Cancel, a stale RefsLoaded is dropped.
  let cancelled = step(armed, ui.Settings(ui_settings.DeleteCancelled))
  cancelled.settings.confirm |> should.be_none
  let late =
    step(cancelled, ui.Settings(ui_settings.ProviderRefsLoaded("p1", 1, 9, 9)))
  late.settings.confirm_refs_for |> should.be_none

  // A reply from an EARLIER arm of the SAME provider is stale too
  // (arm → Keep → re-arm bumps the generation): the re-armed confirm
  // waits for its own ask instead of inheriting old counts (cubic PR
  // review).
  let rearmed = step(cancelled, ui.Settings(ui_settings.DeleteRequested("p1")))
  rearmed.settings.confirm_refs_gen |> should.equal(2)
  let stale_gen =
    step(rearmed, ui.Settings(ui_settings.ProviderRefsLoaded("p1", 1, 7, 7)))
  stale_gen.settings.confirm_refs |> should.equal(ui_settings.RefsLoading)
  let fresh_gen =
    step(rearmed, ui.Settings(ui_settings.ProviderRefsLoaded("p1", 2, 7, 7)))
  fresh_gen.settings.confirm_refs
  |> should.equal(ui_settings.RefsLoaded(7, 7))
}

/// F5: the registry's References ask answers the same COUNTs the 409
/// guard runs — pinned rows refuse, clean rows answer zero (offline,
/// over the mock store). Either count ALONE must refuse: a thread-only
/// pin and a bot-only pin are asserted separately, each tied to the
/// guard's own StillReferenced answer (cubic PR review).
pub fn provider_references_ask_matches_delete_guard_test() {
  let seam = store_mock.seam(store_mock.start())
  store_mock.ensure_fixture_provider(seam)
  let assert Ok(started) =
    provider_registry.start_with_model_fetcher(
      test_config(),
      seam,
      process.new_name("nexus_wave6_refs_test"),
      fn(_endpoint) { Error(openai.Transport("offline test")) },
    )
  let providers = started.data
  // Unknown id is Unknown, not a crash.
  provider_registry.references(providers, "p-nope")
  |> should.equal(Error(provider_registry.Unknown))
  // Unreferenced fixture: both counts zero, delete would land.
  provider_registry.references(providers, store_mock.fixture_provider_id)
  |> should.equal(Ok(#(0, 0)))

  // Thread-only pin: the ask reports it and the guard refuses.
  let assert Ok(Nil) =
    seam.insert_thread(
      store.StoredSummary(
        id: "s-refs",
        provider_id: store_mock.fixture_provider_id,
        model: "alias-1",
        meta: thread.ThreadMeta(
          title: "refs pin",
          title_source: thread.ManualTitle,
          pinned: False,
          archived: False,
          tags: [],
          tags_manual: [],
          tags_source: thread.AutoTags,
          bot_id: None,
          parent_thread_id: None,
          project_slug: None,
          schedule_id: None,
          read_only: False,
          created_at: 0,
        ),
        toolset: thread_registry.plain_entries(
          tools.default_names(test_config()),
        ),
        skills: [],
        workspace_root: None,
        workspaces: None,
        roster: None,
        last_active_at: 0,
        message_count: 1,
        context_window: None,
        last_context_tokens: None,
        workspace_net: bot.NetNone,
        workspace_domains: [],
      ),
      "system prompt",
    )
  provider_registry.references(providers, store_mock.fixture_provider_id)
  |> should.equal(Ok(#(1, 0)))
  provider_registry.delete(providers, store_mock.fixture_provider_id)
  |> should.equal(Error(provider_registry.StillReferenced))
  let assert Ok(_) = seam.delete_thread("s-refs")

  // Bot-only pin: same rule from the bot half (the thread is gone).
  let bots_name = process.new_name("nexus_wave6_refs_bots")
  let assert Ok(started_bots) =
    bot_registry.start(
      seam,
      bots_name,
      fn(names) { Ok(names) },
      fn(servers) { Ok(servers) },
      fn() { bot_registry.ToolCatalog([]) },
    )
  let bots = started_bots.data
  let assert Ok(_) =
    bot_registry.create_bot(
      bots,
      bot.BotParams(
        name: "refs-pin",
        description: "",
        provider_id: store_mock.fixture_provider_id,
        model: "alias-1",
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
  provider_registry.references(providers, store_mock.fixture_provider_id)
  |> should.equal(Ok(#(0, 1)))
  provider_registry.delete(providers, store_mock.fixture_provider_id)
  |> should.equal(Error(provider_registry.StillReferenced))
}

// ---------------------------------------------------------------------------
// Settings Wave 7 (nexus-dzfv): card meta hierarchy and P3 polish batch.
// ---------------------------------------------------------------------------

/// `F6`: a STOCK bot collapses its uncustomized defaults into ONE dim
/// line; a CUSTOMIZED bot renders the prompt excerpt and explicit
/// toolset at full weight, so the two visibly differ.
pub fn settings_wave7_bot_card_meta_hierarchy_test() {
  let stock_html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Stock", "", None)]))
    |> step(ui.SettingsToggled)
    |> view_string
  // One collapsed defaults line — not two separate shouting lines
  // (the add/edit forms' placeholder also names the default prompt, so
  // the pin targets the row's span text).
  should_contain(stock_html, "default prompt · default tools")
  should_not_contain(stock_html, ">default system prompt</span>")
  let customized_html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(
      ui.BotsLoaded([
        bot.Bot(
          ..bot_row("b2", "Customized", "", Some("You are a terse assistant.")),
          tools: Some(["http_fetch"]),
        ),
      ]),
    )
    |> step(ui.SettingsToggled)
    |> view_string
  // The excerpt renders at FULL weight (plain .provider-sub, not the
  // muted variant) and the toolset keeps its chips. wave7-recritique
  // R2: it is KEYED by a mono `prompt:` label — without it the excerpt
  // computed identically to the description prose line above.
  should_contain(customized_html, "You are a terse assistant.")
  should_contain(
    customized_html,
    "class=\"mono-meta\">prompt: </span>You are a terse assistant.",
  )
  should_not_contain(
    customized_html,
    "class=\"provider-sub muted\">You are a terse assistant.",
  )
  should_contain(customized_html, "class=\"tool-chip\">http_fetch</span>")
  should_not_contain(customized_html, "default prompt")
  // An explicit chat-only choice is an override, not a default: full
  // weight, and the stock collapsed line is absent.
  let chat_only_html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(
      ui.BotsLoaded([bot_row_with_tools("b3", "Chat only", "", None, Some([]))]),
    )
    |> step(ui.SettingsToggled)
    |> view_string
  should_contain(chat_only_html, "chat-only (no tools)")
  should_not_contain(chat_only_html, "default prompt · default tools")
}

/// `F8`: the Workspace tab carries the resolved network tier as a state
/// badge — warn-styled for the unrestricted host network, like the row's
/// host badge; the Tools tab badge stays neutral.
pub fn settings_wave7_workspace_tab_badge_test() {
  let host_html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "", None)]))
    |> step(ui.SettingsToggled)
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> step(ui.Settings(ui_settings.BotWorkspaceNetPicked(bot.NetHost)))
    |> view_string
  should_contain(host_html, "class=\"editor-tab-count warn\">host</span>")
  // The Tools tab's badge stays neutral.
  should_contain(host_html, "class=\"editor-tab-count\">default</span>")
  should_not_contain(
    host_html,
    "class=\"editor-tab-count warn\">offline</span>",
  )
}

/// `F7` + `F13`: provider dialogs gain a mono footer summary (key state
/// · base URL), seeded from the row on Edit, live-tracked while typing;
/// a compact variant (key state only) rides for under 560px. Bot
/// dialogs' compact variant drops the provider name.
pub fn settings_wave7_provider_dialog_summary_test() {
  let base =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
  // Opening Add provider starts keyless with no URL.
  let add_html =
    step(base, ui.Settings(ui_settings.AddToggled))
    |> view_string
  should_contain(add_html, "keyless · no base URL yet")
  should_contain(
    add_html,
    "class=\"settings-editor-summary-compact\">keyless</span>",
  )
  // Opening seeds the summary from the stored row.
  let edit_open =
    step(
      base,
      ui.Settings(ui_settings.EditToggled(
        "p1",
        "http://127.0.0.1:9999/v1",
        True,
      )),
    )
  let edit_html = view_string(edit_open)
  should_contain(edit_html, "key set · http://127.0.0.1:9999/v1")
  // Typing re-tracks the draft (display-only) and the key field's
  // emptiness; the typed VALUE itself never lands in state or DOM.
  let typed =
    edit_open
    |> step(ui.Settings(ui_settings.ProviderUrlTouched("http://elsewhere/v1")))
    |> step(ui.Settings(ui_settings.ProviderKeyTouched("sk-live-999")))
  let typed_html = view_string(typed)
  should_contain(typed_html, "key set · http://elsewhere/v1")
  // The security claim is pinned: the typed key text appears nowhere.
  should_not_contain(typed_html, "sk-live-999")
  // Clearing the replacement field keeps the STORED key (the write-only
  // field's blank-keeps contract), so the summary stays "key set" —
  // never a false "keyless" (cubic PR review).
  let cleared = step(typed, ui.Settings(ui_settings.ProviderKeyTouched("")))
  cleared.settings.provider_key_field_has_text |> should.be_false
  cleared.settings.provider_key_stored |> should.be_true
  view_string(cleared)
  |> should_contain("key set · http://elsewhere/v1")
  // A KEYLESS provider's cleared field is honestly keyless.
  let keyless_html =
    base
    |> step(ui.Settings(ui_settings.EditToggled("p1", "http://x/v1", False)))
    |> view_string
  should_contain(keyless_html, "keyless · http://x/v1")
  // The bot dialog's compact variant drops the provider name.
  let bot_summary_html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "", None)]))
    |> step(ui.SettingsToggled)
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> view_string
  should_contain(
    bot_summary_html,
    "class=\"settings-editor-summary-compact\">default tools · isolated offline</span>",
  )
}

/// `F15`: the dialog card's data-tab attribute tracks the active panel
/// so CSS can scope the body's min-height to the General panel.
pub fn settings_wave7_dialog_tab_data_attribute_test() {
  let open_edit =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "", None)]))
    |> step(ui.SettingsToggled)
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          None,
          [],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
  view_string(open_edit)
  |> should_contain("data-tab=\"general\"")
  let tools_active =
    step(
      open_edit,
      ui.Settings(ui_settings.BotDialogTabSelected(ui_settings.BotToolsTab)),
    )
  view_string(tools_active)
  |> should_contain("data-tab=\"tools\"")
}

/// `F12`: both delete confirms state irreversibility explicitly —
/// settings deletion has no undo affordance, so the honest contract is
/// explicit permanence.
pub fn settings_wave7_delete_confirms_say_irreversible_test() {
  // The provider confirm, refs settled unreferenced.
  let provider_html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.DeleteRequested("p1")))
    |> step(ui.Settings(ui_settings.ProviderRefsLoaded("p1", 1, 0, 0)))
    |> view_string
  should_contain(
    provider_html,
    "Delete bifrost? Nothing references it. This can&#39;t be undone.",
  )
  // The bot confirm (arming it stands the provider confirm down — the
  // one-confirm rule).
  let bot_html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "", None)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.BotDeleteRequested("b1")))
    |> view_string
  should_contain(bot_html, "keep their settings. This can&#39;t be undone.")
}

/// `F14` (mutating controls): Edit on OTHER rows stays usable while a
/// row's own op is in flight — only the busy row's editor is blocked.
pub fn settings_wave7_edit_enabled_on_unrelated_rows_test() {
  let model =
    new_model()
    |> step(
      ui.ProvidersLoaded([
        prov("p1", "bifrost", True, True),
        prov("p2", "zephyr", True, False),
      ]),
    )
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.DeleteRequested("p1")))
    |> step(ui.Settings(ui_settings.DeleteConfirmed("p1", "bifrost")))
  let html = view_string(model)
  // p1's row controls are disabled while its delete settles...
  should_contain(
    html,
    "aria-label=\"Edit provider bifrost\" class=\"ctl\" disabled",
  )
  // ...but p2's Edit stays enabled.
  should_contain(
    html,
    "aria-label=\"Edit provider zephyr\" class=\"ctl\" title=\"Edit this provider\" type=\"button\">Edit</button>",
  )
}

// ---------------------------------------------------------------------------
// Wave 7 re-critique R4–R8 (nexus-wnvy): Settings polish batch
// ---------------------------------------------------------------------------

/// R4: the tool picker renders a `.filter-box` filter input once the catalog
/// settles; filtering hides non-matching tools and empty source groups without
/// mutating `bot_tools_picked` or bumping `dialog_dirty`, escapes hostile
/// queries in the empty state, and Clear rotates `bot_tools_filter_gen`.
pub fn settings_recritique_r4_tool_picker_filter_test() {
  let catalog =
    bot_registry.ToolCatalog(tools: [
      bot_registry.CatalogTool(
        name: "web_search",
        title: "Search the web",
        description: "Query SearxNG",
        source: bot_registry.Builtin,
        is_default: True,
      ),
      bot_registry.CatalogTool(
        name: "gh_issues",
        title: "List GitHub issues",
        description: "Fetch repo issues",
        source: bot_registry.Plugin("github"),
        is_default: False,
      ),
      bot_registry.CatalogTool(
        name: "linear_list",
        title: "List Linear tickets",
        description: "Browse sprint tasks",
        source: bot_registry.Plugin("linear"),
        is_default: False,
      ),
    ])
  let base =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
    |> step(ui.Settings(ui_settings.BotToolsLoaded(catalog)))
    |> step(ui.Settings(ui_settings.BotToolsCustomToggled))
  // Reset dirty flag from Custom toggle to prove filtering itself never
  // marks the dialog dirty.
  let clean =
    ui.Model(
      ..base,
      settings: ui_settings.State(..base.settings, dialog_dirty: False),
    )
  let open_html = view_string(clean)
  should_contain(open_html, "class=\"tool-picker-filter\"")
  should_contain(open_html, "placeholder=\"Filter tools…\"")
  should_not_contain(open_html, "class=\"filter-clear\"")
  should_contain(open_html, "Built-in")
  should_contain(open_html, "Plugin: github")
  should_contain(open_html, "Plugin: linear")

  // Filtering by plugin source/name hides unrelated groups and preserves picks.
  let filtered =
    step(clean, ui.Settings(ui_settings.BotToolsFilterChanged("linear")))
  filtered.settings.dialog_dirty |> should.be_false
  filtered.settings.bot_tools_picked |> should.equal(["web_search"])
  let filtered_html = view_string(filtered)
  should_contain(filtered_html, "class=\"filter-clear\"")
  should_contain(filtered_html, "Plugin: linear")
  should_contain(filtered_html, "linear_list")
  should_not_contain(filtered_html, "Built-in")
  should_not_contain(filtered_html, "Plugin: github")
  should_not_contain(filtered_html, "gh_issues")

  // Hostile zero-match query renders inert escaped text, never raw markup.
  let empty =
    step(
      filtered,
      ui.Settings(ui_settings.BotToolsFilterChanged("<script>x</script>")),
    )
  let empty_html = view_string(empty)
  should_contain(
    empty_html,
    "No tools match &quot;&lt;script&gt;x&lt;/script&gt;&quot;.",
  )
  should_not_contain(empty_html, "<script>x</script>")

  // Clear resets the query, bumps gen so the uncontrolled input resets, and
  // restores every group without bumping dialog_dirty.
  let cleared = step(empty, ui.Settings(ui_settings.BotToolsFilterCleared))
  cleared.settings.bot_tools_filter |> should.equal("")
  cleared.settings.bot_tools_filter_gen |> should.equal(1)
  cleared.settings.dialog_dirty |> should.be_false
  let cleared_html = view_string(cleared)
  should_not_contain(cleared_html, "class=\"filter-clear\"")
  should_contain(cleared_html, "Built-in")
  should_contain(cleared_html, "Plugin: github")
  should_contain(cleared_html, "Plugin: linear")

  // Closing the dialog clears any active filter and bumps its gen.
  let closed =
    filtered
    |> step(ui.Settings(ui_settings.BotAddCancelled))
  closed.settings.bot_tools_filter |> should.equal("")
  closed.settings.bot_tools_filter_gen |> should.equal(1)
}

/// R5 + R4 CSS/JS pins: `(hover: none)` reveals danger ink on `.ctl.danger-quiet`
/// at rest for touch devices, `.filter-box .filter-clear` rides coarse/fine
/// pointer target rules, and Enter inside `.tool-picker-filter` does not submit.
pub fn settings_recritique_r5_touch_danger_quiet_and_filter_css_test() {
  let doc = page.html()
  should_contain(
    doc,
    "@media (hover: none) {\n  #app .ctl.danger-quiet {\n    color: var(--nexus-status-err);",
  )
  should_contain(doc, "#app .filter-box .filter-clear {")
  should_contain(doc, ".tool-picker-filter { display: flex; }")
  should_contain(doc, "aeEnter.tagName === 'INPUT'")
  should_contain(doc, "aeEnter.closest('.tool-picker-filter')")
}

/// R6: referenced-provider delete confirms name the remedy across mixed,
/// bot-only, thread-only, and already-disabled states.
pub fn settings_recritique_r6_referenced_provider_remedy_test() {
  let base =
    new_model()
    |> step(
      ui.ProvidersLoaded([
        prov("p1", "bifrost", True, True),
        prov("p2", "retired-gw", False, False),
      ]),
    )
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.ProvidersTab)))

  let armed = step(base, ui.Settings(ui_settings.DeleteRequested("p1")))
  // Mixed threads + bots
  step(armed, ui.Settings(ui_settings.ProviderRefsLoaded("p1", 1, 2, 1)))
  |> view_string
  |> should_contain(
    "bifrost is in use — 2 threads and 1 bot pin it, so deleting it now is refused. Switch that bot to another provider or delete those first.",
  )
  // Singular thread
  step(armed, ui.Settings(ui_settings.ProviderRefsLoaded("p1", 1, 1, 0)))
  |> view_string
  |> should_contain(
    "bifrost is in use — 1 thread pins it, so deleting it now is refused. Delete that thread first.",
  )
  // Multiple threads
  step(armed, ui.Settings(ui_settings.ProviderRefsLoaded("p1", 1, 3, 0)))
  |> view_string
  |> should_contain(
    "bifrost is in use — 3 threads pin it, so deleting it now is refused. Delete those threads first.",
  )
  // Already-disabled referenced provider (offers only Keep, still names remedy)
  let disabled_html =
    base
    |> step(ui.Settings(ui_settings.DeleteRequested("p2")))
    |> step(ui.Settings(ui_settings.ProviderRefsLoaded("p2", 1, 0, 1)))
    |> view_string
  should_contain(
    disabled_html,
    "retired-gw is in use — 1 bot pins it, so deleting it now is refused. Switch that bot to another provider or delete it first.",
  )
  should_not_contain(disabled_html, "Disable instead")
  should_contain(disabled_html, "aria-label=\"Keep retired-gw\"")
}

/// R7: edit-provider key label carries `(optional)` like Add, drops the
/// redundant stored-key sentence from the transient placeholder, and retains
/// the TWO persistent carriers (key-hint `<small>` + footer presence summary).
pub fn settings_recritique_r7_edit_provider_key_two_carriers_test() {
  let base =
    new_model()
    |> step(
      ui.ProvidersLoaded([
        prov("p1", "keyed", True, True),
        prov("p2", "keyless", True, False),
      ]),
    )
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.ProvidersTab)))
  let html =
    base
    |> step(ui.Settings(ui_settings.EditToggled("p1", "http://x/v1", True)))
    |> view_string
  should_contain(
    html,
    "for=\"edit-provider-p1-api-key\">API key (optional)</label>",
  )
  let p2_html =
    base
    |> step(ui.Settings(ui_settings.EditToggled("p2", "http://x/v1", False)))
    |> view_string
  should_contain(
    p2_html,
    "for=\"edit-provider-p2-api-key\">API key (optional)</label>",
  )
  // Redundant placeholder sentences are gone.
  should_not_contain(html, "Leave blank to keep stored key")
  should_not_contain(html, "Optional — no key stored")
  // Both persistent carriers remain: the `<small>` hint and the footer summary.
  should_contain(
    html,
    "A key is stored (encrypted at rest). Leave blank to keep it, or enter a new key to replace it.",
  )
  should_contain(html, "key set · http://x/v1")
}

/// R8: copy register pass — every status notice names its entity (with hostile
/// names escaped), standalone line states are sentence-cased, and chat-only
/// uses one consistent hyphenated phrase.
pub fn settings_recritique_r8_copy_register_test() {
  let base =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(
      ui.BotsLoaded([bot_row_with_tools("b1", "Helper", "", None, Some([]))]),
    )
    |> step(ui.SettingsToggled)

  // Entity-named status notices (including hostile name escaping).
  step(base, ui.Settings(ui_settings.ProviderEdited("p1", "<b>gw</b>")))
  |> view_string
  |> should_contain("Provider &quot;&lt;b&gt;gw&lt;/b&gt;&quot; saved.")
  step(base, ui.Settings(ui_settings.BotEdited("b1", "Helper")))
  |> view_string
  |> should_contain("Bot &quot;Helper&quot; saved.")

  // Unified chat-only phrase on card (list view), warning, and degraded placeholder.
  should_contain(view_string(base), "chat-only (no tools)")
  let degraded_html =
    base
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
    |> step(ui.Settings(ui_settings.BotToolsFetchFailed))
    |> step(ui.Settings(ui_settings.BotToolsCustomToggled))
    |> view_string
  should_contain(
    degraded_html,
    "placeholder=\"Tools, comma-separated (blank = chat-only)\"",
  )
  should_contain(
    degraded_html,
    "Tool list unavailable — enter names, comma-separated.",
  )
  should_not_contain(degraded_html, "chat only")
}

// ---------------------------------------------------------------------------
// Plugin config Phase 3: Settings UI PluginsTab & schema-driven editor
// ---------------------------------------------------------------------------

fn sample_plugin_info(
  name: String,
  title: String,
  description: String,
  enabled: Bool,
  status: plugin_registry.PluginStatus,
  settings: dict.Dict(String, String),
  configured_secrets: List(String),
) -> plugin_registry.PluginInfo {
  plugin_registry.PluginInfo(
    name: name,
    title: title,
    description: description,
    enabled: enabled,
    status: status,
    config_schema: [
      tool_provider.ConfigField(
        key: "base_url",
        label: "Base URL",
        description: "Instance URL",
        kind: tool_provider.UrlField,
        required: True,
        default: None,
      ),
      tool_provider.ConfigField(
        key: "token",
        label: "Bearer Token",
        description: "Optional auth token",
        kind: tool_provider.SecretField,
        required: False,
        default: None,
      ),
      tool_provider.ConfigField(
        key: "prefix",
        label: "Prefix",
        description: "Custom prefix",
        kind: tool_provider.StringField,
        required: False,
        default: Some("def"),
      ),
      tool_provider.ConfigField(
        key: "retries",
        label: "Retries",
        description: "Retry count",
        kind: tool_provider.IntField,
        required: False,
        default: Some("3"),
      ),
      tool_provider.ConfigField(
        key: "strict",
        label: "Strict mode",
        description: "Reject warnings",
        kind: tool_provider.BoolField,
        required: False,
        default: Some("false"),
      ),
    ],
    settings: settings,
    configured_secrets: configured_secrets,
    tools: [
      tool_provider.ToolDef(
        name: "search",
        title: Some("Search"),
        description: "Search the web",
        parameters_json: "{\"type\":\"object\",\"properties\":{}}",
      ),
    ],
  )
}

pub fn settings_plugins_tab_list_and_schema_dialog_test() {
  let sx =
    sample_plugin_info(
      "searxng",
      "SearxNG",
      "Web search via SearxNG.",
      True,
      plugin_registry.Running,
      dict.from_list([
        #("base_url", "http://localhost:8080"),
        #("strict", "true"),
      ]),
      ["token"],
    )
  let broken =
    sample_plugin_info(
      "broken",
      "Broken Plugin",
      "Failed at boot",
      True,
      plugin_registry.Errored("decryption failed"),
      dict.new(),
      [],
    )

  let model =
    new_model()
    |> step(ui.PluginsLoaded(0, [sx, broken]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.PluginsTab)))

  let list_html = view_string(model)
  should_contain(list_html, "id=\"tab-plugins\"")
  should_contain(list_html, "id=\"plugins-panel\"")
  should_contain(list_html, "SearxNG")
  should_contain(list_html, "Web search via SearxNG.")
  should_contain(list_html, "Tools: searxng__search")
  should_contain(list_html, ">enabled</span>")
  should_contain(list_html, ">error</span>")
  should_contain(list_html, "Error: decryption failed")

  // Open the schema-driven full-screen editor for searxng.
  let dialog_model =
    step(model, ui.Settings(ui_settings.PluginEditToggled("searxng")))
  let dialog_html = view_string(dialog_model)
  should_contain(
    dialog_html,
    "class=\"settings-editor\" data-settings-editor=\"true\" id=\"edit-plugin-searxng-editor\"",
  )
  should_contain(dialog_html, "Back to Plugins")
  should_contain(dialog_html, "id=\"edit-plugin-searxng-enabled\"")
  should_contain(dialog_html, "data-editor-autofocus")
  should_contain(dialog_html, "role=\"switch\"")
  // All 5 FieldKinds rendered from schema:
  should_contain(dialog_html, "name=\"setting:base_url\"")
  should_contain(dialog_html, "type=\"url\"")
  should_contain(dialog_html, "value=\"http://localhost:8080\"")
  should_contain(dialog_html, "name=\"secret:token\"")
  should_contain(dialog_html, "type=\"password\"")
  should_contain(dialog_html, "Configured (leave blank to keep)")
  should_contain(dialog_html, "name=\"clear:token\"")
  should_contain(dialog_html, "Clear saved secret")
  should_contain(dialog_html, "name=\"setting:prefix\"")
  should_contain(dialog_html, "type=\"text\"")
  should_contain(dialog_html, "name=\"setting:retries\"")
  should_contain(dialog_html, "type=\"number\"")
  should_contain(dialog_html, "checked id=\"edit-plugin-searxng-field-strict\"")

  // Unconfigured secret omits clear checkbox and shows "Not set".
  let broken_dialog =
    step(model, ui.Settings(ui_settings.PluginEditToggled("broken")))
    |> view_string
  should_contain(broken_dialog, "placeholder=\"Not set\"")
  should_not_contain(broken_dialog, "name=\"clear:token\"")
}

pub fn settings_plugins_errors_refresh_bot_catalog_and_hostile_text_test() {
  let hostile =
    sample_plugin_info(
      "xss",
      "<script>alert(1)</script>",
      "Desc <img src=x onerror=alert(1)>",
      False,
      plugin_registry.Disabled,
      dict.from_list([#("prefix", "<script>bad()</script>")]),
      [],
    )

  let base =
    new_model()
    |> step(ui.PluginsLoaded(0, [hostile]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.PluginsTab)))

  // Hostile text in title, description, and settings is escaped as text nodes.
  let hostile_html =
    step(base, ui.Settings(ui_settings.PluginEditToggled("xss")))
    |> view_string
  should_not_contain(hostile_html, "<script>alert(1)</script>")
  should_contain(hostile_html, "&lt;script&gt;alert(1)&lt;/script&gt;")
  should_not_contain(hostile_html, "<img src=x")

  // Inline validation error inside open editor highlights the matching field
  // with aria-invalid + field_error and does NOT duplicate in #settings-alert.
  let err_model =
    base
    |> step(ui.Settings(ui_settings.PluginEditToggled("xss")))
    |> step(
      ui.Settings(ui_settings.PluginConfigured(
        "xss",
        Error("Base URL: scheme must be http or https"),
      )),
    )
  let err_html = view_string(err_model)
  should_contain(err_html, "id=\"edit-plugin-xss-field-base_url-err\"")
  should_contain(err_html, "aria-invalid=\"true\"")
  should_contain(err_html, "Base URL: scheme must be http or https")
  should_not_contain(err_html, "id=\"settings-alert\"")

  // Quick toggle failure (with no dialog open) surfaces in #settings-alert.
  let toggle_err_html =
    base
    |> step(
      ui.Settings(ui_settings.PluginToggled(
        "xss",
        True,
        Error("Base URL is required"),
      )),
    )
    |> view_string
  should_contain(toggle_err_html, "id=\"settings-alert\"")
  should_contain(
    toggle_err_html,
    "plugin operation failed: Base URL is required",
  )

  // Successful plugin toggle resets cached bot tool catalog so Bot dialog
  // tool picker picks up the newly enabled/disabled plugin tools.
  let with_cached_tools =
    ui_settings.State(
      ..base.settings,
      bot_tools: ui_settings.ToolCatalogOk(bot_registry.ToolCatalog(tools: [])),
    )
  let #(after_toggle, _eff, signals) =
    ui_settings.update(
      with_cached_tools,
      ui_settings.PluginToggled("xss", True, Ok(hostile)),
      test_admin_principal(),
      store_mock.seam(store_mock.start()),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      1000,
    )
  after_toggle.bot_tools |> should.equal(ui_settings.ToolCatalogIdle)
  should.be_true(list.contains(signals, ui_settings.PluginsChanged))

  // Load failure renders failed-settled retry row (matching current gen = 2
  // after SettingsToggled + TabSelected bumped plugins_gen).
  let load_failed_html =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.PluginsTab)))
    |> step(ui.PluginsFailed(2, "plugin registry is unavailable"))
    |> view_string
  should_contain(load_failed_html, "Plugins could not be loaded.")
  should_contain(load_failed_html, "id=\"retry-plugins-load\"")
}

/// Settings MCP tab (docs/plans/completed/plugin-config.md, Phase 4):
/// - Renders MCP servers with status badges, command/args preview, discovered
///   tools, and masked `configured_env_keys` (never secret values).
/// - Add dialog, Edit dialog (with per-key Clear checkboxes and blank env
///   textarea), and two-step Delete confirmation.
/// - Escapes hostile text (`<script>`) in server names, commands, and errors.
/// - Resets cached Bot tool picker catalog on MCP mutations.
pub fn settings_mcp_tab_renders_crud_dialogs_and_hostile_text_test() {
  let github =
    mcp_registry.McpServerInfo(
      name: "github",
      enabled: True,
      status: mcp_registry.Running,
      transport: mcp_registry.StdioInfo(
        command: "npx",
        args: ["-y", "@modelcontextprotocol/server-github"],
        configured_env_keys: ["GITHUB_TOKEN"],
      ),
      timeout_ms: Some(15_000),
      tools: [
        tool_provider.ToolDef(
          name: "get_issue",
          title: None,
          description: "Fetch issue",
          parameters_json: "{\"type\":\"object\"}",
        ),
      ],
    )
  let hostile =
    mcp_registry.McpServerInfo(
      name: "bad",
      enabled: True,
      status: mcp_registry.Errored("<script>alert(1)</script>"),
      transport: mcp_registry.StdioInfo(
        command: "./<script>evil</script>",
        args: [],
        configured_env_keys: [],
      ),
      timeout_ms: None,
      tools: [],
    )

  let remote_http =
    mcp_registry.McpServerInfo(
      name: "remote_http",
      enabled: True,
      status: mcp_registry.Running,
      transport: mcp_registry.HttpInfo(
        url: "https://mcp.example.com/v1?q=<script>x</script>",
        configured_header_names: ["Authorization", "X-Api-Key"],
        auth_mode: mcp_registry.StaticHeaders,
        oauth: None,
      ),
      timeout_ms: None,
      tools: [],
    )
  let oauth_needs_auth =
    mcp_registry.McpServerInfo(
      name: "home_assistant",
      enabled: True,
      status: mcp_registry.NeedsAuth,
      transport: mcp_registry.HttpInfo(
        url: "https://ha.example.com/api/mcp/assist",
        configured_header_names: [],
        auth_mode: mcp_registry.OAuth,
        oauth: Some(mcp_registry.OAuthInfo(
          connected: False,
          token_expires_at: None,
          client_id: None,
          has_client_secret: False,
          scopes: "",
          authorization_endpoint: None,
          token_endpoint: None,
        )),
      ),
      timeout_ms: None,
      tools: [],
    )

  // SettingsToggled -> mcp_gen = 1; TabSelected(McpTab) -> mcp_gen = 2.
  let base =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.McpTab)))
    |> step(ui.McpLoaded(2, [github, hostile, remote_http, oauth_needs_auth]))

  let html = view_string(base)
  should_contain(html, "id=\"mcp-panel\"")
  should_contain(html, "github")
  should_contain(html, ">stdio</span>")
  should_contain(html, ">http</span>")
  should_contain(html, "npx -y @modelcontextprotocol/server-github")
  should_contain(html, "Tools: github__get_issue")
  should_contain(html, "Env keys: GITHUB_TOKEN")
  should_contain(html, "remote_http")
  should_contain(html, "home_assistant")
  should_contain(html, "class=\"badge warn\">needs auth</span>")
  should_contain(
    html,
    "https://mcp.example.com/v1?q=&lt;script&gt;x&lt;/script&gt;",
  )
  should_contain(html, "Headers: Authorization, X-Api-Key")
  should_contain(html, "enabled")
  should_contain(html, "error")
  // Hostile text must be escaped as text nodes, never raw <script>.
  should_not_contain(html, "<script>alert(1)</script>")
  should_not_contain(html, "<script>evil</script>")
  should_not_contain(html, "<script>x</script>")
  should_contain(html, "&lt;script&gt;alert(1)&lt;/script&gt;")

  // Opening Add editor renders the add form with transport selector (stdio default).
  let add_open = base |> step(ui.Settings(ui_settings.McpAddToggled))
  let add_html = view_string(add_open)
  should_contain(add_html, "id=\"add-mcp-editor\"")
  should_contain(add_html, "Back to MCP")
  should_contain(add_html, "id=\"add-mcp-name\"")
  should_contain(add_html, "id=\"add-mcp-transport\"")
  should_contain(add_html, "id=\"add-mcp-command\"")
  should_contain(add_html, "id=\"add-mcp-env\"")
  should_not_contain(add_html, "id=\"add-mcp-url\"")
  should_not_contain(add_html, "id=\"add-mcp-headers\"")

  // Switching Add dialog transport to HTTP conditionally renders URL & headers.
  let add_http =
    add_open
    |> step(
      ui.Settings(ui_settings.McpAddTransportChanged(mcp_registry.HttpTransport)),
    )
  add_http.settings.dialog_dirty |> should.equal(True)
  let add_http_html = view_string(add_http)
  should_contain(add_http_html, "id=\"add-mcp-url\"")
  should_contain(add_http_html, "id=\"add-mcp-headers\"")
  should_not_contain(add_http_html, "id=\"add-mcp-command\"")
  should_not_contain(add_http_html, "id=\"add-mcp-env\"")

  // Opening Edit dialog renders existing command/args, per-key Clear checkbox,
  // and blank env textarea (no secret values).
  let edit_html =
    base
    |> step(
      ui.Settings(ui_settings.McpEditToggled(
        "github",
        mcp_registry.StdioTransport,
      )),
    )
    |> view_string
  should_contain(edit_html, "id=\"edit-mcp-github-editor\"")
  should_contain(edit_html, "id=\"edit-mcp-github-transport\"")
  should_contain(edit_html, "name=\"clear_env:GITHUB_TOKEN\"")
  should_contain(edit_html, "Leave blank to keep existing values")

  // Opening Edit dialog on an HTTP row renders endpoint URL, per-header Clear
  // checkboxes, and blank headers textarea (no secret values), escaping hostile
  // text in URL.
  let http_edit_open =
    base
    |> step(
      ui.Settings(ui_settings.McpEditToggled(
        "remote_http",
        mcp_registry.HttpTransport,
      )),
    )
  let http_edit_html = view_string(http_edit_open)
  should_contain(http_edit_html, "id=\"edit-mcp-remote_http-editor\"")
  should_contain(http_edit_html, "id=\"edit-mcp-remote_http-transport\"")
  should_contain(http_edit_html, "id=\"edit-mcp-remote_http-url\"")
  should_contain(http_edit_html, "id=\"edit-mcp-remote_http-headers\"")
  should_contain(http_edit_html, "name=\"clear_header:Authorization\"")
  should_contain(http_edit_html, "name=\"clear_header:X-Api-Key\"")
  should_contain(http_edit_html, "Leave blank to keep existing values")
  should_not_contain(http_edit_html, "id=\"edit-mcp-remote_http-command\"")
  should_not_contain(http_edit_html, "<script>x</script>")

  // Switching transport on Edit from HTTP to Stdio renders stdio fields and
  // warns that saved HTTP headers will be cleared.
  let switched_edit_html =
    http_edit_open
    |> step(
      ui.Settings(ui_settings.McpEditTransportChanged(
        mcp_registry.StdioTransport,
      )),
    )
    |> view_string
  should_contain(switched_edit_html, "id=\"edit-mcp-remote_http-command\"")
  should_not_contain(switched_edit_html, "id=\"edit-mcp-remote_http-url\"")
  should_contain(
    switched_edit_html,
    "Switching to Stdio clears any saved HTTP headers.",
  )

  // Arming Delete shows two-step confirmation strip.
  let del_html =
    base
    |> step(ui.Settings(ui_settings.McpDeleteArmed("github")))
    |> view_string
  should_contain(del_html, "Delete MCP server &quot;github&quot;?")

  // Successful MCP mutation resets cached bot tool catalog and emits McpChanged.
  let with_cached_tools =
    ui_settings.State(
      ..base.settings,
      bot_tools: ui_settings.ToolCatalogOk(bot_registry.ToolCatalog(tools: [])),
    )
  let #(after_toggle, _eff, signals) =
    ui_settings.update(
      with_cached_tools,
      ui_settings.McpToggled("github", False, Ok(github)),
      test_admin_principal(),
      store_mock.seam(store_mock.start()),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      1000,
    )
  after_toggle.bot_tools |> should.equal(ui_settings.ToolCatalogIdle)
  should.be_true(list.contains(signals, ui_settings.McpChanged))

  // Load failure renders failed-settled retry row.
  let load_failed_html =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.McpTab)))
    |> step(ui.McpFailed(2, "MCP registry is unavailable"))
    |> view_string
  should_contain(load_failed_html, "MCP servers could not be loaded.")
  should_contain(load_failed_html, "id=\"retry-mcp-load\"")
}

/// Settings → MCP HTTP form parsing, masked header keep/clear, inline
/// validation errors, and dialog reset on save.
pub fn settings_mcp_http_form_parsing_and_validation_test() {
  // Add HTTP server form parsing.
  let add_ok =
    ui_settings.parse_mcp_add_form(
      [
        #("name", "docs"),
        #("enabled", "on"),
        #("transport", "http"),
        #("url", "https://mcp.example.com/mcp"),
        #("headers", "Authorization: Bearer tok_123\r\nX-Org: acme\n\n"),
        #("timeout_ms", "15000"),
      ],
      mcp_registry.StdioTransport,
    )
  add_ok
  |> should.equal(
    Ok(mcp_registry.AddParams(
      name: "docs",
      enabled: True,
      transport: mcp_registry.AddHttp(
        url: "https://mcp.example.com/mcp",
        headers: dict.from_list([
          #("Authorization", "Bearer tok_123"),
          #("X-Org", "acme"),
        ]),
        auth_mode: mcp_registry.StaticHeaders,
        oauth: None,
      ),
      timeout_ms: Some(15_000),
    )),
  )

  // Malformed header lines, empty header names, and case-insensitive duplicates
  // fail cleanly before reaching the registry.
  let assert Error(err_missing_colon) =
    ui_settings.parse_header_lines("Authorization Bearer tok")
  should_contain(err_missing_colon, "Name: Value")

  let assert Error(err_empty_name) = ui_settings.parse_header_lines(" : val")
  should_contain(err_empty_name, "must not be empty")

  let assert Error(err_dup) =
    ui_settings.parse_header_lines("Authorization: a\nauthorization: b")
  should_contain(err_dup, "duplicate HTTP header name")

  // Edit HTTP server form parsing: keep existing headers (blank textarea, no
  // clear checkboxes) vs clearing one header and updating another.
  let edit_keep =
    ui_settings.parse_mcp_edit_form(
      [
        #("enabled", "on"),
        #("transport", "http"),
        #("url", "https://mcp.example.com/v2"),
        #("headers", ""),
        #("timeout_ms", ""),
      ],
      mcp_registry.HttpTransport,
      mcp_registry.HttpTransport,
      [],
      ["Authorization", "X-Api-Key"],
      mcp_registry.StaticHeaders,
    )
  edit_keep
  |> should.equal(
    Ok(mcp_registry.UpdateParams(
      enabled: True,
      transport: mcp_registry.UpdateHttp(
        url: "https://mcp.example.com/v2",
        header_updates: dict.new(),
        clear_headers: [],
        auth_mode: mcp_registry.StaticHeaders,
        oauth: None,
      ),
      timeout_ms: None,
      expected_transport: Some(mcp_registry.HttpTransport),
    )),
  )

  // Routine edit of an OAuth-mode server preserves auth_mode: OAuth so
  // mcp_server_oauth credentials are never silently wiped.
  let edit_oauth_keep =
    ui_settings.parse_mcp_edit_form(
      [
        #("enabled", "on"),
        #("transport", "http"),
        #("url", "https://ha.example.com/api/mcp/assist"),
        #("headers", ""),
        #("timeout_ms", "25000"),
      ],
      mcp_registry.HttpTransport,
      mcp_registry.HttpTransport,
      [],
      [],
      mcp_registry.OAuth,
    )
  edit_oauth_keep
  |> should.equal(
    Ok(mcp_registry.UpdateParams(
      enabled: True,
      transport: mcp_registry.UpdateHttp(
        url: "https://ha.example.com/api/mcp/assist",
        header_updates: dict.new(),
        clear_headers: [],
        auth_mode: mcp_registry.OAuth,
        oauth: None,
      ),
      timeout_ms: Some(25_000),
      expected_transport: Some(mcp_registry.HttpTransport),
    )),
  )

  let edit_clear_and_update =
    ui_settings.parse_mcp_edit_form(
      [
        #("enabled", "on"),
        #("transport", "http"),
        #("url", "https://mcp.example.com/v2"),
        #("clear_header:X-Api-Key", "on"),
        #("headers", "Authorization: Bearer rotated"),
        #("timeout_ms", "20000"),
      ],
      mcp_registry.HttpTransport,
      mcp_registry.HttpTransport,
      [],
      ["Authorization", "X-Api-Key"],
      mcp_registry.StaticHeaders,
    )
  edit_clear_and_update
  |> should.equal(
    Ok(mcp_registry.UpdateParams(
      enabled: True,
      transport: mcp_registry.UpdateHttp(
        url: "https://mcp.example.com/v2",
        header_updates: dict.from_list([#("Authorization", "Bearer rotated")]),
        clear_headers: ["X-Api-Key"],
        auth_mode: mcp_registry.StaticHeaders,
        oauth: None,
      ),
      timeout_ms: Some(20_000),
      expected_transport: Some(mcp_registry.HttpTransport),
    )),
  )

  // Switching transport on Edit preserves expected_transport = Some(stored).
  let edit_switch =
    ui_settings.parse_mcp_edit_form(
      [
        #("enabled", "on"),
        #("transport", "stdio"),
        #("command", "npx"),
        #("args", "-y\nsrv"),
        #("env", ""),
        #("timeout_ms", ""),
      ],
      mcp_registry.HttpTransport,
      mcp_registry.StdioTransport,
      [],
      ["Authorization"],
      mcp_registry.StaticHeaders,
    )
  edit_switch
  |> should.equal(
    Ok(mcp_registry.UpdateParams(
      enabled: True,
      transport: mcp_registry.UpdateStdio(
        command: "npx",
        args: ["-y", "srv"],
        env_updates: dict.new(),
        clear_env: [],
      ),
      timeout_ms: None,
      expected_transport: Some(mcp_registry.HttpTransport),
    )),
  )

  // Inline validation errors keep the Add/Edit dialogs open, preserve the
  // selected transport, and escape hostile error text.
  let remote_http =
    mcp_registry.McpServerInfo(
      name: "remote_http",
      enabled: True,
      status: mcp_registry.Running,
      transport: mcp_registry.HttpInfo(
        url: "https://mcp.example.com/v1",
        configured_header_names: ["Authorization"],
        auth_mode: mcp_registry.StaticHeaders,
        oauth: None,
      ),
      timeout_ms: None,
      tools: [],
    )
  let base =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.McpTab)))
    |> step(ui.McpLoaded(2, [remote_http]))

  let add_err_model =
    base
    |> step(ui.Settings(ui_settings.McpAddToggled))
    |> step(
      ui.Settings(ui_settings.McpAddTransportChanged(mcp_registry.HttpTransport)),
    )
    |> step(
      ui.Settings(
        ui_settings.McpAddSubmitted(Error("bad url <script>err</script>")),
      ),
    )
  add_err_model.settings.mcp_open |> should.equal(True)
  add_err_model.settings.mcp_add_transport
  |> should.equal(mcp_registry.HttpTransport)
  let add_err_html = view_string(add_err_model)
  should_contain(add_err_html, "id=\"add-mcp-url-err\"")
  should_contain(add_err_html, "aria-invalid=\"true\"")
  should_contain(add_err_html, "bad url &lt;script&gt;err&lt;/script&gt;")
  should_not_contain(add_err_html, "<script>err</script>")

  // Successful Add closes dialog and resets transport back to StdioTransport.
  let #(after_add, _eff, add_signals) =
    ui_settings.update(
      add_err_model.settings,
      ui_settings.McpAdded(Ok(remote_http)),
      test_admin_principal(),
      store_mock.seam(store_mock.start()),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      1000,
    )
  after_add.mcp_open |> should.equal(False)
  after_add.mcp_add_transport |> should.equal(mcp_registry.StdioTransport)
  after_add.add_mcp_form_gen |> should.equal(1)
  should.be_true(list.contains(add_signals, ui_settings.McpChanged))

  // Inline validation error on Edit keeps dialog open and renders #edit-mcp-...-error.
  let edit_err_model =
    base
    |> step(
      ui.Settings(ui_settings.McpEditToggled(
        "remote_http",
        mcp_registry.HttpTransport,
      )),
    )
    |> step(
      ui.Settings(ui_settings.McpEditSubmitted(
        "remote_http",
        Error("reserved header: host"),
      )),
    )
  edit_err_model.settings.mcp_edit |> should.equal(Some("remote_http"))
  edit_err_model.settings.mcp_edit_stored_transport
  |> should.equal(Some(mcp_registry.HttpTransport))
  // A background McpLoaded refresh switching the server's transport must NOT
  // overwrite the captured mcp_edit_stored_transport while Edit is open.
  let refreshed_as_stdio =
    edit_err_model
    |> step(
      ui.McpLoaded(2, [
        mcp_registry.McpServerInfo(
          ..remote_http,
          transport: mcp_registry.StdioInfo(
            command: "npx",
            args: [],
            configured_env_keys: [],
          ),
        ),
      ]),
    )
  refreshed_as_stdio.settings.mcp_edit_stored_transport
  |> should.equal(Some(mcp_registry.HttpTransport))
  let edit_err_html = view_string(edit_err_model)
  should_contain(edit_err_html, "id=\"edit-mcp-remote_http-headers-err\"")
  should_contain(edit_err_html, "aria-invalid=\"true\"")
  should_contain(edit_err_html, "reserved header: host")

  // Successful Edit closes dialog and resets mcp_edit_transport.
  let #(after_edit, _eff, edit_signals) =
    ui_settings.update(
      ui_settings.State(
        ..edit_err_model.settings,
        mcp_edit_transport: Some(mcp_registry.StdioTransport),
      ),
      ui_settings.McpUpdated("remote_http", Ok(remote_http)),
      test_admin_principal(),
      store_mock.seam(store_mock.start()),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      1000,
    )
  after_edit.mcp_edit |> should.equal(None)
  after_edit.mcp_edit_transport |> should.equal(None)
  after_edit.mcp_edit_stored_transport |> should.equal(None)
  after_edit.edit_mcp_gen |> should.equal(1)
  should.be_true(list.contains(edit_signals, ui_settings.McpChanged))
}

/// Settings → MCP OAuth 2.1 UI (docs/plans/mcp-oauth.md, Phase 5):
/// - Auth mode selector (Static headers vs OAuth 2.1) in Add/Edit dialogs.
/// - Collapsible Advanced section for manual Client ID, Client Secret, and
///   Scopes overrides without leaking saved secrets.
/// - NeedsAuth & connected server cards with top-level Connect/Reconnect link,
///   Disconnect button, masked expiry/client status, and hostile text escaping.
/// - Disconnect mutation flow and `/?settings=mcp` deep-link wiring.
pub fn settings_mcp_oauth_ui_flows_and_no_secret_leak_test() {
  let needs_auth_srv =
    mcp_registry.McpServerInfo(
      name: "home_assistant",
      enabled: True,
      status: mcp_registry.NeedsAuth,
      transport: mcp_registry.HttpInfo(
        url: "https://ha.example.com/api/mcp/assist",
        configured_header_names: [],
        auth_mode: mcp_registry.OAuth,
        oauth: Some(mcp_registry.OAuthInfo(
          connected: False,
          token_expires_at: None,
          client_id: None,
          has_client_secret: False,
          scopes: "",
          authorization_endpoint: None,
          token_endpoint: None,
        )),
      ),
      timeout_ms: None,
      tools: [],
    )
  let connected_srv =
    mcp_registry.McpServerInfo(
      name: "linear",
      enabled: True,
      status: mcp_registry.Running,
      transport: mcp_registry.HttpInfo(
        url: "https://mcp.linear.app/mcp",
        configured_header_names: [],
        auth_mode: mcp_registry.OAuth,
        oauth: Some(mcp_registry.OAuthInfo(
          connected: True,
          token_expires_at: Some(1_797_537_600),
          client_id: Some("cid_<script>evil</script>"),
          has_client_secret: True,
          scopes: "read write",
          authorization_endpoint: Some("https://linear.app/oauth/authorize"),
          token_endpoint: Some("https://api.linear.app/oauth/token"),
        )),
      ),
      timeout_ms: None,
      tools: [],
    )

  let base =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.McpTab)))
    |> step(ui.McpLoaded(2, [needs_auth_srv, connected_srv]))

  // Card rendering: NeedsAuth shows Connect (no Disconnect); connected shows
  // masked expiry and Reconnect link (Disconnect moved to full-screen editor
  // in F12 to keep at most 4 card actions); hostile client_id is escaped.
  let html = view_string(base)
  should_contain(html, ">oauth</span>")
  should_contain(html, "class=\"badge warn\">needs auth</span>")
  should_contain(html, "OAuth: authorization required")
  should_contain(html, "href=\"/mcp/home_assistant/oauth/start\"")
  should_contain(html, ">Connect</a>")
  should_not_contain(html, "Disconnect OAuth for MCP server home_assistant")

  should_contain(html, "OAuth: connected · ")
  should_contain(html, "<time class=\"ts\" data-epoch=\"1797537600\"")
  should_contain(html, "href=\"/mcp/linear/oauth/start\"")
  should_contain(html, ">Reconnect</a>")
  should_not_contain(html, "Disconnect OAuth for MCP server linear")
  should_not_contain(html, "<script>evil</script>")
  should_contain(html, "cid_&lt;script&gt;evil&lt;/script&gt;")

  // Add dialog: HTTP defaults to Static headers; switching to OAuth 2.1 hides
  // raw headers and renders collapsible Advanced overrides.
  let add_http =
    base
    |> step(ui.Settings(ui_settings.McpAddToggled))
    |> step(
      ui.Settings(ui_settings.McpAddTransportChanged(mcp_registry.HttpTransport)),
    )
  let add_static_html = view_string(add_http)
  should_contain(add_static_html, "id=\"add-mcp-auth-mode\"")
  should_contain(add_static_html, "id=\"add-mcp-headers\"")
  should_not_contain(add_static_html, "id=\"add-mcp-oauth-advanced\"")

  let add_oauth =
    add_http
    |> step(ui.Settings(ui_settings.McpAddAuthModeChanged(mcp_registry.OAuth)))
  let add_oauth_html = view_string(add_oauth)
  should_not_contain(add_oauth_html, "id=\"add-mcp-headers\"")
  should_contain(add_oauth_html, "id=\"add-mcp-oauth-advanced\"")
  should_contain(add_oauth_html, "id=\"add-mcp-oauth-client-id\"")
  should_contain(add_oauth_html, "id=\"add-mcp-oauth-client-secret\"")
  should_contain(add_oauth_html, "type=\"password\"")
  should_contain(add_oauth_html, "id=\"add-mcp-oauth-scopes\"")

  // Edit dialog on connected OAuth server: renders OAuth Disconnect section,
  // OAuth Advanced overrides, Clear saved client secret checkbox, and blank
  // password input (no secret leak).
  let edit_oauth =
    base
    |> step(
      ui.Settings(ui_settings.McpEditToggled(
        "linear",
        mcp_registry.HttpTransport,
      )),
    )
  let edit_oauth_html = view_string(edit_oauth)
  should_contain(edit_oauth_html, "id=\"edit-mcp-linear-auth-mode\"")
  should_contain(edit_oauth_html, "Disconnect OAuth for MCP server linear")
  should_contain(edit_oauth_html, "id=\"edit-mcp-linear-oauth-advanced\"")
  should_contain(edit_oauth_html, "Leave blank to keep or auto-discover")
  should_contain(edit_oauth_html, "name=\"clear_oauth_client_secret\"")
  should_contain(edit_oauth_html, "Leave blank to keep saved client secret")
  should_contain(edit_oauth_html, "value=\"read write\"")
  should_not_contain(edit_oauth_html, "id=\"edit-mcp-linear-headers\"")

  // Switching Edit auth mode from OAuth -> Static headers shows clear warning
  // and reveals headers textarea.
  let edit_switched_headers =
    edit_oauth
    |> step(
      ui.Settings(ui_settings.McpEditAuthModeChanged(mcp_registry.StaticHeaders)),
    )
    |> view_string
  should_contain(
    edit_switched_headers,
    "Switching to static headers clears stored OAuth tokens and credentials.",
  )
  should_contain(edit_switched_headers, "id=\"edit-mcp-linear-headers\"")
  should_not_contain(
    edit_switched_headers,
    "id=\"edit-mcp-linear-oauth-advanced\"",
  )

  // Form parsing: Add HTTP OAuth (default & manual overrides).
  ui_settings.parse_mcp_add_form(
    [
      #("name", "ha"),
      #("enabled", "on"),
      #("transport", "http"),
      #("url", "https://ha.example.com/api/mcp/assist"),
      #("auth_mode", "oauth"),
      #("oauth_client_id", "  custom-cid  "),
      #("oauth_client_secret", "  s3cr3t  "),
      #("oauth_scopes", "  assist read  "),
    ],
    mcp_registry.HttpTransport,
  )
  |> should.equal(
    Ok(mcp_registry.AddParams(
      name: "ha",
      enabled: True,
      transport: mcp_registry.AddHttp(
        url: "https://ha.example.com/api/mcp/assist",
        headers: dict.new(),
        auth_mode: mcp_registry.OAuth,
        oauth: Some(mcp_registry.OAuthConfigAdd(
          client_id: Some("custom-cid"),
          client_secret: Some("s3cr3t"),
          scopes: "assist read",
        )),
      ),
      timeout_ms: None,
    )),
  )

  // Form parsing: Edit HTTP OAuth keeping vs clearing client secret.
  ui_settings.parse_mcp_edit_form(
    [
      #("enabled", "on"),
      #("transport", "http"),
      #("url", "https://mcp.linear.app/mcp"),
      #("auth_mode", "oauth"),
      #("oauth_client_id", "cid-1"),
      #("oauth_client_secret", ""),
      #("clear_oauth_client_secret", "on"),
      #("oauth_scopes", "read"),
    ],
    mcp_registry.HttpTransport,
    mcp_registry.HttpTransport,
    [],
    [],
    mcp_registry.OAuth,
  )
  |> should.equal(
    Ok(mcp_registry.UpdateParams(
      enabled: True,
      transport: mcp_registry.UpdateHttp(
        url: "https://mcp.linear.app/mcp",
        header_updates: dict.new(),
        clear_headers: [],
        auth_mode: mcp_registry.OAuth,
        oauth: Some(mcp_registry.OAuthConfigUpdate(
          client_id: Some("cid-1"),
          client_secret: None,
          clear_client_secret: True,
          scopes: "read",
        )),
      ),
      timeout_ms: None,
      expected_transport: Some(mcp_registry.HttpTransport),
    )),
  )

  // Switching from StaticHeaders -> OAuth automatically clears saved
  // `Authorization` while preserving unrelated custom headers.
  ui_settings.parse_mcp_edit_form(
    [
      #("enabled", "on"),
      #("transport", "http"),
      #("url", "https://ha.example.com/api/mcp/assist"),
      #("auth_mode", "oauth"),
      #("oauth_client_id", ""),
      #("oauth_client_secret", ""),
      #("oauth_scopes", ""),
    ],
    mcp_registry.HttpTransport,
    mcp_registry.HttpTransport,
    [],
    ["Authorization", "X-Custom"],
    mcp_registry.StaticHeaders,
  )
  |> should.equal(
    Ok(mcp_registry.UpdateParams(
      enabled: True,
      transport: mcp_registry.UpdateHttp(
        url: "https://ha.example.com/api/mcp/assist",
        header_updates: dict.new(),
        clear_headers: ["Authorization"],
        auth_mode: mcp_registry.OAuth,
        oauth: Some(mcp_registry.OAuthConfigUpdate(
          client_id: None,
          client_secret: None,
          clear_client_secret: False,
          scopes: "",
        )),
      ),
      timeout_ms: None,
      expected_transport: Some(mcp_registry.HttpTransport),
    )),
  )

  // Disconnect flow: arms pending op and settles with status notice + McpChanged.
  let #(after_req, _req_eff, _req_sigs) =
    ui_settings.update(
      base.settings,
      ui_settings.McpOAuthDisconnectRequested("linear"),
      test_admin_principal(),
      store_mock.seam(store_mock.start()),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      1000,
    )
  after_req.pending_op
  |> should.equal(Some(ui_settings.DisconnectingMcpOAuth("linear")))

  let #(after_disc, _disc_eff, disc_sigs) =
    ui_settings.update(
      after_req,
      ui_settings.McpOAuthDisconnected(
        "linear",
        Ok(
          mcp_registry.McpServerInfo(
            ..connected_srv,
            status: mcp_registry.NeedsAuth,
          ),
        ),
      ),
      test_admin_principal(),
      store_mock.seam(store_mock.start()),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      1000,
    )
  after_disc.pending_op |> should.equal(None)
  after_disc.status_notice
  |> should.equal(Some("MCP server \"linear\" disconnected."))
  should.be_true(list.contains(disc_sigs, ui_settings.McpChanged))

  // `/?settings=mcp` deep-link: parse_tab, admin opens Settings -> MCP directly,
  // empty providers do not override it, and non-admin stays in ChatView.
  ui_settings.parse_tab("mcp") |> should.equal(Some(ui_settings.McpTab))
  ui_settings.parse_tab("MCP") |> should.equal(Some(ui_settings.McpTab))
  ui_settings.parse_tab("unknown") |> should.equal(None)

  let #(admin_deep, _eff) =
    ui.init(ui.Flags(
      principal: test_admin_principal(),
      registry: process.new_subject(),
      providers: process.new_subject(),
      bots: process.new_subject(),
      plugins: process.new_subject(),
      mcp: process.new_subject(),
      projects: process.new_subject(),
      skills: process.new_subject(),
      schedules: None,
      default_timezone: "UTC",
      models_timeout_ms: 60_000,
      thread: None,
      settings_tab: Some(ui_settings.McpTab),
      store: store_mock.seam(store_mock.start()),
      pair_base: "http://127.0.0.1:8080",
    ))
  let admin_after_empty = admin_deep |> step(ui.ProvidersLoaded([]))
  admin_after_empty.view |> should.equal(ui.SettingsView)
  admin_after_empty.settings.tab |> should.equal(ui_settings.McpTab)

  let #(member_deep, _eff) =
    ui.init(ui.Flags(
      principal: auth.Principal(
        account_id: Some("acct_m"),
        username: "member",
        role: auth.Member,
        method: auth.SessionCookie("sess_m"),
      ),
      registry: process.new_subject(),
      providers: process.new_subject(),
      bots: process.new_subject(),
      plugins: process.new_subject(),
      mcp: process.new_subject(),
      projects: process.new_subject(),
      skills: process.new_subject(),
      schedules: None,
      default_timezone: "UTC",
      models_timeout_ms: 60_000,
      thread: None,
      settings_tab: Some(ui_settings.McpTab),
      store: store_mock.seam(store_mock.start()),
      pair_base: "http://127.0.0.1:8080",
    ))
  member_deep.view |> should.equal(ui.ChatView)

  // Page shell forwards `?settings=` to the `/ws` route.
  let shell_html = page.html()
  should_contain(shell_html, "searchParams.get('settings')")
  should_contain(
    shell_html,
    "bootUrl.searchParams.set('settings', settingsParam)",
  )
}

/// Per-bot MCP server toggles in Settings → Bots:
/// - Empty MCP list shows guidance note pointing to Settings → MCP.
/// - Configured servers render as whole-server on/off switches with tool-count
///   or status badges (no per-tool checkboxes).
/// - Flipping a switch updates `bot_mcp_picked`, `dialog_dirty`, tab badge,
///   and footer summary, and escapes hostile server names.
/// - Bot cards display enabled MCP servers as `mcp: <name>` chips.
pub fn settings_bot_mcp_server_toggles_test() {
  let empty_html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "", None)]))
    |> step(ui.SettingsToggled)
    |> step(ui.McpLoaded(1, []))
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
    |> view_string
  should_contain(
    empty_html,
    "No MCP servers configured. Add servers in Settings → MCP.",
  )

  let github =
    mcp_registry.McpServerInfo(
      name: "github",
      enabled: True,
      status: mcp_registry.Running,
      transport: mcp_registry.StdioInfo(
        command: "npx",
        args: [],
        configured_env_keys: [],
      ),
      timeout_ms: None,
      tools: [
        tool_provider.ToolDef(
          name: "create_issue",
          title: None,
          description: "Create an issue",
          parameters_json: "{}",
        ),
        tool_provider.ToolDef(
          name: "list_prs",
          title: None,
          description: "List PRs",
          parameters_json: "{}",
        ),
      ],
    )
  let hostile =
    mcp_registry.McpServerInfo(
      name: "\"><b>bad</b>",
      enabled: False,
      status: mcp_registry.Disabled,
      transport: mcp_registry.StdioInfo(
        command: "/bin/false",
        args: [],
        configured_env_keys: [],
      ),
      timeout_ms: None,
      tools: [],
    )
  let bot_with_mcp =
    bot.Bot(..bot_row("b1", "Helper", "", None), mcp_servers: [
      "github",
      "removed-srv",
    ])
  let list_model =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_with_mcp]))
    |> step(ui.SettingsToggled)
    |> step(ui.McpLoaded(1, [github, hostile]))
  should_contain(view_string(list_model), ">mcp: github</span>")
  let model =
    list_model
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          None,
          [
            "github",
            "removed-srv",
          ],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
  let html = view_string(model)
  should_contain(html, ">MCP servers</legend>")
  should_contain(html, "2 tools")
  // Plural badge & summary agree for 2 servers; stale server renders
  // "not configured" so the user can uncheck it.
  should_contain(html, "default + 2 MCPs")
  should_contain(html, "default tools · 2 MCPs")
  should_contain(html, "removed-srv")
  should_contain(html, "not configured")
  // Hostile quote-bearing server name is escaped in text AND aria-label.
  should_contain(html, "&quot;&gt;&lt;b&gt;bad&lt;/b&gt;")
  should_contain(
    html,
    "aria-label=\"Enable MCP server &quot;&gt;&lt;b&gt;bad&lt;/b&gt;\"",
  )
  // MCP server options use plain checkboxes (matching built-in/plugin tools),
  // not role="switch".
  should_not_contain(
    html,
    "role=\"switch\" checked aria-label=\"Enable MCP server ",
  )
  should_not_contain(html, "role=\"switch\" aria-label=\"Enable MCP server ")
  should_not_contain(html, "\"><b>bad</b>")
  // Individual MCP tools are NOT rendered as checkboxes in the bot form
  // (they only appear in the hidden Settings → MCP tab's server summary).
  should_not_contain(html, ">github__create_issue<")

  // Toggling off updates bot_mcp_picked, switches badge/summary to singular,
  // marks dialog dirty, and survives a concurrent BotsLoaded refresh.
  let toggled =
    model |> step(ui.Settings(ui_settings.BotMcpToggled("removed-srv")))
  toggled.settings.bot_mcp_picked |> should.equal(["github"])
  toggled.settings.dialog_dirty |> should.be_true
  let toggled_html = view_string(toggled)
  should_contain(toggled_html, "default + 1 MCP")
  should_contain(toggled_html, "default tools · 1 MCP")
  let after_sync = toggled |> step(ui.BotsLoaded([bot_with_mcp]))
  after_sync.settings.bot_mcp_picked |> should.equal(["github"])

  // Empty plain tools alongside an enabled MCP server says "no built-in/plugin tools"
  // rather than "chat-only (no tools)".
  let mcp_only_bot =
    bot.Bot(..bot_row("b2", "McpOnly", "", None), tools: Some([]), mcp_servers: [
      "github",
    ])
  let mcp_only_html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([mcp_only_bot]))
    |> step(ui.SettingsToggled)
    |> step(ui.McpLoaded(1, [github]))
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b2",
          "p1",
          "smart",
          Some([]),
          ["github"],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> view_string
  should_contain(mcp_only_html, "no built-in/plugin tools")
  should_contain(
    mcp_only_html,
    "0 built-in/plugin tools selected (enabled MCP servers still apply)",
  )
  should_contain(mcp_only_html, "0 tools + 1 MCP")
  should_not_contain(mcp_only_html, "chat-only (no tools)")

  // Pending / failed MCP loads do not falsely report "No MCP servers configured"
  // or tag existing selections as "not configured".
  let loading_html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_with_mcp]))
    |> step(ui.SettingsToggled)
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          None,
          ["github"],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> view_string
  should_contain(loading_html, "Loading MCP servers…")
  should_not_contain(loading_html, "No MCP servers configured")
  should_not_contain(loading_html, "not configured")

  let failed_html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_with_mcp]))
    |> step(ui.SettingsToggled)
    |> step(ui.McpFailed(1, "MCP registry is unavailable"))
    |> step(
      ui.Settings(
        ui_settings.BotEditToggled(
          "b1",
          "p1",
          "smart",
          None,
          ["github"],
          bot.SkillsSelected,
          [],
        ),
      ),
    )
    |> view_string
  should_contain(failed_html, "MCP servers could not be loaded.")
  should_not_contain(failed_html, "No MCP servers configured")
  should_not_contain(failed_html, "not configured")
}

pub fn read_only_thread_shows_banner_disables_composer_and_resets_on_switch_test() {
  let broken = meta_summary("s-ro", "Legacy", False, [], False, 1_700_000_000)
  let healthy = meta_summary("s-ok", "Current", False, [], False, 1_700_000_001)
  let selected =
    new_model()
    |> step(ui.ThreadsLoaded([broken, healthy]))
    |> step(ui.Select("s-ro"))
  let ro_visit = selected.visit
  let model =
    selected
    |> step(ui.UserEcho("saved question", None, None))
    |> step(ui.AssistantFull("saved answer", None))
    |> step(ui.JoinReadOnly("s-ro", ro_visit, "unknown tool name: web_search"))

  let html = view_string(model)
  should_contain(html, "id=\"read-only-bar\"")
  should_contain(html, "role=\"alert\"")
  should_contain(
    html,
    "Read-only — this thread could not be started (unknown tool name: web_search).",
  )
  // Replayed history stays visible alongside the read-only notice.
  should_contain(html, "saved question")
  should_contain(html, "saved answer")
  // Composer and Send button stand down.
  should_contain(html, "Read-only — thread could not be started")
  should_contain(html, "disabled id=\"input\"")
  should_contain(html, "disabled id=\"send\"")

  // Sends and compaction are ignored while read-only.
  let after_send = step(model, ui.SendRequested("hello"))
  after_send.composer |> should.equal(model.composer)
  after_send.streaming |> should.be_false
  after_send.log |> should.equal(model.log)

  let after_compact = step(model, ui.SendRequested("/compact"))
  after_compact.compacting |> should.be_false

  let after_pane_compact = step(model, ui.PaneCompactRequested)
  after_pane_compact.compacting |> should.be_false

  // Hostile text in the failure reason renders as escaped text, never raw HTML.
  let hostile_html =
    selected
    |> step(ui.JoinReadOnly("s-ro", ro_visit, "<script>alert(1)</script>"))
    |> view_string
  should_not_contain(hostile_html, "<script>alert(1)</script>")
  should_contain(hostile_html, "&lt;script&gt;alert(1)&lt;/script&gt;")

  // Switching to a healthy thread clears read-only mode and ignores stale
  // JoinReadOnly deliveries from the previous visit.
  let switched =
    model
    |> step(ui.Select("s-ok"))
    |> step(ui.JoinReadOnly("s-ro", ro_visit, "stale failure"))
  let switched_html = view_string(switched)
  should_not_contain(switched_html, "id=\"read-only-bar\"")
  should_not_contain(switched_html, "disabled id=\"input\"")
  should_not_contain(switched_html, "disabled id=\"send\"")

  // If a refresh removes the selected read-only thread with no replacement,
  // read-only state clears so compose-new is not left locked.
  let cleared_by_refresh = step(model, ui.ThreadsLoaded([]))
  cleared_by_refresh.selected |> should.equal(None)
  cleared_by_refresh.read_only_reason |> should.equal(None)
}

// ---------------------------------------------------------------------------
// Phase 1c: Role-aware UI, Settings -> Account & Settings -> Users
// ---------------------------------------------------------------------------

fn new_model_with_role(role: auth.Role, username: String) -> ui.Model {
  let #(model, _eff) =
    ui.init(ui.Flags(
      principal: auth.Principal(
        account_id: Some("acct_" <> username),
        username: username,
        role: role,
        method: auth.SessionCookie("sess_" <> username),
      ),
      registry: process.new_subject(),
      providers: process.new_subject(),
      bots: process.new_subject(),
      plugins: process.new_subject(),
      mcp: process.new_subject(),
      projects: process.new_subject(),
      skills: process.new_subject(),
      schedules: None,
      default_timezone: "UTC",
      models_timeout_ms: 60_000,
      thread: None,
      settings_tab: None,
      store: store_mock.seam(store_mock.start()),
      pair_base: "http://127.0.0.1:8080",
    ))
  model
}

pub fn ui_readonly_role_hides_and_rejects_mutations_test() {
  let base =
    new_model_with_role(auth.ReadOnly, "viewer")
    |> step(ui.ThreadsLoaded([summary("t1", False)]))
    |> step(ui.ProvidersLoaded([]))

  // Empty provider load does NOT auto-open Settings for non-admins.
  base.view |> should.equal(ui.ChatView)

  let html = view_string(base)
  should_not_contain(html, "id=\"composer\"")
  should_not_contain(html, "id=\"new-thread\"")
  should_not_contain(html, "class=\"row-controls\"")
  should_contain(html, "id=\"readonly-role-bar\"")

  // Defense in depth: mutation messages are rejected in update.
  let after_send = step(base, ui.SendRequested("hello"))
  after_send.composer |> should.equal(base.composer)
  after_send.pending_send |> should.equal(None)

  let after_new = step(base, ui.NewThreadToggled)
  after_new.selected |> should.equal(base.selected)

  let after_mint = step(base, ui.GrantMintRequested)
  after_mint.grant_minting |> should.be_false

  // Settings opens on Account tab only.
  let settings_model = step(base, ui.SettingsToggled)
  let settings_html = view_string(settings_model)
  should_contain(settings_html, "id=\"tab-account\"")
  should_contain(settings_html, "id=\"account-username\"")
  should_contain(settings_html, "viewer")
  should_contain(settings_html, "readonly")
  should_contain(settings_html, "id=\"account-logout\"")
  should_not_contain(settings_html, "id=\"tab-bots\"")
  should_not_contain(settings_html, "id=\"tab-providers\"")
  should_not_contain(settings_html, "id=\"tab-users\"")
}

pub fn ui_member_role_chat_and_account_only_settings_test() {
  let base =
    new_model_with_role(auth.Member, "alice")
    |> step(ui.ThreadsLoaded([summary("t1", False)]))
    |> step(ui.ProvidersLoaded([]))

  // Members can compose and manage threads, and don't get auto-opened into Settings.
  base.view |> should.equal(ui.ChatView)
  let chat_html = view_string(base)
  should_contain(chat_html, "id=\"composer\"")
  should_contain(chat_html, "id=\"new-thread\"")
  should_contain(chat_html, "class=\"row-controls\"")

  // Settings shows only Account tab and ignores admin SettingsMsgs.
  let in_settings = step(base, ui.SettingsToggled)
  in_settings.settings.tab |> should.equal(ui_settings.AccountTab)
  let html = view_string(in_settings)
  should_contain(html, "id=\"tab-account\"")
  should_not_contain(html, "id=\"tab-bots\"")
  should_not_contain(html, "id=\"tab-users\"")

  let after_admin_attempt =
    in_settings
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.BotsTab)))
    |> step(ui.Settings(ui_settings.UserAddToggled))
  after_admin_attempt.settings.tab |> should.equal(ui_settings.AccountTab)
  after_admin_attempt.settings.user_add_open |> should.be_false
}

pub fn ui_admin_users_and_account_settings_test() {
  let admin_acct =
    auth.Account(
      id: "acct_test_admin",
      username: "admin",
      password_hash: "h",
      role: auth.Admin,
      disabled_at: None,
      created_at: 100,
      updated_at: 100,
    )
  let hostile_acct =
    auth.Account(
      id: "acct_xss",
      username: "<script>alert(1)</script>",
      password_hash: "h",
      role: auth.Member,
      disabled_at: None,
      created_at: 101,
      updated_at: 101,
    )

  let in_users =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.UsersTab)))
    |> step(ui.AccountsLoaded(2, [admin_acct, hostile_acct]))

  let html = view_string(in_users)
  should_contain(html, "id=\"tab-bots\"")
  should_contain(html, "id=\"tab-providers\"")
  should_contain(html, "id=\"tab-plugins\"")
  should_contain(html, "id=\"tab-mcp\"")
  should_contain(html, "id=\"tab-users\"")
  should_contain(html, "id=\"tab-account\"")
  should_contain(html, "id=\"users-list\"")
  should_not_contain(html, "<script>alert(1)</script>")
  should_contain(html, "&lt;script&gt;alert(1)&lt;/script&gt;")

  // Opening Add User form works.
  let add_open = step(in_users, ui.Settings(ui_settings.UserAddToggled))
  should_contain(view_string(add_open), "id=\"user-add-form\"")

  // Last-active-admin guard errors render inline in #users-error.
  let demote_err =
    step(
      in_users,
      ui.Settings(ui_settings.UserRoleUpdated("acct_test_admin", Ok(False))),
    )
  should_contain(
    view_string(demote_err),
    "Cannot demote the last active admin account.",
  )

  let disable_err =
    step(
      in_users,
      ui.Settings(ui_settings.UserDisableUpdated(
        "acct_test_admin",
        True,
        Ok(False),
      )),
    )
  should_contain(
    view_string(disable_err),
    "Cannot disable the last active admin account.",
  )

  let delete_err =
    step(
      in_users,
      ui.Settings(ui_settings.UserDeleted("acct_test_admin", Ok(False))),
    )
  should_contain(
    view_string(delete_err),
    "Cannot delete the last active admin account.",
  )

  // Account password change success updates notice and rotates form gen.
  let pw_ok =
    in_users
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.AccountTab)))
    |> step(ui.Settings(ui_settings.AccountPasswordChanged(Ok(Nil))))
  pw_ok.settings.account_pw_form_gen |> should.equal(1)
  should_contain(
    view_string(pw_ok),
    "Password updated. Other sessions have been signed out.",
  )
}

pub fn ui_account_and_users_api_keys_test() {
  // Member sees Account → API Keys with role options capped at member/readonly.
  let member_model =
    new_model_with_role(auth.Member, "alice")
    |> step(ui.SettingsToggled)
  let mem_html = view_string(member_model)
  should_contain(mem_html, "id=\"account-api-keys-box\"")
  should_contain(mem_html, "id=\"api-key-create-form\"")
  should_contain(mem_html, "value=\"member\"")
  should_contain(mem_html, "value=\"readonly\"")
  should_not_contain(mem_html, "value=\"admin\"")

  // Member attempting to mint an admin key is rejected inline.
  let escalated =
    step(
      member_model,
      ui.Settings(ui_settings.AccountApiKeySubmitted("ci", "admin", "")),
    )
  should_contain(
    view_string(escalated),
    "Cannot mint a key with a higher role than your account.",
  )

  // Copy-once minted banner renders the plaintext once, dismisses cleanly,
  // and clears when leaving Settings.
  let minted =
    step(
      member_model,
      ui.Settings(
        ui_settings.AccountApiKeyCreated(
          Ok(#("ci-bot", "nxk_12345678_secretvalue")),
        ),
      ),
    )
  minted.settings.api_key_form_gen |> should.equal(1)
  should_contain(view_string(minted), "id=\"api-key-minted-banner\"")
  should_contain(view_string(minted), "nxk_12345678_secretvalue")

  let dismissed =
    step(minted, ui.Settings(ui_settings.AccountApiKeyMintedDismissed))
  should_not_contain(view_string(dismissed), "nxk_12345678_secretvalue")

  let left_settings = step(minted, ui.SettingsToggled)
  left_settings.settings.api_key_minted |> should.equal(None)

  // Non-admin attempting admin UserApiKeyRevokeArmed is ignored.
  let non_admin_revoke =
    step(member_model, ui.Settings(ui_settings.UserApiKeyRevokeArmed("key_1")))
  non_admin_revoke.settings.api_key_confirm_revoke |> should.equal(None)

  // Admin sees per-user API keys in Settings → Users and can arm revoke.
  let member_acct =
    auth.Account(
      id: "acct_bob",
      username: "bob",
      password_hash: "h",
      role: auth.Member,
      disabled_at: None,
      created_at: 100,
      updated_at: 100,
    )
  let bob_key =
    auth.ApiKeyRecord(
      id: "key_bob_1",
      account_id: "acct_bob",
      name: "bob-script",
      key_prefix: "deadbeef",
      token_hash: "hash",
      role: auth.Member,
      created_at: 100,
      expires_at: None,
      last_used_at: None,
    )
  let admin_in_users =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.UsersTab)))
    |> step(ui.AccountsLoaded(2, [member_acct]))
    |> step(ui.ApiKeysLoaded(2, [bob_key]))

  let users_html = view_string(admin_in_users)
  should_contain(users_html, "bob-script")
  should_contain(users_html, "nxk_deadbeef…")

  let armed =
    step(
      admin_in_users,
      ui.Settings(ui_settings.UserApiKeyRevokeArmed("key_bob_1")),
    )
  let armed_html = view_string(armed)
  should_contain(
    armed_html,
    "Revoke API key &quot;bob-script&quot;? Scripts using it will lose access immediately.",
  )
  should_contain(armed_html, "data-confirm-cancel")
}

/// Settings shell remediation (nexus-5gxk):
/// - F7 / F5: all 6 Settings tabs (Bots, Providers, Plugins, MCP, Users,
///   Account) standardize on `<header class="settings-sec-head">` with
///   `<h2>` + `<p class="settings-sec-sub">` (no h1 -> h3 skip on Plugins
///   or MCP, no sidebar `.section-head` bleed inside `#settings-page`), and
///   all section Add buttons share `.settings-add-btn` + disclosure state.
/// - F8 part 1: outer viewport scroll lives on `#layout.settings-mode`, not
///   the centered `.settings-page` container.
/// - F2 (P0): mobile `@media (max-width: 900px)` `.settings-nav` scrolls
///   horizontally with non-shrinking `white-space: nowrap` tabs.
/// - F9 (P2): `.discard-confirm` uses `var(--pico-border-radius)` and
///   `var(--nexus-status-warn)` with no undefined `--radius` / `--pico-warning`
///   / `#ffc94d`.
pub fn settings_shell_remediation_headers_scroll_mobile_nav_and_tokens_test() {
  let model =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)

  // Render `ui_settings.view` directly so assertions are strictly scoped to
  // `#settings-page` (excluding the sidebar's `.section-head` and any
  // top-level shell dialogs).
  let settings_html =
    ui_settings.view(
      model.settings,
      model.principal,
      model.provider_list,
      model.bot_list,
      model.project_list,
      model.skill_list,
      model.plugin_list,
      model.mcp_list,
      model.account_list,
      model.api_key_list,
      model.providers_seen,
      model.bots_seen,
      model.projects_seen,
      model.skills_seen,
      model.plugins_seen,
      model.mcp_seen,
      model.accounts_seen,
      model.api_keys_seen,
      model.settings_error,
    )
    |> element.to_string
  should_not_contain(settings_html, "class=\"section-head\"")

  // All 6 tabs use `<header class="settings-sec-head">` with `<h2>` and
  // `<p class="settings-sec-sub">` (no `<h3>Plugins</h3>` or
  // `<h3>MCP Servers</h3>` heading skip).
  should_not_contain(settings_html, "<h3>Plugins</h3>")
  should_not_contain(settings_html, "<h3>MCP Servers</h3>")
  list.each(
    ["Bots", "Providers", "Plugins", "MCP Servers", "Users", "Account"],
    fn(title) {
      should_contain(
        settings_html,
        "<header class=\"settings-sec-head\"><div><h2>"
          <> title
          <> "</h2><p class=\"settings-sec-sub\">",
      )
    },
  )

  // All 4 Add buttons share `.settings-add-btn` and navigate to full-screen
  // editors (no misleading `aria-expanded="false"`).
  should_contain(
    settings_html,
    "class=\"settings-add-btn\" id=\"add-mcp-btn\" type=\"button\">Add MCP server</button>",
  )
  should_contain(
    settings_html,
    "class=\"settings-add-btn\" id=\"user-add-toggle\" type=\"button\">Add user</button>",
  )

  // Opening the MCP and Users editors replaces each section's list view with
  // the shared full-screen inline editor shell (`settings_editor_shell`).
  let mcp_open_html =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.McpTab)))
    |> step(ui.Settings(ui_settings.McpAddToggled))
    |> view_string
  should_contain(mcp_open_html, "id=\"add-mcp-editor\"")
  should_contain(mcp_open_html, "Back to MCP")

  let user_open_html =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.UsersTab)))
    |> step(ui.Settings(ui_settings.UserAddToggled))
    |> view_string
  should_contain(user_open_html, "id=\"add-user-editor\"")
  should_contain(user_open_html, "Back to Users")

  // Page CSS contracts: outer scroll, mobile nav overflow, shared Add
  // button class, and `.discard-confirm` tokens.
  let sheet = page.html()
  should_contain(
    sheet,
    "#layout.settings-mode { display: block; overflow-y: auto; }",
  )
  should_not_contain(sheet, ".settings-page { overflow-y: auto;")
  should_contain(
    sheet,
    ".settings-sec-head > div { flex: 1 1 14rem; min-width: 0; }",
  )
  should_contain(
    sheet,
    "#app .settings-add-btn { font-size: var(--nexus-text-sm); padding: .28rem .7rem; flex-shrink: 0; }",
  )
  should_contain(sheet, "#app .settings-add-btn.on {")
  should_not_contain(sheet, "#app #add-provider, #app #add-bot")

  let assert Ok(#(_, mobile_sheet)) =
    string.split_once(sheet, "@media (max-width: 900px) {")
  should_contain(mobile_sheet, "flex-wrap: wrap;")
  should_not_contain(mobile_sheet, "scrollbar-width: none;")
  should_not_contain(
    mobile_sheet,
    ".settings-nav::-webkit-scrollbar { display: none; }",
  )
  should_contain(mobile_sheet, ".settings-nav-group { display: none; }")
  should_contain(
    mobile_sheet,
    "#app .settings-tab { flex: 1 0 auto; white-space: nowrap; justify-content: center;\n    text-align: center; border-radius: 7px; }",
  )

  should_contain(
    sheet,
    "border: 1px solid color-mix(in srgb, var(--nexus-status-warn) 45%, transparent);",
  )
  should_contain(sheet, "border-radius: var(--pico-border-radius);")
  should_contain(
    sheet,
    "background: color-mix(in srgb, var(--nexus-status-warn) 10%, transparent);",
  )
  should_not_contain(sheet, "var(--radius)")
  should_not_contain(sheet, "--pico-warning")
  should_not_contain(sheet, "#ffc94d")
}

/// Phase 1 Track 2 Settings critique remediation (`F3`, `F4`, `F6`, `F10`,
/// `F11`): MCP delete/confirm classes + safe autofocus, one-time API key Copy
/// button, two-step confirms for MCP OAuth disconnect / User disable / Account
/// sign-out-others + `is_self` lock-out guards, Account/Users loading &
/// load-failed parity + shared `.retry-load-btn` coarse-pointer target + submit
/// busy states, and Users inline Reset Password / Add User escape & dirty guard.
pub fn settings_phase1_track2_list_account_safety_and_parity_test() {
  // --- F3 & F6 (MCP): delete & OAuth disconnect confirm strips ---
  let oauth_srv =
    mcp_registry.McpServerInfo(
      name: "linear",
      transport: mcp_registry.HttpInfo(
        url: "https://mcp.linear.app/mcp",
        configured_header_names: [],
        auth_mode: mcp_registry.OAuth,
        oauth: Some(mcp_registry.OAuthInfo(
          connected: True,
          client_id: Some("cid_1"),
          scopes: "read",
          token_expires_at: None,
          has_client_secret: False,
          authorization_endpoint: None,
          token_endpoint: None,
        )),
      ),
      enabled: True,
      timeout_ms: None,
      status: mcp_registry.Running,
      tools: [],
    )
  let mcp_base =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.McpTab)))
    |> step(ui.McpLoaded(2, [oauth_srv]))

  let mcp_idle_html = view_string(mcp_base)
  should_not_contain(mcp_idle_html, "danger-btn")
  should_not_contain(mcp_idle_html, "confirm-strip")
  should_not_contain(mcp_idle_html, "confirm-actions")
  should_contain(
    mcp_idle_html,
    "aria-label=\"Delete MCP server linear\" class=\"ctl danger-quiet\"",
  )

  // Arming MCP delete reveals `.confirm-delete` with `role="status"`,
  // `aria-live="polite"`, `.danger` confirm, and `keep_button` (`data-confirm-cancel`).
  let mcp_del_armed =
    step(mcp_base, ui.Settings(ui_settings.McpDeleteArmed("linear")))
  let mcp_del_html = view_string(mcp_del_armed)
  should_contain(
    mcp_del_html,
    "<div aria-live=\"polite\" class=\"confirm-delete\" role=\"status\"><span>Delete MCP server &quot;linear&quot;?</span>",
  )
  should_contain(
    mcp_del_html,
    "aria-label=\"Delete MCP server linear\" class=\"danger\" type=\"button\">Delete</button>",
  )
  should_contain(
    mcp_del_html,
    "aria-label=\"Keep linear\" data-confirm-cancel type=\"button\">Keep</button>",
  )

  // Arming MCP OAuth disconnect inside the full-screen MCP editor reveals its
  // `.confirm-delete` strip instead of disconnecting in one click, keeps the
  // editor open, and Cancel disarms cleanly.
  let mcp_edit_open =
    step(
      mcp_base,
      ui.Settings(ui_settings.McpEditToggled(
        "linear",
        mcp_registry.HttpTransport,
      )),
    )
  let mcp_disc_armed =
    step(
      mcp_edit_open,
      ui.Settings(ui_settings.McpOAuthDisconnectArmed("linear")),
    )
  mcp_disc_armed.settings.pending_op |> should.equal(None)
  mcp_disc_armed.settings.mcp_edit |> should.equal(Some("linear"))
  mcp_disc_armed.settings.mcp_oauth_confirm_disconnect
  |> should.equal(Some("linear"))
  let mcp_disc_html = view_string(mcp_disc_armed)
  should_contain(
    mcp_disc_html,
    "Disconnect OAuth tokens for &quot;linear&quot;?",
  )
  should_contain(
    mcp_disc_html,
    "aria-label=\"Keep linear OAuth connection\" data-confirm-cancel type=\"button\">Keep</button>",
  )
  let mcp_disc_cancelled =
    step(mcp_disc_armed, ui.Settings(ui_settings.McpOAuthDisconnectCancelled))
  mcp_disc_cancelled.settings.mcp_oauth_confirm_disconnect
  |> should.equal(None)
  mcp_disc_cancelled.settings.mcp_edit |> should.equal(Some("linear"))

  // --- F4: Copy button on one-time API key banner + delegated JS ---
  let minted =
    new_model_with_role(auth.Member, "alice")
    |> step(ui.SettingsToggled)
    |> step(
      ui.Settings(
        ui_settings.AccountApiKeyCreated(Ok(#("deploy", "nxk_99999999_token"))),
      ),
    )
  let minted_html = view_string(minted)
  should_contain(
    minted_html,
    "aria-label=\"Copy API key\" class=\"ctl\" data-api-key-copy=\"true\" id=\"api-key-minted-copy\" type=\"button\">Copy</button>",
  )

  let sheet = page.html()
  should_contain(sheet, "el.closest('[data-api-key-copy]')")
  should_contain(sheet, "row.querySelector('#api-key-minted-value')")
  should_contain(sheet, "#app .retry-load-btn")

  // --- F6 (Account): Sign out other sessions two-step confirmation ---
  let member_acct =
    new_model_with_role(auth.Member, "alice")
    |> step(ui.SettingsToggled)
  let sign_out_armed =
    step(member_acct, ui.Settings(ui_settings.AccountSignOutOthersArmed))
  sign_out_armed.settings.account_confirm_sign_out_others |> should.be_true
  sign_out_armed.settings.pending_op |> should.equal(None)
  let sign_out_html = view_string(sign_out_armed)
  should_contain(
    sign_out_html,
    "<div aria-live=\"polite\" class=\"confirm-delete\" id=\"account-sign-out-others-confirm\" role=\"status\">",
  )
  should_contain(
    sign_out_html,
    "aria-label=\"Keep other sessions\" data-confirm-cancel type=\"button\">Keep</button>",
  )
  let sign_out_cancelled =
    step(sign_out_armed, ui.Settings(ui_settings.AccountSignOutOthersCancelled))
  sign_out_cancelled.settings.account_confirm_sign_out_others |> should.be_false

  // Watchdog recovery for non-admin Account operations: confirming sign-out
  // arms PendingOp(SigningOutOtherSessions) and PendingOpTimedOut releases it.
  let sign_out_in_flight =
    step(sign_out_armed, ui.Settings(ui_settings.AccountSignOutOthersClicked))
  sign_out_in_flight.settings.pending_op
  |> should.equal(Some(ui_settings.SigningOutOtherSessions))
  let sign_out_timed_out =
    step(
      sign_out_in_flight,
      ui.Settings(ui_settings.PendingOpTimedOut(
        sign_out_in_flight.settings.pending_op_gen,
      )),
    )
  sign_out_timed_out.settings.pending_op |> should.equal(None)
  sign_out_timed_out.settings.account_confirm_sign_out_others
  |> should.be_false

  // Non-admin Settled wrapper still blocks admin replies.
  let smuggled =
    step(
      member_acct,
      ui.Settings(ui_settings.Settled(
        member_acct.settings.pending_op_gen,
        ui_settings.UserAddToggled,
      )),
    )
  smuggled.settings.user_add_open |> should.be_false

  // --- F6 (Users): User Disable two-step confirmation + is_self guards ---
  let self_acct =
    auth.Account(
      id: "acct_test_admin",
      username: "admin",
      password_hash: "h",
      role: auth.Admin,
      disabled_at: None,
      created_at: 100,
      updated_at: 100,
    )
  let other_acct =
    auth.Account(
      id: "acct_bob",
      username: "bob",
      password_hash: "h",
      role: auth.Member,
      disabled_at: None,
      created_at: 101,
      updated_at: 101,
    )
  let users_base =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.UsersTab)))
    |> step(ui.AccountsLoaded(2, [self_acct, other_acct]))

  let users_html = view_string(users_base)
  should_contain(users_html, "title=\"You cannot change your own role\"")
  should_contain(users_html, "title=\"You cannot disable your own account\"")
  should_contain(users_html, "title=\"You cannot delete your own account\"")

  // Self-disable and self-delete arming are refused in update as well.
  let self_guarded =
    users_base
    |> step(ui.Settings(ui_settings.UserDisableArmed("acct_test_admin")))
    |> step(ui.Settings(ui_settings.UserDeleteArmed("acct_test_admin")))
  self_guarded.settings.user_confirm_disable |> should.equal(None)
  self_guarded.settings.user_confirm_delete |> should.equal(None)

  // Non-self disable arms inline `.confirm-delete` with `keep_button`.
  let bob_disable_armed =
    step(users_base, ui.Settings(ui_settings.UserDisableArmed("acct_bob")))
  bob_disable_armed.settings.user_confirm_disable
  |> should.equal(Some("acct_bob"))
  let bob_disable_html = view_string(bob_disable_armed)
  should_contain(
    bob_disable_html,
    "Disable bob? Active sessions will be revoked immediately.",
  )
  should_contain(
    bob_disable_html,
    "aria-label=\"Keep bob\" data-confirm-cancel type=\"button\">Keep</button>",
  )
  let bob_disable_cancelled =
    step(bob_disable_armed, ui.Settings(ui_settings.UserDisableCancelled))
  bob_disable_cancelled.settings.user_confirm_disable |> should.equal(None)

  // --- F10: Account & Users loading_line, load_failed_row, retry-load-btn, busy ---
  let loading_users_html =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.UsersTab)))
    |> view_string
  should_contain(
    loading_users_html,
    "<p class=\"muted\" role=\"status\">Loading…</p>",
  )

  let failed_users_html =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.UsersTab)))
    |> step(ui.AccountsFailed(2, "db down"))
    |> view_string
  should_contain(failed_users_html, "class=\"settings-empty-row\"")
  should_contain(
    failed_users_html,
    "class=\"open-settings-btn retry-load-btn\" id=\"retry-accounts-load\" type=\"button\">Retry</button>",
  )
  should_not_contain(failed_users_html, "class=\"empty-state\"")

  let failed_keys_html =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.AccountTab)))
    |> step(ui.ApiKeysFailed(2, "db down"))
    |> view_string
  should_contain(
    failed_keys_html,
    "class=\"open-settings-btn retry-load-btn\" id=\"retry-api-keys-load\" type=\"button\">Retry</button>",
  )
  should_not_contain(failed_keys_html, "class=\"empty-state\"")

  // Busy states on Account Update password, Users Create user, and Users Save
  // password — all routed through PendingOp + watchdog timeout recovery.
  let acct_pw_busy =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.AccountTab)))
    |> step(
      ui.Settings(ui_settings.AccountPasswordSubmitted(
        "oldpassword1",
        "newpassword1",
        "newpassword1",
      )),
    )
  acct_pw_busy.settings.pending_op
  |> should.equal(Some(ui_settings.ChangingAccountPassword))
  should_contain(
    view_string(acct_pw_busy),
    "aria-busy=\"true\" disabled id=\"account-pw-submit\" type=\"submit\">Saving…</button>",
  )
  let acct_pw_timed_out =
    step(
      acct_pw_busy,
      ui.Settings(ui_settings.PendingOpTimedOut(
        acct_pw_busy.settings.pending_op_gen,
      )),
    )
  acct_pw_timed_out.settings.pending_op |> should.equal(None)
  should_contain(
    view_string(acct_pw_timed_out),
    "Password change operation timed out — please retry.",
  )

  let user_add_busy =
    users_base
    |> step(ui.Settings(ui_settings.UserAddToggled))
    |> step(
      ui.Settings(ui_settings.UserAddSubmitted(
        "carol",
        "member",
        "secretpassword1",
      )),
    )
  user_add_busy.settings.pending_op
  |> should.equal(Some(ui_settings.AddingUser))
  should_contain(
    view_string(user_add_busy),
    "aria-busy=\"true\" disabled id=\"user-add-submit\" type=\"submit\">Saving…</button>",
  )
  let user_add_timed_out =
    step(
      user_add_busy,
      ui.Settings(ui_settings.PendingOpTimedOut(
        user_add_busy.settings.pending_op_gen,
      )),
    )
  user_add_timed_out.settings.pending_op |> should.equal(None)
  should_contain(
    view_string(user_add_timed_out),
    "Could not create user: operation timed out — please retry",
  )

  // --- F11: user-reset-pw-form label + Cancel, user-add-form Cancel + dirty guard ---
  let reset_open =
    step(users_base, ui.Settings(ui_settings.UserResetPwToggled("acct_bob")))
  let reset_html = view_string(reset_open)
  should_contain(reset_html, "aria-label=\"New password for bob\"")
  should_contain(
    reset_html,
    "aria-label=\"Cancel password reset for bob\" class=\"ctl\" type=\"button\">Cancel</button>",
  )

  let reset_busy =
    step(
      reset_open,
      ui.Settings(ui_settings.UserResetPwSubmitted("acct_bob", "newpassword123")),
    )
  reset_busy.settings.pending_op
  |> should.equal(Some(ui_settings.ResettingUserPassword("acct_bob")))
  should_contain(
    view_string(reset_busy),
    "aria-busy=\"true\" class=\"ctl\" disabled type=\"submit\">Saving…</button>",
  )
  let reset_timed_out =
    step(
      reset_busy,
      ui.Settings(ui_settings.PendingOpTimedOut(
        reset_busy.settings.pending_op_gen,
      )),
    )
  reset_timed_out.settings.pending_op |> should.equal(None)
  should_contain(
    view_string(reset_timed_out),
    "Could not reset password: operation timed out — please retry",
  )

  let reset_cancelled =
    step(reset_open, ui.Settings(ui_settings.UserResetPwCancelled))
  reset_cancelled.settings.user_reset_pw_for |> should.equal(None)

  // user-add-form Cancel closes cleanly; dirty close/tab-switch arms discard confirm.
  let add_open = step(users_base, ui.Settings(ui_settings.UserAddToggled))
  should_contain(
    view_string(add_open),
    "id=\"user-add-cancel\" type=\"button\">Cancel</button>",
  )
  let add_cancelled = step(add_open, ui.Settings(ui_settings.UserAddCancelled))
  add_cancelled.settings.user_add_open |> should.be_false

  let add_dirty = step(add_open, ui.Settings(ui_settings.DialogTouched))
  let add_guarded_close =
    step(add_dirty, ui.Settings(ui_settings.UserAddToggled))
  add_guarded_close.settings.user_add_open |> should.be_true
  should_contain(view_string(add_guarded_close), "Discard changes?")

  let add_kept =
    step(add_guarded_close, ui.Settings(ui_settings.DiscardCancelled))
  add_kept.settings.user_add_open |> should.be_true
  add_kept.settings.discard_pending |> should.equal(None)

  let add_guarded_tab =
    step(add_kept, ui.Settings(ui_settings.TabSelected(ui_settings.AccountTab)))
  add_guarded_tab.settings.tab |> should.equal(ui_settings.UsersTab)
  should_contain(view_string(add_guarded_tab), "Discard changes?")

  let add_discarded_tab =
    step(add_guarded_tab, ui.Settings(ui_settings.DiscardConfirmed))
  add_discarded_tab.settings.tab |> should.equal(ui_settings.AccountTab)
  add_discarded_tab.settings.user_add_open |> should.be_false
}

/// Phase 2 Settings full-screen inline editors (`F1`, `F5`, `F11`, `F16`):
/// - All 5 editors (Bots, Providers, Plugins, MCP, Users Add) render via the
///   shared `settings_editor_shell` with zero `<dialog>` elements, a Back
///   button, `<h2>` title, `data-editor-autofocus`, `.form-grid-2` pairing,
///   and a sticky `.settings-editor-foot` with monospace summary + Cancel/Save;
/// - Bot `system_prompt` uses `rows="6"` and `.bot-system-prompt`;
/// - Plugins, MCP, and Users Add render per-field `aria-invalid="true"` +
///   `field_error` on validation failure.
pub fn settings_phase2_fullscreen_editors_shell_grids_and_validation_test() {
  let sx =
    sample_plugin_info(
      "searxng",
      "SearxNG",
      "Web search",
      True,
      plugin_registry.Running,
      dict.new(),
      [],
    )
  let mcp_srv =
    mcp_registry.McpServerInfo(
      name: "docs",
      enabled: True,
      status: mcp_registry.Running,
      transport: mcp_registry.HttpInfo(
        url: "https://mcp.example.com/mcp",
        configured_header_names: ["Authorization"],
        auth_mode: mcp_registry.StaticHeaders,
        oauth: None,
      ),
      timeout_ms: Some(15_000),
      tools: [],
    )
  let base =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.BotsLoaded([bot_row("b1", "Helper", "daily", None)]))
    |> step(ui.PluginsLoaded(0, [sx]))
    |> step(ui.McpLoaded(0, [mcp_srv]))
    |> step(ui.SettingsToggled)

  // 1. Bots Add & Edit: full-screen shell, 2-col grids, rows=6 prompt, no <dialog>.
  let bot_add_html =
    base
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
    |> view_string
  should_contain(bot_add_html, "id=\"add-bot-editor\"")
  should_contain(bot_add_html, "data-settings-editor=\"true\"")
  should_contain(bot_add_html, "data-editor-back=\"true\"")
  should_contain(bot_add_html, "Back to Bots")
  should_contain(bot_add_html, "class=\"form-grid-2\"")
  should_contain(bot_add_html, "class=\"bot-system-prompt\"")
  should_contain(bot_add_html, "rows=\"6\"")
  should_contain(bot_add_html, "data-editor-autofocus")
  should_contain(bot_add_html, "class=\"settings-editor-foot\"")
  should_not_contain(bot_add_html, "<dialog")

  // 2. Providers Add & Edit: full-screen shell, 2-col grid, no <dialog>.
  let prov_edit_html =
    base
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.ProvidersTab)))
    |> step(
      ui.Settings(ui_settings.EditToggled("p1", "https://bifrost/v1", True)),
    )
    |> view_string
  should_contain(prov_edit_html, "id=\"edit-provider-p1-editor\"")
  should_contain(prov_edit_html, "Back to Providers")
  should_contain(prov_edit_html, "class=\"form-grid-2\"")
  should_contain(prov_edit_html, "data-editor-autofocus")
  should_not_contain(prov_edit_html, "<dialog")

  // 3. Plugins Edit: full-screen shell, footer summary, per-field aria-invalid.
  let plugin_err_html =
    base
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.PluginsTab)))
    |> step(ui.Settings(ui_settings.PluginEditToggled("searxng")))
    |> step(
      ui.Settings(ui_settings.PluginConfigured(
        "searxng",
        Error("Retries must be an integer"),
      )),
    )
    |> view_string
  should_contain(plugin_err_html, "id=\"edit-plugin-searxng-editor\"")
  should_contain(plugin_err_html, "Back to Plugins")
  should_contain(plugin_err_html, "searxng · enabled · 1 tool")
  should_contain(plugin_err_html, "class=\"form-grid-2\"")
  should_contain(
    plugin_err_html,
    "id=\"edit-plugin-searxng-field-retries-err\"",
  )
  should_contain(plugin_err_html, "aria-invalid=\"true\"")
  should_not_contain(plugin_err_html, "id=\"edit-plugin-searxng-error\"")
  should_not_contain(plugin_err_html, "<dialog")

  // 4. MCP Add & Edit: full-screen shell, footer summary, 2-col grids, per-field aria-invalid.
  let mcp_err_html =
    base
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.McpTab)))
    |> step(ui.Settings(ui_settings.McpAddToggled))
    |> step(
      ui.Settings(
        ui_settings.McpAddSubmitted(Error(
          "timeout must be an integer in milliseconds",
        )),
      ),
    )
    |> view_string
  should_contain(mcp_err_html, "id=\"add-mcp-editor\"")
  should_contain(mcp_err_html, "Back to MCP")
  should_contain(mcp_err_html, "stdio · new server")
  should_contain(mcp_err_html, "class=\"form-grid-2\"")
  should_contain(mcp_err_html, "id=\"add-mcp-timeout-err\"")
  should_contain(mcp_err_html, "aria-invalid=\"true\"")
  should_not_contain(mcp_err_html, "id=\"add-mcp-error\"")
  should_not_contain(mcp_err_html, "<dialog")

  // Unrendered-field error fallback: an error mentioning "header" while in
  // OAuth mode (or "url" while in Stdio mode) must fall back to #add-mcp-error
  // instead of being silently dropped.
  let mcp_oauth_header_err_html =
    base
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.McpTab)))
    |> step(ui.Settings(ui_settings.McpAddToggled))
    |> step(
      ui.Settings(ui_settings.McpAddTransportChanged(mcp_registry.HttpTransport)),
    )
    |> step(ui.Settings(ui_settings.McpAddAuthModeChanged(mcp_registry.OAuth)))
    |> step(
      ui.Settings(ui_settings.McpAdded(Error("unexpected header conflict"))),
    )
    |> view_string
  should_contain(mcp_oauth_header_err_html, "id=\"add-mcp-error\"")
  should_contain(mcp_oauth_header_err_html, "unexpected header conflict")

  let mcp_edit_html =
    base
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.McpTab)))
    |> step(
      ui.Settings(ui_settings.McpEditToggled("docs", mcp_registry.HttpTransport)),
    )
    |> view_string
  should_contain(mcp_edit_html, "id=\"edit-mcp-docs-editor\"")
  should_contain(mcp_edit_html, "docs · http · static headers")
  should_contain(mcp_edit_html, "class=\"form-grid-2\"")
  should_not_contain(mcp_edit_html, "<dialog")

  // 5. Users Add (`F11`): full-screen shell, 2-col grid, footer summary,
  //    per-field aria-invalid on bad username & short password.
  let user_bad_name_html =
    base
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.UsersTab)))
    |> step(ui.Settings(ui_settings.UserAddToggled))
    |> step(
      ui.Settings(ui_settings.UserAddSubmitted("", "member", "longenoughpass")),
    )
    |> view_string
  should_contain(user_bad_name_html, "id=\"add-user-editor\"")
  should_contain(user_bad_name_html, "Back to Users")
  should_contain(user_bad_name_html, "new account · local auth")
  should_contain(user_bad_name_html, "class=\"form-grid-2\"")
  should_contain(user_bad_name_html, "id=\"user-add-username-err\"")
  should_contain(user_bad_name_html, "aria-invalid=\"true\"")
  should_not_contain(user_bad_name_html, "<dialog")

  let user_bad_pw_html =
    base
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.UsersTab)))
    |> step(ui.Settings(ui_settings.UserAddToggled))
    |> step(
      ui.Settings(ui_settings.UserAddSubmitted("alice", "member", "short")),
    )
    |> view_string
  should_contain(user_bad_pw_html, "id=\"user-add-password-err\"")
  should_contain(user_bad_pw_html, "aria-invalid=\"true\"")

  // MCP duplicate env key containing "TIMEOUT" highlights Env, not Timeout.
  let mcp_dup_env_html =
    base
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.McpTab)))
    |> step(ui.Settings(ui_settings.McpAddToggled))
    |> step(
      ui.Settings(
        ui_settings.McpAddSubmitted(Error(
          "duplicate environment variable key: TIMEOUT",
        )),
      ),
    )
    |> view_string
  should_contain(mcp_dup_env_html, "id=\"add-mcp-env-err\"")
  should_not_contain(mcp_dup_env_html, "id=\"add-mcp-timeout-err\"")

  // Header "Back to chat" (`SettingsToggled`) is dirty-guarded when an inline
  // editor has unsaved edits; confirming discard exits to ChatView cleanly.
  let dirty_bot =
    base
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
    |> step(ui.Settings(ui_settings.DialogTouched))
  let exit_armed = step(dirty_bot, ui.SettingsToggled)
  exit_armed.view |> should.equal(ui.SettingsView)
  should_contain(view_string(exit_armed), "Discard changes?")
  let exit_kept = step(exit_armed, ui.Settings(ui_settings.DiscardCancelled))
  exit_kept.view |> should.equal(ui.SettingsView)
  exit_kept.settings.bots_open |> should.be_true
  let exit_confirmed =
    exit_armed |> step(ui.Settings(ui_settings.DiscardConfirmed))
  exit_confirmed.view |> should.equal(ui.ChatView)
  exit_confirmed.settings.bots_open |> should.be_false
}

/// Final Settings polish pass (`F8` part 2, `F12`, `F13`, `F14`, `F15`, plus
/// dead `.secondary`/`.outline` class cleanup):
/// - Account `Change password` collapses inside `<details>` (auto-opening on
///   error or active password-change op) and `API Keys` create form uses a
///   compact desktop multi-column grid;
/// - Users `user_row` collapses per-user API keys inside `<details>` (`API keys (N)`);
/// - MCP OAuth `Disconnect` + confirm lives in the full-screen editor OAuth
///   section (card keeps at most 4 actions);
/// - `shortcuts_js` supports `Escape` (Settings -> Chat) and `Mod+,` (toggle
///   Settings), both documented in `#shortcuts-legend`;
/// - Plain-language copy in MCP and Workspace settings (no raw RFC/crypto jargon);
/// - Grouped desktop `#settings-nav` (`Assistant` & `Access`), widened to
///   `10rem`, right-aligned count pills, mobile single-row, and dead
///   `.secondary`/`.outline` classes removed.
pub fn settings_final_polish_pass_f8p2_f12_to_f15_test() {
  // --- F8 part 2: Account Change password <details> + desktop API key grid ---
  let acct_base =
    new_model_with_role(auth.Member, "alice")
    |> step(ui.SettingsToggled)
  let acct_html = view_string(acct_base)
  should_contain(
    acct_html,
    "<details class=\"account-password-box\" id=\"account-password-details\"><summary class=\"account-password-summary\">Change password</summary>",
  )
  should_not_contain(
    acct_html,
    "<details class=\"account-password-box\" id=\"account-password-details\" open>",
  )
  // No dead `.secondary` / `.outline` button classes on Account actions.
  should_not_contain(acct_html, "class=\"secondary\"")
  should_not_contain(acct_html, "class=\"secondary outline\"")

  // Auto-opens when password error is active and renders inline (F2).
  let acct_pw_err =
    step(
      acct_base,
      ui.Settings(ui_settings.AccountPasswordSubmitted(
        "old-secret-pw",
        "short",
        "short",
      )),
    )
  let acct_pw_err_html = view_string(acct_pw_err)
  should_contain(
    acct_pw_err_html,
    "<details class=\"account-password-box\" id=\"account-password-details\" open>",
  )
  should_contain(acct_pw_err_html, "id=\"account-new-pw-err\"")
  should_contain(
    acct_pw_err_html,
    "aria-describedby=\"account-new-pw-err\" aria-invalid=\"true\"",
  )
  should_not_contain(acct_pw_err_html, "id=\"settings-alert\"")
  should_not_contain(acct_pw_err_html, "id=\"account-pw-error\"")

  // Auto-opens while password change is in flight.
  let acct_pw_busy =
    step(
      acct_base,
      ui.Settings(ui_settings.AccountPasswordSubmitted(
        "old-secret-pw",
        "brand-new-secret-pw",
        "brand-new-secret-pw",
      )),
    )
  should_contain(
    view_string(acct_pw_busy),
    "<details class=\"account-password-box\" id=\"account-password-details\" open>",
  )

  // --- F12 (Users): per-user API keys collapsed inside <details> ---
  let alice_acct =
    auth.Account(
      id: "acct_alice",
      username: "alice",
      password_hash: "hash",
      role: auth.Member,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
      disabled_at: None,
    )
  let alice_key =
    auth.ApiKeyRecord(
      id: "key_1",
      account_id: "acct_alice",
      name: "deploy-bot",
      key_prefix: "abcd1234",
      token_hash: "hash",
      role: auth.Member,
      created_at: 1_700_000_000,
      expires_at: None,
      last_used_at: None,
    )
  let users_base =
    new_model_with_role(auth.Admin, "admin")
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.UsersTab)))
    |> step(ui.AccountsLoaded(2, [alice_acct]))
    |> step(ui.ApiKeysLoaded(2, [alice_key]))
  let users_html = view_string(users_base)
  should_contain(
    users_html,
    "<details class=\"user-api-keys\"><summary class=\"user-api-keys-summary muted\">API keys (1)</summary>",
  )
  should_not_contain(users_html, "<details class=\"user-api-keys\" open>")

  // --- F13: shortcuts_js + #shortcuts-legend ---
  let sheet = page.html()
  should_contain(sheet, "if (!hasActiveSettingsEditor(root) && !isTyping(t))")
  should_contain(sheet, "!e.repeat &&\n      (e.metaKey || e.ctrlKey) &&")
  should_contain(sheet, "e.key === ','")
  should_contain(sheet, ".account-sessions-actions, .mcp-oauth-connection")
  let chat_html = view_string(new_model())
  should_contain(chat_html, "<kbd>Ctrl/⌘+,</kbd></dt><dd>Toggle settings</dd>")
  should_contain(
    chat_html,
    "<kbd>Esc</kbd></dt><dd>Close, return to chat, or stop</dd>",
  )

  // --- F14: Plain-language MCP & Workspace copy (no raw RFC/crypto jargon) ---
  let mcp_base =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.McpTab)))
  let mcp_sec_html = view_string(mcp_base)
  should_contain(
    mcp_sec_html,
    "minimal base environment plus the variables you configure",
  )
  should_not_contain(mcp_sec_html, "scrubbed allowlist")
  should_not_contain(mcp_sec_html, "Streamable HTTP")

  let mcp_add_stdio_html =
    mcp_base
    |> step(ui.Settings(ui_settings.McpAddToggled))
    |> view_string
  should_contain(mcp_add_stdio_html, "Encrypted at rest; never shown again.")
  should_not_contain(mcp_add_stdio_html, "AES-256-GCM")

  let mcp_add_oauth_html =
    mcp_base
    |> step(ui.Settings(ui_settings.McpAddToggled))
    |> step(
      ui.Settings(ui_settings.McpAddTransportChanged(mcp_registry.HttpTransport)),
    )
    |> step(ui.Settings(ui_settings.McpAddAuthModeChanged(mcp_registry.OAuth)))
    |> view_string
  should_contain(mcp_add_oauth_html, "Auto-discover (recommended)")
  should_contain(mcp_add_oauth_html, "Encrypted at rest; never shown again.")
  should_not_contain(mcp_add_oauth_html, "CIMD / DCR")
  should_not_contain(mcp_add_oauth_html, "RFC 9728")
  should_not_contain(mcp_add_oauth_html, "AES-256-GCM")

  let bot_ws_html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.BotAddToggled(Some("p1"))))
    |> view_string
  should_contain(
    bot_ws_html,
    "Proxy (HTTP/HTTPS only, blocks private networks)",
  )
  should_not_contain(bot_ws_html, "SSRF-guarded")

  // --- F15: Grouped desktop #settings-nav + widened rail + count alignment ---
  let admin_nav_html =
    new_model()
    |> step(ui.SettingsToggled)
    |> view_string
  should_contain(
    admin_nav_html,
    "<span aria-hidden=\"true\" class=\"group-label settings-nav-group\">Assistant</span>",
  )
  should_contain(
    admin_nav_html,
    "<span aria-hidden=\"true\" class=\"group-label settings-nav-group\">Access</span>",
  )
  // Non-admin Account-only rail omits group labels.
  should_not_contain(acct_html, "settings-nav-group")

  should_contain(
    sheet,
    ".settings-nav { display: flex; flex-direction: column; gap: .3rem; width: 10rem;",
  )
  should_contain(
    sheet,
    "#app .settings-tab { display: flex; align-items: center; justify-content: space-between; gap: .4rem;",
  )
  should_contain(
    sheet,
    "#app .api-key-create-fields { display: grid;\n    grid-template-columns: minmax(0, 1.5fr) minmax(7rem, 1fr) minmax(7rem, 1fr) auto;",
  )
}

/// Settings UI re-critique P0/P1 fixes (F1-F6, F9, F10):
/// - F1 (P0): `<a class="ctl" role="button">` resets Pico's solid blue fill and
///   adds solid `:focus-visible` outline in `page.css()`.
/// - F2/F10: `api_key_row` Revoke & `user_row` Delete use `.confirm-delete`
///   strips with `keep_button`, `.api-key-row` is in `inline_focus_js`, and
///   `PendingOp` tracks `DeletingUser`, `RevokingApiKey`, and `UpdatingUserRole`.
/// - F3: Users, Account password, and Account API key errors route through
///   `#settings-alert` (suppressed while `user_add_editor` displays inline).
/// - F4: `.badge.err` for `Errored(_)` plugin/MCP rows, `.badge.off` for
///   disabled users & expired API keys, standardized Add CTAs.
/// - F5: API key & MCP OAuth timestamps render as `<time class="ts" ...>`
///   handled by `timestamps_js` (including `futureLabel`).
/// - F6/F10: admin password `autocomplete`, `"Sign out"` separation, Signal
///   Blue primary submit styling on `#account-pw-submit` and `#api-key-create-submit`.
/// - F9: editor footer `Cancel` routes through `guard_close` when dirty.
pub fn settings_recritique_p0_p1_f1_to_f6_f9_f10_test() {
  let doc = page.html()
  let sheet = doc

  // F1 (P0): MCP OAuth `<a class="ctl" role="button">` contrast & focus-visible.
  should_contain(sheet, "#app a:where(.ctl) {")
  should_contain(sheet, "--pico-color: inherit; color: inherit;")
  should_contain(sheet, "text-decoration: none;")
  should_contain(sheet, "#app a:where(.ctl:hover) {")
  should_contain(sheet, "#app a:where(.ctl):focus-visible {")

  // F2: `.api-key-row` in `inline_focus_js` and `.confirm-inline` removed.
  should_contain(doc, ".user-row, .api-key-row, .account-sessions-actions")
  should_not_contain(sheet, ".confirm-inline")

  // F5: `timestamps_js` handles expiry timestamps (`data-future`) including
  // past-expiry transition (`expired ...`).
  should_contain(doc, "var expiryLabel = function (ms)")
  should_contain(doc, "if (ms <= 0) return 'expired ' + label(-ms);")
  should_contain(doc, "el.hasAttribute('data-future')")

  // F6/F10: primary submit styling & Sign out separation.
  should_contain(
    sheet,
    "#app #account-pw-submit, #app #api-key-create-submit { align-self: flex-start; margin-top: .15rem;\n  font-size: var(--nexus-text-sm); padding: .3rem .75rem;\n  background: var(--pico-primary-background); border-color: var(--pico-primary-border);\n  color: var(--pico-primary-inverse); font-weight: 600; }",
  )
  should_contain(
    sheet,
    ".account-sessions-actions button + .account-logout-form { margin-left: auto; }",
  )
  should_contain(sheet, "#app #account-logout:hover:not(:disabled),")

  // F4: `.badge.err` CSS rule at settings-page specificity.
  should_contain(
    sheet,
    ".badge.err, #app .settings-page .badge.err { color: var(--nexus-status-err);",
  )

  // F4: standardized Add CTAs across all 4 tabs.
  let nav_html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(ui.SettingsToggled)
    |> view_string
  should_contain(nav_html, "id=\"add-provider\"")
  should_contain(nav_html, ">Add provider</button>")
  should_contain(nav_html, "id=\"add-bot\"")
  should_contain(nav_html, ">Add bot</button>")
  should_contain(nav_html, "id=\"add-mcp-btn\"")
  should_contain(nav_html, ">Add MCP server</button>")
  should_contain(nav_html, "id=\"user-add-toggle\"")
  should_contain(nav_html, ">Add user</button>")

  // F4: `Errored(_)` uses `.badge.err` on both plugin_row and mcp_row.
  let errored_plugin =
    plugin_registry.PluginInfo(
      name: "broken_plug",
      title: "Broken Plugin",
      description: "Test",
      enabled: True,
      status: plugin_registry.Errored("boom"),
      tools: [],
      config_schema: [],
      settings: dict.new(),
      configured_secrets: [],
    )
  let errored_mcp =
    mcp_registry.McpServerInfo(
      name: "broken_mcp",
      enabled: True,
      status: mcp_registry.Errored("conn refused"),
      transport: mcp_registry.HttpInfo(
        url: "https://mcp.example.com",
        configured_header_names: [],
        auth_mode: mcp_registry.StaticHeaders,
        oauth: None,
      ),
      timeout_ms: None,
      tools: [],
    )
  let err_badges_html =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.PluginsLoaded(1, [errored_plugin]))
    |> step(ui.McpLoaded(1, [errored_mcp]))
    |> view_string
  should_contain(err_badges_html, "class=\"badge err\">error</span>")
  should_not_contain(err_badges_html, "class=\"badge off\">error</span>")

  // F2 + F3 + F4 + F5 + F6 + F10 on Users tab.
  let disabled_acct =
    auth.Account(
      id: "acct_dis",
      username: "bob",
      password_hash: "hash",
      role: auth.Member,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
      disabled_at: Some(1_700_000_100),
    )
  let expired_key =
    auth.ApiKeyRecord(
      id: "key_exp",
      account_id: "acct_dis",
      name: "old-ci",
      key_prefix: "deadbeef",
      token_hash: "hash",
      role: auth.Member,
      created_at: 1_700_000_000,
      expires_at: Some(1_700_000_500),
      last_used_at: Some(1_700_000_200),
    )
  let users_base =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.UsersTab)))
    |> step(ui.AccountsLoaded(2, [disabled_acct]))
    |> step(ui.ApiKeysLoaded(2, [expired_key]))
  let users_html = view_string(users_base)
  // F4: disabled user and expired API key use `.badge.off`.
  should_contain(users_html, "class=\"badge off\">disabled</span>")
  should_contain(users_html, "class=\"badge off\">expired</span>")
  // F5: API key timestamps use `<time class="ts" ... data-epoch=...>`.
  should_contain(users_html, "<time class=\"ts\" data-epoch=\"1700000200\"")
  should_contain(users_html, "<time class=\"ts\" data-epoch=\"1700000500\"")

  // F2: User Delete uses `.confirm-delete` strip and `DeletingUser` PendingOp.
  let del_armed =
    step(users_base, ui.Settings(ui_settings.UserDeleteArmed("acct_dis")))
  let del_armed_html = view_string(del_armed)
  should_contain(
    del_armed_html,
    "Delete bob? This permanently removes the account and its API keys.",
  )
  should_contain(del_armed_html, "data-confirm-cancel")
  let del_busy =
    step(del_armed, ui.Settings(ui_settings.UserDeleteConfirmed("acct_dis")))
  del_busy.settings.pending_op
  |> should.equal(Some(ui_settings.DeletingUser("acct_dis")))
  let del_busy_html = view_string(del_busy)
  should_contain(del_busy_html, "aria-busy=\"true\"")
  should_contain(del_busy_html, ">Deleting…</button>")
  // Duplicate delete/role ops are ignored while busy.
  let del_dup =
    step(
      del_busy,
      ui.Settings(ui_settings.UserRoleChanged("acct_dis", "admin")),
    )
  del_dup.settings.pending_op
  |> should.equal(Some(ui_settings.DeletingUser("acct_dis")))
  // Error from delete routes into `#settings-alert` (F3), not `#users-error`.
  let del_err =
    step(del_busy, ui.Settings(ui_settings.UserDeleted("acct_dis", Ok(False))))
  del_err.settings.pending_op |> should.be_none
  let del_err_html = view_string(del_err)
  should_contain(del_err_html, "id=\"settings-alert\"")
  should_contain(del_err_html, "Cannot delete the last active admin account.")
  should_not_contain(del_err_html, "id=\"users-error\"")
  // Dismissing `#settings-alert` clears `user_last_error`.
  let del_dismissed = step(del_err, ui.Settings(ui_settings.ErrorDismissed))
  del_dismissed.settings.user_last_error |> should.be_none
  should_not_contain(view_string(del_dismissed), "id=\"settings-alert\"")

  // F10 + Run 3 F5: `UserRoleChanged` arms confirmation; `UserRoleConfirmed`
  // starts `UpdatingUserRole` PendingOp and disables Role `<select>` with `aria-busy`.
  let role_armed =
    step(
      users_base,
      ui.Settings(ui_settings.UserRoleChanged("acct_dis", "admin")),
    )
  role_armed.settings.pending_op |> should.be_none
  role_armed.settings.user_confirm_role
  |> should.equal(Some(#("acct_dis", auth.Admin)))
  let role_busy =
    step(
      role_armed,
      ui.Settings(ui_settings.UserRoleConfirmed("acct_dis", auth.Admin)),
    )
  role_busy.settings.pending_op
  |> should.equal(Some(ui_settings.UpdatingUserRole("acct_dis")))
  should_contain(
    view_string(role_busy),
    "aria-busy=\"true\" aria-label=\"Role for bob\" disabled",
  )

  // F2: `RevokingApiKey` PendingOp shows `"Revoking…"` and `aria-busy="true"`.
  let revoke_busy =
    users_base
    |> step(ui.Settings(ui_settings.UserApiKeyRevokeArmed("key_exp")))
    |> step(ui.Settings(ui_settings.UserApiKeyRevokeConfirmed("key_exp")))
  revoke_busy.settings.pending_op
  |> should.equal(
    Some(ui_settings.RevokingApiKey("key_exp", ui_settings.UsersTab)),
  )
  should_contain(view_string(revoke_busy), ">Revoking…</button>")

  // Revoke timeout routes by operation origin (UsersTab), not current tab.
  let revoke_timed_out =
    revoke_busy
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.AccountTab)))
    |> step(
      ui.Settings(ui_settings.PendingOpTimedOut(
        revoke_busy.settings.pending_op_gen,
      )),
    )
  revoke_timed_out.settings.user_last_error
  |> should.equal(Some(
    "Could not revoke API key: operation timed out — please retry",
  ))
  revoke_timed_out.settings.api_key_error |> should.be_none

  // F6: `autocomplete` on `#user-add-username`, `#user-add-password`, and
  // inline password reset; F3: `#settings-alert` suppressed while
  // `user_add_editor` displays inline error.
  let user_add_open =
    users_base
    |> step(ui.Settings(ui_settings.UserAddToggled))
  let user_add_html = view_string(user_add_open)
  should_contain(user_add_html, "autocomplete=\"off\"")
  should_contain(user_add_html, "autocomplete=\"new-password\"")
  let user_add_err =
    step(
      user_add_open,
      ui.Settings(ui_settings.UserCreated("bob", Error("store is unavailable"))),
    )
  let user_add_err_html = view_string(user_add_err)
  should_contain(user_add_err_html, "id=\"users-error\"")
  should_not_contain(user_add_err_html, "id=\"settings-alert\"")

  let reset_pw_html =
    step(users_base, ui.Settings(ui_settings.UserResetPwToggled("acct_dis")))
    |> view_string
  should_contain(
    reset_pw_html,
    "aria-label=\"New password for bob\" autocomplete=\"new-password\"",
  )

  // F3 + F6 on Account tab: API key error routes to `#settings-alert`, and
  // Sign out form carries `.account-logout-form`.
  let acct_principal =
    auth.Principal(
      account_id: Some("acct_1"),
      username: "alice",
      role: auth.Member,
      method: auth.SessionCookie("tok_1"),
    )
  let acct_base =
    new_model()
    |> fn(m) { ui.Model(..m, principal: acct_principal) }
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.AccountTab)))
  should_contain(view_string(acct_base), "class=\"account-logout-form\"")
  let acct_key_err =
    step(
      acct_base,
      ui.Settings(ui_settings.AccountApiKeyRevoked("k1", Ok(False))),
    )
  let acct_key_err_html = view_string(acct_key_err)
  should_contain(acct_key_err_html, "id=\"settings-alert\"")
  should_contain(acct_key_err_html, "API key not found.")
  should_not_contain(acct_key_err_html, "id=\"api-key-error\"")

  // Account password error is cleared when a later API key revocation fails
  // (no stale password error shadowing the newer API key error), and Account
  // operation failures remain visible even when a load error is in shell_error.
  let acct_with_load_and_pw_err =
    acct_base
    |> fn(m) { ui.Model(..m, settings_error: Some("Could not load API keys.")) }
    |> step(
      ui.Settings(ui_settings.AccountPasswordChanged(Error("bad password"))),
    )
  let acct_pw_over_load_html = view_string(acct_with_load_and_pw_err)
  should_contain(acct_pw_over_load_html, "bad password")
  let acct_revoke_over_pw =
    step(
      acct_with_load_and_pw_err,
      ui.Settings(ui_settings.AccountApiKeyRevoked("k1", Ok(False))),
    )
  acct_revoke_over_pw.settings.account_pw_error |> should.be_none
  should_contain(view_string(acct_revoke_over_pw), "API key not found.")

  // F9: dirty `UserAddCancelled` routes through `guard_close`.
  let dirty_user_cancel =
    user_add_open
    |> step(ui.Settings(ui_settings.DialogTouched))
    |> step(ui.Settings(ui_settings.UserAddCancelled))
  dirty_user_cancel.settings.user_add_open |> should.be_true
  dirty_user_cancel.settings.discard_pending
  |> should.equal(Some(ui_settings.DiscardClose(ui_settings.UserAddCancelled)))
  let confirmed_user_cancel =
    step(dirty_user_cancel, ui.Settings(ui_settings.DiscardConfirmed))
  confirmed_user_cancel.settings.user_add_open |> should.be_false
}

/// Settings re-critique P2/P3 polish (`F7`, `F8`, `F11`, `F12`, `F13`, `F14`
/// + minor observations):
/// - F7: mobile `.settings-nav` wraps cleanly so Users/Account are never hidden.
/// - F8: nav count badges are omitted while `Loading`/`Retrying`/`LoadFailed`
///   with an empty list, shown once `Loaded` (including `0`) or with stale rows.
/// - F11: `settings_editor_js` handles `Mod+Enter` and `Mod+S` (`preventDefault`).
/// - F12: `#app .settings-page summary` has 44px coarse touch targets and 2px
///   `:focus-visible` outline alongside `#app .settings-page a:focus-visible`.
/// - F13: `plugin_edit_editor` tracks `plugin_edit_enabled_draft` so flipping
///   the Enable switch updates the sticky footer summary live and marks dirty.
/// - F14 + minors: plain-language provider delete refusal, updated MCP subtitle,
///   harmonized 10-char password copy, required mark on Account API key Name,
///   and no `aria-expanded="false"` on section-header Add buttons.
pub fn settings_recritique_p2_p3_polish_test() {
  let sheet = page.html()

  // F11: Editor keyboard save shortcut (Mod+Enter / Mod+S with preventDefault).
  should_contain(sheet, "(e.key === 'Enter' || e.key === 's' || e.key === 'S')")
  should_contain(
    sheet,
    "form.querySelector('.settings-editor-foot button[type=\"submit\"]')",
  )
  should_contain(
    sheet,
    "if (e.key === 's' || e.key === 'S') e.preventDefault();\n      if (e.repeat) return;",
  )
  should_contain(sheet, "form.requestSubmit(submitBtn)")

  // F12: Settings <details> coarse touch target + summary/a focus-visible.
  should_contain(
    sheet,
    "#app .settings-page summary:focus-visible,\n#app .settings-page a:focus-visible {\n  outline: 2px solid var(--pico-primary);\n  outline-offset: 2px;\n  box-shadow: none;\n}",
  )
  let assert Ok(#(_, coarse_block)) =
    string.split_once(sheet, "@media (pointer: coarse) {")
  let assert Ok(#(coarse_rules, _)) = string.split_once(coarse_block, "@media")
  should_contain(
    coarse_rules,
    "#app .settings-page summary {\n    min-height: max(44px, 2.75rem);\n    padding-block: .45rem;\n  }",
  )

  // F8: Nav count badges omitted while Loading or LoadFailed with empty list.
  let loading_nav_html =
    new_model()
    |> step(ui.SettingsToggled)
    |> view_string
  should_contain(loading_nav_html, "type=\"button\">Bots</button>")
  should_contain(loading_nav_html, "type=\"button\">Providers</button>")
  should_contain(loading_nav_html, "type=\"button\">Plugins</button>")
  should_contain(loading_nav_html, "type=\"button\">MCP</button>")
  should_contain(loading_nav_html, "type=\"button\">Users</button>")

  let failed_empty_nav_html =
    new_model()
    |> fn(m) {
      ui.Model(
        ..m,
        bots_seen: ui_settings.LoadFailed,
        providers_seen: ui_settings.LoadFailed,
        plugins_seen: ui_settings.LoadFailed,
        mcp_seen: ui_settings.LoadFailed,
        accounts_seen: ui_settings.LoadFailed,
      )
    }
    |> step(ui.SettingsToggled)
    |> view_string
  should_contain(failed_empty_nav_html, "type=\"button\">Bots</button>")
  should_contain(failed_empty_nav_html, "type=\"button\">Providers</button>")

  // `ProvidersLoaded([])` triggers first-run auto-open into SettingsView.
  let loaded_empty_nav_html =
    new_model()
    |> step(ui.BotsLoaded([]))
    |> step(ui.ProvidersLoaded([]))
    |> view_string
  should_contain(
    loaded_empty_nav_html,
    "type=\"button\">Bots<span class=\"settings-tab-count\">0</span></button>",
  )
  should_contain(
    loaded_empty_nav_html,
    "type=\"button\">Providers<span class=\"settings-tab-count\">0</span></button>",
  )

  // F8: Stale non-empty list still shows its count even if a refresh failed.
  let failed_stale_nav_html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> fn(m) { ui.Model(..m, providers_seen: ui_settings.LoadFailed) }
    |> step(ui.SettingsToggled)
    |> view_string
  should_contain(
    failed_stale_nav_html,
    "type=\"button\">Providers<span class=\"settings-tab-count\">1</span></button>",
  )

  // F13: Live Plugin editor footer summary synced with Enable switch draft.
  let plugin =
    plugin_registry.PluginInfo(
      name: "web_search",
      title: "Web Search",
      description: "Search the web",
      enabled: True,
      status: plugin_registry.Running,
      tools: [
        tool_provider.ToolDef(
          name: "web_search",
          title: Some("Web Search"),
          description: "Search the web",
          parameters_json: "{\"type\":\"object\",\"properties\":{}}",
        ),
      ],
      config_schema: [],
      settings: dict.new(),
      configured_secrets: [],
    )
  let plugin_open =
    new_model()
    |> fn(m) {
      ui.Model(..m, plugin_list: [plugin], plugins_seen: ui_settings.Loaded)
    }
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.PluginsTab)))
    |> step(ui.Settings(ui_settings.PluginEditToggled("web_search")))
  let plugin_open_html = view_string(plugin_open)
  should_contain(
    plugin_open_html,
    "class=\"settings-editor-summary\">web_search · enabled · 1 tool</span>",
  )
  should_contain(
    plugin_open_html,
    "class=\"settings-editor-summary-compact\">enabled · 1 tool</span>",
  )

  let plugin_flipped =
    step(plugin_open, ui.Settings(ui_settings.PluginEditEnabledToggled(False)))
  plugin_flipped.settings.dialog_dirty |> should.be_true
  plugin_flipped.settings.plugin_edit_enabled_draft
  |> should.equal(Some(False))
  let plugin_flipped_html = view_string(plugin_flipped)
  should_contain(
    plugin_flipped_html,
    "class=\"settings-editor-summary\">web_search · disabled · 1 tool</span>",
  )
  should_contain(
    plugin_flipped_html,
    "class=\"settings-editor-summary-compact\">disabled · 1 tool</span>",
  )

  let plugin_discarded =
    plugin_flipped
    |> step(ui.Settings(ui_settings.PluginEditCancelled("web_search")))
    |> step(ui.Settings(ui_settings.DiscardConfirmed))
  plugin_discarded.settings.plugin_edit |> should.be_none
  plugin_discarded.settings.plugin_edit_enabled_draft |> should.be_none

  // F14 + minors: MCP subtitle, Reset Password placeholder, Account API key
  // Name required mark, and no aria-expanded on section-header Add buttons.
  let mcp_html =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.McpTab)))
    |> view_string
  should_contain(
    mcp_html,
    "Enabled servers can be attached to bots in Settings → Bots → Tools.",
  )
  should_not_contain(
    mcp_html,
    "Enabled server tools appear in the Bot tool picker.",
  )

  let acct =
    auth.Account(
      id: "acct_2",
      username: "bob",
      password_hash: "h",
      role: auth.Member,
      disabled_at: None,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    )
  let reset_pw_html =
    new_model()
    |> fn(m) {
      ui.Model(..m, account_list: [acct], accounts_seen: ui_settings.Loaded)
    }
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.UsersTab)))
    |> step(ui.Settings(ui_settings.UserResetPwToggled("acct_2")))
    |> view_string
  should_contain(reset_pw_html, "<span>New password for bob</span>")
  should_contain(reset_pw_html, "placeholder=\"At least 10 characters\"")
  should_not_contain(reset_pw_html, "min 10 chars")

  let acct_principal =
    auth.Principal(
      account_id: Some("acct_1"),
      username: "alice",
      role: auth.Member,
      method: auth.SessionCookie("tok_1"),
    )
  let acct_html =
    new_model()
    |> fn(m) { ui.Model(..m, principal: acct_principal) }
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.AccountTab)))
    |> view_string
  should_contain(
    acct_html,
    "<label><span>Name<span class=\"req-mark\"> (required)</span></span><input id=\"api-key-name\"",
  )
}

/// Settings Run 3 critique P1 findings (`F1`–`F6`):
/// - F1: `settings_editor_shell` exposes `role="region"` with `aria-labelledby`.
/// - F2: Inline `field_error`/`form_error` + `aria-invalid` on Account password
///   and API key create forms, suppressing duplicate `#settings-alert`.
/// - F3: Visible `<label>`, inline `field_error` + `aria-invalid`, and
///   autofocus/`Escape`/focus-return wiring on Users inline `Reset password`.
/// - F4: Entity-qualified `aria-label` on Users `Disable`/`Enable` and
///   `Reset password` buttons.
/// - F5: Two-step confirmation before committing User Role `<select>` changes.
/// - F6: Hide mobile `.settings-nav` below `900px` while a full-screen editor
///   is active.
pub fn settings_critique_r3_p1_f1_to_f6_test() {
  // --- F1: role="region" on settings_editor_shell ---
  let prov_editor_html =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.ProvidersTab)))
    |> step(ui.Settings(ui_settings.AddToggled))
    |> view_string
  should_contain(
    prov_editor_html,
    "aria-labelledby=\"add-provider-editor-title\" class=\"settings-editor\" data-settings-editor=\"true\" id=\"add-provider-editor\" role=\"region\"",
  )

  let user_editor_html =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.UsersTab)))
    |> step(ui.Settings(ui_settings.UserAddToggled))
    |> view_string
  should_contain(
    user_editor_html,
    "aria-labelledby=\"add-user-editor-title\" class=\"settings-editor\" data-settings-editor=\"true\" id=\"add-user-editor\" role=\"region\"",
  )

  // --- F2: Account password & API key inline errors + aria-invalid ---
  let acct_principal =
    auth.Principal(
      account_id: Some("acct_1"),
      username: "alice",
      role: auth.Member,
      method: auth.SessionCookie("tok_1"),
    )
  let acct_base =
    new_model()
    |> fn(m) { ui.Model(..m, principal: acct_principal) }
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.AccountTab)))

  // Mismatched confirm password -> inline on confirm field, no #settings-alert.
  let pw_mismatch =
    step(
      acct_base,
      ui.Settings(ui_settings.AccountPasswordSubmitted(
        "old-secret-pw",
        "new-secret-pw-1",
        "new-secret-pw-2",
      )),
    )
  let pw_mismatch_html = view_string(pw_mismatch)
  should_contain(pw_mismatch_html, "id=\"account-confirm-pw-err\"")
  should_contain(
    pw_mismatch_html,
    "aria-describedby=\"account-confirm-pw-err\" aria-invalid=\"true\"",
  )
  should_contain(pw_mismatch_html, "New passwords do not match.")
  should_not_contain(pw_mismatch_html, "id=\"settings-alert\"")

  // Wrong current password -> inline on current password field, no #settings-alert.
  let pw_wrong =
    step(
      acct_base,
      ui.Settings(
        ui_settings.AccountPasswordChanged(Error(
          "Current password is incorrect.",
        )),
      ),
    )
  let pw_wrong_html = view_string(pw_wrong)
  should_contain(pw_wrong_html, "id=\"account-current-pw-err\"")
  should_contain(
    pw_wrong_html,
    "aria-describedby=\"account-current-pw-err\" aria-invalid=\"true\"",
  )
  should_not_contain(pw_wrong_html, "id=\"settings-alert\"")

  // General password error -> inline form_error inside form, no #settings-alert.
  let pw_store_err =
    step(
      acct_base,
      ui.Settings(
        ui_settings.AccountPasswordChanged(Error("Store is unavailable.")),
      ),
    )
  let pw_store_err_html = view_string(pw_store_err)
  should_contain(
    pw_store_err_html,
    "class=\"form-error\" role=\"alert\">Store is unavailable.</p>",
  )
  should_not_contain(pw_store_err_html, "id=\"settings-alert\"")

  // API key blank name -> inline on name field, no #settings-alert.
  let key_name_err =
    step(
      acct_base,
      ui.Settings(ui_settings.AccountApiKeySubmitted("   ", "member", "")),
    )
  let key_name_err_html = view_string(key_name_err)
  should_contain(key_name_err_html, "id=\"api-key-name-err\"")
  should_contain(
    key_name_err_html,
    "aria-describedby=\"api-key-name-err\" aria-invalid=\"true\"",
  )
  should_not_contain(key_name_err_html, "id=\"settings-alert\"")

  // API key disallowed role -> inline on role select, no #settings-alert.
  let key_role_err =
    step(
      acct_base,
      ui.Settings(ui_settings.AccountApiKeySubmitted("ci-bot", "admin", "")),
    )
  let key_role_err_html = view_string(key_role_err)
  should_contain(key_role_err_html, "id=\"api-key-role-err\"")
  should_contain(
    key_role_err_html,
    "aria-describedby=\"api-key-role-err\" aria-invalid=\"true\"",
  )
  should_not_contain(key_role_err_html, "id=\"settings-alert\"")

  // API key invalid expiry -> inline on expiry select, no #settings-alert.
  let key_exp_err =
    step(
      acct_base,
      ui.Settings(ui_settings.AccountApiKeySubmitted(
        "ci-bot",
        "member",
        "99999",
      )),
    )
  let key_exp_err_html = view_string(key_exp_err)
  should_contain(key_exp_err_html, "id=\"api-key-expiry-err\"")
  should_contain(
    key_exp_err_html,
    "aria-describedby=\"api-key-expiry-err\" aria-invalid=\"true\"",
  )
  should_not_contain(key_exp_err_html, "id=\"settings-alert\"")

  // General API key create error -> inline form_error, no #settings-alert.
  let key_store_err =
    step(
      acct_base,
      ui.Settings(
        ui_settings.AccountApiKeyCreated(Error("Store is unavailable.")),
      ),
    )
  let key_store_err_html = view_string(key_store_err)
  should_contain(
    key_store_err_html,
    "class=\"form-error\" role=\"alert\">Store is unavailable.</p>",
  )
  should_not_contain(key_store_err_html, "id=\"settings-alert\"")

  // --- F3, F4, F5 on Users tab ---
  let active_bob =
    auth.Account(
      id: "acct_bob",
      username: "bob",
      password_hash: "h",
      role: auth.Member,
      disabled_at: None,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    )
  let disabled_carol =
    auth.Account(
      id: "acct_carol",
      username: "carol",
      password_hash: "h",
      role: auth.ReadOnly,
      disabled_at: Some(1_700_000_100),
      created_at: 1_700_000_000,
      updated_at: 1_700_000_100,
    )
  let users_base =
    new_model()
    |> fn(m) {
      ui.Model(
        ..m,
        account_list: [active_bob, disabled_carol],
        accounts_seen: ui_settings.Loaded,
      )
    }
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.UsersTab)))
  let users_html = view_string(users_base)

  // F4: entity-qualified aria-label on Disable, Enable, and Reset password.
  should_contain(users_html, "aria-label=\"Disable user bob\"")
  should_contain(users_html, "aria-label=\"Enable user carol\"")
  should_contain(
    users_html,
    "aria-label=\"Reset password for bob\" class=\"ctl\" data-reset-pw-trigger=\"true\"",
  )
  should_contain(
    users_html,
    "aria-label=\"Reset password for carol\" class=\"ctl\" data-reset-pw-trigger=\"true\"",
  )

  // F3: inline Reset password visible <label>, inline field_error, aria-invalid,
  // and suppressed #settings-alert.
  let reset_invalid =
    users_base
    |> step(ui.Settings(ui_settings.UserResetPwToggled("acct_bob")))
    |> step(ui.Settings(ui_settings.UserResetPwSubmitted("acct_bob", "short")))
  let reset_invalid_html = view_string(reset_invalid)
  should_contain(reset_invalid_html, "class=\"user-reset-pw-field\"")
  should_contain(reset_invalid_html, "<span>New password for bob</span>")
  should_contain(reset_invalid_html, "id=\"user-reset-pw-err-acct_bob\"")
  should_contain(
    reset_invalid_html,
    "aria-describedby=\"user-reset-pw-err-acct_bob\" aria-invalid=\"true\"",
  )
  should_not_contain(reset_invalid_html, "id=\"settings-alert\"")

  // F5: role change requires explicit confirmation; cancel reverts select gen.
  let gen_before = users_base.settings.user_role_select_gen
  let role_armed =
    step(
      users_base,
      ui.Settings(ui_settings.UserRoleChanged("acct_bob", "admin")),
    )
  role_armed.settings.pending_op |> should.be_none
  role_armed.settings.user_confirm_role
  |> should.equal(Some(#("acct_bob", auth.Admin)))
  let role_armed_html = view_string(role_armed)
  should_contain(role_armed_html, "Change bob&#39;s role from member to admin?")
  should_contain(
    role_armed_html,
    "aria-label=\"Confirm role change for bob to admin\"",
  )
  should_contain(
    role_armed_html,
    "aria-label=\"Keep bob&#39;s role\" data-confirm-cancel type=\"button\">Keep</button>",
  )
  should_contain(role_armed_html, "data-confirm-return=\"role\"")

  let role_cancelled =
    step(role_armed, ui.Settings(ui_settings.UserRoleCancelled))
  role_cancelled.settings.user_confirm_role |> should.be_none
  role_cancelled.settings.user_role_select_gen
  |> should.equal(gen_before + 1)

  // Switching role confirmation from one user to another bumps select gen so
  // the first user's uncontrolled <select> snaps back to its stored role.
  let role_switched =
    role_armed
    |> step(ui.Settings(ui_settings.UserRoleChanged("acct_carol", "member")))
  role_switched.settings.user_confirm_role
  |> should.equal(Some(#("acct_carol", auth.Member)))
  role_switched.settings.user_role_select_gen
  |> should.equal(gen_before + 1)

  // Arming a per-user API key revoke stands down an open reset-password form
  // so revoke failures never render as password-field errors.
  let revoke_over_reset =
    users_base
    |> step(ui.Settings(ui_settings.UserResetPwToggled("acct_bob")))
    |> step(ui.Settings(ui_settings.UserApiKeyRevokeArmed("key_1")))
  revoke_over_reset.settings.user_reset_pw_for |> should.be_none

  // F3, F5, F6 page.html() JS and CSS checks.
  let sheet = page.html()
  should_contain(sheet, "root.querySelector('form.user-reset-pw-form')")
  should_contain(sheet, "rRow.querySelector('[data-reset-pw-trigger]')")
  should_contain(sheet, "t.closest('form.user-reset-pw-form')")
  should_contain(sheet, "box.getAttribute('data-confirm-return') === 'role'")
  let assert Ok(#(_, mobile_block)) =
    string.split_once(sheet, "@media (max-width: 900px) {")
  should_contain(
    mobile_block,
    ".settings-page:has([data-settings-editor=\"true\"]) > .settings-nav { display: none; }",
  )
}

/// Settings UI Run 4 critique priority fixes (F1–F5):
/// - F1: Plugin/MCP row errors use `settings-error` (with `.provider-row p.settings-error { margin: 0; }`)
///   and Plugin/MCP editor general errors route through `form_error` (`.form-error`).
/// - F2: `.provider-sub.muted` stays at full `--pico-muted-color` (AA compliant);
///   custom overrides (prompt excerpt, explicit chat-only, non-default workspace)
///   promote via `.provider-sub.override` (`--pico-color`).
/// - F3: Static-token (`NEXUS_UI_TOKEN`) Account tab copy reflects the session accurately.
/// - F4: `#app .ctl.danger-quiet` uses `--pico-muted-color` at rest on desktop.
/// - F5: Operational status badges (`enabled`, `active`) use `.badge.ok` (`--nexus-status-ok`)
///   while neutral metadata tags (`http`, `oauth`, `stdio`, `you`) stay plain `.badge`.
pub fn settings_critique_r4_f1_to_f5_test() {
  let sheet = page.html()

  // F1 CSS: row error margin reset + standardized .form-error box.
  should_contain(sheet, ".provider-row p.settings-error { margin: 0; }")
  should_contain(sheet, "#app .settings-page .form-error { margin: 0;")

  // F2 CSS: full --pico-muted-color on .provider-sub.muted (no 60% color-mix)
  // and promoted --pico-color on .provider-sub.override.
  should_contain(
    sheet,
    ".provider-sub.muted { color: var(--pico-muted-color); }",
  )
  should_contain(sheet, ".provider-sub.override { color: var(--pico-color); }")
  should_not_contain(
    sheet,
    "color-mix(in srgb, var(--pico-muted-color) 60%, var(--pico-card-background-color))",
  )

  // F4 CSS: .ctl.danger-quiet matches sibling .ctl buttons at rest on desktop,
  // preserving crimson hover/focus and touch (hover: none) reveals.
  should_contain(
    sheet,
    "#app .ctl.danger-quiet { color: var(--pico-muted-color);",
  )
  should_contain(
    sheet,
    "#app .ctl.danger-quiet:hover:not(:disabled),\n#app .ctl.danger-quiet:focus-visible {\n  color: var(--nexus-status-err);",
  )
  should_contain(
    sheet,
    "@media (hover: none) {\n  #app .ctl.danger-quiet {\n    color: var(--nexus-status-err);",
  )

  // F5 CSS: .badge.ok uses --nexus-status-ok at settings-page specificity.
  should_contain(
    sheet,
    ".badge.ok, #app .settings-page .badge.ok { color: var(--nexus-status-ok);",
  )

  // F1 + F5 DOM: Plugins & MCP rows + editors.
  let ok_plugin =
    plugin_registry.PluginInfo(
      name: "searxng",
      title: "SearXNG",
      description: "Web search",
      enabled: True,
      status: plugin_registry.Running,
      tools: [],
      config_schema: [],
      settings: dict.new(),
      configured_secrets: [],
    )
  let err_plugin =
    plugin_registry.PluginInfo(
      ..ok_plugin,
      name: "broken_plug",
      title: "Broken Plugin",
      status: plugin_registry.Errored("plugin crashed"),
    )
  let ok_mcp =
    mcp_registry.McpServerInfo(
      name: "linear",
      enabled: True,
      status: mcp_registry.Running,
      transport: mcp_registry.HttpInfo(
        url: "https://mcp.linear.app",
        configured_header_names: [],
        auth_mode: mcp_registry.OAuth,
        oauth: None,
      ),
      timeout_ms: None,
      tools: [],
    )
  let err_mcp =
    mcp_registry.McpServerInfo(
      ..ok_mcp,
      name: "broken_mcp",
      status: mcp_registry.Errored("connection refused"),
      transport: mcp_registry.StdioInfo(
        command: "npx",
        args: [],
        configured_env_keys: [],
      ),
    )

  let base =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.PluginsLoaded(1, [ok_plugin, err_plugin]))
    |> step(ui.McpLoaded(1, [ok_mcp, err_mcp]))

  let rows_html = view_string(base)
  // F1: row errors use settings-error, never unstyled <p class="field-error">.
  should_contain(
    rows_html,
    "<p class=\"settings-error\" role=\"alert\">Error: plugin crashed</p>",
  )
  should_contain(
    rows_html,
    "<p class=\"settings-error\" role=\"alert\">Error: connection refused</p>",
  )
  should_not_contain(rows_html, "<p class=\"field-error\"")
  // F5: enabled uses .badge.ok while neutral transport/auth badges stay .badge.
  should_contain(rows_html, "class=\"badge ok\">enabled</span>")
  should_contain(rows_html, "class=\"badge\">http</span>")
  should_contain(rows_html, "class=\"badge\">oauth</span>")
  should_contain(rows_html, "class=\"badge\">stdio</span>")

  // F1: Plugin edit editor general error uses .form-error.
  let plugin_edit_err_html =
    base
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.PluginsTab)))
    |> step(ui.Settings(ui_settings.PluginEditToggled("searxng")))
    |> step(
      ui.Settings(ui_settings.PluginConfigured(
        "searxng",
        Error("store unavailable"),
      )),
    )
    |> view_string
  should_contain(
    plugin_edit_err_html,
    "class=\"form-error\" id=\"edit-plugin-searxng-error\" role=\"alert\">store unavailable</p>",
  )
  should_not_contain(plugin_edit_err_html, "<p class=\"field-error\"")

  // F1: MCP add editor general error uses .form-error.
  let mcp_add_err_html =
    base
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.McpTab)))
    |> step(ui.Settings(ui_settings.McpAddToggled))
    |> step(ui.Settings(ui_settings.McpAdded(Error("store unavailable"))))
    |> view_string
  should_contain(
    mcp_add_err_html,
    "class=\"form-error\" id=\"add-mcp-error\" role=\"alert\">store unavailable</p>",
  )
  should_not_contain(mcp_add_err_html, "<p class=\"field-error\"")

  // F1: MCP edit editor general error uses .form-error.
  let mcp_edit_err_html =
    base
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.McpTab)))
    |> step(
      ui.Settings(ui_settings.McpEditToggled(
        "linear",
        mcp_registry.HttpTransport,
      )),
    )
    |> step(
      ui.Settings(ui_settings.McpUpdated("linear", Error("store unavailable"))),
    )
    |> view_string
  should_contain(
    mcp_edit_err_html,
    "class=\"form-error\" id=\"edit-mcp-linear-error\" role=\"alert\">store unavailable</p>",
  )
  should_not_contain(mcp_edit_err_html, "<p class=\"field-error\"")

  // F2 DOM: custom overrides promote to .provider-sub.override; defaults stay .provider-sub.muted.
  let bots_html =
    new_model()
    |> step(ui.ProvidersLoaded([prov("p1", "bifrost", True, True)]))
    |> step(
      ui.BotsLoaded([
        bot_row("b1", "Stock", "", None),
        bot.Bot(
          ..bot_row("b2", "Custom", "", Some("Be concise.")),
          tools: Some([]),
          workspace_mode: bot.WorkspaceBot,
          workspace_net: bot.NetProxy,
        ),
      ]),
    )
    |> step(ui.SettingsToggled)
    |> view_string
  should_contain(
    bots_html,
    "class=\"provider-sub muted\">default prompt · default tools</span>",
  )
  should_contain(
    bots_html,
    "class=\"provider-sub override\"><span class=\"mono-meta\">prompt: </span>Be concise.</span>",
  )
  should_contain(
    bots_html,
    "class=\"provider-sub override\">chat-only (no tools)</span>",
  )
  should_contain(
    bots_html,
    "class=\"provider-sub override\">workspace: shared per bot · network: proxy (public internet)</span>",
  )

  // F3 DOM: static-token (NEXUS_UI_TOKEN) Account tab copy vs real user account copy.
  let static_token_principal =
    auth.Principal(
      account_id: None,
      username: "admin",
      role: auth.Admin,
      method: auth.StaticToken,
    )
  let static_token_html =
    new_model()
    |> fn(m) { ui.Model(..m, principal: static_token_principal) }
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.AccountTab)))
    |> view_string
  should_contain(static_token_html, "Current authentication session.")
  should_contain(
    static_token_html,
    "Authenticated with a static server token (NEXUS_UI_TOKEN). Passwords, scoped API keys, and browser session management require user accounts.",
  )
  should_not_contain(
    static_token_html,
    "Manage your password, scoped API keys, and active browser sessions.",
  )

  let account_principal =
    auth.Principal(
      account_id: Some("acct_alice"),
      username: "alice",
      role: auth.Admin,
      method: auth.SessionCookie("sess_1"),
    )
  let active_alice =
    auth.Account(
      id: "acct_alice",
      username: "alice",
      password_hash: "h",
      role: auth.Admin,
      disabled_at: None,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    )
  let account_model =
    new_model()
    |> fn(m) {
      ui.Model(
        ..m,
        principal: account_principal,
        account_list: [active_alice],
        accounts_seen: ui_settings.Loaded,
      )
    }
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.AccountTab)))
  let account_html = view_string(account_model)
  should_contain(
    account_html,
    "Manage your password, scoped API keys, and active browser sessions.",
  )
  should_not_contain(account_html, "Current authentication session.")
  should_not_contain(
    account_html,
    "Authenticated with a static server token (NEXUS_UI_TOKEN).",
  )

  // F5 DOM: Users tab active badge uses .badge.ok while `you` stays plain .badge.
  let users_html =
    account_model
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.UsersTab)))
    |> view_string
  should_contain(users_html, "class=\"badge ok\">active</span>")
  should_contain(users_html, "class=\"badge\">you</span>")
}

/// Projects Phase 4 — Settings → Projects tab (`docs/plans/completed/projects.md`):
/// - Tab rail entry, empty/failed/populated states, hostile-text escaping.
/// - Add form auto-suggests immutable slug from name until manually edited,
///   highlights invalid fields inline, and closes on success.
/// - Edit form shows immutable slug in the footer summary (no redundant disabled input) and validates blank name inline.
/// - Archive/restore badges and two-step delete confirmation warning about
///   read-only archival and workspace deletion.
pub fn projects_settings_tab_crud_and_hostile_text_test() {
  ui_settings.parse_tab("projects")
  |> should.equal(Some(ui_settings.ProjectsTab))

  let hostile =
    project.Project(
      slug: "launch-q3",
      name: "Launch <script>alert(1)</script>",
      brief: "Context <img src=x onerror=alert(2)>",
      archived_at: None,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    )
  let archived_proj =
    project.Project(
      slug: "old-ops",
      name: "Old Ops",
      brief: "",
      archived_at: Some(1_700_000_100),
      created_at: 1_700_000_000,
      updated_at: 1_700_000_100,
    )

  // Empty settled state on Projects tab.
  let empty_model =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.ProjectsTab)))
    |> step(ui.ProjectsLoaded(2, []))
  let empty_html = view_string(empty_model)
  should_contain(empty_html, "id=\"tab-projects\"")
  should_contain(empty_html, "id=\"projects-panel\"")
  should_contain(empty_html, "id=\"add-project\"")
  should_contain(empty_html, "No projects yet.")

  // Load-failed state renders Retry button.
  let failed_html =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.ProjectsTab)))
    |> step(ui.ProjectsFailed(2, "project registry is unavailable"))
    |> view_string
  should_contain(failed_html, "Projects could not be loaded.")
  should_contain(failed_html, "id=\"retry-projects-load\"")

  // Populated list escapes hostile text and marks archived projects.
  let populated =
    empty_model
    |> step(ui.ProjectsLoaded(2, [hostile, archived_proj]))
  let pop_html = view_string(populated)
  should_contain(pop_html, "Launch &lt;script&gt;alert(1)&lt;/script&gt;")
  should_not_contain(pop_html, "<script>alert(1)</script>")
  should_contain(pop_html, "Context &lt;img src=x onerror=alert(2)&gt;")
  should_not_contain(pop_html, "<img src=x")
  should_contain(pop_html, "slug: launch-q3 · projects/launch-q3")
  should_contain(pop_html, ">archived</span>")

  // Add project form: name auto-suggests slug until slug is manually edited.
  let add_typed =
    populated
    |> step(ui.Settings(ui_settings.ProjectAddToggled))
    |> step(ui.Settings(ui_settings.ProjectAddNameTyped("Launch Q3!")))
  add_typed.settings.project_add_slug_draft |> should.equal("launch-q3")
  add_typed.settings.project_add_slug_touched |> should.equal(False)
  let add_custom =
    add_typed
    |> step(ui.Settings(ui_settings.ProjectAddSlugTyped("custom-slug")))
    |> step(ui.Settings(ui_settings.ProjectAddNameTyped("Renamed Title")))
  add_custom.settings.project_add_slug_draft |> should.equal("custom-slug")
  add_custom.settings.project_add_slug_touched |> should.equal(True)

  // Validation error keeps add form open and highlights the slug field.
  let add_err =
    add_custom
    |> step(
      ui.Settings(
        ui_settings.ProjectCreated(Error(project_registry.DuplicateSlug)),
      ),
    )
  add_err.settings.projects_open |> should.equal(True)
  add_err.settings.project_invalid_field
  |> should.equal(Some(ui_settings.ProjectSlugField))
  let add_err_html = view_string(add_err)
  should_contain(add_err_html, "id=\"add-project-slug-err\"")
  should_contain(add_err_html, "aria-invalid=\"true\"")
  should_contain(
    add_err_html,
    "<small data-lustre-key=\"slug-hint\" class=\"muted\">Lowercase letters, digits, hyphens, or underscores.",
  )
  should_not_contain(add_err_html, "field-hint")

  // Successful create closes form, emits ProjectsChanged, and shows status.
  let #(after_create, _eff, create_sigs) =
    ui_settings.update(
      add_err.settings,
      ui_settings.ProjectCreated(Ok(hostile)),
      test_admin_principal(),
      store_mock.seam(store_mock.start()),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      1000,
    )
  after_create.projects_open |> should.equal(False)
  should.be_true(list.contains(create_sigs, ui_settings.ProjectsChanged))

  // Edit form surfaces immutable slug in the footer summary (not as a disabled
  // input) and rejects blank name inline.
  let edit_err =
    populated
    |> step(ui.Settings(ui_settings.ProjectEditToggled("launch-q3")))
    |> step(
      ui.Settings(ui_settings.ProjectEditSubmitted("launch-q3", "   ", "brief")),
    )
  edit_err.settings.project_edit |> should.equal(Some("launch-q3"))
  edit_err.settings.project_invalid_field
  |> should.equal(Some(ui_settings.ProjectNameField))
  let edit_html = view_string(edit_err)
  should_not_contain(edit_html, "id=\"edit-project-slug\"")
  should_contain(edit_html, "Slug: launch-q3 (immutable) · projects/launch-q3")
  should_contain(edit_html, "id=\"edit-project-name-err\"")
  should_contain(
    edit_html,
    "<small data-lustre-key=\"brief-hint\" class=\"muted\">Edits apply to new threads only;",
  )
  should_not_contain(edit_html, "field-hint")

  // Delete confirmation warns about read-only archival and workspace deletion,
  // using the shared `.confirm-delete` contract + `keep_button`.
  let del_confirm =
    populated
    |> step(ui.Settings(ui_settings.ProjectDeleteRequested("launch-q3")))
  let del_html = view_string(del_confirm)
  should_contain(del_html, "class=\"confirm-delete\"")
  should_contain(del_html, "data-confirm-cancel")
  should_contain(del_html, "Its threads will be archived read-only")
  should_contain(del_html, "projects/launch-q3")
  should_contain(del_html, "Delete project")

  // Settled delete emits ProjectsChanged and ProjectDeleted(slug).
  let #(after_del, _del_eff, del_sigs) =
    ui_settings.update(
      del_confirm.settings,
      ui_settings.ProjectDeletedOk("launch-q3", "Launch Q3"),
      test_admin_principal(),
      store_mock.seam(store_mock.start()),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      process.new_subject(),
      1000,
    )
  after_del.project_confirm |> should.equal(None)
  should.be_true(list.contains(del_sigs, ui_settings.ProjectsChanged))
  should.be_true(list.contains(
    del_sigs,
    ui_settings.ProjectDeleted("launch-q3"),
  ))
}

/// Projects Phase 4 — Sidebar project filter, thread/header badges, and
/// compose-new project picker (`docs/plans/completed/projects.md`).
pub fn projects_sidebar_filter_badges_and_compose_picker_test() {
  let alpha =
    project.Project(
      slug: "alpha",
      name: "Alpha Team",
      brief: "Shared alpha brief",
      archived_at: None,
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    )
  let archived_beta =
    project.Project(
      slug: "beta",
      name: "Beta Archive",
      brief: "",
      archived_at: Some(1_700_000_100),
      created_at: 1_700_000_000,
      updated_at: 1_700_000_100,
    )
  let helper_bot =
    bot.Bot(
      id: "bot_1",
      name: "Helper",
      description: "",
      provider_id: "p1",
      model: "gpt-4o",
      system_prompt: None,
      tools: None,
      mcp_servers: [],
      context_window: None,
      allow_inbound: True,
      workspace_mode: bot.WorkspaceThread,
      workspace_net: bot.NetNone,
      workspace_domains: [],
      skill_mode: bot.SkillsSelected,
      skill_ids: [],
      created_at: 1_700_000_000,
      updated_at: 1_700_000_000,
    )
  let t_alpha =
    thread.ThreadSummary(
      ..summary("t-alpha", False),
      title: "Alpha discussion",
      project_slug: Some("alpha"),
    )
  let t_none =
    thread.ThreadSummary(
      ..summary("t-none", False),
      title: "Solo chat",
      project_slug: None,
    )

  let base =
    new_model()
    |> step(ui.BotsLoaded([helper_bot]))
    |> step(ui.ProjectsLoaded(0, [alpha, archived_beta]))
    |> step(ui.ThreadsLoaded([t_alpha, t_none]))

  // All projects: both rows appear, alpha row & header show project badge.
  let all_html = view_string(base)
  should_contain(all_html, "id=\"project-filter\"")
  should_contain(all_html, "Alpha discussion")
  should_contain(all_html, "Solo chat")
  should_contain(all_html, "class=\"project-badge\"")
  should_contain(all_html, "class=\"project-badge header-project-badge\"")
  should_contain(all_html, ">Alpha Team</span>")

  // FilterNoProject hides project threads from the sidebar list, keeps unassigned threads.
  let no_proj_html =
    base
    |> step(ui.ProjectFilterChanged(ui.FilterNoProject))
    |> view_string
  should_not_contain(no_proj_html, "data-thread-id=\"t-alpha\"")
  should_contain(no_proj_html, "data-thread-id=\"t-none\"")

  // FilterProject("alpha") keeps alpha threads, hides unassigned threads.
  let alpha_filtered =
    base
    |> step(ui.ProjectFilterChanged(ui.FilterProject("alpha")))
  let alpha_html = view_string(alpha_filtered)
  should_contain(alpha_html, "data-thread-id=\"t-alpha\"")
  should_not_contain(alpha_html, "data-thread-id=\"t-none\"")

  // Entering compose-new defaults #project-picker to the active sidebar filter,
  // and excludes archived projects from the compose-new picker.
  let compose =
    alpha_filtered
    |> step(ui.NewThreadToggled)
  compose.create_project |> should.equal(Some("alpha"))
  let compose_html = view_string(compose)
  should_contain(compose_html, "id=\"project-picker\"")
  should_contain(compose_html, "selected value=\"alpha\"")
  // Archived project appears in sidebar filter with "(archived)", NOT in compose picker.
  should_contain(compose_html, "Beta Archive (archived)")
  should_not_contain(compose_html, ">Beta Archive</option>")

  // Explicit "No project" choice in #project-picker survives sidebar filter
  // changes and background ProjectsLoaded refreshes.
  let explicit_none =
    compose
    |> step(ui.CreateProjectChanged(None))
    |> step(ui.ProjectFilterChanged(ui.FilterProject("alpha")))
    |> step(ui.ProjectsLoaded(compose.projects_gen, [alpha, archived_beta]))
  explicit_none.create_project |> should.equal(None)

  // If the selected project becomes archived on refresh, create_project clears.
  let archived_alpha =
    project.Project(..alpha, archived_at: Some(1_700_000_200))
  let after_archive =
    compose
    |> step(ui.ProjectsLoaded(compose.projects_gen, [archived_alpha]))
  after_archive.create_project |> should.equal(None)
}

/// Projects Phase 4 — Read-only archived threads (project deleted):
/// - Hides Restore button in sidebar row and `#archived-bar`.
/// - Shows `"Read-only (project deleted)"` indicator and read-only composer placeholder.
/// - Ordinary archived threads (`read_only: False`) keep their Restore button.
pub fn projects_read_only_archived_thread_ux_test() {
  let deleted_proj_thread =
    thread.ThreadSummary(
      ..summary("t-ro", False),
      title: "Old project thread",
      archived: True,
      project_slug: Some("gone-proj"),
      schedule_id: None,
      read_only: True,
    )
  let ordinary_archived =
    thread.ThreadSummary(
      ..summary("t-arch", False),
      title: "Normal archived thread",
      archived: True,
      project_slug: None,
      schedule_id: None,
      read_only: False,
    )

  let model =
    new_model_with_thread(Some("t-ro"))
    |> step(ui.ThreadsLoaded([deleted_proj_thread, ordinary_archived]))
    |> step(ui.ArchivedToggled)
  let html = view_string(model)
  should_contain(html, "Read-only (project deleted)")
  should_contain(html, "Read-only — project deleted")
  should_contain(html, ">read-only</span>")
  // Header badge falls back to slug when project was deleted.
  should_contain(html, ">gone-proj</span>")
  // Restore button is hidden on #archived-bar for read-only thread,
  // and hidden on t-ro's row (while still present on ordinary_archived's row).
  should_not_contain(html, "id=\"restore-thread\"")
  should_not_contain(html, "Restore Old project thread")
  should_contain(html, "Restore Normal archived thread")

  // Selecting the ordinary archived thread shows Restore in #archived-bar.
  let normal_html =
    model
    |> step(ui.Select("t-arch"))
    |> view_string
  should_contain(normal_html, "id=\"restore-thread\"")
  should_contain(normal_html, "This thread is archived.")

  // Readonly principals also see the sidebar Read-only (project deleted) badge.
  let ro_principal =
    auth.Principal(
      account_id: Some("acct_ro"),
      username: "viewer",
      role: auth.ReadOnly,
      method: auth.SessionCookie("sess_ro"),
    )
  let ro_html =
    ui.Model(..model, principal: ro_principal)
    |> view_string
  should_contain(
    ro_html,
    "class=\"read-only-badge\">Read-only (project deleted)</span>",
  )
}

pub fn skills_panel_hardening_readonly_and_forms_test() {
  let builtin =
    skill.SkillView(
      id: "builtin:nexus-guide",
      source: skill.Builtin,
      read_only: True,
      name: "nexus-guide",
      description: "Built-in guide",
      body: "# Nexus Guide\n\nBody text.",
      bot_count: 1,
      created_at: None,
      updated_at: None,
    )
  let editable =
    skill.SkillView(
      id: "db:code-review",
      source: skill.Db,
      read_only: False,
      name: "code-review",
      description: "Review checklist",
      body: "# Code Review",
      bot_count: 0,
      created_at: Some(1_700_000_000),
      updated_at: Some(1_700_000_000),
    )
  let bundled =
    skill.SkillFileView(
      path: "scripts/check.sh",
      content: "#!/bin/sh\necho ok\n",
      executable: True,
      updated_at: Some(1_700_000_000),
      read_only: False,
    )

  let base =
    new_model()
    |> step(ui.SettingsToggled)
    |> step(ui.Settings(ui_settings.TabSelected(ui_settings.SkillsTab)))
  let loaded =
    base
    |> step(ui.SkillsLoaded(base.skills_gen, [builtin, editable]))

  // 1. Read-only view satisfies the settings_editor_shell contract.
  let ro_html =
    loaded
    |> step(ui.Settings(ui_settings.SkillEditToggled(builtin.id)))
    |> view_string
  should_contain(ro_html, "id=\"view-skill-editor\"")
  should_contain(ro_html, "data-settings-editor=\"true\"")
  should_contain(ro_html, "role=\"region\"")
  should_contain(ro_html, "aria-labelledby=\"view-skill-editor-title\"")
  should_contain(ro_html, "id=\"view-skill-editor-title\"")
  should_contain(ro_html, "data-editor-back=\"true\"")
  should_contain(ro_html, "<span aria-hidden=\"true\">←</span> Back to Skills")
  should_contain(
    ro_html,
    "<h3 class=\"skill-sub-heading\">Instructions (read-only)</h3>",
  )
  should_not_contain(ro_html, "<label>Instructions (read-only)</label>")
  should_contain(ro_html, "class=\"badge\">read-only · built-in</span>")
  should_not_contain(ro_html, "class=\"badge off\">read-only · built-in</span>")
  should_contain(ro_html, "aria-label=\"Skill instructions\"")
  should_contain(ro_html, "tabindex=\"0\"")

  // 2. Add skill form inputs do not override their visible <label> via aria-label.
  let add_html =
    loaded
    |> step(ui.Settings(ui_settings.SkillAddToggled))
    |> view_string
  should_not_contain(add_html, "aria-label=\"New skill slug name\"")
  should_not_contain(add_html, "aria-label=\"New skill description\"")
  should_not_contain(add_html, "aria-label=\"New skill markdown instructions\"")

  // 3. Edit skill + bundled files: opening edit does not trigger a redundant
  //    SkillsChanged reload, and bundled files expose aria-controls,
  //    field_error styling/wiring, and inline delete confirmation.
  let editing =
    loaded
    |> step(ui.Settings(ui_settings.SkillEditToggled(editable.id)))
  editing.skills_gen |> should.equal(loaded.skills_gen)
  let editing_with_files =
    editing
    |> step(
      ui.Settings(ui_settings.SkillFilesLoaded(
        editable.id,
        editing.settings.edit_skill_gen,
        Ok([bundled]),
      )),
    )

  // Expanded file toggle exposes aria-controls="skill-file-editor".
  let expanded_html =
    editing_with_files
    |> step(ui.Settings(ui_settings.SkillFileEditClicked(bundled.path)))
    |> view_string
  should_contain(expanded_html, "aria-expanded=\"true\"")
  should_contain(expanded_html, "aria-controls=\"skill-file-editor\"")
  should_contain(expanded_html, "class=\"badge ok\">+x</span>")
  should_not_contain(expanded_html, "class=\"badge on\">+x</span>")
  should_contain(
    expanded_html,
    "class=\"settings-add-btn\" id=\"add-skill-file\"",
  )
  should_not_contain(expanded_html, "class=\"secondary\"")
  should_contain(expanded_html, "class=\"checkbox-field\"")
  should_not_contain(expanded_html, "aria-label=\"Skill slug name\"")

  // Validation error renders via field_error("skill-file-err", ...) with
  // settings-error styling and links #skill-file-path via aria-invalid/describedby.
  let err_html =
    editing_with_files
    |> step(ui.Settings(ui_settings.SkillFileNewClicked))
    |> step(
      ui.Settings(ui_settings.SkillFileSaved(
        editable.id,
        Error(skill_registry.InvalidPath),
      )),
    )
    |> view_string
  should_contain(err_html, "id=\"skill-file-err\"")
  should_contain(err_html, "class=\"settings-error field-error\"")
  should_contain(err_html, "role=\"alert\"")
  should_contain(err_html, "aria-required=\"true\"")
  should_contain(err_html, "aria-invalid=\"true\"")
  should_contain(err_html, "aria-describedby=\"skill-file-err\"")

  // Delete request opens inline confirmation instead of deleting immediately.
  let confirming =
    editing_with_files
    |> step(ui.Settings(ui_settings.SkillFileDeleteRequested(bundled.path)))
  confirming.settings.skill_file_confirm |> should.equal(Some(bundled.path))
  confirming.settings.pending_op |> should.equal(None)
  let confirm_html = view_string(confirming)
  should_contain(confirm_html, "Delete &quot;scripts/check.sh&quot;?")
  should_contain(confirm_html, "Delete file")

  // Cancelling clears confirmation without deleting.
  let cancelled =
    confirming
    |> step(ui.Settings(ui_settings.SkillFileDeleteCancelled))
  cancelled.settings.skill_file_confirm |> should.equal(None)
  cancelled.settings.skill_files |> list.length |> should.equal(1)

  // Confirming arms DeletingSkillFile.
  let confirmed =
    confirming
    |> step(
      ui.Settings(ui_settings.SkillFileDeleteConfirmed(
        editable.id,
        bundled.path,
      )),
    )
  confirmed.settings.pending_op
  |> should.equal(
    Some(ui_settings.DeletingSkillFile(editable.id, bundled.path)),
  )
}

pub fn skills_page_js_guards_nested_file_editor_and_confirm_delete_test() {
  let html = page.html()
  should_contain(
    html,
    "var modFileEd = aeMod && aeMod.closest ? aeMod.closest('#skill-file-editor') : null;",
  )
  should_contain(
    html,
    "var saveFileBtn = modFileEd.querySelector('#save-skill-file');",
  )
  should_contain(html, "aeEnter.closest('#skill-file-editor')")
  should_contain(html, "var fileEd = ed.querySelector('#skill-file-editor');")
  should_contain(
    html,
    "if (fileEd && isVisible(fileEd) && t && fileEd.contains(t)) {",
  )
  should_contain(
    html,
    "var cancelFileBtn = fileEd.querySelector('#cancel-skill-file');",
  )
  should_contain(
    html,
    "var returnBtn = rowToggle || ed.querySelector('#add-skill-file');",
  )
  should_contain(html, "rowToggle.focus();\n          rowToggle.click();")
  should_contain(html, ".skill-file-item")
  should_contain(html, ".skill-file-actions .ctl.danger-quiet")
  should_contain(html, "#app .mono-input { font-family: ui-monospace")
  should_contain(
    html,
    "#app #save-skill-file { background: var(--pico-primary-background);",
  )
  should_contain(html, "#app .settings-editor h3.skill-sub-heading")
  should_contain(
    html,
    "#app .skill-files-head { display: flex; align-items: center; justify-content: space-between; flex-wrap: wrap; gap: .5rem; }",
  )
  should_contain(html, "#app .skill-file-pre:focus-visible")
  should_contain(html, "#app .skill-file-toggle {\n    min-height: 24px;")
}

/// Clicking "Open thread <id>" in Settings -> Schedules exits Settings into
/// that thread AND refreshes the sidebar thread list, so a thread created by
/// "Run now" while sitting in Settings appears in the sidebar immediately
/// without a page refresh.
pub fn schedule_open_thread_refreshes_sidebar_without_reload_test() {
  let #(registry, providers, bots) =
    start_offline_registries(fn(_) { Ok(Nil) }, fn(_endpoint) {
      Error(openai.Transport("offline test"))
    })
  let assert Ok([first_prov, ..]) = provider_registry.list_providers(providers)
  let assert Ok([first_bot, ..]) = bot_registry.list_bots(bots)

  // Seed one initial thread before the UI connects.
  let assert Ok(_existing) =
    thread_registry.create(
      registry,
      thread_registry.NewThread(
        provider_id: first_prov.id,
        model: "smart",
        system_prompt: None,
        bot_id: first_bot.id,
        toolset: None,
        mcp_servers: [],
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: None,
        title: "Existing chat",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )

  let #(runtime, client) = boot_create_runtime(registry, providers, bots)
  let _ = collect_until_quiet(client, 10, 10, "")

  // Navigate to Settings -> Schedules.
  lustre.send(to: runtime, message: lustre.dispatch(ui.SettingsToggled))
  lustre.send(
    to: runtime,
    message: lustre.dispatch(
      ui.Settings(ui_settings.TabSelected(ui_settings.SchedulesTab)),
    ),
  )
  let _ = collect_until_quiet(client, 10, 10, "")

  // Simulate clicking "Run now": the schedule runner creates a new thread
  // directly in the registry while the user sits on the Schedules tab.
  let assert Ok(sched_summary) =
    thread_registry.create(
      registry,
      thread_registry.NewThread(
        provider_id: first_prov.id,
        model: "smart",
        system_prompt: None,
        bot_id: first_bot.id,
        toolset: None,
        mcp_servers: [],
        parent_thread_id: None,
        project_slug: None,
        project_brief: None,
        schedule_id: Some("sch1"),
        title: "Nightly backup — 2026-05-01 09:00",
        context_window: None,
        workspace_mode: bot.WorkspaceThread,
        workspace_net: bot.NetNone,
        workspace_domains: [],
        skill_mode: bot.SkillsSelected,
        skill_ids: [],
      ),
    )

  // Click "Open thread <id>" in the schedule run history.
  lustre.send(
    to: runtime,
    message: lustre.dispatch(
      ui.Settings(
        ui_settings.SchedulesMsg(settings_schedules.OpenThreadClicked(
          sched_summary.id,
        )),
      ),
    ),
  )

  let patches = collect_until_quiet(client, 15, 20, "")
  should_contain(patches, "Nightly backup — 2026-05-01 09:00")
  should_contain(patches, "Existing chat")
}

/// Opening a scheduled thread from Settings bumps `threads_gen` so an older
/// in-flight `ThreadsRefreshed` snapshot captured before the click cannot
/// overwrite the selection or drop the newly opened thread.
pub fn schedule_open_thread_bumps_threads_gen_against_stale_refresh_test() {
  let old = summary("s-old", False)
  let sched =
    thread.ThreadSummary(
      ..summary("s4", False),
      title: "Scheduled run",
      schedule_id: Some("sch1"),
    )
  let in_settings =
    new_model()
    |> step(ui.ThreadsLoaded([old]))
    |> step(ui.SettingsToggled)
  let pre_gen = in_settings.threads_gen

  let opened =
    in_settings
    |> step(
      ui.Settings(
        ui_settings.SchedulesMsg(settings_schedules.OpenThreadClicked("s4")),
      ),
    )
  opened.view |> should.equal(ui.ChatView)
  opened.selected |> should.equal(Some("s4"))
  should.be_true(opened.threads_gen > pre_gen)

  // Stale refresh predating the click is discarded (selection stays on s4).
  let after_stale = step(opened, ui.ThreadsRefreshed(pre_gen, [old]))
  after_stale.selected |> should.equal(Some("s4"))

  // Fresh refresh carrying the current generation populates the sidebar with s4.
  let after_fresh =
    step(after_stale, ui.ThreadsRefreshed(opened.threads_gen, [sched, old]))
  after_fresh.selected |> should.equal(Some("s4"))
  list.any(after_fresh.threads, fn(t) { t.id == "s4" }) |> should.be_true
}
