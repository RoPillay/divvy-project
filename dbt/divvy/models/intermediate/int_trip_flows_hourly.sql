with live_start as (

    select dateadd('day', -1, min(polled_at)) as since
    from {{ ref('stg_station_status') }}

),

trips as (

    select t.started_at_utc, t.ended_at_utc, t.start_station_id, t.end_station_id
    from {{ ref('stg_trips') }} t
    cross join live_start ls
    where t.started_at_utc >= ls.since

),

xw as (

    select trip_station_id, station_id
    from {{ ref('int_station_crosswalk') }}
    where station_id is not null

),

deps as (

    select x.station_id, date_trunc('hour', t.started_at_utc) as hour_utc, count(*) as departures
    from trips t
    join xw x on t.start_station_id = x.trip_station_id
    group by 1, 2

),

arrs as (

    select x.station_id, date_trunc('hour', t.ended_at_utc) as hour_utc, count(*) as arrivals
    from trips t
    join xw x on t.end_station_id = x.trip_station_id
    group by 1, 2

)

select
    coalesce(d.station_id, a.station_id)             as station_id,
    coalesce(d.hour_utc, a.hour_utc)                 as hour_utc,
    coalesce(d.departures, 0)                        as departures,
    coalesce(a.arrivals, 0)                          as arrivals,
    coalesce(a.arrivals, 0) - coalesce(d.departures, 0) as net_trips
from deps d
full outer join arrs a
  on d.station_id = a.station_id
 and d.hour_utc   = a.hour_utc