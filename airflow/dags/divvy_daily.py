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