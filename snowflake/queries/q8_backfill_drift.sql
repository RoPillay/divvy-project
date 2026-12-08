-- Q8. Backfill check: how far a trips-only bike count drifts from the real count
-- What:      Starting each station each day from its real count, adds trip arrivals and subtracts
--            departures hour by hour (dbt model srv_backfill_check), then measures the error against
--            the live feed. Part 2 checks large unexplained moves against detected rebalancing.
-- Technique: Windowed running sums re-anchored per station-day; a join between two independent
--            methods of finding bike movement.
-- Expect:    Average error under ~1.5 bikes after 23 hours (median 0); only a small share of large
--            unexplained moves matched by the rebalancing detector.

USE ROLE DIVVY_ENGINEER;
USE WAREHOUSE DIVVY_WH;

-- Part 1: error growth by hours since the starting count
SELECT hours_since_anchor,
       COUNT(*)                            AS station_hours,
       ROUND(AVG(ABS(error_bikes)), 2)     AS mean_abs_error_bikes,
       ROUND(MEDIAN(ABS(error_bikes)), 2)  AS median_abs_error_bikes,
       ROUND(AVG(error_bikes), 2)          AS mean_signed_error
FROM DIVVY.PROD_SERVING.SRV_BACKFILL_CHECK
GROUP BY hours_since_anchor
ORDER BY hours_since_anchor;

-- Part 2: large unexplained moves vs. detected rebalancing events
WITH big AS (
    SELECT station_id, hour_utc, residual
    FROM DIVVY.PROD_SERVING.SRV_BACKFILL_CHECK
    WHERE ABS(residual) >= 5
),
ev AS (
    SELECT DISTINCT station_id, hour_utc FROM DIVVY.PROD_MARTS.FCT_REBALANCING_EVENTS
)
SELECT COUNT(*)                                        AS big_unexplained_hours,
       COUNT(e.station_id)                             AS with_detected_move,
       ROUND(100 * COUNT(e.station_id) / COUNT(*), 1)  AS pct_with_detected_move,
       ROUND(100 * AVG(IFF(b.residual > 0, 1, 0)), 1)  AS pct_that_added_bikes
FROM big b
LEFT JOIN ev e ON b.station_id = e.station_id AND b.hour_utc = e.hour_utc;
