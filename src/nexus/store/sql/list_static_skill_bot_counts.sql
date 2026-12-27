-- Referencing bot counts for static (non-DB) skills in `bot_static_skill`.
select
  source,
  name,
  count(*)::int8 as bot_count
from bot_static_skill
group by source, name
order by source asc, name asc
