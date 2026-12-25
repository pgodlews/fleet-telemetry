"""Optional prediction worker. No network access other than PostgreSQL."""
import argparse
from datetime import timedelta
import os
import time
from pathlib import Path

import psycopg
from psycopg.rows import dict_row

from model import Heights, Models

VERSION = "endpoint-v1"

# The end is unknown to the live predictor. Only query fields available by
# the fixed snapshot time. An invalid event supersedes the last good value.
NAV = """
WITH candidates AS (
 SELECT m.vin,m.started,m.started+interval '90 seconds' AS as_of
 FROM trips_mat m
 WHERE m.started BETWEEN %(since)s AND now()-interval '90 seconds'
 AND (%(backfill)s = false OR m.ended < now()-interval '12 minutes')
 AND NOT EXISTS (SELECT 1 FROM consumption_forecasts f
                 WHERE f.vin=m.vin AND f.started=m.started)
)
SELECT c.*,s.field,s.ts,s.num_value,ST_X(s.geo_value::geometry) AS lon,
       ST_Y(s.geo_value::geometry) AS lat
FROM candidates c
CROSS JOIN LATERAL (
 SELECT DISTINCT ON (field) field, ts, num_value, geo_value
 FROM telemetry WHERE vin=c.vin AND ts BETWEEN c.as_of-interval '15 minutes' AND c.as_of
 AND field IN ('Soc','EnergyRemaining','OutsideTemp','Location','DestinationLocation',
               'MilesToArrival','ExpectedEnergyPercentAtTripArrival')
 ORDER BY field,ts DESC
) s ORDER BY c.vin,c.started
"""

HISTORY = """
SELECT q.*,extract(epoch FROM q.started-lag(q.ended) OVER
 (PARTITION BY q.vin ORDER BY q.started))::float8/3600 AS rest_h
FROM trip_energy_quality q WHERE q.ended < now()-interval '12 minutes'
ORDER BY q.vin,q.started
"""

TRIP_COLS = """vin started ended km outside_c rest_h actual_kwh end_soc start_m end_m
terrain_status reject_reason baseline_kwh terrain_kwh train_n model_version""".split()
FORECAST_COLS = """vin started as_of source distance_ts destination_ts tesla_ts planned_km soc
capacity_kwh outside_c rest_h delta_m terrain_status baseline_kwh terrain_kwh tesla_soc
train_n model_version""".split()


def save(conn, table, columns, rows):
    # Table/column names are constants above. Never overwrite a forecast.
    with conn.cursor() as cur:
        cur.executemany(f"INSERT INTO {table} ({','.join(columns)}) VALUES "
                        f"({','.join('%('+k+')s' for k in columns)}) ON CONFLICT DO NOTHING", rows)


def history(conn, heights):
    rows = conn.execute(HISTORY).fetchall()
    heights.enrich(rows)
    for r in rows:
        r["model_version"] = VERSION
        if not r["reject_reason"]:
            if r["km"] < 1:
                r["reject_reason"] = "short_trip"
            elif r["outside_c"] is None:
                r["reject_reason"] = "missing_temperature"
    models = Models(rows)
    for r in rows:
        models.predict(r)
    # Replace only derived replay rows, atomically, including corrections
    # to trip boundaries. Navigation snapshots survive rebuilds and opt-out.
    with conn.transaction():
        conn.execute("DELETE FROM consumption_trips")
        save(conn, "consumption_trips", TRIP_COLS, rows)
    print("Completed trips:", len(rows), "scored:", sum(r["baseline_kwh"] is not None for r in rows))
    return models


def snapshot(vin, start, events, models):
    when = start + timedelta(seconds=90)

    def fresh(key, seconds):
        event = events.get(key)
        if event and 0 <= (when-event["ts"]).total_seconds() <= seconds:
            return event
        return {}

    def value(key, seconds):
        return fresh(key, seconds).get("num_value")

    miles = value("MilesToArrival", 90)
    soc, energy = value("Soc", 90), value("EnergyRemaining", 300)
    temp = value("OutsideTemp", 600)
    if (None in (miles, soc, energy, temp) or not 1 <= miles*1.609344 <= 2000
            or not 0 < soc <= 100 or not 10 <= energy*100/soc <= 500 or not -60 <= temp <= 65):
        return None
    pos = fresh("Location", 45)
    dest = fresh("DestinationLocation", 900)
    tesla = fresh("ExpectedEnergyPercentAtTripArrival", 120)
    # Don't attribute a previous route's estimate to a new destination.
    if dest and dest["ts"] > events["MilesToArrival"]["ts"]+timedelta(seconds=5):
        return None
    if dest and (not tesla or tesla["ts"] < dest["ts"]-timedelta(seconds=5)):
        tesla = {}
    last = max((r["ended"] for r in models.history if r["vin"] == vin and r["ended"] < start), default=None)
    return dict(vin=vin, started=start, as_of=when, km=miles*1.609344, planned_km=miles*1.609344,
                soc=soc, capacity_kwh=100*energy/soc, outside_c=temp,
                rest_h=(start-last).total_seconds()/3600 if last else None,
                start_lon=pos.get("lon"), start_lat=pos.get("lat"),
                end_lon=dest.get("lon"), end_lat=dest.get("lat"),
                distance_ts=events["MilesToArrival"]["ts"], destination_ts=dest.get("ts"),
                tesla_ts=tesla.get("ts"), tesla_soc=tesla.get("num_value"), model_version=VERSION)


def forecasts(conn, heights, models, backfill=False):
    now = conn.execute("SELECT now() AS t").fetchone()["t"]
    since = now.replace(year=1970, month=1, day=1) if backfill else now-timedelta(hours=1)
    groups = {}
    for e in conn.execute(NAV, {"since": since, "backfill": backfill}):
        groups.setdefault((e["vin"], e["started"]), {})[e["field"]] = e
    rows = []
    for (vin, start), events in groups.items():
        row = snapshot(vin, start, events, models)
        if row:
            rows.append(row)
    if not rows:
        return
    heights.enrich(rows)
    for r in rows:
        models.predict(r)
        r["source"] = "replay" if backfill or now-r["as_of"] > timedelta(seconds=90) else "live"
    ready = [r for r in rows if r["baseline_kwh"] is not None]
    if ready:
        with conn.transaction():
            save(conn, "consumption_forecasts", FORECAST_COLS, ready)
        print("Navigation snapshots:", len(ready))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--once", action="store_true", help="rebuild and replay history, then exit")
    args = parser.parse_args()
    terrain = os.getenv("TERRAIN", "0") == "1"
    with psycopg.connect(autocommit=True, row_factory=dict_row, connect_timeout=10,
                         options="-c timezone=UTC -c statement_timeout=90000") as conn:
        if not conn.execute("SELECT pg_try_advisory_lock(hashtext('consumption_worker')) AS held").fetchone()["held"]:
            raise SystemExit("Another worker is running")
        heights = Heights("/dtm" if terrain else None)
        print("Consumption worker", VERSION, "terrain enabled:", terrain)
        models = previous = None
        while True:
            # Rebuild on finalised trips,
            # corrections and daily to pick up late BMS readings / new tiles.
            state = conn.execute("""SELECT count(*) AS n,max(ended) AS last,current_date AS day
                FROM trips_mat WHERE ended<now()-interval '12 minutes'""").fetchone()
            if models is None or state != previous:
                models = history(conn, heights)
                previous = state
                forecasts(conn, heights, models, backfill=True)
            if args.once:
                return
            forecasts(conn, heights, models)
            Path("/tmp/heartbeat").touch()
            time.sleep(20)


if __name__ == "__main__":
    main()
