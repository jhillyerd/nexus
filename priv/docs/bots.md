# Bots, Providers & Threads

## Providers

Providers are OpenAI-compatible `/v1` endpoints configured in **Settings → Providers** (or `/providers` API).

- Keyless local servers (Ollama, llama.cpp, vLLM) work with a blank API key.
- API keys are encrypted at rest with `NEXUS_ENCRYPTION_KEY` (AES-256-GCM) and never returned in responses.
- Providers can be disabled (`enabled: false`) without deleting them; deletion returns `409` while any bot or thread references the provider.

## Bots

Every thread in nexus is created from a **bot** template configured in **Settings → Bots** (or `/bots` API). A bot defines:

- **Provider & model** — the `/v1` endpoint and model alias.
- **System prompt** — optional; blank uses `NEXUS_SYSTEM_PROMPT` (or the built-in default).
- **Toolset (`tools`)**:
  - **Default (`null`)**: every config-usable compiled-in tool (`web_fetch`, `codemode` when enabled, workspace tools when `NEXUS_WORKSPACE_ROOT` is set) plus `bot_message` and `list_bots`. Plugin and MCP tools never enter the default toolset.
  - **Explicit list**: compiled-in tools and tools exposed by enabled plugins; enable MCP servers separately with `mcp_servers`, which freezes all tools they expose.
  - **Chat-only (`[]`)**: when no MCP servers are enabled, omits `tools` and `tool_choice` from LLM requests.
- **Context window (`context_window`)** — optional token budget (falls back to `NEXUS_DEFAULT_CONTEXT_WINDOW`).
- **Inbound DMs (`allow_inbound`)** — whether other bots can message this bot via `bot_message`.
- **Workspace settings** — `workspace_mode` (`thread` or `bot`), `workspace_net` (`none`, `proxy`, or `host`), and `workspace_domains`.

## Frozen Thread Snapshots

To keep KV prefix caches byte-stable across turns, creating a thread freezes its `(provider, model, system_prompt, tools, context_window, workspace_mode)` onto the thread row:

- Editing a bot affects **new** threads only; existing threads keep their creation-time snapshot.
- **Exception:** `workspace_net` and `workspace_domains` are resolved live from the bot on each turn (falling back to the thread's creation snapshot if the bot is deleted).
- Deleting a bot leaves existing threads intact (`bot_id` becomes `NULL`).
- Admin toggles in **Settings → Plugins** or **Settings → MCP** filter disabled plugin/MCP tools out of live and hydrated threads between turns (paying a one-time re-prefill rather than sending dead schemas).

## Thread Organization

- Threads support **pinning**, **tags**, **archiving/restoring**, **projects**, and shareable `/threads/<id>` URLs.
- Utility titles and tags (`NEXUS_UTILITY_ENABLED=true`) run after a turn commits on ordinary threads, branching off the cached prefix (a `PASS` response defers once and retries on a later commit).
- Archived threads refuse new sends and manual compaction until restored.
