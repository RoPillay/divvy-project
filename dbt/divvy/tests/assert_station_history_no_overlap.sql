with ordered as (
    select
        station_id,
        valid_from,
        valid_to,
        lead(valid_from) over (partition by station_id order by valid_from) as next_valid_from
    from {{ ref('dim_station_history') }}
)
select *
from ordered
where valid_to <= valid_from
   or (valid_to is not null and valid_to <> next_valid_from)