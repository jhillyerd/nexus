//// The HTTP surface: a JSON scripting API (provider CRUD, provider-
//// scoped model listing, thread CRUD, send, stop, and the read-only
//// `/threads/<id>/state` debug dump), the Lustre shell
//// page (at `/` and at the thread app view `GET /threads/<id>`, which
//// gives a thread its shareable URL) with its WebSocket transport
//// (`/ws`, `/lustre/runtime.mjs`), and a health check.
////
//// Mist remains sufficient: the WebSocket upgrade bypasses wisp, and the
//// scripting surface is still small and explicit. The thread actor is
//// resolved through the registry at request time, so HTTP traffic
//// reaches the live subject after a registry-owned restart. The browser
//// UI does not use these routes — it talks to the Lustre server
//// component over `/ws` (see `nexus/ui/runtime`).

import gleam/bit_array
import gleam/bytes_tree
import gleam/crypto
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http.{type Method, Delete, Get, Patch, Post, Put}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri
import glopenai/chat
import mist
import nexus/auth
import nexus/auth/rate_limit
import nexus/bot
import nexus/bot_registry
import nexus/config.{type Config}
import nexus/llm/provider
import nexus/llm/provider_registry
import nexus/node
import nexus/node/adapter as node_adapter
import nexus/project_registry
import nexus/schedule_registry
import nexus/skill
import nexus/skill_registry
import nexus/store
import nexus/support/timing
import nexus/thread
import nexus/thread/thread_create
import nexus/thread/thread_registry
import nexus/thread/transcript
import nexus/tools/mcp_oauth
import nexus/tools/mcp_oauth_state
import nexus/tools/mcp_registry
import nexus/tools/plugin_registry
import nexus/ui/auth_page
import nexus/ui/page
import nexus/ui/runtime as ui_runtime

/// Registry-backed handler. Threads are resolved by ID at request time so
/// HTTP traffic reaches the live actor after a registry-owned restart.
/// `providers_name` resolves the provider registry the thread-create
/// path validates against (multi-provider plan §11); `bots_name` the bot
/// registry behind `/bots` and the create-from-bot half of `POST
/// /threads`. The `/ws` route starts a dedicated component runtime per
/// connection from these same subjects (see `nexus/ui/runtime`).
pub fn handler(
  cfg: Config,
  registry_name: process.Name(thread_registry.Msg),
  providers_name: process.Name(provider_registry.Msg),
  bots_name: process.Name(bot_registry.Msg),
  plugins_name: process.Name(plugin_registry.Msg),
  mcp_name: process.Name(mcp_registry.Msg),
  projects_name: process.Name(project_registry.Msg),
  skills_name: process.Name(skill_registry.Msg),
  store store: store.Store,
) -> fn(Request(mist.Connection)) -> Response(mist.ResponseData) {
  handler_with_oauth_options(
    cfg,
    registry_name,
    providers_name,
    bots_name,
    plugins_name,
    mcp_name,
    projects_name,
    skills_name,
    store: store,
    oauth_http_client: mcp_oauth.default_http_client(),
    oauth_state: mcp_oauth_state.start_default(),
    now_s: timing.wall_now_s,
  )
}

/// Like `handler`, with injectable OAuth HTTP client, pending-auth state actor,
/// and wall-clock function for offline route testing (`test/web_routes_test.gleam`).
pub fn handler_with_oauth_options(
  cfg: Config,
  registry_name: process.Name(thread_registry.Msg),
  providers_name: process.Name(provider_registry.Msg),
  bots_name: process.Name(bot_registry.Msg),
  plugins_name: process.Name(plugin_registry.Msg),
  mcp_name: process.Name(mcp_registry.Msg),
  projects_name: process.Name(project_registry.Msg),
  skills_name: process.Name(skill_registry.Msg),
  store store: store.Store,
  oauth_http_client oauth_http_client: mcp_oauth.HttpClient,
  oauth_state oauth_state: process.Subject(mcp_oauth_state.Msg),
  now_s now_s: fn() -> Int,
) -> fn(Request(mist.Connection)) -> Response(mist.ResponseData) {
  handler_with_options(
    cfg,
    registry_name,
    providers_name,
    bots_name,
    plugins_name,
    mcp_name,
    projects_name,
    skills_name,
    schedules_name: None,
    store: store,
    oauth_http_client: oauth_http_client,
    oauth_state: oauth_state,
    now_s: now_s,
  )
}

