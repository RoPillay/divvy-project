# Dashboard and MCP Server Runbook

These are the two demo pieces for the final presentation. Both read the same prod tables:

| Piece | What it is | Who uses it |
|---|---|---|
| **Streamlit dashboard** | A web app inside Snowflake: risk map, crew list, daily tide, station explorer, rebalancing | Anyone with a Snowflake login. You'll screen-record it for the demo |
| **MCP server** | A small Python program that gives Claude read-only tools over the data | Claude Desktop, so you can ask *"Which 10 stations should crews visit next hour?"* in plain English |

```
PROD_MARTS / PROD_SERVING (dbt)  ─┐
                                   ├─►  Streamlit dashboard (runs inside Snowflake, as DIVVY_ENGINEER)
DIVVY.ML (forecast notebook)     ─┘
                                   └─►  MCP server (runs on your Mac, as a read-only service user) ─► Claude Desktop
```

**Tables used:**

| Table | What it holds |
|---|---|
| `DIVVY.ML.STOCKOUT_FORECAST_LATEST` | Next-hour probability of empty and full, per station, from the last notebook run (Cell 10) |
| `DIVVY.PROD_MARTS.DIM_STATION` | Station names, locations, distance to the L |
| `DIVVY.PROD_SERVING.SRV_STATION_PROFILE` | Station type, time empty or full, stockout counts |
| `DIVVY.PROD_SERVING.SRV_STATION_HOUR` | Station-hour rates, for the daily tide |
| `DIVVY.PROD_MARTS.FCT_REBALANCING_EVENTS` | Likely truck moves |

**Before you start:**
- Prod should be built: run a full Build recently.
- Cell 10 of the forecast notebook should have written `STOCKOUT_FORECAST_LATEST`.
- **The forecast is only as current as the last notebook run.** Rerun Cells 1–4 and 10 shortly before recording the demo, after a full prod build, so the "next hour" is close to the real next hour. Both apps show when the forecast was made.

**Suggested split:** one person builds the dashboard (Part A, about 1 day), another the MCP server (Part B, about 1 day). Part B, Step B1 needs someone with `ACCOUNTADMIN`.

---

# Part A: Streamlit Dashboard (Streamlit in Snowflake)

Streamlit in Snowflake runs the app inside Snowflake, using your role and warehouse. There's no hosting, no passwords, and no keys.

## A1. Create a schema for the app

In a Workspace SQL file:

```sql
USE ROLE DIVVY_ENGINEER;
CREATE SCHEMA IF NOT EXISTS DIVVY.APP;
```

Create it as `DIVVY_ENGINEER`, not `ACCOUNTADMIN`, so the team owns the app.

## A2. Create the app

1. Snowsight → **Projects → Streamlit → + Streamlit App**.
2. **App title:** `Divvy Stockouts`
3. **App location:** database `DIVVY`, schema `APP`
4. **Warehouse:** `DIVVY_WH`
5. Click **Create**. An editor opens with sample code.
6. In the editor's **Packages** menu, add **`pydeck`** (for the map) and **`altair`** (for the charts), if they aren't already listed.

> **If Streamlit doesn't appear under Projects, or creating the app fails,** the feature may be restricted on your account. Run the same file locally instead (A5).

## A3. The app code

Replace everything in the editor with the code below, then click **Run**. Also save it to the repo as `apps/dashboard/streamlit_app.py`.

