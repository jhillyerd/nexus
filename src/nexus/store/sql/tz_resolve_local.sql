-- Resolve a wall-clock local (year, month, day, hour, minute) in an IANA
-- timezone into its UTC epoch second(s), detecting spring-forward gaps
-- (exists_locally = false) and fall-back folds (second_epoch_s > 0).
with target as (
  select make_timestamp($1::int, $2::int, $3::int, $4::int, $5::int, 0) as ts
),
base as (
  select
    ts,
    (ts at time zone $6) as e1
  from target
),
roundtrip as (
  select
    ts,
    e1,
    ((e1 at time zone $6) = ts) as exists_locally
  from base
),
alt as (
  select
    e2
  from roundtrip,
       unnest(array[-7200, -5400, -3600, -1800, 1800, 3600, 5400, 7200]) as delta(sec),
       lateral (select e1 + make_interval(secs => delta.sec) as e2) c
  where exists_locally
    and (e2 at time zone $6) = ts
  limit 1
)
select
  r.exists_locally,
  case
    when not r.exists_locally then 0::int8
    when a.e2 is not null then extract(epoch from least(r.e1, a.e2))::int8
    else extract(epoch from r.e1)::int8
  end as first_epoch_s,
  case
    when not r.exists_locally or a.e2 is null then 0::int8
    else extract(epoch from greatest(r.e1, a.e2))::int8
  end as second_epoch_s
from roundtrip r
left join alt a on true
