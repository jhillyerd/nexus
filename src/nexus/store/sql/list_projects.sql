-- Every non-deleted project, ordered by case-insensitive display name then slug.
select
  slug,
  name,
  brief,
  coalesce(extract(epoch from archived_at)::int8, 0) as archived_s,
  extract(epoch from created_at)::int8 as created_s,
  extract(epoch from updated_at)::int8 as updated_s
from project
where deleted_at is null
order by lower(name) asc, slug asc
