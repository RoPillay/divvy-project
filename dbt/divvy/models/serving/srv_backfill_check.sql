with coverage as (

    select max(ended_at_utc) as trips_until
    from {{ ref('stg_trips') }}

),

stations as (

    select station_id
    from {{ ref('srv_station_profile') }}
    where station_type in ('normal', 'repeat_stockout')

),

actual as (

    select e.station_id, e.hour_utc, e.end_bikes
    from {{ ref('int_station_hour_end_bikes') }} e
    join stations s on e.station_id = s.station_id
    cross join coverage c
    where e.hour_utc < date_trunc('hour', c.trips_until)

),

joined as (

    select
        a.station_id,
        a.hour_utc,
        date_trunc('day', a.hour_utc)                                        as day_utc,
        a.end_bikes,
        coalesce(f.net_trips, 0)                                             as net_trips,
        coalesce(f.departures, 0)                                            as departures,
        coalesce(f.arrivals, 0)                                              as arrivals,
        lag(a.end_bikes) over (partition by a.station_id order by a.hour_utc) as prev_end_bikes,
        lag(a.hour_utc)  over (partition by a.station_id order by a.hour_utc) as prev_hour
    from actual a
    left join {{ ref('int_trip_flows_hourly') }} f
      on a.station_id = f.station_id
     and a.hour_utc   = f.hour_utc

),

anchored as (

    select
        *,
        first_value(end_bikes) over (partition by station_id, day_utc order by hour_utc) as anchor_bikes,
        first_value(net_trips) over (partition by station_id, day_utc order by hour_utc) as anchor_net,
        min(hour_utc)          over (partition by station_id, day_utc)                   as anchor_hour,
        sum(net_trips)         over (partition by station_id, day_utc order by hour_utc
                                     rows between unbounded preceding and current row)    as cum_net
    from joined

)

select
    station_id,
    hour_utc,
    day_utc,
    datediff('hour', anchor_hour, hour_utc)                                  as hours_since_anchor,
    end_bikes                                                                as actual_bikes,
    anchor_bikes + (cum_net - anchor_net)                                    as reconstructed_bikes,
    anchor_bikes + (cum_net - anchor_net) - end_bikes                        as error_bikes,
    departures,
    arrivals,
    net_trips,
    iff(prev_hour = dateadd('hour', -1, hour_utc), end_bikes - prev_end_bikes, null) as actual_change,
    iff(prev_hour = dateadd('hour', -1, hour_utc),
        (end_bikes - prev_end_bikes) - net_trips, null)                      as residual
from anchored