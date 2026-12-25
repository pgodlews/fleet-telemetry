-- Charge-state carry-in, trip label quality and optional consumption worker.
-- No extension, tile files or worker credentials required for core telemetry.
BEGIN;
SET LOCAL lock_timeout = '4s';

-- Resolve event-based HVAC at the start of charging. Unknown (including
-- invalid transitions) must never be treated as confirmation of an off state.
CREATE OR REPLACE FUNCTION charge_hvac_used(p_vin text, t0 timestamptz, t1 timestamptz)
RETURNS boolean LANGUAGE sql STABLE SET search_path = pg_catalog, public AS $$
  WITH events AS (
    (SELECT str_value AS state FROM telemetry
     WHERE vin=p_vin AND field='HvacPower' AND ts BETWEEN t0 - interval '10 minutes' AND t0
     ORDER BY ts DESC LIMIT 1)
    UNION ALL
    SELECT str_value FROM telemetry
    WHERE vin=p_vin AND field='HvacPower' AND ts>t0 AND ts<=t1
  )
  SELECT CASE
    WHEN bool_or(state='HvacPowerStateOn') THEN true
    WHEN bool_and(state IS NOT DISTINCT FROM 'HvacPowerStateOff')
      AND EXISTS (SELECT 1 FROM telemetry WHERE vin=p_vin AND field='HvacPower'
                  AND ts BETWEEN t0 - interval '10 minutes' AND t0) THEN false
    ELSE NULL END
  FROM events
$$;

-- Same column contract as 059 so existing readers can continue during upgrade.
CREATE OR REPLACE VIEW packfade_charge_segments AS
WITH base AS (
  SELECT
    cs.vin,
    cs.session_id,
    cs.started AS seg_start,
    cs.ended   AS seg_end,
    s0.v       AS soc_start,
    s1.v       AS soc_end,
    (s1.v - s0.v) AS soc_gain,
    dc.kwh     AS dc_energy_in_kwh,
    ac.kwh     AS ac_energy_in_kwh,
    COALESCE(tmp.avg_t, tmp.last_t) AS outside_temp_c,
    er1.v - er0.v AS bms_energy_gain_kwh,
    extract(epoch FROM cs.started - fc.ts) / 3600.0 AS hours_since_full_charge,
    extract(epoch FROM cs.ended - cs.started) AS duration_s,
    charge_hvac_used(cs.vin, cs.started, cs.ended) AS hvac_used,
    dcf.is_dc_fast
  FROM charge_sessions cs
  LEFT JOIN LATERAL (
    SELECT x.num_value AS v FROM telemetry x
    WHERE x.vin = cs.vin AND x.field = 'Soc' AND x.num_value IS NOT NULL
      AND x.ts <= cs.started ORDER BY x.ts DESC LIMIT 1) s0 ON TRUE
  LEFT JOIN LATERAL (
    SELECT x.num_value AS v FROM telemetry x
    WHERE x.vin = cs.vin AND x.field = 'Soc' AND x.num_value IS NOT NULL
      AND x.ts <= cs.ended + INTERVAL '60 seconds' ORDER BY x.ts DESC LIMIT 1) s1 ON TRUE
  CROSS JOIN LATERAL (
    -- Sum of positive counter increments inside the session so paused/resumed
    -- sessions on a single plug-in (which do not reset DCChargingEnergyIn) stay accurate.
    SELECT COALESCE(SUM(GREATEST(0, d)), 0) AS kwh FROM (
      SELECT x.num_value - LAG(x.num_value) OVER (ORDER BY x.ts) AS d
      FROM telemetry x
      WHERE x.vin = cs.vin AND x.field = 'DCChargingEnergyIn'
        AND x.num_value IS NOT NULL
        AND x.ts BETWEEN cs.started - INTERVAL '60 seconds' AND cs.ended + INTERVAL '60 seconds'
    ) q
  ) dc
  CROSS JOIN LATERAL (
    SELECT COALESCE(SUM(GREATEST(0, d)), 0) AS kwh FROM (
      SELECT x.num_value - LAG(x.num_value) OVER (ORDER BY x.ts) AS d
      FROM telemetry x
      WHERE x.vin = cs.vin AND x.field = 'ACChargingEnergyIn'
        AND x.num_value IS NOT NULL
        AND x.ts BETWEEN cs.started - INTERVAL '60 seconds' AND cs.ended + INTERVAL '60 seconds'
    ) q
  ) ac
  CROSS JOIN LATERAL (
    SELECT AVG(x.num_value) AS avg_t,
           (SELECT y.num_value FROM telemetry y
            WHERE y.vin = cs.vin AND y.field = 'OutsideTemp' AND y.ts <= cs.started
              AND y.ts > cs.started - INTERVAL '2 hours'
            ORDER BY y.ts DESC LIMIT 1) AS last_t
    FROM telemetry x
    WHERE x.vin = cs.vin AND x.field = 'OutsideTemp' AND x.ts BETWEEN cs.started AND cs.ended
  ) tmp
  LEFT JOIN LATERAL (
    SELECT x.ts FROM telemetry x
    WHERE x.vin = cs.vin AND x.field = 'Soc' AND x.ts <= cs.started AND x.num_value >= 99
    ORDER BY x.ts DESC LIMIT 1) fc ON TRUE
  LEFT JOIN LATERAL (
    SELECT x.num_value AS v FROM telemetry x
    WHERE x.vin = cs.vin AND x.field = 'EnergyRemaining' AND x.ts <= cs.started
    ORDER BY x.ts DESC LIMIT 1) er0 ON TRUE
  LEFT JOIN LATERAL (
    SELECT x.num_value AS v FROM telemetry x
    WHERE x.vin = cs.vin AND x.field = 'EnergyRemaining' AND x.ts <= cs.ended + INTERVAL '60 seconds'
    ORDER BY x.ts DESC LIMIT 1) er1 ON TRUE
  CROSS JOIN LATERAL (
    SELECT EXISTS (
      SELECT 1 FROM telemetry x
      WHERE x.vin = cs.vin AND x.field = 'DCChargingPower'
        AND x.num_value > 0
        AND x.ts BETWEEN cs.started AND cs.ended
    ) AS is_dc_fast
  ) dcf
  WHERE cs.ended IS NOT NULL AND cs.ended > cs.started
)
SELECT
  vin, session_id, seg_start, seg_end,
  ROUND(soc_start::numeric, 3) AS soc_start,
  ROUND(soc_end::numeric, 3)   AS soc_end,
  ROUND(soc_gain::numeric, 3)  AS soc_gain,
  ROUND(dc_energy_in_kwh::numeric, 4) AS dc_energy_in_kwh,
  ROUND(ac_energy_in_kwh::numeric, 4) AS ac_energy_in_kwh,
  CASE WHEN soc_gain > 0 AND dc_energy_in_kwh > 0
       THEN ROUND((dc_energy_in_kwh / (soc_gain / 100.0))::numeric, 3) END AS apparent_capacity_kwh,
  ROUND(outside_temp_c::numeric, 2) AS outside_temp_c,
  ROUND(((soc_start + soc_end) / 2.0)::numeric, 2) AS mean_soc,
  ROUND((dc_energy_in_kwh / NULLIF(duration_s / 3600.0, 0))::numeric, 3) AS mean_power_kw,
  ROUND(hours_since_full_charge::numeric, 2) AS hours_since_full_charge,
  ROUND(bms_energy_gain_kwh::numeric, 3) AS bms_energy_gain_kwh,
  hvac_used,
  is_dc_fast
