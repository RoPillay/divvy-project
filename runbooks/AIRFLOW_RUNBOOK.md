# Airflow DAG Runbook

This adds orchestration, the third tool from class. One Airflow DAG runs the daily maintenance that has been done by hand so far:

```
refresh_weather ──► load_weather ──┐
                                   ├──► dbt_build_prod ──► quality_checks
check_raw_freshness ───────────────┘
```

| Task | What it does | Why |
|---|---|---|
| `refresh_weather` | Downloads the latest Open-Meteo archive and uploads it to `gs://divvy-raw-srv/historical/weather/` with a dated file name | This replaces the manual Mac download. It runs on a laptop, which can reach Open-Meteo, unlike Cloud Shell |
| `load_weather` | `COPY INTO DIVVY.RAW.WEATHER_RAW`, which loads only new files | Gets the new weather file into the raw layer |
| `check_raw_freshness` | Fails if the live station data is more than 2 hours behind | Catches a stopped poller or a stopped Snowflake load task **before** building on stale data |
| `dbt_build_prod` | `EXECUTE DBT PROJECT ... build --target prod` | A full build: all models plus all tests. A failing test fails this task |
| `quality_checks` | A few final checks on prod: fresh data, weather coverage, row counts | Confirms the build produced sensible output |

**Where it runs:** on a laptop with **Docker**, using the **Astro CLI**, the same setup as your Redfin project. It runs **once a day at 13:00 UTC** (7 AM Chicago). For the class, a few successful runs plus screenshots are enough. It doesn't have to stay running until December 11.

**What it logs in with:**
- **Snowflake:** a dedicated service user, `DIVVY_AIRFLOW_SVC`, with the team role (it needs to load data and run dbt) and key-pair login. No password.
- **Google Cloud:** your own Google login, through Application Default Credentials. No key file. This is the same approach that worked around the service-account-key block in the Redfin project.

**Before you start:** the Snowflake account is upgraded or still active, Docker Desktop is installed and running, and you have the Astro CLI (`brew install astro`).

---

## Step 1: Deploy the dbt project as a Snowflake object

Airflow can't click **Build** in the Workspace. It needs a **dbt project object**: a deployed copy of the project that SQL can run with `EXECUTE DBT PROJECT`.

**In the Workspace,** as `DIVVY_ENGINEER`:
1. Open any file in `dbt/divvy/`.
2. At the top right, open the **Connect** menu (next to the dbt controls) and choose **Deploy dbt project**. The wording may differ slightly.
3. Fill in:
   - **Database:** `DIVVY`
   - **Schema:** `APP`
   - **Name:** `DIVVY_DBT`
4. Deploy.

**Check it, and run it once by hand:**

```sql
USE ROLE DIVVY_ENGINEER;
USE WAREHOUSE DIVVY_WH;

SHOW DBT PROJECTS IN SCHEMA DIVVY.APP;

EXECUTE DBT PROJECT DIVVY.APP.DIVVY_DBT ARGS = 'build --target prod';
```

The `EXECUTE` should finish with the same result as a Workspace Build: all tests passing, with one weather warning.

> **The deployed project is a snapshot.** If you change a model in the Workspace afterward, **deploy again**, or Airflow keeps running the old version.

> **Only one `EXECUTE DBT PROJECT` can run on the same project object at a time.** Don't run a Workspace Build at the same moment the DAG runs.

---

## Step 2: Create the Airflow service user (as `ACCOUNTADMIN`)

**1. Generate a key pair on the laptop that will run Airflow** (Terminal). This key is separate from the MCP and dashboard keys:

```bash
mkdir -p ~/.divvy-airflow && cd ~/.divvy-airflow
openssl genrsa 2048 | openssl pkcs8 -topk8 -inform PEM -out airflow_rsa_key.p8 -nocrypt
openssl rsa -in airflow_rsa_key.p8 -pubout -out airflow_rsa_key.pub
chmod 600 airflow_rsa_key.p8
grep -v "PUBLIC KEY" airflow_rsa_key.pub | tr -d '\n'; echo
```

