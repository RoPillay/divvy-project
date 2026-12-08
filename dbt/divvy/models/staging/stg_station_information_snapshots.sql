-- One row per station per day it appeared in the station_information feed.
with snaps as (

    select
        r.file_name,
        r.file_last_modified                                  as snapshot_at,
        s.value                                               as st
    from {{ source('raw', 'station_information_raw') }} r,
         lateral flatten(input => r.raw:data:stations) s

)

select
    st:station_id::string                                     as station_id,
    snapshot_at,
    date_trunc('day', snapshot_at)                            as snapshot_date,
    st:short_name::string                                     as short_name,
    trim(st:name::string)                                     as station_name,
    round(st:lat::float, 5)                                   as lat,     -- ~1 m precision; avoids false "moves"
    round(st:lon::float, 5)                                   as lon,
    st:capacity::int                                          as capacity,
    st:region_id::string                                      as region_id,
    file_name
from snaps
where st:station_id is not null
-- if the feed was pulled more than once in a day, keep the last pull
qualify row_number() over (
    partition by st:station_id::string, date_trunc('day', snapshot_at)
    order by snapshot_at desc
) = 1