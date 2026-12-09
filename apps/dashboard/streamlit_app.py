import os

import altair as alt
import pandas as pd
import pydeck as pdk
import streamlit as st

st.set_page_config(page_title="Divvy Stockouts", layout="wide")

@st.cache_resource
def make_session():
    """Inside Snowflake or locally: the built-in connection.
    On Streamlit Community Cloud: a read-only service user from st.secrets["public_snowflake"]."""
    try:
        use_public = "public_snowflake" in st.secrets
    except Exception:
        use_public = False
    if use_public:
        from cryptography.hazmat.primitives import serialization
        from snowflake.snowpark import Session
        cfg = st.secrets["public_snowflake"]
        key = serialization.load_pem_private_key(cfg["private_key"].encode(), password=None)
        key_der = key.private_bytes(serialization.Encoding.DER,
                                    serialization.PrivateFormat.PKCS8,
                                    serialization.NoEncryption())
        return Session.builder.configs({
            "account": cfg["account"], "user": cfg["user"], "private_key": key_der,
            "role": cfg["role"], "warehouse": cfg["warehouse"], "database": "DIVVY",
        }).create()
    return st.connection("snowflake", ttl=os.getenv("SNOWFLAKE_CONNECTION_TTL")).session()


session = make_session()

NAVY, BLUE, RED = "#0E2A47", "#2FA8DC", "#D7263D"
FORECAST = "DIVVY.ML.STOCKOUT_FORECAST_LATEST"
STATION = "DIVVY.PROD_MARTS.DIM_STATION"
PROFILE = "DIVVY.PROD_SERVING.SRV_STATION_PROFILE"
HOURLY = "DIVVY.PROD_SERVING.SRV_STATION_HOUR"
REBAL = "DIVVY.PROD_MARTS.FCT_REBALANCING_EVENTS"


@st.cache_data(ttl=600)
def q(sql: str) -> pd.DataFrame:
    """Run a query and cache the result for 10 minutes."""
    return session.sql(sql).to_pandas()


# ---------- Header and freshness ----------
st.title("Where and When Do Divvy Stations Run Out?")
if st.button("🔄 Refresh data"):
    st.cache_data.clear()
    st.rerun()

fresh = q(f"""
    SELECT (SELECT MAX(CONVERT_TIMEZONE('UTC', 'America/Chicago', hour_utc)) FROM {HOURLY})            AS data_through,
           (SELECT MAX(CONVERT_TIMEZONE('UTC', 'America/Chicago', scored_at)) FROM {FORECAST})          AS made_at,
           (SELECT MAX(CONVERT_TIMEZONE('UTC', 'America/Chicago', target_hour_utc)) FROM {FORECAST})    AS window_start
""")
ws = pd.Timestamp(fresh["WINDOW_START"][0]); we = ws + pd.Timedelta(hours=1)
made = pd.Timestamp(fresh["MADE_AT"][0])
fmt = lambda t: t.strftime("%I:%M %p").lstrip("0")
c1, c2, c3 = st.columns(3)
c1.metric("Station data through (Chicago)", pd.Timestamp(fresh["DATA_THROUGH"][0]).strftime("%b %d, ") + fmt(pd.Timestamp(fresh["DATA_THROUGH"][0])))
c2.metric("Forecast made (Chicago)", made.strftime("%b %d, ") + fmt(made))
c3.metric("Forecast window (Chicago)", f"{fmt(ws)} – {fmt(we)}")
st.caption("The forecast covers the hour after the latest complete hour of data. New station data loads at :05 past each hour, "
           "so the forecast window can start shortly before the forecast is made.")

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
    only_new = left.toggle("Only stations not already out", value=True,
                           help="Leave out stations that were already empty (or full) for 5+ minutes "
                                "in the latest hour. Crews can't prevent a stockout that already happened.")
    top_n = left.slider("Stations on the crew list", 5, 100, 25, step=5)
    col = "P_EMPTY" if kind == "empty" else "P_FULL"
    now_col = "MINUTES_EMPTY" if kind == "empty" else "MINUTES_FULL"

    risk = q(f"""
        SELECT s.station_name, s.lat, s.lon, s.is_near_l, s.capacity,
               f.p_empty, f.p_full,
               h.minutes_empty, h.minutes_full, h.avg_bikes
        FROM {FORECAST} f
        JOIN {STATION} s ON f.station_id = s.station_id
        LEFT JOIN {HOURLY} h
          ON h.station_id = f.station_id
         AND h.hour_utc   = f.hour_utc
        WHERE s.lat IS NOT NULL
    """)

    # Stations already out in the latest hour (same 5-minute rule as the model)
    risk["ALREADY_OUT"] = risk[now_col].fillna(0).astype(float) >= 5
    n_out = int(risk["ALREADY_OUT"].sum())
    if only_new:
        risk = risk[~risk["ALREADY_OUT"]]

    risk = risk.sort_values(col, ascending=False).reset_index(drop=True)
    risk["ON_LIST"] = risk.index < top_n
    risk["P"] = risk[col].astype(float).round(3)
    risk["CHANCE"] = (risk["P"] * 100).round(0).astype(int).astype(str) + "%"
    risk["RADIUS"] = 40 + 260 * risk["P"]
    risk["COLOR"] = risk.apply(
        lambda r: [215, 38, 61, 230] if r["ON_LIST"] else [14, 42, 71, int(40 + 160 * r["P"])], axis=1)

    left.caption(f"🔴 Red: the top {top_n} stations most likely to run {kind} in the next hour (the crew list).  \n"
                 "🔵 Dark blue: other stations. Darker and bigger means a higher chance.")
    if only_new:
        left.caption(f"{n_out} stations were already {kind} in the latest hour and are hidden. "
                     "Turn the toggle off to include them.")
    else:
        left.caption(f"Includes {n_out} stations that were already {kind} in the latest hour.")

    right.pydeck_chart(pdk.Deck(
        map_style="light",
        initial_view_state=pdk.ViewState(latitude=41.88, longitude=-87.65, zoom=11),
        layers=[pdk.Layer("ScatterplotLayer", data=risk,
                          get_position=["LON", "LAT"], get_radius="RADIUS",
                          get_fill_color="COLOR", pickable=True)],
        tooltip={"text": "{STATION_NAME}\nChance of running " + kind + " next hour: {CHANCE}"},
    ))

    label = "Not Yet Out, " if only_new else ""
    st.subheader(f"Crew List: {label}Top {top_n} Stations Likely to Run {kind.title()}")
    show = risk.loc[risk["ON_LIST"], ["STATION_NAME", col, "AVG_BIKES", "IS_NEAR_L", "CAPACITY"]].copy()
    show[col] = (show[col].astype(float) * 100).round(0).astype(int)
    show["AVG_BIKES"] = show["AVG_BIKES"].astype(float).round(1)
    show.columns = ["Station", "Chance (%)", "Avg bikes last hour", "Near the L", "Docks"]
    st.dataframe(show, use_container_width=True, hide_index=True)
    if only_new:
        st.caption("In testing, a 25-station list of stations not yet empty caught about 43% of new stockouts "
                   "an hour ahead, about twice as many as each station's usual pattern.")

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
                 .encode(x=alt.X("HOUR_OF_DAY:Q", title="Hour of day (Chicago)",
                                 scale=alt.Scale(domain=[0, 23])),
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
        sid = str(stations.loc[stations["STATION_NAME"] == name, "STATION_ID"].iloc[0]).replace("'", "")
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