FROM base;

-- Match 058's BMS observation windows, including delayed updates after
-- arrival. Preserve raw ages and counter movement for audit and rejection.
CREATE OR REPLACE VIEW trip_energy_quality AS
SELECT t.vin,t.started,t.ended,t.distance_km::float8 AS km,
       t.start_lat,t.start_lon,t.end_lat,t.end_lon,
       s.v AS start_soc,f.v AS end_soc,e.v AS start_kwh,
       (s.v-f.v)*e.v/nullif(s.v,0) AS actual_kwh,
       extract(epoch FROM t.started-s.ts)::float8 AS start_age_s,
       extract(epoch FROM t.ended-f.ts)::float8 AS end_age_s,
       extract(epoch FROM t.started-e.ts)::float8 AS energy_age_s,
       a.v AS outside_c,c.gain AS charge_kwh,
       CASE WHEN s.v IS NULL OR f.v IS NULL OR s.v<=0 OR e.v IS NULL OR e.v<=0 THEN 'missing_bms'
            WHEN t.started-s.ts>interval '5 minutes' THEN 'stale_start_soc'
            WHEN t.ended-f.ts>interval '2 minutes' THEN 'stale_end_soc'
            WHEN t.started-e.ts>interval '5 minutes' THEN 'stale_start_energy'
            WHEN c.gain>0.05 THEN 'charging_overlap'
       END AS reject_reason
FROM trips_mat t
LEFT JOIN LATERAL (SELECT ts,num_value AS v FROM telemetry WHERE vin=t.vin AND field='Soc'
  AND ts<=t.started ORDER BY ts DESC LIMIT 1) s ON true
LEFT JOIN LATERAL (SELECT ts,num_value AS v FROM telemetry WHERE vin=t.vin AND field='Soc'
  AND ts<=t.ended+interval '60 seconds' ORDER BY ts DESC LIMIT 1) f ON true
