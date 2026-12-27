-- A new bot row. `system_prompt` is NULL = global default (resolved at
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
-- `static_skills` ($18): JSON array of `{"source":"builtin"|"disk","name":"..."}`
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
