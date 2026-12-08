# EDA, Reconciliation, and Performance Queries

These queries produce the numbers for the rubric's two 40-point criteria that still need slides:

| Part | Rubric criterion | Slides |
|---|---|---|
| **E: EDA** | 3. EDA (40 pts): shape, distributions, missing values, outliers, surprises, and how they shaped the design | EDA 1–3 |
| **R: Reconciliation** | 4. Queries (40 pts): *"results checked against the source"* · course: *"prove the numbers"* | Proving the Numbers |
| **P: Performance** | 4. Queries (40 pts): *"performance considered"* | Proving the Numbers |
| **Q: Showcase queries** | 4. Queries (40 pts): *"complex, correct queries"* · professor: *"at least 5 meaty queries in the repo"* | Query 1–2 |

**How to run:** in a Workspace SQL file, as `DIVVY_ENGINEER`, against **prod**. Run a **full prod build first** (or trigger the DAG), so every layer is from the same build. Export each result as a CSV named by its ID, like `E1.csv`.

```sql
USE ROLE DIVVY_ENGINEER;
USE WAREHOUSE DIVVY_WH;
USE DATABASE DIVVY;
```

**Save the queries to the repo** at `snowflake/analysis/eda.sql`, `snowflake/analysis/reconciliation.sql`, and `snowflake/queries/` (the showcase queries).

---

# Part E: EDA

## E1. Shape: what's in each layer

Row counts and date ranges, from raw to marts. This is the "shape" table for the EDA 1 slide.

```sql
SELECT 'RAW: station status files'          AS tbl, COUNT(*) AS rows_, MIN(FILE_LAST_MODIFIED) AS first_, MAX(FILE_LAST_MODIFIED) AS last_ FROM RAW.STATION_STATUS_RAW
UNION ALL SELECT 'RAW: station information files',  COUNT(*), MIN(FILE_LAST_MODIFIED), MAX(FILE_LAST_MODIFIED) FROM RAW.STATION_INFORMATION_RAW
UNION ALL SELECT 'RAW: trips',                      COUNT(*), NULL, NULL FROM RAW.DIVVY_TRIPS_RAW
UNION ALL SELECT 'RAW: weather files',              COUNT(*), MIN(LOADED_AT)::TIMESTAMP_NTZ, MAX(LOADED_AT)::TIMESTAMP_NTZ FROM RAW.WEATHER_RAW
UNION ALL SELECT 'STG: station reports (deduped)',  COUNT(*), MIN(last_reported_at), MAX(last_reported_at) FROM PROD_STAGING.STG_STATION_STATUS
UNION ALL SELECT 'STG: trips',                      COUNT(*), MIN(started_at_utc), MAX(started_at_utc) FROM PROD_STAGING.STG_TRIPS
UNION ALL SELECT 'STG: weather hours',              COUNT(*), MIN(hour_utc), MAX(hour_utc) FROM PROD_STAGING.STG_WEATHER
UNION ALL SELECT 'INT: status intervals',           COUNT(*), MIN(valid_from), MAX(valid_from) FROM PROD_INTERMEDIATE.INT_STATION_STATUS_INTERVALS
UNION ALL SELECT 'MART: station snapshots (fact)',  COUNT(*), MIN(valid_from), MAX(valid_from) FROM PROD_MARTS.FCT_STATION_SNAPSHOTS
UNION ALL SELECT 'MART: stockout events (fact)',    COUNT(*), MIN(started_at), MAX(started_at) FROM PROD_MARTS.FCT_STOCKOUT_EVENTS
UNION ALL SELECT 'MART: rebalancing events (fact)', COUNT(*), MIN(window_end), MAX(window_end) FROM PROD_MARTS.FCT_REBALANCING_EVENTS
UNION ALL SELECT 'MART: stations (dim, Type 1)',    COUNT(*), NULL, NULL FROM PROD_MARTS.DIM_STATION
UNION ALL SELECT 'MART: station versions (dim, SCD2)', COUNT(*), MIN(valid_from), MAX(valid_from) FROM PROD_MARTS.DIM_STATION_HISTORY
UNION ALL SELECT 'SERVING: station-hours',          COUNT(*), MIN(hour_utc), MAX(hour_utc) FROM PROD_SERVING.SRV_STATION_HOUR
ORDER BY tbl;
```

