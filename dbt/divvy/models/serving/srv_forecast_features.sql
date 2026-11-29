with sh as (

    select *
    from {{ ref('srv_station_hour') }}
    where station_type in ('normal', 'repeat_stockout')
      and minutes_in_service >= 30

),

base as (

    select
        station_id,
        hour_utc,
        dateadd('hour', 1, hour_utc)                                        as target_hour_utc,
        minutes_empty,
        minutes_full,
        pct_empty,
        pct_full,
        avg_bikes,
        min_bikes,
        max_bikes,
        capacity,
        is_near_l,
        distance_to_l_km,
        lag(hour_utc)       over (partition by station_id order by hour_utc) as prev_hour,
        lag(avg_bikes)      over (partition by station_id order by hour_utc) as prev_avg_bikes,
        lead(hour_utc)      over (partition by station_id order by hour_utc) as next_hour,
        lead(minutes_empty) over (partition by station_id order by hour_utc) as next_minutes_empty,
        lead(minutes_full)  over (partition by station_id order by hour_utc) as next_minutes_full,
        lead(hour_utc, 2)      over (partition by station_id order by hour_utc) as hour_plus_2,
        lead(minutes_empty, 2) over (partition by station_id order by hour_utc) as minutes_empty_plus_2,
        lead(hour_utc, 3)      over (partition by station_id order by hour_utc) as hour_plus_3,
        lead(minutes_empty, 3) over (partition by station_id order by hour_utc) as minutes_empty_plus_3
    from sh

)

select
    b.station_id,
    b.hour_utc,
    b.target_hour_utc,

    -- current state (known at the end of hour_utc)
    b.minutes_empty,
    b.minutes_full,
    b.pct_empty,
    b.pct_full,
    b.avg_bikes,
    b.min_bikes,
    b.max_bikes,
    b.capacity,
    b.avg_bikes / nullif(b.capacity, 0)                                     as fill_ratio,
    iff(b.prev_hour = dateadd('hour', -1, b.hour_utc),
        b.avg_bikes - b.prev_avg_bikes, null)                               as avg_bikes_change_1h,
    b.is_near_l,
    b.distance_to_l_km,

    -- when and what the next hour is
    t.hour_of_day                                                           as target_hour_of_day,
    t.day_of_week_iso                                                       as target_dow,
    t.is_weekend                                                            as target_is_weekend,
    t.commute_period                                                        as target_commute_period,
    w.temp_c                                                                as target_temp_c,
    w.precip_mm                                                             as target_precip_mm,
    w.is_wet                                                                as target_is_wet,

    -- targets: only when the next hour exists and is consecutive
    case when b.next_hour = b.target_hour_utc
         then iff(b.next_minutes_empty >= {{ var('stockout_min_minutes') }}, 1, 0) end as target_empty,
    case when b.next_hour = b.target_hour_utc
         then iff(b.next_minutes_full  >= {{ var('stockout_min_minutes') }}, 1, 0) end as target_full,
    case when b.hour_plus_2 = dateadd('hour', 2, b.hour_utc)
         then iff(b.minutes_empty_plus_2 >= {{ var('stockout_min_minutes') }}, 1, 0) end as target_empty_2h,
    case when b.hour_plus_3 = dateadd('hour', 3, b.hour_utc)
         then iff(b.minutes_empty_plus_3 >= {{ var('stockout_min_minutes') }}, 1, 0) end as target_empty_3h

from base b
join {{ ref('dim_time') }} t       on t.hour_utc = b.target_hour_utc
left join {{ ref('dim_weather') }} w on w.hour_utc = b.target_hour_utc