```python
import altair as alt
import pandas as pd
import pydeck as pdk
import streamlit as st
from snowflake.snowpark.context import get_active_session

st.set_page_config(page_title="Divvy Stockouts", layout="wide")
session = get_active_session()

NAVY, BLUE, RED = "#0E2A47", "#2FA8DC", "#D7263D"
FORECAST = "DIVVY.ML.STOCKOUT_FORECAST_LATEST"
STATION = "DIVVY.PROD_MARTS.DIM_STATION"
PROFILE = "DIVVY.PROD_SERVING.SRV_STATION_PROFILE"
HOURLY = "DIVVY.PROD_SERVING.SRV_STATION_HOUR"
REBAL = "DIVVY.PROD_MARTS.FCT_REBALANCING_EVENTS"


@st.cache_data(ttl=600)
def q(sql: str) -> pd.DataFrame:
    return session.sql(sql).to_pandas()


# ---------- Header and freshness ----------
st.title("Where and When Do Divvy Stations Run Out?")

fresh = q(f"""
    SELECT (SELECT MAX(hour_utc) FROM {HOURLY})                         AS last_station_hour,
           (SELECT MAX(scored_at) FROM {FORECAST})                      AS forecast_made,
           (SELECT MAX(CONVERT_TIMEZONE('UTC', 'America/Chicago', target_hour_utc)) FROM {FORECAST}) AS forecast_for_chicago
""")
c1, c2, c3 = st.columns(3)
c1.metric("Station data through (UTC)", str(fresh["LAST_STATION_HOUR"][0])[:16])
c2.metric("Forecast made (UTC)", str(fresh["FORECAST_MADE"][0])[:16])
c3.metric("Forecast is for (Chicago)", str(fresh["FORECAST_FOR_CHICAGO"][0])[:16])

types = q(f"""
    SELECT station_type, COUNT(*) AS stations
    FROM {PROFILE} GROUP BY station_type
""").set_index("STATION_TYPE")["STATIONS"]
k1, k2, k3, k4 = st.columns(4)
k1.metric("Docked stations", int(types.drop("rack_or_corral", errors="ignore").sum()))
k2.metric("Repeat-stockout stations", int(types.get("repeat_stockout", 0)))
k3.metric("Chronic or inactive", int(types.get("chronic_or_inactive", 0)))
k4.metric("Public racks and corrals", int(types.get("rack_or_corral", 0)))

tab_risk, tab_tide, tab_station, tab_rebal = st.tabs(
    ["Next-Hour Risk", "Daily Tide", "Station Explorer", "Rebalancing"])

# ---------- Tab 1: Next-hour risk map and crew list ----------
with tab_risk:
    left, right = st.columns([1, 3])
    kind = left.radio("Risk of running", ["empty", "full"], horizontal=True)
    top_n = left.slider("Stations on the crew list", 5, 100, 25, step=5)
    col = "P_EMPTY" if kind == "empty" else "P_FULL"

    risk = q(f"""
        SELECT s.station_name, s.lat, s.lon, s.is_near_l, s.capacity,
               f.p_empty, f.p_full
        FROM {FORECAST} f
        JOIN {STATION} s ON f.station_id = s.station_id
        WHERE s.lat IS NOT NULL
    """)
    risk = risk.sort_values(col, ascending=False).reset_index(drop=True)
    risk["ON_LIST"] = risk.index < top_n
    risk["P"] = risk[col].astype(float)
    risk["RADIUS"] = 40 + 260 * risk["P"]
    risk["COLOR"] = risk.apply(
        lambda r: [215, 38, 61, 230] if r["ON_LIST"] else [14, 42, 71, int(40 + 160 * r["P"])], axis=1)

    left.caption(f"Red dots are the top {top_n} stations most likely to run {kind} in the next hour. "
                 "Dot size shows the predicted chance.")

    right.pydeck_chart(pdk.Deck(
        map_style="light",
        initial_view_state=pdk.ViewState(latitude=41.88, longitude=-87.65, zoom=11),
        layers=[pdk.Layer("ScatterplotLayer", data=risk,
                          get_position=["LON", "LAT"], get_radius="RADIUS",
                          get_fill_color="COLOR", pickable=True)],
        tooltip={"text": "{STATION_NAME}\nChance: {P}"},
    ))

    st.subheader(f"Crew List: Top {top_n} Stations Likely to Run {kind.title()}")
    show = risk.loc[risk["ON_LIST"], ["STATION_NAME", col, "IS_NEAR_L", "CAPACITY"]].copy()
    show[col] = (show[col].astype(float) * 100).round(1)
    show.columns = ["Station", "Chance (%)", "Near the L", "Docks"]
    st.dataframe(show, use_container_width=True, hide_index=True)
    st.caption("In testing, a 25-station list caught about 45% of new stockouts an hour ahead.")

# ---------- Tab 2: Daily tide ----------
with tab_tide:
    weekend = st.toggle("Show weekends instead of weekdays", value=False)
    tide = q(f"""
        SELECT hour_of_day,
               IFF(is_near_l, 'Near the L', 'Farther out') AS location,
               100 * SUM(minutes_empty) / NULLIF(SUM(minutes_in_service), 0) AS pct_time_empty,
               100 * SUM(minutes_full)  / NULLIF(SUM(minutes_in_service), 0) AS pct_time_full
        FROM {HOURLY}
        WHERE station_type IN ('normal', 'repeat_stockout')
          AND minutes_in_service > 0
          AND is_weekend = {str(weekend).upper()}
        GROUP BY 1, 2
        ORDER BY 1
    """)
    scale = alt.Scale(domain=["Near the L", "Farther out"], range=[BLUE, NAVY])
    for metric, title in [("PCT_TIME_FULL", "Share of Time Full (No Open Docks)"),
                          ("PCT_TIME_EMPTY", "Share of Time Empty (No Bikes)")]:
        chart = (alt.Chart(tide).mark_line(point=True, strokeWidth=3)
                 .encode(x=alt.X("HOUR_OF_DAY:Q", title="Hour of day (Chicago)", scale=alt.Scale(domain=[0, 23])),
                         y=alt.Y(f"{metric}:Q", title="% of time"),
                         color=alt.Color("LOCATION:N", scale=scale, title=None),
                         tooltip=["HOUR_OF_DAY", "LOCATION", alt.Tooltip(f"{metric}:Q", format=".1f")])
                 .properties(title=title, height=280))
        st.altair_chart(chart, use_container_width=True)
    st.caption("Stations near the L fill up in the morning and empty out from the evening into the night.")

# ---------- Tab 3: Station explorer ----------
with tab_station:
    stations = q(f"""
        SELECT station_id, station_name FROM {PROFILE}
        WHERE station_type <> 'rack_or_corral'
        ORDER BY station_name
    """)
    name = st.selectbox("Station", stations["STATION_NAME"], index=None, placeholder="Type a station name")
    if name:
        sid = stations.loc[stations["STATION_NAME"] == name, "STATION_ID"].iloc[0].replace("'", "")
        p = q(f"SELECT * FROM {PROFILE} WHERE station_id = '{sid}'").iloc[0]
        a, b_, c, d = st.columns(4)
        a.metric("Type", str(p["STATION_TYPE"]).replace("_", " "))
        b_.metric("Time empty", f"{float(p['PCT_TIME_EMPTY'] or 0) * 100:.1f}%")
        c.metric("Time full", f"{float(p['PCT_TIME_FULL'] or 0) * 100:.1f}%")
        d.metric("Stockouts (empty + full)", int(p["EMPTY_EPISODES"]) + int(p["FULL_EPISODES"]))
        st.caption(f"Docks: {p['CAPACITY']}  ·  Distance to the L: "
                   f"{float(p['DISTANCE_TO_L_KM'] or 0):.2f} km ({p['NEAREST_L_STATION_NAME']})")

        hist = q(f"""
            SELECT CONVERT_TIMEZONE('UTC', 'America/Chicago', hour_utc) AS hour_chicago,
                   avg_bikes, pct_empty * 100 AS pct_empty
            FROM {HOURLY}
            WHERE station_id = '{sid}'
              AND hour_utc >= DATEADD('day', -7, (SELECT MAX(hour_utc) FROM {HOURLY}))
            ORDER BY 1
        """)
        st.altair_chart(
            alt.Chart(hist).mark_area(color=BLUE, opacity=0.6)
            .encode(x=alt.X("HOUR_CHICAGO:T", title="Last 7 days (Chicago time)"),
                    y=alt.Y("AVG_BIKES:Q", title="Average bikes"),
                    tooltip=["HOUR_CHICAGO:T", alt.Tooltip("AVG_BIKES:Q", format=".1f"),
                             alt.Tooltip("PCT_EMPTY:Q", format=".0f")])
            .properties(height=260),
            use_container_width=True)

# ---------- Tab 4: Rebalancing ----------
with tab_rebal:
    st.caption("Likely truck moves: 5+ bikes gained or lost within 10 minutes, not reversed within 30. "
               "This is a lower bound. The backfill showed most unexplained bike movement isn't caught.")
    by_hour = q(f"""
        SELECT HOUR(CONVERT_TIMEZONE('UTC', 'America/Chicago', window_end)) AS hour_of_day,
               event_type, COUNT(*) AS events
        FROM {REBAL} GROUP BY 1, 2
    """)
    st.altair_chart(
        alt.Chart(by_hour).mark_bar()
        .encode(x=alt.X("HOUR_OF_DAY:O", title="Hour of day (Chicago)"),
                y=alt.Y("EVENTS:Q", title="Likely truck moves"),
                color=alt.Color("EVENT_TYPE:N", title=None,
                                scale=alt.Scale(domain=["drop_off", "pick_up"], range=[BLUE, NAVY])))
        .properties(height=280),
        use_container_width=True)
    top = q(f"""
        SELECT s.station_name, COUNT(*) AS events,
               COUNT_IF(r.event_type = 'drop_off') AS drop_offs,
               COUNT_IF(r.event_type = 'pick_up')  AS pick_ups
        FROM {REBAL} r JOIN {STATION} s ON r.station_id = s.station_id
        GROUP BY 1 ORDER BY events DESC LIMIT 15
    """)
    st.dataframe(top, use_container_width=True, hide_index=True)
```