**Also record the raw size in the bucket.** This is the evidence for the big-data rule. In Cloud Shell or on your Mac:

```bash
gcloud storage du -s -r gs://divvy-raw-srv/station_status/
gcloud storage du -s -r gs://divvy-raw-srv/historical/
gcloud storage ls gs://divvy-raw-srv/station_status/ | wc -l     # number of days collected
```

## E2. Distribution: how often stations report

This shows how the feed behaves: a few minutes between reports for docked stations, and long gaps for racks. **It shaped the design:** the "stale" rule (30 minutes) and leaving racks out of the analysis both came from this.

```sql
WITH per_station_day AS (
    SELECT s.station_id, DATE(s.last_reported_at) AS day_, COUNT(*) AS reports
    FROM PROD_STAGING.STG_STATION_STATUS s
    GROUP BY 1, 2
)
SELECT IFF(p.is_rack_or_corral, 'rack or corral', 'docked') AS station_kind,
       COUNT(*)                                        AS station_days,
       APPROX_PERCENTILE(reports, 0.10)                AS p10_reports_per_day,
       APPROX_PERCENTILE(reports, 0.50)                AS median_reports_per_day,
       APPROX_PERCENTILE(reports, 0.90)                AS p90_reports_per_day,
       ROUND(1440 / NULLIF(APPROX_PERCENTILE(reports, 0.50), 0), 1) AS median_minutes_between_reports
FROM per_station_day d
JOIN PROD_MARTS.DIM_STATION p ON d.station_id = p.station_id
GROUP BY 1;
```

## E3. Distribution: how full stations are, weighted by time

The share of in-service time docked stations spend at each fill level. That shows how rare stockouts are, and how much time is spent near empty or near full.

```sql
WITH i AS (
    SELECT i.duration_min,
           i.bikes_available,
           i.docks_available,
           i.bikes_available / NULLIF(i.bikes_available + i.docks_available, 0) AS fill
    FROM PROD_INTERMEDIATE.INT_STATION_STATUS_INTERVALS i
    WHERE NOT i.is_rack_or_corral AND NOT i.is_stale AND i.station_state <> 'out_of_service'
)
SELECT CASE
         WHEN bikes_available = 0 THEN '1. empty (0 bikes)'
         WHEN docks_available = 0 THEN '7. full (0 docks)'
         WHEN fill <= 0.2 THEN '2. 1–20% full'
         WHEN fill <= 0.4 THEN '3. 20–40%'
         WHEN fill <= 0.6 THEN '4. 40–60%'
         WHEN fill <= 0.8 THEN '5. 60–80%'
         ELSE '6. 80–99%'
       END                                                   AS fill_level,
       ROUND(100 * SUM(duration_min) / SUM(SUM(duration_min)) OVER (), 2) AS pct_of_time
FROM i
GROUP BY 1
ORDER BY 1;
```

## E4. Distribution: how long stockouts last

Most stockouts are short, with a long tail. That's why the 5-minute minimum matters, and why "hours empty" alone is misleading (Finding 1).

```sql
SELECT stockout_type,
       CASE
         WHEN duration_min < 15   THEN '1. 5–15 min'
         WHEN duration_min < 30   THEN '2. 15–30 min'
         WHEN duration_min < 60   THEN '3. 30–60 min'
         WHEN duration_min < 120  THEN '4. 1–2 h'
         WHEN duration_min < 360  THEN '5. 2–6 h'
         WHEN duration_min < 1440 THEN '6. 6–24 h'
         ELSE                          '7. 1+ day'
       END                                   AS duration_bucket,
       COUNT(*)                              AS episodes,
       ROUND(SUM(duration_min) / 60)         AS total_hours
FROM PROD_MARTS.FCT_STOCKOUT_EVENTS
GROUP BY 1, 2
ORDER BY 1, 2;

-- Summary statistics
SELECT stockout_type,
       COUNT(*)                                       AS episodes,
       ROUND(MEDIAN(duration_min), 1)                 AS median_min,
       ROUND(APPROX_PERCENTILE(duration_min, 0.9), 1) AS p90_min,
       ROUND(MAX(duration_min) / 60, 1)               AS max_hours
FROM PROD_MARTS.FCT_STOCKOUT_EVENTS
GROUP BY 1;
```