Copy the one-line public key that the last command prints.

**2. Create the user:**

```sql
USE ROLE ACCOUNTADMIN;

CREATE USER IF NOT EXISTS DIVVY_AIRFLOW_SVC
  TYPE = SERVICE
  DEFAULT_ROLE = DIVVY_ENGINEER
  DEFAULT_WAREHOUSE = DIVVY_WH
  RSA_PUBLIC_KEY = 'PASTE-THE-ONE-LINE-PUBLIC-KEY-HERE';

GRANT ROLE DIVVY_ENGINEER TO USER DIVVY_AIRFLOW_SVC;

DESC USER DIVVY_AIRFLOW_SVC;    -- RSA_PUBLIC_KEY_FP should be filled in
```

**Why the team role, not read-only:** this user needs to load data (`COPY INTO`) and run dbt, which writes tables. The MCP and dashboard users stay read-only.

---

## Step 3: Let Airflow write to the bucket (Google login)

On the same laptop, sign in to Google Cloud as yourself and create Application Default Credentials:

```bash
gcloud auth application-default login
gcloud auth application-default set-quota-project divvy-project-512716
ls ~/.config/gcloud/application_default_credentials.json
```

The file should exist. Airflow will read it from inside Docker (Step 5).

**Your Google account needs permission to add files to `divvy-raw-srv`.** The project Owner and Editors already have it. If a teammate runs Airflow, they use their own login the same way.

---

## Step 4: Create the Astro project

```bash
mkdir -p ~/divvy-airflow && cd ~/divvy-airflow
astro dev init
```

This creates `dags/`, `include/`, `requirements.txt`, `Dockerfile`, and `.env`. Then:

**`requirements.txt`**, replacing its contents:

```
apache-airflow-providers-snowflake
google-cloud-storage
requests
```

**Copy the Snowflake key into the project.** The `include/` folder is visible inside Docker:

```bash
mkdir -p include/keys
cp ~/.divvy-airflow/airflow_rsa_key.p8 include/keys/
```

**Make sure the key and secrets never reach GitHub.** Add these lines to `.gitignore`:

```
include/keys/
.env
```

Astro's default `.gitignore` already lists `.env`. Add the line only if it's missing.

---

## Step 5: Connections and credentials

**`.env`** (in `~/divvy-airflow`). This defines the Snowflake connection and points Google's library at your credentials. Replace `ORGNAME-ACCOUNTNAME` with the value of `SNOWFLAKE_ACCOUNT` in `env.sh`:

```bash
AIRFLOW_CONN_SNOWFLAKE_DIVVY='{"conn_type": "snowflake", "login": "DIVVY_AIRFLOW_SVC", "schema": "RAW", "extra": {"account": "ORGNAME-ACCOUNTNAME", "warehouse": "DIVVY_WH", "database": "DIVVY", "role": "DIVVY_ENGINEER", "private_key_file": "/usr/local/airflow/include/keys/airflow_rsa_key.p8"}}'
GOOGLE_APPLICATION_CREDENTIALS=/usr/local/airflow/gcloud/application_default_credentials.json
GOOGLE_CLOUD_PROJECT=divvy-project-512716
DIVVY_BUCKET=divvy-raw-srv
DIVVY_DBT_PROJECT=DIVVY.APP.DIVVY_DBT
```

Keep the `AIRFLOW_CONN_...` value on **one line**, wrapped in single quotes.

**`docker-compose.override.yml`** (create it in `~/divvy-airflow`). This makes your Google credentials available inside the Airflow containers, read-only:

```yaml
services:
  scheduler:
    volumes:
      - ${HOME}/.config/gcloud:/usr/local/airflow/gcloud:ro
  dag-processor:
    volumes:
      - ${HOME}/.config/gcloud:/usr/local/airflow/gcloud:ro
  triggerer:
    volumes:
      - ${HOME}/.config/gcloud:/usr/local/airflow/gcloud:ro
```

