-- Acquire a transaction-scoped advisory lock as its own statement before a
-- guarded write so the subsequent statement takes a fresh READ COMMITTED
-- snapshot after waiting on the lock.
with lock as (
  select pg_advisory_xact_lock($1::bigint)
)
select 1::int4 as locked from lock