**How it's built:**
- **`q()` caches each query for 10 minutes,** so switching tabs doesn't rerun queries or wake the warehouse every time.
- **Every table name is fully qualified,** so the app's own schema (`APP`) doesn't matter.
- **The station explorer uses the station ID from the app's own list,** not typed text, so the query can't be altered by unexpected input.

## A4. Check it, share it, save it

**Check each tab:**
- **Next-Hour Risk:** red dots appear clustered where you'd expect: Loop, River North, Hyde Park. The crew list matches the A4 query from the forecast runbook.
- **Daily Tide:** the curves look like Finding 2.
- **Station Explorer:** pick Wacker Dr & Washington St and check that its numbers match Finding 1 (about 31% of time empty).
- **Rebalancing:** the totals match Finding 4.

**Share it:** teammates with the `DIVVY_ENGINEER` role can open it under **Projects → Streamlit**. To share with someone else, use the app's **Share** button.

**Save it to GitHub:** copy the code into `apps/dashboard/streamlit_app.py` in the repo and push.

**Cost:** the app uses `DIVVY_WH` while someone is using it. It auto-suspends after 60 seconds idle, like everything else.

> **If the map shows dots but no streets,** the background map tiles are blocked. The dots and tooltips still work, which is enough for the demo. Alternatively, replace the `pydeck_chart` call with `right.map(risk, latitude="LAT", longitude="LON", size="RADIUS", color="#D7263D")`.