## E5. Missing values

Nulls and gaps in each source, and how each was handled.

```sql
-- Live status: missing fields
SELECT COUNT(*)                                                AS reports,
       ROUND(100 * COUNT_IF(ebikes_available IS NULL) / COUNT(*), 2) AS pct_null_ebikes,
       ROUND(100 * COUNT_IF(bikes_disabled   IS NULL) / COUNT(*), 2) AS pct_null_bikes_disabled,
       ROUND(100 * COUNT_IF(docks_disabled   IS NULL) / COUNT(*), 2) AS pct_null_docks_disabled
FROM PROD_STAGING.STG_STATION_STATUS;

-- Trips: missing stations and coordinates, by year
SELECT YEAR(started_at_local)                                                       AS year_,
       COUNT(*)                                                                     AS trips,
       ROUND(100 * COUNT_IF(start_off_station) / COUNT(*), 1)                       AS pct_no_start_station,
       ROUND(100 * COUNT_IF(end_off_station)   / COUNT(*), 1)                       AS pct_no_end_station,
       ROUND(100 * COUNT_IF(end_lat IS NULL)   / COUNT(*), 2)                       AS pct_no_end_coords
FROM PROD_STAGING.STG_TRIPS
GROUP BY 1 ORDER BY 1;

-- The surprise behind the 21%: off-station endpoints are almost all e-bikes
SELECT rideable_type,
       COUNT(*)                                                AS trips,
       ROUND(100 * COUNT_IF(end_off_station) / COUNT(*), 1)    AS pct_no_end_station
FROM PROD_STAGING.STG_TRIPS
WHERE started_at_local >= '2025-01-01'
GROUP BY 1 ORDER BY trips DESC;

-- Weather: hours missing inside the covered range
WITH r AS (SELECT MIN(hour_utc) AS a, MAX(hour_utc) AS b, COUNT(*) AS present FROM PROD_STAGING.STG_WEATHER WHERE hour_utc >= '2020-01-01')
SELECT present, DATEDIFF('hour', a, b) + 1 AS expected, (DATEDIFF('hour', a, b) + 1) - present AS missing_hours, b AS covered_through
FROM r;

-- Station-hours: how much live time is missing or stale, docked stations
SELECT ROUND(100 * SUM(minutes_stale)          / SUM(minutes_observed), 2) AS pct_minutes_stale,
       ROUND(100 * SUM(minutes_out_of_service) / SUM(minutes_observed), 2) AS pct_minutes_out_of_service
FROM PROD_SERVING.SRV_STATION_HOUR
WHERE station_type IN ('normal', 'repeat_stockout');
```

## E6. Outliers

```sql
-- Trips: impossible or extreme durations
SELECT COUNT_IF(duration_sec < 0)                    AS negative_duration,
       COUNT_IF(duration_sec BETWEEN 0 AND 59)       AS under_1_min,
       COUNT_IF(duration_sec > 86400)                AS over_24_hours,
       COUNT(*)                                      AS trips,
       ROUND(MEDIAN(duration_sec) / 60, 1)           AS median_minutes
FROM PROD_STAGING.STG_TRIPS;

-- Live status: counts that don't add up to the station's capacity (sensor problems)
SELECT COUNT(*) AS reports,
       COUNT_IF(s.bikes_available + s.docks_available
                + COALESCE(s.bikes_disabled, 0) + COALESCE(s.docks_disabled, 0) > d.capacity + 2) AS over_capacity_by_3plus,
       ROUND(100 * over_capacity_by_3plus / COUNT(*), 3) AS pct_over_capacity
FROM PROD_STAGING.STG_STATION_STATUS s
JOIN PROD_MARTS.DIM_STATION d ON s.station_id = d.station_id
WHERE NOT d.is_rack_or_corral AND d.capacity > 0;

-- Stations with flickering counts (jumps of 5+ bikes reversed within 30 minutes), the Laflin pattern
WITH c AS (
    SELECT station_id, valid_from,
           bikes_available - LAG(bikes_available) OVER (PARTITION BY station_id ORDER BY valid_from) AS chg
    FROM PROD_INTERMEDIATE.INT_STATION_STATUS_INTERVALS
    WHERE NOT is_rack_or_corral
), big AS (
    SELECT *, LEAD(chg) OVER (PARTITION BY station_id ORDER BY valid_from) AS next_chg,
              LEAD(valid_from) OVER (PARTITION BY station_id ORDER BY valid_from) AS next_at
    FROM c WHERE ABS(chg) >= 5
)
SELECT d.station_name, COUNT(*) AS big_jumps,
       COUNT_IF(SIGN(chg) <> SIGN(next_chg) AND ABS(chg + next_chg) <= 1
                AND DATEDIFF('minute', valid_from, next_at) <= 30) AS quick_reversals
FROM big JOIN PROD_MARTS.DIM_STATION d ON big.station_id = d.station_id
GROUP BY 1
ORDER BY quick_reversals DESC
LIMIT 10;
```

