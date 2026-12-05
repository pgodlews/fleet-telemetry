-- ============================================================
-- 059_pm_audit_fixes.sql — predictive maintenance audit fixes
-- and descoping of invalid proxies (2026-12-01 review)
--
-- Fixes verified against live production data (1.85M rows, 7 months):
--
--   1. Alert parser & suspension alerts (BUG-3):
--      Real Tesla alerts always carry descriptive suffixes
--      (e.g. UI_a111_DashcamUsbDriveNotSuperSpeed, RCM2_a254_ens2Sht2Gnd,
--      APP_w207_autosteerUnavailable). Exact-match rules for UI_a006,
--      BMS_f064, PCS_f001, DI_f001 and all 24 TSB descriptions never
--      matched real alerts, and real ECU prefixes (RCM2_*, APP_*,
--      VCFRONT_*, VCLEFT_*, VCSEC_*, EPBL_*) fell through to Other/INFO.
--      alert_base_code() strips the descriptive suffix; parsed_alerts
--      and suspension_alerts now match on the base code and cover all
--      observed ECUs.
--
--   2. Suspension — LateralAcceleration unit bug + descope looseness (BUG-1):
--      LateralAcceleration is streamed in m/s^2 (not g; prod range
--      -5.45 to +4.89 m/s^2). The 0.05 threshold rejected 80.2% of
--      highway minutes, freezing suspension_summary at 2026-08-03.
--      Straight-highway filtering is corrected to 0.50 m/s^2 (~0.05 g)
--      so Dashboard 10's informational panels populate accurately.
--      DESCOPED: the 1-minute lateral-accel stddev looseness proxy is
--      removed from risk scoring — highway lateral-accel variance
--      measures road curvature, not bushing wear. Suspension risk is
--      now driven solely by factory chassis alerts (UI_a006*/CH_*/TAS_*).
--
--   3. Fast window-based vehicle_state_1h + 12V fixes (BUG-7, BUG-8, BUG-13):
--      vehicle_state_1h is rewritten from 7 correlated subqueries per
--      hour (16.3 s hourly) to a single-pass window carry-forward, and
--      adds sentry_in_hour / hvac_in_hour.
--      low_voltage_wakeups_1d now drives off vehicle_state_1h so
--      sleep_hours counts ALL clean parked hours (including silent
--      sleep hours) and excludes Sentry Mode and HVAC-on hours.
--      low_voltage_diagnostics requires an absolute floor of >= 4.0
--      cycling hours/day (preventing false triggers on 1.2 vs 0.59).
--      LOW_VOLTAGE_BATTERY_DEGRADATION_LIKELY is registered in
--      pm_status_dictionary at base_score 60 (WARNING — never CRITICAL).
--      battery_rest_capacity is migrated to vehicle_state_1h (fixing
--      the MAX(Gear) ASCII bug where 'invalid' > 'ShiftStateD').
--
--   4. Heat pump COP proxy DESCOPED (BUG-4, BUG-5):
--      Once non-rest hours contaminated by MAX(Gear) are removed via
--      vehicle_state_1h, only 31 qualifying parked HVAC-on hours exist
--      in 7 months of production data (~1 hour/week). Parked hourly
--      PackCurrent*PackVoltage/deltaT is structurally starved on real
--      driving patterns and mixes heating, cooling, warmup transients
--      and battery preheating; no Grafana dashboard queries it.
--      heat_pump_diagnostics / heat_pump_status return no rows
--      (stopping un-gated noise from leaking into
--      risk scores), heat_pump_cop_1d is dropped from the refresh
--      rotation, and heat_pump is descoped from health scoring. Real
--      HVAC faults continue to surface through CC_* alerts.
--
--   5. Drivetrain thermal normalization & torque descoping (BUG-9, BUG-10, BUG-11):
--      drivetrain_highway_1d excludes charging hours via vehicle_state_1h
--      and computes temperature rise above ambient (Temp - OutsideTemp)
--      via telemetry_1h. drivetrain_diagnostics uses non-overlapping
--      90-day baselines on ambient-normalized temperature rise (so
--      seasonal warming does not trigger false overheats) and raises
--      the unvalidated stator ceiling from 120 C to 145 C (normal
--      Supercharger stator preheating reaches 120 C in prod).
--      DESCOPED: driver-chosen peak_regen_torque / peak_accel_torque
--      drops are no longer flagged as DRIVE_UNIT_DEGRADATION_LIKELY
--      (they reflect driving style, traction, and cold/high-SOC BMS
--      limits, not hardware wear).
--      dual_motor_highway_1d filters CAN sentinel values (DiAxleSpeed* > 0)
--      and uses non-overlapping baselines; ct_tonneau_daily_1d only
--      counts mid-travel stuck hours (2 < open_pct < 98).
--
--   6. Regen & Brake Semi-only field fix + descoping (BUG-2):
--      LifetimeEnergyUsedDrive is Semi-truck only (vehicle_data.proto)
--      and LifetimeEnergyGainedRegen is never emitted on passenger cars
--      (0 rows in prod). regen_brake_diagnostics now derives efficiency
--      from COALESCE(lifetime_energy_used_drive, lifetime_energy_used)
--      with NULL-safe deltas (never GREATEST(NULL, 0) = 0), keeps regen
--      energy columns NULL when absent, and uses non-overlapping
--      baselines. brake_wear_estimate reports NULL regen ratio instead
--      of 0.0 / 'Very light regen'.
--      DESCOPED: regen_brake_score is removed from predictive health
--      scoring (Semi-only regen counters, driver-demand torque, and
--      unadjusted Wh/mi are superseded by route_efficiency).
--
--   7. Standards-based HV Isolation thresholds (FMVSS 305 / ISO 6469-3):
--      isolation_resistance_diagnostics now scales thresholds to daily
--      pack voltage at 500 Ohm/V (CRITICAL: < max(100, 0.5*V) kOhm,
--      i.e. ~200 kOhm at 400 V, ~400 kOhm at 800 V; WARNING: 1000 Ohm/V).
--
--   8. Scoring, dictionary, freshness & refresh list (BUG-5, BUG-7, BUG-12):
--      pm_status_dictionary gets exact keys emitted by all active views.
--      telemetry_last_ts / telemetry_age_h now include live telemetry
--      reporting (alerts_last_ts) so healthy live vehicles no longer
--      show 22.5 h age every evening. Un-gated trend_pct modifiers are
--      removed from subsystem_risk_score() calls. Obsolete matviews
--      (pcs_health_1d, pcs_health_1w, heat_pump_cop_1d) are removed
--      from predictive_matview_list().
--
--   9. Packfade charge-session view (packfade_charge_segments):
--      Provides DCChargingEnergyIn / dSOC per charge session (~1% scatter
--      in prod vs ~15-35% scatter for 30 s drive V*I integration).
--
-- All view column lists of 001-058 views are preserved for FORCE=1
-- re-run compatibility. Idempotent.
-- ============================================================

-- ------------------------------------------------------------------
-- 1. Alert base-code helper, parsed_alerts, suspension_alerts (BUG-3)
-- ------------------------------------------------------------------
CREATE OR REPLACE FUNCTION alert_base_code(p_name TEXT)
RETURNS TEXT LANGUAGE sql IMMUTABLE SET search_path = public, pg_catalog AS $$
  SELECT CASE
    WHEN p_name IS NULL THEN NULL
    WHEN position('_' IN p_name) > 0
     AND position('_' IN substring(p_name FROM position('_' IN p_name) + 1)) > 0
    THEN split_part(p_name, '_', 1) || '_' || split_part(p_name, '_', 2)
    ELSE p_name
  END
$$;
COMMENT ON FUNCTION alert_base_code(TEXT) IS
  'Strip the descriptive suffix from a Fleet Telemetry alert name
   (e.g. UI_a111_DashcamUsbDriveNotSuperSpeed -> UI_a111) (059).';

CREATE OR REPLACE VIEW parsed_alerts AS
SELECT
  a.ts,
  a.vin,
  a.name AS alert_code,
  a.audience,
  a.started_at,
  a.ended_at,
  (a.ended_at IS NULL
   AND COALESCE(a.started_at, a.ts) > now() - alert_active_window()
   AND NOT alert_is_ignored(a.vin, a.name)) AS is_active,
  -- Subsystem (covering all real Tesla ECU prefixes)
  CASE
    WHEN a.name LIKE 'BMS\_%'  THEN 'BMS'
    WHEN a.name LIKE 'DI\_%'   THEN 'Drive Inverter'
    WHEN a.name LIKE 'UI\_%'   THEN 'User Interface'
    WHEN a.name LIKE 'PCS\_%'  THEN 'Power Conversion'
    WHEN a.name LIKE 'CH\_%' OR a.name LIKE 'TAS\_%' THEN 'Chassis'
    WHEN a.name LIKE 'CC\_%'   THEN 'Climate Control'
    WHEN a.name LIKE 'CP\_%'   THEN 'Charge Port'
    WHEN a.name LIKE 'TP\_%'   THEN 'Tire Pressure'
    WHEN a.name LIKE 'AT\_%' OR a.name LIKE 'APP\_%' THEN 'Autopilot'
    WHEN a.name LIKE 'RCM%'    THEN 'Restraint'
    WHEN a.name LIKE 'VCFRONT\_%' OR a.name LIKE 'VCLEFT\_%'
      OR a.name LIKE 'VCRIGHT\_%' OR a.name LIKE 'VCSEC\_%' THEN 'Vehicle Controller'
    WHEN a.name LIKE 'EPB%' OR a.name LIKE 'ESP\_%' OR a.name LIKE 'IBST\_%' THEN 'Brakes / Stability'
    ELSE 'Other'
  END AS subsystem,
  -- Severity (matched on base code first, then ECU + severity letter)
  CASE
    WHEN alert_base_code(a.name) = 'UI_a111' THEN 'INFO'
    WHEN alert_base_code(a.name) IN ('UI_a006', 'BMS_f064', 'PCS_f001', 'DI_f001') THEN 'CRITICAL'
    WHEN a.name ~ '^(BMS|DI|PCS|CH|CC|RCM[0-9]*|EPB[A-Z]*|ESP|IBST|TAS|VC[A-Z]+|APP)_f' THEN 'CRITICAL'
    WHEN alert_base_code(a.name) = 'BMS_u018' THEN 'URGENT'
    WHEN a.name ~ '^(BMS|DI|PCS|CH|CC|RCM[0-9]*|EPB[A-Z]*|ESP|IBST|TAS|VC[A-Z]+|APP)_u' THEN 'URGENT'
    -- APP_w* are routine driver-assist notices (camera blocked, rain, lane departure)
    WHEN a.name LIKE 'APP\_w%' THEN 'INFO'
    WHEN a.name ~ '^(BMS|DI|PCS|UI|CH|CC|CP|TP|AT|RCM[0-9]*|EPB[A-Z]*|ESP|IBST|TAS|VC[A-Z]+)_a' THEN 'WARNING'
    ELSE 'INFO'
  END AS severity,
  -- Human-readable descriptions matched on base code (works with suffixed names)
  CASE alert_base_code(a.name)
    WHEN 'UI_a006' THEN
      'Chassis/alignment abnormal — suspension or steering component fault (SB-21-31-001: Steering Rack Replacement)'
    WHEN 'UI_a111' THEN
      'Dashcam USB drive not SuperSpeed (informational — USB bandwidth/enumeration notice)'
    WHEN 'UI_a112' THEN
      'USB device error — check dashcam/Sentry storage media'
    WHEN 'UI_a161' THEN
      'eCall temporarily unavailable — cellular/modem connectivity notice'
    WHEN 'BMS_f064' THEN
      'BMS critical fault 064 — contactor weld or isolation fault, immediate service required (SB-23-00-009)'
    WHEN 'BMS_f065' THEN
      'BMS critical fault 065 — pyro fuse blown, vehicle immobilised, tow required'
    WHEN 'BMS_u018' THEN
      'BMS urgent 018 — cell voltage imbalance > 100 mV detected, schedule battery service (SB-22-00-012)'
    WHEN 'BMS_u019' THEN
      'BMS urgent 019 — pack thermal runaway warning, inspect cooling system immediately'
    WHEN 'BMS_u020' THEN
      'BMS urgent 020 — heater fault causing reduced cold-weather range'
    WHEN 'BMS_a001' THEN
      'BMS alert 001 — charging power reduced due to high pack temperature'
    WHEN 'BMS_a002' THEN
      'BMS alert 002 — charging power reduced due to low pack temperature'
    WHEN 'BMS_a003' THEN
      'BMS alert 003 — regenerative braking limited due to cold battery'
    WHEN 'PCS_a016' THEN
      'PCS alert 016 — onboard charger derating, inspect Gen-3 charger (SB-22-10-005)'
    WHEN 'PCS_f001' THEN
      'PCS fault 001 — charging system failure, discontinue charging immediately'
    WHEN 'PCS_u002' THEN
      'PCS urgent 002 — charge port over-temperature, inspect connector pins'
    WHEN 'DI_f001' THEN
      'Drive inverter fault — motor phase short or IGBT desaturation, reduce power (SB-21-17-003)'
    WHEN 'DI_u003' THEN
      'Drive inverter urgent 003 — inverter over-temperature, power reduced, inspect coolant loop'
    WHEN 'DI_u004' THEN
      'Drive inverter urgent 004 — stator over-temperature, sustained high load likely cause'
    WHEN 'DI_a005' THEN
      'Drive inverter alert 005 — torque command vs actual mismatch > 5 %, monitor for degradation'
    WHEN 'CP_a007' THEN
      'Charge port alert 007 — latch or proximity sensor intermittent fault, clean port'
    WHEN 'CP_a008' THEN
      'Charge port alert 008 — charge port door actuator fault'
    WHEN 'CP_a053' THEN
      'Charge port alert 053 — connector latched without pilot signal (EVSE/cable handshake)'
    WHEN 'CP_a054' THEN
      'Charge port alert 054 — charge cable not fully secured/latched'
    WHEN 'CH_u001' THEN
      'Chassis urgent 001 — brake booster pressure low, inspect brake system (SB-20-31-002)'
    WHEN 'CH_u002' THEN
      'Chassis urgent 002 — suspension height sensor out of range, inspect air suspension'
    WHEN 'CC_a001' THEN
      'Climate alert 001 — HVAC compressor duty cycle abnormal, refrigerant level may be low'
    WHEN 'CC_a002' THEN
      'Climate alert 002 — cabin heater efficiency reduced, inspect PTC heater'
    WHEN 'TP_a001' THEN
      'Tire pressure alert — one or more tires significantly under-inflated'
    WHEN 'AT_a001' THEN
      'Autopilot alert 001 — camera calibration required, drive above 25 mph for 20 min'
    WHEN 'RCM2_a254' THEN
      'Restraint Control Module alert 254 — ENS2 signal short-to-ground detected; monitor recurrence'
    WHEN 'APP_w207' THEN
      'Autopilot notice — Autosteer temporarily unavailable'
    WHEN 'APP_w269' THEN
      'Autopilot notice — Autopilot features temporarily limited'
    WHEN 'APP_w304' THEN
      'Autopilot notice — camera blocked or blinded'
    ELSE a.name || ' — refer to Tesla service manual or TSB database'
  END AS description,
  (SELECT num_value FROM telemetry t
   WHERE t.vin = a.vin AND t.field = 'VehicleSpeed'
     AND t.ts <= a.ts ORDER BY t.ts DESC LIMIT 1) AS vehicle_speed_at_alert,
  (SELECT regexp_replace(str_value, '^DetailedChargeState', '') FROM telemetry t
   WHERE t.vin = a.vin AND t.field = 'DetailedChargeState'
     AND t.ts <= a.ts ORDER BY t.ts DESC LIMIT 1) AS charge_state_at_alert,
  (SELECT str_value FROM telemetry t
   WHERE t.vin = a.vin AND t.field = 'Gear'
     AND t.ts <= a.ts ORDER BY t.ts DESC LIMIT 1) AS gear_at_alert,
  (SELECT num_value FROM telemetry t
   WHERE t.vin = a.vin AND t.field = 'BatteryLevel'
     AND t.ts <= a.ts ORDER BY t.ts DESC LIMIT 1) AS battery_level_at_alert,
  (SELECT num_value FROM telemetry t
   WHERE t.vin = a.vin AND t.field = 'ACChargingPower'
     AND t.ts <= a.ts ORDER BY t.ts DESC LIMIT 1) AS ac_power_at_alert,
  (SELECT num_value FROM telemetry t
   WHERE t.vin = a.vin AND t.field = 'DCChargingPower'
     AND t.ts <= a.ts ORDER BY t.ts DESC LIMIT 1) AS dc_power_at_alert