/// Full handler constructor including optional `schedules_name` for Settings →
/// Schedules over `/ws`.
pub fn handler_with_options(
  cfg: Config,
  registry_name: process.Name(thread_registry.Msg),
  providers_name: process.Name(provider_registry.Msg),
  bots_name: process.Name(bot_registry.Msg),
  plugins_name: process.Name(plugin_registry.Msg),
  mcp_name: process.Name(mcp_registry.Msg),
  projects_name: process.Name(project_registry.Msg),
  skills_name: process.Name(skill_registry.Msg),
  schedules_name schedules_name: Option(process.Name(schedule_registry.Msg)),
  store store: store.Store,
  oauth_http_client oauth_http_client: mcp_oauth.HttpClient,
  oauth_state oauth_state: process.Subject(mcp_oauth_state.Msg),
  now_s now_s: fn() -> Int,
) -> fn(Request(mist.Connection)) -> Response(mist.ResponseData) {
  let registry = process.named_subject(registry_name)
  let providers = process.named_subject(providers_name)
  let bots = process.named_subject(bots_name)
  let plugins = process.named_subject(plugins_name)
  let mcp = process.named_subject(mcp_name)
  let projects = process.named_subject(projects_name)
  let skills = process.named_subject(skills_name)
  let schedules = option.map(schedules_name, process.named_subject)
  let limiter =
    rate_limit.start(
      rate_limit.default_max_attempts,
      rate_limit.default_window_s,
    )
  let ip_limiter = rate_limit.start(30, rate_limit.default_window_s)
  fn(req: Request(mist.Connection)) -> Response(mist.ResponseData) {
    case req.method, request.path_segments(req) {
      // Public auth & health & stylesheet routes (docs/plans/completed/auth.md §1.3–1.4).
      Get, ["healthz"] ->
        json_response(200, json.object([#("ok", json.bool(True))]))
      Get, ["css", "pico.min.css"] -> pico_asset_response()
      Get, ["setup"] -> setup_get_response(store)
      Post, ["setup"] -> setup_post_response(cfg, req, store)
      Get, ["login"] -> login_get_response(cfg, req, store)
      Post, ["login"] ->
        login_post_response(cfg, req, store, limiter, ip_limiter)
      Post, ["logout"] -> logout_post_response(cfg, req, store)
      // Public OAuth 2.1 Client ID Metadata Document (docs/plans/mcp-oauth.md §3).
      Get, ["oauth", "client.json"] -> oauth_cimd_response(cfg)

      // Browser HTML routes: 303 redirect to /setup or /login when unauthenticated.
      Get, [] ->
        protected_browser(cfg, store, req, NeedRead, fn(_) { page_response() })
      // The thread app view: the same page shell as `/`, at a RESTful
      // member path so a thread has a shareable URL (`/threads/<id>`).
      Get, ["threads", _id] ->
        protected_browser(cfg, store, req, NeedRead, fn(_) { page_response() })
      // Admin-only MCP OAuth 2.1 browser authorization routes (docs/plans/mcp-oauth.md §3).
      Get, ["mcp", name, "oauth", "start"] ->
        protected_browser(cfg, store, req, NeedAdmin, fn(principal) {
          mcp_oauth_start_response(
            cfg,
            mcp,
            oauth_http_client,
            oauth_state,
            now_s,
            principal,
            name,
          )
        })
      Get, ["mcp", "oauth", "callback"] ->
        protected_browser(cfg, store, req, NeedAdmin, fn(principal) {
          mcp_oauth_callback_response(
            cfg,
            mcp,
            oauth_http_client,
            oauth_state,
            now_s,
            principal,
            req,
          )
        })

      // Read-level authenticated routes (admin, member, readonly).
      Get, ["lustre", "runtime.mjs"] ->
        protected_api(cfg, store, req, NeedRead, fn(_) {
          runtime_asset_response()
        })
      Get, ["ws"] ->
        protected_ws(cfg, store, req, fn(principal) {
          let token_hash = case principal.method {
            auth.SessionCookie(_) ->
              session_cookie_token(req) |> option.map(auth.hash_token)
            auth.ApiKey(_) -> bearer_token(req) |> option.map(auth.hash_token)
            auth.StaticToken -> None
          }
          ui_runtime.websocket(
            req,
            principal,
            token_hash,
            registry,
            providers,
            bots,
            plugins,
            mcp,
            projects,
            skills,
            schedules,
            cfg.schedule_default_timezone,
            thread_create.models_timeout(cfg),
            store,
            pair_base(cfg),
          )
        })
      Get, ["threads"] ->
        protected_api(cfg, store, req, NeedRead, fn(_) {
          threads_response(registry, req)
        })
      Get, ["threads", id, "state"] ->
        protected_api(cfg, store, req, NeedRead, fn(_) {
          with_thread(registry, id, thread_state_response)
        })
      Get, ["providers"] ->
        protected_api(cfg, store, req, NeedRead, fn(_) {
          providers_response(providers)
        })
      Get, ["providers", id, "models"] ->
        protected_api(cfg, store, req, NeedRead, fn(_) {
          provider_models_response(cfg, providers, id)
        })
      Get, ["bots"] ->
        protected_api(cfg, store, req, NeedRead, fn(_) { bots_response(bots) })
      Get, ["skills"] ->
        protected_api(cfg, store, req, NeedRead, fn(_) {
          skills_response(skills, req)
        })
      Get, ["skills", id] ->
        protected_api(cfg, store, req, NeedRead, fn(_) {
          get_skill_response(skills, id)
        })
      Get, ["skills", id, "files"] ->
        protected_api(cfg, store, req, NeedRead, fn(_) {
          list_skill_files_response(skills, id)
        })
      Get, ["skills", id, "files", first, ..rest] ->
        protected_api(cfg, store, req, NeedRead, fn(_) {
          get_skill_file_response(skills, id, string.join([first, ..rest], "/"))
        })
      Get, ["skills", id, "export"] ->
        protected_api(cfg, store, req, NeedRead, fn(_) {
          export_skill_response(skills, id)
        })

      // Member-level authenticated routes (admin, member).
      Post, ["threads"] ->
        protected_api(cfg, store, req, NeedMember, fn(_) {
          create_thread_response(req, registry, providers, bots)
        })
      Patch, ["threads", id] ->
        protected_api(cfg, store, req, NeedMember, fn(_) {
          patch_thread_response(req, registry, id)
        })
      Delete, ["threads", id] ->
        protected_api(cfg, store, req, NeedMember, fn(_) {
          delete_thread_response(registry, id)
        })
      Post, ["threads", id, "send"] ->
        protected_api(cfg, store, req, NeedMember, fn(_) {
          with_thread(registry, id, fn(_summary, subject) {
            send_response(req, registry, id, subject)
          })
        })
      Post, ["threads", id, "stop"] ->
        protected_api(cfg, store, req, NeedMember, fn(_) {
          with_thread(registry, id, fn(_summary, subject) {
            stop_response(subject)
          })
        })
      Get, ["nodes"] ->
        protected_api(cfg, store, req, NeedMember, fn(_) {
          nodes_response(store)
        })
      Post, ["nodes"] ->
        protected_api(cfg, store, req, NeedMember, fn(_) {
          create_node_response(req, store, registry)
        })
      Delete, ["nodes", id] ->
        protected_api(cfg, store, req, NeedMember, fn(_) {
          delete_node_response(store, id)
        })

      // Admin-only routes.
      Post, ["providers"] ->
        protected_api(cfg, store, req, NeedAdmin, fn(_) {
          create_provider_response(req, providers)
        })
      Patch, ["providers", id] ->
        protected_api(cfg, store, req, NeedAdmin, fn(_) {
          patch_provider_response(req, providers, id)
        })
      Delete, ["providers", id] ->
        protected_api(cfg, store, req, NeedAdmin, fn(_) {
          delete_provider_response(providers, id)
        })
      Post, ["bots"] ->
        protected_api(cfg, store, req, NeedAdmin, fn(_) {
          create_bot_response(req, bots, providers)
        })
      Patch, ["bots", id] ->
        protected_api(cfg, store, req, NeedAdmin, fn(_) {
          patch_bot_response(req, bots, id, providers)
        })
      Delete, ["bots", id] ->
        protected_api(cfg, store, req, NeedAdmin, fn(_) {
          delete_bot_response(registry, bots, id)
        })
      Post, ["skills"] ->
        protected_api(cfg, store, req, NeedAdmin, fn(_) {
          create_skill_response(req, skills)
        })
      Post, ["skills", "import"] ->
        protected_api(cfg, store, req, NeedAdmin, fn(_) {
          import_skill_response(req, skills)
        })
      Patch, ["skills", id] ->
        protected_api(cfg, store, req, NeedAdmin, fn(_) {
          patch_skill_response(req, skills, id)
        })
      Delete, ["skills", id] ->
        protected_api(cfg, store, req, NeedAdmin, fn(_) {
          delete_skill_response(skills, id)
        })
      Put, ["skills", id, "files", first, ..rest] ->
        protected_api(cfg, store, req, NeedAdmin, fn(_) {
          put_skill_file_response(
            req,
            skills,
            id,
            string.join([first, ..rest], "/"),
          )
        })
      Delete, ["skills", id, "files", first, ..rest] ->
        protected_api(cfg, store, req, NeedAdmin, fn(_) {
          delete_skill_file_response(
            skills,
            id,
            string.join([first, ..rest], "/"),
          )
        })

      // Node WebSocket and pairing exchange: own credential auth (public here).
      Get, ["node", "ws"] -> node_adapter.websocket(req, cfg, store, registry)
      Post, ["nodes", "pair"] -> node_pair_response(req, store, registry)

      _, _ -> json_response(404, err_json("not found"))
    }
  }
}

// ---------------------------------------------------------------------------
// Routes & Auth Enforcement
// ---------------------------------------------------------------------------

type RequiredPerm {
  NeedRead
  NeedMember
  NeedAdmin
}

fn role_allows(role: auth.Role, perm: RequiredPerm) -> Bool {
  case perm {
    NeedRead -> auth.can_read(role)
    NeedMember -> auth.can_mutate_threads(role)
    NeedAdmin -> auth.can_admin(role)
  }
}

fn protected_browser(
  cfg: Config,
  store: store.Store,
  req: Request(mist.Connection),
  perm: RequiredPerm,
  run: fn(auth.Principal) -> Response(mist.ResponseData),
) -> Response(mist.ResponseData) {
  case authenticate_request(cfg, store, req) {
    Ok(principal) ->
      case role_allows(principal.role, perm) {
        True -> run(principal)
        False -> forbidden()
      }
    Error(Nil) ->
      case store.count_accounts() {
        Ok(0) -> redirect_303("/setup")
        Ok(_) -> redirect_303(login_redirect_location(req))
        Error(_) -> json_response(503, err_json("store unavailable"))
      }
  }
}

fn protected_api(
  cfg: Config,
  store: store.Store,
  req: Request(mist.Connection),
  perm: RequiredPerm,
  run: fn(auth.Principal) -> Response(mist.ResponseData),
) -> Response(mist.ResponseData) {
  case authenticate_request(cfg, store, req) {
    Error(Nil) -> unauthorized()
    Ok(principal) ->
      case csrf_origin_ok(cfg, req, principal) {
        False -> forbidden()
        True ->
          case role_allows(principal.role, perm) {
            False -> forbidden()
            True -> run(principal)
          }
      }
  }
}

fn protected_ws(
  cfg: Config,
  store: store.Store,
  req: Request(mist.Connection),
  run: fn(auth.Principal) -> Response(mist.ResponseData),
) -> Response(mist.ResponseData) {
  case authenticate_request(cfg, store, req) {
    Error(Nil) -> unauthorized()
    Ok(principal) ->
      case ws_origin_ok(cfg, req, principal) {
        False -> forbidden()
        True -> run(principal)
      }
  }
}

fn page_response() -> Response(mist.ResponseData) {
  response.new(200)
  |> response.set_header("content-type", "text/html; charset=utf-8")
  |> response.set_body(mist.Bytes(bytes_tree.from_string(page.html())))
}

fn runtime_asset_response() -> Response(mist.ResponseData) {
  case ui_runtime.runtime_asset_response() {
    Ok(res) -> res
    Error(_) -> json_response(404, err_json("runtime asset unavailable"))
  }
}

fn pico_asset_response() -> Response(mist.ResponseData) {
  case ui_runtime.pico_asset_response() {
    Ok(res) -> res
    Error(_) -> json_response(404, err_json("stylesheet asset unavailable"))
  }
}

fn with_thread(
  registry: process.Subject(thread_registry.Msg),
  id: String,
  then: fn(thread.ThreadSummary, process.Subject(thread.Msg)) ->
    Response(mist.ResponseData),
) -> Response(mist.ResponseData) {
  // Get FIRST (it owns the lazy-start/retry discipline — a dormant
  // channel hydrates here, exactly as before), then the summary from
  // `summary_of`: the sidebar projection hides channels, so `List`
  // cannot address one and every per-thread route must (bot-channels
  // Phase 2 — the state dump is the scripting/e2e API, and the delete
  // cascade's cleanup path is how scripts retire a channel). The summary
  // ask runs after the actor is live, so its describe is accurate.
  // Get also fails when a dormant thread cannot START (store error,
  // disabled provider, unresolvable toolset — the thread stays dormant):
  // those threads EXIST, so the summary ask tells unknown ids (404)
  // from unavailable ones (503, the pre-Phase-2 answer for exactly this
  // class — the cubic PR review finding).
  case thread_registry.get(registry, id) {
    Error(_) ->
      case thread_registry.summary_of(registry, id) {
        Ok(_) -> json_response(503, err_json("thread unavailable"))
        Error(_) -> json_response(404, err_json("thread not found"))
      }
    Ok(subject) ->
      case thread_registry.summary_of(registry, id) {
        Error(_) -> json_response(503, err_json("thread unavailable"))
        Ok(summary) -> then(summary, subject)
      }
  }
}

// GET /models is gone (multi-provider §11): with N providers there is
// no "default" endpoint to answer it — callers ask the provider-scoped
// `GET /providers/<id>/models` below.

fn threads_response(
  registry: process.Subject(thread_registry.Msg),
  req: Request(mist.Connection),
) -> Response(mist.ResponseData) {
  let summaries =
    thread_registry.list_threads(registry)
    |> filter_archived(wants_archived(req))
  json_response(200, threads_json(summaries))
}

/// `?archived=1` (or `true`) flips the list from the default active-only
/// view to archived-only. Pure — offline-testable.
pub fn filter_archived(
  summaries: List(thread.ThreadSummary),
  want_archived: Bool,
) -> List(thread.ThreadSummary) {
  list.filter(summaries, fn(summary) { summary.archived == want_archived })
}

fn wants_archived(req: Request(a)) -> Bool {
  case query_param(req, "archived") {
    Ok("1") | Ok("true") -> True
    _ -> False
  }
}

fn create_thread_response(
  req: Request(mist.Connection),
  registry: process.Subject(thread_registry.Msg),
  providers: process.Subject(provider_registry.Msg),
  bots: process.Subject(bot_registry.Msg),
) -> Response(mist.ResponseData) {
  // Bots plan P1, amended: the body pins the thread's identity the ONE
  // remaining way — `{"bot": id}` (provider/model/system prompt copied
  // from the bot at creation). The old provider+model shape is GONE: a
  // thread is always born from a bot, so a provider/model (or tools)
  // body answers the honest 400 instead of silently creating a botless
  // thread. `bot` alongside `provider`, `model`, or a NON-NULL `tools`
  // stays a conflict (an explicit `"tools": null` flattens to the
  // default sentinel — no conflict, just a plain bot create).
  case read_create(req) {
    Error(_) -> json_response(400, err_json("unreadable body"))
    Ok(fields) ->
      case fields {
        ConflictingCreate ->
          json_response(
            400,
            err_json("bot conflicts with provider/model/tools — pick one shape"),
          )
        BotCreate(bot_id) ->
          // The SHARED create-from-bot orchestration (#73/#74): resolve
          // the bot, copy its frozen values, create. The alias is NOT
          // re-validated (a stale alias is legitimate — the thread lands
          // and its first turn fails at stream time).
          case
            thread_create.create_thread_from_bot(
              bots,
              providers,
              registry,
              bot_id,
            )
          {
            Ok(summary) -> json_response(201, thread_summary_json(summary))
            Error(problem) ->
              json_response(
                create_problem_status(problem),
                err_json(thread_create.describe(problem)),
              )
          }
        PlainCreate(_, _, _) ->
          json_response(
            400,
            err_json(
              "threads require a bot: pass a bot id —"
              <> " the provider/model create shape is gone",
            ),
          )
      }
  }
}

/// The shared create vocabulary onto the plan's status codes (§11):
/// pre-validation refusals are client errors (400), provider-side
/// failures are server errors (502/503). Model aliases are not
/// pre-validated at all — an off-list alias is not a refusal.
fn create_problem_status(problem: thread_create.CreateProblem) -> Int {
  case problem {
    thread_create.ProvidersUnavailable -> 502
    thread_create.ProviderNotFound(_) -> 400
    thread_create.ProviderDisabled(_) -> 400
    thread_create.BotsUnavailable -> 502
    thread_create.BotUnknown(_) -> 400
    thread_create.ProjectsUnavailable -> 502
    thread_create.ProjectUnknown(_) -> 400
    thread_create.ProjectArchived(_) -> 400
    // Blank bot id and empty model are client data, not races.
    thread_create.CreateFailed(thread_registry.BotRequired) -> 400
    thread_create.CreateFailed(thread_registry.EmptyModel) -> 400
    // A stale bot's toolset named a tool outside the compiled catalog
    // (bots plan P2): a client-data problem, refused like a bad alias.
    thread_create.CreateFailed(thread_registry.UnknownToolset(_)) -> 400
    // Provider and start failures after resolution are races: the
    // provider passed the resolve, then could not stream when the
    // thread pinned it.
    thread_create.CreateFailed(thread_registry.ProviderFailed(_)) -> 502
    thread_create.CreateFailed(thread_registry.StartFailed(_)) -> 503
    // A channel create whose row insert failed: the store side refused,
    // same class as an unavailable provider (502).
    thread_create.CreateFailed(thread_registry.ChannelPersistFailed) -> 502
  }
}

fn read_json(req: Request(mist.Connection)) -> Result(String, Nil) {
  read_body_json(req, text_decoder())
}

/// The POST /threads body, already split into its shapes (bots plan
/// P1, amended): `BotCreate(bot)` is the ONLY accepted shape
/// (provider/model/system prompt copied from the bot at creation);
/// `PlainCreate` survives as a parsed shape only so the route can
/// answer it with the honest bot-required 400. A present `bot` KEY
/// alongside a present `provider`/`model` KEY — blank or not — or a
/// present non-null `tools` value is a conflict: the bot's frozen
/// values (toolset included) must not be quietly overridden, and a
/// silently dropped explicit `tools` list would hand the caller a
/// different envelope than the one requested (cubic PR review). An
/// explicit `"tools": null` is NOT a conflict — null flattens to the
/// default-set sentinel exactly like absence (the bots-plan `tools`
/// vocabulary), so `{"bot": …}` stays a plain bot create. The
/// provider/model halves stay raw-presence-aware (a trimmed-blank
/// value is still a value the caller sent) — but the halves no longer
/// select a response: ANY non-bot body answers the single
/// bot-required 400. Presence is
/// read on the RAW JSON value: an explicit `null` fails the decode
/// (400) instead of collapsing into the missing-key default —
/// `decode.optional` would blur `{"bot": null}` into a plain create and
/// `{"bot": "b1", "provider": null}` into a bot create (coderabbit
/// review, PR #87).
pub type CreateFields {
  /// NOT accepted anymore — parsed so the route can refuse it with the
  /// bot-required 400 naming the one live shape. `tools` rides the
  /// same vocabulary (absent/null = default, `[]` chat-only, explicit
  /// list) and was the plain shape's toolset source (environments
  /// plan Phase 1); today it only feeds the conflict detection.
  PlainCreate(provider: String, model: String, tools: Option(List(String)))
  BotCreate(bot: String)
  /// `bot` alongside `provider` and/or `model` — the shapes cannot both
  /// be honored, and quietly preferring one would freeze values the
  /// caller may not expect.
  ConflictingCreate
}

/// A present JSON string mapped to `Some` — the ONE field decoder for
/// `create_fields_decoder`. Distinct from `decode.optional(decode.string)`
/// exactly at explicit `null`: `optional_field` runs the inner decoder on
/// any PRESENT value, so a null fails the decode (whole-body 400) instead
/// of decoding to the missing-key `None` (see the CreateFields contract).
fn present_string() -> decode.Decoder(option.Option(String)) {
  decode.map(decode.string, option.Some)
}

pub fn create_fields_decoder() -> decode.Decoder(CreateFields) {
  use provider <- decode.optional_field("provider", None, present_string())
  use model <- decode.optional_field("model", None, present_string())
  use bot <- decode.optional_field("bot", None, present_string())
  use tools <- decode.optional_field(
    "tools",
    None,
    decode.optional(decode.list(decode.string)),
  )
  decode.success(case bot, provider, model, tools {
    // `tools` alongside `bot` is the same quiet-override conflict as
    // provider/model: the bot's toolset wins or the request refuses —
    // never silently drops the caller's list.
    Some(bot), None, None, None -> BotCreate(string.trim(bot))
    None, provider, model, _ ->
      PlainCreate(
        provider: string.trim(option.unwrap(provider, "")),
        model: string.trim(option.unwrap(model, "")),
        tools: tools,
      )
    Some(_), _, _, _ -> ConflictingCreate
  })
}

pub fn parse_create_json(body: String) -> Result(CreateFields, Nil) {
  json.parse(body, using: create_fields_decoder())
  |> result.map_error(fn(_) { Nil })
}

fn read_create(req: Request(mist.Connection)) -> Result(CreateFields, Nil) {
  case mist.read_body(req, max_body_limit: 1_000_000) {
    Error(_) -> Error(Nil)
    Ok(read) ->
      case bit_array.to_string(read.body) {
        Error(_) -> Error(Nil)
        Ok(body) -> parse_create_json(body)
      }
  }
}

/// The POST /providers body (§11): `{"name":…, "base_url":…,
/// "api_key":…?}` — name and base_url are required; a blank or absent
/// api_key creates a KEYLESS provider (local endpoints).
pub type ProviderCreateFields {
  ProviderCreateFields(name: String, base_url: String, api_key: Option(String))
}

pub fn provider_create_fields_decoder() -> decode.Decoder(ProviderCreateFields) {
  use name <- decode.field("name", decode.string)
  use base_url <- decode.field("base_url", decode.string)
  use api_key <- decode.optional_field(
    "api_key",
    None,
    decode.optional(decode.string),
  )
  decode.success(ProviderCreateFields(name:, base_url:, api_key:))
}

pub fn parse_provider_create_json(
  body: String,
) -> Result(ProviderCreateFields, Nil) {
  json.parse(body, using: provider_create_fields_decoder())
  |> result.map_error(fn(_) { Nil })
}

fn read_provider_create(
  req: Request(mist.Connection),
) -> Result(ProviderCreateFields, Nil) {
  case mist.read_body(req, max_body_limit: 1_000_000) {
    Error(_) -> Error(Nil)
    Ok(read) ->
      case bit_array.to_string(read.body) {
        Error(_) -> Error(Nil)
        Ok(body) -> parse_provider_create_json(body)
      }
  }
}

/// The PATCH /providers/<id> body (§11): every field optional; an
/// absent (or explicit null) field keeps the stored value. An api_key
/// that is present AND non-blank replaces the stored key — blank means
/// keep, and "going keyless" is deliberately a create-time choice.
pub type ProviderPatchFields {
  ProviderPatchFields(
    name: Option(String),
    base_url: Option(String),
    api_key: Option(String),
    enabled: Option(Bool),
  )
}

pub fn provider_patch_fields_decoder() -> decode.Decoder(ProviderPatchFields) {
  use name <- decode.optional_field(
    "name",
    None,
    decode.optional(decode.string),
  )
  use base_url <- decode.optional_field(
    "base_url",
    None,
    decode.optional(decode.string),
  )
  use api_key <- decode.optional_field(
    "api_key",
    None,
    decode.optional(decode.string),
  )
  use enabled <- decode.optional_field(
    "enabled",
    None,
    decode.optional(decode.bool),
  )
  decode.success(ProviderPatchFields(name:, base_url:, api_key:, enabled:))
}

pub fn parse_provider_patch_json(
  body: String,
) -> Result(ProviderPatchFields, Nil) {
  json.parse(body, using: provider_patch_fields_decoder())
  |> result.map_error(fn(_) { Nil })
}

/// The POST /bots body: `{"name":…, "provider":…, "model":…,
/// "description":…?, "system_prompt":…?, "tools":…?,
/// "context_window":…?, "workspace_mode":…?, "workspace_net":…?,
/// "workspace_domains":…?}` — name/provider/model are required; a blank or
/// absent `system_prompt` is the global default; `tools` absent or null is
/// the default set (resolved at thread creation), `[]` is chat-only, a
/// non-empty array is an explicit list (bots plan P2; the registry
/// validates the names against the compiled catalog); `context_window`
/// absent, null, or blank unsets the per-bot budget, while an integer sets
/// it (validated `>= 4096` and within int32 range by the registry).
pub type BotCreateFields {
  BotCreateFields(
    name: String,
    description: String,
    provider_id: String,
    model: String,
    system_prompt: Option(String),
    tools: Option(List(String)),
    mcp_servers: List(String),
    context_window: Option(Int),
    workspace_mode: bot.WorkspaceMode,
    workspace_net: bot.WorkspaceNet,
    workspace_domains: List(String),
    skill_mode: bot.SkillMode,
    skill_ids: List(String),
  )
}

fn skill_mode_decoder() -> decode.Decoder(bot.SkillMode) {
  decode.string
  |> decode.then(fn(raw) {
    case bot.skill_mode_from_string(raw) {
      Ok(mode) -> decode.success(mode)
      Error(Nil) ->
        decode.failure(bot.SkillsSelected, "skill_mode ('selected' or 'all')")
    }
  })
}

fn workspace_mode_decoder() -> decode.Decoder(bot.WorkspaceMode) {
  decode.string
  |> decode.then(fn(raw) {
    case bot.workspace_mode_from_string(raw) {
      Ok(mode) -> decode.success(mode)
      Error(Nil) ->
        decode.failure(
          bot.WorkspaceThread,
          "workspace_mode ('thread' or 'bot')",
        )
    }
  })
}

fn workspace_net_decoder() -> decode.Decoder(bot.WorkspaceNet) {
  decode.string
  |> decode.then(fn(raw) {
    case bot.workspace_net_from_string(raw) {
      Ok(net) -> decode.success(net)
      Error(Nil) ->
        decode.failure(
          bot.NetNone,
          "workspace_net ('none', 'proxy', or 'host')",
        )
    }
  })
}

/// Decode a `context_window` JSON value: an integer sets the value; `null`
/// or a blank string clears/unsets it; any other value (including non-blank
/// strings or booleans) fails decoding with 400.
fn context_window_value_decoder() -> decode.Decoder(Option(Int)) {
  decode.optional(
    decode.one_of(decode.map(decode.int, Some), [
      decode.string
      |> decode.then(fn(raw) {
        case string.trim(raw) {
          "" -> decode.success(None)
          _ -> decode.failure(None, "Int or blank string")
        }
      }),
    ]),
  )
  |> decode.map(option.flatten)
}

pub fn bot_create_fields_decoder() -> decode.Decoder(BotCreateFields) {
  use name <- decode.field("name", decode.string)
  use description <- decode.optional_field("description", "", decode.string)
  use provider_id <- decode.field("provider", decode.string)
  use model <- decode.field("model", decode.string)
  use system_prompt <- decode.optional_field(
    "system_prompt",
    None,
    decode.optional(decode.string),
  )
  // Absent and null both flatten to None (the default-set sentinel);
  // there is no create-time "keep the stored list" state to preserve.
  use tools <- decode.optional_field(
    "tools",
    None,
    decode.optional(decode.list(decode.string)),
  )
  use mcp_servers <- decode.optional_field(
    "mcp_servers",
    [],
    decode.list(decode.string),
  )
  use context_window <- decode.optional_field(
    "context_window",
    None,
    context_window_value_decoder(),
  )
  use workspace_mode <- decode.optional_field(
    "workspace_mode",
    bot.WorkspaceThread,
    workspace_mode_decoder(),
  )
  use workspace_net <- decode.optional_field(
    "workspace_net",
    bot.NetNone,
    workspace_net_decoder(),
  )
  use workspace_domains <- decode.optional_field(
    "workspace_domains",
    [],
    decode.list(decode.string),
  )
  use skill_mode <- decode.optional_field(
    "skill_mode",
    bot.SkillsSelected,
    skill_mode_decoder(),
  )
  use skill_ids <- decode.optional_field(
    "skill_ids",
    [],
    decode.list(decode.string),
  )
  decode.success(BotCreateFields(
    name: name,
    description: description,
    provider_id: provider_id,
    model: model,
    system_prompt: system_prompt,
    tools: tools,
    mcp_servers: mcp_servers,
    context_window: context_window,
    workspace_mode: workspace_mode,
    workspace_net: workspace_net,
    workspace_domains: workspace_domains,
    skill_mode: skill_mode,
    skill_ids: skill_ids,
  ))
}

pub fn parse_bot_create_json(body: String) -> Result(BotCreateFields, Nil) {
  json.parse(body, using: bot_create_fields_decoder())
  |> result.map_error(fn(_) { Nil })
}

fn read_bot_create(
  req: Request(mist.Connection),
) -> Result(BotCreateFields, Nil) {
  case mist.read_body(req, max_body_limit: 1_000_000) {
    Error(_) -> Error(Nil)
    Ok(read) ->
      case bit_array.to_string(read.body) {
        Error(_) -> Error(Nil)
        Ok(body) -> parse_bot_create_json(body)
      }
  }
}

/// The PATCH /bots/<id> body: present fields replace, absent keep. Two
/// field classes (see `bot.BotUpdate`): a BLANK present `name`/`model`
/// keeps the stored value (normalized away here), while a present
/// `description`/`system_prompt` always replaces (blank CLEARS — back
/// to "" and back to the default prompt), so absent-vs-blank must stay
/// distinguishable for exactly those two fields. `tools` and
/// `context_window` are three-state: absent keeps, null (or blank string
/// for `context_window`) clears back to the default, a value replaces —
/// hence the nested Option, passed through to the registry verbatim.
pub type BotPatchFields {
  BotPatchFields(
    name: Option(String),
    description: Option(String),
    provider_id: Option(String),
    model: Option(String),
    system_prompt: Option(String),
    tools: Option(Option(List(String))),
    /// Enabled MCP server names: absent keeps, array replaces (`[]` = none).
    mcp_servers: Option(List(String)),
    /// The inbound gate (bots plan P3a): present flips it, absent keeps.
    allow_inbound: Option(Bool),
    /// Context-window budget in tokens: absent keeps, null/blank clears,
    /// integer replaces.
    context_window: Option(Option(Int)),
    /// Workspace directory sharing mode: absent keeps, 'thread'|'bot' replaces.
    workspace_mode: Option(bot.WorkspaceMode),
    /// Workspace network tier: absent keeps, 'none'|'proxy'|'host' replaces.
    workspace_net: Option(bot.WorkspaceNet),
    /// Proxy domain allowlist: absent keeps, array replaces ([] = public internet).
    workspace_domains: Option(List(String)),
    /// Skill selection mode: absent keeps, 'selected'|'all' replaces.
    skill_mode: Option(bot.SkillMode),
    /// Skill reference IDs: absent keeps, array replaces.
    skill_ids: Option(List(String)),
  )
}

pub fn bot_patch_fields_decoder() -> decode.Decoder(BotPatchFields) {
  use name <- decode.optional_field(
    "name",
    None,
    decode.optional(decode.string),
  )
  use description <- decode.optional_field(
    "description",
    None,
    decode.optional(decode.string),
  )
  use provider_id <- decode.optional_field(
    "provider",
    None,
    decode.optional(decode.string),
  )
  use model <- decode.optional_field(
    "model",
    None,
    decode.optional(decode.string),
  )
  use system_prompt <- decode.optional_field(
    "system_prompt",
    None,
    decode.optional(decode.string),
  )
  use tools <- decode.optional_field(
    "tools",
    None,
    // Three-state (bots plan P2), decided HERE because the inner
    // decoder only runs for a PRESENT key: absent → the None default
    // (keep); present null → decode.optional's None, mapped to
    // Some(None) (clear back to the default set); present array →
    // Some(Some(names)) (replace).
    decode.optional(decode.list(decode.string))
      |> decode.map(fn(list_or_null) {
        case list_or_null {
          None -> Some(None)
          Some(names) -> Some(Some(names))
        }
      }),
  )
  use mcp_servers <- decode.optional_field(
    "mcp_servers",
    None,
    decode.list(decode.string) |> decode.map(Some),
  )
  use allow_inbound <- decode.optional_field(
    "allow_inbound",
    None,
    // Two-state (bots plan P3a): absent keeps the stored gate,
    // present true/false replaces it.
    decode.optional(decode.bool),
  )
  use context_window <- decode.optional_field(
    "context_window",
    None,
    context_window_value_decoder() |> decode.map(Some),
  )
  use workspace_mode <- decode.optional_field(
    "workspace_mode",
    None,
    workspace_mode_decoder() |> decode.map(Some),
  )
  use workspace_net <- decode.optional_field(
    "workspace_net",
    None,
    workspace_net_decoder() |> decode.map(Some),
  )
  use workspace_domains <- decode.optional_field(
    "workspace_domains",
    None,
    decode.list(decode.string) |> decode.map(Some),
  )
  use skill_mode <- decode.optional_field(
    "skill_mode",
    None,
    skill_mode_decoder() |> decode.map(Some),
  )
  use skill_ids <- decode.optional_field(
    "skill_ids",
    None,
    decode.list(decode.string) |> decode.map(Some),
  )
  decode.success(BotPatchFields(
    name: blank_as_none(name),
    description: description,
    provider_id: blank_as_none(provider_id),
    model: blank_as_none(model),
    system_prompt: system_prompt,
    tools: tools,
    mcp_servers: mcp_servers,
    allow_inbound: allow_inbound,
    context_window: context_window,
    workspace_mode: workspace_mode,
    workspace_net: workspace_net,
    workspace_domains: workspace_domains,
    skill_mode: skill_mode,
    skill_ids: skill_ids,
  ))
}

pub fn parse_bot_patch_json(body: String) -> Result(BotPatchFields, Nil) {
  json.parse(body, using: bot_patch_fields_decoder())
  |> result.map_error(fn(_) { Nil })
}

fn read_bot_patch(
  req: Request(mist.Connection),
) -> Result(BotPatchFields, Nil) {
  case mist.read_body(req, max_body_limit: 1_000_000) {
    Error(_) -> Error(Nil)
    Ok(read) ->
      case bit_array.to_string(read.body) {
        Error(_) -> Error(Nil)
        Ok(body) -> parse_bot_patch_json(body)
      }
  }
}

fn read_provider_patch(
  req: Request(mist.Connection),
) -> Result(ProviderPatchFields, Nil) {
  case mist.read_body(req, max_body_limit: 1_000_000) {
    Error(_) -> Error(Nil)
    Ok(read) ->
      case bit_array.to_string(read.body) {
        Error(_) -> Error(Nil)
        Ok(body) -> parse_provider_patch_json(body)
      }
  }
}

/// A present-but-blank key is the same as an absent one: keep.
fn blank_as_none(value: Option(String)) -> Option(String) {
  case value {
    Some(key) ->
      case string.trim(key) {
        "" -> None
        _ -> Some(key)
      }
    None -> None
  }
}

fn empty_provider_patch(patch: provider.ProviderUpdate) -> Bool {
  option.is_none(patch.name)
  && option.is_none(patch.base_url)
  && option.is_none(patch.api_key)
  && option.is_none(patch.enabled)
}

fn read_body_json(
  req: Request(mist.Connection),
  decoder: decode.Decoder(String),
) -> Result(String, Nil) {
  case mist.read_body(req, max_body_limit: 1_000_000) {
    Error(_) -> Error(Nil)
    Ok(read) ->
      case bit_array.to_string(read.body) {
        Error(_) -> Error(Nil)
        Ok(body) ->
          json.parse(body, using: decoder)
          |> result.map_error(fn(_) { Nil })
      }
  }
}

fn send_response(
  req: Request(mist.Connection),
  registry: process.Subject(thread_registry.Msg),
  id: String,
  thread: process.Subject(thread.Msg),
) -> Response(mist.ResponseData) {
  case read_json(req) {
    Error(_) -> json_response(400, err_json("unreadable body"))
    Ok(text) ->
      case string.trim(text) {
        "" -> json_response(400, err_json("empty message"))
        trimmed -> {
          // Auto-title at the send boundary: this is the only place that
          // sees the outgoing text, so message content never has to cross
          // the thread→registry path. The transcript always carries the
          // system prompt, so "no user message yet" is a count of 1; only
          // the first-ever message titles the thread, and the registry
          // additionally refuses to clobber a manual (or already
          // generated) title.
          // <= 2, not <= 1: an environment thread starts at 2
          // (system prompt + roster row) and its first human send must
          // still auto-title (CodeRabbit review). A plain thread never
          // sits at 2 on a send boundary (first send commits >= 3, a
          // failed one leaves 1).
          let is_first = thread.describe(thread).message_count <= 2
          case thread.send_message(thread, trimmed) {
            thread.Sent -> {
              case is_first {
                True -> {
                  let _ =
                    thread_registry.auto_title(
                      registry,
                      id,
                      thread_registry.title_from_first_message(trimmed),
                    )
                  Nil
                }
                False -> Nil
              }
              json_response(202, json.object([#("ok", json.bool(True))]))
            }
            thread.Busy ->
              json_response(409, err_json("a reply is already streaming"))
            // An archived thread refuses human Sends: same status as Busy —
            // a 409 conflict with the honest reason, no transcript change.
            thread.Refused(reason) -> json_response(409, err_json(reason))
          }
        }
      }
  }
}

// ---------------------------------------------------------------------------
// Provider routes (multi-provider §11, P4)
// ---------------------------------------------------------------------------

/// Masked metadata only — `has_key`, never key material.
fn providers_response(
  providers: process.Subject(provider_registry.Msg),
) -> Response(mist.ResponseData) {
  case provider_registry.list_providers(providers) {
    Ok(all) -> json_response(200, providers_json(all))
    Error(error) -> registry_error_response(error)
  }
}

/// Validation, normalization, and encryption all live in the registry;
/// the route only decodes and maps errors.
fn create_provider_response(
  req: Request(mist.Connection),
  providers: process.Subject(provider_registry.Msg),
) -> Response(mist.ResponseData) {
  case read_provider_create(req) {
    Error(_) -> json_response(400, err_json("unreadable body"))
    Ok(fields) ->
      case
        provider_registry.create(
          providers,
          provider.ProviderParams(
            name: fields.name,
            base_url: fields.base_url,
            api_key: fields.api_key,
          ),
        )
      {
        Ok(created) -> json_response(201, provider_json(created))
        Error(error) -> registry_error_response(error)
      }
  }
}

fn patch_provider_response(
  req: Request(mist.Connection),
  providers: process.Subject(provider_registry.Msg),
  id: String,
) -> Response(mist.ResponseData) {
  case read_provider_patch(req) {
    Error(_) -> json_response(400, err_json("unreadable body"))
    Ok(fields) -> {
      // A present-but-blank api_key means "keep" (there is no
      // remove-key patch), so normalize it away BEFORE the empty check:
      // `{"api_key":"  "}` is an empty patch, not a silent 200.
      let patch =
        provider.ProviderUpdate(
          name: fields.name,
          base_url: fields.base_url,
          api_key: blank_as_none(fields.api_key),
          enabled: fields.enabled,
        )
      case empty_provider_patch(patch) {
        True -> json_response(400, err_json("empty patch"))
        False ->
          case provider_registry.update(providers, id, patch) {
            Ok(updated) -> json_response(200, provider_json(updated))
            Error(error) -> registry_error_response(error)
          }
      }
    }
  }
}

fn delete_provider_response(
  providers: process.Subject(provider_registry.Msg),
  id: String,
) -> Response(mist.ResponseData) {
  case provider_registry.delete(providers, id) {
    // The registry's StillReferenced (the 409 guard) lands in
    // registry_error_response, as does Unknown (404).
    Ok(Nil) ->
      response.new(204)
      |> response.set_body(mist.Bytes(bytes_tree.new()))
    Error(error) -> registry_error_response(error)
  }
}

fn provider_models_response(
  cfg: Config,
  providers: process.Subject(provider_registry.Msg),
  id: String,
) -> Response(mist.ResponseData) {
  // Same budget as the thread-create preflight (the shared rule in
  // thread_create): the live fetch mirrors the endpoint's first-response
  // timeout, plus round-trip headroom.
  case
    provider_registry.list_models(
      providers,
      id,
      thread_create.models_timeout(cfg),
    )
  {
    Ok(models) -> json_response(200, models_json(models))
    Error(error) -> registry_error_response(error)
  }
}

/// The registry's closed error vocabulary onto the plan's status codes
/// (§11). Body text is always `describe`'s fixed string — never operator
/// input beyond the id the caller already knows, never key material.
pub fn registry_error_fields(
  error: provider_registry.RegistryError,
) -> #(Int, String) {
  let status = case error {
    provider_registry.Unknown -> 404
    provider_registry.Disabled -> 400
    provider_registry.InvalidName -> 400
    provider_registry.InvalidBaseUrl -> 400
    provider_registry.DuplicateName -> 409
    provider_registry.StillReferenced -> 409
    provider_registry.DecryptFailed -> 500
    provider_registry.KeyOperationFailed -> 500
    provider_registry.StoreFailed(_) -> 502
    provider_registry.ModelsFailed(_) -> 502
  }
  #(status, provider_registry.describe(error))
}

fn registry_error_response(
  error: provider_registry.RegistryError,
) -> Response(mist.ResponseData) {
  let #(status, message) = registry_error_fields(error)
  json_response(status, err_json(message))
}

// ---------------------------------------------------------------------------
// Bot routes (bots plan P1)
// ---------------------------------------------------------------------------

/// All bots, name-then-id sorted (the registry's order).
fn bots_response(
  bots: process.Subject(bot_registry.Msg),
) -> Response(mist.ResponseData) {
  case bot_registry.list_bots(bots) {
    Ok(all) -> json_response(200, bots_json(all))
    Error(error) -> bot_error_response(error)
  }
}

/// Create: decode, validate `provider_id` against the provider registry
/// THIS LAYER already holds (the friendly 400 — the bot registry never
/// resolves providers; the FK is the backstop), then hand off.
fn create_bot_response(
  req: Request(mist.Connection),
  bots: process.Subject(bot_registry.Msg),
  providers: process.Subject(provider_registry.Msg),
) -> Response(mist.ResponseData) {
  case read_bot_create(req) {
    Error(_) -> json_response(400, err_json("unreadable body"))
    Ok(fields) ->
      case resolve_bot_provider(providers, string.trim(fields.provider_id)) {
        Error(_) -> providers_unavailable_response()
        Ok(None) -> json_response(400, err_json("unknown provider"))
        Ok(Some(provider_id)) ->
          case
            bot_registry.create_bot(
              bots,
              bot.BotParams(
                name: fields.name,
                description: fields.description,
                provider_id: provider_id,
                model: fields.model,
                system_prompt: fields.system_prompt,
                tools: fields.tools,
                mcp_servers: fields.mcp_servers,
                context_window: fields.context_window,
                workspace_mode: fields.workspace_mode,
                workspace_net: fields.workspace_net,
                workspace_domains: fields.workspace_domains,
                skill_mode: fields.skill_mode,
                skill_ids: fields.skill_ids,
              ),
            )
          {
            Ok(created) -> json_response(201, bot_json(created))
            Error(error) -> bot_error_response(error)
          }
      }
  }
}

/// PATCH: present fields replace, absent keep. A present `provider_id`
/// (a PATCH can move a bot between providers) is validated like the
/// create's.
fn patch_bot_response(
  req: Request(mist.Connection),
  bots: process.Subject(bot_registry.Msg),
  id: String,
  providers: process.Subject(provider_registry.Msg),
) -> Response(mist.ResponseData) {
  case read_bot_patch(req) {
    Error(_) -> json_response(400, err_json("unreadable body"))
    Ok(fields) -> {
      let patch =
        bot.BotUpdate(
          name: fields.name,
          description: fields.description,
          provider_id: fields.provider_id,
          model: fields.model,
          system_prompt: fields.system_prompt,
          tools: fields.tools,
          mcp_servers: fields.mcp_servers,
          allow_inbound: fields.allow_inbound,
          context_window: fields.context_window,
          workspace_mode: fields.workspace_mode,
          workspace_net: fields.workspace_net,
          workspace_domains: fields.workspace_domains,
          skill_mode: fields.skill_mode,
          skill_ids: fields.skill_ids,
        )
      case bot.empty_update(patch) {
        True -> json_response(400, err_json("empty patch"))
        False ->
          // A present provider_id (a PATCH can move a bot between
          // providers) is validated and canonicalized like the create's.
          case fields.provider_id {
            Some(ident) ->
              case resolve_bot_provider(providers, string.trim(ident)) {
                Error(_) -> providers_unavailable_response()
                Ok(None) -> json_response(400, err_json("unknown provider"))
                Ok(Some(provider_id)) ->
                  apply_bot_patch(
                    bots,
                    id,
                    bot.BotUpdate(..patch, provider_id: Some(provider_id)),
                  )
              }
            None -> apply_bot_patch(bots, id, patch)
          }
      }
    }
  }
}

fn apply_bot_patch(
  bots: process.Subject(bot_registry.Msg),
  id: String,
  patch: bot.BotUpdate,
) -> Response(mist.ResponseData) {
  case bot_registry.update_bot(bots, id, patch) {
    Ok(updated) -> json_response(200, bot_json(updated))
    Error(error) -> bot_error_response(error)
  }
}

fn delete_bot_response(
  registry: process.Subject(thread_registry.Msg),
  bots: process.Subject(bot_registry.Msg),
  id: String,
) -> Response(mist.ResponseData) {
  case bot_registry.delete_bot(bots, id) {
    // Unguarded by design: threads carry ON DELETE SET NULL provenance,
    // so deleting a bot orphans nothing. The FK already NULLed every
    // stored row inside the delete; this scrub clears the thread
    // registry's in-memory mirror so summaries stop reporting the dead
    // id before the next rehydration.
    Ok(Nil) -> {
      thread_registry.bot_deleted(registry, id)
      response.new(204) |> response.set_body(mist.Bytes(bytes_tree.new()))
    }
    Error(error) -> bot_error_response(error)
  }
}

/// Friendly provider existence check against the registry this layer
/// already holds (the no-cross-registry-edge rule: validation lives with
/// the CALLER, the FK is the backstop). Like `POST /threads`, the
/// identifier may be an id or a name — the id checked first — but
/// unlike a thread create, a DISABLED provider is acceptable (a bot is
/// a template, not a runtime pin: it only blocks NEW threads, and
/// re-aiming the bot is the cure). `Ok(None)` is no matching provider
/// (the friendly 400); `Error(Nil)` is an unreachable registry — a
/// server-side failure the caller maps to 502 like thread create's
/// `ProvidersUnavailable`, never a client 400 (the FK backstop cannot
/// distinguish "no such provider" from "could not ask").
fn resolve_bot_provider(
  providers: process.Subject(provider_registry.Msg),
  ident: String,
) -> Result(Option(String), Nil) {
  case provider_registry.list_providers(providers) {
    Error(_) -> Error(Nil)
    Ok(all) -> {
      let found = case list.find(all, fn(p) { p.id == ident }) {
        Ok(by_id) -> Ok(by_id)
        Error(_) -> list.find(all, fn(p) { p.name == ident })
      }
      Ok(case found {
        Ok(found) -> Some(found.id)
        Error(_) -> None
      })
    }
  }
}

/// The unreachable-provider-registry 502, shared by bot create and
/// PATCH — same status and text as thread create's
/// `ProvidersUnavailable`.
fn providers_unavailable_response() -> Response(mist.ResponseData) {
  json_response(
    502,
    err_json(thread_create.describe(thread_create.ProvidersUnavailable)),
  )
}

/// The bot registry's closed error vocabulary onto status codes —
/// mapped exactly like `registry_error_fields`.
pub fn bot_error_fields(error: bot_registry.RegistryError) -> #(Int, String) {
  let status = case error {
    bot_registry.Unknown -> 404
    bot_registry.InvalidName -> 400
    bot_registry.ReservedName -> 400
    bot_registry.InvalidModel -> 400
    bot_registry.InvalidTools(_) -> 400
    bot_registry.InvalidMcpServers(_) -> 400
    bot_registry.InvalidContextWindow -> 400
    bot_registry.InvalidWorkspaceDomains(_) -> 400
    bot_registry.InvalidSkills(_) -> 400
    bot_registry.DuplicateName -> 409
    bot_registry.ReferencedBySchedules(_) -> 409
    bot_registry.StoreFailed(_) -> 502
  }
  #(status, bot_registry.describe(error))
}

// ---------------------------------------------------------------------------
// Skill routes (`docs/plans/skills.md`, Phase 1)
// ---------------------------------------------------------------------------

fn skills_response(
  skills: process.Subject(skill_registry.Msg),
  req: Request(mist.Connection),
) -> Response(mist.ResponseData) {
  let name_filter = case request.get_query(req) {
    Ok(pairs) ->
      case list.key_find(pairs, "name") {
        Ok(raw) ->
          case string.trim(raw) {
            "" -> None
            slug -> Some(slug)
          }
        Error(_) -> None
      }
    Error(_) -> None
  }
  case skill_registry.list_skills(skills) {
    Error(error) -> skill_error_response(error)
    Ok(all) -> {
      let filtered = case name_filter {
        None -> all
        Some(slug) -> list.filter(all, fn(s) { s.name == slug })
      }
      json_response(200, skills_json(filtered))
    }
  }
}

fn get_skill_response(
  skills: process.Subject(skill_registry.Msg),
  id: String,
) -> Response(mist.ResponseData) {
  case skill_registry.get_skill(skills, id) {
    Ok(found) -> json_response(200, skill_json(found))
    Error(error) -> skill_error_response(error)
  }
}

fn create_skill_response(
  req: Request(mist.Connection),
  skills: process.Subject(skill_registry.Msg),
) -> Response(mist.ResponseData) {
  case read_skill_create(req) {
    Error(_) -> json_response(400, err_json("unreadable body"))
    Ok(params) ->
      case skill_registry.create(skills, params) {
        Ok(created) -> json_response(201, skill_json(created))
        Error(error) -> skill_error_response(error)
      }
  }
}

fn patch_skill_response(
  req: Request(mist.Connection),
  skills: process.Subject(skill_registry.Msg),
  id: String,
) -> Response(mist.ResponseData) {
  case read_skill_patch(req) {
    Error(_) -> json_response(400, err_json("unreadable body"))
    Ok(patch) ->
      case
        option.is_none(patch.name)
        && option.is_none(patch.description)
        && option.is_none(patch.body)
      {
        True -> json_response(400, err_json("empty patch"))
        False ->
          case skill_registry.update(skills, id, patch) {
            Ok(updated) -> json_response(200, skill_json(updated))
            Error(error) -> skill_error_response(error)
          }
      }
  }
}

fn delete_skill_response(
  skills: process.Subject(skill_registry.Msg),
  id: String,
) -> Response(mist.ResponseData) {
  case skill_registry.delete(skills, id) {
    Ok(Nil) ->
      response.new(204) |> response.set_body(mist.Bytes(bytes_tree.new()))
    Error(error) -> skill_error_response(error)
  }
}

fn list_skill_files_response(
  skills: process.Subject(skill_registry.Msg),
  id: String,
) -> Response(mist.ResponseData) {
  case skill_registry.list_files(skills, id) {
    Ok(files) -> json_response(200, skill_files_json(files))
    Error(error) -> skill_error_response(error)
  }
}

fn get_skill_file_response(
  skills: process.Subject(skill_registry.Msg),
  id: String,
  path: String,
) -> Response(mist.ResponseData) {
  case skill_registry.get_file(skills, id, path) {
    Ok(file) -> json_response(200, skill_file_json(file))
    Error(error) -> skill_error_response(error)
  }
}

fn put_skill_file_response(
  req: Request(mist.Connection),
  skills: process.Subject(skill_registry.Msg),
  id: String,
  path: String,
) -> Response(mist.ResponseData) {
  case read_skill_file_put(req, path) {
    Error(_) -> json_response(400, err_json("unreadable body"))
    Ok(input) ->
      case skill_registry.upsert_file(skills, id, input) {
        Ok(saved) -> json_response(200, skill_file_json(saved))
        Error(error) -> skill_error_response(error)
      }
  }
}

fn delete_skill_file_response(
  skills: process.Subject(skill_registry.Msg),
  id: String,
  path: String,
) -> Response(mist.ResponseData) {
  case skill_registry.delete_file(skills, id, path) {
    Ok(Nil) ->
      response.new(204) |> response.set_body(mist.Bytes(bytes_tree.new()))
    Error(error) -> skill_error_response(error)
  }
}

fn import_skill_response(
  req: Request(mist.Connection),
  skills: process.Subject(skill_registry.Msg),
) -> Response(mist.ResponseData) {
  case read_skill_import(req) {
    Error(_) -> json_response(400, err_json("unreadable body"))
    Ok(#(skill_md, files)) ->
      case skill_registry.import_skill(skills, skill_md, files) {
        Ok(created) -> json_response(201, skill_json(created))
        Error(error) -> skill_error_response(error)
      }
  }
}

fn export_skill_response(
  skills: process.Subject(skill_registry.Msg),
  id: String,
) -> Response(mist.ResponseData) {
  case skill_registry.export_skill(skills, id) {
    Ok(#(skill_md, files)) ->
      json_response(
        200,
        json.object([
          #("skill_md", json.string(skill_md)),
          #("files", json.array(files, skill_file_json)),
        ]),
      )
    Error(error) -> skill_error_response(error)
  }
}

fn read_skill_file_put(
  req: Request(mist.Connection),
  path: String,
) -> Result(skill.SkillFileInput, Nil) {
  case mist.read_body(req, max_body_limit: 1_000_000) {
    Error(_) -> Error(Nil)
    Ok(read) ->
      case bit_array.to_string(read.body) {
        Error(_) -> Error(Nil)
        Ok(body) -> {
          let decoder = {
            use content <- decode.field("content", decode.string)
            use executable <- decode.optional_field(
              "executable",
              False,
              decode.bool,
            )
            decode.success(skill.SkillFileInput(
              path: path,
              content: content,
              executable: executable,
            ))
          }
          json.parse(body, using: decoder)
          |> result.map_error(fn(_) { Nil })
        }
      }
  }
}

fn read_skill_import(
  req: Request(mist.Connection),
) -> Result(#(String, List(skill.SkillFileInput)), Nil) {
  case mist.read_body(req, max_body_limit: 2_097_152) {
    Error(_) -> Error(Nil)
    Ok(read) ->
      case bit_array.to_string(read.body) {
        Error(_) -> Error(Nil)
        Ok(body) -> {
          let file_decoder = {
            use path <- decode.field("path", decode.string)
            use content <- decode.field("content", decode.string)
            use executable <- decode.optional_field(
              "executable",
              False,
              decode.bool,
            )
            decode.success(skill.SkillFileInput(
              path: path,
              content: content,
              executable: executable,
            ))
          }
          let decoder = {
            use skill_md <- decode.field("skill_md", decode.string)
            use files <- decode.optional_field(
              "files",
              [],
              decode.list(file_decoder),
            )
            decode.success(#(skill_md, files))
          }
          json.parse(body, using: decoder)
          |> result.map_error(fn(_) { Nil })
        }
      }
  }
}

pub fn skill_files_json(files: List(skill.SkillFileView)) -> Json {
  json.object([#("files", json.array(files, skill_file_json))])
}

pub fn skill_file_json(f: skill.SkillFileView) -> Json {
  json.object([
    #("path", json.string(f.path)),
    #("content", json.string(f.content)),
    #("executable", json.bool(f.executable)),
    #("read_only", json.bool(f.read_only)),
    #("updated_at", case f.updated_at {
      Some(ts) -> json.int(ts)
      None -> json.null()
    }),
  ])
}

fn read_skill_create(
  req: Request(mist.Connection),
) -> Result(skill.SkillParams, Nil) {
  case mist.read_body(req, max_body_limit: 1_000_000) {
    Error(_) -> Error(Nil)
    Ok(read) ->
      case bit_array.to_string(read.body) {
        Error(_) -> Error(Nil)
        Ok(body) -> {
          let decoder = {
            use name <- decode.field("name", decode.string)
            use description <- decode.field("description", decode.string)
            use skill_body <- decode.field("body", decode.string)
            decode.success(skill.SkillParams(
              name: name,
              description: description,
              body: skill_body,
            ))
          }
          json.parse(body, using: decoder)
          |> result.map_error(fn(_) { Nil })
        }
      }
  }
}

fn read_skill_patch(
  req: Request(mist.Connection),
) -> Result(skill.SkillUpdate, Nil) {
  case mist.read_body(req, max_body_limit: 1_000_000) {
    Error(_) -> Error(Nil)
    Ok(read) ->
      case bit_array.to_string(read.body) {
        Error(_) -> Error(Nil)
        Ok(body) -> {
          let decoder = {
            use name <- decode.optional_field(
              "name",
              None,
              decode.optional(decode.string),
            )
            use description <- decode.optional_field(
              "description",
              None,
              decode.optional(decode.string),
            )
            use skill_body <- decode.optional_field(
              "body",
              None,
              decode.optional(decode.string),
            )
            decode.success(skill.SkillUpdate(
              name: name,
              description: description,
              body: skill_body,
            ))
          }
          json.parse(body, using: decoder)
          |> result.map_error(fn(_) { Nil })
        }
      }
  }
}

pub fn skill_error_fields(
  error: skill_registry.RegistryError,
) -> #(Int, String) {
  let status = case error {
    skill_registry.Unknown | skill_registry.FileNotFound -> 404
    skill_registry.InvalidName
    | skill_registry.InvalidDescription
    | skill_registry.DescriptionTooLong
    | skill_registry.InvalidBody
    | skill_registry.BodyTooLarge(_)
    | skill_registry.InvalidPath
    | skill_registry.FileTooLarge(_)
    | skill_registry.TooManyFiles(_)
    | skill_registry.FilesTotalTooLarge(_)
    | skill_registry.InvalidImport(_) -> 400
    skill_registry.DuplicateName | skill_registry.ReservedName -> 409
    skill_registry.ReadOnly -> 405
    skill_registry.StoreFailed(_) -> 502
  }
  #(status, skill_registry.describe(error))
}

fn skill_error_response(
  error: skill_registry.RegistryError,
) -> Response(mist.ResponseData) {
  let #(status, message) = skill_error_fields(error)
  json_response(status, err_json(message))
}

pub fn skills_json(all: List(skill.SkillView)) -> Json {
  json.object([#("skills", json.array(all, skill_json))])
}

pub fn skill_json(s: skill.SkillView) -> Json {
  json.object([
    #("id", json.string(s.id)),
    #("source", json.string(skill.source_kind_to_string(s.source))),
    #("read_only", json.bool(s.read_only)),
    #("name", json.string(s.name)),
    #("description", json.string(s.description)),
    #("body", json.string(s.body)),
    #("bot_count", json.int(s.bot_count)),
    #("created_at", optional_int_json(s.created_at)),
    #("updated_at", optional_int_json(s.updated_at)),
  ])
}

fn bot_error_response(
  error: bot_registry.RegistryError,
) -> Response(mist.ResponseData) {
  let #(status, message) = bot_error_fields(error)
  json_response(status, err_json(message))
}

// ---------------------------------------------------------------------------
// Thread metadata routes (PATCH / DELETE)
// ---------------------------------------------------------------------------

/// The PATCH /threads/<id> body: present keys are applied, absent keys
/// untouched. Presence of `title` implies a manual rename.
pub type PatchFields {
  PatchFields(
    title: Option(String),
    pinned: Option(Bool),
    tags: Option(List(String)),
    archived: Option(Bool),
  )
}

fn empty_patch(fields: PatchFields) -> Bool {
  option.is_none(fields.title)
  && option.is_none(fields.pinned)
  && option.is_none(fields.tags)
  && option.is_none(fields.archived)
}

pub fn patch_fields_decoder() -> decode.Decoder(PatchFields) {
  use title <- decode.optional_field(
    "title",
    None,
    decode.optional(decode.string),
  )
  use pinned <- decode.optional_field(
    "pinned",
    None,
    decode.optional(decode.bool),
  )
  use tags <- decode.optional_field(
    "tags",
    None,
    decode.optional(decode.list(decode.string)),
  )
  use archived <- decode.optional_field(
    "archived",
    None,
    decode.optional(decode.bool),
  )
  decode.success(PatchFields(title:, pinned:, tags:, archived:))
}

pub fn parse_patch_json(body: String) -> Result(PatchFields, Nil) {
  json.parse(body, using: patch_fields_decoder())
  |> result.map_error(fn(_) { Nil })
}

fn read_patch(req: Request(mist.Connection)) -> Result(PatchFields, Nil) {
  case mist.read_body(req, max_body_limit: 1_000_000) {
    Error(_) -> Error(Nil)
    Ok(read) ->
      case bit_array.to_string(read.body) {
        Error(_) -> Error(Nil)
        Ok(body) -> parse_patch_json(body)
      }
  }
}

fn patch_thread_response(
  req: Request(mist.Connection),
  registry: process.Subject(thread_registry.Msg),
  id: String,
) -> Response(mist.ResponseData) {
  case read_patch(req) {
    Error(_) -> json_response(400, err_json("unreadable body"))
    Ok(fields) ->
      case empty_patch(fields) {
        True -> json_response(400, err_json("empty patch"))
        False ->
          case fields.title {
            Some(title) ->
              case string.trim(title) {
                "" -> json_response(400, err_json("empty title"))
                _ -> apply_patch(registry, id, fields)
              }
            None -> apply_patch(registry, id, fields)
          }
      }
  }
}

/// Apply the present fields, then answer with the refreshed summary.
fn apply_patch(
  registry: process.Subject(thread_registry.Msg),
  id: String,
  fields: PatchFields,
) -> Response(mist.ResponseData) {
  // Invariant: an archived thread is never pinned. A patch that pins an
  // archived thread without restoring it in the same call is rejected
  // wholesale (409) — one that restores *and* pins is fine, because the
  // archive state applies before the pin below.
  let find =
    thread_registry.list_threads(registry)
    |> list.find(fn(summary) { summary.id == id })
  case find {
    Error(_) -> json_response(404, err_json("thread not found"))
    Ok(current) -> {
      let restores = fields.archived == Some(False)
      let pin_conflicts = case fields.pinned {
        Some(True) -> current.archived && !restores
        _ -> False
      }
      case pin_conflicts {
        True -> json_response(409, err_json("cannot pin an archived thread"))
        False -> {
          let applied =
            [
              // Archive state first, so a restore+pin patch applies cleanly.
              case fields.archived {
                Some(archived) ->
                  thread_registry.set_archived(registry, id, archived)
                None -> True
              },
              case fields.title {
                Some(title) -> thread_registry.set_title(registry, id, title)
                None -> True
              },
              case fields.tags {
                Some(tags) -> thread_registry.set_tags(registry, id, tags)
                None -> True
              },
              case fields.pinned {
                Some(pinned) -> thread_registry.set_pinned(registry, id, pinned)
                None -> True
              },
            ]
            |> list.all(fn(ok) { ok })
          case applied {
            False -> json_response(404, err_json("thread not found"))
            True ->
              case
                thread_registry.list_threads(registry)
                |> list.find(fn(summary) { summary.id == id })
              {
                Ok(summary) -> json_response(200, thread_summary_json(summary))
                Error(_) -> json_response(404, err_json("thread not found"))
              }
          }
        }
      }
    }
  }
}

fn delete_thread_response(
  registry: process.Subject(thread_registry.Msg),
  id: String,
) -> Response(mist.ResponseData) {
  case thread_registry.delete_thread(registry, id) {
    // Hard removal: the registry stopped the child actor first, so a
    // streaming turn is cancelled (partial reply committed) and the row
    // disappears.
    True ->
      response.new(204)
      |> response.set_body(mist.Bytes(bytes_tree.new()))
    False -> json_response(404, err_json("thread not found"))
  }
}

fn stop_response(
  thread: process.Subject(thread.Msg),
) -> Response(mist.ResponseData) {
  thread.stop(thread)
  json_response(202, json.object([#("ok", json.bool(True))]))
}

// ---------------------------------------------------------------------------
// Node routes (environments plan Phase 2b-3)
// ---------------------------------------------------------------------------

/// The POST /nodes body: `{"name": …, "thread": …}` — the node row is
/// bound to its thread (per-thread node names), so the credential's
/// thread is REQUIRED; everything else (id, token, hashes, stamps) is
/// minted server-side.
pub type NodeCreateFields {
  NodeCreateFields(name: String, thread: String)
}

pub fn node_create_fields_decoder() -> decode.Decoder(NodeCreateFields) {
  use name <- decode.field("name", decode.string)
  use thread <- decode.field("thread", decode.string)
  decode.success(NodeCreateFields(name:, thread:))
}

pub fn parse_node_create_json(body: String) -> Result(NodeCreateFields, Nil) {
  json.parse(body, using: node_create_fields_decoder())
  |> result.map_error(fn(_) { Nil })
}

/// The POST /nodes/pair body: `{"code": …, "name": …, "thread": …}` —
/// a TUI host redeeming a pairing code for its node credential.
/// `thread` is OPTIONAL: the grant's pinned thread by default; the
/// launcher's NEXUS_THREAD override rides here so the row is bound to
/// the thread the TUI will actually join.
pub type NodePairFields {
  NodePairFields(code: String, name: String, thread: Option(String))
}

pub fn node_pair_fields_decoder() -> decode.Decoder(NodePairFields) {
  use code <- decode.field("code", decode.string)
  use name <- decode.field("name", decode.string)
  use thread <- decode.optional_field(
    "thread",
    option.None,
    decode.optional(decode.string),
  )
  decode.success(NodePairFields(code:, name:, thread:))
}

pub fn parse_node_pair_json(body: String) -> Result(NodePairFields, Nil) {
  json.parse(body, using: node_pair_fields_decoder())
  |> result.map_error(fn(_) { Nil })
}

fn read_node_create(
  req: Request(mist.Connection),
) -> Result(NodeCreateFields, Nil) {
  case mist.read_body(req, max_body_limit: 1_000_000) {
    Error(_) -> Error(Nil)
    Ok(read) ->
      case bit_array.to_string(read.body) {
        Error(_) -> Error(Nil)
        Ok(body) -> parse_node_create_json(body)
      }
  }
}

fn read_node_pair(
  req: Request(mist.Connection),
) -> Result(NodePairFields, Nil) {
  // A redemption body is ~100 bytes (43-char code + name). The admin
  // route's 1 MB headroom buys nothing on a PUBLIC route — cap tight
  // so an unauthenticated caller cannot make the server buffer (then
  // per-grant hash) megabytes of junk code (cubic review).
  case mist.read_body(req, max_body_limit: 4096) {
    Error(_) -> Error(Nil)
    Ok(read) ->
      case bit_array.to_string(read.body) {
        Error(_) -> Error(Nil)
        Ok(body) -> parse_node_pair_json(body)
      }
  }
}

/// Rows without secrets: the token HASH never rides the wire (it is
/// public-by-nature in the row, but there is no reason to serve it).
fn node_json(row: store.StoredNode) -> Json {
  json.object([
    #("id", json.string(row.id)),
    #("thread_id", json.string(row.thread_id)),
    #("name", json.string(row.name)),
    #("created_at", json.int(row.created_at)),
    #("created_at_rfc3339", json.string(timing.wall_to_rfc3339(row.created_at))),
    #("last_seen_at", case row.last_seen_at {
      Some(at) -> json.int(at)
      None -> json.null()
    }),
  ])
}

fn nodes_response(store: store.Store) -> Response(mist.ResponseData) {
  case store.list_nodes() {
    Ok(rows) ->
      json_response(200, json.object([#("nodes", json.array(rows, node_json))]))
    Error(_) -> json_response(502, err_json("store unavailable"))
  }
}

/// Pair: validate the name + thread, mint the token (32 random bytes,
/// URL-safe base64 — query-string safe for `/node/ws?token=`), store
/// only the hash, answer the plaintext EXACTLY ONCE. The row is bound
/// to its thread (per-thread node names); collision with a live name
/// IN THAT THREAD is the friendly 409 (the schema's UNIQUE is the
/// backstop).
fn create_node_response(
  req: Request(mist.Connection),
  store: store.Store,
  registry: process.Subject(thread_registry.Msg),
) -> Response(mist.ResponseData) {
  case read_node_create(req) {
    Error(_) -> json_response(400, err_json("unreadable body"))
    Ok(fields) ->
      case node.valid_name(fields.name) {
        Error(reason) -> json_response(400, err_json(reason))
        Ok(name) ->
          // The row binds to its thread, so the thread must exist —
          // the same ask the /node/ws upgrade uses (a dormant thread
          // lazy-starts; harmless, the join would wake it anyway).
          case thread_registry.get(registry, fields.thread) {
            Error(_) -> json_response(404, err_json("thread not found"))
            Ok(_) ->
              case node_name_free(store, fields.thread, name) {
                Error(resp) -> resp
                Ok(Nil) ->
                  case mint_node(store, fields.thread, name) {
                    Error(resp) -> resp
                    Ok(#(token, row)) ->
                      json_response(
                        201,
                        json.object([
                          #("id", json.string(row.id)),
                          #("name", json.string(row.name)),
                          #("thread_id", json.string(row.thread_id)),
                          // The plaintext answers ONCE, here — the stored
                          // row carries only the hash, and no later route
                          // can recover it.
                          #("token", json.string(token)),
                          #("created_at", json.int(row.created_at)),
                        ]),
                      )
                  }
              }
          }
      }
  }
}

/// The friendly duplicate-name pre-check shared by both mint routes
/// (the bot registry's pattern), scoped to the THREAD (per-thread node
/// names): the seam's single-error type cannot distinguish "missing"
/// from "store down", but `list_nodes` answers unambiguously — the
/// schema's UNIQUE is the cross-instance backstop either way.
fn node_name_free(
  store: store.Store,
  thread_id: String,
  name: String,
) -> Result(Nil, Response(mist.ResponseData)) {
  case store.list_nodes() {
    Error(_) -> Error(json_response(502, err_json("store unavailable")))
    Ok(rows) ->
      case
        list.find(rows, fn(row) {
          row.name == name && row.thread_id == thread_id
        })
      {
        Ok(_) ->
          Error(json_response(409, err_json("node name is already paired")))
        Error(_) -> Ok(Nil)
      }
  }
}

/// Mint a node row + its one-time plaintext token — the ONE mint path,
/// shared by the UI-token `POST /nodes` and the public pairing
/// exchange, so the two can never drift. The row binds to its thread
/// (per-thread node names). Errors are the ready-made responses the
/// routes answer verbatim.
fn mint_node(
  store: store.Store,
  thread_id: String,
  name: String,
) -> Result(#(String, store.StoredNode), Response(mist.ResponseData)) {
  let token =
    crypto.strong_random_bytes(32)
    |> bit_array.base64_url_encode(False)
  let id =
    crypto.strong_random_bytes(8)
    |> bit_array.base16_encode
    |> string.lowercase
    |> fn(hex) { "n" <> hex }
  let row =
    node.Node(
      id: id,
      thread_id: thread_id,
      name: name,
      token_hash: node.hash_token(token),
      created_at: timing.wall_now_s(),
      last_seen_at: option.None,
    )
  case store.insert_node(row) {
    Ok(Nil) -> Ok(#(token, row))
    Error(_) -> {
      let #(status, message) =
        node_insert_failure(store.list_nodes(), thread_id, name)
      Error(json_response(status, err_json(message)))
    }
  }
}

/// Find the live grant a presented code redeems: constant-time verify
/// per row (the node-token discipline — grants are few, one-hour
/// rows), with the expiry check beside it so EXPIRED, REVOKED, and
/// UNKNOWN codes answer one merged 404: the exchange must not become
/// a code oracle.
fn find_live_grant(
  store: store.Store,
  code: String,
  now_s: Int,
) -> Result(store.StoredGrant, Response(mist.ResponseData)) {
  case store.list_node_grants() {
    Error(_) -> Error(json_response(502, err_json("store unavailable")))
    Ok(rows) ->
      case
        list.find(rows, fn(grant) {
          node.grant_live(grant, now_s)
          && node.verify_token(code, grant.code_hash)
        })
      {
        Ok(grant) -> Ok(grant)
        Error(_) ->
          Error(json_response(404, err_json("unknown or expired pairing code")))
      }
  }
}

/// The PUBLIC exchange (tui-pairing plan Phase A): a TUI host redeems
/// a pairing code for a node credential plus its thread — the host
/// needs no UI token and no thread knowledge. Multi-use by design:
/// every exchange mints a NEW node row (several hosts from one URL)
/// and bumps the grant's diagnostics. A code must NEVER authorize
/// taking over an existing name — a grant mints new nodes, nothing
/// else — so the name pre-check/409 path is the same as the admin
/// route's, scoped to the thread the row will bind to (per-thread
/// node names): the request's `thread` override, else the grant's
/// pin.
fn node_pair_response(
  req: Request(mist.Connection),
  store: store.Store,
  registry: process.Subject(thread_registry.Msg),
) -> Response(mist.ResponseData) {
  case read_node_pair(req) {
    Error(_) -> json_response(400, err_json("unreadable body"))
    Ok(fields) ->
      // The name gate runs BEFORE the code check — the ordering is
      // load-bearing: with the code first, an invalid-name probe
      // distinguishes a live code (400, name check reached) from a
      // bogus one (404, short-circuit) — exactly the oracle the
      // merged 404 exists to prevent. Name-first, an invalid name
      // answers 400 unconditionally, and code state shows only through
      // an otherwise-valid redemption: free name → 201/404, taken name
      // → 409. The collision check deliberately stays AFTER the code
      // check — the reverse order would let an anonymous caller
      // enumerate node names with a garbage code (409 taken vs 404
      // free).
      case node.valid_name(fields.name) {
        Error(reason) -> json_response(400, err_json(reason))
        Ok(name) ->
          case find_live_grant(store, fields.code, timing.wall_now_s()) {
            Error(resp) -> resp
            Ok(grant) ->
              // The EFFECTIVE thread: the request's override (the
              // launcher's NEXUS_THREAD), else the grant's pin. v1
              // grants always pin, so only a future unpinned grant
              // shape without an override lands here — refuse rather
              // than mint an unjoinable row.
              case effective_thread(fields.thread, grant.thread_id) {
                Error(_) ->
                  json_response(
                    400,
                    err_json("grant is not pinned to a thread; pass \"thread\""),
                  )
                Ok(thread_id) ->
                  // The row binds to its thread (per-thread names), so
                  // the effective thread must EXIST — the admin route's
                  // ask (a stolen code already carries instance-wide
                  // authority v1, so the wake is not an escalation).
                  case thread_registry.get(registry, thread_id) {
                    Error(_) -> json_response(404, err_json("thread not found"))
                    Ok(_) ->
                      case node_name_free(store, thread_id, name) {
                        Error(resp) -> resp
                        Ok(Nil) ->
                          case mint_node(store, thread_id, name) {
                            Error(resp) -> resp
                            Ok(#(token, row)) -> {
                              // Best-effort diagnostics (the touch_node rule):
                              // use_count + last_used_at for the info pane.
                              let _ = store.touch_node_grant(grant.id)
                              json_response(
                                201,
                                json.object([
                                  #("id", json.string(row.id)),
                                  #("name", json.string(row.name)),
                                  #("token", json.string(token)),
                                  #("thread_id", json.string(thread_id)),
                                  #("created_at", json.int(row.created_at)),
                                ]),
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

/// The exchange's effective thread: the request's `thread` override,
/// else the grant's pinned thread (the option.or precedence). Pure,
/// offline-testable.
pub fn effective_thread(
  override: Option(String),
  pinned: Option(String),
) -> Result(String, Nil) {
  case override {
    Some(thread) -> Ok(thread)
    None ->
      case pinned {
        Some(thread) -> Ok(thread)
        None -> Error(Nil)
      }
  }
}

/// The insert's failure mapping (cubic review): a concurrent pair of
/// the same (thread, name) can lose the pre-check race and hit the
/// unique index — re-check before calling it a store failure, so the
/// loser gets the same friendly 409. Pure over the re-listed rows (the
/// race itself cannot be staged through the seam: the mock rejects
/// against the same state the pre-check reads), hence offline-testable
/// directly.
pub fn node_insert_failure(
  listing: Result(List(store.StoredNode), store.StoreError),
  thread_id: String,
  name: String,
) -> #(Int, String) {
  case listing {
    Error(_) -> #(502, "store unavailable")
    Ok(rows) ->
      case
        list.find(rows, fn(r) { r.name == name && r.thread_id == thread_id })
      {
        Ok(_) -> #(409, "node name is already paired")
        Error(_) -> #(502, "store unavailable")
      }
  }
}

/// Revoke = row delete (the 2b-1 posture): the token's authority is
/// gone at once for FUTURE connections; an already-live connection is
/// not retroactively killed (v1 — documented in the plan's as-built
/// deltas). Idempotent: deleting an absent id succeeds.
fn delete_node_response(
  store: store.Store,
  id: String,
) -> Response(mist.ResponseData) {
  case store.delete_node(id) {
    Ok(Nil) ->
      response.new(204)
      |> response.set_body(mist.Bytes(bytes_tree.new()))
    Error(_) -> json_response(502, err_json("store unavailable"))
  }
}

// ---------------------------------------------------------------------------
// Pure helpers (offline-testable)
// ---------------------------------------------------------------------------

/// Session cookie name over HTTP.
pub const session_cookie_name = "nexus_session"

/// Host-prefixed session cookie name when `Secure` is enabled.
pub const secure_session_cookie_name = "__Host-nexus_session"

/// Minimum interval (seconds) between sliding `last_seen_at` writes on a
/// session so normal browsing does not write on every request.
const session_touch_interval_s = 300

/// Minimum interval (seconds) between `last_used_at` writes on a scoped API
/// key so scripted traffic does not write on every request.
const api_key_touch_interval_s = 300

/// Maximum form body bytes for `/setup` and `/login`.
const max_auth_form_bytes = 16_384

/// Extract the raw token from an `Authorization: Bearer <token>` header, if any.
pub fn bearer_token(req: Request(a)) -> Option(String) {
  case request.get_header(req, "authorization") {
    Ok(header) ->
      case string.split_once(string.trim(header), " ") {
        Ok(#(scheme, presented)) ->
          case string.lowercase(scheme) == "bearer" {
            True -> {
              let trimmed = string.trim(presented)
              case trimmed == "" {
                True -> None
                False -> Some(trimmed)
              }
            }
            False -> None
          }
        Error(_) -> None
      }
    Error(_) -> None
  }
}

/// Check optional static `NEXUS_UI_TOKEN` via `Authorization: Bearer` header
/// (constant-time). `?token=` query-string auth is removed (docs/plans/completed/auth.md
/// §1.4).
pub fn bearer_authorized(req: Request(a), token: Option(String)) -> Bool {
  case token, bearer_token(req) {
    Some(expected), Some(presented) ->
      crypto.secure_compare(<<presented:utf8>>, <<expected:utf8>>)
    _, _ -> False
  }
}

/// Extract a named cookie value from the request's `Cookie` header(s).
pub fn cookie_value(req: Request(a), name: String) -> Option(String) {
  req.headers
  |> list.filter(fn(h) { string.lowercase(h.0) == "cookie" })
  |> list.find_map(fn(h) {
    h.1
    |> string.split(";")
    |> list.find_map(fn(part) {
      case string.split_once(string.trim(part), "=") {
        Ok(#(k, v)) if k == name && v != "" -> Ok(v)
        _ -> Error(Nil)
      }
    })
  })
  |> option.from_result
}

/// Extract the session token from `__Host-nexus_session` (preferred) or
/// `nexus_session`.
pub fn session_cookie_token(req: Request(a)) -> Option(String) {
  case cookie_value(req, secure_session_cookie_name) {
    Some(tok) -> Some(tok)
    None -> cookie_value(req, session_cookie_name)
  }
}

/// Authenticate an incoming request via:
/// 1. `Authorization: Bearer <NEXUS_UI_TOKEN>` (optional admin automation token),
/// 2. `Authorization: Bearer nxk_...` (scoped API key backed by `api_key` +
///    active `account`, effective role clamped to `min(key.role, account.role)`),
/// 3. `HttpOnly` session cookie backed by `account_session` + active `account`.
pub fn authenticate_request(
  cfg: Config,
  store: store.Store,
  req: Request(a),
) -> Result(auth.Principal, Nil) {
  case bearer_authorized(req, cfg.ui_token) {
    True ->
      Ok(auth.Principal(
        account_id: None,
        username: "token",
        role: auth.Admin,
        method: auth.StaticToken,
      ))
    False ->
      case bearer_token(req) {
        Some(raw_bearer) ->
          case auth.is_api_key_token(raw_bearer) {
            False -> Error(Nil)
            True -> {
              let token_hash = auth.hash_token(raw_bearer)
              case store.get_api_key_by_token_hash(token_hash) {
                Ok(Some(resolved)) -> {
                  let now_s = timing.wall_now_s()
                  case auth.resolve_api_key_principal(resolved, now_s) {
                    Error(Nil) -> Error(Nil)
                    Ok(principal) -> {
                      let should_touch = case resolved.key.last_used_at {
                        None -> True
                        Some(last) -> now_s - last >= api_key_touch_interval_s
                      }
                      case should_touch {
                        True -> {
                          let _ = store.touch_api_key(resolved.key.id, now_s)
                          Nil
                        }
                        False -> Nil
                      }
                      Ok(principal)
                    }
                  }
                }
                _ -> Error(Nil)
              }
            }
          }
        None ->
          case session_cookie_token(req) {
            None -> Error(Nil)
            Some(raw_token) -> {
              let token_hash = auth.hash_token(raw_token)
              case store.get_account_session_by_token_hash(token_hash) {
                Ok(Some(resolved)) -> {
                  let now_s = timing.wall_now_s()
                  case
                    auth.session_live(resolved.session, now_s)
                    && auth.account_active(resolved.account)
                  {
                    False -> Error(Nil)
                    True -> {
                      case
                        now_s - resolved.session.last_seen_at
                        >= session_touch_interval_s
                      {
                        True -> {
                          let _ =
                            store.touch_account_session(
                              resolved.session.id,
                              now_s,
                            )
                          Nil
                        }
                        False -> Nil
                      }
                      Ok(auth.Principal(
                        account_id: Some(resolved.account.id),
                        username: resolved.account.username,
                        role: resolved.account.role,
                        method: auth.SessionCookie(resolved.session.id),
                      ))
                    }
                  }
                }
                _ -> Error(Nil)
              }
            }
          }
      }
  }
}

fn is_secure_cookie_request(cfg: Config, req: Request(a)) -> Bool {
  case cfg.secure_cookies {
    True -> True
    False ->
      case request.get_header(req, "x-forwarded-proto") {
        Ok(proto) -> string.lowercase(string.trim(proto)) == "https"
        Error(_) -> False
      }
  }
}

fn set_session_cookie_header(
  cfg: Config,
  req: Request(a),
  token: String,
  ttl_s: Int,
) -> String {
  let secure = is_secure_cookie_request(cfg, req)
  let name = case secure {
    True -> secure_session_cookie_name
    False -> session_cookie_name
  }
  let base =
    name
    <> "="
    <> token
    <> "; HttpOnly; SameSite=Lax; Path=/; Max-Age="
    <> int.to_string(ttl_s)
  case secure {
    True -> base <> "; Secure"
    False -> base
  }
}

fn clear_session_cookie_headers(cfg: Config, req: Request(a)) -> List(String) {
  let secure = is_secure_cookie_request(cfg, req)
  let plain =
    session_cookie_name <> "=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0"
  case secure {
    True -> [
      secure_session_cookie_name
        <> "=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0; Secure",
      plain,
    ]
    False -> [plain]
  }
}

fn request_host(req: Request(a)) -> String {
  case request.get_header(req, "host") {
    Ok(h) if h != "" -> h
    _ ->
      case req.port {
        Some(p) -> req.host <> ":" <> int.to_string(p)
        None -> req.host
      }
  }
}

fn origin_header_matches(cfg: Config, req: Request(a), origin: String) -> Bool {
  auth.origin_matches(origin, request_host(req), cfg.public_url)
}

fn ws_origin_ok(
  cfg: Config,
  req: Request(a),
  principal: auth.Principal,
) -> Bool {
  case principal.method {
    auth.StaticToken | auth.ApiKey(_) -> True
    auth.SessionCookie(_) ->
      case request.get_header(req, "origin") {
        Ok(origin) -> origin_header_matches(cfg, req, origin)
        Error(_) -> False
      }
  }
}

fn csrf_origin_ok(
  cfg: Config,
  req: Request(a),
  principal: auth.Principal,
) -> Bool {
  case principal.method, req.method {
    auth.SessionCookie(_), Post
    | auth.SessionCookie(_), Patch
    | auth.SessionCookie(_), Delete
    ->
      case request.get_header(req, "origin") {
        Ok(origin) -> origin_header_matches(cfg, req, origin)
        // Browsers always attach Origin to POST/PATCH/DELETE, and non-browser
        // automation uses Authorization: Bearer (StaticToken), so a missing
        // Origin on a cookie-authenticated mutation is rejected like /ws.
        Error(_) -> False
      }
    _, _ -> True
  }
}

fn form_origin_ok(cfg: Config, req: Request(a)) -> Bool {
  case request.get_header(req, "origin") {
    Ok(origin) -> origin_header_matches(cfg, req, origin)
    Error(_) -> True
  }
}

fn login_redirect_location(req: Request(a)) -> String {
  let path = case req.path {
    "" -> "/"
    p -> p
  }
  let full = case req.query {
    Some(q) if q != "" -> path <> "?" <> q
    _ -> path
  }
  case full == "/" {
    True -> "/login"
    False -> "/login?next=" <> uri.percent_encode(full)
  }
}

fn redirect_303(location: String) -> Response(mist.ResponseData) {
  response.new(303)
  |> response.set_header("location", location)
  |> response.set_body(mist.Bytes(bytes_tree.new()))
}

fn html_response(status: Int, body: String) -> Response(mist.ResponseData) {
  response.new(status)
  |> response.set_header("content-type", "text/html; charset=utf-8")
  |> response.set_header("cache-control", "no-store")
  |> response.set_body(mist.Bytes(bytes_tree.from_string(body)))
}

fn parse_form_body(
  req: Request(mist.Connection),
) -> Result(List(#(String, String)), Nil) {
  use req <- result.try(
    mist.read_body(req, max_auth_form_bytes) |> result.replace_error(Nil),
  )
  use raw <- result.try(bit_array.to_string(req.body))
  // application/x-www-form-urlencoded encodes spaces as '+'
  let normalized = string.replace(raw, "+", "%20")
  uri.parse_query(normalized)
}

fn form_field(fields: List(#(String, String)), key: String) -> String {
  case list.key_find(fields, key) {
    Ok(v) -> v
    Error(_) -> ""
  }
}

fn client_ip_key(req: Request(mist.Connection)) -> String {
  // Always use the server-observed peer address from mist rather than trusting
  // client-spoofable X-Forwarded-For headers.
  case mist.get_connection_info(req.body) {
    Ok(info) -> mist.ip_address_to_string(info.ip_address)
    Error(Nil) -> "direct"
  }
}

fn setup_get_response(store: store.Store) -> Response(mist.ResponseData) {
  case store.count_accounts() {
    Ok(0) -> html_response(200, auth_page.setup_html("", None))
    Ok(_) -> redirect_303("/login")
    Error(_) -> json_response(503, err_json("store unavailable"))
  }
}

fn setup_post_response(
  cfg: Config,
  req: Request(mist.Connection),
  store: store.Store,
) -> Response(mist.ResponseData) {
  case form_origin_ok(cfg, req) {
    False -> forbidden()
    True ->
      case store.count_accounts() {
        Error(_) ->
          json_response(503, err_json("store unavailable"))
          |> response.set_header("connection", "close")
        Ok(n) if n > 0 ->
          redirect_303("/login")
          |> response.set_header("connection", "close")
        Ok(_) ->
          case parse_form_body(req) {
            Error(Nil) ->
              html_response(
                400,
                auth_page.setup_html("", Some("Invalid form submission.")),
              )
            Ok(fields) -> {
              let raw_username = form_field(fields, "username")
              let password = form_field(fields, "password")
              let confirm = form_field(fields, "confirm_password")
              case
                auth.valid_username(raw_username),
                auth.valid_password(password),
                password == confirm
              {
                Error(msg), _, _ ->
                  html_response(
                    400,
                    auth_page.setup_html(raw_username, Some(msg)),
                  )
                Ok(username), Error(msg), _ ->
                  html_response(400, auth_page.setup_html(username, Some(msg)))
                Ok(username), Ok(Nil), False ->
                  html_response(
                    400,
                    auth_page.setup_html(
                      username,
                      Some("Passwords do not match."),
                    ),
                  )
                Ok(username), Ok(Nil), True ->
                  case auth.hash_password(password) {
                    Error(msg) ->
                      html_response(
                        500,
                        auth_page.setup_html(username, Some(msg)),
                      )
                    Ok(password_hash) -> {
                      let now_s = timing.wall_now_s()
                      let account =
                        auth.Account(
                          id: auth.mint_account_id(),
                          username: username,
                          password_hash: password_hash,
                          role: auth.Admin,
                          disabled_at: None,
                          created_at: now_s,
                          updated_at: now_s,
                        )
                      case store.insert_initial_admin(account) {
                        Error(_) ->
                          html_response(
                            503,
                            auth_page.setup_html(
                              username,
                              Some("Failed to create account; please retry."),
                            ),
                          )
                        Ok(False) -> redirect_303("/login")
                        Ok(True) -> {
                          let ttl_s = cfg.session_ttl_days * 86_400
                          let #(token, session) =
                            auth.mint_session(account.id, now_s, ttl_s)
                          case store.insert_account_session(session) {
                            Error(_) -> redirect_303("/login")
                            Ok(Nil) ->
                              redirect_303("/")
                              |> response.set_header(
                                "set-cookie",
                                set_session_cookie_header(
                                  cfg,
                                  req,
                                  token,
                                  ttl_s,
                                ),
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
}

fn login_get_response(
  cfg: Config,
  req: Request(mist.Connection),
  store: store.Store,
) -> Response(mist.ResponseData) {
  case store.count_accounts() {
    Error(_) -> json_response(503, err_json("store unavailable"))
    Ok(0) -> redirect_303("/setup")
    Ok(_) -> {
      let next =
        query_param(req, "next")
        |> option.from_result
        |> auth.sanitize_next_path
      case authenticate_request(cfg, store, req) {
        Ok(_) -> redirect_303(next)
        Error(Nil) -> html_response(200, auth_page.login_html("", next, None))
      }
    }
  }
}

fn login_post_response(
  cfg: Config,
  req: Request(mist.Connection),
  store: store.Store,
  limiter: process.Subject(rate_limit.Msg),
  ip_limiter: process.Subject(rate_limit.Msg),
) -> Response(mist.ResponseData) {
  case form_origin_ok(cfg, req) {
    False -> forbidden()
    True ->
      case store.count_accounts() {
        Error(_) -> json_response(503, err_json("store unavailable"))
        Ok(0) -> redirect_303("/setup")
        Ok(_) ->
          case parse_form_body(req) {
            Error(Nil) ->
              html_response(
                400,
                auth_page.login_html("", "/", Some("Invalid form submission.")),
              )
            Ok(fields) -> {
              let raw_username = string.trim(form_field(fields, "username"))
              let password = form_field(fields, "password")
              let next =
                case form_field(fields, "next") {
                  "" -> None
                  p -> Some(p)
                }
                |> auth.sanitize_next_path
              let now_s = timing.wall_now_s()
              let ip = client_ip_key(req)
              let lower_user = string.lowercase(raw_username)
              let ip_key = "ip:" <> ip
              let pair_key = ip <> ":" <> lower_user
              let user_key = "u:" <> lower_user
              // Short-circuit per-IP limit BEFORE charging the pair or
              // username buckets so a blocked peer cannot exhaust a victim's
              // username budget or grow username buckets.
              let allowed = case rate_limit.allow(ip_limiter, ip_key, now_s) {
                False -> False
                True ->
                  case rate_limit.allow(limiter, pair_key, now_s) {
                    False -> False
                    True -> rate_limit.allow(limiter, user_key, now_s)
                  }
              }
              case allowed {
                False ->
                  html_response(
                    429,
                    auth_page.login_html(
                      raw_username,
                      next,
                      Some(
                        "Too many login attempts. Please wait and try again.",
                      ),
                    ),
                  )
                True -> {
                  case store.get_account_by_username(raw_username) {
                    Error(_) ->
                      html_response(
                        503,
                        auth_page.login_html(
                          raw_username,
                          next,
                          Some("Store unavailable; please retry."),
                        ),
                      )
                    Ok(None) -> {
                      auth.dummy_verify(password)
                      html_response(
                        401,
                        auth_page.login_html(
                          raw_username,
                          next,
                          Some("Invalid username or password."),
                        ),
                      )
                    }
                    Ok(Some(account)) -> {
                      let pw_ok =
                        auth.verify_password(password, account.password_hash)
                      case pw_ok && auth.account_active(account) {
                        False ->
                          html_response(
                            401,
                            auth_page.login_html(
                              raw_username,
                              next,
                              Some("Invalid username or password."),
                            ),
                          )
                        True -> {
                          rate_limit.clear(limiter, pair_key)
                          rate_limit.clear(limiter, user_key)
                          let ttl_s = cfg.session_ttl_days * 86_400
                          let #(token, session) =
                            auth.mint_session(account.id, now_s, ttl_s)
                          case store.insert_account_session(session) {
                            Error(_) ->
                              html_response(
                                503,
                                auth_page.login_html(
                                  raw_username,
                                  next,
                                  Some("Failed to start session; please retry."),
                                ),
                              )
                            Ok(Nil) ->
                              redirect_303(next)
                              |> response.set_header(
                                "set-cookie",
                                set_session_cookie_header(
                                  cfg,
                                  req,
                                  token,
                                  ttl_s,
                                ),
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
  }
}

fn logout_post_response(
  cfg: Config,
  req: Request(mist.Connection),
  store: store.Store,
) -> Response(mist.ResponseData) {
  case form_origin_ok(cfg, req) {
    False -> forbidden()
    True -> {
      case session_cookie_token(req) {
        Some(raw_token) -> {
          let _ =
            store.delete_account_session_by_token_hash(auth.hash_token(
              raw_token,
            ))
          Nil
        }
        None -> Nil
      }
      list.fold(
        clear_session_cookie_headers(cfg, req),
        redirect_303("/login"),
        fn(res, hdr) { response.prepend_header(res, "set-cookie", hdr) },
      )
    }
  }
}

fn query_param(req: Request(a), name: String) -> Result(String, Nil) {
  case request.get_query(req) {
    Ok(pairs) ->
      list.find_map(pairs, fn(pair) {
        case pair {
          #(key, value) if key == name -> Ok(value)
          _ -> Error(Nil)
        }
      })
    Error(_) -> Error(Nil)
  }
}

/// Wire shape for one stored metric sample. Display-only data:
/// it never crosses into `nexus/thread/transcript`.
fn metric_sample_json(sample: thread.MetricSample) -> Json {
  let outcome = case sample.outcome {
    thread.Completed -> "completed"
    thread.Stopped -> "stopped"
    thread.Failed -> "failed"
  }
  json.object([
    #("outcome", json.string(outcome)),
    #("ttft_ms", optional_int_json(sample.ttft_ms)),
    #("duration_ms", json.int(sample.duration_ms)),
    #("token_deltas", json.int(sample.token_deltas)),
    #("prompt_tokens", optional_int_json(sample.prompt_tokens)),
    #("cached_tokens", optional_int_json(sample.cached_tokens)),
    #("stopped_chars", optional_int_json(sample.stopped_chars)),
    #("failure_reason", case sample.failure_reason {
      Some(reason) -> json.string(reason)
      None -> json.null()
    }),
  ])
}

fn metrics_json(samples: List(thread.MetricSample)) -> Json {
  json.array(samples, metric_sample_json)
}

fn optional_int_json(value: Option(Int)) -> Json {
  case value {
    Some(n) -> json.int(n)
    None -> json.null()
  }
}

fn optional_string_json(value: Option(String)) -> Json {
  case value {
    Some(s) -> json.string(s)
    None -> json.null()
  }
}

// ---------------------------------------------------------------------------
// Small response / decode helpers
// ---------------------------------------------------------------------------

fn json_response(status: Int, body: Json) -> Response(mist.ResponseData) {
  response.new(status)
  |> response.set_header("content-type", "application/json")
  |> response.set_body(mist.Bytes(bytes_tree.from_string(json.to_string(body))))
}

fn err_json(message: String) -> Json {
  json.object([#("error", json.string(message))])
}

pub fn models_json(models: List(String)) -> Json {
  json.object([#("models", json.array(models, json.string))])
}

pub fn providers_json(all: List(provider.Provider)) -> Json {
  json.object([#("providers", json.array(all, provider_json))])
}

pub fn bots_json(all: List(bot.Bot)) -> Json {
  json.object([#("bots", json.array(all, bot_json))])
}

/// The bot wire shape. No masked twin — bots carry no secrets, so the
/// row IS the public shape (`nexus/bot`). Every field is hostile text
/// on the client side.
pub fn bot_json(b: bot.Bot) -> Json {
  json.object([
    #("id", json.string(b.id)),
    #("name", json.string(b.name)),
    #("description", json.string(b.description)),
    #("provider_id", json.string(b.provider_id)),
    #("model", json.string(b.model)),
    #("system_prompt", case b.system_prompt {
      Some(prompt) -> json.string(prompt)
      None -> json.null()
    }),
    // The live template's toolset (bots plan P2): null = the current
    // default at thread-create time; [] = chat-only; else the explicit
    // names, in wire order.
    #("tools", case b.tools {
      Some(names) -> json.array(names, json.string)
      None -> json.null()
    }),
    #("mcp_servers", json.array(b.mcp_servers, json.string)),
    // The inbound gate (bots plan P3a): false blocks other bots from
    // delivering into this bot's threads (the P3c guard will enforce it).
    #("allow_inbound", json.bool(b.allow_inbound)),
    #("context_window", optional_int_json(b.context_window)),
    #(
      "workspace_mode",
      json.string(bot.workspace_mode_to_string(b.workspace_mode)),
    ),
    #(
      "workspace_net",
      json.string(bot.workspace_net_to_string(b.workspace_net)),
    ),
    #("workspace_domains", json.array(b.workspace_domains, json.string)),
    #("skill_mode", json.string(bot.skill_mode_to_string(b.skill_mode))),
    #("skill_ids", json.array(b.skill_ids, json.string)),
    #("created_at", json.int(b.created_at)),
    #("created_at_rfc3339", json.string(timing.wall_to_rfc3339(b.created_at))),
    #("updated_at", json.int(b.updated_at)),
    #("updated_at_rfc3339", json.string(timing.wall_to_rfc3339(b.updated_at))),
  ])
}

/// Masked provider wire shape: `has_key` is the only key fact on the
/// wire — structurally incapable of carrying key material (the masked
/// record does not contain it).
pub fn provider_json(p: provider.Provider) -> Json {
  json.object([
    #("id", json.string(p.id)),
    #("name", json.string(p.name)),
    #("base_url", json.string(p.base_url)),
    #("dialect", json.string(p.dialect)),
    #("enabled", json.bool(p.enabled)),
    #("has_key", json.bool(p.has_key)),
    // Same epoch + RFC3339 twin convention as thread summaries.
    #("created_at", json.int(p.created_at)),
    #("created_at_rfc3339", json.string(timing.wall_to_rfc3339(p.created_at))),
    #("updated_at", json.int(p.updated_at)),
    #("updated_at_rfc3339", json.string(timing.wall_to_rfc3339(p.updated_at))),
  ])
}

pub fn threads_json(summaries: List(thread.ThreadSummary)) -> Json {
  json.object([#("threads", json.array(summaries, thread_summary_json))])
}

pub fn thread_summary_json(summary: thread.ThreadSummary) -> Json {
  json.object([
    #("id", json.string(summary.id)),
    #("provider_id", json.string(summary.provider_id)),
    #("model", json.string(summary.model)),
    #("title", json.string(summary.title)),
    #("title_source", case summary.title_source {
      thread.AutoTitle -> json.string("auto")
      thread.ManualTitle -> json.string("manual")
    }),
    #("pinned", json.bool(summary.pinned)),
    #("tags", json.array(summary.tags, json.string)),
    #("archived", json.bool(summary.archived)),
    // Provenance (bots plan P1): the bot this thread was created from,
    // null for a plain create. Display-only — never a request byte.
    #("bot_id", case summary.bot_id {
      Some(bot_id) -> json.string(bot_id)
      None -> json.null()
    }),
    #("toolset", json.array(summary.toolset, json.string)),
    #("skills", json.array(summary.skills, json.string)),
    #("message_count", json.int(summary.message_count)),
    #("streaming", json.bool(summary.streaming)),
    // Epoch ints are what clients sort and bucket on; the RFC3339 twin is
    // the human-readable rendering. Both are metadata — display only.
    #("created_at", json.int(summary.created_at)),
    #(
      "created_at_rfc3339",
      json.string(timing.wall_to_rfc3339(summary.created_at)),
    ),
    #("last_active_at", json.int(summary.last_active_at)),
    #(
      "last_active_rfc3339",
      json.string(timing.wall_to_rfc3339(summary.last_active_at)),
    ),
    #("metrics", metrics_json(summary.metrics)),
  ])
}

// ---------------------------------------------------------------------------
// Thread state debug dump (GET /threads/<id>/state)
// ---------------------------------------------------------------------------

/// Read-only side channel: one JSON document holding the server's
/// complete point-in-time view of a thread — registry summary, actor
/// status, context budget/usage, compaction state/checkpoints, the committed
/// transcript, and the display-only live-turn mirror while a turn is in
/// flight. For humans, curl, and tests; the browser UI never consumes it (its
/// data path is the /ws event stream).
///
/// Consistency note: `summary` is the registry's snapshot taken just
/// before the actor ask, so under concurrent turn activity its
/// `message_count`/`streaming` can lag `status` by an instant. The
/// actor-sourced fields (`status`, `context_window`, `usage`, `compacting`,
/// `compactions`, `messages`, `live_turn`) are the consistent truth; a debug
/// dump doesn't buy cross-actor serialization.
fn thread_state_response(
  summary: thread.ThreadSummary,
  subject: process.Subject(thread.Msg),
) -> Response(mist.ResponseData) {
  json_response(200, thread_state_json(summary, thread.inspect(subject)))
}

/// Pure — offline-testable.
pub fn thread_state_json(
  summary: thread.ThreadSummary,
  inspect: thread.ThreadInspect,
) -> Json {
  json.object([
    #("summary", thread_summary_json(summary)),
    #("status", thread_status_json(inspect.status)),
    #("context_window", optional_int_json(inspect.usage.context_window)),
    #("usage", context_usage_json(inspect.usage)),
    #("compacting", json.bool(inspect.compacting)),
    #(
      "compactions",
      compactions_json(transcript.compactions(inspect.transcript)),
    ),
    #("messages", transcript_messages_json(inspect.transcript)),
    #("live_turn", case inspect.live_turn {
      Some(live) -> live_turn_json(live)
      None -> json.null()
    }),
  ])
}

fn compactions_json(checkpoints: List(transcript.Compaction)) -> Json {
  json.array(checkpoints, compaction_json)
}

fn compaction_json(cp: transcript.Compaction) -> Json {
  json.object([
    #("cutoff_index", json.int(cp.cutoff_index)),
    #("summary", json.string(cp.summary)),
    #("roster_snapshot", optional_string_json(cp.roster_snapshot)),
    #("focus", optional_string_json(cp.focus)),
    #("trigger_kind", json.string(transcript.trigger_to_string(cp.trigger))),
    #("before_tokens", optional_int_json(cp.before_tokens)),
    #("after_tokens", optional_int_json(cp.after_tokens)),
    #("created_at", json.int(cp.created_at)),
  ])
}

fn context_usage_json(usage: thread.ContextUsage) -> Json {
  json.object([
    #("tokens", json.int(usage.tokens)),
    #(
      "source",
      json.string(case usage.source {
        thread.Measured -> "measured"
        thread.Estimated -> "estimated"
      }),
    ),
    #("context_window", optional_int_json(usage.context_window)),
    #("last_prompt_tokens", optional_int_json(usage.last_prompt_tokens)),
    #("last_cached_tokens", optional_int_json(usage.last_cached_tokens)),
    #("bytes_per_token", json.float(usage.bytes_per_token)),
  ])
}

fn thread_status_json(status: thread.ThreadStatus) -> Json {
  json.object([
    #("model", json.string(status.model)),
    #("message_count", json.int(status.message_count)),
    #("streaming", json.bool(status.streaming)),
    #("metrics", metrics_json(status.metrics)),
    #("last_commit_at", json.int(status.last_commit_at)),
  ])
}

/// The full transcript as inert JSON strings — complete ground truth:
/// tool calls, reasoning, stamps, and origins appear exactly as stored
/// (the abridged human view is issue #117's `/transcript` page). `seq`
/// is the chronological index (0 = the system prompt), the same space
/// the reasoning/stamp/origin sidecars address.
fn transcript_messages_json(t: transcript.Transcript) -> Json {
  t
  |> transcript.messages
  |> list.index_map(fn(message, seq) { chat_message_json(t, seq, message) })
  |> json.preprocessed_array
}

/// Pure — offline-testable, so the unreachable content-part shapes can
/// be pinned without widening Transcript's append surface.
pub fn chat_message_json(
  t: transcript.Transcript,
  seq: Int,
  message: chat.ChatMessage,
) -> Json {
  let sidecars = [
    #("seq", json.int(seq)),
    #("stamped_at", optional_int_json(transcript.stamped_at(t, seq))),
    #("origin", origin_json(transcript.origin_at(t, seq))),
  ]
  case message {
    chat.SystemMessage(content: chat.SystemTextContent(text), ..) ->
      json.object([
        #("role", json.string("system")),
        #("content", json.string(text)),
        ..sidecars
      ])
    chat.UserMessage(content: chat.UserTextContent(text), ..) ->
      json.object([
        #("role", json.string("user")),
        #("content", json.string(text)),
        ..sidecars
      ])
    chat.AssistantMessage(content: content, tool_calls: calls, ..) ->
      json.object([
        #("role", json.string("assistant")),
        #("content", assistant_content_json(content)),
        #("reasoning", optional_string_json(transcript.reasoning_at(t, seq))),
        #("tool_calls", tool_calls_json(calls)),
        ..sidecars
      ])
    chat.ToolMessage(content: chat.ToolTextContent(text), tool_call_id: id) ->
      json.object([
        #("role", json.string("tool")),
        #("tool_call_id", json.string(id)),
        #("content", json.string(text)),
        #("is_error", tool_result_json(transcript.tool_result_at(t, seq))),
        ..sidecars
      ])
    // Content-part shapes nexus never constructs (every append_* builds
    // the text variant; developer messages don't exist here). Pinned
    // exhaustively so a codec upgrade cannot silently change the dump's
    // shape.
    chat.DeveloperMessage(..) ->
      json.object([#("role", json.string("developer")), ..sidecars])
    chat.SystemMessage(content: chat.SystemPartsContent(_), ..) ->
      json.object([#("role", json.string("system")), ..sidecars])
    chat.UserMessage(content: chat.UserPartsContent(_), ..) ->
      json.object([#("role", json.string("user")), ..sidecars])
    chat.ToolMessage(content: chat.ToolPartsContent(_), tool_call_id: id) ->
      json.object([
        #("role", json.string("tool")),
        #("tool_call_id", json.string(id)),
        ..sidecars
      ])
  }
}

fn assistant_content_json(
  content: Option(chat.AssistantMessageContent),
) -> Json {
  case content {
    Some(chat.AssistantTextContent(text)) -> json.string(text)
    _ -> json.null()
  }
}

fn tool_calls_json(calls: Option(List(chat.ToolCall))) -> Json {
  case calls {
    None -> json.null()
    Some(calls) ->
      json.preprocessed_array(
        list.map(calls, fn(call) {
          let chat.FunctionToolCall(id: id, function: f) = call
          json.object([
            #("id", json.string(id)),
            #("name", json.string(f.name)),
            // The model's argument string, byte-for-byte: tool args are
            // request-tail bytes (KV-cache contract), so the dump shows
            // them unnormalized.
            #("arguments", json.string(f.arguments)),
          ])
        }),
      )
  }
}

/// The display-only outcome sidecar (`append_tool_result`'s `ok`),
/// inverted to the question callers ask — "did this call fail?" — so a
/// failed call reads `is_error: true`. Absent when no outcome recorded.
fn tool_result_json(ok: Option(Bool)) -> Json {
  case ok {
    Some(ok) -> json.bool(!ok)
    None -> json.null()
  }
}

fn origin_json(origin: Option(transcript.Origin)) -> Json {
  case origin {
    Some(transcript.Origin(author, depth)) ->
      json.object([
        #("author", json.string(author)),
        #("depth", json.int(depth)),
      ])
    None -> json.null()
  }
}

/// The mid-turn display mirror (`turn_view` in thread.gleam): `rounds`
/// is the FULL mirror transcript — the committed history as of the send
/// plus the in-flight rounds the worker finished so far — not just the
/// current turn; `pending_text` / `pending_reasoning` are the streamed-
/// but-uncommitted buffers. Present only while a turn is in flight.
/// Display-only — never request bytes.
fn live_turn_json(live: thread.LiveTurn) -> Json {
  json.object([
    #("rounds", transcript_messages_json(live.view)),
    #("pending_text", json.string(live.text)),
    #("pending_reasoning", json.string(live.reasoning)),
  ])
}

fn unauthorized() -> Response(mist.ResponseData) {
  json_response(401, err_json("unauthorized"))
  |> response.set_header("connection", "close")
}

fn forbidden() -> Response(mist.ResponseData) {
  json_response(403, err_json("forbidden"))
  |> response.set_header("connection", "close")
}

fn text_decoder() -> decode.Decoder(String) {
  use text <- decode.field("text", decode.string)
  decode.success(text)
}

pub fn requires_auth(method: Method, segments: List(String)) -> Bool {
  case method, segments {
    Get, []
    | Get, ["threads", _]
    | Get, ["threads"]
    | Get, ["threads", _, "state"]
    | Get, ["providers"]
    | Get, ["providers", _, "models"]
    | Get, ["bots"]
    | Get, ["skills"]
    | Get, ["skills", _]
    | Get, ["lustre", "runtime.mjs"]
    | Get, ["ws"]
    | Get, ["nodes"]
    | Get, ["mcp", _, "oauth", "start"]
    | Get, ["mcp", "oauth", "callback"]
    -> True
    Post, ["threads"]
    | Post, ["threads", _, "send"]
    | Post, ["threads", _, "stop"]
    | Post, ["providers"]
    | Post, ["bots"]
    | Post, ["skills"]
    | Post, ["nodes"]
    -> True
    Patch, ["threads", _]
    | Delete, ["threads", _]
    | Patch, ["providers", _]
    | Delete, ["providers", _]
    | Patch, ["bots", _]
    | Delete, ["bots", _]
    | Patch, ["skills", _]
    | Delete, ["skills", _]
    | Delete, ["nodes", _]
    -> True
    // `GET /node/ws` is deliberately ABSENT: it carries its own
    // NODE-token auth against the `node` table (a node is not a
    // browser), answered pre-upgrade as plain HTTP statuses.
    // `POST /nodes/pair` is likewise ABSENT (tui-pairing plan): its
    // auth is the pairing CODE — an unauthenticated mint of a node
    // credential, answered as plain statuses.
    // `GET /oauth/client.json` is likewise ABSENT (mcp-oauth plan §3):
    // it serves the public Client ID Metadata Document fetched by remote
    // OAuth authorization servers and contains no secrets.
    _, _ -> False
  }
}

pub fn parse_text_json(body: String) -> Result(String, Nil) {
  json.parse(body, using: text_decoder())
  |> result.map_error(fn(_) { Nil })
}

/// The server's own origin as boot knows it: the base of a minted
/// pairing URL (tui-pairing plan Phase C). Best effort only — a
/// `0.0.0.0` bind renders a non-dialable host, which is why the page
/// shell's `pairing_js` rewrites the displayed URL to the BROWSING
/// origin on mount (the operator copies the link for a TUI host that
/// must reach the same origin they are using right now).
/// The server's own origin as boot knows it: the base of a minted
/// pairing URL (tui-pairing plan Phase C). Best effort only — the page
/// shell's `pairing_js` rewrites the displayed URL to the BROWSING
/// origin on mount. An IPv6 bind is bracketed so the fallback is at
/// least a valid authority (`http://::1:8080` is not).
fn pair_base(cfg: Config) -> String {
  let host = case string.contains(cfg.http_bind, ":") {
    True -> "[" <> cfg.http_bind <> "]"
    False -> cfg.http_bind
  }
  "http://" <> host <> ":" <> int.to_string(cfg.http_port)
}

// ---------------------------------------------------------------------------
// MCP OAuth 2.1 routes (docs/plans/mcp-oauth.md §3, Phase 4)
// ---------------------------------------------------------------------------

/// Redirect target after completing an MCP OAuth browser flow.
pub const mcp_oauth_settings_redirect = "/?settings=mcp"

fn resolve_oauth_origin(cfg: Config) -> Result(String, String) {
  case cfg.public_url {
    None -> Error("NEXUS_PUBLIC_URL must be configured to use MCP OAuth 2.1")
    Some(raw) ->
      case mcp_oauth.normalize_origin(raw) {
        Ok(origin) -> Ok(origin)
        Error(err) ->
          Error(
            "NEXUS_PUBLIC_URL is not a valid OAuth origin: "
            <> mcp_oauth.error_to_string(err),
          )
      }
  }
}

fn principal_user_key(principal: auth.Principal) -> String {
  case principal.account_id {
    Some(id) -> "account:" <> id
    None -> "static:" <> principal.username
  }
}

fn non_empty_opt(value: Option(String)) -> Option(String) {
  case value {
    Some(s) ->
      case string.trim(s) {
        "" -> None
        trimmed -> Some(trimmed)
      }
    None -> None
  }
}

fn oauth_query_param(
  params: List(#(String, String)),
  key: String,
) -> Option(String) {
  case list.key_find(params, key) {
    Ok(v) ->
      case string.trim(v) {
        "" -> None
        trimmed -> Some(trimmed)
      }
    Error(_) -> None
  }
}

fn oauth_redirect_303(location: String) -> Response(mist.ResponseData) {
  redirect_303(location)
  |> response.set_header("cache-control", "no-store")
}

fn oauth_error_response(
  status: Int,
  title: String,
  message: String,
) -> Response(mist.ResponseData) {
  html_response(status, auth_page.oauth_error_html(title, message))
}

fn mcp_oauth_error_status(err: mcp_oauth.OAuthError) -> Int {
  case err {
    mcp_oauth.InvalidUrl(_, _) -> 400
    _ -> 502
  }
}

fn mcp_registry_error_status(err: mcp_registry.RegistryError) -> Int {
  case err {
    mcp_registry.Unknown -> 404
    mcp_registry.ValidationError(_) -> 400
    mcp_registry.AlreadyExists -> 409
    mcp_registry.StoreFailed(_) -> 503
    mcp_registry.StartFailed(_) -> 502
    mcp_registry.DecryptFailed | mcp_registry.KeyOperationFailed -> 500
  }
}

/// Public `GET /oauth/client.json` serving nexus's Client ID Metadata Document.
/// Fails closed (503) when `NEXUS_PUBLIC_URL` is unset or invalid — never
/// trusts the client-controlled `Host` header.
fn oauth_cimd_response(cfg: Config) -> Response(mist.ResponseData) {
  case resolve_oauth_origin(cfg) {
    Error(reason) -> json_response(503, err_json(reason))
    Ok(origin) ->
      case mcp_oauth.cimd_document(origin) {
        Error(err) ->
          json_response(503, err_json(mcp_oauth.error_to_string(err)))
        Ok(doc) ->
          response.new(200)
          |> response.set_header(
            "content-type",
            "application/json; charset=utf-8",
          )
          |> response.set_header("cache-control", "public, max-age=300")
          |> response.set_body(mist.Bytes(bytes_tree.from_string(doc)))
      }
  }
}

type ResolvedStart {
  ResolvedStart(
    resource_url: String,
    authorization_endpoint: String,
    token_endpoint: String,
    client_id: String,
    client_secret: Option(String),
    scopes: String,
  )
}

fn resolve_oauth_start(
  oauth_http_client: mcp_oauth.HttpClient,
  start_cfg: mcp_registry.OAuthStartConfig,
  origin: String,
) -> Result(ResolvedStart, mcp_oauth.OAuthError) {
  case
    non_empty_opt(start_cfg.authorization_endpoint),
    non_empty_opt(start_cfg.token_endpoint),
    non_empty_opt(start_cfg.client_id)
  {
    Some(auth_ep), Some(tok_ep), Some(cid) -> {
      use _ <- result.try(mcp_oauth.validate_oauth_url(start_cfg.url))
      use _ <- result.try(mcp_oauth.validate_oauth_url(auth_ep))
      use _ <- result.try(mcp_oauth.validate_oauth_url(tok_ep))
      Ok(ResolvedStart(
        resource_url: start_cfg.url,
        authorization_endpoint: auth_ep,
        token_endpoint: tok_ep,
        client_id: cid,
        client_secret: start_cfg.client_secret,
        scopes: start_cfg.scopes,
      ))
    }
    _, _, _ -> {
      let manual =
        mcp_oauth.ManualClientConfig(
          client_id: non_empty_opt(start_cfg.client_id),
          client_secret: start_cfg.client_secret,
          scopes: start_cfg.scopes,
        )
      use disc <- result.try(mcp_oauth.discover(
        oauth_http_client,
        start_cfg.url,
        origin,
        manual,
      ))
      Ok(ResolvedStart(
        resource_url: disc.resource,
        authorization_endpoint: disc.authorization_endpoint,
        token_endpoint: disc.token_endpoint,
        client_id: disc.client.client_id,
        client_secret: disc.client.client_secret,
        scopes: disc.scopes,
      ))
    }
  }
}

/// Admin-only `GET /mcp/<name>/oauth/start`: resolves discovery/client config,
/// mints PKCE `S256` + single-use `state`, and redirects `303` to the remote
/// authorization server.
fn mcp_oauth_start_response(
  cfg: Config,
  mcp: process.Subject(mcp_registry.Msg),
  oauth_http_client: mcp_oauth.HttpClient,
  oauth_state: process.Subject(mcp_oauth_state.Msg),
  now_s: fn() -> Int,
  principal: auth.Principal,
  name: String,
) -> Response(mist.ResponseData) {
  case resolve_oauth_origin(cfg) {
    Error(reason) -> oauth_error_response(503, "MCP OAuth unavailable", reason)
    Ok(origin) ->
      case mcp_oauth.redirect_uri(origin) {
        Error(err) ->
          oauth_error_response(
            503,
            "MCP OAuth unavailable",
            mcp_oauth.error_to_string(err),
          )
        Ok(callback_url) ->
          case mcp_registry.get_oauth_start_config(mcp, name) {
            Error(err) ->
              oauth_error_response(
                mcp_registry_error_status(err),
                "MCP OAuth start failed",
                mcp_registry.describe(err),
              )
            Ok(start_cfg) ->
              case resolve_oauth_start(oauth_http_client, start_cfg, origin) {
                Error(err) ->
                  oauth_error_response(
                    mcp_oauth_error_status(err),
                    "MCP OAuth discovery failed",
                    mcp_oauth.error_to_string(err),
                  )
                Ok(resolved) -> {
                  let pkce = mcp_oauth.generate_pkce()
                  let state_token = mcp_oauth.generate_state()
                  let now = now_s()
                  case
                    mcp_oauth.build_authorization_url(
                      authorization_endpoint: resolved.authorization_endpoint,
                      client_id: resolved.client_id,
                      redirect_uri: callback_url,
                      state: state_token,
                      code_challenge: pkce.code_challenge,
                      resource: resolved.resource_url,
                      scopes: resolved.scopes,
                    )
                  {
                    Error(err) ->
                      oauth_error_response(
                        mcp_oauth_error_status(err),
                        "MCP OAuth start failed",
                        mcp_oauth.error_to_string(err),
                      )
                    Ok(auth_url) -> {
                      let pending =
                        mcp_oauth_state.PendingAuth(
                          server_name: name,
                          server_url: start_cfg.url,
                          owner_key: principal_user_key(principal),
                          code_verifier: pkce.code_verifier,
                          redirect_uri: callback_url,
                          resource_url: resolved.resource_url,
                          authorization_endpoint: resolved.authorization_endpoint,
                          token_endpoint: resolved.token_endpoint,
                          client_id: resolved.client_id,
                          client_secret: resolved.client_secret,
                          scopes: resolved.scopes,
                          expires_at: 0,
                        )
                      case
                        mcp_oauth_state.save(
                          oauth_state,
                          state_token,
                          pending,
                          now,
                        )
                      {
                        Error(mcp_oauth_state.TableFull) ->
                          oauth_error_response(
                            503,
                            "MCP OAuth busy",
                            "Too many pending OAuth authorizations; please try again shortly.",
                          )
                        Error(mcp_oauth_state.DuplicateState) ->
                          oauth_error_response(
                            500,
                            "MCP OAuth start failed",
                            "Could not allocate a unique OAuth state token.",
                          )
                        Ok(Nil) -> oauth_redirect_303(auth_url)
                      }
                    }
                  }
                }
              }
          }
      }
  }
}

/// Admin-only `GET /mcp/oauth/callback`: validates single-use `state`, admin
/// user binding, and redirect origin, exchanges `code` + PKCE `code_verifier`,
/// persists encrypted tokens via `mcp_registry.complete_oauth`, and redirects
/// `303` back to Settings -> MCP.
fn mcp_oauth_callback_response(
  cfg: Config,
  mcp: process.Subject(mcp_registry.Msg),
  oauth_http_client: mcp_oauth.HttpClient,
  oauth_state: process.Subject(mcp_oauth_state.Msg),
  now_s: fn() -> Int,
  principal: auth.Principal,
  req: Request(mist.Connection),
) -> Response(mist.ResponseData) {
  case resolve_oauth_origin(cfg) {
    Error(reason) -> oauth_error_response(503, "MCP OAuth unavailable", reason)
    Ok(origin) ->
      case mcp_oauth.redirect_uri(origin) {
        Error(err) ->
          oauth_error_response(
            503,
            "MCP OAuth unavailable",
            mcp_oauth.error_to_string(err),
          )
        Ok(expected_redirect_uri) ->
          case request.get_query(req) {
            Error(Nil) ->
              oauth_error_response(
                400,
                "MCP OAuth callback failed",
                "Missing OAuth callback query parameters.",
              )
            Ok(params) ->
              case oauth_query_param(params, "state") {
                None ->
                  oauth_error_response(
                    400,
                    "MCP OAuth callback failed",
                    "Missing OAuth state parameter.",
                  )
                Some(state_token) -> {
                  let now = now_s()
                  case
                    mcp_oauth_state.take(
                      oauth_state,
                      state_token,
                      principal_user_key(principal),
                      expected_redirect_uri,
                      now,
                    )
                  {
                    Error(mcp_oauth_state.NotFound) ->
                      oauth_error_response(
                        400,
                        "MCP OAuth callback failed",
                        "Invalid or already-used OAuth state.",
                      )
                    Error(mcp_oauth_state.Expired) ->
                      oauth_error_response(
                        400,
                        "MCP OAuth expired",
                        "OAuth authorization timed out; please try connecting again.",
                      )
                    Error(mcp_oauth_state.UserMismatch) ->
                      oauth_error_response(
                        403,
                        "MCP OAuth forbidden",
                        "OAuth state does not belong to the signed-in administrator.",
                      )
                    Error(mcp_oauth_state.RedirectUriMismatch) ->
                      oauth_error_response(
                        400,
                        "MCP OAuth callback failed",
                        "OAuth redirect origin mismatch.",
                      )
                    Ok(pending) ->
                      case oauth_query_param(params, "error") {
                        Some(oauth_err) -> {
                          let msg = case
                            oauth_query_param(params, "error_description")
                          {
                            Some(desc) ->
                              "Authorization server rejected the request ("
                              <> oauth_err
                              <> "): "
                              <> desc
                            None ->
                              "Authorization server rejected the request ("
                              <> oauth_err
                              <> ")."
                          }
                          oauth_error_response(
                            400,
                            "MCP OAuth authorization denied",
                            msg,
                          )
                        }
                        None ->
                          case oauth_query_param(params, "code") {
                            None ->
                              oauth_error_response(
                                400,
                                "MCP OAuth callback failed",
                                "Missing OAuth authorization code.",
                              )
                            Some(code) ->
                              case
                                mcp_oauth.exchange_code(
                                  client: oauth_http_client,
                                  token_endpoint: pending.token_endpoint,
                                  code: code,
                                  redirect_uri: pending.redirect_uri,
                                  client_id: pending.client_id,
                                  client_secret: pending.client_secret,
                                  code_verifier: pending.code_verifier,
                                  resource: pending.resource_url,
                                )
                              {
                                Error(err) ->
                                  oauth_error_response(
                                    mcp_oauth_error_status(err),
                                    "MCP OAuth token exchange failed",
                                    mcp_oauth.error_to_string(err),
                                  )
                                Ok(tok) -> {
                                  let token_expires_at =
                                    option.map(tok.expires_in, fn(secs) {
                                      now_s() + secs
                                    })
                                  let scopes = case non_empty_opt(tok.scope) {
                                    Some(s) -> s
                                    None -> pending.scopes
                                  }
                                  case
                                    mcp_registry.complete_oauth(
                                      mcp,
                                      pending.server_name,
                                      mcp_registry.CompleteOAuthParams(
                                        expected_url: Some(pending.server_url),
                                        client_id: pending.client_id,
                                        client_secret: pending.client_secret,
                                        authorization_endpoint: pending.authorization_endpoint,
                                        token_endpoint: pending.token_endpoint,
                                        scopes: scopes,
                                        access_token: tok.access_token,
                                        refresh_token: tok.refresh_token,
                                        token_expires_at: token_expires_at,
                                      ),
                                    )
                                  {
                                    Error(err) ->
                                      oauth_error_response(
                                        mcp_registry_error_status(err),
                                        "MCP OAuth completion failed",
                                        mcp_registry.describe(err),
                                      )
                                    Ok(_info) ->
                                      oauth_redirect_303(
                                        mcp_oauth_settings_redirect,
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
  }
}
