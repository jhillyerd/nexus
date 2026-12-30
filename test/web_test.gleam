//// Offline tests for the pure halves of the web layer: auth, route
//// metadata, JSON wire formats, and safe page rendering.

import gleam/http.{Delete, Get, Patch, Post}

import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import glopenai/chat
import nexus/llm/provider
import nexus/llm/provider_registry
import nexus/thread
import nexus/thread/thread_registry
import nexus/thread/transcript
import nexus/ui/auth_page
import nexus/ui/page as nexus_page
import nexus/ui/runtime as ui_runtime
import nexus/web

pub fn auth_via_bearer_header_test() {
  let req =
    request.new()
    |> request.set_header("authorization", "Bearer sekrit")
  web.bearer_authorized(req, Some("sekrit")) |> should.be_true
  web.bearer_authorized(req, Some("wrong")) |> should.be_false
  web.bearer_authorized(req, None) |> should.be_false
}

pub fn auth_rejects_query_param_token_test() {
  // Phase 1 auth removes ?token= query-string auth from browser and API routes.
  let assert Ok(req) = request.to("http://127.0.0.1:8080/ws?token=sekrit")
  web.bearer_authorized(req, Some("sekrit")) |> should.be_false
}

pub fn auth_missing_is_rejected_test() {
  web.bearer_authorized(request.new(), Some("sekrit")) |> should.be_false
  let req = request.new() |> request.set_header("authorization", "Bearer wrong")
  web.bearer_authorized(req, Some("sekrit")) |> should.be_false
}

pub fn cookie_parsing_prefers_host_prefix_test() {
  let req =
    request.new()
    |> request.set_header(
      "cookie",
      "other=1; nexus_session=plain_tok; __Host-nexus_session=host_tok",
    )
  web.session_cookie_token(req) |> should.equal(Some("host_tok"))

  let req_plain =
    request.new()
    |> request.set_header("cookie", "nexus_session=plain_tok; foo=bar")
  web.session_cookie_token(req_plain) |> should.equal(Some("plain_tok"))

  web.session_cookie_token(request.new()) |> should.equal(None)
}

pub fn models_json_test() {
  let data = json.to_string(web.models_json(["alias-a", "alias-b"]))
  data
  |> should.equal("{\"models\":[\"alias-a\",\"alias-b\"]}")
}

pub fn threads_json_test() {
  let sample =
    thread.MetricSample(
      outcome: thread.Failed,
      ttft_ms: None,
      duration_ms: 25,
      token_deltas: 1,
      prompt_tokens: None,
      cached_tokens: None,
      stopped_chars: None,
      failure_reason: Some("upstream"),
    )
  let summary =
    thread.ThreadSummary(
      id: "s-2",
      provider_id: "p1",
      model: "alias-b",
      title: "renamed by hand",
      title_source: thread.ManualTitle,
      pinned: True,
      tags: ["work", "notes"],
      archived: False,
      bot_id: None,
      project_slug: None,
      schedule_id: None,
      read_only: False,
      toolset: ["bash", "read_file"],
      skills: [],
      message_count: 4,
      streaming: True,
      created_at: 1_729_000_000,
      last_active_at: 1_729_003_600,
      metrics: [sample],
    )
  let data = json.to_string(web.threads_json([summary]))
  should.be_true(string.contains(data, "\"threads\":["))
  should.be_true(string.contains(data, "\"id\":\"s-2\""))
  // The pinned provider is part of the summary wire shape (multi-provider
  // §11): the id is the stable key — display names resolve caller-side.
  should.be_true(string.contains(data, "\"provider_id\":\"p1\""))
  should.be_true(string.contains(data, "\"model\":\"alias-b\""))
  should.be_true(string.contains(data, "\"message_count\":4"))
  should.be_true(string.contains(data, "\"streaming\":true"))
  should.be_true(string.contains(data, "\"outcome\":\"failed\""))
  should.be_true(string.contains(data, "\"failure_reason\":\"upstream\""))
  // M3 organization metadata rides beside the transcript.
  should.be_true(string.contains(data, "\"title\":\"renamed by hand\""))
  should.be_true(string.contains(data, "\"title_source\":\"manual\""))
  should.be_true(string.contains(data, "\"pinned\":true"))
  should.be_true(string.contains(data, "\"tags\":[\"work\",\"notes\"]"))
  should.be_true(string.contains(data, "\"archived\":false"))
  should.be_true(string.contains(data, "\"created_at\":1729000000"))
  should.be_true(string.contains(data, "\"last_active_at\":1729003600"))
  should.be_true(string.contains(
    data,
    "\"created_at_rfc3339\":\"2024-10-15T13:46:40Z\"",
  ))
  should.be_true(string.contains(
    data,
    "\"last_active_rfc3339\":\"2024-10-15T14:46:40Z\"",
  ))
  // Bots plan P1: provenance rides the same wire shape — null for plain
  // creates, the bot id when the thread was started from one.
  should.be_true(string.contains(data, "\"bot_id\":null"))
  should.be_true(string.contains(data, "\"toolset\":[\"bash\",\"read_file\"]"))
  let from_bot =
    thread.ThreadSummary(..summary, id: "s-3", bot_id: Some("b1"), toolset: [])
  let bot_data = json.to_string(web.threads_json([from_bot]))
  should.be_true(string.contains(bot_data, "\"bot_id\":\"b1\""))
  should.be_true(string.contains(bot_data, "\"toolset\":[]"))
}

