# Where and When Do Divvy Stations Run Out?

A cloud-native data pipeline that captures Chicago's Divvy bike-share station feed every minute, models it in Snowflake with dbt, measures where and when stations run empty or full, and forecasts which stations will run out in the next hour, so rebalancing crews can get there first.

**Team:** Sona Shah · Rohan Pillay · Varun Nair Rajeev · Rajeev Vishwamitra
**Course:** ADSP Cloud-Native Data Engineering, University of Chicago, Autumn 2026

![Architecture](docs/slides/pipeline_architecture.png)

---

## The Problem

**Who:** Lyft's Divvy operations team, the dispatchers and crews who move bikes between about 1,190 docked stations by truck.

**Why it matters:** an empty station means a rider can't start a trip; a full one means a rider can't end it. In six weeks of live data we measured **44,255 stockouts** of five minutes or more. Wacker Dr & Washington St, a busy Loop station by the L, had no bikes **29% of the time**, and only about **1 in 10** detected truck moves ended a stockout.

**What a good answer changes:** instead of reacting, crews get a ranked list of the stations most likely to run out in the next hour or two.

**Our questions:**
1. Where and when do stations run empty or full?
2. What drives it: time of day, the L, or weather?
3. Are crews reaching the stations that run out?
4. Can we tell crews which stations will run out next?

## Results at a Glance

| Question | Answer |
|---|---|
| Where and when? | **490 repeat-stockout stations** (41% of docked stations) hold **66% of all empty time**, concentrated at busy Loop and River North stations by the L and at Hyde Park stations near campus. A daily tide: near the L, stations fill by mid-morning (about 6% of the time full at 9–10 AM) and empty from evening into the night (9–11%); stations farther out do the opposite. |
| What drives it? | Time of day and location, not weather. Rain slightly *lowers* stockouts (4.8% vs. 5.1% of time empty), and weather added nothing to the forecast. |
| Are crews reaching them? | Rarely. **9.5%** of 651 detected truck moves ended a stockout, a median 30–60 minutes after it began. At the 14 stations that ran empty most often, **0 of 3,493** empty stockouts ended with a detected drop-off. |
| Can we warn crews? | Yes. Flagging the model's **top 25 stations each hour catches 43% of the next hour's new stockouts**, more than twice each station's usual pattern (19%), and 29% with a three-hour horizon. Probabilities are well calibrated. |

The full deck is in [`docs/slides/Divvy_Stockouts_Final_Deck.pdf`](docs/slides/Divvy_Stockouts_Final_Deck.pdf), and the diagrams used in this README are in [`docs/slides/`](docs/slides/).

---

## Data Sources

| Source | How we get it | Size or rate | Why it matters |
|---|---|---|---|
| **Divvy live station status** (GBFS) | Polled every minute by a Cloud Function into Cloud Storage, since Oct 26, 2026 | ~2,000 stations a minute · 1,440 files/day · 60,725 files · **43.2 GiB** · **126.3M readings** | The only record of station inventory over time. Divvy keeps no history |
| **Divvy station information** (GBFS) | Pulled daily by the same function | 43 daily snapshots · 2,088 stations | Locations, capacity, and station history (SCD Type 2) |
| **Divvy trip history** | Monthly zipped CSVs from Divvy's public S3 bucket | **37.3M trips**, Apr 2020 to Oct 2026 | Seasonality, demand, and the backfill check |
| **Open-Meteo weather** | Hourly archive API, back-filled to 2020, then refreshed daily by Airflow | 60,696 hours | Tests weather effects; forecast feature |
| **CTA L stations** | CTA GTFS static feed (`stops.txt`), one-time download | 11,138 stops → ~145 L stations | Distance from each Divvy station to the L |

**Big data:** the station feed is a real-time stream of about 2.9 million readings a day, collected continuously, plus 37 million historical trips.

