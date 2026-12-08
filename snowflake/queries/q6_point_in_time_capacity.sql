-- Q6. SCD Type 2 point-in-time join: each stockout with the station's capacity AT THE TIME
-- What:      Joins stockouts to the version of the station that was valid when each one started,
--            then shows the stations whose capacity changed during the window. Also checks that
--            every stockout matches exactly one version.
-- Technique: A range join on an SCD2 dimension (valid_from inclusive, valid_to exclusive, NULL = current).
-- Expect:    Part 1: stockouts where capacity then ≠ capacity now. Part 2: zero rows (or a few
--            explained ones from before a station's first snapshot).

USE ROLE DIVVY_ENGINEER;
USE WAREHOUSE DIVVY_WH;

-- Part 1: stockouts at stations whose capacity changed
SELECT h.station_name,
       e.stockout_type,
       CONVERT_TIMEZONE('UTC', 'America/Chicago', e.started_at) AS started_chicago,
       ROUND(e.duration_min)                                    AS duration_min,
       h.capacity                                               AS capacity_at_the_time,
       d.capacity                                               AS capacity_today,
       h.version_number
FROM DIVVY.PROD_MARTS.FCT_STOCKOUT_EVENTS e
JOIN DIVVY.PROD_MARTS.DIM_STATION_HISTORY h
  ON  h.station_id = e.station_id
  AND e.started_at >= h.valid_from
  AND e.started_at <  COALESCE(h.valid_to, '9999-12-31'::TIMESTAMP_NTZ)
JOIN DIVVY.PROD_MARTS.DIM_STATION d ON d.station_id = e.station_id
WHERE h.capacity IS DISTINCT FROM d.capacity
ORDER BY e.started_at
LIMIT 20;

-- Part 2: check, each stockout should match exactly one station version
SELECT COUNT(*) AS stockouts_not_matching_exactly_one_version
FROM (
    SELECT e.stockout_event_id, COUNT(h.station_version_key) AS matches
    FROM DIVVY.PROD_MARTS.FCT_STOCKOUT_EVENTS e
    LEFT JOIN DIVVY.PROD_MARTS.DIM_STATION_HISTORY h
      ON  h.station_id = e.station_id
      AND e.started_at >= h.valid_from
      AND e.started_at <  COALESCE(h.valid_to, '9999-12-31'::TIMESTAMP_NTZ)
    GROUP BY e.stockout_event_id
    HAVING COUNT(h.station_version_key) <> 1
);
