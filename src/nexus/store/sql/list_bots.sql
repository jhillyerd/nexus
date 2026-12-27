-- All bot rows (registry boot load), ordered by id (the registry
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