FROM vehicle_alerts a;

CREATE OR REPLACE VIEW suspension_alerts AS
SELECT
  ts, vin, name AS alert_code, audience, started_at, ended_at,
  CASE
    WHEN alert_base_code(name) = 'UI_a006' THEN 'CRITICAL'
    WHEN name LIKE 'CH\_f%' OR name LIKE 'TAS\_f%' THEN 'CRITICAL'
    WHEN name LIKE 'CH\_u%' OR name LIKE 'TAS\_u%' THEN 'URGENT'
    WHEN name LIKE 'CH\_%'  OR name LIKE 'TAS\_%'  THEN 'WARNING'
    ELSE 'INFO'
  END AS severity,
  CASE alert_base_code(name)
    WHEN 'UI_a006' THEN 'Chassis/alignment issue detected — inspect suspension immediately'
    ELSE 'Suspension-related alert: ' || name
  END AS description
FROM vehicle_alerts
WHERE alert_base_code(name) = 'UI_a006'
   OR name LIKE 'CH\_%'
   OR name LIKE 'TAS\_%';

-- ------------------------------------------------------------------
-- 2. Rebuild matviews: fast vehicle_state_1h, 12V clean sleep hours,
--    suspension m/s^2 filter, ambient-normalized drivetrain,
--    dual-motor sentinel guard, Cybertruck tonneau stuck_hours fix
-- ------------------------------------------------------------------
SELECT ft_rebuild_capture(ARRAY[
  'vehicle_state_1h',
  'low_voltage_wakeups_1d',
  'suspension_steering_1d',
  'drivetrain_highway_1d',
  'dual_motor_highway_1d',
  'ct_tonneau_daily_1d'
]) AS captured_dependents;

SELECT ft_rebuild_drop(ARRAY[
  'vehicle_state_1h',
  'low_voltage_wakeups_1d',
  'suspension_steering_1d',
  'drivetrain_highway_1d',
  'dual_motor_highway_1d',
  'ct_tonneau_daily_1d'
]);

-- 2a. Single-pass window vehicle_state_1h (replaces 7 correlated subqueries/hour)
CREATE MATERIALIZED VIEW vehicle_state_1h AS
WITH bounds AS (
  SELECT vin, date_trunc('hour', MIN(bucket)) AS first_h, date_trunc('hour', MAX(bucket)) AS last_h
  FROM telemetry_1h
  GROUP BY vin
),
hours AS (
  SELECT b.vin, g AS bucket
  FROM bounds b, generate_series(b.first_h, b.last_h, INTERVAL '1 hour') g
),
hourly_ev AS (
  SELECT
    vin,
    time_bucket('1 hour', ts) AS bucket,
    LAST(str_value, ts) FILTER (WHERE field = 'Gear') AS gear_end,
    MAX(ts)             FILTER (WHERE field = 'Gear') AS gear_end_ts,
    COALESCE(BOOL_OR(str_value NOT IN ('P', 'ShiftStateP', 'invalid', '')) FILTER (WHERE field = 'Gear'), FALSE) AS gear_moved,
    LAST(num_value, ts) FILTER (WHERE field = 'VehicleSpeed') AS speed_end,
    MAX(ts)             FILTER (WHERE field = 'VehicleSpeed') AS speed_end_ts,
    COALESCE(BOOL_OR(num_value > 0) FILTER (WHERE field = 'VehicleSpeed'), FALSE) AS moving_in_hour,
    LAST(regexp_replace(str_value, '^DetailedChargeState', ''), ts) FILTER (WHERE field = 'DetailedChargeState') AS charge_end,
    MAX(ts)             FILTER (WHERE field = 'DetailedChargeState') AS charge_end_ts,
    COALESCE(BOOL_OR(regexp_replace(str_value, '^DetailedChargeState', '') IN ('Charging', 'Starting')) FILTER (WHERE field = 'DetailedChargeState'), FALSE) AS charging_state_in_hour,
    COALESCE(BOOL_OR(num_value > 0) FILTER (WHERE field IN ('ACChargingPower', 'DCChargingPower')), FALSE) AS charge_power_in_hour,
    COALESCE(BOOL_OR(str_value = 'SentryModeStateArmed') FILTER (WHERE field = 'SentryMode'), FALSE) AS sentry_in_hour,
    COALESCE(BOOL_OR(str_value = 'HvacPowerStateOn') FILTER (WHERE field = 'HvacPower'), FALSE) AS hvac_in_hour
  FROM telemetry
  WHERE field IN (
    'Gear', 'VehicleSpeed', 'DetailedChargeState',
    'ACChargingPower', 'DCChargingPower', 'SentryMode', 'HvacPower'
  )
  GROUP BY 1, 2
),
joined AS (
  SELECT
    h.vin, h.bucket,
    COALESCE(e.gear_moved, FALSE) AS gear_moved,
    COALESCE(e.moving_in_hour, FALSE) AS moving_in_hour,
    COALESCE(e.charging_state_in_hour, FALSE) AS charging_state_in_hour,
    COALESCE(e.charge_power_in_hour, FALSE) AS charge_power_in_hour,
    COALESCE(e.sentry_in_hour, FALSE) AS sentry_in_hour,
    COALESCE(e.hvac_in_hour, FALSE) AS hvac_in_hour,
    LAG(e.gear_end)      OVER w AS prev_gear,
    LAG(e.gear_end_ts)   OVER w AS prev_gear_ts,
    LAG(e.speed_end)     OVER w AS prev_speed,
    LAG(e.speed_end_ts)  OVER w AS prev_speed_ts,
    LAG(e.charge_end)    OVER w AS prev_charge,
    LAG(e.charge_end_ts) OVER w AS prev_charge_ts
  FROM hours h
  LEFT JOIN hourly_ev e ON e.vin = h.vin AND e.bucket = h.bucket
  WINDOW w AS (PARTITION BY h.vin ORDER BY h.bucket)
),
grp AS (
  SELECT j.*,
    COUNT(prev_gear_ts)   OVER (PARTITION BY vin ORDER BY bucket) AS g_grp,
    COUNT(prev_speed_ts)  OVER (PARTITION BY vin ORDER BY bucket) AS s_grp,
    COUNT(prev_charge_ts) OVER (PARTITION BY vin ORDER BY bucket) AS c_grp
  FROM joined j
),
raw AS (
  SELECT vin, bucket,
    FIRST_VALUE(prev_gear)      OVER (PARTITION BY vin, g_grp ORDER BY bucket) AS gear_start,
    FIRST_VALUE(prev_gear_ts)   OVER (PARTITION BY vin, g_grp ORDER BY bucket) AS gear_start_ts,
    gear_moved,
    FIRST_VALUE(prev_speed)     OVER (PARTITION BY vin, s_grp ORDER BY bucket) AS speed_start,
    FIRST_VALUE(prev_speed_ts)  OVER (PARTITION BY vin, s_grp ORDER BY bucket) AS speed_start_ts,
    moving_in_hour,
    FIRST_VALUE(prev_charge)    OVER (PARTITION BY vin, c_grp ORDER BY bucket) AS charge_start,
    FIRST_VALUE(prev_charge_ts) OVER (PARTITION BY vin, c_grp ORDER BY bucket) AS charge_start_ts,
    charging_state_in_hour,
    charge_power_in_hour,
    sentry_in_hour,
    hvac_in_hour
  FROM grp
),
classified AS (
  SELECT r.*,
    COALESCE(r.gear_start_ts >= r.bucket - state_validity_window(), FALSE) AS known,
    (COALESCE(r.gear_start, '') IN ('P', 'ShiftStateP', 'invalid', '')
     AND NOT r.gear_moved
     AND NOT r.moving_in_hour
     AND NOT COALESCE(r.speed_start_ts >= r.bucket - state_validity_window() AND r.speed_start > 0, FALSE)) AS parked,
    (COALESCE(r.charge_start IN ('Charging', 'Starting') AND r.charge_start_ts >= r.bucket - state_validity_window(), FALSE)
     OR r.charging_state_in_hour
     OR r.charge_power_in_hour) AS charging
  FROM raw r
)
SELECT vin, bucket,
  gear_start, gear_start_ts, gear_moved, speed_start, speed_start_ts, moving_in_hour,
  charge_start, charge_start_ts, charging_state_in_hour, charge_power_in_hour,
  known, parked, charging,
  CASE WHEN known THEN parked AND NOT charging END AS at_rest,
  sentry_in_hour,
  hvac_in_hour
FROM classified;

CREATE UNIQUE INDEX vehicle_state_1h_uq ON vehicle_state_1h (vin, bucket);
COMMENT ON MATERIALIZED VIEW vehicle_state_1h IS
  'Single-pass window carry-forward of Gear / VehicleSpeed / DetailedChargeState
   per vehicle-hour plus in-hour Sentry/HVAC flags (059; replaces 046 correlated
   LATERAL queries).';

-- 2b. low_voltage_wakeups_1d: count ALL clean parked hours (including silent sleep)
CREATE MATERIALIZED VIEW low_voltage_wakeups_1d AS
WITH tagged AS (
  SELECT
    st.bucket,
    st.vin,
    COALESCE(s.dcdc_true_samples, 0)  AS dcdc_true_samples,
    COALESCE(s.dcdc_false_samples, 0) AS dcdc_false_samples,
    COALESCE(s.dcdc_total_samples, 0) AS dcdc_total_samples,
    (st.at_rest IS TRUE AND NOT st.sentry_in_hour AND NOT st.hvac_in_hour) AS clean_sleep
  FROM vehicle_state_1h st
  LEFT JOIN low_voltage_samples_1h s ON s.vin = st.vin AND s.bucket = st.bucket
)
SELECT
  time_bucket('1 day', bucket) AS bucket,
  vin,
  COUNT(*) FILTER (WHERE clean_sleep) AS sleep_hours,
  COUNT(*) FILTER (WHERE clean_sleep AND dcdc_true_samples > 0 AND dcdc_false_samples > 0) AS dcdc_cycling_sleep_hours,
  COUNT(*) FILTER (WHERE clean_sleep AND dcdc_true_samples > 0 AND dcdc_false_samples = 0) AS dcdc_always_on_sleep_hours,
  COALESCE(SUM(dcdc_true_samples) FILTER (WHERE clean_sleep), 0) AS dcdc_true_samples_during_sleep
FROM tagged
GROUP BY 1, 2;

CREATE UNIQUE INDEX low_voltage_wakeups_1d_uq ON low_voltage_wakeups_1d (vin, bucket);
COMMENT ON MATERIALIZED VIEW low_voltage_wakeups_1d IS
  'Daily parked/sleep DC-DC activity normalized to ALL clean parked hours from
   vehicle_state_1h (including silent sleep hours), excluding Sentry Mode and
   HVAC-on hours (059).';

-- 2c. suspension_steering_1d: LateralAcceleration is in m/s^2 (0.50 m/s^2 ~= 0.05 g)
CREATE MATERIALIZED VIEW suspension_steering_1d AS
SELECT
  time_bucket('1 day', bucket) AS bucket,
  vin,
  COUNT(*) FILTER (WHERE speed_avg > 50) AS highway_minutes,
  COUNT(*) FILTER (WHERE speed_avg > 50 AND ABS(lat_accel_avg) < 0.50) AS straight_highway_minutes,
  AVG(lat_accel_avg) FILTER (WHERE speed_avg > 50 AND ABS(lat_accel_avg) < 0.50) AS lat_accel_drift,
  STDDEV(lat_accel_avg) FILTER (WHERE speed_avg > 50) AS lat_accel_stddev,
  MAX(lat_accel_max_abs) FILTER (WHERE speed_avg > 50) AS lat_accel_max_abs
FROM suspension_samples_1m
GROUP BY 1, vin;

CREATE UNIQUE INDEX suspension_steering_1d_uq ON suspension_steering_1d (vin, bucket);
COMMENT ON MATERIALIZED VIEW suspension_steering_1d IS
  'Informational daily highway lateral-acceleration stats in m/s^2 (straight
   threshold fixed from 0.05 to 0.50 m/s^2 ~= 0.05 g in 059). Not a risk score
   input: highway lateral-accel variance reflects road curvature, not bushing wear.';

