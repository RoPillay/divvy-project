# Validation and Performance Notes

**Project:** Where and When Do Divvy Stations Run Out?
**Prepared by:** Rajeev Vishwamitra
**Course:** ADSP Cloud-Native Data Engineering, University of Chicago

## 1. Purpose and scope

The README reports what the pipeline found. This document explains how we know the numbers can be trusted and why the pipeline is built the way it is. It covers (1) how each layer is checked, (2) how the forecast is validated, (3) the performance and cost choices, and (4) known issues. It adds no new analysis and changes no code. Every figure comes from the README or the files named in each table.

All queries run as role `DIVVY_ENGINEER` on warehouse `DIVVY_WH`, and the analysis queries are in `snowflake/analysis/`.

## 2. How the pipeline works

| Stage | What happens | Rules that matter for validation |
|---|---|---|
| Ingest | Cloud Scheduler calls a Cloud Function (`ingestion/poller/main.py`) every minute for station status and daily at 4 AM Chicago for station information. Each response is saved untouched to `gs://divvy-raw-srv/<feed>/dt=YYYY-MM-DD/<timestamp>.json` | The poller's service account can only create files, so collected data cannot be overwritten |
| Load (Bronze, `RAW`) | Snowflake tasks run `COPY INTO` hourly at :05 (status) and daily at 10:30 UTC (information). Trips, weather, and CTA stops are loaded once | `COPY INTO` skips files already loaded, so reruns are safe |
| Staging (Silver) | JSON is flattened into one row per distinct station report. `stg_station_status` keeps the first poll that saw each (station, `last_reported`) pair and drops placeholder times before 2020 | It is incremental: it merges only files newer than the latest `polled_at` |
| Intermediate | Each report becomes an interval (`valid_from` to the next report, or the latest poll for the current one), clipped to the collection start. A station is `empty` if it has no bikes and is renting, `full` if it has no docks and is returning, and `out_of_service` if it is not installed or neither renting nor returning. An interval longer than 30 minutes is flagged stale | Stale time is excluded from in-service, empty, and full minutes |
| Marts (Gold) | Three facts (snapshots, stockout events, rebalancing events) and four dimensions, including an SCD Type 2 station history | A stockout needs at least 5 minutes. A rebalancing move is a jump of 5+ bikes within 10 minutes, with jumps reversed within 30 minutes removed as flicker |
| Serving (Platinum) | `srv_station_hour` splits intervals across hours. `srv_station_profile` labels each station as `rack_or_corral`, `chronic_or_inactive`, `repeat_stockout` (20+ episodes), or `normal`. Forecast features use only normal and repeat-stockout stations with 30+ in-service minutes | Rates are always minutes out divided by minutes in service |
| Orchestrate | Airflow runs `divvy_daily` at 13:10 UTC: weather, load, freshness check, dbt build, quality checks, forecast | Each gate in section 3.3 stops the run if it fails |
| Serve | A Streamlit dashboard and a read-only MCP server both read the same prod tables and the latest forecast | The MCP user can only `SELECT` |

## 3. Validation

### 3.1 Reconciliation: does each step account for the one before it?

These queries are in `snowflake/analysis/reconciliation.sql`.

| Check | What it compares | Result | A failure would mean |
|---|---|---|---|
| R1 | Bucket files per day vs. RAW rows | 1,440 = 1,440 per day | The load missed or duplicated files |
| R2 | Distinct raw reports vs. staged reports | 36,289,235 vs. 36,289,211. The 24 difference arrived after the build. 2,090 stations in both | Staging dropped real reports, or the build ran before the latest load |
| R3 | Interval minutes vs. station-hour minutes | 126,476,044 = 126,476,044 (0.0000%) | The hour-splitting created or lost time |
| R4 | All empty and full minutes vs. minutes inside stockout events | 99.6% empty, 99.5% full | Episodes are being cut off or double-counted |
| R5 | Trips, RAW vs. staging | 455 duplicate rows removed, nothing else | Rows lost beyond the overlap between monthly files |
| R6 | Three stations vs. the newest raw file | Identical values | Staging is altering values, not just cleaning them |
| R7 | SCD2 point-in-time join | 43,954 of 44,255 stockouts match exactly one version | An event matches no version or several |

**Why they can differ, and why that is acceptable:**

- **R2:** About 71% of raw readings are removed as repeats, because Divvy's feed repeats a station's last report until it changes. R2 compares distinct reports on both sides, so the removal is explained.
- **R4:** Stockouts under 5 minutes are excluded by design (`stockout_min_minutes`), which accounts for the remaining 0.4-0.5%.
- **R7:** 296 events began before the station's first daily snapshot, so no earlier version exists.
- **R1:** It uses fixed dates (2026-12-01, 12-03, 12-05), so change them if you rerun it on another window.

### 3.2 dbt tests

Tests run on every build. The generic tests are in the `_staging.yml`, `_intermediate.yml`, `_marts.yml`, and `_serving.yml` files, and the custom tests are in `dbt/divvy/tests/`:

| Test | Guards against |
|---|---|
| `assert_station_report_unique` | Duplicate (station, report time) rows in staging |
| `assert_no_negative_counts` | Impossible bike or dock counts |
| `assert_stockout_end_after_start` | Stockouts that end before they start |
| `assert_station_hour_max_60_min` | A station-hour with more than 60 minutes |
| `assert_station_history_one_current` | A station with zero or several current SCD2 versions |
| `assert_station_history_no_overlap` | SCD2 versions that overlap or leave gaps |
| `assert_trip_file_month_matches` | A trip file whose trips mostly fall outside its month |

