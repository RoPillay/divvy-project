--R1. Bucket files = RAW rows (source → warehouse)
SELECT REGEXP_SUBSTR(FILE_NAME, 'dt=([0-9-]+)', 1, 1, 'e', 1) AS day_utc, COUNT(*) AS raw_rows
FROM RAW.STATION_STATUS_RAW
WHERE day_utc IN ('2026-12-01', '2026-12-03', '2026-12-05')
GROUP BY 1 ORDER BY 1;

--R2. RAW readings → staged reports (explaining duplicate removal)
WITH raw_readings AS (
    SELECT COUNT(*) AS readings, COUNT(DISTINCT s.value:station_id::STRING) AS stations,
           COUNT(DISTINCT s.value:station_id::STRING || '|' || s.value:last_reported::STRING) AS distinct_reports
    FROM RAW.STATION_STATUS_RAW r, LATERAL FLATTEN(input => r.RAW:data:stations) s
)
SELECT r.readings                                  AS raw_station_readings,
       r.distinct_reports                          AS raw_distinct_reports,
       (SELECT COUNT(*) FROM PROD_STAGING.STG_STATION_STATUS)                      AS staged_reports,
       r.stations                                  AS raw_stations,
       (SELECT COUNT(DISTINCT station_id) FROM PROD_STAGING.STG_STATION_STATUS)   AS staged_stations,
       ROUND(100 * (1 - staged_reports / r.readings), 1)                           AS pct_removed_as_repeats
FROM raw_readings r;

--R3. Intervals → station-hours (no time created or lost by the hour-splitting)
SELECT (SELECT ROUND(SUM(duration_min))
          FROM PROD_INTERMEDIATE.INT_STATION_STATUS_INTERVALS i
          JOIN PROD_SERVING.SRV_STATION_PROFILE p ON i.station_id = p.station_id
         WHERE i.valid_to > i.valid_from
           AND p.station_type IN ('normal','repeat_stockout','chronic_or_inactive','rack_or_corral')) AS interval_minutes,
       (SELECT ROUND(SUM(minutes_observed)) FROM PROD_SERVING.SRV_STATION_HOUR)                         AS station_hour_minutes,
       ROUND(100 * (station_hour_minutes - interval_minutes) / interval_minutes, 4)                     AS pct_difference;


--R4. Stockout minutes: intervals vs. the stockout fact table
WITH iv AS (
    SELECT station_state, SUM(duration_min) AS minutes
    FROM PROD_INTERMEDIATE.INT_STATION_STATUS_INTERVALS
    WHERE NOT is_rack_or_corral AND station_state IN ('empty', 'full')
    GROUP BY 1
), ev AS (
    SELECT stockout_type, SUM(duration_min) AS minutes, COUNT(*) AS episodes
    FROM PROD_MARTS.FCT_STOCKOUT_EVENTS
    GROUP BY 1
)
SELECT iv.station_state,
       ROUND(iv.minutes)                                   AS all_empty_or_full_minutes,
       ROUND(ev.minutes)                                   AS minutes_in_stockout_events,
       ROUND(100 * ev.minutes / iv.minutes, 1)             AS pct_in_events,
       ev.episodes
FROM iv JOIN ev ON iv.station_state = ev.stockout_type;

--R5. Trips: RAW → staging
SELECT (SELECT COUNT(*) FROM RAW.DIVVY_TRIPS_RAW)                                   AS raw_rows,
       (SELECT COUNT(*) FROM RAW.DIVVY_TRIPS_RAW WHERE RIDE_ID IS NULL)             AS raw_null_ride_id,
       (SELECT COUNT(DISTINCT RIDE_ID) FROM RAW.DIVVY_TRIPS_RAW)                    AS raw_distinct_rides,
       (SELECT COUNT(*) FROM PROD_STAGING.STG_TRIPS)                                AS staged_trips,
       raw_rows - raw_distinct_rides - raw_null_ride_id                             AS raw_duplicate_rows;

-- R6. Spot check: one station, straight from the source file
WITH latest_file AS (
    SELECT RAW, FILE_LAST_MODIFIED FROM RAW.STATION_STATUS_RAW
    QUALIFY ROW_NUMBER() OVER (ORDER BY FILE_LAST_MODIFIED DESC) = 1
), from_raw AS (
    SELECT s.value:station_id::STRING         AS station_id,
           s.value:num_bikes_available::INT   AS raw_bikes,
           s.value:num_docks_available::INT   AS raw_docks,
           TO_TIMESTAMP_NTZ(s.value:last_reported::INT) AS raw_reported
    FROM latest_file f, LATERAL FLATTEN(input => f.RAW:data:stations) s
)
SELECT d.station_name, r.raw_bikes, s.bikes_available AS staged_bikes,
       r.raw_docks, s.docks_available AS staged_docks, r.raw_reported
FROM from_raw r
JOIN PROD_STAGING.STG_STATION_STATUS s
  ON s.station_id = r.station_id AND s.last_reported_at = r.raw_reported
JOIN PROD_MARTS.DIM_STATION d ON d.station_id = r.station_id
WHERE d.station_name IN ('Wacker Dr & Washington St', 'McClurg Ct & Ohio St', 'Blackstone Ave & 53rd St');

--R7. The SCD2 point-in-time join matches exactly once
SELECT e.stockout_event_id, COUNT(h.station_version_key) AS matches
FROM DIVVY.PROD_MARTS.FCT_STOCKOUT_EVENTS e
LEFT JOIN DIVVY.PROD_MARTS.DIM_STATION_HISTORY h
  ON  h.station_id = e.station_id
  AND e.started_at >= h.valid_from
  AND e.started_at <  COALESCE(h.valid_to, '9999-12-31'::TIMESTAMP_NTZ)
GROUP BY e.stockout_event_id
HAVING COUNT(h.station_version_key) <> 1;
