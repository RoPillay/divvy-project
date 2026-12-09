USE ROLE DIVVY_ENGINEER;
USE WAREHOUSE DIVVY_WH;
USE SCHEMA DIVVY.PROD_SERVING;

-- B3-1. How much overlap there is:
SELECT MIN(hour_utc), MAX(hour_utc),
       COUNT(*) AS station_hours, COUNT(DISTINCT station_id) AS stations
FROM SRV_BACKFILL_CHECK;

-- B3-2. How fast the error grows. This is the main backfill chart:
SELECT hours_since_anchor,
       COUNT(*)                                      AS station_hours,
       ROUND(AVG(ABS(error_bikes)), 2)               AS mean_abs_error_bikes,
       ROUND(MEDIAN(ABS(error_bikes)), 2)            AS median_abs_error_bikes,
       ROUND(AVG(error_bikes), 2)                    AS mean_signed_error
FROM SRV_BACKFILL_CHECK
GROUP BY hours_since_anchor
ORDER BY hours_since_anchor;

-- B3-3. Error relative to station size, since 3 bikes off matters more at an 11-dock station than at a 50-dock one:
SELECT ROUND(AVG(ABS(b.error_bikes) / NULLIF(p.capacity, 0)) * 100, 1) AS mean_abs_error_pct_of_capacity
FROM SRV_BACKFILL_CHECK b
JOIN SRV_STATION_PROFILE p ON b.station_id = p.station_id
WHERE b.hours_since_anchor BETWEEN 6 AND 12;

-- B3-4. How much of each hour's change trips explain:
SELECT
  ROUND(CORR(actual_change, net_trips), 3)                               AS correlation,
  ROUND(SUM(ABS(residual)) / NULLIF(SUM(ABS(actual_change)), 0), 3)      AS share_of_change_unexplained,
  COUNT(*)                                                               AS station_hours
FROM SRV_BACKFILL_CHECK
WHERE actual_change IS NOT NULL;

-- B3-5. Do large residuals line up with the rebalancing events
WITH big AS (
    SELECT station_id, hour_utc, residual
    FROM SRV_BACKFILL_CHECK
    WHERE ABS(residual) >= 5
),
ev AS (
    SELECT DISTINCT station_id, hour_utc
    FROM DIVVY.PROD_MARTS.FCT_REBALANCING_EVENTS
)
SELECT
  COUNT(*)                                             AS big_residual_hours,
  COUNT(e.station_id)                                  AS with_detected_event,
  ROUND(100 * COUNT(e.station_id) / COUNT(*), 1)       AS pct_with_detected_event,
  ROUND(AVG(IFF(b.residual > 0, 1, 0)) * 100, 1)       AS pct_positive
FROM big b
LEFT JOIN ev e ON b.station_id = e.station_id AND b.hour_utc = e.hour_utc;

-- B3-6. Where trips explain the least:
SELECT p.station_name, p.is_near_l,
       COUNT(*)                                    AS station_hours,
       ROUND(AVG(ABS(b.residual)), 2)              AS avg_abs_residual,
       ROUND(SUM(b.residual))                      AS total_unexplained_bikes
FROM SRV_BACKFILL_CHECK b
JOIN SRV_STATION_PROFILE p ON b.station_id = p.station_id
WHERE b.residual IS NOT NULL
GROUP BY p.station_name, p.is_near_l
ORDER BY avg_abs_residual DESC
LIMIT 15;
