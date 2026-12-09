USE ROLE DIVVY_ENGINEER;
USE WAREHOUSE DIVVY_WH;
USE SCHEMA DIVVY.PROD_MARTS;

-- 1. Overall: stations, versions, how many changed or were removed
SELECT COUNT(DISTINCT station_id)                       AS stations,
       COUNT(*)                                         AS versions,
       COUNT(DISTINCT IFF(version_number > 1, station_id, NULL)) AS stations_that_changed,
       COUNT_IF(is_removed)                             AS stations_removed,
       MIN(valid_from)                                  AS history_starts
FROM DIM_STATION_HISTORY;

-- 2. What changed: compare each version to the one before it
WITH v AS (
    SELECT *,
           LAG(station_name) OVER (PARTITION BY station_id ORDER BY valid_from) AS prev_name,
           LAG(capacity)     OVER (PARTITION BY station_id ORDER BY valid_from) AS prev_capacity,
           LAG(lat)          OVER (PARTITION BY station_id ORDER BY valid_from) AS prev_lat,
           LAG(lon)          OVER (PARTITION BY station_id ORDER BY valid_from) AS prev_lon,
           LAG(short_name)   OVER (PARTITION BY station_id ORDER BY valid_from) AS prev_short_name
    FROM DIM_STATION_HISTORY
)
SELECT COUNT_IF(station_name <> prev_name)                 AS name_changes,
       COUNT_IF(capacity <> prev_capacity)                 AS capacity_changes,
       COUNT_IF(lat <> prev_lat OR lon <> prev_lon)        AS location_changes,
       COUNT_IF(short_name <> prev_short_name)             AS short_name_changes
FROM v
WHERE version_number > 1;

-- 3. Example stations with the most versions
SELECT station_id, version_number, station_name, capacity, valid_from, valid_to, is_current
FROM DIM_STATION_HISTORY
WHERE station_id IN (
    SELECT station_id FROM DIM_STATION_HISTORY
    GROUP BY station_id ORDER BY COUNT(*) DESC LIMIT 3)
ORDER BY station_id, valid_from;
