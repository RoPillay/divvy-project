# Airflow: Daily Pipeline Orchestration

This folder holds the Airflow project that runs the Divvy pipeline's **daily maintenance**: it refreshes the weather, checks that live station data is arriving, rebuilds the warehouse with dbt, and checks the results.

It's an [Astro CLI](https://www.astronomer.io/docs/astro/cli/overview) project, so it runs Airflow in Docker.

## What the DAG does

**DAG:** `divvy_daily` ([`dags/divvy_daily.py`](dags/divvy_daily.py))
**Schedule:** daily at **13:20 UTC (7:20 AM Chicago)**. Catchup is off, and only one run is allowed at a time.

```
refresh_weather ──► load_weather ──┐
                                   ├──► dbt_build_prod ──► quality_checks
check_raw_freshness ───────────────┘
```

| Task | What it does | Fails when |
|---|---|---|
| `refresh_weather` | Downloads Chicago hourly weather from the Open-Meteo archive (about 5 days behind real time) and uploads it to `gs://divvy-raw-srv/historical/weather/` as `weather_live_thru_YYYYMMDD.json` | Open-Meteo is unreachable or returns no data, or the upload is denied |
| `load_weather` | `COPY INTO DIVVY.RAW.WEATHER_RAW` from the Snowflake stage over the bucket. Files already loaded are skipped, so reruns are safe | Snowflake can't read the stage |
| `check_raw_freshness` | Checks how far behind the live station data in `DIVVY.RAW.STATION_STATUS_RAW` is | Data is **more than 2 hours** behind: the poller (Cloud Scheduler and Cloud Function) or the hourly Snowflake load task has stopped |
| `dbt_build_prod` | `EXECUTE DBT PROJECT DIVVY.APP.DIVVY_DBT ARGS = 'build --target prod'`, which runs every model and every test | Any model or test fails |
| `quality_checks` | Final checks on prod outputs: station-hour data under 3 hours old, weather under 8 days old, at least 1,500 stations, and a non-empty stockout fact table | Any check fails |

The build waits for **both** the weather load and the freshness check, so dbt never builds on stale or missing data. Each task retries once, after 5 minutes.

## Where it fits in the pipeline

| Part | Runs on | Schedule |
|---|---|---|
| Live poller (Cloud Scheduler + Cloud Function) → GCS | Google Cloud | Every minute |
| Raw loads (Snowflake tasks) | Snowflake | Hourly and daily |
| **This DAG:** weather, dbt build, checks | **Airflow in Docker on a laptop** | **Daily, while Airflow is running** |
| Forecast scoring (notebook) | Snowflake notebook | Manual, before using the dashboard |

**Ingestion doesn't depend on Airflow.** If Airflow isn't running, live data keeps collecting in the cloud, and the next run's full build catches up. In production, this DAG would move to a hosted service such as Astronomer or Cloud Composer, with only the connection settings changing.

## How it connects

| To | How | Credentials |
|---|---|---|
| **Snowflake** | Airflow connection `snowflake_divvy` | Service user `DIVVY_AIRFLOW_SVC` with the `DIVVY_ENGINEER` role, using **key-pair login** (`authenticator: SNOWFLAKE_JWT`). No password |
| **Google Cloud Storage** | `google-cloud-storage` client | **Application Default Credentials** from the laptop's `gcloud` login, mounted read-only into the containers. No service-account key file |
| **Open-Meteo** | Plain HTTPS | None. Free public API |

## Files

| File | Purpose |
|---|---|
| `dags/divvy_daily.py` | The DAG |
| `Dockerfile` | Pins the Astro Runtime (Airflow) version |
| `requirements.txt` | Python packages for the tasks |
| `docker-compose.override.yml` | Mounts `~/.config/gcloud` into the containers for Google credentials. Used only for a laptop |
| `.env.example` | Template for `.env`: the Snowflake connection, credential path, bucket, and dbt project name |
| `.gitignore` | Keeps `.env` and `include/keys/` out of Git |

**Not in the repo, on purpose:** `.env` (real settings) and `include/keys/airflow_rsa_key.p8` (the Snowflake private key).

## Running it

Full setup, including creating the Snowflake service user and deploying the dbt project, is in **`AIRFLOW_RUNBOOK.md`**. In short:

**Prerequisites:**
- Docker Desktop and the Astro CLI (`brew install astro`)
- the dbt project deployed in Snowflake as `DIVVY.APP.DIVVY_DBT` and **owned by `DIVVY_ENGINEER`**
- the service user `DIVVY_AIRFLOW_SVC` created with your public key
- `gcloud auth application-default login` run **on the laptop**, not in Cloud Shell

```bash
cd airflow
cp .env.example .env                     # then fill in the real account identifier
mkdir -p include/keys
cp ~/.divvy-airflow/airflow_rsa_key.p8 include/keys/
astro dev start                          # UI at http://localhost:8080
```

In the UI, unpause **`divvy_daily`** and click **Trigger**. All five tasks should turn green, which takes about 5–10 minutes, mostly the dbt build. To stop it, run `astro dev stop`.

## Notes and lessons learned

- **Snowflake connector 5.x needs `"authenticator": "SNOWFLAKE_JWT"`** in the connection's extra settings for key-pair login. Without it, the connector rejects the key with a "basic authenticator" error.
- **The dbt project object must be owned by `DIVVY_ENGINEER`.** A project deployed under `ACCOUNTADMIN` is invisible to the service user ("does not exist or not authorized"). Deploy and redeploy with the team role.
- **The deployed dbt project is a snapshot.** After changing a model in the Workspace, redeploy it, or this DAG keeps running the old version.
- **Only one `EXECUTE DBT PROJECT` can run at a time** on the same project object. That's why `max_active_runs=1`, and why you shouldn't run a Workspace Build at the same moment.
- **Open-Meteo can't be reached from Cloud Shell**, which is why the weather download runs here, on a laptop, instead of in Google Cloud.
- **Run a full build, not a partial one,** whenever new raw data has arrived. A partial `--select` build skips the dimension tables and breaks relationship tests. That's why this DAG always runs a full `build`.

## Evidence

Screenshots of successful runs, task logs, and the graph view are in [`../docs/screenshots/airflow/`](../docs/screenshots/airflow/).
