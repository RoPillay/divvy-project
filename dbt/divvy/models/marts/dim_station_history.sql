-- SCD Type 2: one row per version of each station.
-- A new version starts whenever a tracked attribute changes.

with snaps as (

    select
        *,
        md5(concat_ws('|',
            coalesce(short_name, ''),
            coalesce(station_name, ''),
            coalesce(to_varchar(lat), ''),
            coalesce(to_varchar(lon), ''),
            coalesce(to_varchar(capacity), ''),
            coalesce(region_id, '')
        ))                                                    as attr_hash
    from {{ ref('stg_station_information_snapshots') }}

),

flagged as (

    -- 1 when this day's attributes differ from the previous day's (or it's the first day)
    select
        *,
        iff(attr_hash = lag(attr_hash) over (partition by station_id order by snapshot_at), 0, 1)
                                                              as is_change
    from snaps

),

versioned as (

    -- a running count of changes gives each version a number (gaps-and-islands)
    select
        *,
        sum(is_change) over (
            partition by station_id order by snapshot_at
            rows between unbounded preceding and current row
        )                                                     as version_number
    from flagged

),

versions as (

    select
        station_id,
        version_number,
        min(snapshot_at)                                      as valid_from,
        max(snapshot_at)                                      as last_seen_in_version,
        count(*)                                              as days_in_version,
        -- attributes are identical within a version (same hash), so any_value is safe
        any_value(short_name)                                 as short_name,
        any_value(station_name)                               as station_name,
        any_value(lat)                                        as lat,
        any_value(lon)                                        as lon,
        any_value(capacity)                                   as capacity,
        any_value(region_id)                                  as region_id
    from versioned
    group by station_id, version_number

),

latest as (

    select max(snapshot_at) as max_snapshot_at from snaps

)

select
    md5(v.station_id || '|' || to_varchar(v.valid_from))      as station_version_key,
    v.station_id,
    v.version_number,
    v.short_name,
    v.station_name,
    v.lat,
    v.lon,
    v.capacity,
    v.region_id,
    v.valid_from,
    lead(v.valid_from) over (partition by v.station_id order by v.valid_from)
                                                              as valid_to,   -- null = still current
    lead(v.valid_from) over (partition by v.station_id order by v.valid_from) is null
                                                              as is_current,
    -- current version, but the station hasn't appeared in the feed for 36+ hours: removed
    (lead(v.valid_from) over (partition by v.station_id order by v.valid_from) is null
     and v.last_seen_in_version < dateadd('hour', -36, l.max_snapshot_at))
                                                              as is_removed,
    v.last_seen_in_version,
    v.days_in_version
from versions v
cross join latest l