# Airflow on a Google Cloud VM

This moves the existing Astro project, the `divvy_daily` DAG with `score_forecast`, from your laptop onto a small **Compute Engine VM**, so the pipeline runs every morning **whether or not your laptop is on.** The DAG code doesn't change. Only how it gets Google Cloud credentials changes.

```
Before:  Divvy → Cloud Function → GCS → Snowflake ← Airflow (laptop)
After:   Divvy → Cloud Function → GCS → Snowflake ← Airflow (VM in us-central1)   ← fully in the cloud
```

| Setting | Value |
|---|---|
| Project | `divvy-project-512716` |
| Zone | `us-central1-a` (same region as the bucket and Snowflake) |
| VM name | `divvy-airflow-vm` |
| Machine | `e2-standard-2`: 2 vCPUs, 8 GB memory (about **$1.60 a day**) |
| Disk | 30 GB, Ubuntu 24.04 LTS |
| VM service account | `divvy-airflow-vm-sa` (writes to the bucket; **no key file**) |

**Why 8 GB:** Airflow runs five containers (Postgres, scheduler, API server, DAG processor, triggerer), and `score_forecast` trains on about 800,000 rows in memory. A 4 GB machine could run out.

**Run the commands from Terminal on your Mac** (it has `gcloud` installed), unless a step says **"on the VM."**

```bash
export PROJECT_ID=divvy-project-512716
export ZONE=us-central1-a
export VM=divvy-airflow-vm
export VM_SA=divvy-airflow-vm-sa@${PROJECT_ID}.iam.gserviceaccount.com
gcloud config set project $PROJECT_ID
```

---

## Step 1: Turn on Compute Engine

```bash
gcloud services enable compute.googleapis.com
```

This takes a minute the first time.

## Step 2: Create the VM's service account

**What it does:** the VM runs as this identity. The Google Cloud Storage library inside Airflow picks it up automatically from the VM, so you don't need your laptop's credentials file or any key.

```bash
gcloud iam service-accounts create divvy-airflow-vm-sa --display-name="Divvy Airflow VM"

gcloud storage buckets add-iam-policy-binding gs://divvy-raw-srv \
  --member="serviceAccount:$VM_SA" \
  --role="roles/storage.objectCreator"

gcloud projects add-iam-policy-binding $PROJECT_ID \
  --member="serviceAccount:$VM_SA" --role="roles/logging.logWriter"
```

`objectCreator` lets it upload weather files, and nothing else. It's the same least-privilege idea as the poller.

## Step 3: Create the VM

```bash
gcloud compute instances create $VM \
  --zone=$ZONE \
  --machine-type=e2-standard-2 \
  --image-family=ubuntu-2404-lts-amd64 --image-project=ubuntu-os-cloud \
  --boot-disk-size=30GB \
  --service-account=$VM_SA \
  --scopes=cloud-platform
```

It takes about a minute. There's **no firewall rule for port 8080**, so the Airflow UI is never exposed to the internet. You'll reach it through an SSH tunnel (Step 8).

> **If creation fails with an "external IP" or org policy error:** the UChicago organization may block VMs with public IP addresses. Send the exact error. The fix is a VM without a public IP, plus **Cloud NAT** for internet access, which takes a few more commands.

## Step 4: Test that the VM can reach everything ⚠️ do this before anything else

Cloud Shell couldn't reach Open-Meteo. Check whether this VM can.

```bash
gcloud compute ssh $VM --zone=$ZONE --command='
  echo "--- Open-Meteo:"; curl -sS --max-time 30 "https://archive-api.open-meteo.com/v1/archive?latitude=41.88&longitude=-87.63&start_date=2026-11-01&end_date=2026-11-02&hourly=temperature_2m" | head -c 150; echo
  echo "--- Snowflake:"; curl -sS --max-time 15 -o /dev/null -w "%{http_code}\n" https://app.snowflake.com
  echo "--- Google metadata (VM identity):"; curl -sS -H "Metadata-Flavor: Google" "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/email"; echo'
```

The first time, `gcloud` creates an SSH key. Press Enter through the prompts.

