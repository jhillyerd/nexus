-- Full-metadata bot update (the registry merges the PATCH onto the row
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
-- `updated_at` is server-side now(), like the provider/thread metadata
-- writes.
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
  updated_at = now()
where id = $1
