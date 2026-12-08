USE ROLE DIVVY_ENGINEER;
USE WAREHOUSE DIVVY_WH;
USE DATABASE DIVVY;

--P1. Storage: raw JSON in the bucket vs. Snowflake
SELECT table_schema, table_name, row_count, ROUND(bytes / 1e9, 2) AS gb
FROM DIVVY.INFORMATION_SCHEMA.TABLES
WHERE table_schema IN ('RAW', 'PROD_STAGING', 'PROD_INTERMEDIATE', 'PROD_MARTS', 'PROD_SERVING')
  AND table_type = 'BASE TABLE'
ORDER BY bytes DESC;

--P2. Pruning: a time-filtered query reads only part of the table

SELECT station_id, COUNT(*) FROM DIVVY.PROD_MARTS.FCT_STATION_SNAPSHOTS
WHERE valid_from >= DATEADD('day', -1, (SELECT MAX(valid_from) FROM DIVVY.PROD_MARTS.FCT_STATION_SNAPSHOTS))
GROUP BY 1;

SELECT operator_type,
       operator_statistics:pruning:partitions_scanned::INT AS partitions_scanned,
       operator_statistics:pruning:partitions_total::INT   AS partitions_total
FROM TABLE(GET_QUERY_OPERATOR_STATS(LAST_QUERY_ID(-1)))
WHERE operator_type = 'TableScan';


SELECT DATE(start_time) AS day_, ROUND(SUM(credits_used), 2) AS credits
FROM SNOWFLAKE.ACCOUNT_USAGE.WAREHOUSE_METERING_HISTORY
WHERE warehouse_name = 'DIVVY_WH' AND start_time >= DATEADD('day', -14, CURRENT_TIMESTAMP())
GROUP BY 1 ORDER BY 1;

-