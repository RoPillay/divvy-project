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
    global _conn
    for attempt in range(2):
        try:
            with _connection().cursor(snowflake.connector.DictCursor) as cur:
                cur.execute(sql, params or {})
                rows = cur.fetchmany(limit)
            break
        except snowflake.connector.errors.DatabaseError:
            # Snowflake sessions expire after a few hours idle ("Master token can never be
            # renewed"). Drop the stale connection and log in again once before giving up.
            if attempt:
                raise
            try:
                _conn.close()
            except Exception:
                pass
            _conn = None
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
