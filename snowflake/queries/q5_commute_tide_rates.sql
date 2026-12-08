-- Q5. The daily tide as rates: share of in-service time empty or full,
--     by commute period and nearness to the L
-- What:      Weighted rates (minutes out ÷ minutes in service), not episode counts, so groups of
--            different sizes compare fairly. Excludes racks and chronically empty or inactive stations.
-- Technique: Aggregation over the station-hour serving table, which already joins the time
--            (commute period) and station (distance to the L) dimensions.
-- Expect:    Near the L, more time full in the AM commute; farther out, more time empty in the AM.

USE ROLE DIVVY_ENGINEER;
USE WAREHOUSE DIVVY_WH;

SELECT commute_period,
       IFF(is_near_l, 'within 400 m of the L', 'farther out')               AS location,
       COUNT(*)                                                            AS station_hours,
       ROUND(100 * SUM(minutes_empty) / SUM(minutes_in_service), 2)        AS pct_time_empty,
       ROUND(100 * SUM(minutes_full)  / SUM(minutes_in_service), 2)        AS pct_time_full
FROM DIVVY.PROD_SERVING.SRV_STATION_HOUR
WHERE station_type IN ('normal', 'repeat_stockout')
  AND minutes_in_service > 0
GROUP BY 1, 2
ORDER BY 1, 2;
