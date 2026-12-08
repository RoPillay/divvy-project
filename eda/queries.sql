USE ROLE DIVVY_ENGINEER;
USE WAREHOUSE DIVVY_WH;
USE DATABASE DIVVY;

-- E1. Shape: what's in each layer
SELECT 'RAW: station status files'          AS tbl, COUNT(*) AS rows_, MIN(FILE_LAST_MODIFIED) AS first_, MAX(FILE_LAST_MODIFIED) AS last_ FROM RAW.STATION_STATUS_RAW
UNION ALL SELECT 'RAW: station information files',  COUNT(*), MIN(FILE_LAST_MODIFIED), MAX(FILE_LAST_MODIFIED) FROM RAW.STATION_INFORMATION_RAW
UNION ALL SELECT 'RAW: trips',                      COUNT(*), NULL, NULL FROM RAW.DIVVY_TRIPS_RAW
UNION ALL SELECT 'RAW: weather files',              COUNT(*), MIN(LOADED_AT)::TIMESTAMP_NTZ, MAX(LOADED_AT)::TIMESTAMP_NTZ FROM RAW.WEATHER_RAW
UNION ALL SELECT 'STG: station reports (deduped)',  COUNT(*), MIN(last_reported_at), MAX(last_reported_at) FROM PROD_STAGING.STG_STATION_STATUS
UNION ALL SELECT 'STG: trips',                      COUNT(*), MIN(started_at_utc), MAX(started_at_utc) FROM PROD_STAGING.STG_TRIPS
UNION ALL SELECT 'STG: weather hours',              COUNT(*), MIN(hour_utc), MAX(hour_utc) FROM PROD_STAGING.STG_WEATHER
UNION ALL SELECT 'INT: status intervals',           COUNT(*), MIN(valid_from), MAX(valid_from) FROM PROD_INTERMEDIATE.INT_STATION_STATUS_INTERVALS
UNION ALL SELECT 'MART: station snapshots (fact)',  COUNT(*), MIN(valid_from), MAX(valid_from) FROM PROD_MARTS.FCT_STATION_SNAPSHOTS
UNION ALL SELECT 'MART: stockout events (fact)',    COUNT(*), MIN(started_at), MAX(started_at) FROM PROD_MARTS.FCT_STOCKOUT_EVENTS
UNION ALL SELECT 'MART: rebalancing events (fact)', COUNT(*), MIN(window_end), MAX(window_end) FROM PROD_MARTS.FCT_REBALANCING_EVENTS
UNION ALL SELECT 'MART: stations (dim, Type 1)',    COUNT(*), NULL, NULL FROM PROD_MARTS.DIM_STATION
UNION ALL SELECT 'MART: station versions (dim, SCD2)', COUNT(*), MIN(valid_from), MAX(valid_from) FROM PROD_MARTS.DIM_STATION_HISTORY
UNION ALL SELECT 'SERVING: station-hours',          COUNT(*), MIN(hour_utc), MAX(hour_utc) FROM PROD_SERVING.SRV_STATION_HOUR
ORDER BY tbl;



-- E2. Distribution: how often stations report
WITH per_station_day AS (
    SELECT s.station_id, DATE(s.last_reported_at) AS day_, COUNT(*) AS reports
    FROM PROD_STAGING.STG_STATION_STATUS s
    GROUP BY 1, 2
)
SELECT IFF(p.is_rack_or_corral, 'rack or corral', 'docked') AS station_kind,
       COUNT(*)                                        AS station_days,
       APPROX_PERCENTILE(reports, 0.10)                AS p10_reports_per_day,
       APPROX_PERCENTILE(reports, 0.50)                AS median_reports_per_day,
       APPROX_PERCENTILE(reports, 0.90)                AS p90_reports_per_day,
       ROUND(1440 / NULLIF(APPROX_PERCENTILE(reports, 0.50), 0), 1) AS median_minutes_between_reports
