# SCD Type 2: Station History

This adds **`dim_station_history`**, a Slowly Changing Dimension Type 2 for stations. Every time a station's **name, short name, location, capacity, or region** changes, it gets a new row (a *version*), with the dates it was valid.

| Table | Type | Question it answers |
|---|---|---|
| `dim_station` (existing, unchanged) | Type 1: the current details only | *"What is this station now?"* |
| **`dim_station_history`** (new) | **Type 2: every version, with valid dates** | *"What was this station **at the time**?"* For example, how many docks it had the week of a stockout |

Keeping both is a standard pattern: Type 1 for simple lookups, and Type 2 for point-in-time analysis.

**Nothing existing changes.** The fact tables, findings, forecast, dashboard, and DAG all keep working as they are. This only adds tables and tests.

---

## Why build it this way, and not with `dbt snapshot`

dbt's built-in **snapshots** are made for sources that **overwrite** themselves: each run, the snapshot saves whatever changed since the last run, so history only starts the day you begin snapshotting.

This project doesn't need that, because **the raw layer already keeps every daily `station_information` file** since October 27. So the full history can be **rebuilt from raw** at any time:
- The model is **deterministic and re-runnable.** A full build always produces the same history, which fits the course's "loads you can rerun" expectation.
- **No history is lost** if a build is skipped. The VM missing a day doesn't matter.
- It **covers the whole collection window,** not just from today.

**Limits to state on the slide:**
- Changes are only known to **daily precision**, since station information is pulled once a day.
- History before **October 27** is unknown.

---

## Step 1: Staging model with every daily snapshot

The existing `stg_station_information` keeps only the **latest** snapshot for each station. SCD2 needs **all** of them.

Create `dbt/divvy/models/staging/stg_station_information_snapshots.sql`:

```sql
-- One row per station per day it appeared in the station_information feed.
with snaps as (

    select
        r.file_name,
        r.file_last_modified                                  as snapshot_at,
        s.value                                               as st
    from {{ source('raw', 'station_information_raw') }} r,
         lateral flatten(input => r.raw:data:stations) s

)

select
    st:station_id::string                                     as station_id,
    snapshot_at,
    date_trunc('day', snapshot_at)                            as snapshot_date,
    st:short_name::string                                     as short_name,
    trim(st:name::string)                                     as station_name,
    round(st:lat::float, 5)                                   as lat,     -- ~1 m precision; avoids false "moves"
    round(st:lon::float, 5)                                   as lon,
    st:capacity::int                                          as capacity,
    st:region_id::string                                      as region_id,
    file_name
from snaps
where st:station_id is not null
-- if the feed was pulled more than once in a day, keep the last pull
qualify row_number() over (
    partition by st:station_id::string, date_trunc('day', snapshot_at)
    order by snapshot_at desc
) = 1
```

**Why round the coordinates:** tiny decimal differences in latitude and longitude between days would otherwise register as the station "moving" and create fake versions.

## Step 2: The SCD2 dimension

Create `dbt/divvy/models/marts/dim_station_history.sql`:

```sql
-- SCD Type 2: one row per version of each station.
-- A new version starts whenever a tracked attribute changes.

with snaps as (

    select
        *,
        md5(concat_ws('|',
            coalesce(short_name, ''),
            coalesce(station_name, ''),
            coalesce(to_varchar(lat), ''),
            coalesce(to_varchar(lon), ''),
            coalesce(to_varchar(capacity), ''),
            coalesce(region_id, '')
        ))                                                    as attr_hash
    from {{ ref('stg_station_information_snapshots') }}

),

flagged as (

    -- 1 when this day's attributes differ from the previous day's (or it's the first day)
    select
        *,
        iff(attr_hash = lag(attr_hash) over (partition by station_id order by snapshot_at), 0, 1)
                                                              as is_change
    from snaps

),

versioned as (

    -- a running count of changes gives each version a number (gaps-and-islands)
    select
        *,
        sum(is_change) over (
            partition by station_id order by snapshot_at
            rows between unbounded preceding and current row
        )                                                     as version_number
    from flagged

),

versions as (

    select
        station_id,
        version_number,
        min(snapshot_at)                                      as valid_from,
        max(snapshot_at)                                      as last_seen_in_version,
        count(*)                                              as days_in_version,
        -- attributes are identical within a version (same hash), so any_value is safe
        any_value(short_name)                                 as short_name,
        any_value(station_name)                               as station_name,
        any_value(lat)                                        as lat,
        any_value(lon)                                        as lon,
        any_value(capacity)                                   as capacity,
        any_value(region_id)                                  as region_id
    from versioned
    group by station_id, version_number

),

latest as (

    select max(snapshot_at) as max_snapshot_at from snaps

)

select
    md5(v.station_id || '|' || to_varchar(v.valid_from))      as station_version_key,
    v.station_id,
    v.version_number,
    v.short_name,
    v.station_name,
    v.lat,
    v.lon,
    v.capacity,
    v.region_id,
    v.valid_from,
    lead(v.valid_from) over (partition by v.station_id order by v.valid_from)
                                                              as valid_to,   -- null = still current
    lead(v.valid_from) over (partition by v.station_id order by v.valid_from) is null
                                                              as is_current,
    -- current version, but the station hasn't appeared in the feed for 36+ hours: removed
    (lead(v.valid_from) over (partition by v.station_id order by v.valid_from) is null
     and v.last_seen_in_version < dateadd('hour', -36, l.max_snapshot_at))
                                                              as is_removed,
    v.last_seen_in_version,
    v.days_in_version
from versions v
cross join latest l
```