## A5. Fallback: run it on your Mac

If Streamlit in Snowflake isn't available, run the same file locally:

```bash
python3 -m venv ~/divvy-dash/.venv && source ~/divvy-dash/.venv/bin/activate
pip install streamlit "snowflake-snowpark-python[pandas]" altair pydeck
```

In `streamlit_app.py`, replace the `session = get_active_session()` line with:

```python
from snowflake.snowpark import Session
session = Session.builder.configs({
    "account": "ORGNAME-ACCOUNTNAME",       # your account identifier
    "user": "YOUR_USER",
    "authenticator": "externalbrowser",     # opens a browser to sign in
    "role": "DIVVY_ENGINEER",
    "warehouse": "DIVVY_WH",
    "database": "DIVVY",
}).create()
```

Then run `streamlit run streamlit_app.py`.

---

# Part B: MCP Server for Claude

## How it works

**MCP** (Model Context Protocol) is how Claude connects to tools. You write a small Python server that defines **tools**: functions with a name, inputs, and a description. Claude Desktop starts the server on your Mac and can call those tools when you ask questions. Each tool runs a fixed, **read-only** SQL query against Snowflake and returns the result.

**Design choices:**

| Choice | Why |
|---|---|
| **A dedicated service user and a read-only role** | The server can only `SELECT` from the prod and ML tables. Even a bad tool call can't change or delete anything |
| **Key-pair login** | No password is stored anywhere. The private key stays on your Mac and never goes in the repo |
| **Fixed queries with parameters** | Claude chooses the *inputs*, like how many stations or which name, but never writes SQL. That rules out SQL injection and runaway queries |
| **Clear descriptions with the limitations** | Claude reads each tool's description, so the caveats, like "rebalancing is a lower bound," are passed along in its answers |

This runs in **Claude Desktop** (Mac or Windows). The claude.ai website can't start a server on your computer.

## B1. Create a read-only role and service user (as `ACCOUNTADMIN`)

**1. Generate a key pair on your Mac** (Terminal):

```bash
mkdir -p ~/.divvy-mcp && cd ~/.divvy-mcp
openssl genrsa 2048 | openssl pkcs8 -topk8 -inform PEM -out rsa_key.p8 -nocrypt
openssl rsa -in rsa_key.p8 -pubout -out rsa_key.pub
chmod 600 rsa_key.p8
grep -v "PUBLIC KEY" rsa_key.pub | tr -d '\n'; echo
```

The last command prints the public key on one line. Copy it for the next step. **Never share or commit `rsa_key.p8`.** It works like a password.

**2. Create the role and user in Snowflake:**

