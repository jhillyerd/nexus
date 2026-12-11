-- Per-bot MCP server toggles: MCP servers are enabled or disabled as whole
-- servers on each bot rather than selecting individual `<server>__<tool>`
-- names inside `bot.tools`.
alter table bot
  add column mcp_servers text[] not null default '{}';

-- Backfill: promote any per-tool MCP entries (`<server>__<tool>` where
-- `<server>` matches a configured `mcp_server`) into `bot.mcp_servers` and
-- strip them from `bot.tools`. Compiled-in plugin tools (`searxng__*`) are
-- untouched because their prefix is not in `mcp_server`.
update bot
set
  mcp_servers = coalesce(
    (
      select array_agg(distinct split_part(t, '__', 1) order by split_part(t, '__', 1))
      from unnest(bot.tools) as t
      where strpos(t, '__') > 0
        and exists (
          select 1 from mcp_server m where m.name = split_part(t, '__', 1)
        )
    ),
    '{}'
  ),
  tools = coalesce(
    (
      select array_agg(t order by ord)
      from unnest(bot.tools) with ordinality as u(t, ord)
      where not (
        strpos(t, '__') > 0
        and exists (
          select 1 from mcp_server m where m.name = split_part(t, '__', 1)
        )
      )
    ),
    '{}'
  )
where bot.tools is not null
  and exists (
    select 1
    from unnest(bot.tools) as t
    where strpos(t, '__') > 0
      and exists (
        select 1 from mcp_server m where m.name = split_part(t, '__', 1)
      )
  );
