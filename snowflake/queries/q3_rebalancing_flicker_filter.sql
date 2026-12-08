-- Q3. Detecting likely truck moves, with sensor flicker removed
-- What:      A jump of 5+ bikes within 10 minutes is a likely rebalancing move. But some stations'
--            counts "flicker" (+6, then -6 a few minutes later), which isn't a truck. This counts
--            how many candidate moves the flicker filter removes, overall and at the worst stations.
--            Same logic as dbt model fct_rebalancing_events.
-- Technique: LAG for consecutive changes, then LEAD/LAG on the candidates to find a move that is
--            undone (equal and opposite, within 30 minutes) by its neighbor, in either direction.
-- Expect:    A minority of candidates removed, concentrated at a few stations (Laflin St & Cullerton St).

USE ROLE DIVVY_ENGINEER;
USE WAREHOUSE DIVVY_WH;

WITH changes AS (
    SELECT station_id,
           LAG(valid_from) OVER (PARTITION BY station_id ORDER BY valid_from) AS window_start,
           valid_from AS window_end,
           bikes_available - LAG(bikes_available) OVER (PARTITION BY station_id ORDER BY valid_from) AS bike_change
    FROM DIVVY.PROD_INTERMEDIATE.INT_STATION_STATUS_INTERVALS
    WHERE NOT is_rack_or_corral AND station_state <> 'out_of_service'
),
candidates AS (
    SELECT * FROM changes
    WHERE window_start IS NOT NULL
      AND ABS(bike_change) >= 5
      AND DATEDIFF('second', window_start, window_end) / 60.0 <= 10
),
neighbors AS (
    SELECT *,
           LEAD(bike_change) OVER (PARTITION BY station_id ORDER BY window_end) AS next_change,
           LEAD(window_end)  OVER (PARTITION BY station_id ORDER BY window_end) AS next_end,
           LAG(bike_change)  OVER (PARTITION BY station_id ORDER BY window_end) AS prev_change,
           LAG(window_end)   OVER (PARTITION BY station_id ORDER BY window_end) AS prev_end
    FROM candidates
),
flagged AS (
    SELECT *,
           (   (next_change IS NOT NULL
                AND SIGN(next_change) <> SIGN(bike_change)
                AND ABS(bike_change + next_change) <= 1
                AND DATEDIFF('minute', window_end, next_end) <= 30)
            OR (prev_change IS NOT NULL
                AND SIGN(prev_change) <> SIGN(bike_change)
                AND ABS(bike_change + prev_change) <= 1
                AND DATEDIFF('minute', prev_end, window_end) <= 30)
           ) AS is_flicker
    FROM neighbors
)
SELECT COALESCE(d.station_name, '— ALL STATIONS —') AS station,
       COUNT(*)                                     AS candidate_moves,
       COUNT_IF(is_flicker)                         AS removed_as_flicker,
       COUNT_IF(NOT is_flicker)                     AS kept_as_likely_rebalancing,
       ROUND(100 * COUNT_IF(is_flicker) / COUNT(*), 1) AS pct_removed
FROM flagged f
JOIN DIVVY.PROD_MARTS.DIM_STATION d ON d.station_id = f.station_id
GROUP BY ROLLUP (d.station_name)
ORDER BY (d.station_name IS NOT NULL), removed_as_flicker DESC
LIMIT 8;