**How it works:** it's the same **gaps-and-islands** technique as the stockout events. Each day's attributes are hashed and compared with the previous day's. A change starts a new "island," and a running sum numbers the versions. The hash makes the comparison cover every tracked attribute in one step.

**Handles a station changing back:** if a station goes from 15 docks to 19 and then back to 15, that's **three** versions, not two. A simple `GROUP BY attr_hash` would wrongly merge the first and third.

**Conventions:**
- `valid_to` is **exclusive**. A version applies from `valid_from` up to, but not including, `valid_to`.
- The current version has `valid_to = NULL`.
- For point-in-time joins, use `fact_time >= valid_from AND fact_time < COALESCE(valid_to, '9999-12-31')`.

## Step 3: Tests

Add to `dbt/divvy/models/staging/_staging.yml`, under `models:`:

```yaml
  - name: stg_station_information_snapshots
    description: One row per station per day it appeared in the station_information feed.
    columns:
      - name: station_id
        tests: [not_null]
      - name: snapshot_at
        tests: [not_null]
```

Add to `dbt/divvy/models/marts/_marts.yml`, under `models:`:

```yaml
  - name: dim_station_history
    description: >
      SCD Type 2 station dimension. One row per version of each station; a new version starts
      when name, short name, location, capacity, or region changes. valid_to is exclusive and
      null for the current version.
    columns:
      - name: station_version_key
        tests: [unique, not_null]
      - name: station_id
        tests:
          - not_null
          - relationships:
              to: ref('dim_station')
              field: station_id
      - name: valid_from
        tests: [not_null]
```

Then add two custom tests that check the SCD2 rules.

`dbt/divvy/tests/assert_station_history_one_current.sql`, where every station has exactly one current version:

```sql
select station_id, count_if(is_current) as current_versions
from {{ ref('dim_station_history') }}
group by station_id
having count_if(is_current) <> 1
```

`dbt/divvy/tests/assert_station_history_no_overlap.sql`, where each version ends exactly when the next one starts, with no gaps or overlaps:

```sql
with ordered as (
    select
        station_id,
        valid_from,
        valid_to,
        lead(valid_from) over (partition by station_id order by valid_from) as next_valid_from
    from {{ ref('dim_station_history') }}
)
select *
from ordered
where valid_to <= valid_from
   or (valid_to is not null and valid_to <> next_valid_from)
```

## Step 4: Build, test, and redeploy

1. **In the Workspace,** as **`DIVVY_ENGINEER`**, run on **dev**:
   ```
   --select stg_station_information_snapshots+ dim_station_history
   ```
   This builds both new models and runs their tests. Check for `ERROR=0`.
2. **Run a full Build on `prod`** (no selection).
3. **Redeploy the dbt project** so the Airflow DAG builds the new model every morning. Use the Connect → Deploy dbt project menu, **as `DIVVY_ENGINEER`**, and **select the existing `DIVVY_DBT`** rather than creating a new one. Confirm the owner:
   ```sql
   USE ROLE DIVVY_ENGINEER;
   SHOW DBT PROJECTS IN SCHEMA DIVVY.APP;
   ```
4. **Commit and push** the new files from **Changes.**

## Step 5: Check the results