> If `astro dev start` complains that `dag-processor` isn't a service, your Astro version runs Airflow 2. Delete the `dag-processor` block and keep `scheduler` and `triggerer`. If it complains about `webserver` vs. `api-server`, it doesn't matter here: tasks run in the scheduler.

---

## Step 6: The DAG

Save as `~/divvy-airflow/dags/divvy_daily.py`, and also in the team repo as `airflow/dags/divvy_daily.py`.

```python
"""Daily Divvy pipeline: weather refresh, raw freshness check, prod dbt build, quality checks."""
import json
import os
from datetime import timedelta

import pendulum

try:  # Airflow 3
    from airflow.sdk import dag, task
except ImportError:  # Airflow 2
    from airflow.decorators import dag, task

SNOWFLAKE_CONN = "snowflake_divvy"
BUCKET = os.environ.get("DIVVY_BUCKET", "divvy-raw-srv")
DBT_PROJECT = os.environ.get("DIVVY_DBT_PROJECT", "DIVVY.APP.DIVVY_DBT")


def _sf():
    from airflow.providers.snowflake.hooks.snowflake import SnowflakeHook
    return SnowflakeHook(snowflake_conn_id=SNOWFLAKE_CONN)


@dag(
    dag_id="divvy_daily",
    description="Refresh weather, check raw freshness, build dbt prod, run quality checks",
    schedule="0 13 * * *",                       # 13:00 UTC = 7 AM Chicago
    start_date=pendulum.datetime(2026, 12, 1, tz="UTC"),
    catchup=False,
    max_active_runs=1,                           # never overlap dbt runs
    default_args={"retries": 1, "retry_delay": timedelta(minutes=5)},
    tags=["divvy"],
)
def divvy_daily():

    @task
    def refresh_weather() -> str:
        """Download recent Open-Meteo history (archive runs ~5 days behind) and upload it to GCS."""
        import requests
        from google.cloud import storage

        end = pendulum.now("UTC").date().subtract(days=5)
        start = pendulum.date(2026, 10, 20)       # covers the live window; older years are already loaded
        url = ("https://archive-api.open-meteo.com/v1/archive"
               "?latitude=41.8781&longitude=-87.6298"
               f"&start_date={start}&end_date={end}"
               "&hourly=temperature_2m,precipitation,rain,snowfall,"
               "wind_speed_10m,wind_direction_10m,weather_code&timezone=UTC")
        resp = requests.get(url, timeout=120)
        resp.raise_for_status()
        data = resp.json()
        hours = len(data.get("hourly", {}).get("time", []))
        if hours == 0:
            raise ValueError("Open-Meteo returned no hourly data")

        blob_name = f"historical/weather/weather_live_thru_{end.strftime('%Y%m%d')}.json"
        storage.Client().bucket(BUCKET).blob(blob_name).upload_from_string(
            json.dumps(data), content_type="application/json")
        print(f"Uploaded gs://{BUCKET}/{blob_name} with {hours} hours, through {end}")
        return blob_name

    @task
    def load_weather(blob_name: str) -> list:
        """Load any new weather files into RAW (COPY INTO skips files already loaded)."""
        result = _sf().get_records("""
            COPY INTO DIVVY.RAW.WEATHER_RAW (RAW, FILE_NAME)
            FROM (SELECT $1, METADATA$FILENAME FROM @DIVVY.RAW.DIVVY_GCS_STAGE/historical/weather/)
            PATTERN = '.*[.]json'
            FILE_FORMAT = (FORMAT_NAME = 'DIVVY.RAW.JSON_FF')
        """)
        print(f"COPY INTO result for {blob_name}: {result}")
        return [list(r) for r in result]

    @task
    def check_raw_freshness() -> int:
        """Fail if live station data is more than 2 hours behind (poller or load task stopped)."""
        minutes_behind = _sf().get_first("""
            SELECT DATEDIFF('minute', MAX(FILE_LAST_MODIFIED),
                            CONVERT_TIMEZONE('UTC', CURRENT_TIMESTAMP())::TIMESTAMP_NTZ)
            FROM DIVVY.RAW.STATION_STATUS_RAW
        """)[0]
        print(f"Raw station data is {minutes_behind} minutes behind")
        if minutes_behind is None or minutes_behind > 120:
            raise ValueError(f"Raw station data is stale: {minutes_behind} minutes behind. "
                             "Check the Cloud Scheduler job and the LOAD_STATION_STATUS_HOURLY task.")
        return int(minutes_behind)

    @task(execution_timeout=timedelta(minutes=45))
    def dbt_build_prod() -> None:
        """Full prod build (all models and tests) via the deployed dbt project object."""
        _sf().run(f"EXECUTE DBT PROJECT {DBT_PROJECT} ARGS = 'build --target prod'")
        print("dbt build --target prod finished")

    @task
    def quality_checks() -> dict:
        """Final sanity checks on prod outputs."""
        sf = _sf()
        checks = {
            "station_hours_hours_behind": sf.get_first("""
                SELECT DATEDIFF('hour', MAX(hour_utc),
                                CONVERT_TIMEZONE('UTC', CURRENT_TIMESTAMP())::TIMESTAMP_NTZ)
                FROM DIVVY.PROD_SERVING.SRV_STATION_HOUR""")[0],
            "weather_days_behind": sf.get_first("""
                SELECT DATEDIFF('day', MAX(hour_utc),
                                CONVERT_TIMEZONE('UTC', CURRENT_TIMESTAMP())::TIMESTAMP_NTZ)
                FROM DIVVY.PROD_MARTS.DIM_WEATHER""")[0],
            "stations": sf.get_first("SELECT COUNT(*) FROM DIVVY.PROD_MARTS.DIM_STATION")[0],
            "stockout_events": sf.get_first("SELECT COUNT(*) FROM DIVVY.PROD_MARTS.FCT_STOCKOUT_EVENTS")[0],
        }
        print(json.dumps(checks, indent=2, default=str))

        problems = []
        if checks["station_hours_hours_behind"] is None or checks["station_hours_hours_behind"] > 3:
            problems.append("srv_station_hour is more than 3 hours behind")
        if checks["weather_days_behind"] is None or checks["weather_days_behind"] > 8:
            problems.append("dim_weather is more than 8 days behind")
        if (checks["stations"] or 0) < 1500:
            problems.append("dim_station has fewer than 1,500 stations")
        if (checks["stockout_events"] or 0) == 0:
            problems.append("fct_stockout_events is empty")
        if problems:
            raise ValueError("Quality checks failed: " + "; ".join(problems))
        return checks

    blob = refresh_weather()
    loaded = load_weather(blob)
    fresh = check_raw_freshness()
    build = dbt_build_prod()
    [loaded, fresh] >> build >> quality_checks()


divvy_daily()
```