**Right to use:**
- Divvy trip data and GBFS feeds are published by Lyft under the [Divvy Data License Agreement](https://divvybikes.com/data-license-agreement). Trip files: [divvy-tripdata.s3.amazonaws.com](https://divvy-tripdata.s3.amazonaws.com/index.html).
- Open-Meteo data is licensed under [CC BY 4.0](https://open-meteo.com/en/license); free for non-commercial use, with attribution.
- CTA GTFS data is provided under the [CTA developer terms of use](https://www.transitchicago.com/developers/terms/).

The data isn't included in this repo or the zip. Every source above is public: the Running It section shows how to collect and load it.

---

## Architecture

| Tool | Job |
|---|---|
| **Cloud Scheduler + Cloud Functions** | Ingest: poll the GBFS feed every minute (status) and daily (information), saving raw JSON untouched |
| **Cloud Storage** (`gs://divvy-raw-srv`) | Land raw data: the permanent, rebuildable record |
| **Snowflake** | Store, load, and query: a storage integration and stage over the bucket, hourly `COPY INTO` tasks, the warehouse, the forecast tables, and the dashboard |
| **dbt** (deployed as a Snowflake dbt project) | Transform and test: builds every layer from RAW up to SERVING and runs the tests on every build |
| **Airflow** (Astro CLI on a Compute Engine VM) | Orchestrate: every morning, refresh weather → load → check freshness → dbt build → quality checks → score the forecast |
| **Streamlit in Snowflake** | Serve: risk map and crew list, daily tide, station explorer, rebalancing |
| **MCP server + Claude** | Explore: six read-only tools so Claude can answer questions from the same tables |

Everything except the MCP server runs in Google Cloud and Snowflake, with no laptop involved. Divvy's live GBFS API serves as the operational source; we land it raw in Cloud Storage rather than keeping a separate Cloud SQL store. The MCP server runs locally alongside Claude Desktop, by design.

### Medallion Layers

| Layer | Schema | What it holds |
|---|---|---|
| Bronze | `RAW` | Data exactly as loaded: one row per poller file, JSON untouched; trips as text |
| Silver | `*_STAGING` | Cleaned and typed; repeat readings removed (71% of all readings); times in UTC |
| Silver enriched | `*_INTERMEDIATE` | Station state over time, distance to the L, trip-to-live station crosswalk, trip flows |
| Gold | `*_MARTS` | The star schema below |
| Platinum | `*_SERVING`, `ML` | Station profiles and station-hours, forecast features, backfill check, and the live forecast |

Dev and prod each have their own copy of every schema.

### Data Model

![Data model](docs/slides/data_model_star_schema.png)

| Table | Grain | Answers |
|---|---|---|
| `fct_station_snapshots` | One row per station report interval (36.3M) | The base for every rate |
| `fct_stockout_events` | One row per empty or full episode of 5+ minutes (44,255) | How often, and how long? |
| `fct_rebalancing_events` | One row per jump of 5+ bikes in 10 minutes, flicker removed (651) | Do crews reach stockouts? |
| `dim_station` | One row per station, current details (Type 1) | Where are the problems? |
| `dim_station_history` | One row per station version, `valid_from` to `valid_to` (**SCD Type 2**) | What did the station look like at the time? |
| `dim_time` | One row per UTC hour | When? (Chicago hour, weekday, commute period) |
| `dim_weather` | One row per UTC hour | Does weather matter? |

**Why SCD Type 2:** 37 of 2,088 stations changed during the window, mostly capacity. Canal St & Lake St had 16 docks on Oct 27 and has 36 now, so its early stockouts are judged against 16. History is rebuilt from the daily raw snapshots on every build, so it's fully re-runnable.

---

## Repository Layout


```
divvy-project/
├── README.md
├── ingestion/                    Google Cloud: the live poller and one-time historical uploads
│   ├── env.sh                    shared settings: project, region, bucket, service accounts, feed URLs
│   ├── setup.sh                  enables the Google Cloud APIs
│   ├── poller/                   Cloud Function source (main.py, requirements.txt)
│   ├── connectsnowflaketogcp.sh  lets Snowflake's service account read the bucket
│   ├── uploaddivvytriphistory.sh trip history, Apr 2020 onward → gs://…/historical/divvy_trips/
│   ├── uploadweatherhistory.sh   Open-Meteo hourly weather, 2020 onward → gs://…/historical/weather/
│   └── uploadcta.sh              CTA GTFS stops.txt → gs://…/historical/cta_gtfs/
├── snowflake/
│   ├── setup/                    run in order: 01 → 12 (warehouse, roles, integration, stage, raw tables, load tasks, service users)
│   ├── analysis/                 findings, EDA, reconciliation, performance, backfill, and SCD2 checks
│   └── queries/                  eight standalone showcase queries, each with a header (see its README)
├── dbt/divvy/                    the dbt project: staging → intermediate → marts → serving, plus tests
├── notebooks/
│   └── stockout_forecast.ipynb   forecast training and evaluation (daily scoring runs in Airflow)
├── airflow/                      Astro CLI project for the daily DAG (see airflow/README.md)
│   ├── dags/divvy_daily.py
│   ├── include/divvy_forecast.py scoring logic used by the score_forecast task
│   ├── .env.example              connection settings template (copy to .env)
│   └── docker-compose.override.yml.laptop   only for running Airflow on a laptop
├── apps/
│   ├── dashboard/streamlit_app.py   Streamlit in Snowflake dashboard
│   └── mcp_server/               MCP server for Claude Desktop (see its README)
└── docs/
    ├── slides/                   the final deck (PDF) and the diagrams used in this README
    └── screenshots/              evidence that each part runs (Airflow, VM, dashboard, MCP, dbt)
```

**Never committed:** `.env` files, private keys (`*.p8`), `target/` and `logs/` from dbt, and any data files.

---
## Running It

These steps build the whole pipeline from an empty Google Cloud project and Snowflake account. Running the live parts needs access to both; graders can see each part working in [`docs/screenshots/`](docs/screenshots/) and the recording.

**Prerequisites**
- A Google Cloud project with billing, and the `gcloud` CLI (Cloud Shell works for steps 1–3)
- A Snowflake account **on Google Cloud, `us-central1`** (same region as the bucket), with `ACCOUNTADMIN` for setup
- For Airflow: a Compute Engine VM (step 6), or a laptop with Docker Desktop and the [Astro CLI](https://www.astronomer.io/docs/astro/cli/overview)
- For the MCP server: Python 3.10+ and Claude Desktop

### 1. Configure the shared settings

Edit `ingestion/env.sh` with your project ID, region, bucket name, and the repo path, then load it in every new terminal:

```bash
source ingestion/env.sh
echo $PROJECT_ID $REGION $BUCKET     # all three should print
```

The feed URLs point to Divvy's GBFS 1.1 feeds (`gbfs.lyft.com/gbfs/1.1/chi/es/…`). The `/es/` path is the Spanish-language feed; station counts don't depend on language.

### 2. Start collecting live data (Google Cloud)

Enable the APIs (`ingestion/setup.sh`), create the bucket, and deploy the poller. The poller's service account can **only create** files, so it can never overwrite or delete collected data.

```bash
gcloud config set project $PROJECT_ID
gcloud services enable cloudfunctions.googleapis.com run.googleapis.com cloudbuild.googleapis.com \
  cloudscheduler.googleapis.com artifactregistry.googleapis.com storage.googleapis.com

# Bucket: private, one permission model for the whole bucket
gcloud storage buckets create gs://$BUCKET --location=$REGION \
  --uniform-bucket-level-access --public-access-prevention

# Poller identity: may add files, nothing else
gcloud iam service-accounts create divvy-poller-sa --display-name="Divvy poller"
gcloud storage buckets add-iam-policy-binding gs://$BUCKET \
  --member="serviceAccount:$POLLER_SA" --role="roles/storage.objectCreator"

# Deploy the Cloud Function (not public)
cd ingestion/poller
gcloud functions deploy divvy-poller --gen2 --region=$REGION --runtime=python312 \
  --source=. --entry-point=poll --trigger-http --no-allow-unauthenticated \
  --service-account=$POLLER_SA \
  --set-env-vars=BUCKET=$BUCKET,STATUS_URL=$STATUS_URL,INFO_URL=$INFO_URL
export FUNCTION_URL=$(gcloud functions describe divvy-poller --region=$REGION --format="value(serviceConfig.uri)")
cd ../..

# Scheduler identity, allowed to call the function
gcloud iam service-accounts create divvy-scheduler-sa
gcloud functions add-invoker-policy-binding divvy-poller --region=$REGION \
  --member="serviceAccount:$SCHED_SA"

# Every minute: station status. Daily at 4 AM Chicago: station information
gcloud scheduler jobs create http divvy-status-every-minute --location=$REGION \
  --schedule="* * * * *" --uri="${FUNCTION_URL}?feed=station_status" \
  --http-method=GET --oidc-service-account-email=$SCHED_SA
gcloud scheduler jobs create http divvy-info-daily --location=$REGION \
  --schedule="0 4 * * *" --time-zone="America/Chicago" \
  --uri="${FUNCTION_URL}?feed=station_information" \
  --http-method=GET --oidc-service-account-email=$SCHED_SA
```

**Check:** after a few minutes, files appear under `station_status/dt=YYYY-MM-DD/`. A full day has about 1,440.

```bash
gcloud storage ls gs://$BUCKET/station_status/dt=$(date -u +%Y-%m-%d)/ | wc -l
gcloud functions logs read divvy-poller --region=$REGION --limit=20
```

### 3. Upload the historical data (one time)

```bash
bash ingestion/uploaddivvytriphistory.sh   # ~80 monthly files, Apr 2020 → last month (run in Cloud Shell or Linux: uses GNU date)
bash ingestion/uploadcta.sh                # CTA stops.txt
bash ingestion/uploadweatherhistory.sh     # Open-Meteo, 2020 → ~6 days ago
```

**Open-Meteo times out from Cloud Shell**, so run the weather script on a laptop or VM, with `gcloud` signed in. On macOS, replace `date -u -d "-6 days"` with `date -u -v-6d`. After setup, the Airflow DAG refreshes the weather every day.

### 4. Set up Snowflake

Run the files in `snowflake/setup/` **in order**, in a Snowsight SQL worksheet. Each file says which role it needs at the top.

| File | What it creates |
|---|---|
| `01_warehouse_db_role.sql` | `DIVVY_WH` (X-Small, 60 s auto-suspend), the `DIVVY` database, and the `DIVVY_ENGINEER` team role |
| `02_resource_monitor.sql` | A monthly credit cap on the warehouse |
| `03_users.sql` | Teammate logins (set passwords privately) |
| `04_storage_integration.sql` | The GCS integration. **Then** copy `STORAGE_GCP_SERVICE_ACCOUNT` from its `DESC` output and grant it read access to the bucket: `export SNOWFLAKE_SA=<that account>; bash ingestion/connectsnowflaketogcp.sh` |
| `05_schemas_stage_formats.sql` | `RAW`, `APP`, `ML` schemas, the stage over the bucket, and file formats |
| `06_raw_tables_first_load.sql` | Raw tables for the live feeds, and the first `COPY INTO` |
| `07_check_data.sql` | Row counts and a look at the loaded JSON |
| `08_load_tasks.sql` | Tasks that load new files hourly (status, at :05) and daily (station information). `COPY INTO` skips files already loaded, so loads are safe to rerun |
| `09_trips_raw.sql`, `09_weather_raw.sql`, `09_cta_stops_raw.sql` | Raw tables and loads for the historical sources |
| `10_git_integration.sql` | Connects Snowflake to this GitHub repo, for the dbt Workspace |
| `11_service_users.sql` | `DIVVY_AIRFLOW_SVC` (key-pair login, team role) for Airflow |
| `12_mcp_reader.sql` | A read-only role and `DIVVY_MCP_SVC` for the MCP server |

> **Create everything as `DIVVY_ENGINEER`** unless the file says otherwise. Objects owned by `ACCOUNTADMIN` are invisible to the team role, and to Airflow, the dashboard, and the MCP server.

### 5. Build the warehouse with dbt

1. In Snowsight, create a **Workspace from this Git repository** (it uses the integration from file 10), and open `dbt/divvy/`.
2. With role `DIVVY_ENGINEER`, select Profile **`dev`** and run **Build**. Then select **`prod`** and run **Build**. `profiles.yml` has `account: 'not needed'` because dbt Projects on Snowflake use your Snowsight session.
3. **Deploy the project** (Connect → Deploy dbt project) as **`DIVVY.APP.DIVVY_DBT`**, still as `DIVVY_ENGINEER`. Airflow runs this deployed copy, so **redeploy after any model change**.

Use a **full Build** (no `--select`) whenever new raw data has arrived. A partial build skips the dimension tables and fails the relationship tests.

### 6. Schedule the pipeline with Airflow

The DAG (`airflow/dags/divvy_daily.py`) runs every day at **13:10 UTC (7:10 AM Chicago)**, after the hourly raw load:

```
refresh_weather ──► load_weather ──┐
                                   ├──► dbt_build_prod ──► quality_checks ──► score_forecast
check_raw_freshness ───────────────┘
```

It fails if live data is more than 2 hours behind, if any dbt test fails, or if the outputs don't pass the quality checks. `score_forecast` retrains the model and writes `DIVVY.ML.STOCKOUT_FORECAST_LATEST`, which the dashboard and the MCP server read.

**On a Compute Engine VM** (how this project runs it):

```bash
export ZONE=us-central1-a VM=divvy-airflow-vm
export VM_SA=divvy-airflow-vm-sa@${PROJECT_ID}.iam.gserviceaccount.com

# The VM's identity: may write (and overwrite) objects in the bucket, for the weather refresh
gcloud iam service-accounts create divvy-airflow-vm-sa --display-name="Divvy Airflow VM"
gcloud storage buckets add-iam-policy-binding gs://$BUCKET \
  --member="serviceAccount:$VM_SA" --role="roles/storage.objectUser"

gcloud compute instances create $VM --zone=$ZONE --machine-type=e2-standard-2 \
  --image-family=ubuntu-2404-lts-amd64 --image-project=ubuntu-os-cloud --boot-disk-size=30GB \
  --service-account=$VM_SA --scopes=cloud-platform

# Install Docker and the Astro CLI on the VM
gcloud compute ssh $VM --zone=$ZONE --command='curl -fsSL https://get.docker.com | sudo sh &&
  sudo usermod -aG docker $USER && curl -sSL install.astronomer.io | sudo bash -s'
```

Then, on your machine:
1. **Generate a key pair** for the Airflow service user, and put the public key in `snowflake/setup/11_service_users.sql` (run it as `ACCOUNTADMIN`):
   ```bash
   openssl genrsa 2048 | openssl pkcs8 -topk8 -inform PEM -out airflow_rsa_key.p8 -nocrypt
   openssl rsa -in airflow_rsa_key.p8 -pubout | grep -v "PUBLIC KEY" | tr -d '\n'; echo
   ```
2. **Create `airflow/.env`** from `.env.example`: fill in the account identifier (`ORGNAME-ACCOUNTNAME`), the project ID, and `DIVVY_DBT_PROJECT=DIVVY.APP.DIVVY_DBT`. **On the VM, delete the `GOOGLE_APPLICATION_CREDENTIALS` line**, since the VM's own service account is used instead.
3. **Copy the project and key to the VM, and start Airflow:**
   ```bash
   gcloud compute scp --recurse --zone=$ZONE airflow $VM:~/divvy-airflow
   gcloud compute ssh $VM --zone=$ZONE --command='mkdir -p ~/divvy-airflow/include/keys'
   gcloud compute scp --zone=$ZONE airflow_rsa_key.p8 $VM:~/divvy-airflow/include/keys/
   gcloud compute ssh $VM --zone=$ZONE --command='cd ~/divvy-airflow &&
     sudo chown 50000:0 include/keys/airflow_rsa_key.p8 && sudo chmod 600 include/keys/airflow_rsa_key.p8 &&
     astro dev start --no-browser'
   ```
   Airflow's containers run as user 50000, which is why the key is handed to that user.
4. **Open the UI** through an SSH tunnel, then go to http://localhost:8080, unpause **`divvy_daily`**, and click **Trigger**:
   ```bash
   gcloud compute ssh $VM --zone=$ZONE -- -N -L 8080:localhost:8080
   ```

**On a laptop instead:** rename `docker-compose.override.yml.laptop` to `docker-compose.override.yml` (it mounts your `gcloud` credentials into the containers), run `gcloud auth application-default login`, keep the `GOOGLE_APPLICATION_CREDENTIALS` line in `.env`, and run `astro dev start`. Run only one Airflow at a time, since two would start overlapping dbt builds.

### 7. Evaluate the forecast (optional)

`notebooks/stockout_forecast.ipynb` trains and evaluates the model on the last 7 days of data, split by time, against two baselines. Open it in a Snowsight Workspace on Container Runtime (compute pool `SYSTEM_COMPUTE_POOL_CPU`), with the session role set to `DIVVY_ENGINEER`, and run the cells in order. It writes `DIVVY.ML.FORECAST_RESULTS` and `DIVVY.ML.STOCKOUT_FORECAST_EVAL`. **Suspend the notebook service from the Workspace when you're done**, since it bills while it runs.

### 8. Open the dashboard

As `DIVVY_ENGINEER`, create a Streamlit app in Snowsight in **`DIVVY.APP`** with warehouse `DIVVY_WH`, paste in `apps/dashboard/streamlit_app.py`, and **Deploy**. Teammates with the role can open it, and **Share** grants access to others with Snowflake logins.

To run it locally instead: `pip install streamlit "snowflake-snowpark-python[pandas]" altair pydeck`, add a `.streamlit/secrets.toml` with a `[connections.snowflake]` section (your account, user, `authenticator = "externalbrowser"`, role, warehouse, and database), and run `streamlit run apps/dashboard/streamlit_app.py`.

### 9. Ask Claude through the MCP server

See [`apps/mcp_server/README.md`](apps/mcp_server/README.md).

### 10. Check that everything is current

```sql
USE ROLE DIVVY_ENGINEER;
USE WAREHOUSE DIVVY_WH;
SELECT (SELECT MAX(hour_utc)  FROM DIVVY.PROD_SERVING.SRV_STATION_HOUR)  AS station_data_through,
       (SELECT MAX(scored_at) FROM DIVVY.ML.STOCKOUT_FORECAST_LATEST)    AS forecast_made,
       (SELECT MAX(hour_utc)  FROM DIVVY.PROD_MARTS.DIM_WEATHER)         AS weather_through;
```

Station data should be within an hour or two of now, the forecast from this morning, and the weather about five days back.

### Shutting it down

```bash
gcloud scheduler jobs pause divvy-status-every-minute --location=$REGION
gcloud scheduler jobs pause divvy-info-daily --location=$REGION
gcloud compute instances stop divvy-airflow-vm --zone=us-central1-a
```

```sql
ALTER TASK DIVVY.RAW.LOAD_STATION_STATUS_HOURLY SUSPEND;
ALTER TASK DIVVY.RAW.LOAD_STATION_INFORMATION_DAILY SUSPEND;
ALTER USER DIVVY_AIRFLOW_SVC SET DISABLED = TRUE;
ALTER USER DIVVY_MCP_SVC SET DISABLED = TRUE;
```

---

## Key Queries

Eight standalone queries in [`snowflake/queries/`](snowflake/queries/), each runnable against prod, with a header explaining what it does and what to expect:

| File | Question | Technique |
|---|---|---|
| `q1_stockout_episodes.sql` | When did a station run empty or full, and for how long? | Gaps-and-islands (`LAG` change flags + running `SUM`) |
| `q2_hour_splitting.sql` | How are intervals divided into station-hours? | `LATERAL FLATTEN(ARRAY_GENERATE_RANGE)` with clipping |
| `q3_rebalancing_flicker_filter.sql` | Which jumps are trucks, and which are sensor flicker? | `LAG`/`LEAD` reversal matching, `ROLLUP` |
| `q4_rebalancing_vs_stockouts.sql` | Do truck moves end stockouts? | Time-window join between two fact tables, `QUALIFY` |
| `q5_commute_tide_rates.sql` | Time empty and full by commute period and nearness to the L | Weighted rates over the serving table |
| `q6_point_in_time_capacity.sql` | A station's capacity when each stockout happened | SCD2 point-in-time range join |
| `q7_station_crosswalk_coverage.sql` | How much trip history links to live stations, by year? | Cross-source join over 37M trips |
| `q8_backfill_drift.sql` | How well do trips alone track station counts? | Re-anchored running sums; cross-check of two methods |

---

## Proving the Numbers

Counts and totals reconcile at each step from source to warehouse (`snowflake/analysis/reconciliation.sql`):

| Check | Result |
|---|---|
| Bucket files vs. RAW rows | 1,440 = 1,440 per day |
| Raw readings vs. staged reports | 36,289,235 distinct raw reports vs. 36,289,211 staged; the 24 arrived after the build. 2,090 stations in both |
| Interval minutes vs. station-hour minutes | 126,476,044 = 126,476,044 (0.0000% difference) |
| Empty and full time captured in stockout events | 99.6% and 99.5%; the rest are stretches under 5 minutes |
| Trips, RAW vs. staging | 455 duplicate rows from overlapping files removed; nothing else |
| Spot check vs. the newest raw file | Identical values for three stations |
| SCD2 point-in-time join | 43,954 of 44,255 stockouts match exactly one version; 296 of the rest began before the station's first daily snapshot |

dbt tests run on every build: keys, uniqueness, relationships, accepted values, no negative counts, no mislabeled trip files, at most 60 minutes per station-hour, and exactly one current SCD2 version per station.

## Performance

- **9× smaller in Snowflake:** 43.2 GiB of raw JSON in GCS is 4.77 GB in the RAW table.
- **Repeats removed early:** 126.3M readings → 36.3M reports, so everything downstream works on 3.5× less data.
- **Incremental staging:** `stg_station_status` merges only newly arrived files.
- **No range join:** intervals are split into hours with `ARRAY_GENERATE_RANGE`.
- **Hourly loads, not per-minute:** each warehouse start bills at least 60 seconds, so per-minute loads would cost about 60× more.
- **Right-sized compute:** one X-Small warehouse, 60-second auto-suspend, a resource monitor, precomputed serving tables, and a 10-minute dashboard cache.
- **Known issue:** a one-day query on `fct_station_snapshots` scanned 30 of 30 micro-partitions, because the table isn't stored in time order. The fix is to sort or cluster it by `valid_from`.

---

## The Forecast

A gradient-boosted classifier (scikit-learn `HistGradientBoostingClassifier`) predicts, for each station and hour, whether it will spend 5+ minutes empty (or full) in the next hour. Features are known at prediction time: the station's current state, the last hour's trend, time of day, distance to the L, capacity, each station's usual pattern (computed out of fold to avoid leakage), and weather.

- **Evaluation:** trained on the earlier weeks and tested on the last 7 days, split by time.
- **Baselines:** persistence ("empty now means empty next hour") and each station's usual pattern for that hour.
- **New stockouts** (stations not yet empty): PR-AUC 0.32 vs. a 1.2% base rate. A 25-station list catches 43% of the next hour's new stockouts, 32% with a two-hour horizon, and 29% with three hours.
- **All stations:** PR-AUC 0.91 for empty and 0.88 for full. Predictions are calibrated to within about 3 points across the range.
- Weather added nothing at any lead time.

Airflow's `score_forecast` task retrains and writes `DIVVY.ML.STOCKOUT_FORECAST_LATEST` every morning. The dashboard and MCP server read it.

---

## Limitations and Next Steps

| Limitation | Next step |
|---|---|
| Six weeks of late fall only; November runs at about 45% of summer volume | Keep collecting through summer; retrain by season |
| Rebalancing detection is a lower bound (the backfill found big unexplained moves it missed 94% of the time) | Use Lyft's dispatch logs, or a multi-step detector |
| 22% of trip endpoints have no station (mostly e-bikes); trip files arrive monthly | Add e-bike locations to rebuild counts beyond a day |
| No pruning on the snapshot fact table | Sort or cluster by `valid_from` |
| No separate Cloud SQL store; Airflow on one VM; MCP server local | Current station state in Cloud SQL; managed Airflow; hosted MCP |
| The forecast used actual next-hour weather, not a weather forecast | Retest with real forecasts and summer storms |

---

## Acknowledgments

Station and trip data courtesy of Lyft Bikes and Scooters, LLC (Divvy). Weather data by [Open-Meteo.com](https://open-meteo.com/) (CC BY 4.0). Transit data courtesy of the Chicago Transit Authority. This project is for educational, non-commercial use.