| Result | Meaning |
|---|---|
| **Open-Meteo prints `{"latitude":...`** | ✅ It works from Google Cloud. Continue to Step 5 |
| **Open-Meteo times out** | ❌ It's blocked from Google's network, like Cloud Shell. **Stop here** and see "If Open-Meteo is blocked" at the end |
| Snowflake prints `200` or `302` | ✅ |
| Metadata prints `divvy-airflow-vm-sa@...` | ✅ The VM runs as the right identity |

## Step 5: Install Docker and the Astro CLI (on the VM)

Open a shell on the VM:

```bash
gcloud compute ssh $VM --zone=$ZONE
```

Then, **on the VM:**

```bash
# Docker
curl -fsSL https://get.docker.com | sudo sh
sudo usermod -aG docker $USER
sudo systemctl enable --now docker

# Astro CLI
curl -sSL install.astronomer.io | sudo bash -s

exit
```

`exit` logs you out, so the Docker group change takes effect the next time you connect. Reconnect and check:

```bash
gcloud compute ssh $VM --zone=$ZONE --command='docker run --rm hello-world | head -3; astro version'
```

You should see "Hello from Docker!" and an Astro version number.

## Step 6: Copy the Airflow project to the VM

From your Mac, copy the whole project folder. This includes `.env` and the Snowflake key in `include/keys/`, over the encrypted SSH connection:

```bash
cd ~
gcloud compute scp --recurse --zone=$ZONE ~/divvy-airflow $VM:~/
```

Then check that the key arrived and has restricted permissions:

```bash
gcloud compute ssh $VM --zone=$ZONE --command='ls -la ~/divvy-airflow/include/keys/ && chmod 600 ~/divvy-airflow/include/keys/*.p8'
```

## Step 7: Switch Google credentials to the VM's identity (on the VM)

On your laptop, Airflow read your Google login from a mounted file. On the VM, it should use the VM's own service account instead, which happens automatically once the file setting is removed.

```bash
gcloud compute ssh $VM --zone=$ZONE
cd ~/divvy-airflow

# 1. Remove the laptop credentials path from .env
sed -i '/^GOOGLE_APPLICATION_CREDENTIALS=/d' .env
grep -c GOOGLE_APPLICATION_CREDENTIALS .env || true     # should print 0

# 2. Remove the laptop-only volume mount
mv docker-compose.override.yml docker-compose.override.yml.laptop

exit
```

**Why both:** if `.env` still points at a credentials file that doesn't exist on the VM, the Google library fails instead of falling back to the VM's identity. The override file only existed to mount your laptop's credentials folder.

Keep `GOOGLE_CLOUD_PROJECT=divvy-project-512716` in `.env`.

## Step 8: Stop Airflow on your laptop ⚠️

**Two Airflows running the same DAG** would both start dbt builds at 7 AM, and Snowflake allows only one at a time on the project, so one would fail. On your **Mac:**

```bash
cd ~/divvy-airflow && astro dev stop
```

From now on, the VM is the only Airflow.

## Step 9: Start Airflow on the VM

```bash
gcloud compute ssh $VM --zone=$ZONE --command='cd ~/divvy-airflow && astro dev start --no-browser'
```

The first start builds the image, which takes about 3–5 minutes. `astro dev start` runs the containers in the background, so they **keep running after you disconnect.**

**Open the Airflow UI through an SSH tunnel.** On your Mac, leave this command running:

```bash
gcloud compute ssh $VM --zone=$ZONE -- -N -L 8080:localhost:8080
```

Then open **http://localhost:8080** in your browser. It's the VM's Airflow, reached through the tunnel. Close the tunnel with Ctrl+C. Airflow keeps running on the VM.

## Step 10: Run the DAG

1. In the UI, make sure **`divvy_daily`** is **unpaused.**
2. Click **Trigger.**
3. All six tasks should turn green: `refresh_weather`, `load_weather`, `check_raw_freshness`, `dbt_build_prod`, `quality_checks`, `score_forecast`.

**Confirm it ran from the cloud:**

```bash
gcloud storage ls -l gs://divvy-raw-srv/historical/weather/ | tail -3
```

There should be a new `weather_live_thru_...json` from a minute ago. In Snowflake:

```sql
SELECT MAX(scored_at) AS forecast_made_utc FROM DIVVY.ML.STOCKOUT_FORECAST_LATEST;
```

It should show a time from a few minutes ago.

## Step 11: Keep it running

