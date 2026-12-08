-- Q2. Splitting status intervals across hour boundaries into station-hours
-- What:      An interval like "empty from 7:40 to 9:10" spans three hours. This splits it into
--            20 + 60 + 10 minutes so each station-hour gets exactly its share of time.
--            Same logic as dbt model srv_station_hour.
-- Technique: LATERAL FLATTEN over ARRAY_GENERATE_RANGE to list the hours each interval touches,
--            then GREATEST/LEAST to clip minutes to each hour. This avoids a range join over
--            ~17 million intervals.
-- Expect:    The intervals that cross an hour boundary, each split into per-hour minutes that add
--            back up to the interval's total.

USE ROLE DIVVY_ENGINEER;
USE WAREHOUSE DIVVY_WH;

WITH one_station AS (
    SELECT i.station_id, i.valid_from, i.valid_to, i.station_state,
           DATEDIFF('second', i.valid_from, i.valid_to) / 60.0 AS interval_min
    FROM DIVVY.PROD_INTERMEDIATE.INT_STATION_STATUS_INTERVALS i
    JOIN DIVVY.PROD_MARTS.DIM_STATION d ON d.station_id = i.station_id
    WHERE d.station_name = 'Wacker Dr & Washington St'
      AND i.valid_to > i.valid_from
      AND DATE_TRUNC('hour', i.valid_from) <> DATE_TRUNC('hour', i.valid_to)   -- crosses an hour boundary
    QUALIFY ROW_NUMBER() OVER (ORDER BY i.valid_from DESC) <= 3
),
split AS (
    SELECT o.station_state,
           o.valid_from, o.valid_to, ROUND(o.interval_min, 1) AS interval_min,
           DATEADD('hour', h.value::INT, DATE_TRUNC('hour', o.valid_from)) AS hour_utc,
           ROUND(DATEDIFF('second',
                 GREATEST(o.valid_from, DATEADD('hour', h.value::INT, DATE_TRUNC('hour', o.valid_from))),
                 LEAST(o.valid_to,      DATEADD('hour', h.value::INT + 1, DATE_TRUNC('hour', o.valid_from)))
           ) / 60.0, 1) AS minutes_in_hour
    FROM one_station o,
         LATERAL FLATTEN(input => ARRAY_GENERATE_RANGE(
             0, DATEDIFF('hour', DATE_TRUNC('hour', o.valid_from), o.valid_to) + 1)) h
)
SELECT *
FROM split
WHERE minutes_in_hour > 0
ORDER BY valid_from, hour_utc;
