-- Fetch the single live shared workspace row for a bot
-- (workspace-sandbox plan Phase 3, Option B).
select
  id,
  root,
  rel_path
from workspace
where kind = 'bot'
  and bot_id = $1
  and deleted_at is null