## E7. Shape over time: seasonality in the trip history

Monthly trips since 2020. This shows why **late fall is a quiet season**, so stockout rates in the live window are likely lower than in summer. It's the strongest limitation to state, and it shows what the trip history adds.

```sql
SELECT DATE_TRUNC('month', started_at_local) AS month_,
       COUNT(*)                              AS trips
FROM PROD_STAGING.STG_TRIPS
GROUP BY 1
ORDER BY 1;
```

## E8. Station changes over time (SCD2)

These are already in the SCD2 runbook, Step 5, queries 1 and 2: stations, versions, how many changed, and what changed. Export them as `E8a.csv` and `E8b.csv`.

---

# Part R: Reconciliation ("prove the numbers")

Each check compares a number **at two points in the pipeline** and explains any difference. Together they show nothing was lost or double-counted between the source and the warehouse.

## R1. Bucket files = RAW rows (source → warehouse)

Pick three recent **complete** days. In Cloud Shell or on your Mac, count the poller's files in the bucket:

```bash
for d in 2026-12-01 2026-12-03 2026-12-05; do
  echo "$d $(gcloud storage ls gs://divvy-raw-srv/station_status/dt=$d/ | wc -l)"
done
```

Then the same days in Snowflake:

```sql
SELECT REGEXP_SUBSTR(FILE_NAME, 'dt=([0-9-]+)', 1, 1, 'e', 1) AS day_utc, COUNT(*) AS raw_rows
FROM RAW.STATION_STATUS_RAW
WHERE day_utc IN ('2026-12-01', '2026-12-03', '2026-12-05')
GROUP BY 1 ORDER BY 1;
```

**Expected:** identical numbers, about 1,440 each. Each file is one row in RAW.

## R2. RAW readings → staged reports (explaining duplicate removal)

```sql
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
```

**Expected:**
- `staged_reports` = `raw_distinct_reports` (or very close). Duplicate removal keeps exactly one row per station per report, so nothing real is lost.
- `staged_stations` = `raw_stations`.
- `pct_removed_as_repeats` shows how much the duplicate removal saved. That's also a **performance** point.

This query scans every raw file, so it takes a minute or two.

## R3. Intervals → station-hours (no time created or lost by the hour-splitting)

```sql
SELECT (SELECT ROUND(SUM(duration_min))
          FROM PROD_INTERMEDIATE.INT_STATION_STATUS_INTERVALS i
          JOIN PROD_SERVING.SRV_STATION_PROFILE p ON i.station_id = p.station_id
         WHERE i.valid_to > i.valid_from
           AND p.station_type IN ('normal','repeat_stockout','chronic_or_inactive','rack_or_corral')) AS interval_minutes,
       (SELECT ROUND(SUM(minutes_observed)) FROM PROD_SERVING.SRV_STATION_HOUR)                         AS station_hour_minutes,
       ROUND(100 * (station_hour_minutes - interval_minutes) / interval_minutes, 4)                     AS pct_difference;
```

**Expected:** a difference near **0%**. Splitting intervals across hour boundaries neither adds nor loses time. This checks the `ARRAY_GENERATE_RANGE` logic.

## R4. Stockout minutes: intervals vs. the stockout fact table

```sql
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
```

**Expected:** `pct_in_events` a little under 100%. The difference is the stretches shorter than 5 minutes, which don't count as stockouts. It should **never be over 100%**, which would mean double-counting.

