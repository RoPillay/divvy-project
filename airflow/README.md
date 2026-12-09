# Airflow: Daily Pipeline Orchestration

This folder is the Airflow project that runs the pipeline's daily work. Every morning it refreshes the weather, checks that live station data is arriving, rebuilds the warehouse with dbt, checks the results, and scores the next-hour stockout forecast.

It's an [Astro CLI](https://www.astronomer.io/docs/astro/cli/overview) project that runs Airflow in Docker on a small **Compute Engine VM** in the team's Google Cloud project. It runs whether or not anyone's laptop is on.

## What the DAG does

**DAG:** `divvy_daily` ([`dags/divvy_daily.py`](dags/divvy_daily.py))
**Schedule:** daily at **13:20 UTC (7:20 AM Chicago)**, after the hourly raw load at :05. Catchup is off, and only one run is allowed at a time.

```
refresh_weather ──► load_weather ──┐
                                   ├──► dbt_build_prod ──► quality_checks ──► score_forecast
check_raw_freshness ───────────────┘
```

| Task | What it does | Fails when |
|---|---|---|
| `refresh_weather` | Downloads Chicago hourly weather from the Open-Meteo archive (about 5 days behind real time) and uploads it to `gs://divvy-raw-srv/historical/weather/` as `weather_live_thru_YYYYMMDD.json` | Open-Meteo is unreachable or returns no data, or the upload is denied |
| `load_weather` | `COPY INTO DIVVY.RAW.WEATHER_RAW` from the stage over the bucket. Files already loaded are skipped, so reruns are safe | Snowflake can't read the stage |
| `check_raw_freshness` | Checks how far behind the live station data in `DIVVY.RAW.STATION_STATUS_RAW` is | Data is **more than 2 hours** behind, meaning the poller or the hourly load task has stopped |
| `dbt_build_prod` | `EXECUTE DBT PROJECT DIVVY.APP.DIVVY_DBT ARGS = 'build --target prod'`, which runs every model and every test | Any model or test fails |
| `quality_checks` | Final checks on prod: station-hours under 3 hours old, weather under 8 days old, at least 1,500 stations, and a non-empty stockout fact table | Any check fails |
| `score_forecast` | Retrains the forecast on every labeled station-hour ([`include/divvy_forecast.py`](include/divvy_forecast.py), the same logic as the notebook's live-scoring cell) and writes the next-hour forecast to `DIVVY.ML.STOCKOUT_FORECAST_LATEST` | The features table can't be read, or the write fails |

The build waits for **both** the weather load and the freshness check, so dbt never builds on stale or missing data. The forecast runs only after the quality checks pass. Each task retries once, after 5 minutes.

## Where it fits in the pipeline

| Part | Runs on | Schedule |
|---|---|---|
| Live poller (Cloud Scheduler + Cloud Function) → GCS | Google Cloud | Every minute |
| Raw loads (Snowflake tasks) | Snowflake | Hourly at :05, and daily |
| **This DAG:** weather, dbt build, checks, forecast | **Airflow on the Compute Engine VM** | **Daily, 13:20 UTC** |
| Dashboard and MCP server | Streamlit in Snowflake; MCP server local, next to Claude Desktop | On demand. Both read the forecast this DAG writes |

**Ingestion doesn't depend on Airflow.** If the VM is stopped, live data keeps collecting in the cloud, and the next run's full build catches up.

## How it connects

| To | How | Credentials |
|---|---|---|
| **Snowflake** | Airflow connection `snowflake_divvy`, set in `.env` | Service user `DIVVY_AIRFLOW_SVC` with the `DIVVY_ENGINEER` role, using **key-pair login** (`authenticator: SNOWFLAKE_JWT`). No password |
| **Google Cloud Storage** | `google-cloud-storage` client | The **VM's attached service account**, `divvy-airflow-vm-sa`, picked up automatically. No key file |
| **Open-Meteo** | Plain HTTPS | None. Free public API |

The VM's service account has two roles: `roles/storage.objectUser` on the bucket and `roles/logging.logWriter`. It needs `objectUser`, not `objectCreator`, because a rerun overwrites that day's weather file, which requires delete permission.

## The VM

| Setting | Value |
|---|---|
| Name and zone | `divvy-airflow-vm`, `us-central1-a` |
| Machine | `e2-standard-2` (2 vCPUs, 8 GB), Ubuntu 24.04, 30 GB disk |
| Cost | About $1.60 a day while running |
| Network | No firewall rule for port 8080. The Airflow UI is reached only through an SSH tunnel |

8 GB is enough for `score_forecast`, which trains on every labeled station-hour in memory.

## Files

| File | Purpose |
|---|---|
| `dags/divvy_daily.py` | The DAG |
| `include/divvy_forecast.py` | The forecast scoring logic used by `score_forecast` |
| `Dockerfile` | Pins the Astro Runtime (Airflow 3) version |
| `requirements.txt` | Python packages for the tasks |
| `.env.example` | Template for `.env`: the Snowflake connection, bucket, and dbt project name |
| `.gitignore` | Keeps `.env` and `include/keys/` out of Git |
| `docker-compose.override.yml.laptop` | Only for running on a laptop: mounts local `gcloud` credentials. Not used on the VM |

**Not in the repo, on purpose:** `.env` (real settings) and `include/keys/airflow_rsa_key.p8` (the Snowflake private key).

## Running it

**Before you start:**
- The dbt project is deployed as `DIVVY.APP.DIVVY_DBT` and **owned by `DIVVY_ENGINEER`** (main README, Step 3).
- You have the `gcloud` CLI on your machine.

Set these in every new terminal:

```bash
export PROJECT_ID=divvy-project-512716
export ZONE=us-central1-a
export VM=divvy-airflow-vm
export VM_SA=divvy-airflow-vm-sa@${PROJECT_ID}.iam.gserviceaccount.com
gcloud config set project $PROJECT_ID
```

### 1. Create the Snowflake service user

Generate a key pair:

```bash
mkdir -p ~/.divvy-airflow && cd ~/.divvy-airflow
openssl genrsa 2048 | openssl pkcs8 -topk8 -inform PEM -out airflow_rsa_key.p8 -nocrypt
openssl rsa -in airflow_rsa_key.p8 -pubout -out airflow_rsa_key.pub
chmod 600 airflow_rsa_key.p8
grep -v "PUBLIC KEY" airflow_rsa_key.pub | tr -d '\n'; echo
```

Paste the printed public key into `snowflake/setup/11_service_users.sql` and run it in Snowflake. `DESC USER DIVVY_AIRFLOW_SVC` should show an `RSA_PUBLIC_KEY_FP`. **Never commit the `.p8` file.** It works like a password.

### 2. Create the VM and its service account

```bash
gcloud iam service-accounts create divvy-airflow-vm-sa --display-name="Divvy Airflow VM"
gcloud storage buckets add-iam-policy-binding gs://divvy-raw-srv \
  --member="serviceAccount:$VM_SA" --role="roles/storage.objectUser"
gcloud projects add-iam-policy-binding $PROJECT_ID \
  --member="serviceAccount:$VM_SA" --role="roles/logging.logWriter"

gcloud compute instances create $VM --zone=$ZONE \
  --machine-type=e2-standard-2 \
  --image-family=ubuntu-2404-lts-amd64 --image-project=ubuntu-os-cloud \
  --boot-disk-size=30GB --service-account=$VM_SA --scopes=cloud-platform
```

Check that the VM can reach Open-Meteo and Snowflake before going further:

```bash
gcloud compute ssh $VM --zone=$ZONE --command='
  curl -sS --max-time 30 "https://archive-api.open-meteo.com/v1/archive?latitude=41.88&longitude=-87.63&start_date=2026-11-01&end_date=2026-11-02&hourly=temperature_2m" | head -c 150; echo
  curl -sS --max-time 15 -o /dev/null -w "%{http_code}\n" https://app.snowflake.com'
```

### 3. Install Docker and the Astro CLI (on the VM)

```bash
gcloud compute ssh $VM --zone=$ZONE
curl -fsSL https://get.docker.com | sudo sh
sudo usermod -aG docker $USER
sudo systemctl enable --now docker
curl -sSL install.astronomer.io | sudo bash -s
exit
```

Log out and back in so the `docker` group applies.

### 4. Copy the project and the key to the VM

From the repo root:

```bash
gcloud compute scp --recurse --zone=$ZONE airflow $VM:~/divvy-airflow
gcloud compute ssh $VM --zone=$ZONE --command='mkdir -p ~/divvy-airflow/include/keys'
gcloud compute scp --zone=$ZONE ~/.divvy-airflow/airflow_rsa_key.p8 $VM:~/divvy-airflow/include/keys/
```

### 5. Configure it (on the VM)

```bash
gcloud compute ssh $VM --zone=$ZONE
cd ~/divvy-airflow
cp .env.example .env
nano .env                      # set the real Snowflake account identifier (ORGNAME-ACCOUNTNAME)
sudo chown 50000:0 include/keys/airflow_rsa_key.p8
sudo chmod 600 include/keys/airflow_rsa_key.p8
```

The `chown` matters. Airflow's containers run as user ID 50000, so a key owned by your VM user fails with "Permission denied."

**Don't set `GOOGLE_APPLICATION_CREDENTIALS`** on the VM. If it points to a file that doesn't exist, the Google library fails instead of falling back to the VM's own service account.

### 6. Start Airflow

```bash
gcloud compute ssh $VM --zone=$ZONE --command='cd ~/divvy-airflow && astro dev start --no-browser'
```

The first start builds the image, which takes about 3–5 minutes. The containers keep running after you disconnect.

**Only one Airflow at a time.** If Airflow is running anywhere else, stop it (`astro dev stop`) first. Two would start overlapping dbt builds.

### 7. Open the UI and run the DAG

Open a tunnel from your machine and leave it running:

```bash
gcloud compute ssh $VM --zone=$ZONE -- -N -L 8080:localhost:8080
```

Then go to http://localhost:8080, unpause **`divvy_daily`**, and click **Trigger**. All six tasks should turn green in about 10–15 minutes. Most of that is the dbt build and the forecast.

Check the results:

```bash
gcloud storage ls -l gs://divvy-raw-srv/historical/weather/ | tail -3
```

```sql
SELECT MAX(scored_at) FROM DIVVY.ML.STOCKOUT_FORECAST_LATEST;
```

### Day to day

```bash
# Are the containers up?
gcloud compute ssh $VM --zone=$ZONE --command='docker ps --format "{{.Names}}: {{.Status}}"'

# After changing the DAG or the forecast code
gcloud compute scp --zone=$ZONE airflow/dags/divvy_daily.py $VM:~/divvy-airflow/dags/
gcloud compute scp --zone=$ZONE airflow/include/divvy_forecast.py $VM:~/divvy-airflow/include/
gcloud compute ssh $VM --zone=$ZONE --command='cd ~/divvy-airflow && astro dev restart --no-browser'

# Stop compute charges (keeps the disk)
gcloud compute instances stop $VM --zone=$ZONE
```

The containers don't restart on their own after the VM restarts. Run step 6 again.

## Troubleshooting

| Problem | Cause | Fix |
|---|---|---|
| `dbt_build_prod`: "does not exist or not authorized" | The dbt project was deployed as `ACCOUNTADMIN` | `GRANT OWNERSHIP ON DBT PROJECT DIVVY.APP.DIVVY_DBT TO ROLE DIVVY_ENGINEER COPY CURRENT GRANTS;` |
| `dbt_build_prod`: another execution is running | A Workspace build or a second Airflow ran at the same time | Stop the other Airflow. Don't build in the Workspace around 7:20 AM Chicago |
| DAG runs old model logic | The deployed dbt project is a snapshot | Redeploy the project in the Workspace after any model change |
| Snowflake: "Cannot specify basic authenticator together with private key" | Connector 5.x needs the authenticator set for key-pair login | Keep `"authenticator": "SNOWFLAKE_JWT"` in the connection's extra settings |
| Key file: "Permission denied" | The containers run as user ID 50000 | `sudo chown 50000:0` on the key, then `chmod 600` |
| `refresh_weather`: `DefaultCredentialsError` | `.env` still points to a credentials file | Remove `GOOGLE_APPLICATION_CREDENTIALS` from `.env`, then `astro dev restart --no-browser` |
| `refresh_weather`: 403 on upload | The VM's service account has `objectCreator`, which can't overwrite | Grant `roles/storage.objectUser` on the bucket |
| `score_forecast`: killed or `MemoryError` | Not enough memory | Confirm the machine type is `e2-standard-2` or larger |
| UI at `localhost:8080` doesn't load | The tunnel isn't running, or something else uses port 8080 | Rerun the tunnel command and keep it open |

## Evidence

Screenshots of successful runs on the VM, the graph view, and the VM in the Console are in [`../docs/screenshots/`](../docs/screenshots/).
