-- Q7. Linking trip history to live stations: crosswalk coverage by year
-- What:      Trip files use station codes (e.g. CHI01747); the live feed uses long IDs. The crosswalk
--            (dbt model int_station_crosswalk) matches on short_name first, then on cleaned station name.
--            This measures how many trip starts link to a live station, by year and match method.
-- Technique: A join across sources (37M trips × crosswalk), conditional aggregation, and window
--            totals for the shares.
-- Expect:    2025–2026 mostly short_name matches; 2020–2024 only name matches, with 8–12% unmatched.

USE ROLE DIVVY_ENGINEER;
USE WAREHOUSE DIVVY_WH;

SELECT YEAR(t.started_at_local)                              AS year_,
       COALESCE(x.match_method, 'unmatched')                 AS match_method,
       COUNT(*)                                              AS trip_starts,
       ROUND(100 * COUNT(*) / SUM(COUNT(*)) OVER (PARTITION BY YEAR(t.started_at_local)), 1) AS pct_of_year
FROM DIVVY.PROD_STAGING.STG_TRIPS t
LEFT JOIN DIVVY.PROD_INTERMEDIATE.INT_STATION_CROSSWALK x
  ON x.trip_station_id = t.start_station_id
WHERE t.start_station_id IS NOT NULL
GROUP BY 1, 2
ORDER BY 1, 2;