```sql
USE ROLE ACCOUNTADMIN;

-- Read-only role
CREATE ROLE IF NOT EXISTS DIVVY_READER;
GRANT USAGE ON WAREHOUSE DIVVY_WH TO ROLE DIVVY_READER;
GRANT USAGE ON DATABASE DIVVY TO ROLE DIVVY_READER;

GRANT USAGE ON SCHEMA DIVVY.PROD_MARTS   TO ROLE DIVVY_READER;
GRANT USAGE ON SCHEMA DIVVY.PROD_SERVING TO ROLE DIVVY_READER;
GRANT USAGE ON SCHEMA DIVVY.ML           TO ROLE DIVVY_READER;

GRANT SELECT ON ALL TABLES IN SCHEMA DIVVY.PROD_MARTS   TO ROLE DIVVY_READER;
GRANT SELECT ON ALL TABLES IN SCHEMA DIVVY.PROD_SERVING TO ROLE DIVVY_READER;
GRANT SELECT ON ALL VIEWS  IN SCHEMA DIVVY.PROD_SERVING TO ROLE DIVVY_READER;
GRANT SELECT ON ALL TABLES IN SCHEMA DIVVY.ML           TO ROLE DIVVY_READER;

-- Keep access when dbt or the notebook recreates tables
GRANT SELECT ON FUTURE TABLES IN SCHEMA DIVVY.PROD_MARTS   TO ROLE DIVVY_READER;
GRANT SELECT ON FUTURE TABLES IN SCHEMA DIVVY.PROD_SERVING TO ROLE DIVVY_READER;
GRANT SELECT ON FUTURE VIEWS  IN SCHEMA DIVVY.PROD_SERVING TO ROLE DIVVY_READER;
GRANT SELECT ON FUTURE TABLES IN SCHEMA DIVVY.ML           TO ROLE DIVVY_READER;

GRANT ROLE DIVVY_READER TO ROLE SYSADMIN;

-- Service user: no password, key-pair login only
CREATE USER IF NOT EXISTS DIVVY_MCP_SVC
  TYPE = SERVICE
  DEFAULT_ROLE = DIVVY_READER
  DEFAULT_WAREHOUSE = DIVVY_WH
  RSA_PUBLIC_KEY = 'PASTE-THE-ONE-LINE-PUBLIC-KEY-HERE';

GRANT ROLE DIVVY_READER TO USER DIVVY_MCP_SVC;
```

**Why the future grants matter:** dbt replaces tables on every build, and the notebook overwrites its tables too. A grant on a table disappears when the table is replaced. **Future grants** apply automatically to each new version, so the server keeps working after every rebuild.

As a belt-and-braces option, also add grants to `dbt_project.yml`, so dbt reapplies them itself on every build:

```yaml
models:
  divvy:
    marts:
      +grants:
        select: ['DIVVY_READER']
    serving:
      +grants:
        select: ['DIVVY_READER']
```

**3. Test the login from Snowflake's side:**

```sql
SHOW GRANTS TO ROLE DIVVY_READER;
DESC USER DIVVY_MCP_SVC;     -- RSA_PUBLIC_KEY_FP should be filled in
```

## B2. Set up the server on your Mac

```bash
mkdir -p ~/divvy-mcp && cd ~/divvy-mcp
python3 -m venv .venv
source .venv/bin/activate
pip install "mcp[cli]" snowflake-connector-python
```

The MCP Python SDK requires Python 3.10 or newer. Check with `python3 --version`. If yours is older, install a newer one with `brew install python@3.12` and use `python3.12 -m venv .venv`.

## B3. The server code

Save as `~/divvy-mcp/server.py`, and also as `apps/mcp_server/server.py` in the repo.

