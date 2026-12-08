-- Q4. Do truck moves end stockouts?
-- What:      For each likely drop-off, was there an empty stockout at the same station that ended
--            within 10 minutes of it (and the same for pick-ups and full stockouts)? Also measures how
--            long the station had already been out: a rough crew response time.
-- Technique: An interval (time-window) join between two fact tables, with QUALIFY to keep one match
--            per move.
-- Expect:    Only ~10% of moves end a stockout, with a median of 30–60 minutes already out.

USE ROLE DIVVY_ENGINEER;
USE WAREHOUSE DIVVY_WH;

WITH matched AS (
    SELECT r.rebalancing_event_id,
           r.event_type,
           e.stockout_event_id,
           DATEDIFF('minute', e.started_at, r.window_end) AS minutes_from_stockout_start
    FROM DIVVY.PROD_MARTS.FCT_REBALANCING_EVENTS r
    LEFT JOIN DIVVY.PROD_MARTS.FCT_STOCKOUT_EVENTS e
      ON  e.station_id    = r.station_id
      AND e.stockout_type = IFF(r.event_type = 'drop_off', 'empty', 'full')
      AND e.ended_at BETWEEN DATEADD('minute', -10, r.window_start)
                         AND DATEADD('minute',  10, r.window_end)
    QUALIFY ROW_NUMBER() OVER (PARTITION BY r.rebalancing_event_id
                               ORDER BY e.ended_at DESC NULLS LAST) = 1
)
SELECT event_type,
       COUNT(*)                                             AS moves,
       COUNT(stockout_event_id)                             AS ended_a_stockout,
       ROUND(100 * COUNT(stockout_event_id) / COUNT(*), 1)  AS pct_ended_a_stockout,
       MEDIAN(minutes_from_stockout_start)                  AS median_minutes_already_out
FROM matched
GROUP BY event_type
ORDER BY event_type;