- **The schedule runs on its own** at 13:00 UTC (7 AM Chicago) every day while the VM is on. Your laptop can be off.
- **If the VM restarts,** for example after Google maintenance, the containers may not come back automatically. Check with:
  ```bash
  gcloud compute ssh $VM --zone=$ZONE --command='docker ps --format "{{.Names}}: {{.Status}}"'
  ```
  If nothing is listed, run Step 9 again.
- **After you change the DAG** (in the repo or on your laptop), copy it up and restart:
  ```bash
  gcloud compute scp --zone=$ZONE ~/divvy-airflow/dags/divvy_daily.py $VM:~/divvy-airflow/dags/
  gcloud compute ssh $VM --zone=$ZONE --command='cd ~/divvy-airflow && astro dev restart --no-browser'
  ```
  A DAG-file change alone usually gets picked up within a minute without a restart. Changes to `requirements.txt`, `include/`, or `.env` need the restart.

## Step 12: Evidence for grading

- **The Airflow grid view,** from the tunnel, with several green daily runs. Let it run for 2–3 mornings
- **The graph view** of one run, with all six tasks green
- **The Compute Engine page** in the Console, showing `divvy-airflow-vm` running in `us-central1-a`
- **The `refresh_weather` log,** showing the upload, and the bucket listing showing the file

Save them to `docs/screenshots/airflow/`. In the repo's `airflow/README.md`, update "Where it fits": Airflow now runs on a **Compute Engine VM**, not a laptop.

## Cost and shutdown

| Item | Cost |
|---|---|
| `e2-standard-2` running all day | about $1.60 a day |
| 30 GB disk | a few cents a day |

**After submission (December 12):**

```bash
gcloud compute instances stop $VM --zone=$ZONE      # stops compute charges; keeps the disk
```

After grades are posted:

```bash
gcloud compute instances delete $VM --zone=$ZONE
gcloud iam service-accounts delete $VM_SA
```

---

## If Open-Meteo is blocked from the VM (Step 4 failed)

That means Open-Meteo refuses traffic from Google Cloud's network, the same as with Cloud Shell. Two options:

1. **Run the weather step somewhere else:** switch to **Astronomer's hosted Airflow** (free trial, runs on AWS), where Open-Meteo is reachable. The weather file then goes to a Snowflake internal stage instead of the bucket, which needs a small code change.
2. **Use a different weather source** that allows Google Cloud traffic, such as the U.S. National Weather Service API (`api.weather.gov`). That changes `refresh_weather` and the weather staging model, which is more work this close to the deadline.

In either case, **delete the test VM** so it doesn't cost anything:

```bash
gcloud compute instances delete $VM --zone=$ZONE
```

---

## Troubleshooting

| Problem | Likely cause | Fix |
|---|---|---|
| `gcloud compute ssh` hangs or is refused | SSH firewall rule missing on the network | `gcloud compute firewall-rules list`: the `default` network usually has `default-allow-ssh`. If not, ask before adding one |
| `refresh_weather`: `403` uploading to the bucket | VM service account lacks permission, or the old credentials path is still set | Redo Step 2's bucket binding. Check that `.env` has no `GOOGLE_APPLICATION_CREDENTIALS` line (Step 7) |
| `refresh_weather`: `DefaultCredentialsError` | Same as above: a missing credentials file | Step 7, then `astro dev restart --no-browser` |
| Snowflake tasks fail with a JWT or key error | Key not copied, or its permissions changed | `ls -la ~/divvy-airflow/include/keys/` on the VM. Recopy it from the Mac (Step 6) |
| `score_forecast` killed, or `MemoryError` | Not enough memory | Confirm the machine type is `e2-standard-2` (8 GB). To resize: stop the VM, then `gcloud compute instances set-machine-type $VM --zone=$ZONE --machine-type=e2-standard-4`, then start it |
| `dbt_build_prod`: "another execution is running" | Laptop Airflow or a Workspace build ran at the same time | Step 8: stop the laptop Airflow. Don't run Workspace builds around 7 AM |
| UI at `localhost:8080` doesn't load | Tunnel not running, or laptop Airflow is using port 8080 | Run the tunnel command (Step 9) and keep it open. Make sure the laptop's `astro dev stop` ran |
| After a VM restart, the DAG doesn't run | Containers didn't restart | Step 11: `docker ps`, then rerun Step 9 |