Generic tests also cover keys, uniqueness, accepted values (`station_state`, `stockout_type`, `station_type`, and `match_method`), and relationships from facts to dimensions. The weather relationship is set to warn, not fail, since weather arrives about five days behind.

### 3.3 Gates in the daily DAG

| Gate | Stops the run when |
|---|---|
| `check_raw_freshness` | Live data is more than 2 hours behind |
| `dbt_build_prod` | Any model or test fails |
| `quality_checks` | Station-hours are more than 3 hours old, weather is more than 8 days old, there are fewer than 1,500 stations, or the stockout table is empty |

`score_forecast` only runs after all three pass, so the forecast is never made from data that failed these checks.

### 3.4 Forecast validation

The training and evaluation code is in `notebooks/stockout_forecast.ipynb`, and the results below are from the README.

| Safeguard | How it works |
|---|---|
| Time-based split | Trained on earlier weeks, tested on the last 7 days, so the model never sees the future |
| No leakage in "usual pattern" | Each week's usual rate is computed only from the other weeks (out of fold) |
| Baselines | Persistence ("empty now means empty next hour") and each station's usual pattern for that hour |
| Weather ablation | A model without weather performs the same, so weather added nothing |
| Shuffled-label check | Training on shuffled labels should drop PR-AUC to about the base rate |
| Calibration check | Stations predicted at 30% should run out about 30% of the time. The README reports predictions within about 3 points across the range |

**Results (README):**

- New stockouts: PR-AUC 0.32 vs. a 1.2% base rate.
- A 25-station list catches 43% of next-hour new stockouts (19% with each station's usual pattern), 32% at two hours, and 29% at three.
- All stations: PR-AUC 0.91 for empty and 0.88 for full.

The Airflow task retrains on all labeled hours and does not hold data back, so the notebook is where accuracy is measured.

## 4. The backfill check

Live counts only exist from October 26, but trips go back to 2020. `srv_backfill_check` tests whether trips alone could rebuild bike counts. For each station and day it starts from the real count in the first hour and adds net trips (arrivals minus departures) hour by hour. It then compares that with the real count.

- `error_bikes` is the reconstruction minus the real count, and `residual` is the real hourly change minus net trips.
- The check covers `normal` and `repeat_stockout` stations, and only hours before the trip data ends.
- The README reports that the rebalancing detector matched only about 6% of large unexplained moves, so truck moves are undercounted.
- 22% of trip endpoints have no station (mostly e-bikes), which limits how much trips can explain.
- The trip-to-station link (`int_station_crosswalk`) matches on short name first, then on cleaned station name. In `q7_station_crosswalk_coverage.sql`, 2025-2026 mostly match on short name, while 2020-2024 only match on name, with 8-12% unmatched.

## 5. Performance and cost

| Choice | Evidence | Reason |
|---|---|---|
| Columnar storage | 43.2 GiB of raw JSON becomes 4.77 GB in RAW | Columnar compression (`performance.sql` P1) |
| Remove repeats early | 126.3M readings become 36.3M reports | Everything downstream works on about 3.5x less data |
| Incremental staging | Merges only newly arrived files | Avoids re-flattening 60,725 files on every build |
| Hour-splitting without a range join | `ARRAY_GENERATE_RANGE` with `GREATEST`/`LEAST` clipping | A range join over about 17 million intervals would be much larger |
| Hourly loads, not per-minute | Each warehouse start bills at least 60 seconds | Per-minute loads would cost about 60x more |
| Cost controls | One X-Small warehouse, 60-second auto-suspend, a 100-credit monthly resource monitor (notify at 75%, suspend at 100%), precomputed serving tables, a 10-minute dashboard cache | Keeps a continuously updated pipeline cheap |
| Separate dev and prod | Each has its own schemas | A bad build can be tested without touching production |

## 6. Known issues

1. **No pruning on the snapshot table.** `performance.sql` P2 runs a one-day query on `fct_station_snapshots` and scans 30 of 30 micro-partitions. Sorting or clustering by `valid_from` should fix it. This has not been tested.
2. **Forecast freshness.** The forecast is rescored once a day, so it is partway through the hour it predicts. The README and the operational recommendations note that next-hour accuracy is not a full hour of warning.
3. **Rebalancing is a lower bound.** It only sees jumps of 5+ bikes within 10 minutes.
4. **Flickering sensors.** Laflin St & Cullerton St reports counts that jump and reverse within minutes. Filtering removes most of the false moves, but the station is still unreliable.

## 7. Rerunning the checks

1. Run a **full** dbt build. A partial build skips the dimensions and fails the relationship tests.
2. Run R1-R7 in `reconciliation.sql`, adjusting the R1 dates.
3. Run P1-P2 in `performance.sql` to check storage and pruning.
4. Run the notebook cells in order to reproduce the forecast numbers. Suspend the notebook service afterward, since it bills while it runs.
5. Run the freshness query from README step 10 to confirm the data is current.

## 8. Limitations

- The checks show the pipeline is internally consistent, not that Divvy's feed is correct. R6 is the only comparison against the source, and it covers three stations.
- Results come from six weeks of late fall, when volume is about 45% of summer.
- The forecast used actual next-hour weather, not a weather forecast.

## References

- [Project README](../README.md)
- [Operational recommendations](operational_recommendations.md)
- [Reconciliation queries](../snowflake/analysis/reconciliation.sql)
- [Performance queries](../snowflake/analysis/performance.sql)
- [Backfill queries](../snowflake/analysis/backfill.sql)
- [Forecast notebook](../notebooks/stockout_forecast.ipynb)
- [Airflow DAG](../airflow/dags/divvy_daily.py)