```python
"""Divvy stockouts MCP server: read-only tools over the project's Snowflake tables."""
import os
from datetime import date, datetime
from decimal import Decimal
from typing import Literal, Optional

import snowflake.connector
from mcp.server.fastmcp import FastMCP

mcp = FastMCP("divvy-stockouts")
_conn = None


def _connection():
    global _conn
    if _conn is None or _conn.is_closed():
        _conn = snowflake.connector.connect(
            account=os.environ["SNOWFLAKE_ACCOUNT"],
            user=os.environ.get("SNOWFLAKE_USER", "DIVVY_MCP_SVC"),
            private_key_file=os.environ["SNOWFLAKE_PRIVATE_KEY_FILE"],
            role=os.environ.get("SNOWFLAKE_ROLE", "DIVVY_READER"),
            warehouse=os.environ.get("SNOWFLAKE_WAREHOUSE", "DIVVY_WH"),
            database="DIVVY",
        )
    return _conn


def _clean(v):
    if isinstance(v, Decimal):
        return float(v)
    if isinstance(v, (datetime, date)):
        return v.isoformat()
    return v


def _run(sql: str, params: Optional[dict] = None, limit: int = 200) -> list[dict]:
    with _connection().cursor(snowflake.connector.DictCursor) as cur:
        cur.execute(sql, params or {})
        rows = cur.fetchmany(limit)
    return [{k.lower(): _clean(v) for k, v in r.items()} for r in rows]


@mcp.tool()
def stations_at_risk(kind: Literal["empty", "full"] = "empty", top_n: int = 25) -> list[dict]:
    """Stations most likely to run out of bikes ("empty") or open docks ("full") in the next hour,
    from the stockout forecast model. Use this to build a crew list.

    Each row: station name, predicted probability (0-1), whether it's within 400 m of an L station,
    the Chicago hour the forecast is for, and when the forecast was made (UTC).
    In testing, the top 25 stations each hour caught about 45% of new stockouts an hour ahead.
    The forecast is only as current as its last run: mention 'forecast_made_utc' in answers."""
    col = "P_EMPTY" if kind == "empty" else "P_FULL"
    n = max(1, min(int(top_n), 100))
    return _run(f"""
        SELECT s.station_name,
               ROUND(f.{col}, 3)                                            AS probability,
               s.is_near_l,
               CONVERT_TIMEZONE('UTC', 'America/Chicago', f.target_hour_utc) AS forecast_for_chicago,
               f.scored_at                                                  AS forecast_made_utc
        FROM DIVVY.ML.STOCKOUT_FORECAST_LATEST f
        JOIN DIVVY.PROD_MARTS.DIM_STATION s ON f.station_id = s.station_id
        ORDER BY f.{col} DESC
        LIMIT %(n)s
    """, {"n": n})


@mcp.tool()
def station_profile(name: str) -> list[dict]:
    """Look up stations by (part of) their name, for example 'Wacker' or 'Navy Pier'.
    Returns up to 5 matches with: station type (normal, repeat_stockout, chronic_or_inactive,
    rack_or_corral), share of in-service time empty and full, number of empty and full stockouts,
    longest empty stretch in hours, dock capacity, and distance to the nearest L station.
    Covers the live collection window (from Oct 27, 2026)."""
    return _run("""
        SELECT station_name, station_type,
               ROUND(100 * pct_time_empty, 1) AS pct_time_empty,
               ROUND(100 * pct_time_full, 1)  AS pct_time_full,
               empty_episodes, full_episodes,
               ROUND(longest_empty_min / 60, 1) AS longest_empty_hours,
               capacity, ROUND(distance_to_l_km, 2) AS distance_to_l_km,
               nearest_l_station_name, is_near_l
        FROM DIVVY.PROD_SERVING.SRV_STATION_PROFILE
        WHERE station_name ILIKE %(pat)s
        ORDER BY empty_episodes + full_episodes DESC
        LIMIT 5
    """, {"pat": f"%{name.strip()}%"})


@mcp.tool()
def most_stockouts(kind: Literal["empty", "full"] = "empty",
                   near_l: Optional[bool] = None, limit: int = 15) -> list[dict]:
    """Stations that ran out most often (separate stockouts of 5+ minutes) over the live window.
    'kind' picks empty (no bikes) or full (no docks). Set near_l=True or False to filter to stations
    within 400 m of an L station or farther away. Excludes public racks and chronically empty stations."""
    ep = "empty_episodes" if kind == "empty" else "full_episodes"
    pct = "pct_time_empty" if kind == "empty" else "pct_time_full"
    n = max(1, min(int(limit), 50))
    where = "AND is_near_l = %(nl)s" if near_l is not None else ""
    return _run(f"""
        SELECT station_name, is_near_l, {ep} AS stockouts,
               ROUND(100 * {pct}, 1) AS pct_time_out, capacity
        FROM DIVVY.PROD_SERVING.SRV_STATION_PROFILE
        WHERE station_type IN ('normal', 'repeat_stockout') {where}
        ORDER BY {ep} DESC
        LIMIT %(n)s
    """, {"n": n, "nl": near_l})


@mcp.tool()
def daily_pattern(weekend: bool = False) -> list[dict]:
    """Share of time stations are empty and full by hour of day (Chicago time), split by stations
    near the L vs. farther out. Shows the daily 'tide': stations near the L fill up in the morning
    and empty out from evening into the night. Set weekend=True for weekends."""
    return _run("""
        SELECT hour_of_day, is_near_l,
               ROUND(100 * SUM(minutes_empty) / NULLIF(SUM(minutes_in_service), 0), 2) AS pct_time_empty,
               ROUND(100 * SUM(minutes_full)  / NULLIF(SUM(minutes_in_service), 0), 2) AS pct_time_full
        FROM DIVVY.PROD_SERVING.SRV_STATION_HOUR
        WHERE station_type IN ('normal', 'repeat_stockout')
          AND minutes_in_service > 0
          AND is_weekend = %(we)s
        GROUP BY hour_of_day, is_near_l
        ORDER BY is_near_l, hour_of_day
    """, {"we": weekend}, limit=48)


@mcp.tool()
def rebalancing_summary(limit: int = 10) -> dict:
    """Likely rebalancing (truck) moves: 5+ bikes gained or lost at a station within 10 minutes,
    not reversed within 30 minutes. IMPORTANT: this is a lower bound. A separate check found that
    only about 6% of large unexplained bike movements matched a detected move, so crews move far
    more bikes than this shows. Returns totals and the stations with the most detected moves."""
    n = max(1, min(int(limit), 30))
    totals = _run("""
        SELECT COUNT(*) AS moves,
               COUNT_IF(event_type = 'drop_off') AS drop_offs,
               COUNT_IF(event_type = 'pick_up')  AS pick_ups,
               MIN(window_end) AS first_utc, MAX(window_end) AS last_utc
        FROM DIVVY.PROD_MARTS.FCT_REBALANCING_EVENTS
    """)
    top = _run("""
        SELECT s.station_name, COUNT(*) AS moves,
               COUNT_IF(r.event_type = 'drop_off') AS drop_offs,
               COUNT_IF(r.event_type = 'pick_up')  AS pick_ups
        FROM DIVVY.PROD_MARTS.FCT_REBALANCING_EVENTS r
        JOIN DIVVY.PROD_MARTS.DIM_STATION s ON r.station_id = s.station_id
        GROUP BY s.station_name
        ORDER BY moves DESC
        LIMIT %(n)s
    """, {"n": n})
    return {"totals": totals[0] if totals else {}, "top_stations": top}


@mcp.tool()
def data_freshness() -> dict:
    """When the data and forecast were last updated. Check this before quoting current numbers."""
    return _run("""
        SELECT (SELECT MAX(hour_utc)  FROM DIVVY.PROD_SERVING.SRV_STATION_HOUR) AS station_data_through_utc,
               (SELECT MAX(scored_at) FROM DIVVY.ML.STOCKOUT_FORECAST_LATEST)   AS forecast_made_utc,
               (SELECT COUNT(*)       FROM DIVVY.PROD_MARTS.DIM_STATION)        AS stations
    """)[0]


if __name__ == "__main__":
    mcp.run()
```