-- 2d. drivetrain_highway_1d: exclude charging hours + compute ambient temp rise
CREATE MATERIALIZED VIEW drivetrain_highway_1d AS
WITH joined AS (
  SELECT
    d.*,
    COALESCE(st.charging, FALSE) AS is_charging,
    ot.avg_v AS outside_temp_avg
  FROM drivetrain_samples_1h d
  LEFT JOIN vehicle_state_1h st ON st.vin = d.vin AND st.bucket = d.bucket
  LEFT JOIN telemetry_1h ot ON ot.vin = d.vin AND ot.bucket = d.bucket AND ot.field = 'OutsideTemp'
)
SELECT
  time_bucket('1 day', bucket) AS bucket,
  vin,
  COUNT(*) FILTER (WHERE vehicle_speed_max > 50 AND NOT is_charging) AS highway_hours,
  MAX(inverter_temp_max) FILTER (WHERE vehicle_speed_max > 50 AND NOT is_charging) AS inverter_temp_max,
  MAX(heatsink_temp_max) FILTER (WHERE vehicle_speed_max > 50 AND NOT is_charging) AS heatsink_temp_max,
  MAX(stator_temp_max)   FILTER (WHERE vehicle_speed_max > 50 AND NOT is_charging) AS stator_temp_max,
  MIN(peak_regen_torque) FILTER (WHERE vehicle_speed_max > 50 AND NOT is_charging) AS peak_regen_torque,
  MAX(peak_accel_torque) FILTER (WHERE vehicle_speed_max > 50 AND NOT is_charging) AS peak_accel_torque,
  MAX(motor_current_max) FILTER (WHERE vehicle_speed_max > 50 AND NOT is_charging) AS motor_current_max,
  -- Appended (059): temperature rise above ambient (C) so seasonal warming
  -- does not trigger false inverter/heatsink/stator overheat alerts.
  MAX(inverter_temp_max - outside_temp_avg) FILTER (WHERE vehicle_speed_max > 50 AND NOT is_charging AND outside_temp_avg IS NOT NULL) AS inv_temp_rise_max,
  MAX(heatsink_temp_max - outside_temp_avg) FILTER (WHERE vehicle_speed_max > 50 AND NOT is_charging AND outside_temp_avg IS NOT NULL) AS hs_temp_rise_max,
  MAX(stator_temp_max   - outside_temp_avg) FILTER (WHERE vehicle_speed_max > 50 AND NOT is_charging AND outside_temp_avg IS NOT NULL) AS st_temp_rise_max
FROM joined
GROUP BY 1, vin;

CREATE UNIQUE INDEX drivetrain_highway_1d_uq ON drivetrain_highway_1d (vin, bucket);
COMMENT ON MATERIALIZED VIEW drivetrain_highway_1d IS
  'Daily highway drivetrain temperatures and peak torques excluding charging
   hours (prevents stator battery-heating from contaminating highway max),
   with temperature rise above ambient (059).';

-- 2e. dual_motor_highway_1d: guard against -3276.8 CAN sentinel in axle speeds
CREATE MATERIALIZED VIEW dual_motor_highway_1d AS
SELECT
  time_bucket('1 day', bucket) AS bucket,
  vin,
  COUNT(*) FILTER (WHERE vehicle_speed_max > 50) AS highway_hours,
  MAX(inv_temp_f)  FILTER (WHERE vehicle_speed_max > 50) AS inv_temp_f_max,
  MAX(hs_temp_f)   FILTER (WHERE vehicle_speed_max > 50) AS hs_temp_f_max,
  MAX(st_temp_f)   FILTER (WHERE vehicle_speed_max > 50) AS st_temp_f_max,
  AVG(inv_temp_f)  FILTER (WHERE vehicle_speed_max > 50) AS inv_temp_f_avg,
  AVG(hs_temp_f)   FILTER (WHERE vehicle_speed_max > 50) AS hs_temp_f_avg,
  AVG(st_temp_f)   FILTER (WHERE vehicle_speed_max > 50) AS st_temp_f_avg,
  MAX(inv_temp_r)  FILTER (WHERE vehicle_speed_max > 50) AS inv_temp_r_max,
  MAX(hs_temp_r)   FILTER (WHERE vehicle_speed_max > 50) AS hs_temp_r_max,
  MAX(st_temp_r)   FILTER (WHERE vehicle_speed_max > 50) AS st_temp_r_max,
  AVG(inv_temp_r)  FILTER (WHERE vehicle_speed_max > 50) AS inv_temp_r_avg,
  AVG(hs_temp_r)   FILTER (WHERE vehicle_speed_max > 50) AS hs_temp_r_avg,
  AVG(st_temp_r)   FILTER (WHERE vehicle_speed_max > 50) AS st_temp_r_avg,
  AVG(axle_speed_f) FILTER (WHERE vehicle_speed_max > 50 AND axle_speed_f > 0
    AND (gear IS NULL OR gear IN ('D','ShiftStateD','invalid',''))) AS axle_speed_f_avg,
  AVG(axle_speed_r) FILTER (WHERE vehicle_speed_max > 50 AND axle_speed_r > 0
    AND (gear IS NULL OR gear IN ('D','ShiftStateD','invalid',''))) AS axle_speed_r_avg,
  MIN(regen_torque_f) FILTER (WHERE vehicle_speed_max > 50) AS regen_torque_f_peak,
  MIN(regen_torque_r) FILTER (WHERE vehicle_speed_max > 50) AS regen_torque_r_peak,
  MAX(accel_torque_f) FILTER (WHERE vehicle_speed_max > 50) AS accel_torque_f_peak,
  MAX(accel_torque_r) FILTER (WHERE vehicle_speed_max > 50) AS accel_torque_r_peak,
  MAX(torque_cmd_max) FILTER (WHERE vehicle_speed_max > 50) AS torque_cmd_peak,
  AVG(torque_cmd_avg) FILTER (WHERE vehicle_speed_max > 50) AS torque_cmd_avg,
  MAX(motor_current_f) FILTER (WHERE vehicle_speed_max > 50) AS motor_current_f_max,
  MAX(motor_current_r) FILTER (WHERE vehicle_speed_max > 50) AS motor_current_r_max
FROM dual_motor_samples_1h
GROUP BY 1, vin;

CREATE UNIQUE INDEX dual_motor_highway_1d_uq ON dual_motor_highway_1d (vin, bucket);

-- 2f. ct_tonneau_daily_1d: only count mid-travel stuck hours (not parked closed 0% or open 100%)
CREATE MATERIALIZED VIEW ct_tonneau_daily_1d AS
SELECT
  time_bucket('1 day', bucket) AS bucket,
  vin,
  COUNT(*) FILTER (WHERE open_pct_last IS NOT NULL) AS observed_hours,
  COUNT(*) FILTER (WHERE open_pct_last IS NOT NULL
    AND ABS(COALESCE(open_pct_last, 0) - COALESCE(open_pct_avg, 0)) < 1.0) AS stable_hours,
  COUNT(*) FILTER (WHERE open_pct_last IS NOT NULL
    AND open_pct_min = open_pct_max
    AND open_pct_last > 2 AND open_pct_last < 98) AS stuck_hours,
  COUNT(*) FILTER (WHERE position_last ILIKE '%stuck%') AS stuck_alert_hours,
  COUNT(*) FILTER (WHERE tent_mode_last ILIKE '%tent%'
    AND COALESCE(open_pct_last, 0) < 10) AS tent_mode_closed_hours,
  AVG(open_pct_last) FILTER (WHERE open_pct_last IS NOT NULL) AS open_pct_avg,
  MAX(open_pct_max)  FILTER (WHERE open_pct_last IS NOT NULL) AS open_pct_max,
  MIN(open_pct_min)  FILTER (WHERE open_pct_last IS NOT NULL) AS open_pct_min,
  COUNT(*) FILTER (WHERE vehicle_speed_max > 5
    AND COALESCE(open_pct_last, 0) > 5) AS moving_open_hours
FROM ct_tonneau_samples_1h
GROUP BY 1, vin;

CREATE UNIQUE INDEX ct_tonneau_daily_1d_uq ON ct_tonneau_daily_1d (vin, bucket);

SELECT ft_rebuild_restore() AS recreated_dependents;

-- ------------------------------------------------------------------
-- 3. Update subsystem diagnostic views (column lists preserved)
-- ------------------------------------------------------------------

-- 3a. battery_rest_capacity: use vehicle_state_1h instead of MAX(Gear)
CREATE OR REPLACE VIEW battery_rest_capacity AS
WITH rest_hours AS (
  SELECT
    s.bucket, s.vin,
    s.energy_remaining_last, s.battery_level_last, s.ideal_range_last, s.rated_range_last,
    s.pack_current_avg, s.pack_voltage_avg
  FROM battery_samples_1h s
  JOIN vehicle_state_1h st ON st.vin = s.vin AND st.bucket = s.bucket
  WHERE st.at_rest IS TRUE
    AND ABS(COALESCE(s.pack_current_avg, 0) * COALESCE(s.pack_voltage_avg, 0)) < 500
),
streaks AS (
  SELECT *,
    bucket - (ROW_NUMBER() OVER (PARTITION BY vin ORDER BY bucket) * INTERVAL '1 hour') AS streak_group
  FROM rest_hours
),
blocks AS (
  SELECT vin, streak_group,
    MIN(bucket) AS block_start, MAX(bucket) AS block_end, COUNT(*) AS block_hours,
    LAST(energy_remaining_last, bucket) AS energy_remaining,
    LAST(battery_level_last, bucket)    AS battery_level,
    LAST(ideal_range_last, bucket)      AS ideal_range,
    LAST(rated_range_last, bucket)      AS rated_range
  FROM streaks
  GROUP BY vin, streak_group
  HAVING COUNT(*) >= 4
     AND MAX(bucket) - MIN(bucket) = (COUNT(*) - 1) * INTERVAL '1 hour'
)
SELECT vin, block_end AS ts, block_start, block_end, block_hours,
  energy_remaining, battery_level,
  CASE WHEN battery_level >= 80
       THEN ROUND((energy_remaining / battery_level * 100)::numeric, 2) END AS derived_capacity_kwh,
  ideal_range, rated_range
FROM blocks;

-- 3b. low_voltage_diagnostics: require realistic absolute floor (>= 4 cycling hrs/day)
CREATE OR REPLACE VIEW low_voltage_diagnostics AS
WITH daily AS (
  SELECT bucket, vin, sleep_hours, dcdc_cycling_sleep_hours,
    dcdc_always_on_sleep_hours, dcdc_true_samples_during_sleep,
    CASE WHEN sleep_hours > 0
      THEN dcdc_cycling_sleep_hours::numeric / sleep_hours ELSE 0 END AS wakeup_rate
  FROM low_voltage_wakeups_1d
  WHERE sleep_hours >= 1
),
rolling AS (
  SELECT *,
    AVG(dcdc_cycling_sleep_hours)       OVER w7    AS cycling_7d,
    AVG(dcdc_true_samples_during_sleep) OVER w7    AS samples_7d,
    AVG(wakeup_rate)                    OVER w7    AS rate_7d,
    AVG(dcdc_cycling_sleep_hours)       OVER w30   AS cycling_30d,
    AVG(dcdc_true_samples_during_sleep) OVER w30   AS samples_30d,
    AVG(wakeup_rate)                    OVER w30   AS rate_30d,
    AVG(dcdc_cycling_sleep_hours)       OVER wbase AS cycling_baseline,
    COUNT(*) OVER w7    AS n_7d,
    COUNT(*) OVER w30   AS n_30d,
    COUNT(*) OVER wbase AS n_base
  FROM daily
  WINDOW
    w7    AS (PARTITION BY vin ORDER BY bucket RANGE BETWEEN INTERVAL '7 days'  PRECEDING AND CURRENT ROW),
    w30   AS (PARTITION BY vin ORDER BY bucket RANGE BETWEEN INTERVAL '30 days' PRECEDING AND CURRENT ROW),
    wbase AS (PARTITION BY vin ORDER BY bucket RANGE BETWEEN INTERVAL '37 days' PRECEDING AND INTERVAL '7 days' PRECEDING)
)
SELECT
  bucket AS ts, vin, sleep_hours, dcdc_cycling_sleep_hours,
  dcdc_always_on_sleep_hours, dcdc_true_samples_during_sleep,
  ROUND(wakeup_rate::numeric, 3) AS wakeup_rate,
  ROUND(cycling_7d::numeric, 2)  AS cycling_7d_avg,
  ROUND(cycling_30d::numeric, 2) AS cycling_30d_avg,
  ROUND(rate_7d::numeric, 3)     AS rate_7d_avg,
  ROUND(rate_30d::numeric, 3)    AS rate_30d_avg,
  n_7d, n_30d,
  -- Advisory flag: requires >= 4 cycling hours/day (excludes Sentry/HVAC) AND > 2x prior baseline
  CASE
    WHEN n_7d >= 5 AND n_base >= 14
     AND cycling_7d >= 4.0
     AND (cycling_baseline = 0 OR cycling_7d > cycling_baseline * 2.0)
    THEN 'LOW_VOLTAGE_BATTERY_DEGRADATION_LIKELY'
    ELSE 'NORMAL'
  END AS status,
  CASE
    WHEN n_7d >= 5 AND n_base >= 14 AND cycling_baseline > 0
    THEN ROUND(((cycling_7d - cycling_baseline) / cycling_baseline * 100)::numeric, 1)
    ELSE NULL
  END AS trend_pct,
  ROUND(cycling_baseline::numeric, 2) AS cycling_baseline_avg,
  n_base
FROM rolling;

-- 3c. heat_pump_diagnostics / heat_pump_status: DESCOPED (structurally starved parked proxy)
CREATE OR REPLACE VIEW heat_pump_diagnostics AS
SELECT
  c.bucket AS ts,
  c.vin,
  ROUND(c.avg_power_per_degree::numeric, 2) AS power_per_degree,
  ROUND(c.avg_temp_delta::numeric, 2)       AS temp_delta,
  c.valid_hours,
  NULL::numeric AS ppd_7d_avg,
  NULL::numeric AS ppd_30d_avg,
  NULL::numeric AS delta_7d_avg,
  NULL::numeric AS delta_30d_avg,
  0::bigint     AS n_7d,
  0::bigint     AS n_30d,
  vm.model,
  vm.has_heat_pump,
  'NOT_APPLICABLE'::text AS status,
  NULL::numeric AS trend_pct
FROM heat_pump_cop_1d c
LEFT JOIN vehicle_metadata vm ON vm.vin = c.vin
WHERE FALSE;