pub fn thread_state_json_test() {
  // A full turn cycle: human send (stamped), reasoned assistant text,
  // a tool-call round, and a FAILED tool result (sidecar records it).
  let t =
    transcript.new("alias-x", "you are helpful")
    |> transcript.append_user("what is up")
    |> transcript.stamp(1000)
    |> transcript.append_assistant_with_reasoning(
      "let me check",
      Some("thought hard"),
    )
    |> transcript.stamp(2000)
    |> transcript.append_assistant_tool_calls(
      None,
      calls: [#("c1", "http_fetch", "{\"url\":\"https://x.test\"}")],
      reasoning: None,
    )
    |> transcript.append_tool_result(
      tool_call_id: "c1",
      content: "connection refused",
      ok: False,
    )
  let status =
    thread.ThreadStatus(
      model: "alias-x",
      message_count: 5,
      streaming: False,
      metrics: [],
      last_commit_at: 2000,
    )
  let inspect =
    thread.ThreadInspect(
      status: status,
      transcript: t,
      live_turn: None,
      usage: thread.ContextUsage(
        tokens: 4200,
        source: thread.Measured,
        context_window: Some(65_536),
        last_prompt_tokens: Some(4100),
        last_cached_tokens: Some(3900),
        bytes_per_token: 3.75,
      ),
      compacting: False,
    )
  let data =
    json.to_string(web.thread_state_json(
      summary_with_archived("s-2", False),
      inspect,
    ))

  // Shape: summary passthrough + status + usage + compacting + compactions + committed transcript + idle.
  should.be_true(string.contains(data, "\"summary\":{\"id\":\"s-2\""))
  should.be_true(string.contains(data, "\"status\":{\"model\":\"alias-x\""))
  should.be_true(string.contains(data, "\"context_window\":65536"))
  should.be_true(string.contains(data, "\"usage\":{\"tokens\":4200"))
  should.be_true(string.contains(data, "\"source\":\"measured\""))
  should.be_true(string.contains(data, "\"last_prompt_tokens\":4100"))
  should.be_true(string.contains(data, "\"last_cached_tokens\":3900"))
  should.be_true(string.contains(data, "\"compacting\":false"))
  should.be_true(string.contains(data, "\"compactions\":[]"))
  should.be_true(string.contains(data, "\"message_count\":5"))
  should.be_true(string.contains(data, "\"last_commit_at\":2000"))
  should.be_true(string.contains(data, "\"live_turn\":null"))

  // Every message row: chronological seq (0 = system prompt) rides the
  // sidecar block after role/content, exactly as encoded.
  should.be_true(string.contains(
    data,
    "\"role\":\"system\",\"content\":\"you are helpful\",\"seq\":0",
  ))
  should.be_true(string.contains(
    data,
    "\"role\":\"user\",\"content\":\"what is up\",\"seq\":1",
  ))
  should.be_true(string.contains(data, "\"stamped_at\":1000"))
  // Absence IS the human case for the origin sidecar.
  should.be_true(string.contains(data, "\"origin\":null"))
  should.be_true(string.contains(
    data,
    "\"role\":\"assistant\",\"content\":\"let me check\",\"reasoning\":\"thought hard\",\"tool_calls\":null,\"seq\":2",
  ))
  // The tool-call assistant row: content null (calls only), the call's
  // id/name/arguments verbatim, sidecars stamped at the flush.
  should.be_true(string.contains(
    data,
    "\"role\":\"assistant\",\"content\":null,\"reasoning\":null,\"tool_calls\":[{\"id\":\"c1\",\"name\":\"http_fetch\",\"arguments\":",
  ))
  should.be_true(string.contains(
    data,
    "\"arguments\":\"{\\\"url\\\":\\\"https://x.test\\\"}\"",
  ))
  should.be_true(string.contains(
    data,
    "\"role\":\"tool\",\"tool_call_id\":\"c1\",\"content\":\"connection refused\",\"is_error\":true,\"seq\":4",
  ))

  // Mid-turn: the live mirror rides as its own object with the pending
  // (uncommitted) stream buffers beside the finished rounds.
  let live =
    thread.LiveTurn(
      view: t,
      text: "still streaming",
      reasoning: "still thinking",
    )
  let live_data =
    web.thread_state_json(
      summary_with_archived("s-2", False),
      thread.ThreadInspect(..inspect, live_turn: Some(live)),
    )
    |> json.to_string
  should.be_true(string.contains(live_data, "\"live_turn\":{\"rounds\":["))
  should.be_true(string.contains(
    live_data,
    "\"pending_text\":\"still streaming\"",
  ))
  should.be_true(string.contains(
    live_data,
    "\"pending_reasoning\":\"still thinking\"",
  ))

  // Compaction checkpoints & compacting flag are exposed on the state dump.
  let cp =
    transcript.Compaction(
      cutoff_index: 3,
      summary: "Compacted summary",
      roster_snapshot: Some("Attached environments: workspace."),
      focus: Some("focus note"),
      trigger: transcript.ManualCompact,
      before_tokens: Some(4200),
      after_tokens: Some(900),
      created_at: 2100,
    )
  let compacted_data =
    web.thread_state_json(
      summary_with_archived("s-2", False),
      thread.ThreadInspect(
        ..inspect,
        transcript: transcript.apply_compaction(t, cp),
        compacting: True,
      ),
    )
    |> json.to_string
  should.be_true(string.contains(compacted_data, "\"compacting\":true"))
  should.be_true(string.contains(
    compacted_data,
    "\"compactions\":[{\"cutoff_index\":3,\"summary\":\"Compacted summary\"",
  ))
  should.be_true(string.contains(compacted_data, "\"trigger_kind\":\"manual\""))
  should.be_true(string.contains(compacted_data, "\"before_tokens\":4200"))
  should.be_true(string.contains(compacted_data, "\"after_tokens\":900"))
}

pub fn state_dump_unreachable_message_shapes_test() {
  // The codec shapes nexus never constructs (every append_* builds the
  // text variant) are pinned here instead of in a transcript, because
  // Transcript's append surface can't build them: `chat_message_json` is
  // exported pure exactly for this. A glopenai upgrade that changes
  // these rows' rendering fails here instead of silently reshaping the
  // dump.
  let t = transcript.new("alias-x", "system")
  let developer =
    web.chat_message_json(
      t,
      4,
      chat.DeveloperMessage(
        content: chat.DeveloperTextContent("nope"),
        name: None,
      ),
    )
    |> json.to_string
  should.be_true(string.contains(developer, "\"role\":\"developer\""))
  should.be_true(string.contains(developer, "\"seq\":4"))
  // No content key: the shape never occurs, so nothing is claimed.
  should.be_false(string.contains(developer, "content"))

  let parts =
    web.chat_message_json(
      t,
      5,
      chat.UserMessage(content: chat.UserPartsContent([]), name: None),
    )
    |> json.to_string
  should.be_true(string.contains(parts, "\"role\":\"user\""))
  should.be_true(string.contains(parts, "\"seq\":5"))
  should.be_false(string.contains(parts, "content"))
}

pub fn auto_title_test() {
  // Short message: trimmed, whitespace collapsed, no ellipsis.
  thread_registry.title_from_first_message("  hello   there  ")
  |> should.equal("hello there")
  thread_registry.title_from_first_message("line one\nline two\tand\r\ntabs")
  |> should.equal("line one line two and tabs")
  // Truncation at 60 characters with an ellipsis.
  let long = string.repeat("ab ", 50)
  let titled = thread_registry.title_from_first_message(long)
  should.be_true(string.length(titled) == 61)
  should.be_true(string.ends_with(titled, "…"))
  // The collapsed prefix survives intact.
  should.be_true(string.starts_with(titled, "ab ab ab"))
}

pub fn filter_archived_test() {
  let active = summary_with_archived("s-1", False)
  let archived = summary_with_archived("s-2", True)
  let all = [active, archived]
  web.filter_archived(all, False) |> should.equal([active])
  web.filter_archived(all, True) |> should.equal([archived])
}

fn summary_with_archived(id: String, archived: Bool) -> thread.ThreadSummary {
  thread.ThreadSummary(
    id: id,
    provider_id: "p1",
    model: "alias-b",
    title: "",
    title_source: thread.AutoTitle,
    pinned: False,
    tags: [],
    archived: archived,
    bot_id: None,
    project_slug: None,
    schedule_id: None,
    read_only: False,
    toolset: [],
    skills: [],
    message_count: 0,
    streaming: False,
    created_at: 0,
    last_active_at: 0,
    metrics: [],
  )
}

pub fn patch_body_decoders_test() {
  // Present keys decode; absent keys stay None (untouched).
  let assert Ok(full) =
    web.parse_patch_json(
      "{\"title\":\"new name\",\"pinned\":true,\"tags\":[\"a\",\"b\"],\"archived\":false}",
    )
  should.equal(full.title, Some("new name"))
  should.equal(full.pinned, Some(True))
  should.equal(full.tags, Some(["a", "b"]))
  should.equal(full.archived, Some(False))

  let assert Ok(partial) = web.parse_patch_json("{\"pinned\":true}")
  should.equal(partial.title, None)
  should.equal(partial.tags, None)

  // Explicit nulls read as absent.
  let assert Ok(nulled) = web.parse_patch_json("{\"title\":null}")
  should.equal(nulled.title, None)

  // Wrong types still fail loudly.
  web.parse_patch_json("{\"pinned\":\"yes\"}") |> should.equal(Error(Nil))
  web.parse_patch_json("not json") |> should.equal(Error(Nil))
}

pub fn request_body_decoders_test() {
  web.parse_text_json("{\"text\":\"hello\"}")
  |> should.equal(Ok("hello"))
  // POST /threads pins provider + model (multi-provider §11), or names
  // a bot (bots plan P1). The decoder is TOTAL over the field shapes —
  // blanks are the ROUTE's 400s ("empty provider"/"empty model"), not
  // decode failures, so the bot body parses with the same decoder.
  web.parse_create_json("{\"provider\":\"p1\",\"model\":\"alias-a\"}")
  |> should.equal(
    Ok(web.PlainCreate(provider: "p1", model: "alias-a", tools: None)),
  )
  web.parse_text_json("{\"model\":\"alias-a\"}")
  |> should.equal(Error(Nil))
  web.parse_create_json("{\"model\":\"alias-a\"}")
  |> should.equal(
    Ok(web.PlainCreate(provider: "", model: "alias-a", tools: None)),
  )
  web.parse_create_json("{\"provider\":\"p1\"}")
  |> should.equal(Ok(web.PlainCreate(provider: "p1", model: "", tools: None)))
  // The create-from-bot shape, and its conflict with provider/model —
  // the conflict rule is about KEYS, so a blank provider/model value
  // still conflicts (presence-aware classification).
  web.parse_create_json("{\"bot\":\"b1\"}")
  |> should.equal(Ok(web.BotCreate("b1")))
  web.parse_create_json("{\"bot\":\"b1\",\"model\":\"alias-a\"}")
  |> should.equal(Ok(web.ConflictingCreate))
  web.parse_create_json("{\"bot\":\"b1\",\"provider\":\"\"}")
  |> should.equal(Ok(web.ConflictingCreate))
  web.parse_create_json("{\"bot\":\"b1\",\"provider\":\"\",\"model\":\"\"}")
  |> should.equal(Ok(web.ConflictingCreate))
  // `tools` alongside `bot` is the same quiet-override conflict (cubic
  // PR review): the bot's toolset wins or the request refuses — an
  // explicit null is fine (it is the default sentinel).
  web.parse_create_json("{\"bot\":\"b1\",\"tools\":[\"bash\"]}")
  |> should.equal(Ok(web.ConflictingCreate))
  web.parse_create_json("{\"bot\":\"b1\",\"tools\":null}")
  |> should.equal(Ok(web.BotCreate("b1")))
  // An explicit JSON null is NOT absent (coderabbit review, PR #87):
  // the null fails the decode — the whole body 400s — instead of
  // blurring {"bot": null} into a plain create or {"bot": "b1",
  // "provider": null} into a bot create. Send the key with a string
  // or omit it.
  web.parse_create_json(
    "{\"bot\":null,\"provider\":\"p1\",\"model\":\"alias-a\"}",
  )
  |> should.equal(Error(Nil))
  web.parse_create_json("{\"bot\":\"b1\",\"provider\":null}")
  |> should.equal(Error(Nil))
  web.parse_create_json("not json")
  |> should.equal(Error(Nil))
}

pub fn provider_body_decoders_test() {
  // Create: name + base_url required, api_key optional (keyless).
  let assert Ok(full) =
    web.parse_provider_create_json(
      "{\"name\":\"Bifrost\",\"base_url\":\"https://gw.test/v1/\",\"api_key\":\"sk-1\"}",
    )
  should.equal(full.name, "Bifrost")
  should.equal(full.api_key, Some("sk-1"))
  let assert Ok(keyless) =
    web.parse_provider_create_json(
      "{\"name\":\"Ollama\",\"base_url\":\"http://127.0.0.1:11434/v1\"}",
    )
  should.equal(keyless.api_key, None)
  // Explicit null api_key reads as keyless.
  let assert Ok(nulled) =
    web.parse_provider_create_json(
      "{\"name\":\"x\",\"base_url\":\"https://x.test/v1\",\"api_key\":null}",
    )
  should.equal(nulled.api_key, None)
  web.parse_provider_create_json("{\"name\":\"x\"}")
  |> should.equal(Error(Nil))
  web.parse_provider_create_json("{\"base_url\":\"https://x.test/v1\"}")
  |> should.equal(Error(Nil))
  web.parse_provider_create_json("not json")
  |> should.equal(Error(Nil))

  // Patch: present keys decode; absent and explicit-null keys keep.
  let assert Ok(patch) =
    web.parse_provider_patch_json(
      "{\"name\":\"y\",\"base_url\":\"https://y.test/v1\",\"api_key\":\"sk-2\",\"enabled\":false}",
    )
  should.equal(patch.name, Some("y"))
  should.equal(patch.base_url, Some("https://y.test/v1"))
  should.equal(patch.api_key, Some("sk-2"))
  should.equal(patch.enabled, Some(False))
  let assert Ok(partial) = web.parse_provider_patch_json("{\"enabled\":true}")
  should.equal(partial.name, None)
  should.equal(partial.base_url, None)
  should.equal(partial.api_key, None)
  should.equal(partial.enabled, Some(True))
  let assert Ok(nulled_patch) =
    web.parse_provider_patch_json("{\"name\":null,\"api_key\":null}")
  should.equal(nulled_patch.name, None)
  should.equal(nulled_patch.api_key, None)
  web.parse_provider_patch_json("{\"enabled\":\"yes\"}")
  |> should.equal(Error(Nil))
  web.parse_provider_patch_json("[]") |> should.equal(Error(Nil))
}

pub fn providers_json_test() {
  let p =
    provider.Provider(
      id: "p1",
      name: "Bifrost",
      base_url: "https://gw.test/v1",
      dialect: "openai",
      enabled: True,
      has_key: True,
      created_at: 1_729_000_000,
      updated_at: 1_729_003_600,
    )
  let data = json.to_string(web.providers_json([p]))
  should.be_true(string.contains(data, "\"providers\":["))
  should.be_true(string.contains(data, "\"id\":\"p1\""))
  should.be_true(string.contains(data, "\"name\":\"Bifrost\""))
  should.be_true(string.contains(data, "\"base_url\":\"https://gw.test/v1\""))
  should.be_true(string.contains(data, "\"dialect\":\"openai\""))
  should.be_true(string.contains(data, "\"enabled\":true"))
  should.be_true(string.contains(data, "\"has_key\":true"))
  should.be_true(string.contains(data, "\"created_at\":1729000000"))
  should.be_true(string.contains(data, "\"updated_at\":1729003600"))
  should.be_true(string.contains(
    data,
    "\"created_at_rfc3339\":\"2024-10-15T13:46:40Z\"",
  ))
  should.be_true(string.contains(
    data,
    "\"updated_at_rfc3339\":\"2024-10-15T14:46:40Z\"",
  ))
  // The masked record cannot carry key material — and the wire shape has
  // no field for it either.
  should.be_false(string.contains(data, "api_key"))
  should.be_false(string.contains(data, "encrypted"))
}

/// The registry's closed error vocabulary maps onto the plan's §11
/// statuses with `describe`'s fixed text.
pub fn registry_error_fields_test() {
  web.registry_error_fields(provider_registry.Unknown)
  |> should.equal(#(404, "unknown provider"))
  web.registry_error_fields(provider_registry.Disabled)
  |> should.equal(#(400, "provider is disabled"))
  web.registry_error_fields(provider_registry.InvalidName)
  |> should.equal(#(
    400,
    "Provider name can't be blank (must be non-empty after trimming)",
  ))
  web.registry_error_fields(provider_registry.InvalidBaseUrl)
  |> should.equal(#(
    400,
    "Provider base URL can't be blank (should be the OpenAI-compatible base ending in /v1)",
  ))
  web.registry_error_fields(provider_registry.DuplicateName)
  |> should.equal(#(409, "provider name already exists"))
  web.registry_error_fields(provider_registry.StillReferenced)
  |> should.equal(#(
    409,
    "provider is still pinned by threads or bots; disable it instead",
  ))
  web.registry_error_fields(provider_registry.DecryptFailed)
  |> should.equal(#(
    500,
    "decryption failed: wrong key, provider, or tampered data",
  ))
  web.registry_error_fields(provider_registry.KeyOperationFailed)
  |> should.equal(#(500, "provider key operation failed"))
  // Store/list failures surface their sanitized text with 502.
  web.registry_error_fields(provider_registry.StoreFailed("store down"))
  |> should.equal(#(502, "store down"))
  web.registry_error_fields(provider_registry.ModelsFailed(
    "model list failed: HTTP 503",
  ))
  |> should.equal(#(502, "model list failed: HTTP 503"))
}

pub fn protected_route_matrix_test() {
  [
    #(Get, []),
    // The thread app view (shareable /threads/<id> URLs) sits behind the
    // same gate as `/`.
    #(Get, ["threads", "s-1"]),
    #(Get, ["threads"]),
    #(Post, ["threads"]),
    #(Post, ["threads", "s-1", "send"]),
    #(Post, ["threads", "s-1", "stop"]),
    // The /threads/<id>/state debug dump sits behind the same gate.
    #(Get, ["threads", "s-1", "state"]),
    // M3 organization: metadata + deletion sit behind the same gate.
    #(Patch, ["threads", "s-1"]),
    #(Delete, ["threads", "s-1"]),
    // P4: the whole provider management surface (§11 — all provider
    // routes require NEXUS_UI_TOKEN when set).
    #(Get, ["providers"]),
    #(Post, ["providers"]),
    #(Get, ["providers", "p-1", "models"]),
    #(Patch, ["providers", "p-1"]),
    #(Delete, ["providers", "p-1"]),
    // M3: the Lustre client runtime asset and the WebSocket transport sit
    // behind the same auth gate as the page itself.
    #(Get, ["lustre", "runtime.mjs"]),
    #(Get, ["ws"]),
    // Node pairing rows (environments 2b-3): member/admin surface.
    #(Get, ["nodes"]),
    #(Post, ["nodes"]),
    #(Delete, ["nodes", "n-1"]),
    // MCP OAuth 2.1 browser authorization routes (admin-only).
    #(Get, ["mcp", "home-assistant", "oauth", "start"]),
    #(Get, ["mcp", "oauth", "callback"]),
  ]
  |> list.each(fn(route) {
    let #(method, segments) = route
    web.requires_auth(method, segments) |> should.be_true
  })
  web.requires_auth(Get, ["healthz"]) |> should.be_false
  // Public auth routes and vendored Pico stylesheet (needed by /setup & /login).
  web.requires_auth(Get, ["css", "pico.min.css"]) |> should.be_false
  web.requires_auth(Get, ["setup"]) |> should.be_false
  web.requires_auth(Post, ["setup"]) |> should.be_false
  web.requires_auth(Get, ["login"]) |> should.be_false
  web.requires_auth(Post, ["login"]) |> should.be_false
  web.requires_auth(Post, ["logout"]) |> should.be_false
  web.requires_auth(Get, ["nope"]) |> should.be_false
  // GET /models was removed at the P3 hard cut (no default provider);
  // an unknown path stays unprotected-but-404 like before.
  web.requires_auth(Get, ["models"]) |> should.be_false
  web.requires_auth(Delete, ["models"]) |> should.be_false
  // /node/ws is NOT UI-token-guarded: it authenticates with its own
  // node token against the node table (pre-upgrade, plain statuses).
  web.requires_auth(Get, ["node", "ws"]) |> should.be_false
  // The pairing exchange (tui-pairing plan) is likewise UNGUARDED: its
  // auth is the pairing code — an unauthenticated mint of a node
  // credential, answered as plain statuses (the /node/ws precedent).
  web.requires_auth(Post, ["nodes", "pair"]) |> should.be_false
  // Public Client ID Metadata Document (mcp-oauth plan §3): fetched by remote
  // OAuth authorization servers and contains no secrets.
  web.requires_auth(Get, ["oauth", "client.json"]) |> should.be_false
}

pub fn oauth_error_html_escapes_untrusted_text_test() {
  let html =
    auth_page.oauth_error_html(
      "MCP OAuth <err>",
      "bad <script>alert('xss')</script> & \"quote\"",
    )
  should.be_false(string.contains(html, "<script>"))
  should.be_true(string.contains(
    html,
    "&lt;script&gt;alert(&#39;xss&#39;)&lt;/script&gt;",
  ))
  should.be_true(string.contains(html, "&amp; &quot;quote&quot;"))
  should.be_true(string.contains(html, "href=\"/css/pico.min.css\""))
  should.be_false(string.contains(html, "https://"))
  should.be_false(string.contains(html, "http://"))
}

pub fn m3_page_hosts_server_component_test() {
  let html = nexus_page.html()
  should.be_false(string.contains(html, "innerHTML"))
  should.be_true(string.contains(html, "<lustre-server-component"))
  should.be_true(string.contains(html, "route=\"/ws\""))
  should.be_true(string.contains(html, "/lustre/runtime.mjs\""))
  should.be_true(string.contains(html, "type=\"module\""))
  // Styling is the vendored, self-hosted Pico baseline (never a CDN link).
  should.be_true(string.contains(
    html,
    "<link rel=\"stylesheet\" href=\"/css/pico.min.css\">",
  ))
  // The stylesheet precedes the inline overrides in the head: the client
  // runtime adopts document stylesheets in document order into the shadow
  // root, so Pico is the baseline and css() overrides it.
  should.be_true(string.contains(html, "/css/pico.min.css\">\n<style>"))
  // Phase 1 auth: clean cookie-authenticated URLs, no `?token=` query params
  // or embedded bearer tokens in JavaScript.
  should.be_false(string.contains(html, "?token="))
  should.be_false(string.contains(html, "Bearer"))
}

/// The connection dot must be driven client-side: a dropped backend cannot
/// deliver the "off" render, so the page mirrors the client runtime's own
/// `lustre:close` / `lustre:connect` events onto the dot.
pub fn m3_page_indicator_script_test() {
  let html = nexus_page.html()
  should.be_true(string.contains(html, "lustre:close"))
  should.be_true(string.contains(html, "lustre:connect"))
  // It toggles the dot classes the server-rendered stylesheet knows.
  should.be_true(string.contains(html, "'dot off'"))
  should.be_true(string.contains(html, "'dot live'"))
  // It reaches the dot through the open shadow root, not innerHTML.
  should.be_true(string.contains(html, "getElementById('status')"))
  // The F8 label is the dot's text twin and flips with the same events.
  should.be_true(string.contains(html, "getElementById('status-label')"))
  should.be_true(string.contains(html, "'connected'"))
  should.be_true(string.contains(html, "'offline'"))
  should.be_false(string.contains(html, "innerHTML"))
}

pub fn m3_page_autoscroll_script_test() {
  let html = nexus_page.html()
  should.be_true(string.contains(html, "getElementById('log')"))
  should.be_true(string.contains(html, "getElementById('jump-latest')"))
  // Streaming grows text nodes in place, so the observer must watch
  // characterData, and thread switches ride #layout[data-selected].
  should.be_true(string.contains(html, "characterData: true"))
  // Both shell scripts watch data-selected (thread_js persists the
  // selection and mirrors it into the address bar, the autoscroll script
  // force-jumps on a switch) — count it so this test fails if the
  // autoscroll half silently loses its observer, which a plain contains
  // would never catch. (string.split yields occurrences + 1.)
  string.split(html, "attributeFilter: ['data-selected']")
  |> list.length
  |> should.equal(3)
  // The hidden-button CSS hook exists, and the scroll is inert and
  // exact — never the old repo's overshoot.
  should.be_true(string.contains(html, "#jump-latest[hidden]"))
  should.be_false(string.contains(html, "scrollHeight + 1000"))
  should.be_false(string.contains(html, "innerHTML"))
  // A scrollTop drop only counts as a drag when the content did NOT
  // shrink: the bubble -> chips -> bubble transition collapses blocks
  // (the thinking chip at commit, a tool card on completion), and the
  // browser's clamp from that shrink lands below the last set with no
  // user gesture. Without the scrollHeight half of the guard the
  // script reads the clamp as a drag, unpins, and following dies for
  // the rest of the turn.
  should.be_true(string.contains(html, "lastSetHeight"))
  should.be_true(string.contains(html, "lastSetClientHeight"))
  should.be_true(string.contains(html, "log.scrollTop < lastSetTop - grow - 4"))
  should.be_true(string.contains(html, "log.scrollHeight >= lastSetHeight - 4"))
  // Client-height growth (viewport taller, composer shrink) clamps scrollTop
  // downward with scrollHeight unchanged, and #log can resize without a window
  // resize event — both dragged() and a ResizeObserver on #log handle it, and
  // onScroll refreshes the baseline whenever a clamp lands at the bottom.
  should.be_true(string.contains(html, "new ResizeObserver("))
  should.be_true(string.contains(html, "}).observe(log);"))
  should.be_true(string.contains(html, "if (pinned && fromBottom <= 4)"))
  // The live thinking block's body is a scroll container of its own (the
  // 40vh cap in css() — the two must agree, or the follow targets
  // nothing): past the cap the trace streams in below the body's fold
  // while #log stops growing, so the script follows the body too, on its
  // own pin — the call sits OUTSIDE the log's `if (pinned)` guard, so
  // reading back through the conversation never freezes the trace.
  should.be_true(string.contains(
    html,
    "details.turn.reasoning.live > .reasoning-body",
  ))
  should.be_true(string.contains(html, "max-height: 40vh; overflow-y: auto;"))
  should.be_true(string.contains(
    html,
    "if (pinned) toBottom();\n      followBody(false);",
  ))
  // The body's pin is tracked from its own scroll events (scroll does
  // not bubble: a capture listener on the shadow root), a forced jump
  // re-pins it with the log, and reopening the live block follows again.
  should.be_true(string.contains(html, "onBodyScroll(t)"))
  string.split(html, "followBody(true)")
  |> list.length
  |> should.equal(3)
  // A wheel-up a nested scroll container takes (the trace, an opened
  // reasoning or compaction block) scrolls THAT container — chaining
  // hands #log the gesture only at its top — so it must not unpin the
  // log; an unguarded `if (e.deltaY < 0) unpin()` read it as one. The
  // wheel flavor passes `applied`: a passive listener runs after the
  // compositor scrolled, so the container's own position is ambiguous
  // at 0 and the log's position decides.
  should.be_true(string.contains(
    html,
    "e.deltaY < 0 && !nestedScroll(e.target, false, true)",
  ))
  should.be_true(string.contains(
    html,
    "return !(log.scrollTop < lastSetTop - 4);",
  ))
  should.be_false(string.contains(html, "if (e.deltaY < 0) unpin();"))
  // Observable pin state on both #log and the live .reasoning-body lets
  // browser tests assert pin transitions deterministically without relying
  // on timing heuristics alone.
  should.be_true(string.contains(html, "log.setAttribute('data-pinned', want)"))
  should.be_true(string.contains(html, "el.setAttribute('data-pinned', want)"))
}

/// thread_js mirrors the selection into the address bar so a thread has
/// a shareable RESTful URL (/threads/<id>), and drives back/forward from
/// it. The contract, in the order it runs: the PAGE url names the thread
/// (the /threads/<id> path; a legacy ?thread= query is still honored so
/// old links work) and outranks the stored selection at boot; the load's
/// history entry is stamped so the first url write rewrites it
/// (replaceState) while every later switch pushes; a selection the url
/// already names (a pasted link that opened) clears the stamp in place —
/// upgrading a legacy link to path form — so the NEXT switch pushes;
/// popstate selects the named thread by clicking its sidebar row (the
/// runtime forwards synthetic clicks), un-hiding a row the tag filter or
/// the archived toggle hides first; a deselection never rewrites the url.
pub fn m3_page_thread_url_script_test() {
  let html = nexus_page.html()
  // Boot: the page url names the thread — the /threads/<id> path first,
  // a legacy ?thread= query as fallback — and outranks (and lands in)
  // storage.
  should.be_true(string.contains(
    html,
    "seg.length >= 3 && seg[1] === 'threads' && seg[2] !== ''",
  ))
  should.be_true(string.contains(html, "decodeURIComponent(seg[2])"))
  should.be_true(string.contains(html, "url.searchParams.get('thread') || ''"))
  should.be_true(string.contains(html, "var urlId = threadFromLocation();"))
  should.be_true(string.contains(html, "var wanted = urlId || read();"))
  // Writes are path-form: pathname set, legacy param dropped, token and
  // other params ride along.
  should.be_true(string.contains(
    html,
    "url.pathname = '/threads/' + encodeURIComponent(id)",
  ))
  should.be_true(string.contains(html, "url.searchParams.delete('thread');"))
  // The load entry is stamped so the first write replaces, later ones
  // push — back/forward walks real thread switches, not boot noise.
  should.be_true(string.contains(
    html,
    "history.replaceState({ nexusBoot: true }, '')",
  ))
  should.be_true(string.contains(html, "entry.nexusBoot"))
  should.be_true(string.contains(
    html,
    "history.replaceState({ nexus: 'thread', thread: id }",
  ))
  should.be_true(string.contains(
    html,
    "history.pushState({ nexus: 'thread', thread: id }",
  ))
  // A selection the url already names (pasted-link boot) clears the
  // stamp in place — without it the next switch would REPLACE this
  // entry and the pasted thread would fall out of back/forward.
  should.be_true(string.contains(html, "var markOwned = function () {"))
  should.be_true(string.contains(
    html,
    "if (!(entry && entry.nexusBoot)) return;",
  ))
  // The popstate retry enforces its deadline even without mutations
  // (the timer runs the same expiry as the observer), stands down when
  // a newer navigation has won (the navigation epoch: a stale retry
  // must never reload against a fresher selection — and the armed-id
  // check alone cannot tell 'stale' from 'still wanted'), and is
  // cancelled before every new attempt. At expiry it falls back to a
  // full load of the entry's url: ids with no sidebar row (channels
  // are second-class) would otherwise lose the navigation silently —
  // the load path resolves them via Flags.thread.
  should.be_true(string.contains(html, "    stopRetry();"))
  should.be_true(string.contains(html, "  var navEpoch = 0;"))
  should.be_true(string.contains(html, "navEpoch += 1;"))
  should.be_true(string.contains(
    html,
    "      if (epoch !== navEpoch) { stopRetry(); return; }",
  ))
  should.be_true(string.contains(html, "if (Date.now() > deadline) {"))
  should.be_true(string.contains(html, "location.assign(location.href);"))
  // The TIMER runs the same guards as the observer (a quiet shadow
  // root must not skip the expiry): pinned as one contiguous fragment
  // so the assertion matches the timer's block, not the observer's.
  should.be_true(string.contains(
    html,
    "if (epoch !== navEpoch) { stopRetry(); return; }\n      if (current !== null && current !== armedId) { stopRetry(); return; }\n      giveUpOrReload();\n    }, 2050);",
  ))
  // popstate drives the server's Select path through a synthetic click
  // on the row, never by touching the rendered tree's content.
  should.be_true(string.contains(html, "window.addEventListener('popstate'"))
  should.be_true(string.contains(html, "var id = threadFromLocation();"))
  should.be_true(string.contains(
    html,
    ".thread-row[data-thread-id=\"' + safe + '\"] .thread-main",
  ))
  should.be_true(string.contains(html, "row.click();"))
  // Unrelated childList mutations (e.g. a utility title arriving while a
  // popstate channel reload is pending) must not re-fire writeUrl for an
  // unchanged data-selected id.
  should.be_true(string.contains(html, "if (id === lastId) return;"))
  // A hidden row (tag filter, archived hidden) is un-hidden first.
  should.be_true(string.contains(html, "getElementById('filter-clear')"))
  should.be_true(string.contains(html, "getElementById('show-archived')"))
  // The url is never rewritten on popstate or deselection: the script
  // tracks what the url names and only writes on a real switch.
  should.be_true(string.contains(
    html,
    "urlId = id; // the url is already the state",
  ))
  should.be_true(string.contains(html, "if (id !== '') markOwned();"))
  should.be_false(string.contains(html, "innerHTML"))
}

/// The vendored Pico stylesheet must actually resolve from this package's
/// priv directory (no silent fallback to a CDN, no 404 styling baseline).
pub fn pico_asset_served_from_priv_test() {
  let assert Ok(res) = ui_runtime.pico_asset_response()
  res.status |> should.equal(200)
  response.get_header(res, "content-type")
  |> should.equal(Ok("text/css; charset=utf-8"))
  response.get_header(res, "cache-control")
  |> should.equal(Ok("private, max-age=86400"))
}

/// Sidebar hover-stability and density contract (Wave 3 F9): thread-row
/// controls and title unwrapping NEVER trigger on `:hover` (preventing
/// 35-60px vertical reflow jitter as the pointer moves down the list).
/// Hover applies a subtle background tint only inside `@media (hover: hover)`,
/// while `.row-controls` reveals on `.selected`, `:focus-within`, or
/// `.row-active` — scoped to `.thread-row` so Settings rows keep their
/// controls visible at all times.
pub fn m3_thread_row_controls_reveal_css_test() {
  let css = nexus_page.html()
  should.be_true(string.contains(
    css,
    ".thread-row .row-controls { display: none; }\n"
      <> ".thread-row.selected .row-controls,\n"
      <> ".thread-row:focus-within .row-controls,\n"
      <> ".thread-row.row-active .row-controls { display: flex; }",
  ))
  // Hover must NEVER flip .row-controls or unwrap .thread-title (F9). The
  // guards reject the BROAD descendant patterns, not one exact spelling: a
  // `:not(...)`-decorated or `#app`-prefixed hover selector (`.thread-row
  // :not(.x):hover .row-controls`) re-enables the flip and must fail here too.
  should.be_false(string.contains(css, ":hover .row-controls"))
  should.be_false(string.contains(css, ":hover .thread-title"))
  should.be_true(string.contains(
    css,
    "@media (hover: hover) {\n"
      <> "  .thread-row:not(.selected):hover { background: color-mix(in srgb, var(--pico-primary) 8%, transparent); }\n"
      <> "}",
  ))
  // Scoped: a bare `.row-controls` reveal would also hide the provider
  // rows' Disable/Enable/Edit/Test/Delete. The rule may never appear at
  // the start of a line without the `.thread-row` prefix in front.
  should.be_false(string.contains(css, "\n.row-controls { display: none; }"))
}

/// Wave 3 (nexus-82s7) sidebar card CSS and shell scripts contract:
/// unified single border (F30), comfortable gaps and coarse-pointer 44px
/// targets (F8), overflow menu & archive Undo banner styling (F16/F17),
/// inline editor auto-focus script, and compact live-aging timestamps (F28).
pub fn m3_wave3_sidebar_cards_focus_and_live_ages_test() {
  let html = nexus_page.html()
  // F30: borderless .thread-main inside unified .thread-row; dead .thread-item gone
  should.be_true(string.contains(
    html,
    "#app .thread-main { display: flex; flex-direction: column; gap: .12rem; width: 100%;\n  padding: .2rem .25rem; border: none; border-radius: 7px; background: transparent;",
  ))
  should.be_false(string.contains(html, ".thread-item"))
  should.be_true(string.contains(
    html,
    "#app .thread-group-list { list-style: none; margin: 0; padding: 0;",
  ))
  // F16 + F8: .row-menu, .4rem gaps, and coarse-pointer 44px sidebar targets.
  // The 44px rule is pinned from the media opening through the sidebar
  // selectors and the min-height declaration as ONE contiguous fragment, so
  // the touch-target list cannot silently drift out of `@media (pointer:
  // coarse)` and become a desktop-wide rule (the same convention the mobile
  // cap block below pins); the split guard at the end of this test enforces
  // it for EVERY max(44px…) rule, not just this one.
  should.be_true(string.contains(
    html,
    ".row-menu { display: flex; flex-wrap: wrap; gap: .4rem;",
  ))
  should.be_true(string.contains(
    html,
    ".row-controls { display: flex; flex-wrap: wrap; gap: .4rem; }",
  ))
  should.be_true(string.contains(
    html,
    ".tag-chips { display: flex; flex-wrap: wrap; gap: .4rem; }",
  ))
  should.be_true(string.contains(
    html,
    "@media (pointer: coarse) {\n"
      <> "  #app button, #app .turn.tool, #app .tag-chip, #app .ctl, #app .toggle,\n"
      <> "  #app #show-archived, #app .thread-main, #app .row-menu button,\n"
      <> "  #app #archive-undo-btn, #app #archive-undo-dismiss,\n"
      <> "  #app .settings-tab, #app .ch, #app .combo-list button,\n"
      <> "  #app .env-row button.mini, #app .pair-url-row button.pair-copy, #app .code-copy,\n"
      <> "  #app #context-usage.usage-pill, #app .context-actions button.mini,\n"
      <> "  #app .tool-pop .close, #app .info-pop .close,\n"
      <> "  #app .filter-box #filter-clear, #app #jump-latest {\n"
      <> "    min-height: max(44px, 2.75rem);\n"
      <> "  }",
  ))
  should.be_true(string.contains(
    html,
    "#app .filter-box input { min-height: max(44px, 2.75rem); padding-right: 2.95rem; }",
  ))
  // Containment for the whole coarse-pointer block: split the sheet at the
  // breakpoint — a 44px rule hoisted above it (desktop sheet) fails here
  // even though the contiguous fragment above stays green.
  let assert Ok(#(desktop, coarse)) =
    string.split_once(html, "@media (pointer: coarse) {")
  should.be_false(string.contains(desktop, "max(44px"))
  should.be_true(string.contains(coarse, "max(44px"))
  // F17: inline archive Undo banner styling
  should.be_true(string.contains(
    html,
    "#archive-undo { display: flex; align-items: center; justify-content: space-between;",
  ))
  should.be_true(string.contains(
    html,
    "#app #archive-undo-btn { padding: .28rem .7rem;",
  ))
  // F28: compact live-aging timestamps & inline editor focus/Escape helper
  should.be_true(string.contains(html, "el.hasAttribute('data-compact')"))
  should.be_true(string.contains(
    html,
    "root.querySelectorAll('form.inline-editor')",
  ))
  should.be_true(string.contains(html, "attributeFilter: ['hidden']"))
  should.be_true(string.contains(html, "row.contains(ae) && !form.contains(ae)"))
}

/// Layout contract (ui-polish P3): the wide-screen conversation column and
/// the sub-900px sidebar cap. Both are pure CSS in `page.gleam`'s `css()`.
/// The mobile block is asserted two ways: as one contiguous fragment (the
/// convention the F2 reveal block above uses — a rule that drifts out of
/// its media query is invisible to a substring check), AND by splitting the
/// sheet at the breakpoint so containment is pinned too. The second half is
/// what makes the drift fail: a cap hoisted into the desktop sheet keeps
/// the fragment green while becoming a desktop-wide sidebar height limit.
pub fn m3_layout_column_and_mobile_cap_css_test() {
  let css = nexus_page.html()
  // F6: one centered inner column inside #log, so per-child `align-self`
  // on the turns reads as left/right inside a narrow lane instead of
  // pinning bubbles to opposite edges of a wide pane.
  should.be_true(string.contains(
    css,
    ".conversation { width: 100%; max-width: 52rem; margin-inline: auto;",
  ))
  // The `align-items: center` shape that was ruled out must not come back:
  // `align-self` on `.turn.user`/`.turn.assistant` overrides it per child,
  // so it would look like a fix and change nothing.
  should.be_false(string.contains(css, "#log { align-items: center"))
  // F7 (Wave 2): below 900px, the sidebar hides behind a slide-over drawer
  // (`#layout.drawer-open > aside`) instead of eating 40dvh of vertical space,
  // giving `#chat` full viewport height while reading and composing. Split the
  // sheet at the breakpoint so mobile-only drawer hiding never drifts onto desktop.
  should.be_true(string.contains(
    css,
    "@media (max-width: 900px) {\n"
      <> "  header { flex-wrap: wrap; gap: .35rem .4rem;\n"
      <> "    padding: max(.45rem, env(safe-area-inset-top)) max(.75rem, env(safe-area-inset-right)) .45rem max(.75rem, env(safe-area-inset-left)); }\n"
      <> "  #app #drawer-toggle { display: inline-flex; align-items: center; order: 1; }",
  ))
  let assert Ok(#(desktop, mobile)) =
    string.split_once(css, "@media (max-width: 900px) {")
  should.be_false(string.contains(desktop, "max-height: 40dvh"))
  should.be_false(string.contains(mobile, "max-height: 40dvh"))
  should.be_false(string.contains(desktop, "aside { display: none;"))
  should.be_true(string.contains(
    mobile,
    "aside { display: none; position: absolute;",
  ))
  should.be_true(string.contains(
    mobile,
    "#layout.drawer-open > aside { display: block; }",
  ))
  should.be_true(string.contains(
    mobile,
    "#layout { grid-template-columns: minmax(0,1fr); grid-template-rows: minmax(0,1fr); }",
  ))
  // F3: centered header alignment and single-line ellipsis truncation on #model/#crumb
  should.be_true(string.contains(
    desktop,
    "header { display: flex; align-items: center;",
  ))
  should.be_true(string.contains(
    desktop,
    "#model { min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; flex: 0 1 auto; }",
  ))
  should.be_true(string.contains(
    desktop,
    "#app .crumb { border: none; background: none; color: var(--pico-primary); padding: .28rem 0;\n  font-size: var(--nexus-text-sm); cursor: pointer; text-align: left;\n  min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap;\n  flex: 0 1 auto; max-width: 14rem; }",
  ))
  // COMPOSE-NEW (the create panel is gone): the bot picker bar sits
  // directly above the entry field — its layout rules are the
  // replacement for the old panel separator pins.
  should.be_false(string.contains(css, "#create-panel"))
  should.be_true(string.contains(css, "#composer-bot { display: flex;"))
}

/// Settings restyle contract (ui-polish P4 / F7): the page renders as one
/// centered column, provider rows as bordered cards, and the add/edit
/// forms as bordered cards. Pure CSS in `page.gleam`'s `css()`, pinned
/// with the contiguous-fragment convention the F2/F3 tests above use.
pub fn m3_settings_page_restyle_css_test() {
  let css = nexus_page.html()
  // The 46rem section is the column, centered like the chat lane (F6):
  // without `margin-inline: auto` the header row's Add floats mid-page
  // on the left-pinned column — the exact F7 screenshot.
  should.be_true(string.contains(
    css,
    ".settings-page section { display: flex; flex-direction: column; gap: .7rem; width: 100%;\n  max-width: 46rem; margin-inline: auto; }",
  ))
  // Provider rows are cards: the visible hairline border (the .turn.tool
  // recipe). The old transparent border would silently un-restyle the
  // page while every other rule stays green.
  should.be_true(string.contains(
    css,
    ".provider-row { display: flex; flex-direction: column; gap: .4rem; border: 1px solid\n  color-mix(in srgb, currentColor 15%, transparent);",
  ))
  should.be_false(string.contains(
    css,
    ".provider-row { display: flex; flex-direction: column; gap: .25rem; border: 1px solid transparent;",
  ))
  // The add/edit forms are cards too — the same FULL visible border
  // recipe the row check pins above (stopping at `border: 1px solid`
  // would let a `transparent` colour pass).
  should.be_true(string.contains(
    css,
    ".provider-form { display: flex; flex-direction: column; gap: .45rem; border: 1px solid\n  color-mix(in srgb, currentColor 15%, transparent); border-radius: 10px; padding: .6rem .8rem; }",
  ))
  // The [hidden] guard is a redundant restatement, not the hider: Pico's
  // global `[hidden],template { display: none !important }` — author-level
  // and adopted into the shadow root with the rest of the sheet — already
  // beats our `display: flex` (P1's Stop-button note leans on the same
  // rule). The local rule keeps this hidden-able element uniform with its
  // siblings (.inline-editor[hidden], .confirm-delete[hidden]); the pin
  // asserts the restatement stays.
  should.be_true(string.contains(
    css,
    ".provider-form[hidden] { display: none; }",
  ))
  should.be_true(string.contains(
    css,
    "#app .settings-editor-head { display: flex; flex-direction: column; align-items: stretch; gap: .45rem;\n  padding: 0 0 .7rem;",
  ))
  should.be_true(string.contains(
    css,
    "#app .settings-editor-back { display: inline-flex; align-items: center; gap: .35rem;\n  padding: .22rem .55rem; margin: 0 0 0 -.55rem;",
  ))
  should.be_true(string.contains(
    css,
    "#app .provider-form small { display: block; margin: 0; }",
  ))
  should.be_true(string.contains(
    css,
    "#app .provider-form small.field-error { color: var(--nexus-status-err); }",
  ))
  should.be_true(string.contains(
    css,
    "#app .tool-picker[aria-invalid='true'] { border: 1px solid var(--pico-form-element-invalid-border-color); }",
  ))
}

/// Bot message chip formatting contract: `details.turn.bot` stands
/// outside `.chip-row`, so it must carry the same collapsed chip
/// padding (`.1rem .5rem`) and `[open]` expansion padding
/// (`.35rem .7rem`) directly, and keep `summary` in Pico's native
/// block/list-item flow (never `display: flex`, which breaks Pico's
/// `summary::after` float, doubles the chevron gap, and shifts the
/// chevron onto the text baseline) with `time.ts` inline beside the
/// sender name.
pub fn m3_bot_chip_css_test() {
  let css = nexus_page.html()
  should.be_true(string.contains(
    css,
    "details.turn.bot { margin: 0; align-self: flex-start; max-width: min(46rem, 100%); padding: .1rem .5rem; border-radius: 10px;",
  ))
  should.be_true(string.contains(
    css,
    "details.turn.bot[open] { padding: .35rem .7rem; }",
  ))
  should.be_true(string.contains(
    css,
    "details.turn.bot > summary { cursor: pointer; font-family: ui-monospace, SFMono-Regular, Menlo, monospace;\n  font-size: var(--nexus-text-meta); color: var(--pico-muted-color); margin: 0; white-space: normal; }",
  ))
  should.be_true(string.contains(
    css,
    "#app details.turn.bot > summary time.ts { display: inline; margin-top: 0; margin-left: .45rem; }",
  ))
  // Tool chips share the same --nexus-text-meta (.72rem) / 1rem line box and
  // .1rem .5rem padding as the <details> chip summaries, so all three chip
  // kinds render at the exact same height (inline-flex pairs the status glyph
  // cleanly beside the tool name).
  should.be_true(string.contains(
    css,
    "#app .turn.tool { display: inline-flex; align-items: center; gap: .3rem; align-self: flex-start;\n  max-width: 100%; font-family: ui-monospace, SFMono-Regular, Menlo, monospace;\n  font-size: var(--nexus-text-meta); line-height: 1rem; padding: .1rem .5rem; margin: 0; border-radius: 10px;",
  ))
}

/// Wave 4 (nexus-o384) transcript, markdown, and composer shell contract:
/// status glyphs on tool chips (F2), horizontal table scrolling and narrow-
/// viewport bubble clamping (F14), fenced code block header + delegated copy
/// script (F22), vertically centered empty state + inline Open Settings button
/// (F27), and bottom-aligned composer CTA (F31).
pub fn m3_wave4_transcript_markdown_and_composer_test() {
  let html = nexus_page.html()
  // F2: status glyph colors & error text styling
  should.be_true(string.contains(
    html,
    "#app .tool.running .tool-status, #app .tool.running .tool-glyph { color: var(--nexus-status-warn); }",
  ))
  should.be_true(string.contains(
    html,
    "#app .tool.done .tool-status, #app .tool.done .tool-glyph { color: var(--nexus-status-ok); }",
  ))
  should.be_true(string.contains(
    html,
    "#app .tool.failed .tool-status, #app .tool.failed .tool-glyph, #app .tool.failed .tool-err { color: var(--nexus-status-err); }",
  ))
  // F14: bubble max-width clamp & scrollable table container
  should.be_true(string.contains(html, ".turn { max-width: min(46rem, 100%);"))
  should.be_true(string.contains(
    html,
    "#app .turn.md .overflow-auto, #app .turn.bot .md .overflow-auto {\n  max-width: 100%; overflow-x: auto; margin: .4rem 0; }",
  ))
  // F22: code block header styling, coarse touch target, and delegated copy JS
  should.be_true(string.contains(
    html,
    "#app .turn.md .code-block, #app .turn.bot .md .code-block {",
  ))
  should.be_true(string.contains(html, "#app .code-copy {"))
  should.be_true(string.contains(
    html,
    "#app .env-row button.mini, #app .pair-url-row button.pair-copy, #app .code-copy,",
  ))
  should.be_true(string.contains(html, "el.closest('[data-code-copy]')"))
  should.be_true(string.contains(html, "block.querySelector('pre > code')"))
  should.be_false(string.contains(html, "innerHTML"))
  // F27: vertically centered empty state & inline Open Settings button
  should.be_true(string.contains(
    html,
    ".conversation { width: 100%; max-width: 52rem; margin-inline: auto; flex: 1 0 auto;",
  ))
  should.be_true(string.contains(
    html,
    ".note.empty-state { margin-block: auto; text-align: center;",
  ))
  should.be_true(string.contains(html, "#app .open-settings-btn {"))
  // F10/OCR: #loop-status hides visually via .sr-only while staying mounted
  should.be_true(string.contains(
    html,
    "#loop-status.sr-only { position: absolute; width: 1px; height: 1px;",
  ))
  // F31: bottom-aligned composer CTA
  should.be_true(string.contains(
    html,
    "#composer { display: flex; align-items: flex-end; gap: .5rem;",
  ))
  should.be_true(string.contains(
    html,
    ".buttons { display: flex; flex-direction: column; justify-content: flex-end; align-self: flex-end;",
  ))
}

/// Wave 5 (nexus-yv21) dialog keyboard/ARIA, payload Copy, Context & Cache
/// telemetry, Revoke 2-step styling, channel running pills, and env_loading
/// shell contract.
pub fn m3_wave5_dialogs_telemetry_revoke_and_copy_test() {
  let html = nexus_page.html()
  // F1: static dialog_js helper handles Escape, Tab focus trap, and focus restore
  should.be_true(string.contains(html, "root.querySelectorAll('dialog[open]')"))
  should.be_true(string.contains(html, "e.key === 'Escape'"))
  should.be_true(string.contains(html, "dlg.querySelector('.close')"))
  should.be_true(string.contains(html, "e.key === 'Tab'"))
  should.be_true(string.contains(html, "returnFocus"))
  // F22: delegated tool_pop payload Copy handler
  should.be_true(string.contains(html, "el.closest('[data-tool-copy]')"))
  should.be_true(string.contains(html, "toolBtn.closest('.tool-pop-sec')"))
  should.be_false(string.contains(html, "innerHTML"))
  // F5/F25/F28/F15/F6/F20 CSS contracts
  should.be_true(string.contains(
    html,
    "#app #context-usage.usage-pill:hover:not(:disabled)",
  ))
  should.be_true(string.contains(html, "#app .tool-pop-sec-head {"))
  should.be_true(string.contains(html, "#app .ch .badge.running {"))
  should.be_true(string.contains(html, "#app .confirm-revoke {"))
  should.be_true(string.contains(html, "#app .telemetry-line {"))
  should.be_true(string.contains(html, "#app .env-loading {"))
  should.be_true(string.contains(
    html,
    "#app #context-usage.usage-pill, #app .context-actions button.mini,",
  ))
}

/// Wave 6 (nexus-c7ln) page shell contract: indicator_js toggles data-offline
/// on #app and delegates reload, shortcuts_js loads after dialog_js without
/// double-handling Escape or hijacking inputs, and Wave 6 CSS rules stay intact.
pub fn m3_wave6_offline_alerts_shortcuts_page_test() {
  let html = nexus_page.html()
  // F11: indicator_js toggles data-offline="true" on #app and delegates reload
  should.be_true(string.contains(
    html,
    "app.setAttribute('data-offline', 'true')",
  ))
  should.be_true(string.contains(html, "app.removeAttribute('data-offline')"))
  should.be_true(string.contains(html, "el.closest('[data-offline-reload]')"))
  // OCR Wave 6: the offline submit guard lives INSIDE the shadow root
  // ('submit' is not composed — a document-level listener can never observe
  // the composer), and indicator_js stands #send down while offline,
  // restoring it on reconnect only when its own flag survived the remount.
  // The root is attached by the deferred runtime, so the guard installs via
  // the mount/connect attach pattern, never a one-shot script-time read
  // (cubic PR review).
  should.be_true(string.contains(
    html,
    "shadow.addEventListener('submit', function (e) {",
  ))
  should.be_true(string.contains(
    html,
    "host.addEventListener('lustre:mount', attachGuard);",
  ))
  should.be_true(string.contains(
    html,
    "host.addEventListener('lustre:connect', attachGuard);",
  ))
  should.be_false(string.contains(html, "document.addEventListener('submit'"))
  should.be_true(string.contains(
    html,
    "send.setAttribute('data-offline-send', 'true');",
  ))
  should.be_true(string.contains(
    html,
    "send.removeAttribute('data-offline-send');",
  ))
  should.be_true(string.contains(
    html,
    "#app[data-offline=\"true\"] #offline-banner { display: flex; }",
  ))
  should.be_true(string.contains(
    html,
    "#app[data-offline=\"true\"] #offline-banner-settings { display: flex;",
  ))
  should.be_true(string.contains(
    html,
    "#app[data-offline=\"true\"] #composer { opacity: .65; }",
  ))
  // F12 + F13 + F20 CSS rules
  should.be_true(string.contains(
    html,
    ".note-err-glyph { color: var(--nexus-status-err);",
  ))
  should.be_true(string.contains(html, "#app .settings-alert {"))
  should.be_true(string.contains(html, "#loop-status.prefill {"))
  should.be_true(string.contains(html, "#loop-status.stopping {"))
  // F19: shortcuts_js follows dialog_js, guards inputs/dialogs/inline-editors/combobox,
  // and restores focus to #drawer-toggle when dismissing the mobile drawer.
  let assert Ok(#(before_shortcuts, after_shortcuts)) =
    string.split_once(html, "var isTyping = function (el)")
  should.be_true(string.contains(
    before_shortcuts,
    "root.querySelectorAll('dialog[open]')",
  ))
  should.be_true(string.contains(
    after_shortcuts,
    "if (root.querySelector('dialog[open]')) return;",
  ))
  should.be_true(string.contains(after_shortcuts, "e.defaultPrevented"))
  should.be_true(string.contains(
    after_shortcuts,
    "t.closest('form.inline-editor')",
  ))
  should.be_true(string.contains(after_shortcuts, "t.closest('.combo-wrap')"))
  should.be_true(string.contains(
    after_shortcuts,
    "root.getElementById('drawer-toggle')",
  ))
  should.be_true(string.contains(after_shortcuts, "e.key.toLowerCase() === 'k'"))
  should.be_true(string.contains(after_shortcuts, "e.key === '/'"))
  should.be_true(string.contains(after_shortcuts, "e.key === 'n'"))
  should.be_true(string.contains(after_shortcuts, "e.key === 'i'"))
  should.be_true(string.contains(after_shortcuts, "e.key === '?'"))
  // OCR Wave 6: `?` toggles the legend DIRECTLY — no force-opening the
  // mobile drawer as a side effect, no deferred MutationObserver window.
  should.be_true(string.contains(
    after_shortcuts,
    "if (!legend || !isVisible(legend)) return;",
  ))
  should.be_true(string.contains(html, "#app .shortcuts-legend {"))
  should.be_false(string.contains(html, "innerHTML"))
}

/// Wave 1 design-token & WCAG AA contrast contract: light/dark primary,
/// muted, and semantic status tokens live in CSS custom properties (no
/// legacy low-contrast hex literals leaking into rules), base buttons
/// carry hover feedback without clobbering specialized borders, and
/// coarse-pointer devices receive 44px minimum touch targets.
pub fn m3_wave1_tokens_contrast_and_touch_css_test() {
  let css = nexus_page.html()
  // Light & dark primary + muted + status tokens
  should.be_true(string.contains(css, "--pico-primary: #2563eb;"))
  should.be_true(string.contains(css, "--pico-primary: #60a5fa;"))
  should.be_true(string.contains(css, "--pico-primary-background: #2563eb;"))
  should.be_true(string.contains(css, "--pico-muted-color: #555c6a;"))
  should.be_true(string.contains(css, "--pico-muted-color: #959fb1;"))
  should.be_true(string.contains(css, "--nexus-status-ok: #1b7a43;"))
  should.be_true(string.contains(css, "--nexus-status-ok: #4cc37b;"))
  should.be_true(string.contains(css, "--nexus-status-warn: #8a6200;"))
  should.be_true(string.contains(css, "--nexus-status-warn: #e0a82e;"))
  should.be_true(string.contains(css, "--nexus-status-err: #b82d20;"))
  should.be_true(string.contains(css, "--nexus-status-err: #f06a5e;"))
  // Legacy low-contrast hex literals are gone from the stylesheet
  should.be_false(string.contains(css, "#3b82f6"))
  should.be_false(string.contains(css, "#2e9e5b"))
  should.be_false(string.contains(css, "#b8860b"))
  should.be_false(string.contains(css, "#c0392b"))
  // Base button resets Pico's button-scoped `--pico-color` (#fff) back to the
  // inherited theme text color so button `:hover`/`:focus` rules referencing
  // `var(--pico-color)` never vanish white-on-white in light mode.
  let assert Ok(#(_, after_app_button)) =
    string.split_once(css, "#app button {")
  let assert Ok(#(app_button_body, _)) =
    string.split_once(after_app_button, "}")
  should.be_true(string.contains(app_button_body, "--pico-color: inherit;"))
  // Base button + Send hover feedback (contiguous declarations) and tool border preservation
  should.be_true(string.contains(
    css,
    "#app button:where(:hover:not(:disabled)) {\n  background: color-mix(in srgb, currentColor 8%, transparent);\n  border-color: color-mix(in srgb, currentColor 40%, transparent); }",
  ))
  should.be_true(string.contains(
    css,
    "#app button#send:hover:not(:disabled) { background: var(--pico-primary-hover-background);\n  border-color: var(--pico-primary-hover-border); }",
  ))
  should.be_true(string.contains(
    css,
    "#app .tool.done { border-color: color-mix(in srgb, var(--nexus-status-ok) 45%, transparent); }",
  ))
  // Coarse-pointer touch targets
  should.be_true(string.contains(css, "@media (pointer: coarse)"))
  should.be_true(string.contains(css, "min-height: max(44px, 2.75rem);"))
}

/// No-CDN guard: the UI must render fully offline, so the shell may not
/// reference any absolute or protocol-relative external URL — every asset
/// it loads is vendored in-repo and served by nexus itself (runtime.mjs,
/// pico.min.css). One sweep covers src=, href=, and CSS url() positions.
pub fn m3_page_no_cdn_urls_test() {
  assert_no_external_urls(nexus_page.html())
}

fn assert_no_external_urls(html: String) {
  should.be_false(string.contains(html, "http://"))
  should.be_false(string.contains(html, "https://"))
  // Protocol-relative URLs are CDN references in disguise: attribute
  // positions (src/href) and CSS url() positions, quoted or unquoted.
  should.be_false(string.contains(html, "src=\"//"))
  should.be_false(string.contains(html, "href=\"//"))
  should.be_false(string.contains(html, "url(//"))
  should.be_false(string.contains(html, "url(\"//"))
  should.be_false(string.contains(html, "url('//"))
}

pub fn bot_context_window_body_decoders_test() {
  // POST /bots: absent, null, and blank string flatten to None; integer sets.
  let assert Ok(absent) =
    web.parse_bot_create_json(
      "{\"name\":\"a\",\"provider\":\"p\",\"model\":\"m\"}",
    )
  absent.context_window |> should.equal(None)

  let assert Ok(null_val) =
    web.parse_bot_create_json(
      "{\"name\":\"a\",\"provider\":\"p\",\"model\":\"m\",\"context_window\":null}",
    )
  null_val.context_window |> should.equal(None)

  let assert Ok(blank_str) =
    web.parse_bot_create_json(
      "{\"name\":\"a\",\"provider\":\"p\",\"model\":\"m\",\"context_window\":\"  \"}",
    )
  blank_str.context_window |> should.equal(None)

  let assert Ok(int_val) =
    web.parse_bot_create_json(
      "{\"name\":\"a\",\"provider\":\"p\",\"model\":\"m\",\"context_window\":131072}",
    )
  int_val.context_window |> should.equal(Some(131_072))

  // Non-blank strings and non-integer types fail decoding (400).
  web.parse_bot_create_json(
    "{\"name\":\"a\",\"provider\":\"p\",\"model\":\"m\",\"context_window\":\"128k\"}",
  )
  |> should.equal(Error(Nil))

  web.parse_bot_create_json(
    "{\"name\":\"a\",\"provider\":\"p\",\"model\":\"m\",\"context_window\":true}",
  )
  |> should.equal(Error(Nil))

  // PATCH /bots/<id>: three-state — absent keeps (None), null or blank string
  // clears (Some(None)), integer replaces (Some(Some(n))).
  let assert Ok(patch_absent) = web.parse_bot_patch_json("{\"name\":\"b\"}")
  patch_absent.context_window |> should.equal(None)

  let assert Ok(patch_null) =
    web.parse_bot_patch_json("{\"context_window\":null}")
  patch_null.context_window |> should.equal(Some(None))

  let assert Ok(patch_blank) =
    web.parse_bot_patch_json("{\"context_window\":\"  \"}")
  patch_blank.context_window |> should.equal(Some(None))

  let assert Ok(patch_int) =
    web.parse_bot_patch_json("{\"context_window\":65536}")
  patch_int.context_window |> should.equal(Some(Some(65_536)))

  web.parse_bot_patch_json("{\"context_window\":\"128k\"}")
  |> should.equal(Error(Nil))

  web.parse_bot_patch_json("{\"context_window\":false}")
  |> should.equal(Error(Nil))
}

/// Android Chrome / mobile shell regressions (nexus-harq):
/// - `thread_js` normalizes the relative `/ws` route to explicit `ws:`/`wss:`
///   so Chrome <= 113 and older WebViews do not throw DOMException in `new WebSocket`.
/// - Threads drawer header matches `#new-thread` to compact chrome buttons and
///   renders `#drawer-close` borderless like modal close glyphs.
/// - `#composer-bot` carries bottom padding above `#composer`'s top divider.
/// - `composer_placeholder_js` swaps desktop key hints on narrow/touch screens.
pub fn m3_android_chrome_ws_scheme_and_mobile_polish_test() {
  let html = nexus_page.html()
  // Explicit ws:/wss: scheme normalization before Lustre runtime upgrade + on syncRoute
  should.be_true(string.contains(
    html,
    "if (u.protocol === 'https:') u.protocol = 'wss:';",
  ))
  should.be_true(string.contains(
    html,
    "else if (u.protocol === 'http:') u.protocol = 'ws:';",
  ))
  should.be_true(string.contains(
    html,
    "host.setAttribute('route', bootUrl.href);",
  ))
  should.be_true(string.contains(html, "host.setAttribute('route', url.href);"))
  // Drawer header alignment: compact #new-thread + borderless #drawer-close
  should.be_true(string.contains(
    html,
    "#app #new-thread { font-size: var(--nexus-text-sm); padding: .28rem .7rem; }",
  ))
  let assert Ok(#(_desktop, mobile)) =
    string.split_once(html, "@media (max-width: 900px) {")
  should.be_true(string.contains(
    mobile,
    "#app #drawer-close { display: inline-flex; align-items: center; justify-content: center;\n    border: none; background: none; padding: .2rem .4rem;\n    font-size: var(--nexus-text-title);",
  ))
  // Symmetric #composer-bot padding above #composer's top divider
  should.be_true(string.contains(
    html,
    "#composer-bot { display: flex; align-items: center; flex-wrap: wrap; gap: .6rem; padding: .55rem .75rem; }",
  ))
  // Mobile/touch composer placeholder swapper (attribute-driven, no text matching)
  should.be_true(string.contains(
    html,
    "window.matchMedia('(max-width: 900px), (pointer: coarse)')",
  ))
  should.be_true(string.contains(
    html,
    "else if (mq.addListener) mq.addListener(sync);",
  ))
  should.be_true(string.contains(html, "data-mobile-placeholder"))
  should.be_true(string.contains(html, "data-desktop-placeholder"))
}

/// Settings Wave 2 (nexus-3cw0, F5/F7/F11) page-shell pins:
/// - `indicator_js` blocks Settings `.provider-form` / `#settings-page` submits
///   while offline and disables/restores Settings buttons via `data-offline-disabled`.
/// - `#offline-banner-settings` renders in-flow (no `position: fixed`) and dims
///   Settings controls while offline; `#settings-status` styles polite notices.
/// - `inline_focus_js` manages focus-on-open (Keep button), focus restoration,
///   and Escape dismissal for inline `.confirm-delete`, plus the dialog
///   discard strip's safe-action focus (wave7-recritique R3).
/// - `thread_js` guards `popstate`, retry expiry, and `persist` while in
///   `SettingsView` (`settings-mode`).
pub fn m3_settings_wave2_page_shell_test() {
  let html = nexus_page.html()
  // F7: offline submit guard covers Settings forms + disables Settings buttons
  should.be_true(string.contains(
    html,
    "form.classList && form.classList.contains('provider-form')",
  ))
  should.be_true(string.contains(
    html,
    "form.closest && form.closest('#settings-page')",
  ))
  should.be_true(string.contains(
    html,
    "root.querySelectorAll('#settings-page button, #settings-page input, #settings-page select, #settings-page textarea')",
  ))
  should.be_true(string.contains(
    html,
    "ctl.setAttribute('data-offline-disabled', 'true');",
  ))
  should.be_true(string.contains(
    html,
    "ctl.removeAttribute('data-offline-disabled');",
  ))
  // F7: #offline-banner-settings is in-flow (NOT position: fixed) and dims controls
  let assert Ok(#(_, after_offline_settings)) =
    string.split_once(
      html,
      "#app[data-offline=\"true\"] #offline-banner-settings {",
    )
  let assert Ok(#(offline_settings_rule, _)) =
    string.split_once(after_offline_settings, "}")
  should.be_false(string.contains(offline_settings_rule, "position: fixed"))
  should.be_true(string.contains(
    html,
    "#app[data-offline=\"true\"] #settings-page button,",
  ))
  // F5: polite role="status" always-mounted live region + banner styles + coarse-pointer dismiss
  should.be_true(string.contains(html, ".settings-status-region:empty {"))
  should.be_true(string.contains(html, "#app .settings-status {"))
  should.be_true(string.contains(html, "#app #settings-status-dismiss"))
  // F11: inline .confirm-delete focus management and row/idle-scoped Escape dismissal
  should.be_true(string.contains(
    html,
    "root.querySelectorAll('.confirm-delete')",
  ))
  should.be_true(string.contains(
    html,
    "box.querySelector('[data-confirm-cancel], button:not(.danger)')",
  ))
  should.be_true(string.contains(html, "if (isTextInput(t)) return;"))
  should.be_true(string.contains(
    html,
    "root.querySelectorAll('.confirm-delete:not([hidden])')",
  ))
  // wave7-recritique R3: the dialog discard-confirm strip rides the same
  // safe-action path — focus Keep editing on mount, restore the arming
  // focus on unmount (the strip is rendered, not hidden-toggled, so the
  // close path runs from the closure-held node).
  should.be_true(string.contains(
    html,
    "root.querySelectorAll('.discard-confirm')",
  ))
  should.be_true(string.contains(html, "var lastStrip = null;"))
  should.be_true(string.contains(html, "var sKeep = keepButtonOf(strip);"))
  should.be_true(string.contains(html, "sRet.isConnected &&"))
  // OCR (nexus-s2ij review): the strip restore's interaction with
  // dialog_js's dialog-close return focus depends on this script being
  // emitted BEFORE dialog_js — the shared Discard patch batch runs the
  // observers in registration order. Pin the order so a reorder fails
  // here instead of silently flipping the Discard focus outcome.
  let assert Ok(#(_, after_strip_marker)) =
    string.split_once(html, "var lastStrip = null;")
  should.be_true(string.contains(after_strip_marker, "var topDialog = function"))
  // F11: thread_js guards popstate, retry expiry, and persist in SettingsView
  should.be_true(string.contains(html, "var inSettings = function () {"))
  should.be_true(string.contains(html, "if (inSettings()) return;"))
  should.be_true(string.contains(
    html,
    "if (id === null || inSettings()) return;",
  ))
}

/// Settings Wave 3 (nexus-67q9, F3/F9/F12/F16/F20) page-shell CSS pins:
/// form-field label/input rhythm, inline disabled-provider warning,
/// 1-click context-window hint row, tool-picker 0-selected warning & default
/// badge, and collapsible Provider Test `<details>` list.
pub fn m3_settings_wave3_page_shell_test() {
  let html = nexus_page.html()
  should.be_true(string.contains(html, "#app .form-field {"))
  should.be_true(string.contains(html, "#app .form-field > label,"))
  should.be_true(string.contains(
    html,
    "#app .provider-form small.settings-warn-inline {",
  ))
  should.be_true(string.contains(html, "#app .context-window-hint-row {"))
  should.be_true(string.contains(html, "#app .context-window-use {"))
  should.be_true(string.contains(html, "#app .tool-picker-warn {"))
  should.be_true(string.contains(html, ".tool-default-badge {"))
  should.be_true(string.contains(html, "#app .models-details {"))
  should.be_true(string.contains(html, "#app .models-details-list {"))
}

/// Settings Wave 4 (nexus-mjmr) CSS/JS contract: F25 focus contrast
/// (solid outlines, dark primary border), the F13 combo-option focus
/// rule (sole owner of its selector), F27/F18 target-size floors, the
/// combobox ARIA sync in `combobox_js`, and `settings_tabs_js` arrow-key
/// navigation for the section rail.
pub fn settings_wave4_focus_contrast_targets_and_tabs_js_test() {
  let html = nexus_page.html()

  // F25: dark themes carry the primary border at #60a5fa (7.5:1 on the
  // dark background, was 1.7:1) — exactly the two dark token blocks;
  // the light block keeps #2563eb.
  should.equal(count_substrings(html, "--pico-primary-border: #60a5fa;"), 2)
  should.equal(count_substrings(html, "--pico-primary-border: #2563eb;"), 1)
  // F25: the button/checkbox/switch focus indicator is a SOLID 2px
  // primary outline replacing Pico's translucent box-shadow ring.
  should.be_true(string.contains(
    html,
    "#app button:focus-visible,\n"
      <> "#app input[type='checkbox']:focus-visible,\n"
      <> "#app [role='switch']:focus-visible {\n"
      <> "  outline: 2px solid var(--pico-primary);\n"
      <> "  outline-offset: 2px;\n"
      <> "  box-shadow: none;\n"
      <> "}",
  ))
  // F13: the combo option focus rule owns its selector — the F25 block
  // must NOT re-declare it (equal specificity, later source position
  // would clobber the inset -2px offset back to +2px, clipping the ring
  // against the overlay's overflow-y: auto edge).
  should.be_true(string.contains(
    html,
    "#app .combo-list button:focus,\n"
      <> "#app .combo-list button:focus-visible {\n"
      <> "  outline: 2px solid var(--pico-primary);\n"
      <> "  outline-offset: -2px;\n"
      <> "  background: color-mix(in srgb, currentColor 10%, transparent);\n"
      <> "  box-shadow: none;\n"
      <> "}",
  ))
  should.equal(
    count_substrings(html, "#app .combo-list button:focus-visible"),
    1,
  )

  // F27: WCAG 2.2 AA (2.5.8) >=24px floor on compact fine-pointer
  // controls, as its own pointer:fine block AFTER the coarse block.
  should.be_true(string.contains(
    html,
    "@media (pointer: fine) {\n"
      <> "  #app .ctl, #app .tag-chip, #app .combo-list button,\n"
      <> "  #app .tool-picker-controls button, #app .context-window-use,\n"
      <> "  #app .close, #app #settings-alert-dismiss, #app #settings-status-dismiss,\n"
      <> "  #app .env-row button.mini, #app .context-actions button.mini,\n"
      <> "  #app .filter-box #filter-clear {\n"
      <> "    min-height: 24px;\n"
      <> "  }",
  ))
  let assert Ok(#(before_fine, _)) =
    string.split_once(html, "@media (pointer: fine) {")
  should.be_false(string.contains(before_fine, "min-height: 24px"))

  // F18: AAA (2.5.5) >=44px floors on coarse-pointer form fields — a
  // separate rule INSIDE the coarse block, below the pinned Wave 3
  // selector list (m3_wave3_sidebar_cards_focus_and_live_ages_test).
  should.be_true(string.contains(
    html,
    "#app input:not([type='checkbox']), #app select, #app textarea {\n"
      <> "    min-height: max(44px, 2.75rem);\n"
      <> "  }\n"
      <> "  #app .checkbox-field { min-height: max(44px, 2.75rem); }\n"
      <> "  #app input[type='checkbox'] { min-width: max(24px, 1.5rem); }\n",
  ))
  let assert Ok(#(_, after_coarse)) =
    string.split_once(html, "@media (pointer: coarse) {")
  // Bound at the block's closing brace (the next media query): a slice to
  // end-of-sheet would pass even if the rule drifted out of the block.
  let assert Ok(#(coarse_block, _)) =
    string.split_once(after_coarse, "@media (max-width: 900px) {")
  should.be_true(string.contains(
    coarse_block,
    "#app input:not([type='checkbox']), #app select, #app textarea",
  ))

  // F13 (JS): setOpen syncs the field's aria-expanded with the popup
  // class, and closeAll routes through setOpen so focus-out / outside
  // click resets aria-expanded AND aria-hidden (never stale "true" over
  // a collapsed list).
  should.be_true(string.contains(
    html,
    "if (f) f.setAttribute('aria-expanded', on ? 'true' : 'false');",
  ))
  should.be_true(string.contains(
    html,
    "root.querySelectorAll('.combo-list.open').forEach(\n"
      <> "          function (l) {\n"
      <> "            var w = closest(l, '.combo-wrap');\n"
      <> "            if (w) setOpen(w, false);\n"
      <> "          },\n"
      <> "        );",
  ))
  should.be_true(string.contains(html, "var markSelected = function (l, opt) {"))
  should.be_true(string.contains(
    html,
    "var opt = closest(t, '.combo-list [role=option]');",
  ))

  // F21 (JS): the settings rail's Arrow/Home/End handler — scoped to
  // tabs under #settings-nav (the dialogs' tabs stay on dialog_js) —
  // and its inclusion in the page script.
  should.be_true(string.contains(html, "t.closest('#settings-nav [role=tab]')"))
  should.be_true(string.contains(
    html,
    "tabs[next].focus();\n    tabs[next].click();",
  ))
  // The IIFE's Home/End arm rides the page script (pin the JS OUTPUT,
  // not the Gleam call site — html(None) never contains source syntax).
  should.be_true(string.contains(
    html,
    "} else if (e.key === 'Home') {\n"
      <> "      next = 0;\n"
      <> "    } else if (e.key === 'End') {\n"
      <> "      next = tabs.length - 1;\n"
      <> "    }",
  ))
}

/// Occurrence count without a gleeunit string-tree dependency.
fn count_substrings(haystack: String, needle: String) -> Int {
  case string.split_once(haystack, needle) {
    Error(_) -> 0
    Ok(#(_, rest)) -> 1 + count_substrings(rest, needle)
  }
}

/// Settings Wave 5: typography floor, proportional headings, unified
/// centered layout with sticky rail, mono-meta/chip/badge vocabulary,
/// scoped composer textarea, and the mobile segmented nav — the offline
/// pins for the CSS half of the wave.
pub fn settings_wave5_typography_layout_and_meta_css_test() {
  let html = nexus_page.html()

  // F26: the settings surface lifts the small-text floor to 12px and
  // anchors rail + body in one centered ~58rem lane.
  should.be_true(string.contains(
    html,
    "gap: 1.4rem; max-width: 58rem; margin-inline: auto;\n"
      <> "  --nexus-text-meta: .8rem; --nexus-text-label: .8rem; }",
  ))
  // F19: the desktop rail sticks against the settings scrollport —
  // pinned to the PRE-breakpoint slice so a mobile-only relocation
  // fails here (cubic PR review: bound CSS pins to their media query).
  let assert Ok(#(desktop_sheet, mobile_sheet)) =
    string.split_once(html, "@media (max-width: 900px) {")
  should.be_true(string.contains(
    desktop_sheet,
    "align-self: flex-start; position: sticky; top: 1.2rem; }",
  ))
  should.be_false(string.contains(
    mobile_sheet,
    "align-self: flex-start; position: sticky",
  ))
  // F26: proportional heading scale — h2 clearly above body, dialog h3
  // between them (15px body / 16.5px h3 / 19.5px h2).
  should.be_true(string.contains(
    html,
    "#app .settings-page h2 { margin: 0; font-size: 1.3rem; }",
  ))
  // F26: editor foot buttons are the sm floor — the meta-size compact
  // override is gone.
  should.be_false(string.contains(html, "#app .provider-form-buttons button"))

  // F15: the resize/flex rule is scoped to the composer, not a bare
  // element reset, and the settings editors still own their vertical resize.
  should.be_true(string.contains(
    html,
    "#composer textarea { flex: 1; min-width: 0; resize: none; }",
  ))
  should.be_true(string.contains(
    html,
    "#app .settings-editor textarea { resize: vertical; min-height: 4.5rem; flex: 0 0 auto; }",
  ))
  should.be_false(string.contains(html, "\ntextarea { flex: 1;"))

  // F14: the mono-meta face, the provider list rhythm, the Ochre warn
  // badge, and the quiet rail-count pill exist.
  should.be_true(string.contains(
    html,
    ".mono-meta { font-family: ui-monospace, SFMono-Regular, Menlo, monospace;\n"
      <> "  font-variant-numeric: tabular-nums; }",
  ))
  should.be_true(string.contains(
    html,
    ".provider-list { display: flex; flex-direction: column; gap: .5rem; }",
  ))
  // Settings Run 4 (F2): `.provider-sub.muted` stays at full
  // `--pico-muted-color` (AA contrast in light & dark); custom overrides
  // promote to `--pico-color` via `.provider-sub.override`.
  should.be_true(string.contains(
    html,
    ".provider-sub.muted { color: var(--pico-muted-color); }",
  ))
  should.be_true(string.contains(
    html,
    ".provider-sub.override { color: var(--pico-color); }",
  ))
  should.be_true(string.contains(html, ".badge.warn {"))
  should.be_true(string.contains(
    html,
    ".settings-tab-count { font-family: ui-monospace, SFMono-Regular, Menlo, monospace;",
  ))

  // F23/F10 (unified across all Settings tabs): the section-head Add
  // buttons share the compact `.settings-add-btn` class with the `.on`
  // open-state tint instead of ID-only selectors.
  should.be_true(string.contains(
    html,
    "#app .settings-add-btn { font-size: var(--nexus-text-sm); padding: .28rem .7rem; flex-shrink: 0; }",
  ))
  should.be_true(string.contains(html, "#app .settings-add-btn.on"))

  // F22: the mobile rail is a segmented track (static — sticky is a
  // desktop-column affordance), and F8's settings-mode header row
  // stands down below 900px — both pinned INSIDE the mobile block so
  // hoisting either into the base sheet fails (cubic PR review).
  should.be_true(string.contains(
    mobile_sheet,
    ".settings-nav { flex-direction: row; width: auto; align-self: stretch; position: static;\n"
      <> "    padding: .25rem; gap: .3rem; border-radius: 10px;",
  ))
  should.be_false(string.contains(
    desktop_sheet,
    "align-self: stretch; position: static",
  ))
  should.be_true(string.contains(
    mobile_sheet,
    "#app header.settings-mode .header-context { display: none; }",
  ))
  should.be_false(string.contains(
    desktop_sheet,
    "header.settings-mode .header-context",
  ))
}

/// Settings Wave 6 (nexus-95ta) page contract: dialog_js moves focus to
/// the newly-invalid field on a failed submit (F4), and the chevron-less
/// combobox variant (F3) + the inline discard-confirm strip (F1) +
/// the referenced-provider confirm's Disable-instead primary (F5) ship
/// their CSS.
pub fn m3_wave6_settings_dialog_safety_page_test() {
  let html = nexus_page.html()
  // F4: the aria-invalid watcher — attribute-filtered (settled errors
  // never re-fire it across re-renders), dialog-scoped, and a no-op
  // when focus is already inside the offending field.
  should.be_true(string.contains(html, "attributeFilter: ['aria-invalid']"))
  should.be_true(string.contains(
    html,
    "m.target.getAttribute('aria-invalid') === 'true' &&\n          ed.contains(m.target)",
  ))
  should.be_true(string.contains(
    html,
    "if (ae === hit || (ae && hit.contains(ae))) return;",
  ))
  // A non-focusable container (the .tool-picker fieldset) resolves its
  // first focusable descendant instead of a no-op focus on itself
  // (cubic PR review).
  should.be_true(string.contains(html, "hit.matches(FOCUSABLE)"))
  should.be_true(string.contains(html, "focusTarget.focus();"))
  // F3: chevron-less plain combobox variant (one contiguous fragment so
  // a regression in the rule itself fails here) + the retry hint row.
  should.be_true(string.contains(
    html,
    "#app input.combo.combo-plain {\n"
      <> "  padding-right: var(--pico-form-element-spacing-horizontal);\n"
      <> "  background-image: none;\n"
      <> "}",
  ))
  should.be_true(string.contains(html, ".combo-hint-row {"))
  should.be_true(string.contains(html, "#app .combo-retry {"))
  // F1: the inline discard-confirm strip styles.
  should.be_true(string.contains(html, ".discard-confirm {"))
  should.be_true(string.contains(html, ".discard-confirm-msg"))
  should.be_true(string.contains(html, ".discard-confirm-actions"))
  // F5: the referenced provider's Disable-instead primary styles.
  should.be_true(string.contains(html, "button.confirm-disable {"))
  // Hostile-text discipline is untouched: still no innerHTML anywhere.
  should.be_false(string.contains(html, "innerHTML"))
}

/// Regression test: the bot dialog's Tools tab hosts both `.tool-picker`
/// and `.mcp-picker` inside `.settings-pop-body`. Neither `.tool-picker-list`
/// may introduce a nested scroll container, and `.dlg-tabpanel` must not
/// shrink inside the flex scroll body, so both sections scroll together as
/// one continuous body.
pub fn bot_tools_and_mcp_picker_scroll_with_dialog_body_test() {
  let html = nexus_page.html()
  should.be_true(string.contains(
    html,
    "#app .editor-tabpanel { display: flex; flex-direction: column; gap: .8rem; flex-shrink: 0; }",
  ))
  should.be_true(string.contains(
    html,
    ".tool-picker-list { display: flex; flex-direction: column; gap: .35rem; }",
  ))
}

/// Phase 2 Settings full-screen inline editor CSS & JS contract (F1, F5, F11, F16):
/// - No cramped 46rem Settings modal CSS remains;
/// - Sticky bottom action bar, 2-column desktop form & tool-picker grids,
///   7rem Bot system_prompt min-height, and 7px radius normalization ship;
/// - `settings_editor_js` handles autofocus, Escape (guarding combobox/select),
///   `.editor-tablist` arrow keys, and `aria-invalid` focus movement.
pub fn settings_phase2_fullscreen_editor_css_and_js_test() {
  let html = nexus_page.html()
  // Dead Settings modal CSS removed
  should.be_false(string.contains(html, "#app .settings-pop"))
  should.be_false(string.contains(html, "#app .bot-pop"))
  should.be_false(string.contains(html, "#app .provider-pop"))
  should.be_false(string.contains(html, "max-height: min(88dvh, 46rem)"))

  // Full-screen inline editor shell + sticky footer
  should.be_true(string.contains(html, "#app .settings-editor {"))
  should.be_true(string.contains(
    html,
    "#app .settings-editor-foot { position: sticky; bottom: 0;",
  ))

  // F1: 2-column desktop form grid & tool-picker grid + taller system_prompt
  should.be_true(string.contains(
    html,
    "#app .form-grid-2 { grid-template-columns: repeat(2, minmax(0, 1fr)); gap: .75rem .9rem; }",
  ))
  should.be_true(string.contains(
    html,
    ".tool-picker-list { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: .4rem .85rem; }",
  ))
  should.be_true(string.contains(
    html,
    "#app .settings-editor textarea.bot-system-prompt { min-height: 7rem; }",
  ))

  // F16: 7px radius normalization on .editor-tab and .models-details-list
  should.be_true(string.contains(
    html,
    "#app .models-details-list { margin-top: .3rem; padding: .35rem .5rem; border-radius: 7px;",
  ))
  should.be_true(string.contains(html, "border-radius: 7px 7px 0 0;"))

  // settings_editor_js keyboard & focus contract
  should.be_true(string.contains(html, "[data-settings-editor=\"true\"]"))
  should.be_true(string.contains(html, "[data-editor-autofocus]"))
  should.be_true(string.contains(html, "[data-editor-back=\"true\"]"))
  should.be_true(string.contains(html, "t.tagName.toUpperCase() === 'SELECT'"))
  should.be_true(string.contains(html, ".editor-tablist[role=\"tablist\"]"))
  should.be_true(string.contains(html, "!e.repeat"))
  should.be_true(string.contains(html, "resolveReturnFocus"))
  should.be_true(string.contains(html, "if (det && !det.open) det.open = true;"))
}

/// Mobile thread view consistency contract:
/// - `viewport-fit=cover` + safe-area insets on header, drawer, and bottom bar;
/// - Unified `.75rem` mobile horizontal rail across header, `#log`, status
///   bars, `#composer-bot`, `#composer`, and `#composer-hints`;
/// - Scoped mobile header context divider, readable `#model` min-basis,
///   matched `#context-usage` radius on coarse pointers, and centered
///   reasoning/bot summary chips matching tool chip height;
/// - Auto-sizing 16px mobile composer textarea with horizontal button row
///   and stacked Thread Info `.kv` rows below 560px.
pub fn mobile_thread_view_consistency_css_test() {
  let html = nexus_page.html()
  should.be_true(string.contains(
    html,
    "content=\"width=device-width, initial-scale=1, viewport-fit=cover\"",
  ))
  should.be_true(string.contains(
    html,
    "details.turn.reasoning { align-self: flex-start; max-width: min(46rem, 100%);",
  ))
  should.be_true(string.contains(
    html,
    "#app .ch { display: flex; align-items: center; gap: .5rem; width: 100%;",
  ))
  should.be_true(string.contains(html, "#readonly-role-bar {"))

  let assert Ok(#(_, coarse_rest)) =
    string.split_once(html, "@media (pointer: coarse) {")
  let assert Ok(#(coarse, _)) = string.split_once(coarse_rest, "@media")
  should.be_true(string.contains(
    coarse,
    "#app #context-usage.usage-pill {\n    border-radius: var(--pico-border-radius);",
  ))
  should.be_true(string.contains(
    coarse,
    "#app .tool-pop > header, #app .info-pop > header { padding-right: 3.25rem; }",
  ))

  let assert Ok(#(desktop, after_900)) =
    string.split_once(html, "@media (max-width: 900px) {")
  let assert Ok(#(mobile_900, after_touch)) =
    string.split_once(after_900, "@media (hover: none) and (pointer: coarse) {")
  let assert Ok(#(touch_only, after_560)) =
    string.split_once(after_touch, "@media (max-width: 560px) {")
  let assert Ok(#(narrow_560, _)) = string.split_once(after_560, "</style>")

  should.be_false(string.contains(desktop, "field-sizing: content;"))
  should.be_true(string.contains(mobile_900, "field-sizing: content;"))
  should.be_true(string.contains(mobile_900, "env(safe-area-inset-top)"))
  should.be_true(string.contains(mobile_900, "env(safe-area-inset-bottom)"))
  should.be_true(string.contains(
    mobile_900,
    "#log { padding: .75rem max(.75rem, env(safe-area-inset-right)) .75rem max(.75rem, env(safe-area-inset-left)); }",
  ))
  should.be_true(string.contains(
    mobile_900,
    "#loop-status, #read-only-bar, #archived-bar, #archive-undo, #readonly-role-bar,\n  .offline-banner, #composer-bot, #composer, #composer-hints {\n    padding-left: max(.75rem, env(safe-area-inset-left));\n    padding-right: max(.75rem, env(safe-area-inset-right));\n  }",
  ))
  should.be_true(string.contains(
    mobile_900,
    "#app #jump-latest { right: max(.75rem, env(safe-area-inset-right)); bottom: .65rem; }",
  ))
  should.be_true(string.contains(
    mobile_900,
    "padding-left: max(.75rem, env(safe-area-inset-left));",
  ))
  should.be_true(string.contains(
    mobile_900,
    ".turn.user { max-width: min(46rem, 88%); }",
  ))
  should.be_true(string.contains(
    mobile_900,
    "#composer .buttons { flex-direction: row; align-items: center; gap: .35rem; }",
  ))
  should.be_true(string.contains(
    mobile_900,
    "#app #composer textarea, #app .filter-box input { font-size: 16px; }",
  ))
  should.be_true(string.contains(
    touch_only,
    "#app .shortcuts-legend { display: none; }",
  ))
  should.be_true(string.contains(
    narrow_560,
    "#app .info-pop .kv { flex-direction: column; align-items: stretch; gap: .12rem; }",
  ))
}

pub fn chip_group_collapsible_round_css_test() {
  let html = nexus_page.html()
  should.be_true(string.contains(
    html,
    "details.chip-group { margin: 0; align-self: flex-start; max-width: min(46rem, 100%);",
  ))
  should.be_true(string.contains(
    html,
    "details.chip-group[open] { width: 100%; padding: .3rem .55rem .45rem; }",
  ))
  should.be_true(string.contains(
    html,
    "details.chip-group.has-running { border-color: color-mix(in srgb, var(--nexus-status-warn) 50%, transparent); }",
  ))
  should.be_true(string.contains(
    html,
    "details.chip-group.has-failed { border-color: color-mix(in srgb, var(--nexus-status-err) 50%, transparent); }",
  ))

  let assert Ok(#(_, coarse_rest)) =
    string.split_once(html, "@media (pointer: coarse) {")
  let assert Ok(#(coarse, _)) = string.split_once(coarse_rest, "@media")
  should.be_true(string.contains(
    coarse,
    "#app details.chip-group > summary {\n    min-height: max(44px, 2.75rem);",
  ))
}
