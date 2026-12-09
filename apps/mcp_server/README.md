# MCP Server: Ask Claude About Divvy Stockouts

A small [Model Context Protocol](https://modelcontextprotocol.io) server that gives Claude Desktop **read-only tools** over the project's Snowflake tables. Ask questions in plain English, like *"Which 10 stations are most likely to run out of bikes in the next hour?"*, and Claude calls these tools to answer from the same tables the dashboard uses.

## Tools

| Tool | What it returns | Reads |
|---|---|---|
| `stations_at_risk(kind, top_n)` | The stations most likely to run `empty` or `full` in the forecast hour, with probability, nearness to the L, and when the forecast was made | `ML.STOCKOUT_FORECAST_LATEST`, `PROD_MARTS.DIM_STATION` |
| `station_profile(name)` | Up to 5 stations matching a name: type, time empty and full, stockout counts, longest empty stretch, docks, distance to the L | `PROD_SERVING.SRV_STATION_PROFILE` |
| `most_stockouts(kind, near_l, limit)` | The stations that ran out most often, optionally only near (or far from) the L | `PROD_SERVING.SRV_STATION_PROFILE` |
| `daily_pattern(weekend)` | Share of time empty and full by hour of day (Chicago), near the L vs. farther out | `PROD_SERVING.SRV_STATION_HOUR` |
| `rebalancing_summary(limit)` | Detected truck moves (totals and top stations), described as a lower bound | `PROD_MARTS.FCT_REBALANCING_EVENTS` |
| `data_freshness()` | When the station data and the forecast were last updated | `PROD_SERVING`, `ML` |

**Safety by design:**
- The server logs in as **`DIVVY_MCP_SVC`** with the read-only role **`DIVVY_READER`**, so it can only `SELECT`.
- Login is by **key pair**, so no password is stored.
- Claude never writes SQL. Each tool runs a fixed query, and Claude only supplies limited inputs: names are bound as parameters, `kind` accepts two values, and counts are capped.
- Each tool's description includes its caveats (for example, that rebalancing is a lower bound), so Claude repeats them in its answers.

## Setup

**1. Create the read-only role and service user** (once, as `ACCOUNTADMIN`). Generate a key pair first:

```bash
mkdir -p ~/.divvy-mcp && cd ~/.divvy-mcp
openssl genrsa 2048 | openssl pkcs8 -topk8 -inform PEM -out rsa_key.p8 -nocrypt
chmod 600 rsa_key.p8
openssl rsa -in rsa_key.p8 -pubout | grep -v "PUBLIC KEY" | tr -d '\n'; echo
```

Paste the printed public key into [`snowflake/setup/12_mcp_reader.sql`](../../snowflake/setup/12_mcp_reader.sql) and run that file. The private key `rsa_key.p8` stays on your machine. **Never commit it.**

**2. Install** (Python 3.10 or newer):

```bash
cd apps/mcp_server
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt
```

**3. Test it without Claude:**

```bash
export SNOWFLAKE_ACCOUNT=ORGNAME-ACCOUNTNAME
export SNOWFLAKE_PRIVATE_KEY_FILE=~/.divvy-mcp/rsa_key.p8
python -c "import server; print(server.data_freshness()); print(server.stations_at_risk('empty', 5))"
```

You should see the freshness timestamps and five stations with probabilities.

**4. Connect Claude Desktop:**
1. Open Claude Desktop → **Settings → Developer → Edit Config**. That opens `claude_desktop_config.json`, which is in `~/Library/Application Support/Claude/` on macOS.
2. Add the `divvy-stockouts` entry from [`claude_desktop_config.example.json`](claude_desktop_config.example.json), using **absolute paths** to this folder's `.venv/bin/python`, to `server.py`, and to your `rsa_key.p8`, plus your account identifier.
3. **Fully quit Claude Desktop** (Cmd+Q) and reopen it. `divvy-stockouts` and its 6 tools appear in the tools menu.

## Demo Questions

1. *"How fresh is the Divvy data?"*
2. *"Which 10 stations are most likely to run out of bikes in the next hour? Are most of them near the L?"*
3. *"Tell me about Wacker Dr & Washington St. How often does it run out?"*
4. *"When do stations near the L fill up and empty out on a weekday?"*
5. *"Which stations near the L run full most often?"*
6. *"How much rebalancing do crews do, and how confident should I be in that number?"*

## Troubleshooting

| Problem | Fix |
|---|---|
| `Cannot specify basic authenticator together with private key parameters` | Newer Snowflake connectors (5.x) need the authenticator set explicitly. Add `authenticator="SNOWFLAKE_JWT",` to the `snowflake.connector.connect(...)` call in `server.py` |
| `JWT token is invalid` | The public key on `DIVVY_MCP_SVC` doesn't match your private key. Re-run the `openssl rsa … tr -d '\n'` line and `ALTER USER DIVVY_MCP_SVC SET RSA_PUBLIC_KEY = '…';` |
| `does not exist or not authorized` on a table | Grants are missing, often after a rebuild. Re-run `12_mcp_reader.sql`, which includes the future grants |
| The tools don't appear in Claude Desktop | Check that every path in the config is absolute, quit with Cmd+Q, and read `~/Library/Logs/Claude/mcp-server-divvy-stockouts.log` |
| The forecast is for an hour that has already passed | The forecast is rescored each morning by Airflow's `score_forecast` task. Trigger the `divvy_daily` DAG for a fresh one |

After the project, disable the user with `ALTER USER DIVVY_MCP_SVC SET DISABLED = TRUE;`.