COMMENT ON VIEW heat_pump_diagnostics IS
  'DESCOPED in 059: parked hourly PackCurrent*PackVoltage/deltaT produced only
   31 qualifying hours in 7 months of production data (~1 hr/week) and mixes
   heating, cooling, warmup transients and battery preheating. Kept as an empty
   view for schema compatibility; HVAC faults surface through CC_* alerts.';

CREATE OR REPLACE VIEW heat_pump_status AS
SELECT
  vin, ts AS last_ts, status,
  power_per_degree AS latest_ppd, temp_delta AS latest_delta,
  ppd_7d_avg, ppd_30d_avg, trend_pct, valid_hours, model, has_heat_pump
FROM heat_pump_diagnostics
WHERE FALSE;

-- 3d. Suspension: m/s^2 straight filter; looseness proxy DESCOPED; alert-only scoring
CREATE OR REPLACE VIEW suspension_trip_offsets AS
WITH trip_buckets AS (
  SELECT t.vin, t.trip_id, t.started, t.ended, t.distance_km, t.max_speed_mph,
         m.bucket, m.speed_avg, m.lat_accel_avg
  FROM trips t
  JOIN suspension_samples_1m m
    ON m.vin = t.vin AND m.bucket >= t.started AND m.bucket <= t.ended
  WHERE t.max_speed_mph > 50
)
SELECT vin, trip_id, started, ended, distance_km, max_speed_mph,
  COUNT(*) FILTER (WHERE speed_avg > 50 AND ABS(lat_accel_avg) < 0.50) AS straight_highway_minutes,
  AVG(lat_accel_avg) FILTER (WHERE speed_avg > 50 AND ABS(lat_accel_avg) < 0.50) AS lat_accel_drift,
  STDDEV(lat_accel_avg) FILTER (WHERE speed_avg > 50) AS lat_accel_stddev
FROM trip_buckets
GROUP BY vin, trip_id, started, ended, distance_km, max_speed_mph;

CREATE OR REPLACE VIEW suspension_diagnostics AS
WITH rolling AS (
  SELECT d.bucket, d.vin, d.highway_minutes, d.straight_highway_minutes,
         d.lat_accel_drift, d.lat_accel_stddev, d.lat_accel_max_abs,
         AVG(d.lat_accel_stddev) OVER w30     AS lat_std_30d,
         AVG(d.lat_accel_stddev) OVER w90base AS lat_std_90d,
         COUNT(*) OVER w7      AS n_7d,
         COUNT(*) OVER w30     AS n_30d,
         COUNT(*) OVER w90base AS n_90d
  FROM suspension_steering_1d d
  WHERE d.highway_minutes > 0
  WINDOW
    w7      AS (PARTITION BY d.vin ORDER BY d.bucket RANGE BETWEEN INTERVAL '7 days'   PRECEDING AND CURRENT ROW),
    w30     AS (PARTITION BY d.vin ORDER BY d.bucket RANGE BETWEEN INTERVAL '30 days'  PRECEDING AND CURRENT ROW),
    w90base AS (PARTITION BY d.vin ORDER BY d.bucket RANGE BETWEEN INTERVAL '120 days' PRECEDING AND INTERVAL '30 days' PRECEDING)
)
SELECT
  bucket AS ts, vin, highway_minutes, straight_highway_minutes,
  ROUND(lat_accel_drift::numeric, 4)   AS lat_accel_drift,
  ROUND(lat_accel_stddev::numeric, 4)  AS lat_accel_stddev,
  ROUND(lat_accel_max_abs::numeric, 3) AS lat_accel_max_abs,
  ROUND(lat_std_30d::numeric, 4) AS lat_std_30d_avg,
  ROUND(lat_std_90d::numeric, 4) AS lat_std_90d_avg,
  n_7d, n_30d, n_90d,
  CASE WHEN n_30d >= 10 AND n_90d >= 10 AND lat_std_90d > 0
       THEN ROUND(((lat_std_30d - lat_std_90d) / lat_std_90d * 100)::numeric, 1) END AS lat_std_trend_pct,
  -- DESCOPED (059): lateral-accel stddev reflects road curvature, not bushing
  -- looseness. Kept informational; suspension risk comes from UI_a006*/CH_* alerts.
  'NORMAL'::text AS suspension_status
FROM rolling;

CREATE OR REPLACE VIEW suspension_summary AS
WITH latest_diag AS (
  SELECT vin, MAX(ts) AS last_ts
  FROM suspension_diagnostics
  WHERE straight_highway_minutes >= 5
  GROUP BY vin
), diag_snapshot AS (
  SELECT d.* FROM suspension_diagnostics d
  JOIN latest_diag l ON l.vin = d.vin AND l.last_ts = d.ts
), active_alerts AS (
  SELECT vin,
    COUNT(DISTINCT alert_code) FILTER (WHERE ended_at IS NULL
      AND NOT alert_is_ignored(vin, alert_code)
      AND NOT alert_is_acknowledged(vin, alert_code, COALESCE(started_at, ts))) AS active_alert_count,
    STRING_AGG(DISTINCT alert_code, ', ' ORDER BY alert_code) FILTER (WHERE ended_at IS NULL
      AND NOT alert_is_ignored(vin, alert_code)
      AND NOT alert_is_acknowledged(vin, alert_code, COALESCE(started_at, ts))) AS active_alert_codes,
    severity_label(MAX(severity_rank(severity)) FILTER (WHERE ended_at IS NULL
      AND NOT alert_is_ignored(vin, alert_code)
      AND NOT alert_is_acknowledged(vin, alert_code, COALESCE(started_at, ts)))) AS max_severity
  FROM suspension_alerts
  WHERE COALESCE(started_at, ts) > NOW() - alert_active_window()
  GROUP BY vin
), vins AS (
  SELECT vin FROM vehicle_metadata
  UNION SELECT vin FROM diag_snapshot
  UNION SELECT vin FROM active_alerts
)
SELECT
  v.vin,
  d.ts AS last_diag_ts,
  d.lat_accel_stddev AS last_lat_accel_stddev,
  d.lat_std_30d_avg,
  d.lat_std_90d_avg,
  d.lat_std_trend_pct,
  COALESCE(d.suspension_status, 'NORMAL') AS suspension_status,
  COALESCE(a.active_alert_count, 0) AS active_alert_count,
  a.active_alert_codes,
  COALESCE(a.max_severity, 'NONE') AS max_alert_severity,
  CASE
    WHEN COALESCE(a.max_severity, 'NONE') = 'CRITICAL' THEN 'SUSPENSION_SERVICE_REQUIRED'
    WHEN COALESCE(a.max_severity, 'NONE') = 'URGENT'   THEN 'SUSPENSION_SERVICE_RECOMMENDED'
    ELSE 'NORMAL'
  END AS overall_status,
  vm.model
FROM vins v
LEFT JOIN diag_snapshot d ON d.vin = v.vin
LEFT JOIN active_alerts a ON a.vin = v.vin
LEFT JOIN vehicle_metadata vm ON vm.vin = v.vin;

-- 3e. drivetrain_diagnostics: ambient-normalized thermal rise, non-overlapping
--     baselines, 145 C stator ceiling, driver-chosen peak torque descoped
CREATE OR REPLACE VIEW drivetrain_diagnostics AS
WITH daily AS (
  SELECT bucket, vin, highway_hours,
    inverter_temp_max, heatsink_temp_max, stator_temp_max,
    peak_regen_torque, peak_accel_torque, motor_current_max,
    inv_temp_rise_max, hs_temp_rise_max, st_temp_rise_max
  FROM drivetrain_highway_1d
  WHERE highway_hours >= 1
),
rolling AS (
  SELECT *,
    AVG(inverter_temp_max) OVER w7      AS inv_temp_7d,
    AVG(inverter_temp_max) OVER w30     AS inv_temp_30d,
    AVG(inverter_temp_max) OVER w90base AS inv_temp_90d,
    STDDEV(inverter_temp_max) OVER w90base AS inv_temp_90d_std,
    AVG(heatsink_temp_max) OVER w7      AS hs_temp_7d,
    AVG(heatsink_temp_max) OVER w30     AS hs_temp_30d,
    AVG(heatsink_temp_max) OVER w90base AS hs_temp_90d,
    STDDEV(heatsink_temp_max) OVER w90base AS hs_temp_90d_std,
    AVG(stator_temp_max)   OVER w7      AS st_temp_7d,
    AVG(stator_temp_max)   OVER w30     AS st_temp_30d,
    AVG(stator_temp_max)   OVER w90base AS st_temp_90d,
    STDDEV(stator_temp_max) OVER w90base AS st_temp_90d_std,
    -- Ambient-normalized temperature rise (059)
    AVG(inv_temp_rise_max)    OVER w7      AS inv_rise_7d,
    AVG(inv_temp_rise_max)    OVER w90base AS inv_rise_90d,
    STDDEV(inv_temp_rise_max) OVER w90base AS inv_rise_90d_std,
    AVG(hs_temp_rise_max)     OVER w7      AS hs_rise_7d,
    AVG(hs_temp_rise_max)     OVER w90base AS hs_rise_90d,
    STDDEV(hs_temp_rise_max)  OVER w90base AS hs_rise_90d_std,
    AVG(st_temp_rise_max)     OVER w7      AS st_rise_7d,
    AVG(st_temp_rise_max)     OVER w90base AS st_rise_90d,
    STDDEV(st_temp_rise_max)  OVER w90base AS st_rise_90d_std,
    -- Informational torque rolling averages (non-overlapping baseline)
    AVG(ABS(peak_regen_torque)) OVER w30     AS regen_mag_30d,
    AVG(ABS(peak_regen_torque)) OVER w90base AS regen_mag_90d,
    AVG(ABS(peak_accel_torque)) OVER w30     AS accel_mag_30d,
    AVG(ABS(peak_accel_torque)) OVER w90base AS accel_mag_90d,
    COUNT(*) OVER w7      AS n_7d,
    COUNT(*) OVER w30     AS n_30d,
    COUNT(*) OVER w90base AS n_90d
  FROM daily
  WINDOW
    w7      AS (PARTITION BY vin ORDER BY bucket RANGE BETWEEN INTERVAL '7 days'  PRECEDING AND CURRENT ROW),
    w30     AS (PARTITION BY vin ORDER BY bucket RANGE BETWEEN INTERVAL '30 days' PRECEDING AND CURRENT ROW),
    w90base AS (PARTITION BY vin ORDER BY bucket RANGE BETWEEN INTERVAL '97 days' PRECEDING AND INTERVAL '7 days' PRECEDING)
)
SELECT
  bucket AS ts, vin, highway_hours,
  ROUND(inverter_temp_max::numeric, 1) AS inverter_temp_max,
  ROUND(heatsink_temp_max::numeric, 1) AS heatsink_temp_max,
  ROUND(stator_temp_max::numeric, 1)   AS stator_temp_max,
  ROUND(peak_regen_torque::numeric, 1) AS peak_regen_torque,
  ROUND(peak_accel_torque::numeric, 1) AS peak_accel_torque,
  ROUND(motor_current_max::numeric, 1) AS motor_current_max,
  ROUND(inv_temp_7d::numeric, 1)       AS inv_temp_7d_avg,
  ROUND(inv_temp_30d::numeric, 1)      AS inv_temp_30d_avg,
  ROUND(inv_temp_90d::numeric, 1)      AS inv_temp_90d_avg,
  ROUND(inv_temp_90d_std::numeric, 1)  AS inv_temp_90d_stddev,
  ROUND(hs_temp_7d::numeric, 1)        AS hs_temp_7d_avg,
  ROUND(hs_temp_30d::numeric, 1)       AS hs_temp_30d_avg,
  ROUND(hs_temp_90d::numeric, 1)       AS hs_temp_90d_avg,
  ROUND(hs_temp_90d_std::numeric, 1)   AS hs_temp_90d_stddev,
  ROUND(st_temp_7d::numeric, 1)        AS st_temp_7d_avg,
  ROUND(st_temp_30d::numeric, 1)       AS st_temp_30d_avg,
  ROUND(st_temp_90d::numeric, 1)       AS st_temp_90d_avg,
  ROUND(st_temp_90d_std::numeric, 1)   AS st_temp_90d_stddev,
  ROUND((inv_temp_90d + 2 * NULLIF(inv_temp_90d_std, 0))::numeric, 1) AS inv_temp_p95_proxy,
  ROUND((hs_temp_90d  + 2 * NULLIF(hs_temp_90d_std,  0))::numeric, 1) AS hs_temp_p95_proxy,
  ROUND((st_temp_90d  + 2 * NULLIF(st_temp_90d_std,  0))::numeric, 1) AS st_temp_p95_proxy,
  ROUND(regen_mag_30d::numeric, 1) AS regen_mag_30d_avg,
  ROUND(regen_mag_90d::numeric, 1) AS regen_mag_90d_avg,
  ROUND(accel_mag_30d::numeric, 1) AS accel_mag_30d_avg,
  ROUND(accel_mag_90d::numeric, 1) AS accel_mag_90d_avg,
  n_7d, n_30d, n_90d,
  -- Thermal-only flags: ambient-normalized rise (+ 10 C min floor) OR high absolute ceiling.
  -- Driver-chosen peak regen/accel torque drops are descoped (059).
  CASE
    WHEN inverter_temp_max > 95
      OR heatsink_temp_max > 95
      OR stator_temp_max   > 145
    THEN 'INVERTER_OVERHEAT_RISK'
    WHEN n_7d >= 3 AND n_90d >= 20
     AND inv_rise_7d > inv_rise_90d + GREATEST(10.0, 2 * COALESCE(inv_rise_90d_std, 0))
    THEN 'INVERTER_OVERHEAT_RISK'
    WHEN n_7d >= 3 AND n_90d >= 20
     AND hs_rise_7d > hs_rise_90d + GREATEST(10.0, 2 * COALESCE(hs_rise_90d_std, 0))
    THEN 'INVERTER_OVERHEAT_RISK'
    WHEN n_7d >= 3 AND n_90d >= 20
     AND st_rise_7d > st_rise_90d + GREATEST(15.0, 2 * COALESCE(st_rise_90d_std, 0))
    THEN 'INVERTER_OVERHEAT_RISK'
    ELSE 'NORMAL'
  END AS status,
  CASE WHEN n_30d >= 10 AND n_90d >= 20 AND regen_mag_90d > 0
    THEN ROUND(((regen_mag_30d - regen_mag_90d) / regen_mag_90d * 100)::numeric, 1) END AS regen_degradation_pct,
  CASE WHEN n_30d >= 10 AND n_90d >= 20 AND accel_mag_90d > 0
    THEN ROUND(((accel_mag_30d - accel_mag_90d) / accel_mag_90d * 100)::numeric, 1) END AS accel_degradation_pct