## R5. Trips: RAW → staging

```sql
SELECT (SELECT COUNT(*) FROM RAW.DIVVY_TRIPS_RAW)                                   AS raw_rows,
       (SELECT COUNT(*) FROM RAW.DIVVY_TRIPS_RAW WHERE RIDE_ID IS NULL)             AS raw_null_ride_id,
       (SELECT COUNT(DISTINCT RIDE_ID) FROM RAW.DIVVY_TRIPS_RAW)                    AS raw_distinct_rides,
       (SELECT COUNT(*) FROM PROD_STAGING.STG_TRIPS)                                AS staged_trips,
       raw_rows - raw_distinct_rides - raw_null_ride_id                             AS raw_duplicate_rows;
```

**Expected:** `staged_trips` = `raw_distinct_rides`. Staging drops only null IDs and duplicate rides, for example rides in two overlapping files.

## R6. Spot check: one station, straight from the source file

Pick one station and its **newest raw file**, and compare the raw JSON with the staged value:

```sql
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
```

**Expected:** the raw and staged numbers are identical. If a station returns no row, its newest report hadn't reached prod yet. Rerun after the next build.

## R7. The SCD2 point-in-time join matches exactly once

This is the second query in the SCD2 runbook's Step 6. It should return **zero rows**, or only a small, explained number of stockouts from before a station's first snapshot.

---

# Part P: Performance

## P1. Storage: raw JSON in the bucket vs. Snowflake

Compare with the bucket size from E1.

```sql
SELECT table_schema, table_name, row_count, ROUND(bytes / 1e9, 2) AS gb
FROM DIVVY.INFORMATION_SCHEMA.TABLES
WHERE table_schema IN ('RAW', 'PROD_STAGING', 'PROD_INTERMEDIATE', 'PROD_MARTS', 'PROD_SERVING')
  AND table_type = 'BASE TABLE'
ORDER BY bytes DESC;
```

Snowflake stores columnar, compressed data, so the RAW tables are usually several times **smaller** than the same JSON in the bucket.

## P2. Pruning: a time-filtered query reads only part of the table

Run this, then check how much of the table it scanned:

```sql
SELECT station_id, COUNT(*) FROM PROD_MARTS.FCT_STATION_SNAPSHOTS
WHERE valid_from >= DATEADD('day', -1, (SELECT MAX(valid_from) FROM PROD_MARTS.FCT_STATION_SNAPSHOTS))
GROUP BY 1;

SELECT query_text, partitions_scanned, partitions_total,
       ROUND(100 * partitions_scanned / NULLIF(partitions_total, 0), 1) AS pct_scanned,
       total_elapsed_time / 1000 AS seconds
FROM TABLE(INFORMATION_SCHEMA.QUERY_HISTORY_BY_SESSION())
WHERE query_text ILIKE '%FCT_STATION_SNAPSHOTS%' AND query_text ILIKE '%DATEADD(''day'', -1%'
ORDER BY start_time DESC LIMIT 1;
```

If `pct_scanned` is well under 100%, Snowflake skipped most of the table using its built-in partition metadata (micro-partition pruning). The data arrives in time order, so time filters prune well without extra clustering.

## P3. Cost: credits per day, and what the daily build costs

As `ACCOUNTADMIN` (account usage views can lag a few hours):

```sql
USE ROLE ACCOUNTADMIN;

SELECT DATE(start_time) AS day_, ROUND(SUM(credits_used), 2) AS credits
FROM SNOWFLAKE.ACCOUNT_USAGE.WAREHOUSE_METERING_HISTORY
WHERE warehouse_name = 'DIVVY_WH' AND start_time >= DATEADD('day', -14, CURRENT_TIMESTAMP())
GROUP BY 1 ORDER BY 1;

-- The slowest steps of recent dbt builds
SELECT LEFT(query_text, 80) AS query_start, ROUND(total_elapsed_time / 1000, 1) AS seconds,
       ROUND(bytes_scanned / 1e9, 2) AS gb_scanned, start_time
FROM SNOWFLAKE.ACCOUNT_USAGE.QUERY_HISTORY
WHERE warehouse_name = 'DIVVY_WH'
  AND start_time >= DATEADD('day', -2, CURRENT_TIMESTAMP())
  AND (query_text ILIKE '%stg_station_status%' OR query_text ILIKE '%srv_station_hour%'
       OR query_text ILIKE '%int_station_status_intervals%' OR query_text ILIKE '%fct_stockout_events%')
  AND query_type IN ('CREATE_TABLE_AS_SELECT', 'MERGE', 'INSERT')
ORDER BY seconds DESC
LIMIT 15;
```