**Notes on the code:**
- **Claude reads each tool's docstring** to decide when and how to use it, so the docstrings include the definitions and caveats. Edit them if you change any definitions.
- **`kind` and `near_l` are restricted** to fixed values (`Literal` and `bool`), and every number is clamped, for example to at most 100 stations. The only free text, a station name, is passed as a bound parameter (`%(pat)s`), never pasted into the SQL.
- **The connection is reused** between calls, so each question doesn't open a new login.

## B4. Test it before connecting Claude

Save as `~/divvy-mcp/test_tools.py`:

```python
import os
os.environ.setdefault("SNOWFLAKE_ACCOUNT", "ORGNAME-ACCOUNTNAME")
os.environ.setdefault("SNOWFLAKE_PRIVATE_KEY_FILE", os.path.expanduser("~/.divvy-mcp/rsa_key.p8"))

import server
print(server.data_freshness())
print(server.stations_at_risk("empty", 5))
print(server.station_profile("Wacker"))
print(server.rebalancing_summary(3)["totals"])
```

Replace `ORGNAME-ACCOUNTNAME` with your account identifier (it's in `env.sh` as `SNOWFLAKE_ACCOUNT`). Then run:

```bash
cd ~/divvy-mcp && source .venv/bin/activate
python test_tools.py
```

You should see the freshness dates, five stations with probabilities, Wacker Dr & Washington St's profile, and the rebalancing totals.

## B5. Connect it to Claude Desktop

1. Install **Claude Desktop** (claude.ai/download) and sign in.
2. Open **Settings → Developer → Edit Config**. That opens `claude_desktop_config.json`. On a Mac it's in `~/Library/Application Support/Claude/`.
3. Add the server, using **full paths** for both the Python inside your `.venv` and `server.py`:

```json
{
  "mcpServers": {
    "divvy-stockouts": {
      "command": "/Users/YOUR_MAC_USERNAME/divvy-mcp/.venv/bin/python",
      "args": ["/Users/YOUR_MAC_USERNAME/divvy-mcp/server.py"],
      "env": {
        "SNOWFLAKE_ACCOUNT": "ORGNAME-ACCOUNTNAME",
        "SNOWFLAKE_USER": "DIVVY_MCP_SVC",
        "SNOWFLAKE_PRIVATE_KEY_FILE": "/Users/YOUR_MAC_USERNAME/.divvy-mcp/rsa_key.p8",
        "SNOWFLAKE_ROLE": "DIVVY_READER",
        "SNOWFLAKE_WAREHOUSE": "DIVVY_WH"
      }
    }
  }
}
```

Run `echo $HOME` in Terminal to get the exact path for `/Users/YOUR_MAC_USERNAME`. If the file already has other content, add `"divvy-stockouts"` inside the existing `"mcpServers"` block.

4. **Fully quit Claude Desktop** (Cmd+Q, not just closing the window) and reopen it.
5. In a new chat, open the **tools** menu (the slider icon in the message box). `divvy-stockouts` should be listed with its 6 tools.

## B6. Demo questions

Try these in order. They build the story from the presentation:

1. *"How fresh is the Divvy data?"* → `data_freshness`
2. *"Which 10 stations are most likely to run out of bikes in the next hour? Are most of them near the L?"* → `stations_at_risk`
3. *"Tell me about Wacker Dr & Washington St. How often does it run out?"* → `station_profile`
4. *"Show me how stations near the L behave over a weekday. When do they fill up and when do they empty?"* → `daily_pattern`
5. *"Which stations near the L run full most often?"* → `most_stockouts`
6. *"How much rebalancing do crews do, and where? How confident should I be in that number?"* → `rebalancing_summary`. Claude should mention that it's a lower bound, because the docstring says so.

The first time Claude uses each tool, it asks for permission. Click **Allow**.

**For the recording,** screen-record two or three of these questions, about 60–90 seconds total. Questions 2 and 6 show the forecast and the honesty about limitations best.

## B7. Repo and security

Add to the repo:

```
apps/
├── dashboard/
│   └── streamlit_app.py
└── mcp_server/
    ├── server.py
    ├── test_tools.py
    ├── requirements.txt         # mcp[cli], snowflake-connector-python
    ├── claude_desktop_config.example.json   # with placeholder paths and account
    └── README.md                # setup steps from this runbook
```

And add a `.gitignore` in `apps/mcp_server/`:

```
.venv/
*.p8
*.pem
__pycache__/
```

**Never commit `rsa_key.p8`, or a config file containing real paths and your account identifier.** If the key is ever exposed, replace it: generate a new pair and run `ALTER USER DIVVY_MCP_SVC SET RSA_PUBLIC_KEY = '...';`.

**After the project** (December 12 or later): `ALTER USER DIVVY_MCP_SVC SET DISABLED = TRUE;`

---

# Troubleshooting

| Problem | Likely cause | Fix |
|---|---|---|
| Streamlit: `Object 'DIVVY.ML.STOCKOUT_FORECAST_LATEST' does not exist` | Notebook Cell 10 hasn't run, or the table is owned by another role | Run Cell 10 as `DIVVY_ENGINEER`. Check with `SHOW TABLES IN SCHEMA DIVVY.ML;` |
| Streamlit: `No module named pydeck` | Package not added | Editor → **Packages** → add `pydeck` (and `altair`) |
| Map shows dots but no streets | Map tiles blocked | Fine for the demo, or use `st.map` (A4 note) |
| `test_tools.py`: `JWT token is invalid` | Public key wasn't saved correctly | Rerun the `grep ... tr -d '\n'` command and paste the result into `ALTER USER DIVVY_MCP_SVC SET RSA_PUBLIC_KEY = '...';`. Check `DESC USER` shows a fingerprint |
| `test_tools.py`: `does not exist or not authorized` on a table | Grants missing, usually after a rebuild | Rerun the B1 grants, including the `FUTURE` ones, as `ACCOUNTADMIN` |
| `test_tools.py`: account not found | Wrong account format | Use `ORGNAME-ACCOUNTNAME` from `SNOWFLAKE_ACCOUNT` in `env.sh` |
| Claude Desktop doesn't show the tools | Config error, wrong path, or app not fully restarted | Check every path is absolute. Quit with Cmd+Q and reopen. Check the logs in `~/Library/Logs/Claude/mcp-server-divvy-stockouts.log` |
| `ModuleNotFoundError: mcp` in the logs | Claude is using the system Python | `"command"` must point to `.../divvy-mcp/.venv/bin/python` |
| The forecast is for an hour that already passed | The notebook hasn't been rerun | Full prod build, then notebook Cells 1–4 and 10 |
| Every question wakes the warehouse | Expected | Auto-suspend after 60 seconds keeps the cost small |