FROM per_station_day d
JOIN PROD_MARTS.DIM_STATION p ON d.station_id = p.station_id
GROUP BY 1;

--E3. Distribution: how full stations are, weighted by time
WITH i AS (
    SELECT i.duration_min,
           i.bikes_available,
           i.docks_available,
           i.bikes_available / NULLIF(i.bikes_available + i.docks_available, 0) AS fill
    FROM PROD_INTERMEDIATE.INT_STATION_STATUS_INTERVALS i
    WHERE NOT i.is_rack_or_corral AND NOT i.is_stale AND i.station_state <> 'out_of_service'
)
SELECT CASE
         WHEN bikes_available = 0 THEN '1. empty (0 bikes)'
         WHEN docks_available = 0 THEN '7. full (0 docks)'
         WHEN fill <= 0.2 THEN '2. 1–20% full'
         WHEN fill <= 0.4 THEN '3. 20–40%'
         WHEN fill <= 0.6 THEN '4. 40–60%'
         WHEN fill <= 0.8 THEN '5. 60–80%'
         ELSE '6. 80–99%'
       END                                                   AS fill_level,
       ROUND(100 * SUM(duration_min) / SUM(SUM(duration_min)) OVER (), 2) AS pct_of_time
FROM i
GROUP BY 1
ORDER BY 1;

-- E4. Distribution: how long stockouts last
SELECT stockout_type,
       CASE
         WHEN duration_min < 15   THEN '1. 5–15 min'
         WHEN duration_min < 30   THEN '2. 15–30 min'
         WHEN duration_min < 60   THEN '3. 30–60 min'
         WHEN duration_min < 120  THEN '4. 1–2 h'
         WHEN duration_min < 360  THEN '5. 2–6 h'
         WHEN duration_min < 1440 THEN '6. 6–24 h'
         ELSE                          '7. 1+ day'
       END                                   AS duration_bucket,
       COUNT(*)                              AS episodes,
       ROUND(SUM(duration_min) / 60)         AS total_hours
FROM PROD_MARTS.FCT_STOCKOUT_EVENTS
GROUP BY 1, 2
ORDER BY 1, 2;

-- Summary statistics
SELECT stockout_type,
       COUNT(*)                                       AS episodes,
       ROUND(MEDIAN(duration_min), 1)                 AS median_min,
       ROUND(APPROX_PERCENTILE(duration_min, 0.9), 1) AS p90_min,
       ROUND(MAX(duration_min) / 60, 1)               AS max_hours
FROM PROD_MARTS.FCT_STOCKOUT_EVENTS
GROUP BY 1;

--E5. Missing values
-- Live status: missing fields
SELECT COUNT(*)                                                AS reports,
       ROUND(100 * COUNT_IF(ebikes_available IS NULL) / COUNT(*), 2) AS pct_null_ebikes,
       ROUND(100 * COUNT_IF(bikes_disabled   IS NULL) / COUNT(*), 2) AS pct_null_bikes_disabled,
       ROUND(100 * COUNT_IF(docks_disabled   IS NULL) / COUNT(*), 2) AS pct_null_docks_disabled
FROM PROD_STAGING.STG_STATION_STATUS;

-- Trips: missing stations and coordinates, by year
SELECT YEAR(started_at_local)                                                       AS year_,
       COUNT(*)                                                                     AS trips,
       ROUND(100 * COUNT_IF(start_off_station) / COUNT(*), 1)                       AS pct_no_start_station,
       ROUND(100 * COUNT_IF(end_off_station)   / COUNT(*), 1)                       AS pct_no_end_station,
       ROUND(100 * COUNT_IF(end_lat IS NULL)   / COUNT(*), 2)                       AS pct_no_end_coords
FROM PROD_STAGING.STG_TRIPS
GROUP BY 1 ORDER BY 1;