FROM rolling;

-- 3f. regen_brake_diagnostics & brake_wear_estimate: fix Semi-only fields & NULL-safe deltas
CREATE OR REPLACE VIEW regen_brake_diagnostics AS
WITH daily AS (
  SELECT
    bucket, vin,
    lifetime_energy_used, lifetime_energy_used_drive, lifetime_energy_gained_regen,
    odometer, brake_applications, brake_pedal_pos_max,
    vehicle_speed_max, vehicle_speed_avg, peak_regen_torque, peak_accel_torque,
    battery_level, highway_hours,
    CASE WHEN lifetime_energy_used IS NOT NULL
          AND LAG(lifetime_energy_used) OVER w IS NOT NULL
          AND lifetime_energy_used >= LAG(lifetime_energy_used) OVER w
         THEN lifetime_energy_used - LAG(lifetime_energy_used) OVER w END AS energy_used_delta,
    -- Fall back to LifetimeEnergyUsed when Semi-only LifetimeEnergyUsedDrive is absent
    CASE WHEN COALESCE(lifetime_energy_used_drive, lifetime_energy_used) IS NOT NULL
          AND LAG(COALESCE(lifetime_energy_used_drive, lifetime_energy_used)) OVER w IS NOT NULL
          AND COALESCE(lifetime_energy_used_drive, lifetime_energy_used) >= LAG(COALESCE(lifetime_energy_used_drive, lifetime_energy_used)) OVER w
         THEN COALESCE(lifetime_energy_used_drive, lifetime_energy_used)
              - LAG(COALESCE(lifetime_energy_used_drive, lifetime_energy_used)) OVER w END AS energy_drive_delta,
    -- Stay NULL when LifetimeEnergyGainedRegen is absent (never GREATEST(NULL, 0) = 0)
    CASE WHEN lifetime_energy_gained_regen IS NOT NULL
          AND LAG(lifetime_energy_gained_regen) OVER w IS NOT NULL
          AND lifetime_energy_gained_regen >= LAG(lifetime_energy_gained_regen) OVER w
         THEN lifetime_energy_gained_regen - LAG(lifetime_energy_gained_regen) OVER w END AS energy_regen_delta,
    CASE WHEN odometer IS NOT NULL
          AND LAG(odometer) OVER w IS NOT NULL
          AND odometer >= LAG(odometer) OVER w
         THEN odometer - LAG(odometer) OVER w END AS distance_delta
  FROM regen_brake_daily_1d
  WINDOW w AS (PARTITION BY vin ORDER BY bucket)
),
with_metrics AS (
  SELECT *,
    CASE WHEN distance_delta > 0.1 AND energy_drive_delta IS NOT NULL
      THEN ROUND((energy_drive_delta / distance_delta * 1000)::numeric, 1) END AS efficiency_wh_mi,
    CASE WHEN distance_delta > 0.1 AND energy_regen_delta IS NOT NULL
      THEN ROUND((energy_regen_delta / distance_delta * 1000)::numeric, 1) END AS regen_wh_mi,
    CASE WHEN energy_regen_delta IS NOT NULL AND energy_drive_delta IS NOT NULL
          AND (energy_regen_delta + energy_drive_delta) > 0
      THEN ROUND((energy_regen_delta / (energy_regen_delta + energy_drive_delta) * 100)::numeric, 1) END AS regen_ratio_pct,
    CASE WHEN distance_delta > 0.1
      THEN ROUND((brake_applications / distance_delta * 100)::numeric, 1) END AS brake_events_per_100mi
  FROM daily
),
rolling AS (
  SELECT *,
    AVG(efficiency_wh_mi) OVER w7      AS eff_7d,
    AVG(regen_wh_mi)      OVER w7      AS regen_7d,
    AVG(regen_ratio_pct)  OVER w7      AS regen_ratio_7d,
    AVG(ABS(peak_regen_torque)) OVER w7      AS regen_torque_mag_7d,
    AVG(efficiency_wh_mi) OVER w30base AS eff_30d,
    AVG(regen_wh_mi)      OVER w30base AS regen_30d,
    AVG(regen_ratio_pct)  OVER w30base AS regen_ratio_30d,
    AVG(ABS(peak_regen_torque)) OVER w30base AS regen_torque_mag_30d,
    COUNT(*) FILTER (WHERE distance_delta > 0.1) OVER w7      AS n_drive_7d,
    COUNT(*) FILTER (WHERE distance_delta > 0.1) OVER w30base AS n_drive_30d
  FROM with_metrics
  WINDOW
    w7      AS (PARTITION BY vin ORDER BY bucket RANGE BETWEEN INTERVAL '7 days'  PRECEDING AND CURRENT ROW),
    w30base AS (PARTITION BY vin ORDER BY bucket RANGE BETWEEN INTERVAL '37 days' PRECEDING AND INTERVAL '7 days' PRECEDING)
)
SELECT
  bucket AS ts, vin, highway_hours,
  ROUND(lifetime_energy_used::numeric, 2)         AS lifetime_energy_used_kwh,
  ROUND(lifetime_energy_used_drive::numeric, 2)   AS lifetime_energy_drive_kwh,
  ROUND(lifetime_energy_gained_regen::numeric, 2) AS lifetime_energy_regen_kwh,
  ROUND(odometer::numeric, 1)           AS odometer_mi,
  ROUND(distance_delta::numeric, 1)     AS distance_delta_mi,
  ROUND(energy_drive_delta::numeric, 3) AS energy_drive_delta_kwh,
  ROUND(energy_regen_delta::numeric, 3) AS energy_regen_delta_kwh,
  efficiency_wh_mi, regen_wh_mi, regen_ratio_pct,
  brake_applications, brake_events_per_100mi,
  ROUND(peak_regen_torque::numeric, 1) AS peak_regen_torque,
  ROUND(peak_accel_torque::numeric, 1) AS peak_accel_torque,
  ROUND(eff_7d::numeric, 1)   AS eff_7d_avg,
  ROUND(eff_30d::numeric, 1)  AS eff_30d_avg,
  ROUND(regen_7d::numeric, 1) AS regen_7d_avg,
  ROUND(regen_30d::numeric, 1) AS regen_30d_avg,
  ROUND(regen_ratio_7d::numeric, 1)  AS regen_ratio_7d_avg,
  ROUND(regen_ratio_30d::numeric, 1) AS regen_ratio_30d_avg,
  ROUND(regen_torque_mag_7d::numeric, 1)  AS regen_torque_7d_avg,
  ROUND(regen_torque_mag_30d::numeric, 1) AS regen_torque_30d_avg,
  n_drive_7d, n_drive_30d,
  CASE WHEN n_drive_7d >= 3 AND n_drive_30d >= 10 AND eff_30d > 0
    THEN ROUND(((eff_7d - eff_30d) / eff_30d * 100)::numeric, 1) END AS eff_trend_pct,
  CASE WHEN n_drive_7d >= 3 AND n_drive_30d >= 10 AND regen_30d > 0
    THEN ROUND(((regen_7d - regen_30d) / regen_30d * 100)::numeric, 1) END AS regen_trend_pct,
  CASE WHEN n_drive_7d >= 3 AND n_drive_30d >= 10 AND regen_torque_mag_30d > 0
    THEN ROUND(((regen_torque_mag_7d - regen_torque_mag_30d) / regen_torque_mag_30d * 100)::numeric, 1) END AS regen_torque_trend_pct,
  -- DESCOPED from fault flags (059): LifetimeEnergyGainedRegen is absent on
  -- passenger Teslas, peak regen torque reflects driver demand / cold SOC, and
  -- weather-adjusted efficiency drift is handled by route_efficiency (058).
  'NORMAL'::text AS status
FROM rolling;

CREATE OR REPLACE VIEW brake_wear_estimate AS
WITH latest AS (
  SELECT vin, MAX(bucket) AS last_bucket
  FROM regen_brake_daily_1d
  WHERE odometer IS NOT NULL
  GROUP BY vin
),
pads AS (
  SELECT DISTINCT ON (vin) vin, completed_at, odometer_mi
  FROM service_completions WHERE item = 'brake_pads'
  ORDER BY vin, completed_at DESC, id DESC
),
inspections AS (
  SELECT DISTINCT ON (vin) vin, completed_at
  FROM service_completions WHERE item = 'brake_inspection'
  ORDER BY vin, completed_at DESC, id DESC
),
snapshot AS (
  SELECT
    d.vin, d.odometer, d.lifetime_energy_used_drive, d.lifetime_energy_gained_regen,
    CASE WHEN d.lifetime_energy_gained_regen IS NOT NULL
          AND COALESCE(d.lifetime_energy_used_drive, d.lifetime_energy_used) IS NOT NULL
          AND (d.lifetime_energy_gained_regen + COALESCE(d.lifetime_energy_used_drive, d.lifetime_energy_used)) > 0
      THEN d.lifetime_energy_gained_regen
           / (d.lifetime_energy_gained_regen + COALESCE(d.lifetime_energy_used_drive, d.lifetime_energy_used))
    END AS regen_ratio,
    (SELECT regen_ratio_30d_avg / 100 FROM regen_brake_diagnostics diag
     WHERE diag.vin = d.vin AND diag.ts = d.bucket LIMIT 1) AS recent_regen_ratio,
    i.completed_at AS last_inspection_at,
    o.confirmed_at AS original_pads_confirmed_at,
    p.completed_at AS pad_replaced_at,
    p.odometer_mi  AS pad_replaced_odometer_mi,
    CASE WHEN p.odometer_mi IS NOT NULL AND p.odometer_mi <= d.odometer
         THEN d.odometer - p.odometer_mi ELSE d.odometer END AS pad_miles
  FROM regen_brake_daily_1d d
  JOIN latest l ON l.vin = d.vin AND l.last_bucket = d.bucket
  LEFT JOIN pads p ON p.vin = d.vin
  LEFT JOIN inspections i ON i.vin = d.vin
  LEFT JOIN brake_pads_baseline o ON o.vin = d.vin
)
SELECT
  vin,
  ROUND(odometer::numeric, 1) AS odometer_mi,
  ROUND((odometer * 1.60934)::numeric, 1) AS odometer_km,
  ROUND(lifetime_energy_used_drive::numeric, 2) AS lifetime_drive_kwh,
  ROUND(lifetime_energy_gained_regen::numeric, 2) AS lifetime_regen_kwh,
  ROUND((regen_ratio * 100)::numeric, 1) AS lifetime_regen_ratio_pct,
  ROUND((COALESCE(recent_regen_ratio, regen_ratio) * 100)::numeric, 1) AS recent_regen_ratio_pct,
  CASE WHEN COALESCE(recent_regen_ratio, regen_ratio) IS NOT NULL THEN
    ROUND(LEAST(100, GREATEST(0,
      pad_miles / 50000.0 * (1 - COALESCE(recent_regen_ratio, regen_ratio)) * 100
    ))::numeric, 1) END AS wear_pct,
  CASE WHEN COALESCE(recent_regen_ratio, regen_ratio) IS NOT NULL THEN
    ROUND(LEAST(100, GREATEST(0,
      100 - (pad_miles / 50000.0 * (1 - COALESCE(recent_regen_ratio, regen_ratio)) * 100)
    ))::numeric, 1) END AS remaining_pct,
  CASE WHEN COALESCE(recent_regen_ratio, regen_ratio) IS NOT NULL THEN
    ROUND(GREATEST(0, 50000.0 / NULLIF(1 - COALESCE(recent_regen_ratio, regen_ratio), 0) - pad_miles)::numeric, 0)
  END AS estimated_remaining_mi,
  CASE
    WHEN COALESCE(recent_regen_ratio, regen_ratio) IS NULL THEN 'No regen energy counter'
    WHEN COALESCE(recent_regen_ratio, regen_ratio) > 0.30 THEN 'Heavy regen'
    WHEN COALESCE(recent_regen_ratio, regen_ratio) > 0.20 THEN 'Normal regen'
    WHEN COALESCE(recent_regen_ratio, regen_ratio) > 0.10 THEN 'Light regen'
    ELSE 'Very light regen'
  END AS brake_style_assessment,
  pad_replaced_at,
  ROUND(pad_replaced_odometer_mi::numeric, 1) AS pad_replaced_odometer_mi,
  CASE WHEN pad_replaced_odometer_mi IS NOT NULL AND pad_replaced_odometer_mi <= odometer
         THEN 'SINCE_PAD_REPLACEMENT'
       WHEN original_pads_confirmed_at IS NOT NULL
         THEN 'ORIGINAL_PADS_CONFIRMED'
       ELSE 'NO_PAD_RECORD' END AS wear_basis,
  last_inspection_at,
  original_pads_confirmed_at,
  ROUND(pad_miles::numeric, 0) AS pad_miles
FROM snapshot;