**Design choices to mention in the presentation:**
- **`max_active_runs=1`** keeps two dbt builds from ever overlapping. Snowflake allows only one run at a time on the same project.
- **The freshness check runs in parallel with the weather tasks,** and the build waits for both, so dbt never builds on stale or missing data.
- **The weather file name includes its end date,** so each day's download is a new file. `COPY INTO` skips files it has already loaded, which makes reruns safe.
- **A failing dbt test fails the run.** `EXECUTE DBT PROJECT` returns an error when the build fails, so Airflow marks the task red and retries once.

---

## Step 7: Start Airflow and run the DAG

```bash
cd ~/divvy-airflow
astro dev start
```

The first start takes a few minutes while it builds the image. When it's ready, open **http://localhost:8080**. Astro prints the address. The login is `admin` / `admin`, if asked.

1. Find **`divvy_daily`** in the DAG list and **unpause** it with the toggle.
2. Click **Trigger** (the ▶ button) to run it now, instead of waiting for 13:00 UTC.
3. Open the run's **Graph** view. All five tasks should turn green. The `dbt_build_prod` task takes the longest, a few minutes.
4. Click a task, then **Logs**, to see what it printed. For example, `refresh_weather` shows the file it uploaded, and `quality_checks` shows the four numbers.

**Check the results in Snowflake:**

