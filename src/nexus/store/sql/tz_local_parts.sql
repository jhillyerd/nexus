-- Decompose a UTC epoch second into wall-clock local date/time parts in an IANA timezone.
select
  extract(year from local_ts)::int4 as year,
  extract(month from local_ts)::int4 as month,
  extract(day from local_ts)::int4 as day,
  extract(hour from local_ts)::int4 as hour,
  extract(minute from local_ts)::int4 as minute,
  extract(dow from local_ts)::int4 as dow
from (
  select (to_timestamp($1::bigint) at time zone $2) as local_ts
) t
