# Showcase Queries

Standalone queries over the prod warehouse. Each one runs directly in a Snowflake SQL file as
`DIVVY_ENGINEER`, and starts with a comment saying what it does, the technique, and what to expect.
Most mirror the logic of a dbt model, so the results can be checked without reading the model code.

| File | Question | Technique |
|---|---|---|
| `q1_stockout_episodes.sql` | When did a station run empty or full, and for how long? | Gaps-and-islands (`LAG` change flags + running `SUM`) |
| `q2_hour_splitting.sql` | How are intervals divided into station-hours? | `LATERAL FLATTEN(ARRAY_GENERATE_RANGE)` + `GREATEST`/`LEAST` clipping |
| `q3_rebalancing_flicker_filter.sql` | Which bike-count jumps are trucks, and which are sensor flicker? | `LAG`/`LEAD` reversal matching, `ROLLUP` |
| `q4_rebalancing_vs_stockouts.sql` | Do truck moves end stockouts, and how long were stations already out? | Time-window join between two facts, `QUALIFY` |
| `q5_commute_tide_rates.sql` | How do time empty and full differ by commute period and nearness to the L? | Weighted rates over the station-hour serving table |
| `q6_point_in_time_capacity.sql` | What was a station's capacity when each stockout happened? | SCD2 point-in-time range join, plus a one-match check |
| `q7_station_crosswalk_coverage.sql` | How much trip history links to live stations, by year? | Cross-source join (37M trips), window shares |
| `q8_backfill_drift.sql` | How well do trips alone track station counts? | Re-anchored running sums; cross-check of two methods |

The full models are in `dbt/divvy/models/`, the findings queries in `snowflake/analysis/findings.sql`,
and the EDA and reconciliation checks in `snowflake/analysis/eda.sql` and `reconciliation.sql`.
