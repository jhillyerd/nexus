-- Lock a live (non-deleted) project row FOR UPDATE inside a delete transaction,
-- serializing against concurrent schedule/thread inserts (FOR SHARE).
select slug
from project
where slug = $1
  and deleted_at is null
for update