```sql
SELECT FILE_NAME, LOADED_AT FROM DIVVY.RAW.WEATHER_RAW ORDER BY LOADED_AT DESC LIMIT 3;
SELECT MAX(hour_utc) FROM DIVVY.PROD_MARTS.DIM_WEATHER;
```

The newest file should be `historical/weather/weather_live_thru_YYYYMMDD.json`, and the weather should reach about five days ago.

**To stop Airflow:** `astro dev stop`. The DAG only runs while Airflow is running on the laptop.

---

## Step 8: Evidence for grading

The grader won't be able to open your local Airflow, so capture it:
- **Graph view** of a successful run, with all tasks green
- **Grid view** showing several successful daily runs. Trigger it on two or three different days
- **A task log** for `dbt_build_prod` showing the build finished, and for `quality_checks` showing the numbers
- **Optionally, a failed run:** for example, pause the poller's scheduler briefly, so `check_raw_freshness` fails with its "stale data" message. That's a nice way to show the DAG catches problems. Remember to resume it right away

Save these to `docs/screenshots/airflow/` in the repo, and copy `dags/divvy_daily.py`, `requirements.txt`, and `docker-compose.override.yml` into `airflow/`. **Don't copy** `.env` or `include/keys/`.

---

## Troubleshooting

| Problem | Likely cause | Fix |
|---|---|---|
| DAG doesn't appear in the UI | Python error in the file | Run `astro dev run dags list-import-errors` (or check the **Import errors** banner in the UI) |
| `refresh_weather`: `DefaultCredentialsError` | Google credentials not visible in the container | Check that `~/.config/gcloud/application_default_credentials.json` exists, the `docker-compose.override.yml` volume path is right, and run `astro dev restart` |
| `refresh_weather`: 403 on upload | Your Google account can't write to the bucket | Use an Owner or Editor account. Redo Step 3 |
| `refresh_weather`: timeout from Open-Meteo | The laptop's network blocks it, or the API is slow | Retry. It runs on the laptop, which reached Open-Meteo before |
| Snowflake task: `JWT token is invalid` | Public key not set correctly on `DIVVY_AIRFLOW_SVC` | Redo Step 2's `grep ... tr -d '\n'` and `ALTER USER DIVVY_AIRFLOW_SVC SET RSA_PUBLIC_KEY = '...';` |
| Snowflake task: `private_key_file` not found | Key not in `include/keys/` or wrong file name | `ls include/keys/`, then compare with the path in `.env` |
| Snowflake task: connection `snowflake_divvy` not found | `.env` line broken | It must be one line, wrapped in single quotes. Run `astro dev restart` after editing `.env` |
| `dbt_build_prod`: `DBT PROJECT ... does not exist` | Project not deployed, or a different name | Redo Step 1. Check with `SHOW DBT PROJECTS IN SCHEMA DIVVY.APP;` |
| `dbt_build_prod` fails on a test | Real data problem, for example a new station not yet in the information feed | Read the task log. It's the same error you'd see in the Workspace. Fix it there, **redeploy the project** (Step 1), then rerun the task |
| `check_raw_freshness` fails | Poller or the hourly load task stopped | `gcloud scheduler jobs list --location=us-central1` and `SHOW TASKS IN SCHEMA DIVVY.RAW;` |
| `quality_checks`: weather is more than 8 days behind | `load_weather` didn't load, or the archive was slow to update | Check the `load_weather` log, and the newest `FILE_NAME` in `WEATHER_RAW` |

---

## After the project

- `astro dev stop` (or `astro dev kill` to remove the containers)
- `ALTER USER DIVVY_AIRFLOW_SVC SET DISABLED = TRUE;`
- Delete `~/.divvy-airflow/` and `~/divvy-airflow/include/keys/` when the class is over