**Design decisions to cite on the slide, with these numbers:**
- **Duplicate removal** (R2): the share of readings removed before anything downstream runs.
- **An incremental `stg_station_status`:** each build processes only new files, merging on station and report time.
- **Hourly loads instead of per-minute ones:** each warehouse start bills at least 60 seconds, so per-minute loads would cost about 60 times as much.
- **Hour-splitting with `ARRAY_GENERATE_RANGE`** instead of a range join over about 17 million intervals.
- **An X-Small warehouse with 60-second auto-suspend,** plus a resource monitor. The daily cost is in P3.
- **Dashboard caching** (10 minutes) and **pruning** (P2).

---

# Part Q: Showcase queries (save to `snowflake/queries/`)

The professor asked for **at least 5 meaty queries in the repo.** These are the strongest. Each one is a dbt model or a query you've already run. Save each as its own file, with a 2–3 line comment at the top saying what it does and what it shows.

| File | What it does | Technique | Source |
|---|---|---|---|
| `q1_stockout_episodes.sql` | Turns station reports into stockout episodes | **Gaps-and-islands:** `LAG` change flags plus a running `SUM` | `fct_stockout_events` model |
| `q2_hour_splitting.sql` | Splits status intervals across hour boundaries into station-hours | `LATERAL FLATTEN(ARRAY_GENERATE_RANGE(...))`, clipping with `GREATEST`/`LEAST` | `srv_station_hour` model |
| `q3_rebalancing_flicker_filter.sql` | Detects likely truck moves, and removes sensor flicker | `LAG`/`LEAD` on both sides, reversal matching | `fct_rebalancing_events` model |
| `q4_rebalancing_vs_stockouts.sql` | Do truck moves end stockouts? | Interval join between two fact tables, `QUALIFY` | Findings query D3 |
| `q5_commute_tide_rates.sql` | The share of time empty or full by commute period and nearness to the L | Weighted rates over a serving table, joined dimensions | Findings query B1 |
| `q6_point_in_time_capacity.sql` | Stockouts matched to the station's capacity *at the time* | **SCD2 point-in-time join** | SCD2 runbook, Step 6 |
| `q7_station_crosswalk.sql` | Maps trip station codes to live station IDs | Two-stage matching with a fallback, `QUALIFY` | `int_station_crosswalk` model |
| `q8_backfill_drift.sql` | Rebuilds bike counts from trips and measures drift | Windowed running sums, re-anchored per day | `srv_backfill_check` model + B3-2 |

**For the two query slides,** I'd use **Q1 (gaps-and-islands)** and **Q4 (rebalancing vs. stockouts)**. They're the most interesting technically, and both have results that tie into the findings. Q6 makes a good third, if there's room. For each slide, show a trimmed version of the SQL (about 15 lines) plus its result.

---

# What to send back

| CSVs | Become |
|---|---|
| E1, plus the bucket sizes | EDA 1: Shape and volume |
| E2, E3, E4, E7 | EDA 2: Distributions and seasonality |
| E5, E6, E8a, E8b | EDA 3: Missing values, outliers, surprises |
| R1–R7, P1–P3 | Proving the numbers and performance |
| D3 (rebalancing vs. stockouts) | Query slide 2. Rerun it if it's not current |

For Query slide 1, I'll use the `fct_stockout_events` SQL and a small sample of its output. Run this and send it:

```sql
SELECT d.station_name, e.stockout_type, e.started_at, e.ended_at, ROUND(e.duration_min) AS minutes, e.report_count
FROM PROD_MARTS.FCT_STOCKOUT_EVENTS e
JOIN PROD_MARTS.DIM_STATION d ON e.station_id = d.station_id
WHERE d.station_name = 'Wacker Dr & Washington St'
ORDER BY e.started_at DESC
LIMIT 8;
```