LEFT JOIN LATERAL (SELECT ts,num_value AS v FROM telemetry WHERE vin=t.vin AND field='EnergyRemaining'
  AND ts<=t.started ORDER BY ts DESC LIMIT 1) e ON true
LEFT JOIN LATERAL (SELECT num_value AS v FROM telemetry WHERE vin=t.vin AND field='OutsideTemp'
  AND ts BETWEEN t.started-interval '10 minutes' AND t.started ORDER BY ts DESC LIMIT 1) a ON true
LEFT JOIN LATERAL (
  -- AC and DC may both count the same energy. Keep the larger change.
  SELECT max(delta) AS gain FROM (
    SELECT field,sum(greatest(step,0)) AS delta FROM (
      SELECT field,num_value-lag(num_value) OVER (PARTITION BY field ORDER BY ts) AS step
      FROM telemetry WHERE vin=t.vin AND field IN ('ACChargingEnergyIn','DCChargingEnergyIn')
        AND ts BETWEEN t.started AND t.ended+interval '60 seconds' AND num_value IS NOT NULL
    ) increments GROUP BY field
  ) counters
) c ON true;

-- Trip IDs can change when recent trips are rebuilt. Use timestamps instead.
CREATE TABLE IF NOT EXISTS consumption_trips (
  vin text NOT NULL, started timestamptz NOT NULL, ended timestamptz NOT NULL,
  km float8 NOT NULL, outside_c float8, rest_h float8, actual_kwh float8, end_soc float8,
  start_m float8, end_m float8, terrain_status text NOT NULL, reject_reason text,
  baseline_kwh float8, terrain_kwh float8, train_n integer NOT NULL,
  model_version text NOT NULL, computed_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (vin,started)
);

-- One immutable early-navigation snapshot per journey. Outcomes are joined
-- separately, never used to select the prediction, distance or destination.
CREATE TABLE IF NOT EXISTS consumption_forecasts (
  vin text NOT NULL, started timestamptz NOT NULL, as_of timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(), source text NOT NULL,
  distance_ts timestamptz NOT NULL, destination_ts timestamptz, tesla_ts timestamptz,
  planned_km float8 NOT NULL, soc float8 NOT NULL, capacity_kwh float8 NOT NULL,
  outside_c float8 NOT NULL, rest_h float8, delta_m float8, terrain_status text NOT NULL,
  baseline_kwh float8 NOT NULL, terrain_kwh float8, tesla_soc float8, train_n integer NOT NULL,
  model_version text NOT NULL, PRIMARY KEY (vin,started),
  CHECK (source IN ('live','replay') AND distance_ts<=as_of AND destination_ts<=as_of AND tesla_ts<=as_of)
);

CREATE OR REPLACE VIEW consumption_results AS
SELECT p.*, t.end_soc AS actual_soc,
       (p.soc-t.end_soc)*p.capacity_kwh/100 AS actual_kwh,
       p.soc-100*p.baseline_kwh/p.capacity_kwh AS baseline_soc,
       p.soc-100*coalesce(p.terrain_kwh,p.baseline_kwh)/p.capacity_kwh AS predicted_soc,
       CASE WHEN t.ended IS NULL THEN 'pending'
            WHEN p.as_of>=t.ended OR (p.source='live' AND p.created_at>=t.ended) THEN 'too late'
            WHEN t.reject_reason IS NOT NULL THEN t.reject_reason
            WHEN d.geo_value IS NULL OR m.end_geo IS NULL THEN 'unverified destination'
            WHEN NOT ST_DWithin(d.geo_value,m.end_geo::geography,500) THEN 'different destination'
            ELSE 'matched' END AS outcome
FROM consumption_forecasts p
LEFT JOIN consumption_trips t USING (vin,started)
LEFT JOIN trips_mat m USING (vin,started)
LEFT JOIN telemetry d ON d.vin=p.vin AND d.ts=p.destination_ts AND d.field='DestinationLocation';

DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='consumption_worker') THEN
    CREATE ROLE consumption_worker NOLOGIN;
  END IF;
END $$;
GRANT USAGE ON SCHEMA public TO consumption_worker;
GRANT SELECT ON trip_energy_quality,trips_mat,telemetry TO consumption_worker;
GRANT SELECT,INSERT,UPDATE,DELETE ON consumption_trips TO consumption_worker;
GRANT SELECT,INSERT ON consumption_forecasts TO consumption_worker;
GRANT SELECT ON consumption_trips,consumption_forecasts,consumption_results,trip_energy_quality TO grafana_ro;
COMMIT;