```sql
USE ROLE DIVVY_ENGINEER;
USE WAREHOUSE DIVVY_WH;
USE SCHEMA DIVVY.PROD_MARTS;

-- 1. Overall: stations, versions, how many changed or were removed
SELECT COUNT(DISTINCT station_id)                       AS stations,
       COUNT(*)                                         AS versions,
       COUNT(DISTINCT IFF(version_number > 1, station_id, NULL)) AS stations_that_changed,
       COUNT_IF(is_removed)                             AS stations_removed,
       MIN(valid_from)                                  AS history_starts
FROM DIM_STATION_HISTORY;

-- 2. What changed: compare each version to the one before it
WITH v AS (
    SELECT *,
           LAG(station_name) OVER (PARTITION BY station_id ORDER BY valid_from) AS prev_name,
           LAG(capacity)     OVER (PARTITION BY station_id ORDER BY valid_from) AS prev_capacity,
           LAG(lat)          OVER (PARTITION BY station_id ORDER BY valid_from) AS prev_lat,
           LAG(lon)          OVER (PARTITION BY station_id ORDER BY valid_from) AS prev_lon,
           LAG(short_name)   OVER (PARTITION BY station_id ORDER BY valid_from) AS prev_short_name
    FROM DIM_STATION_HISTORY
)
SELECT COUNT_IF(station_name <> prev_name)                 AS name_changes,
       COUNT_IF(capacity <> prev_capacity)                 AS capacity_changes,
       COUNT_IF(lat <> prev_lat OR lon <> prev_lon)        AS location_changes,
       COUNT_IF(short_name <> prev_short_name)             AS short_name_changes
FROM v
WHERE version_number > 1;

-- 3. Example stations with the most versions
SELECT station_id, version_number, station_name, capacity, valid_from, valid_to, is_current
FROM DIM_STATION_HISTORY
WHERE station_id IN (
    SELECT station_id FROM DIM_STATION_HISTORY
    GROUP BY station_id ORDER BY COUNT(*) DESC LIMIT 3)
ORDER BY station_id, valid_from;
```

**What to expect:** most stations have **one version**, since station details rarely change over six weeks. Some will have capacity changes (docks added or removed), a few name corrections, and a handful of removals or new stations.

**If almost every station has many versions,** something unstable is being treated as a change, most likely the coordinates. Check query 2: if `location_changes` is very high, round to 4 decimals instead of 5 in the staging model.

## Step 6: The point-in-time join (a showcase query)

This is what SCD2 makes possible: each stockout is matched with the station's **capacity at the time it happened**, not its capacity today. Save it as `snowflake/queries/q_point_in_time_capacity.sql`:

```sql
-- Stockouts joined to the station version that was valid when each one started (SCD2 point-in-time join)
SELECT
    h.station_name,
    e.stockout_type,
    e.started_at,
    ROUND(e.duration_min) AS duration_min,
    h.capacity            AS capacity_at_the_time,
    d.capacity            AS capacity_today,
    h.version_number
FROM DIVVY.PROD_MARTS.FCT_STOCKOUT_EVENTS e
JOIN DIVVY.PROD_MARTS.DIM_STATION_HISTORY h
  ON  h.station_id = e.station_id
  AND e.started_at >= h.valid_from
  AND e.started_at <  COALESCE(h.valid_to, '9999-12-31'::TIMESTAMP_NTZ)
JOIN DIVVY.PROD_MARTS.DIM_STATION d
  ON  d.station_id = e.station_id
WHERE h.capacity IS DISTINCT FROM d.capacity     -- only stations whose capacity changed
ORDER BY e.started_at
LIMIT 50;
```

**Check that the join is correct:** every stockout should match **exactly one** version. This should return zero rows:

```sql
SELECT e.stockout_event_id, COUNT(h.station_version_key) AS matches
FROM DIVVY.PROD_MARTS.FCT_STOCKOUT_EVENTS e
LEFT JOIN DIVVY.PROD_MARTS.DIM_STATION_HISTORY h
  ON  h.station_id = e.station_id
  AND e.started_at >= h.valid_from
  AND e.started_at <  COALESCE(h.valid_to, '9999-12-31'::TIMESTAMP_NTZ)
GROUP BY e.stockout_event_id
HAVING COUNT(h.station_version_key) <> 1;
```

If it returns rows, they're stockouts from **before a station's first snapshot** (zero matches), most likely stations that appeared in the status feed before the information feed. That's an expected edge case. Note the count. For those rows, you'd fall back to `dim_station`.

---

## Troubleshooting

| Problem | Likely cause | Fix |
|---|---|---|
| `assert_station_history_one_current` fails | A station has two rows with the same `valid_from` (duplicate snapshot timestamps) | Check `stg_station_information_snapshots` for duplicate `station_id` + `snapshot_date` rows. The `qualify` should prevent them |
| Relationship test to `dim_station` fails | A station in the information feed isn't in `dim_station` | Unlikely, since `dim_station` is built from the same feed. Run a full Build so both are current |
| Thousands of location changes | Coordinate noise | Round to 4 decimals in staging |
| Airflow's build doesn't include the new model | dbt project not redeployed | Redeploy as `DIVVY_ENGINEER` (Step 4) |