-- 3g. dual_motor_diagnostics: non-overlapping baselines, gated trends, descope driver-demand torque flags
CREATE OR REPLACE VIEW dual_motor_diagnostics AS
WITH daily AS (
  SELECT
    bucket, vin, highway_hours,
    inv_temp_f_avg, inv_temp_r_avg, st_temp_f_avg, st_temp_r_avg, hs_temp_f_avg, hs_temp_r_avg,
    axle_speed_f_avg, axle_speed_r_avg,
    regen_torque_f_peak, regen_torque_r_peak, accel_torque_f_peak, accel_torque_r_peak,
    torque_cmd_peak, torque_cmd_avg, motor_current_f_max, motor_current_r_max,
    CASE WHEN inv_temp_f_avg IS NOT NULL AND inv_temp_r_avg IS NOT NULL
         THEN ABS(inv_temp_f_avg - inv_temp_r_avg) END AS inv_temp_delta,
    CASE WHEN st_temp_f_avg IS NOT NULL AND st_temp_r_avg IS NOT NULL
         THEN ABS(st_temp_f_avg - st_temp_r_avg) END AS st_temp_delta,
    CASE WHEN axle_speed_f_avg IS NOT NULL AND axle_speed_r_avg IS NOT NULL
          AND (axle_speed_f_avg + axle_speed_r_avg) > 0
         THEN ABS(axle_speed_f_avg - axle_speed_r_avg) / ((axle_speed_f_avg + axle_speed_r_avg) / 2.0) * 100
    END AS axle_speed_imbalance_pct,
    CASE WHEN torque_cmd_avg > 50 AND accel_torque_f_peak IS NOT NULL AND accel_torque_r_peak IS NOT NULL
         THEN (accel_torque_f_peak + accel_torque_r_peak) / (2.0 * torque_cmd_avg) * 100
    END AS throttle_ratio_pct,
    LEAST(COALESCE(regen_torque_f_peak, 0), COALESCE(regen_torque_r_peak, 0)) AS regen_torque_peak,
    GREATEST(COALESCE(accel_torque_f_peak, 0), COALESCE(accel_torque_r_peak, 0)) AS accel_torque_peak
  FROM dual_motor_highway_1d
  WHERE highway_hours >= 1
),
vin_config AS (
  SELECT vin, motor_config FROM vehicle_metadata
  WHERE motor_config IN ('Dual Motor', 'Performance', 'Tri Motor')
),
rolling AS (
  SELECT d.*, c.motor_config,
    AVG(inv_temp_delta) OVER w7      AS inv_delta_7d,
    AVG(st_temp_delta)  OVER w7      AS st_delta_7d,
    AVG(axle_speed_imbalance_pct) OVER w7      AS speed_imbalance_7d,
    AVG(throttle_ratio_pct)       OVER w7      AS throttle_ratio_7d,
    AVG(ABS(regen_torque_peak))   OVER w7      AS regen_mag_7d,
    AVG(ABS(accel_torque_peak))   OVER w7      AS accel_mag_7d,
    AVG(inv_temp_delta)           OVER w30base AS inv_delta_30d,
    AVG(st_temp_delta)            OVER w30base AS st_delta_30d,
    AVG(axle_speed_imbalance_pct) OVER w30base AS speed_imbalance_30d,
    AVG(throttle_ratio_pct)       OVER w30base AS throttle_ratio_30d,
    AVG(ABS(regen_torque_peak))   OVER w30base AS regen_mag_30d,
    AVG(ABS(accel_torque_peak))   OVER w30base AS accel_mag_30d,
    AVG(inv_temp_delta)           OVER w90base AS inv_delta_90d,
    AVG(ABS(regen_torque_peak))   OVER w90base AS regen_mag_90d,
    AVG(ABS(accel_torque_peak))   OVER w90base AS accel_mag_90d,
    AVG(inv_temp_delta) OVER w90base + 2 * STDDEV(inv_temp_delta) OVER w90base AS inv_delta_p95,
    COUNT(*) OVER w7      AS n_7d,
    COUNT(*) OVER w30base AS n_30d,
    COUNT(*) OVER w90base AS n_90d
  FROM daily d
  LEFT JOIN vin_config c ON c.vin = d.vin
  WINDOW
    w7      AS (PARTITION BY d.vin ORDER BY d.bucket RANGE BETWEEN INTERVAL '7 days'  PRECEDING AND CURRENT ROW),
    w30base AS (PARTITION BY d.vin ORDER BY d.bucket RANGE BETWEEN INTERVAL '37 days' PRECEDING AND INTERVAL '7 days' PRECEDING),
    w90base AS (PARTITION BY d.vin ORDER BY d.bucket RANGE BETWEEN INTERVAL '97 days' PRECEDING AND INTERVAL '7 days' PRECEDING)
),
with_thresholds AS (
  SELECT *,
    CASE motor_config WHEN 'Performance' THEN 8.0  WHEN 'Tri Motor' THEN 8.0  ELSE 10.0 END AS temp_delta_warn_threshold,
    CASE motor_config WHEN 'Performance' THEN 12.0 WHEN 'Tri Motor' THEN 12.0 ELSE 15.0 END AS temp_delta_crit_threshold,
    CASE motor_config WHEN 'Performance' THEN 2.0  WHEN 'Tri Motor' THEN 2.0  ELSE 3.0  END AS axle_imbalance_warn_threshold,
    CASE motor_config WHEN 'Performance' THEN 4.0  WHEN 'Tri Motor' THEN 4.0  ELSE 5.0  END AS axle_imbalance_crit_threshold,
    CASE motor_config WHEN 'Performance' THEN 95.0 WHEN 'Tri Motor' THEN 95.0 ELSE 92.0 END AS regen_threshold_pct,
    CASE motor_config WHEN 'Performance' THEN 95.0 WHEN 'Tri Motor' THEN 95.0 ELSE 92.0 END AS power_threshold_pct,
    CASE motor_config WHEN 'Performance' THEN 95.0 WHEN 'Tri Motor' THEN 95.0 ELSE 93.0 END AS throttle_threshold_pct
  FROM rolling
),
with_status AS (
  SELECT *,
    CASE
      WHEN motor_config IS NULL THEN 'NOT_APPLICABLE'
      WHEN n_7d >= 3 AND n_30d >= 10 AND inv_delta_7d > temp_delta_crit_threshold THEN 'DUAL_MOTOR_IMBALANCE_LIKELY'
      WHEN n_7d >= 3 AND n_30d >= 10 AND speed_imbalance_7d > axle_imbalance_crit_threshold THEN 'DUAL_MOTOR_IMBALANCE_LIKELY'
      WHEN n_7d >= 3 AND n_30d >= 10 AND inv_delta_7d > temp_delta_warn_threshold THEN 'DUAL_MOTOR_IMBALANCE_LIKELY'
      WHEN n_7d >= 3 AND n_30d >= 10 AND speed_imbalance_7d > axle_imbalance_warn_threshold THEN 'DUAL_MOTOR_IMBALANCE_LIKELY'
      ELSE 'NORMAL'
    END AS status
  FROM with_thresholds
)
SELECT
  bucket AS ts, vin, motor_config, highway_hours,
  ROUND(inv_temp_delta::numeric, 2) AS front_rear_temp_delta,
  ROUND(st_temp_delta::numeric, 2)  AS front_rear_stator_delta,
  ROUND(axle_speed_imbalance_pct::numeric, 2) AS axle_speed_imbalance_pct,
  ROUND(throttle_ratio_pct::numeric, 2) AS thermal_throttle_ratio,
  CASE WHEN regen_mag_30d > 0 THEN ROUND((ABS(regen_torque_peak) / regen_mag_30d * 100)::numeric, 1) END AS regen_limit_pct_of_baseline,
  CASE WHEN accel_mag_30d > 0 THEN ROUND((ABS(accel_torque_peak) / accel_mag_30d * 100)::numeric, 1) END AS sustained_power_pct,
  n_7d, n_30d, n_90d,
  temp_delta_warn_threshold, temp_delta_crit_threshold,
  axle_imbalance_warn_threshold, axle_imbalance_crit_threshold,
  regen_threshold_pct, power_threshold_pct, throttle_threshold_pct,
  status,
  CASE
    WHEN motor_config IS NULL THEN 'NORMAL'
    WHEN n_7d >= 3 AND n_30d >= 10
     AND (inv_delta_7d > temp_delta_crit_threshold OR speed_imbalance_7d > axle_imbalance_crit_threshold)
    THEN 'CRITICAL'
    WHEN status <> 'NORMAL' THEN 'WARNING'
    ELSE 'NORMAL'
  END AS severity,
  CASE
    WHEN motor_config IS NULL THEN 'Single-motor vehicle — dual-motor diagnostics not applicable'
    WHEN status <> 'NORMAL' AND inv_delta_7d > temp_delta_warn_threshold
      THEN 'Front-rear inverter temp delta ' || ROUND(inv_delta_7d::numeric, 1) || '°C exceeds threshold'
    WHEN status <> 'NORMAL' AND speed_imbalance_7d > axle_imbalance_warn_threshold
      THEN 'Axle speed imbalance ' || ROUND(speed_imbalance_7d::numeric, 1) || '% exceeds threshold'
    ELSE 'All dual-motor metrics within model-specific thresholds'
  END AS anomaly_reason,
  CASE WHEN n_7d >= 3 AND n_30d >= 10 AND inv_delta_30d > 0
    THEN ROUND(((inv_delta_7d - inv_delta_30d) / inv_delta_30d * 100)::numeric, 1) END AS temp_delta_trend_pct,
  CASE WHEN n_7d >= 3 AND n_30d >= 10 AND regen_mag_30d > 0
    THEN ROUND(((regen_mag_7d - regen_mag_30d) / regen_mag_30d * 100)::numeric, 1) END AS regen_trend_pct,
  inv_temp_f_avg, inv_temp_r_avg, regen_torque_peak, regen_mag_7d, regen_mag_30d,
  throttle_ratio_7d, throttle_ratio_30d
FROM with_status;

-- 3h. HV Isolation: FMVSS 305 / ISO 6469-3 standard (500 Ohm/V minimum)
CREATE OR REPLACE VIEW isolation_resistance_diagnostics AS
WITH samples AS (
  SELECT
    time_bucket('1 day', ts) AS bucket,
    vin,
    AVG(num_value) AS avg_ohms,
    MIN(num_value) AS min_ohms,
    COUNT(*)       AS n
  FROM telemetry
  WHERE field = 'IsolationResistance'
    AND num_value IS NOT NULL
    AND ts > NOW() - INTERVAL '60 days'
  GROUP BY 1, 2
),
pack_v AS (
  SELECT
    time_bucket('1 day', bucket) AS bucket,
    vin,
    MAX(max_v) FILTER (WHERE max_v > 200) AS v_nom
  FROM telemetry_1h
  WHERE field = 'PackVoltage' AND bucket > NOW() - INTERVAL '60 days'
  GROUP BY 1, 2
)
SELECT
  s.bucket AS ts,
  s.vin,
  ROUND(s.avg_ohms::numeric, 0) AS avg_ohms,
  ROUND(s.min_ohms::numeric, 0) AS min_ohms,
  s.n,
  -- FMVSS 305 / ISO 6469-3: >= 500 Ohm/V (0.5 kOhm per volt of pack voltage).
  -- At 400 V: < 200 kOhm = LOW (critical), < 400 kOhm = WARNING.
  -- At 800 V (Cybertruck): < 400 kOhm = LOW, < 800 kOhm = WARNING.
  CASE
    WHEN s.min_ohms IS NULL THEN 'NO_DATA'
    WHEN s.min_ohms < GREATEST(100.0, COALESCE(v.v_nom, 400.0) * 0.5) THEN 'ISOLATION_RESISTANCE_LOW'
    WHEN s.min_ohms < GREATEST(250.0, COALESCE(v.v_nom, 400.0) * 1.0) THEN 'WARNING'
    ELSE 'NORMAL'
  END AS status
FROM samples s
LEFT JOIN pack_v v ON v.vin = s.vin AND v.bucket = s.bucket;

COMMENT ON VIEW isolation_resistance_diagnostics IS
  'Daily HV isolation resistance per VIN (values in kOhm; avg_ohms/min_ohms
   column names kept for compatibility). Thresholds per FMVSS 305 / ISO 6469-3:
   < 500 Ohm/V = ISOLATION_RESISTANCE_LOW (~200 kOhm at 400 V, ~400 kOhm at
   800 V), < 1000 Ohm/V = WARNING (059).';

-- ------------------------------------------------------------------
-- 4. Status dictionary, active weights, predictive health views
-- ------------------------------------------------------------------
INSERT INTO pm_status_dictionary (status, base_score, notes) VALUES
  ('LOW_VOLTAGE_BATTERY_DEGRADATION_LIKELY', 60, '12V DC-DC parked cycling proxy — WARNING advisory, never CRITICAL (059)'),
  ('BATTERY_SERVICE_REQUIRED',               95, 'active CRITICAL BMS alert (059)'),
  ('BATTERY_SERVICE_RECOMMENDED',            75, 'active URGENT BMS alert (059)'),
  ('BATTERY_CAPACITY_DEGRADED',              65, 'full-charge capacity degradation > 10% (059)'),
  ('BATTERY_IMBALANCE_DETECTED',             65, 'non-LFP brick voltage spread > 0.5 V (059)'),
  ('SUSPENSION_SERVICE_REQUIRED',            95, 'active CRITICAL chassis alert UI_a006*/CH_f* (059)'),
  ('SUSPENSION_SERVICE_RECOMMENDED',         75, 'active URGENT chassis alert CH_u* (059)'),
  ('SUSPENSION_LOOSENESS_LIKELY',            65, 'legacy suspension looseness status (descoped in 059)'),
  ('DRIVE_UNIT_DEGRADATION_LIKELY',          65, 'legacy drive-unit status (059)'),
  ('DUAL_MOTOR_IMBALANCE_LIKELY',            65, 'front/rear inverter temp or axle speed imbalance (059)'),
  ('THERMAL_THROTTLING_RISK',                65, 'dual-motor thermal throttling (059)'),
  ('WARNING',                                40, 'generic warning status (059)')
ON CONFLICT (status) DO UPDATE SET base_score = EXCLUDED.base_score, notes = EXCLUDED.notes;

-- Rebalanced weights over active subsystems; descoped heat_pump & regen_brake = 0.
CREATE OR REPLACE FUNCTION subsystem_weight(subsystem text)
RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE subsystem
    WHEN 'battery'     THEN 0.28
    WHEN 'alerts'      THEN 0.20
    WHEN 'drivetrain'  THEN 0.16
    WHEN 'pcs'         THEN 0.10
    WHEN 'low_voltage' THEN 0.10
    WHEN 'suspension'  THEN 0.06
    WHEN 'dual_motor'  THEN 0.05
    WHEN 'cybertruck'  THEN 0.05
    WHEN 'heat_pump'   THEN 0.00
    WHEN 'regen_brake' THEN 0.00
  END::numeric
$$;

