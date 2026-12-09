"""Live stockout forecast, the same logic as notebook Cell 15 ("Score the latest hour").

Trains gradient boosting on every labeled station-hour and predicts the next hour
for each station's most recent hour. Used by the Airflow DAG's score_forecast task.
"""
import numpy as np
import pandas as pd
from sklearn.ensemble import HistGradientBoostingClassifier

KEYS = ["target_is_weekend", "target_hour_of_day"]
K = 5  # shrinkage strength for the station's usual pattern

BASE_FEATURES = [
    "pct_empty", "pct_full", "avg_bikes", "min_bikes", "max_bikes", "fill_ratio",
    "avg_bikes_change_1h", "capacity", "distance_to_l_km", "is_near_l",
    "hour_sin", "hour_cos", "target_dow", "target_is_weekend",
]
WEATHER_FEATURES = ["target_temp_c", "target_precip_mm"]


def X(frame, features):
    return frame[features].astype(float)


def gbm():
    return HistGradientBoostingClassifier(max_iter=300, learning_rate=0.05,
                                          max_leaf_nodes=31, random_state=42)


def usual_rate(fit_on, apply_to, target):
    prior = (fit_on.groupby(KEYS)[target].mean()
                   .rename("prior").reset_index())
    g = (fit_on.groupby(["station_id"] + KEYS)[target]
               .agg(["sum", "count"]).reset_index()
               .merge(prior, on=KEYS))
    g["rate"] = (g["sum"] + K * g["prior"]) / (g["count"] + K)
    out = (apply_to[["station_id"] + KEYS]
             .merge(g[["station_id"] + KEYS + ["rate"]], on=["station_id"] + KEYS, how="left")
             .merge(prior, on=KEYS, how="left"))
    return (out["rate"].fillna(out["prior"])
                       .fillna(fit_on[target].mean())
                       .to_numpy())


def out_of_fold_rate(frame, target):
    """Each week's rate comes only from the other weeks, so no row sees its own outcome."""
    weeks = frame["hour_utc"].dt.to_period("W").astype(str).to_numpy()
    result = np.empty(len(frame))
    for w in np.unique(weeks):
        in_week = weeks == w
        result[in_week] = usual_rate(frame[~in_week], frame[in_week], target)
    return result


def score_latest(raw: pd.DataFrame) -> pd.DataFrame:
    """raw = SELECT * FROM DIVVY.PROD_SERVING.SRV_FORECAST_FEATURES (any column case)."""
    df = raw.copy()
    df.columns = [c.lower() for c in df.columns]
    df["hour_utc"] = pd.to_datetime(df["hour_utc"])
    df["target_hour_utc"] = pd.to_datetime(df["target_hour_utc"])
    df["hour_sin"] = np.sin(2 * np.pi * df["target_hour_of_day"] / 24)
    df["hour_cos"] = np.cos(2 * np.pi * df["target_hour_of_day"] / 24)

    labeled = df[df["target_empty"].notna()].copy()
    labeled["target_empty"] = labeled["target_empty"].astype(int)
    labeled["target_full"] = labeled["target_full"].astype(int)

    latest = df[df["target_empty"].isna() & (df["hour_utc"] == df["hour_utc"].max())].copy()
    if latest.empty:
        raise ValueError("No unlabeled rows for the latest hour: is srv_forecast_features current?")

    out = latest[["station_id", "hour_utc", "target_hour_utc"]].copy()
    for target in ["target_empty", "target_full"]:
        kind = target.split("_")[1]
        usual = "usual_rate_" + kind
        labeled[usual] = out_of_fold_rate(labeled, target)
        latest[usual] = usual_rate(labeled, latest, target)
        f = BASE_FEATURES + [usual] + WEATHER_FEATURES
        m = gbm().fit(X(labeled, f), labeled[target])
        out["p_" + kind] = m.predict_proba(X(latest, f))[:, 1]

    out["scored_at"] = pd.Timestamp.now("UTC").tz_localize(None)
    out.columns = [c.upper() for c in out.columns]
    return out
