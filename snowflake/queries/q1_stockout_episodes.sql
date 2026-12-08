-- Q1. Stockout episodes from station reports (gaps-and-islands)
-- What:      Turns each station's sequence of status intervals into continuous "empty" or "full"
--            episodes, keeping only those lasting 5+ minutes. Same logic as dbt model fct_stockout_events.
-- Technique: LAG to flag where the state changes, a running SUM to number each "island,"
--            then GROUP BY island to get start, end, and duration.
-- Expect:    Recent episodes for one busy station, most lasting 10–60 minutes.

USE ROLE DIVVY_ENGINEER;
USE WAREHOUSE DIVVY_WH;

WITH intervals AS (
    SELECT i.station_id, i.valid_from, i.valid_to, i.station_state
    FROM DIVVY.PROD_INTERMEDIATE.INT_STATION_STATUS_INTERVALS i
    JOIN DIVVY.PROD_MARTS.DIM_STATION d ON d.station_id = i.station_id
    WHERE NOT i.is_rack_or_corral
      AND d.station_name = 'Wacker Dr & Washington St'           -- one station, so it runs fast
),
marked AS (
    SELECT *,
           IFF(station_state = LAG(station_state) OVER (PARTITION BY station_id ORDER BY valid_from), 0, 1) AS is_new_island
    FROM intervals
),
islands AS (
    SELECT *,
           SUM(is_new_island) OVER (PARTITION BY station_id ORDER BY valid_from
                                    ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS island_id
    FROM marked
),
episodes AS (
    SELECT station_id, island_id, station_state AS stockout_type,
           MIN(valid_from) AS started_at, MAX(valid_to) AS ended_at, COUNT(*) AS reports
    FROM islands
    WHERE station_state IN ('empty', 'full')
    GROUP BY station_id, island_id, station_state
)
SELECT stockout_type,
       CONVERT_TIMEZONE('UTC', 'America/Chicago', started_at) AS started_chicago,
       CONVERT_TIMEZONE('UTC', 'America/Chicago', ended_at)   AS ended_chicago,
       ROUND(DATEDIFF('second', started_at, ended_at) / 60.0) AS duration_min,
       reports
FROM episodes
WHERE DATEDIFF('second', started_at, ended_at) / 60.0 >= 5
ORDER BY started_at DESC
LIMIT 10;