CREATE OR REPLACE FUNCTION subsystem_applies(subsystem text, model text, motor_config text, has_heat_pump boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE subsystem
    -- Descoped in 059 (structurally starved parked proxy / Semi-only fields & driver-demand torque)
    WHEN 'heat_pump'   THEN false
    WHEN 'regen_brake' THEN false
    WHEN 'dual_motor'  THEN COALESCE(motor_config IN ('Dual Motor', 'Performance', 'Tri Motor'), false)
    WHEN 'cybertruck'  THEN COALESCE(model = 'CT', false)
    ELSE true
  END
$$;

-- Daily series (exact column list preserved)
CREATE OR REPLACE VIEW predictive_health_score_1d_live AS
WITH vm AS (
  SELECT vin, model, motor_config, has_heat_pump FROM vehicle_metadata
),
bat AS (
  SELECT t.ts, t.vin,
    subsystem_risk_score(
      CASE WHEN t.capacity_degradation_pct > 10 THEN 'BATTERY_CAPACITY_DEGRADED' ELSE 'NORMAL' END,
      NULL, GREATEST(0, t.capacity_degradation_pct)::double precision, NULL) AS score
  FROM battery_full_charge_trend t
  WHERE t.capacity_degradation_pct IS NOT NULL
),
drv AS (
  -- Thermal status only; no un-gated driver-demand torque modifier (059)
  SELECT ts, vin, subsystem_risk_score(status) AS score
  FROM drivetrain_diagnostics
),
alt AS (
  SELECT date_trunc('day', COALESCE(started_at, ts)) AS ts, vin,
    CASE
      WHEN COUNT(*) FILTER (WHERE severity = 'CRITICAL') > 0 THEN 100
      WHEN COUNT(*) FILTER (WHERE severity = 'URGENT')   > 0 THEN 75
      WHEN COUNT(*) FILTER (WHERE severity = 'WARNING') >= 3 THEN 50
      WHEN COUNT(*) FILTER (WHERE severity = 'WARNING')  > 0 THEN 25
      ELSE 5
    END AS score
  FROM parsed_alerts
  WHERE NOT alert_is_ignored(vin, alert_code)
  GROUP BY 1, 2
),
lv AS (
  SELECT ts, vin, subsystem_risk_score(status) AS score FROM low_voltage_diagnostics
),
sus AS (
  SELECT ts, vin, subsystem_risk_score(suspension_status) AS score FROM suspension_diagnostics
),
pcs AS (
  SELECT date_trunc('day', started) AS ts, vin,
    MAX(CASE WHEN flagged THEN 60 ELSE 5 END) AS score
  FROM pcs_charge_sessions
  GROUP BY 1, 2
),
dm AS (
  SELECT ts, vin,
    subsystem_risk_score(status, severity, GREATEST(0, COALESCE(temp_delta_trend_pct, 0))) AS score
  FROM dual_motor_diagnostics
  WHERE status <> 'NOT_APPLICABLE'
),
ct AS (
  SELECT ts, vin, subsystem_risk_score(status, severity, NULL::double precision) AS score
  FROM cybertruck_diagnostics
  WHERE model = 'CT' AND status <> 'NOT_APPLICABLE'
),
all_scores AS (
  SELECT ts, vin, 'battery'::text AS sub, score FROM bat
  UNION ALL SELECT ts, vin, 'drivetrain',  score FROM drv
  UNION ALL SELECT ts, vin, 'alerts',      score FROM alt
  UNION ALL SELECT ts, vin, 'low_voltage', score FROM lv
  UNION ALL SELECT ts, vin, 'suspension',  score FROM sus
  UNION ALL SELECT ts, vin, 'pcs',         score FROM pcs
  UNION ALL SELECT ts, vin, 'dual_motor',  score FROM dm
  UNION ALL SELECT ts, vin, 'cybertruck',  score FROM ct
),
gated AS (
  SELECT s.ts, s.vin, s.sub, s.score
  FROM all_scores s
  LEFT JOIN vm ON vm.vin = s.vin
  WHERE subsystem_applies(s.sub, vm.model, vm.motor_config, vm.has_heat_pump)
),
per_day AS (
  SELECT ts, vin,
    MAX(score) FILTER (WHERE sub = 'battery')     AS battery_score,
    MAX(score) FILTER (WHERE sub = 'drivetrain')  AS drivetrain_score,
    MAX(score) FILTER (WHERE sub = 'alerts')      AS alert_score,
    MAX(score) FILTER (WHERE sub = 'low_voltage') AS low_voltage_score,
    NULL::integer                                 AS heat_pump_score,
    NULL::integer                                 AS regen_brake_score,
    MAX(score) FILTER (WHERE sub = 'suspension')  AS suspension_score,
    MAX(score) FILTER (WHERE sub = 'pcs')         AS pcs_score,
    MAX(score) FILTER (WHERE sub = 'dual_motor')  AS dual_motor_score,
    MAX(score) FILTER (WHERE sub = 'cybertruck')  AS cybertruck_score
  FROM gated
  GROUP BY ts, vin
),
ranked AS (
  SELECT p.*,
    weighted_mean(
      ARRAY[battery_score, drivetrain_score, alert_score, low_voltage_score, heat_pump_score,
            regen_brake_score, suspension_score, pcs_score, dual_motor_score, cybertruck_score]::numeric[],
      ARRAY[subsystem_weight('battery'), subsystem_weight('drivetrain'), subsystem_weight('alerts'),
            subsystem_weight('low_voltage'), subsystem_weight('heat_pump'), subsystem_weight('regen_brake'),
            subsystem_weight('suspension'), subsystem_weight('pcs'), subsystem_weight('dual_motor'),
            subsystem_weight('cybertruck')]) AS overall_risk_score,
    GREATEST(battery_score, drivetrain_score, alert_score, low_voltage_score, heat_pump_score,
             regen_brake_score, suspension_score, pcs_score, dual_motor_score, cybertruck_score) AS max_score
  FROM per_day p
)
SELECT r.ts, r.vin,
  r.battery_score, r.drivetrain_score, r.alert_score, r.low_voltage_score, r.heat_pump_score,
  r.regen_brake_score, r.suspension_score, r.pcs_score, r.dual_motor_score, r.cybertruck_score,
  r.overall_risk_score,
  CASE WHEN r.max_score >= 40 THEN
    CASE r.max_score
      WHEN r.battery_score     THEN 'Battery'
      WHEN r.alert_score       THEN 'Alerts'
      WHEN r.drivetrain_score  THEN 'Drivetrain'
      WHEN r.low_voltage_score THEN '12V Battery'
      WHEN r.heat_pump_score   THEN 'Heat Pump'
      WHEN r.regen_brake_score THEN 'Regen/Brake'
      WHEN r.pcs_score         THEN 'PCS'
      WHEN r.dual_motor_score  THEN 'Dual Motor'
      WHEN r.suspension_score  THEN 'Suspension'
      WHEN r.cybertruck_score  THEN 'Cybertruck'
    END
  END AS highest_risk_subsystem,
  risk_band(r.overall_risk_score) AS overall_band,
  vm.model
FROM ranked r
LEFT JOIN vm ON vm.vin = r.vin;

-- Current summary (exact column list preserved)
CREATE OR REPLACE VIEW predictive_health_summary_live AS
WITH v AS (
  SELECT vin, model, battery_type, motor_config, has_heat_pump FROM vehicle_metadata
),
fresh AS (
  SELECT v.vin, lt.ts AS reported_ts
  FROM v
  LEFT JOIN LATERAL (SELECT t.ts FROM telemetry t WHERE t.vin = v.vin ORDER BY t.ts DESC LIMIT 1) lt ON TRUE
),
bfc AS (
  SELECT vin, MAX(peak_ts) AS last_ts FROM battery_full_charge_weekly GROUP BY vin
),
raw AS (
  SELECT
    v.vin, v.model, v.battery_type, v.motor_config, v.has_heat_pump,
    bfc.last_ts AS battery_last_ts,
    subsystem_risk_score(b.overall_status, b.max_alert_severity,
                         GREATEST(0, b.capacity_degradation_pct)::double precision,
                         CASE WHEN v.battery_type = 'LFP' THEN NULL ELSE b.last_day_brick_delta_max END) AS battery_raw,
    d.last_ts AS drivetrain_last_ts,
    -- Thermal status only; no driver-demand torque modifier (059)
    subsystem_risk_score(d.status) AS drivetrain_raw,
    GREATEST(f.reported_ts, a.latest_active_ts) AS alerts_last_ts,
    CASE
      WHEN COALESCE(a.critical_active, 0) > 0 THEN 100
      WHEN COALESCE(a.urgent_active, 0)   > 0 THEN 75
      WHEN COALESCE(a.warning_active, 0) >= 3 THEN 50
      WHEN COALESCE(a.warning_active, 0)  > 0 THEN 25
      ELSE 5
    END AS alerts_raw,
    lv.last_ts AS low_voltage_last_ts,
    subsystem_risk_score(lv.status) AS low_voltage_raw,
    NULL::timestamptz AS heat_pump_last_ts,
    NULL::integer     AS heat_pump_raw,
    rb.last_ts        AS regen_brake_last_ts,
    NULL::integer     AS regen_brake_raw,
    -- Alert-only suspension: fresh whenever vehicle is reporting
    GREATEST(s.last_diag_ts, f.reported_ts) AS suspension_last_ts,
    subsystem_risk_score(COALESCE(s.overall_status, 'NORMAL'), NULLIF(s.max_alert_severity, 'NONE')) AS suspension_raw,
    dm.last_ts AS dual_motor_last_ts,
    CASE WHEN dm.status <> 'NOT_APPLICABLE'
         THEN subsystem_risk_score(dm.status, dm.severity, GREATEST(0, COALESCE(dm.temp_delta_trend_pct, 0))) END AS dual_motor_raw,
    ct.last_ts AS cybertruck_last_ts,
    subsystem_risk_score(ct.overall_severity, ct.overall_severity) AS cybertruck_raw,
    pcs.last_session_ts AS pcs_last_ts,
    subsystem_risk_score(pcs.status) AS pcs_raw,
    a.critical_active, a.urgent_active, a.warning_active, a.total_active, a.critical_codes, a.urgent_codes,
    b.capacity_degradation_pct, b.last_day_brick_delta_max,
    d.inverter_temp_max, d.regen_degradation_pct,
    rb.brake_remaining_pct, rb.eff_trend_pct,
    NULL::numeric AS heat_pump_trend_pct,
    s.lat_std_trend_pct AS suspension_lat_std_trend_pct,
    dm.temp_delta_trend_pct AS dual_motor_temp_delta_trend_pct,
    dm.regen_trend_pct AS dual_motor_regen_trend_pct
  FROM v
  LEFT JOIN fresh f                  ON f.vin = v.vin
  LEFT JOIN bfc                      ON bfc.vin = v.vin
  LEFT JOIN battery_health_summary b ON b.vin = v.vin
  LEFT JOIN drivetrain_summary d     ON d.vin = v.vin
  LEFT JOIN alert_critical_active a  ON a.vin = v.vin
  LEFT JOIN low_voltage_status lv    ON lv.vin = v.vin
  LEFT JOIN regen_brake_summary rb   ON rb.vin = v.vin
  LEFT JOIN suspension_summary s     ON s.vin = v.vin
  LEFT JOIN dual_motor_summary dm    ON dm.vin = v.vin
  LEFT JOIN cybertruck_summary ct    ON ct.vin = v.vin
  LEFT JOIN pcs_status_summary pcs   ON pcs.vin = v.vin
),
scores AS (
  SELECT r.*,
    CASE WHEN subsystem_applies('battery', model, motor_config, has_heat_pump)
          AND battery_last_ts > now() - subsystem_evidence_limit('battery') THEN battery_raw END AS battery_score,
    CASE WHEN drivetrain_last_ts > now() - subsystem_evidence_limit('drivetrain') THEN drivetrain_raw END AS drivetrain_score,
    CASE WHEN alerts_last_ts > now() - subsystem_evidence_limit('alerts') THEN alerts_raw END AS alert_score,
    CASE WHEN low_voltage_last_ts > now() - subsystem_evidence_limit('low_voltage') THEN low_voltage_raw END AS low_voltage_score,
    NULL::integer AS heat_pump_score,
    NULL::integer AS regen_brake_score,
    CASE WHEN suspension_last_ts > now() - subsystem_evidence_limit('suspension') THEN suspension_raw END AS suspension_score,
    CASE WHEN subsystem_applies('dual_motor', model, motor_config, has_heat_pump)
          AND dual_motor_last_ts > now() - subsystem_evidence_limit('dual_motor') THEN dual_motor_raw END AS dual_motor_score,
    CASE WHEN subsystem_applies('cybertruck', model, motor_config, has_heat_pump)
          AND cybertruck_last_ts > now() - subsystem_evidence_limit('cybertruck') THEN cybertruck_raw END AS cybertruck_score,
    CASE WHEN pcs_last_ts > now() - subsystem_evidence_limit('pcs') THEN pcs_raw END AS pcs_score
  FROM raw r
),
ranked AS (
  SELECT s.*,
    ARRAY[battery_score, drivetrain_score, alert_score, low_voltage_score, heat_pump_score,
          regen_brake_score, suspension_score, dual_motor_score, cybertruck_score, pcs_score]::numeric[] AS sc,
    ARRAY[subsystem_weight('battery'), subsystem_weight('drivetrain'), subsystem_weight('alerts'),
          subsystem_weight('low_voltage'), subsystem_weight('heat_pump'), subsystem_weight('regen_brake'),
          subsystem_weight('suspension'), subsystem_weight('dual_motor'), subsystem_weight('cybertruck'),
          subsystem_weight('pcs')] AS wt,
    GREATEST(battery_score, drivetrain_score, alert_score, low_voltage_score, heat_pump_score,
             regen_brake_score, suspension_score, dual_motor_score, cybertruck_score, pcs_score) AS max_score,
    CASE WHEN battery_score IS NOT NULL AND battery_type IS DISTINCT FROM 'LFP'
         THEN LEAST(100, GREATEST(0, COALESCE(last_day_brick_delta_max, 0) * 200)) END AS brick_delta_score
  FROM scores s
),
final AS (
  SELECT r.*,
    weighted_mean(sc, wt) AS overall_risk_score,
    (SELECT COUNT(*) FROM UNNEST(sc) x WHERE x IS NOT NULL)::int AS scored_subsystems,
    (SELECT SUM(w) FROM UNNEST(sc, wt) u(x, w) WHERE x IS NOT NULL) AS scored_weight,
    -- Include alerts_last_ts (live telemetry reporting) so telemetry_age_h
    -- reflects actual freshness instead of midnight-truncated daily buckets (059).
    GREATEST(alerts_last_ts, battery_last_ts, drivetrain_last_ts, low_voltage_last_ts,
             suspension_last_ts, dual_motor_last_ts, cybertruck_last_ts, pcs_last_ts) AS evidence_last_ts
  FROM ranked r
)
SELECT
  vin,
  battery_score, drivetrain_score, alert_score, low_voltage_score, heat_pump_score,
  regen_brake_score, suspension_score, dual_motor_score, cybertruck_score, pcs_score,
  battery_score AS battery_risk,
  weighted_mean(ARRAY[drivetrain_score, pcs_score]::numeric[], ARRAY[0.70, 0.30]::numeric[]) AS powertrain_risk,
  ROUND(brick_delta_score::numeric, 1) AS thermal_risk,
  overall_risk_score,
  evidence_last_ts AS telemetry_last_ts,
  ROUND((EXTRACT(EPOCH FROM (now() - evidence_last_ts)) / 3600.0)::numeric, 1) AS telemetry_age_h,
  CASE WHEN max_score >= 40 THEN
    CASE max_score
      WHEN battery_score     THEN 'Battery'
      WHEN alert_score       THEN 'Alerts'
      WHEN drivetrain_score  THEN 'Drivetrain'
      WHEN low_voltage_score THEN '12V Battery'
      WHEN pcs_score         THEN 'PCS'
      WHEN dual_motor_score  THEN 'Dual Motor'
      WHEN suspension_score  THEN 'Suspension'
      WHEN cybertruck_score  THEN 'Cybertruck'
    END
  END AS highest_risk_subsystem,
  COALESCE(critical_active, 0) AS critical_alerts,
  COALESCE(urgent_active, 0)   AS urgent_alerts,
  COALESCE(warning_active, 0)  AS warning_alerts,
  COALESCE(total_active, 0)    AS total_active_alerts,
  COALESCE(critical_codes, '') AS active_critical_codes,
  COALESCE(urgent_codes, '')   AS active_urgent_codes,
  CASE
    WHEN COALESCE(critical_active, 0) > 0
      THEN 'IMMEDIATE SERVICE — Critical alert: ' || COALESCE(critical_codes, '')
    WHEN battery_score     >= 85 THEN 'Schedule battery service — capacity loss or cell imbalance at critical level'
    WHEN drivetrain_score  >= 85 THEN 'Schedule drivetrain inspection — inverter, heatsink or stator overheat detected'
    WHEN pcs_score         >= 85 THEN 'Have the charging system checked — AC charging repeatedly far below the requested current'
    WHEN suspension_score  >= 85 THEN 'Inspect suspension and alignment — chassis alert active'
    WHEN dual_motor_score  >= 85 THEN 'Inspect dual-motor system — severe front/rear imbalance detected'
    WHEN cybertruck_score  >= 85 THEN 'Inspect Cybertruck systems — tonneau, V2L, tri-motor or 4680 pack issue'
    WHEN COALESCE(urgent_active, 0) > 0
      THEN 'Schedule service — Urgent alert: ' || COALESCE(urgent_codes, '')
    WHEN battery_score     >= 60 THEN 'Book a battery health check at next service — capacity or imbalance trending worse'
    WHEN drivetrain_score  >= 60 THEN 'Monitor drivetrain temperatures — elevated temperature rise over ambient'
    WHEN pcs_score         >= 60 THEN 'Check the charging setup — AC charging drew well below the requested current in more than one session'
    WHEN low_voltage_score >= 60 THEN 'Have the 12V / low-voltage system diagnosed — DC-DC converter cycling >= 4 hrs/day while parked (advisory proxy, not a battery test)'
    WHEN suspension_score  >= 60 THEN 'Schedule suspension inspection — chassis alert active'
    WHEN dual_motor_score  >= 60 THEN 'Schedule dual-motor inspection — front/rear thermal or axle imbalance'
    WHEN cybertruck_score  >= 60 THEN 'Schedule Cybertruck inspection — tonneau, V2L or tri-motor anomaly'
    WHEN overall_risk_score IS NULL
      THEN 'No recent diagnostic data — check that telemetry is arriving'
    WHEN overall_risk_score >= 40
      THEN 'Plan preventive maintenance — several subsystems showing wear'
    ELSE 'No issues found in the subsystems with recent data'
  END AS recommended_action,
  model, battery_type, has_heat_pump,
  CASE
    WHEN COALESCE(critical_active, 0) > 0 THEN 'CRITICAL'
    WHEN overall_risk_score IS NULL THEN 'NO_DATA'
    ELSE (ARRAY['NORMAL', 'NORMAL', 'CAUTION', 'WARNING', 'CRITICAL'])[1 + GREATEST(
            band_rank(risk_band(overall_risk_score)),
            band_rank(risk_band(max_score)),
            CASE WHEN COALESCE(critical_active, 0) > 0 THEN 4 ELSE 0 END)]
  END AS headline_severity,
  scored_subsystems,
  scored_weight,
  battery_last_ts, drivetrain_last_ts, alerts_last_ts, low_voltage_last_ts, heat_pump_last_ts,
  regen_brake_last_ts, suspension_last_ts, dual_motor_last_ts, cybertruck_last_ts, pcs_last_ts,
  capacity_degradation_pct, last_day_brick_delta_max, inverter_temp_max, regen_degradation_pct,
  brake_remaining_pct, eff_trend_pct, heat_pump_trend_pct, suspension_lat_std_trend_pct,
  dual_motor_temp_delta_trend_pct, dual_motor_regen_trend_pct
FROM final;

CREATE OR REPLACE VIEW predictive_health_recommendations AS
WITH s AS (SELECT * FROM predictive_health_summary),
arms AS (
  SELECT vin, 'Battery'::text AS subsystem, battery_risk::numeric AS risk_score, battery_last_ts AS evidence_ts,
    CASE WHEN battery_risk >= 85 THEN 'Schedule battery pack inspection — capacity fade > 10% or brick imbalance > 0.5 V'
         WHEN battery_risk >= 60 THEN 'Monitor battery health — schedule diagnostic scan at next service'
         WHEN battery_risk >= 40 THEN 'Watch the full-charge capacity trend; no action yet'
         ELSE 'No action required' END AS recommendation
  FROM s
  UNION ALL
  SELECT vin, 'Powertrain', powertrain_risk, GREATEST(drivetrain_last_ts, pcs_last_ts),
    CASE WHEN powertrain_risk >= 85 THEN 'Schedule drivetrain inspection — inverter, heatsink or stator overheat detected'
         WHEN powertrain_risk >= 60 THEN 'Monitor drivetrain temperatures and AC charging behavior'
         WHEN powertrain_risk >= 40 THEN 'Keep an eye on drivetrain and charging trends'
         ELSE 'No action required' END
  FROM s
  UNION ALL
  SELECT vin, 'Thermal', thermal_risk, battery_last_ts,
    CASE WHEN thermal_risk IS NULL AND battery_type = 'LFP'
         THEN 'Descoped on LFP — parked heat-pump COP proxy was structurally starved and LFP brick spread near full charge is normal; HVAC faults still appear in Alerts'
         WHEN thermal_risk >= 85 THEN 'Inspect battery pack thermal/cell balance'
         WHEN thermal_risk >= 60 THEN 'Monitor battery brick voltage spread'
         WHEN thermal_risk >= 40 THEN 'Minor brick voltage spread — monitor'
         ELSE 'No action required' END
  FROM s
  UNION ALL
  SELECT vin, '12V / Electrical', low_voltage_score::numeric, low_voltage_last_ts,
    CASE WHEN low_voltage_score >= 60 THEN 'Have the 12V / low-voltage system diagnosed — DC-DC converter cycling >= 4 hrs/day while parked (excluding Sentry/HVAC; advisory proxy, not a battery test)'
         WHEN low_voltage_score >= 40 THEN 'Monitor 12V system — DC-DC activity while parked increasing'
         ELSE 'No action required' END
  FROM s
  UNION ALL
  SELECT vin, 'Suspension', suspension_score::numeric, suspension_last_ts,
    CASE WHEN suspension_score >= 85 THEN 'Immediate suspension check — chassis alert active (UI_a006 / CH_f)'
         WHEN suspension_score >= 60 THEN 'Schedule suspension inspection — urgent chassis alert active'
         ELSE 'No chassis alerts active (lateral-accel looseness proxy descoped)' END
  FROM s
  UNION ALL
  SELECT vin, 'Charging (PCS)', pcs_score::numeric, pcs_last_ts,
    CASE WHEN pcs_score >= 60 THEN 'Check the charging setup — AC charging drew well below the requested current in more than one session'
         WHEN pcs_score >= 40 THEN 'One AC session drew well below the requested current — watch the next sessions'
         ELSE 'No action required' END
  FROM s
  UNION ALL
  SELECT vin, 'Dual Motor', dual_motor_score::numeric, dual_motor_last_ts,
    CASE WHEN dual_motor_score >= 85 THEN 'Inspect dual-motor system immediately — severe front/rear imbalance detected'
         WHEN dual_motor_score >= 60 THEN 'Schedule dual-motor inspection — front/rear thermal or axle imbalance'
         WHEN dual_motor_score >= 40 THEN 'Monitor dual-motor balance — slight temp delta trend'
         ELSE 'No action required' END
  FROM s WHERE dual_motor_last_ts IS NOT NULL OR dual_motor_score IS NOT NULL
  UNION ALL
  SELECT vin, 'Cybertruck', cybertruck_score::numeric, cybertruck_last_ts,
    CASE WHEN cybertruck_score >= 85 THEN 'Inspect Cybertruck immediately — tonneau failure, severe tri-motor imbalance, or 4680 battery degradation'
         WHEN cybertruck_score >= 60 THEN 'Schedule Cybertruck inspection — tonneau, V2L or tri-motor issue detected'
         WHEN cybertruck_score >= 40 THEN 'Monitor Cybertruck subsystems — slight anomaly in tonneau, V2L, or tri-motor'
         ELSE 'No action required' END
  FROM s WHERE model = 'CT'
  UNION ALL
  SELECT vin, 'Brakes', NULL::numeric, regen_brake_last_ts, NULL::text
  FROM s
  UNION ALL
  SELECT i.vin, 'HV Isolation', subsystem_risk_score(i.status)::numeric, i.ts,
    CASE WHEN i.status = 'ISOLATION_RESISTANCE_LOW' THEN 'Have HV isolation inspected immediately — below FMVSS 305 / ISO 6469-3 minimum (500 Ohm/V)'
         WHEN i.status = 'WARNING' THEN 'Monitor HV isolation resistance — below 1000 Ohm/V warning threshold'
         ELSE 'No action required (above FMVSS 305 / ISO 6469-3 500 Ohm/V minimum)' END
  FROM (SELECT DISTINCT ON (vin) vin, status, ts FROM isolation_resistance_diagnostics
        WHERE status <> 'NO_DATA' ORDER BY vin, ts DESC) i
)
SELECT arms.vin, subsystem, risk_score,
  CASE
    WHEN subsystem = 'Brakes' AND brake_inspection_current(bw.last_inspection_at, bw.pad_replaced_at) THEN 'OK'
    WHEN subsystem = 'Brakes' THEN 'INFO'
    WHEN subsystem = 'Thermal' AND risk_score IS NULL THEN 'INFO'
    WHEN risk_score IS NULL THEN 'NO DATA'
    WHEN subsystem IN ('12V / Electrical', 'Charging (PCS)') AND risk_score >= 60 THEN 'WARNING'
    ELSE COALESCE(NULLIF(risk_band(risk_score), 'NORMAL'), 'OK')
  END AS severity,
  CASE
    WHEN subsystem = 'Brakes' AND bw.vin IS NULL
    THEN 'No odometer data yet'
    WHEN subsystem = 'Brakes' THEN
      CASE
        WHEN bw.wear_basis = 'SINCE_PAD_REPLACEMENT'
        THEN 'Pads replaced ' || to_char(bw.pad_replaced_at, 'YYYY-MM-DD')
             || ' at ' || to_char(bw.pad_replaced_odometer_mi, 'FM999,999') || ' mi; '
             || to_char(bw.pad_miles, 'FM999,999') || ' mi on this set. '
        WHEN bw.wear_basis = 'ORIGINAL_PADS_CONFIRMED'
        THEN 'Original pads at ' || to_char(bw.odometer_mi, 'FM999,999') || ' mi (owner-confirmed). '
        ELSE 'No pad history recorded (' || to_char(bw.odometer_mi, 'FM999,999') || ' mi on the odometer). '
      END
      || CASE WHEN bw.last_inspection_at IS NOT NULL
                   AND (bw.pad_replaced_at IS NULL OR bw.last_inspection_at >= bw.pad_replaced_at)
              THEN 'Pads checked OK on ' || to_char(bw.last_inspection_at, 'YYYY-MM-DD') || '. '
              ELSE '' END
      || 'No wear signal is available from telemetry; regen-heavy cars commonly exceed 100k mi on a set. Pad condition is checked at the periodic safety inspection.'
    WHEN subsystem = 'Thermal' AND risk_score IS NULL THEN recommendation
    WHEN risk_score IS NULL
    THEN 'No recent data for this subsystem (or it does not apply to this vehicle)'
    ELSE recommendation END AS recommendation,
  evidence_ts
FROM arms
LEFT JOIN brake_wear_estimate bw ON bw.vin = arms.vin AND arms.subsystem = 'Brakes';

-- Trim obsolete/descoped matviews (pcs_health_1d/1w, heat_pump_cop_1d) from refresh list
CREATE OR REPLACE FUNCTION predictive_matview_list()
RETURNS text[] LANGUAGE sql IMMUTABLE AS $$
  SELECT ARRAY[
    'vehicle_state_1h',
    'battery_capacity_1d',
    'low_voltage_wakeups_1d',
    'suspension_steering_1d',
    'drivetrain_highway_1d',
    'regen_brake_daily_1d',
    'alert_frequency_1w',
    'dual_motor_highway_1d',
    'tri_motor_highway_1d',
    'ct_tonneau_daily_1d',
    'ct_v2l_daily_1d',
    'predictive_health_score_1d_mat',
    'predictive_health_summary_mat'
  ]::text[]
$$;

-- ------------------------------------------------------------------
-- 5. Packfade v2 observable: charge-session DCChargingEnergyIn / dSOC
-- ------------------------------------------------------------------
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
    hv.hvac_used,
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
      WHERE x.vin = cs.vin AND x.field = 'HvacPower'
        AND x.str_value = 'HvacPowerStateOn'
        AND x.ts BETWEEN cs.started AND cs.ended
    ) AS hvac_used
  ) hv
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

COMMENT ON VIEW packfade_charge_segments IS
  'EXPERIMENTAL (059). Per-charge-session apparent capacity from onboard-integrated
   DCChargingEnergyIn / dSOC (~1% scatter on prod vs ~15-35% scatter for 30 s V*I
   drive integration). Input to tools/notify packfade-v2.';

-- Ensure read-only roles can read any newly created views/matviews
GRANT SELECT ON packfade_charge_segments TO grafana_ro;
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'dashframe_ro') THEN
    EXECUTE 'GRANT SELECT ON packfade_charge_segments TO dashframe_ro';
  END IF;
END $$;

-- Refresh stored health views with the updated definitions
SELECT refresh_one_matview('predictive_health_score_1d_mat') AS score_1d_refreshed;
SELECT refresh_one_matview('predictive_health_summary_mat')  AS summary_refreshed;