-- The surprise behind the 21%: off-station endpoints are almost all e-bikes
SELECT rideable_type,
       COUNT(*)                                                AS trips,
       ROUND(100 * COUNT_IF(end_off_station) / COUNT(*), 1)    AS pct_no_end_station
FROM PROD_STAGING.STG_TRIPS
WHERE started_at_local >= '2025-01-01'
GROUP BY 1 ORDER BY trips DESC;

-- Weather: hours missing inside the covered range
WITH r AS (SELECT MIN(hour_utc) AS a, MAX(hour_utc) AS b, COUNT(*) AS present FROM PROD_STAGING.STG_WEATHER WHERE hour_utc >= '2020-01-01')
SELECT present, DATEDIFF('hour', a, b) + 1 AS expected, (DATEDIFF('hour', a, b) + 1) - present AS missing_hours, b AS covered_through
FROM r;

-- Station-hours: how much live time is missing or stale, docked stations
SELECT ROUND(100 * SUM(minutes_stale)          / SUM(minutes_observed), 2) AS pct_minutes_stale,
       ROUND(100 * SUM(minutes_out_of_service) / SUM(minutes_observed), 2) AS pct_minutes_out_of_service
FROM PROD_SERVING.SRV_STATION_HOUR
WHERE station_type IN ('normal', 'repeat_stockout');


-- E6. Outliers
-- Trips: impossible or extreme durations
SELECT COUNT_IF(duration_sec < 0)                    AS negative_duration,
       COUNT_IF(duration_sec BETWEEN 0 AND 59)       AS under_1_min,
       COUNT_IF(duration_sec > 86400)                AS over_24_hours,
       COUNT(*)                                      AS trips,
       ROUND(MEDIAN(duration_sec) / 60, 1)           AS median_minutes
FROM PROD_STAGING.STG_TRIPS;

-- Live status: counts that don't add up to the station's capacity (sensor problems)
SELECT COUNT(*) AS reports,
       COUNT_IF(s.bikes_available + s.docks_available
                + COALESCE(s.bikes_disabled, 0) + COALESCE(s.docks_disabled, 0) > d.capacity + 2) AS over_capacity_by_3plus,
       ROUND(100 * over_capacity_by_3plus / COUNT(*), 3) AS pct_over_capacity
FROM PROD_STAGING.STG_STATION_STATUS s
JOIN PROD_MARTS.DIM_STATION d ON s.station_id = d.station_id
WHERE NOT d.is_rack_or_corral AND d.capacity > 0;

-- Stations with flickering counts (jumps of 5+ bikes reversed within 30 minutes), the Laflin pattern
WITH c AS (
    SELECT station_id, valid_from,
           bikes_available - LAG(bikes_available) OVER (PARTITION BY station_id ORDER BY valid_from) AS chg
    FROM PROD_INTERMEDIATE.INT_STATION_STATUS_INTERVALS
    WHERE NOT is_rack_or_corral
), big AS (
    SELECT *, LEAD(chg) OVER (PARTITION BY station_id ORDER BY valid_from) AS next_chg,
              LEAD(valid_from) OVER (PARTITION BY station_id ORDER BY valid_from) AS next_at
    FROM c WHERE ABS(chg) >= 5
)
SELECT d.station_name, COUNT(*) AS big_jumps,
       COUNT_IF(SIGN(chg) <> SIGN(next_chg) AND ABS(chg + next_chg) <= 1
                AND DATEDIFF('minute', valid_from, next_at) <= 30) AS quick_reversals
FROM big JOIN PROD_MARTS.DIM_STATION d ON big.station_id = d.station_id
GROUP BY 1
ORDER BY quick_reversals DESC
LIMIT 10;

--E7. Shape over time: seasonality in the trip history
SELECT DATE_TRUNC('month', started_at_local) AS month_,
       COUNT(*)                              AS trips
FROM PROD_STAGING.STG_TRIPS
GROUP BY 1
ORDER BY 1;
