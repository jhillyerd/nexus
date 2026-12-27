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
-- `skill_mode` ($15): 'selected' or 'all'.
-- `db_skill_ids` ($16): DB skill ids (`sk<N>`) linked in `bot_skill`.
-- `static_skills` ($17): JSON array of `{"source":"builtin"|"disk","name":"..."}`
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
