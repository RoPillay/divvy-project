select
    station_id,
    date_trunc('hour', valid_from)                   as hour_utc,
    max_by(bikes_available, valid_from)              as end_bikes,
    count(*)                                         as reports
from {{ ref('int_station_status_intervals') }}
group by 1, 2