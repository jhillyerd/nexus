-- Delete a schedule row (cascades to schedule_run; SET NULLs thread.schedule_id).
delete from schedule
where id = $1
returning id
