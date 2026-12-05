# Predictive Maintenance — Architecture, Rationale & Implementation Review

**Date:** 2026-12-01  
**Scope:** migrations `001`–`058`, the Go packages `tools/notify/packfade` and `tools/notify/routeeff`, the Grafana dashboards, and the live TimescaleDB capture of one production vehicle (LFP pack, heat pump; about 1.85 M telemetry rows across 231 fields over seven months, 693 trips, 80 charge sessions).

---

## Executive Summary — Answering Your Two Questions

### 1) Does it make sense?

**Short answer: Partially — the deterministic, telemetry-grounded core makes strong sense, and the November 2026 self-audit (`034`–`056`) significantly improved its intellectual honesty; however, roughly half of the predictive subsystems still rely on weak/confounded proxies or unsupported fields, and the weighted 0–100 composite score adds false precision.**

The project's greatest strength is that you already caught and removed several bad ideas when confronted with real data (dropping the noisy anomaly CAGG layer in `039`, removing non-existent air suspension and `SteeringAngle` fields in `045`, replacing the broken `ChargeCurrentRequestMax` 16/32 A PCS check in `047`, switching battery capacity to full-charge peaks in `028`/`049`, and demoting the linear brake pad model to INFO-only in `056`).

Even after those cleanups, the stack splits cleanly into **three tiers of validity**:

| Tier | Subsystems | Verdict | Why |
|---|---|---|---|
| **Tier 1 — Sound & High Value** | **Full-charge battery capacity (`028`/`049`)**, **PCS requested-vs-actual AC current (`047`)**, **HV isolation resistance (`050`)**, **Vehicle alert parser (`012`/`034`/`048`/`055`)**, **Calendar service intervals (`032`/`037`)**, **Brake pad record-only (`056`)** | **Makes strong sense** | Direct physical observables or factory diagnostics. On live data, full-charge weekly peaks track `51.28 → 50.94 kWh` (`-0.61%` over 210 days, ~0.3% scatter), PCS has 55 eligible AC sessions with 0 false alarms, and HV isolation sits cleanly at `4,270–10,220 kΩ`. |
| **Tier 2 — Plausible Goal, Weak/Confounded Model** | **12V low-voltage proxy (`008`/`031`/`046`)**, **Heat pump COP proxy (`007`/`032`)**, **Drivetrain temps & peak torque (`011`)**, **Experimental Packfade (`057`)**, **Experimental Route Efficiency (`058`)** | **Conceptually reasonable, currently unreliable** | Real physical goals, but the current estimators are overwhelmed by unmodeled confounders (seasonality, sleep sampling bias, U-shaped HVAC load, stator battery-heating, driver behavior, or 30 s Nyquist aliasing). Several are already firing false positives or dead gates on the production server. |
| **Tier 3 — Does Not Make Sense as Built** | **Suspension looseness via 1-min `LateralAcceleration` stddev (`045`)**, **Regen/Brake efficiency & wear (`013`)**, **Weighted 0–100 `overall_risk_score` (`051`)** | **Reconsider / remove** | `LateralAcceleration` variance at >50 mph measures road curvature, not bushing wear (and has a 10× unit bug); `013` depends on Semi-only fields absent on passenger cars; and averaging 10 heterogeneous subsystems with arbitrary weights creates false precision compared to a clean worst-of-band status board. |

---

### 2) Is the implementation correct, and can it be improved?

**Short answer: The database engineering discipline is high (idempotent migrations, dependency manifest, concurrent matview refreshes with logging, unit-tested Go packages), *but* live inspection on the production server uncovered 14 concrete bugs — including 6 high-impact silent defects — plus several straightforward improvements that would dramatically increase accuracy.**

The most surprising empirical findings from the production server:
1. **`LateralAcceleration` is in m/s², not g** — causing `suspension_summary` to drop 80% of straight highway minutes and go stale on `2026-08-03` (`NO DATA` for 4 months).
2. **`LifetimeEnergyUsedDrive` (`// Semi-truck only` in `vehicle_data.proto`) and `LifetimeEnergyGainedRegen` have 0 rows in production** — turning `efficiency_wh_mi` into `0.0` every day via `GREATEST(NULL, 0)` and leaving 2 of 3 `regen_brake_diagnostics` checks permanently dead.
3. **Real Tesla alerts always carry descriptive suffixes** (`UI_a111_DashcamUsbDriveNotSuperSpeed`, `CP_a053_proxLatchedNoPilot`, `RCM2_a254_ens2Sht2Gnd`, `APP_w207_autosteerUnavailable`) — so exact-match severity overrides (`UI_a006`, `BMS_f064`), all 24 human-readable TSB descriptions in `parsed_alerts`, and `suspension_alerts`'s `name = 'UI_a006'` filter are dead code on real telemetry, while real ECU prefixes (`RCM2_*`, `APP_w*`, `VCFRONT_*`, `EPBL_*`) fall through to `Other / INFO`.
4. **29 of 31 heat-pump days contain non-rest hours** because `heat_pump_cop_1d` was never migrated to `vehicle_state_1h` and `MAX(Gear)` fails alphabetically (`'invalid' > 'ShiftStateD'`), while un-gated `trend_pct` leaks false CAUTION/WARNING spikes (`41`, `68`) into `predictive_health_score_1d` even when sample counts fail.
5. **`route_efficiency_estimate` (`058`) is currently reporting a statistically significant false positive (`+33.2%/yr`, 95% CI `[+6.4%, +86.1%]`)** because short-trip Wh/km follows a **U-curve** across temperature (May 13.6 °C = `205 Wh/km`, Jul 23.3 °C = `303 Wh/km`, Sep 16.8 °C = `198 Wh/km`, Nov 6.0 °C = `274 Wh/km`), which linear `outside_temp_c` cancels out (`-1.2%/10°C`) and dumps into time drift.
6. **`packfade` (`057`) uses 30 s `V × I` drive integration (`sd = 6–17 kWh`, 95% CI `[-59%, +72%] / yr`), whereas `DCChargingEnergyIn / ΔSOC` on charge sessions in your same database already has ~1% scatter (`50.2–51.1 kWh`)** — 15× tighter and unbiased.

---

## Detailed Issue List (Verified Against Code & Live Data on the production server)

### High-Impact / Functional Bugs

#### BUG-1: `LateralAcceleration` unit mismatch (`m/s²` treated as `g`) breaks Suspension (`045`)
- **Where:** `deploy/sql/045_remove_unsupported_fields.sql` (lines 177–180, 200, 234)
- **Code:**
  ```sql
  COUNT(*) FILTER (WHERE speed_avg > 50 AND ABS(lat_accel_avg) < 0.05) AS straight_highway_minutes
  ...
  WHEN n_30d >= 10 AND lat_accel_stddev > 0.03 AND lat_std_30d > lat_std_90d * 1.5
    THEN 'SUSPENSION_LOOSENESS_LIKELY'
  ```
- **Live evidence (production):**
  - `LateralAcceleration` spans `-5.450` to `+4.894` (clearly **m/s²**, ~±0.55 g; `LongitudinalAcceleration` spans `-4.867` to `+4.432`).
  - Across `1,710` highway minutes (`speed_avg > 50 mph`), median `|lat_accel_avg|` is `0.139 m/s²` and p90 is `0.359 m/s²`.
  - `< 0.05` (meant as `0.05 g` ≈ `0.49 m/s²`) rejects **80.2%** of highway minutes (`338 / 1,710`, vs `1,643 / 1,710` at `< 0.50 m/s²`).
  - Only `8` of `26` highway days meet `straight_highway_minutes >= 5`, and the latest was **`2026-08-03`** — leaving `Suspension` stuck on `NO DATA` in `predictive_health_recommendations` even though the car drove highways on `2026-11-23`.
  - Meanwhile, the looseness floor `lat_accel_stddev > 0.03` (meant as `0.03 g` ≈ `0.29 m/s²`) is 10× too small; actual highway `lat_accel_stddev` averages `0.207 m/s²`, so the floor is always satisfied.

#### BUG-2: Semi-only / unemitted fields in `regen_brake_diagnostics` (`013`) + `GREATEST(NULL, 0) = 0`
- **Where:** `deploy/sql/013_regen_brake_diagnostics.sql` (lines 63–64, 177–186, 198–211, 284–297); `deploy/sql/056_brake_info_only.sql` (lines 72–76, 101–116)
- **Code & Proto:**
  - `protos/vehicle_data.proto:113` explicitly comments `LifetimeEnergyUsedDrive = 103; // Semi-truck only`.
  - `LifetimeEnergyGainedRegen` (`= 134`) is also never emitted by the Model 3.
  - In PostgreSQL, `GREATEST(NULL, 0)` returns **`0`**, not `NULL`.
- **Live evidence (production):**
  - `LifetimeEnergyUsedDrive`: **0 rows**. `LifetimeEnergyGainedRegen`: **0 rows**. (`LifetimeEnergyUsed` *is* sent: `2,355` rows, `33,110 → 35,107 kWh`.)
  - `regen_brake_summary` reports `efficiency_wh_mi = 0.0`, `regen_wh_mi = 0.0`, `eff_7d_avg = 0.0`, `eff_30d_avg = 0.0`, `eff_trend_pct = NULL`, `regen_ratio_pct = NULL`.
  - `brake_wear_estimate` reports `lifetime_regen_ratio_pct = 0.0`, `wear_pct = 100.0`, `remaining_pct = 0.0`, and **`brake_style_assessment = 'Very light regen'`** (false — the data is missing, not zero!).
  - Both `EFFICIENCY_ANOMALY` and the energy-based `REGEN_DEGRADATION_LIKELY` branch (`regen_7d < regen_30d * 0.90`) are permanently dead code on passenger vehicles.

#### BUG-3: Alert parser (`012`/`053`/`055`) & `suspension_alerts` (`010`) break on real suffixed Tesla alert names and miss real ECU prefixes
- **Where:** `deploy/sql/055_alert_ignore_and_brake_baseline.sql` (lines 143–236), `deploy/sql/010_suspension_diagnostics.sql` (`suspension_alerts`)
- **Live evidence (production):**
  Every single alert in `vehicle_alerts` includes a descriptive suffix:
  - `UI_a111_DashcamUsbDriveNotSuperSpeed` (1,145)
  - `UI_a161_ECallTemporarilyUnavailable` (129)
  - `RCM2_a254_ens2Sht2Gnd` (65 — Restraint Control Module / airbag ECU!)
  - `APP_w207_autosteerUnavailable` (38), `APP_w269_autopilotLimited` (35), `APP_w073_issueEscalatedLDW` (26), `APP_w304_lssCamBlockedStatus` (14), `APP_w050_aeb_event` (3)
  - `UI_a112_badUSBDevice` (17), `UI_a139_postponedConfigChange` (12)
  - `VCFRONT_a008_adaptiveHeadlightsUnavailableStalk` (3), `VCLEFT_a182_emergencyLatchRel` (1), `VCSEC_a510_watchKeyOffWrist` (2), `CP_a053_proxLatchedNoPilot` (1), `CP_a054_cableNotSecured` (1), `EPBL_a180_dynamicActive` (1)
- **Impact:**
  1. `WHEN a.name IN ('UI_a006', 'BMS_f064', 'PCS_f001', 'DI_f001') THEN 'CRITICAL'` fails for `UI_a006_<suffix>`, silently downgrading it to `WARNING` via `LIKE 'UI_a%'`.
  2. `suspension_alerts` filters `WHERE name = 'UI_a006' OR name LIKE 'CH_%'`, completely missing `UI_a006_<suffix>`.
  3. All 24 `CASE a.name WHEN '...'` human-readable descriptions + TSB citations in `parsed_alerts` are exact matches and **never trigger** on real telemetry (only `UI_a111` was fixed with `LIKE 'UI\_a111\_%'` in `053`/`055`).
  4. Real ECU prefixes (`RCM2_*`, `APP_w*`, `VCFRONT_*`, `VCLEFT_*`, `VCSEC_*`, `EPBL_*`, `ESP_*`, `TAS_*`, `PM_*`) are not in the subsystem or severity `CASE` chains, so even restraint/airbag (`RCM2_a254_ens2Sht2Gnd`) and AEB (`APP_w050_aeb_event`) alerts are misclassified as `Other / INFO`.

#### BUG-4: Heat pump `heat_pump_cop_1d` (`007`) missed `046`'s `vehicle_state_1h` fix and `MAX(Gear)` is defeated by ASCII ordering
- **Where:** `deploy/sql/007_heat_pump_diagnostics.sql` (lines 55, 86–115), `deploy/sql/028_battery_health_fixes.sql` (lines 145–150)
- **Root cause:**
  - `heat_pump_samples_1h` aggregates `MAX(CASE WHEN field = 'Gear' THEN str_value END) AS gear`. In ASCII, `'invalid'` (`105`) > `'ShiftStateP'` (`83`) > `'ShiftStateD'` (`83`). Whenever the car drives (`ShiftStateD`) and parks (`invalid`) within the same hour, `MAX(Gear)` returns `'invalid'` — defeating `gear IN ('P', 'ShiftStateP', 'invalid', '')`!
  - `046` introduced `vehicle_state_1h` to fix this for `battery_capacity_1d` and `low_voltage_wakeups_1d`, but did **not** update `heat_pump_cop_1d` or `battery_rest_capacity`.
  - Additionally, in `heat_pump_cop_1d`, `valid_hours` and `avg_temp_delta` use looser `FILTER` predicates than `avg_power_per_degree` (omitting the gear and `ac/dc_charge_power_max <= 0` guards — already noted as an unfixed limitation in `032`).
- **Live evidence (production):**
  - **29 of 31** qualifying heat-pump days contain hours where `vehicle_state_1h.at_rest IS NOT TRUE`.
  - Example: `2026-11-17 07:00` had `at_rest = false`, `gear = 'invalid'`, `spd = NULL`, `p_w = 4,192 W`, `ΔT = 10.7 °C` → produced `PPD = 390.02 W/°C`.
  - Across all 31 days in 7 months, daily PPD spans **`4.15` to `749.39 W/°C`** (180× noise!), and `valid_hours_7d >= 8 AND valid_hours_30d >= 24 AND n_30d >= 10` has **never been satisfied once** (`n_30d` maxes out around `4–7`), so `HEAT_PUMP_DEGRADATION_LIKELY` is effectively unreachable.

#### BUG-5: Un-gated `trend_pct` leaks small-sample noise into `subsystem_risk_score()` (`007`/`011`/`013`/`051`)
- **Where:** `deploy/sql/032_service_and_heatpump_fixes.sql` (lines 251–257), `deploy/sql/051_health_scoring_v2.sql` (lines 134, 153, 159, 295, 309, 312)
- **Root cause:** `heat_pump_diagnostics` gates `status` on `valid_hours_7d >= 8 AND valid_hours_30d >= 24 AND n_7d >= 3 AND n_30d >= 10`, **but computes `trend_pct` without any sample-count gate**. `predictive_health_summary_live` and `predictive_health_score_1d_live` then pass `GREATEST(0, trend_pct)` into `subsystem_risk_score()`, which adds `FLOOR(degradation_pct / 3)` points even when `status = 'NORMAL'`.
- **Live evidence (production):**
  - On `2026-11-22`, `heat_pump_diagnostics` had `n_7d = 2, n_30d = 5`, `status = 'NORMAL'`, yet `trend_pct = +108.8%` → `heat_pump_score` jumped to **`41` (CAUTION)**!
  - On `2026-05-23`, the same mechanism pushed `heat_pump_score` to **`68` (WARNING)**!
  - Similarly, `drivetrain_score` currently sits at `6` (instead of `5`) from a meaningless `-2.7%` month-to-month swing in driver-observed `peak_regen_torque`.

#### BUG-6: `route_efficiency` (`058`) fires a statistically significant false positive (`+33.2%/yr`) due to U-curve misspecification, seasonal confounding & per-route collinearity
- **Where:** `tools/notify/routeeff/routeeff.go` (lines 94–111, 730–799), `deploy/sql/058_route_efficiency.sql`
- **Live evidence (production):**
  - Pooled estimate on `2026-12-01` (14 routes, 241 trips, 107 days, 205.9-day span): **`drift = +33.23 %/yr`, 95% CI `[+6.44, +86.13] %/yr`** (excludes zero — claims significant efficiency degradation!), with `temp_effect = -1.21 %/10°C`.
  - Why it failed is immediately visible in monthly `route_efficiency_points`:
    | Month | Trips | Avg Outside °C | Avg Wh/km | Avg Tyre Bar |
    |---|---:|---:|---:|---:|
    | 2026-05 | 19 | 13.6 °C | **205** | 2.98 |
    | 2026-06 | 55 | 20.6 °C | **253** | 2.99 |
    | 2026-07 | 51 | 23.3 °C | **303** | 2.99 |
    | 2026-08 | 7 | 23.6 °C | **258** | 2.98 |
    | 2026-09 | 35 | 16.8 °C | **198** | 2.78 |
    | 2026-10 | 28 | 12.9 °C | **204** | 2.73 |
    | 2026-11 | 46 | 6.0 °C | **274** | 2.71 |
  - **Three compounding causes:**
    1. **Functional-form misspecification:** Short-trip (1.3–2.5 km) energy vs temperature is a sharp **U-curve** centered near ~16 °C (summer A/C cabin cooldown peaks at `303 Wh/km` in July; winter cabin heating peaks at `274 Wh/km` in November). Fitting a single linear `temp` slope across a U-curve cancels to `-1.2%/10°C`, pushing the summer-to-winter transition directly into the linear `time` coefficient! (This same U-curve also caused `tyre_pressure_bar` to get the wrong sign when tested: tyres were `2.99 bar` during July's A/C peak and `2.73 bar` during mild October!)
    2. **Unmodeled seasonal confounding with `< 1 year` span:** Over 206 days (May–Nov), wet roads, cold soak, and winter tyres are monotonically correlated with time.
    3. **Per-route collinearity explosion:** Fitting 3 parameters (`intercept, time, temp`) on `9–12` trips over `60–100` days yields absurd stored values in `route_efficiency_routes` — e.g., `Route M: drift = +159,133.8%/yr [CI -100.0, +912,485,616.4]`, `Route L: -82.9% [-93.8, +42,371.6]`, `Route N: -92.4% [NULL, NULL]`.

---

### Medium-Impact Bugs & Conceptual Flaws

#### BUG-7: `pm_status_dictionary` key mismatches & 12V CRITICAL headline contradiction (`025`/`038`/`051`)
- **Where:** `deploy/sql/025_pm_review_fixes.sql`, `deploy/sql/038_status_dictionary_and_texts.sql`, `deploy/sql/051_health_scoring_v2.sql`
- **Issue:**
  - `pm_status_dictionary` defines unprefixed statuses (`LOOSENESS_LIKELY`, `IMBALANCE_DETECTED`, `IMBALANCE_LIKELY`, `ALIGNMENT_LIKELY`, `THROTTLING_RISK`), while views emit prefixed strings (`SUSPENSION_LOOSENESS_LIKELY`, `BATTERY_IMBALANCE_DETECTED`, `DUAL_MOTOR_IMBALANCE_LIKELY`, `THERMAL_THROTTLING_RISK`). Because `subsystem_risk_score()` performs an exact lookup (`WHERE d.status = subsystem_risk_score.status`), those dictionary entries never match and silently fall back to the `LIKE` chain.
  - `LOW_VOLTAGE_BATTERY_DEGRADATION_LIKELY` is absent from `pm_status_dictionary`, so it hits `LIKE '%DEGRADATION_LIKELY%'` → **`base_score = 90`**. Under `051`'s worst-of-band rule (`>= 85 = CRITICAL`), a noisy 12V DC-DC wakeup spike turns `predictive_health_summary.headline_severity` **CRITICAL**, directly contradicting `predictive_health_recommendations` (which caps 12V at `WARNING` because it is an activity proxy, not a battery test).
- **Live evidence (production):** `low_voltage_score` hit **`90`** twice (`2026-08-04`: `1.20` vs `0.59` cycling hrs/day; `2026-10-30`: `2.17` vs `1.08` cycling hrs/day).

#### BUG-8: 12V `low_voltage_wakeups_1d` selection bias (`sleep_hours` only counts hours when the car woke up!)
- **Where:** `deploy/sql/046_vehicle_state_carry_forward.sql` (lines 250–264), `deploy/sql/031_diagnostic_sign_fixes.sql` (lines 470–559)
- **Issue:**
  - `low_voltage_wakeups_1d` filters `COUNT(*) FILTER (WHERE asleep AND dcdc_total_samples > 0) AS sleep_hours`.
  - When a Tesla is genuinely asleep, it streams **zero** telemetry (`dcdc_total_samples = 0`). So truly clean sleep hours are invisible, and `sleep_hours` averages only **`2.04 hours/day`** on the production server — almost exclusively the hours where the car *woke up* while parked!
  - Because `dcdc_cycling_sleep_hours` averages `1.38/day` (`wakeup_rate = 0.61–0.83`), adding just 1 extra app/API wake-up per day doubles a small baseline (`0.59 → 1.20`) and fires `LOW_VOLTAGE_BATTERY_DEGRADATION_LIKELY` (`score = 90`).
  - Sentry Mode (`SentryModeStateArmed`), Cabin Overheat Protection, and preconditioning wakes are also not excluded.

#### BUG-9: Drivetrain `DiStatorTempR > 120 °C` collides with normal Tesla stator battery-heating + seasonal inverter temp drift (`011`)
- **Where:** `deploy/sql/011_drivetrain_diagnostics.sql` (lines 56–151, 319–342)
- **Live evidence (production):**
  - `DiStatorTempR` hit **`120 °C`** on `2026-11-15` during `DetailedChargeStateCharging` and **`117 °C`** on `2026-05-30` right after charging (`speed = 7.5 mph`).
  - Tesla Model 3 intentionally drives zero-torque waste current through the rear motor stator (up to ~115–120 °C) to heat the battery during Supercharger preconditioning and cold charging.
  - Because `drivetrain_samples_1h` takes hourly `MAX(DiStatorTempR)` and `drivetrain_highway_1d` filters by `vehicle_speed_max > 50` in the same hour, arriving at a Supercharger off the highway can trip `stator_temp_max > 120` → **`INVERTER_OVERHEAT_RISK` (score 90, CRITICAL)**!
  - Additionally, `inv_temp_7d > inv_temp_90d + 2σ` is not normalized for `OutsideTemp` (`inv_temp_7d_avg` is `11.0 °C` in late Nov vs `19.1 °C` 90-day avg); spring warming (`5 °C → 25 °C`) will trip the dynamic overheat rule without any fault.
  - Finally, `peak_regen_torque` and `peak_accel_torque` measure **observed driver demand** (and BMS cold/high-SOC regen limits), not drive-unit torque capacity — driving gently or on wet winter roads for 30 days can trigger `DRIVE_UNIT_DEGRADATION_LIKELY`.

#### BUG-10: Unfiltered CAN sentinels & contactor-open voltage artifacts (`PackVoltage = 4.81 V`, `DiAxleSpeedR = -3276.8`)
- **Where:** `deploy/sql/007_heat_pump_diagnostics.sql`, `016_dual_motor_diagnostics.sql`, `057_packfade_capacity.sql`
- **Live evidence (production):**
  - `PackVoltage`: `536` rows `< 200 V` (min `4.81 V` — HV contactors open).
  - `DiAxleSpeedR`: `716` rows `< -1000` (exact CAN invalid sentinel `-3276.8`).
  - `DiSlaveTorqueCmd`: `838` rows, `0` numeric values (all `'invalid'` strings).
- **Impact:** On dual-motor vehicles, averaging `-3276.8` sentinels in `dual_motor_samples_1h.axle_speed_*` will silently corrupt `axle_speed_imbalance_pct`. Low contactor-open `PackVoltage` rows can skew hourly `pack_voltage_avg`.

#### BUG-11: Overlapping rolling windows left unfixed in 5 subsystems (`007`, `010`/`045`, `011`, `013`, `016`)
- **Where:** `heat_pump_diagnostics` (7d vs 30d), `drivetrain_diagnostics` (7d/30d vs 90d), `regen_brake_diagnostics` (7d vs 30d), `suspension_diagnostics` (30d vs 90d), `dual_motor_diagnostics` (7d vs 30d/90d)
- **Issue:** `031` properly fixed `low_voltage_diagnostics` so the baseline (`wbase`: 37d..7d preceding) excludes the recent 7-day window. Every other subsystem still compares a recent window against a longer window that **includes** the recent window, diluting true step changes by 23–33% (7/30 or 30/90).

#### BUG-12: `telemetry_age_h` reaches 22.5–24+ h daily during live telemetry (`051`)
- **Where:** `deploy/sql/051_health_scoring_v2.sql` (lines 387–400, 484)
- **Live evidence (production):** Three hours after `vehicle_last_seen`, `telemetry_last_ts` was `2026-12-01 00:00:00+00` and **`telemetry_age_h = 22.5`** because `evidence_last_ts` takes `GREATEST()` of midnight-truncated daily buckets and excludes `alerts_last_ts`. Any dashboard rule greying out tiles at `> 24 h` will trip routinely overnight even when the car is healthy and online.

#### BUG-13: Performance & operational hygiene (`vehicle_state_1h` scaling, unused matviews, historical CAGG failures)
- **Where:** `deploy/sql/046_vehicle_state_carry_forward.sql`, `deploy/sql/051_health_scoring_v2.sql` (`predictive_matview_list`)
- **Live evidence (production):**
  - `vehicle_state_1h` refresh already takes **`16.28 s`** every hour (5.4× slower than the `3 s` figure documented in `deploy/README.md`, and more than halfway to the `30 s` rewrite threshold after just 7 months on 1 VIN) because it runs 7 correlated subqueries per vehicle-hour across all history.
  - `predictive_matview_list()` still refreshes obsolete `pcs_health_1d` and `pcs_health_1w` (replaced by `047`), plus Cybertruck/dual-motor/tri-motor matviews every hour.
  - `timescaledb_information.job_stats` shows thousands of historical CAGG refresh failures (`4,303` on `battery_samples_1h`, `3,723` on `drivetrain_samples_1h`, `3,596` on `dual_motor_samples_1h`, `3,030` on `heat_pump_samples_1h`). All are currently succeeding, likely left over from earlier schema/compression contention, but worth monitoring in the weekly report.

---

### Low-Impact / Documentation & Unexercised Code Issues

#### BUG-14: Cybertruck `ct_tonneau_daily_1d` (`017`), dashboard header mismatch, and stale rationale docs
1. **Cybertruck tonneau `stuck_hours` (`017`, lines 109–111):** `COUNT(*) FILTER (WHERE open_pct_last IS NOT NULL AND open_pct_min = open_pct_max)` counts **every normal stationary hour** (closed at 0% or open at 100%) as a `stuck_hour`! It should only count hours where `position_last` indicates moving/stuck or `open_pct` stays strictly between `0` and `100` (e.g. `> 2 AND < 98`) while commanded to move.
2. **All 16 Grafana dashboards query `detect_vehicle_from_vin('$vin')`** for the top vehicle banner instead of `vehicle_metadata`, bypassing `vehicles.manual_override` (`043`) and `054`'s VIN-based battery chemistry.
3. **Stale documentation:**
   - `PREDICTIVE_MAINTENANCE_RATIONALE.md` has not been updated for `026`–`058`: it still describes the deleted anomaly layer (`005`), deleted air suspension (`015`), deleted `SteeringAngle` (`010`), old `ChargeCurrentRequestMax` 16/32 A PCS rule (`006`), linear brake wear model, and May-2026 fixed weights summing to 1.00.
   - `PREDICTIVE_MAINTENANCE_IMPLEMENTATION.md` has a helpful Nov 2026 summary box, but its main sections still describe superseded SQL and omit `053`–`058` (`packfade` and `route_efficiency`).

---

## Deep Dive: Experimental `packfade` (`057`) vs Real Data

Your Go implementation in `tools/notify/packfade/` is clean, deterministic, well-tested, and mathematically faithful (weighted Huber IRLS to convergence, MAD scale on weight-standardised residuals, seeded date-clustered bootstrap). **The problem is the observable, not the statistics:**

- On the production server, integrating instantaneous 30 s `PackVoltage × PackCurrent` over dynamic drives (`packfade_segments`):
  - Rejects **94.4%** of drives (`652 / 691`: `533` `< 5 pp` SOC drop, `99` low coverage, `16` charging, `4` no drop) — leaving only `39` drives (`20` calibrated-start).
  - Suffers massive **Nyquist aliasing** (driving power swings between `-50 kW` regen and `+180 kW` acceleration over 1–3 s, far faster than the 30 s polling cadence), producing monthly per-drive standard deviations of **`5.5` to `17.3 kWh`** (~15–35% scatter) and a systematic **~4–6 kWh downward bias** (`44.7–47.0 kWh` vs `50.94 kWh`).
  - Produces 95% confidence intervals of **`[-59.4%, +71.6%] / yr`** (`all`) and **`[-1,587.9%, +87.5%] / yr`** (`calibrated_start`) — orders of magnitude too wide to detect real 1–3%/yr EV pack fade.

**Empirical alternative already in your database (`DCChargingEnergyIn / ΔSOC`):**  
Querying the 15 most recent charge sessions with `ΔSOC ≥ 20%` on the production server gives:
`50.73, 50.96, 50.30, 50.19, 51.04, 52.34, 50.61, 51.84, 50.88, 50.45, 50.67, (56.70 outlier), 50.54, 51.12, 51.12 kWh`.
- Because `DCChargingEnergyIn` is integrated **onboard by the BMS at high frequency**, there is **zero 30 s aliasing**.
- Scatter is **~0.5 kWh (~1%)** — **15–20× tighter** than 30 s drive `V × I` integration — and matches `battery_full_charge_weekly` (`50.94 kWh`) with no downward bias.
- Unlike `battery_full_charge_weekly`, it works for **NMC/NCA packs** that rarely charge to 100% (just exclude or flag sessions with active HVAC/battery heating; Huber IRLS handles occasional outliers like session 56 automatically).
- Applying Packfade's Huber-WLS + temperature + date-clustered bootstrap engine to **`DCChargingEnergyIn / ΔSOC`** (and/or **`battery_full_charge_weekly`**) would give you tight, trustworthy fade confidence intervals in months instead of decades.

---

## Prioritized Improvement Roadmap

### P0 — Quick Fixes for Silent Production Bugs
1. **Fix alert code matching (`010`, `055`):** Extract base code via `split_part(name, '_', 1) || '_' || split_part(name, '_', 2)` (or match `name = code OR name LIKE code || '\_%'`) for all severity overrides, `suspension_alerts`, and the 24 TSB descriptions. Add real ECU prefixes (`RCM2_*`, `APP_*`, `VCFRONT_*`, `VCLEFT_*`, `VCSEC_*`, `EPBL_*`).
2. **Fix `regen_brake_diagnostics` (`013`) & `brake_wear_estimate` (`056`):** Stop relying on Semi-only `LifetimeEnergyUsedDrive` and `LifetimeEnergyGainedRegen`. Compute drive efficiency from `LifetimeEnergyUsed` (or `trips_mat.kwh_used / distance_mi`), preserve `NULL` instead of `GREATEST(NULL, 0)`, and return `NULL` / `'No regen energy counter'` instead of `'Very light regen'` when `LifetimeEnergyGainedRegen` is absent.
3. **Gate `trend_pct` before scoring (`007`/`032`, `011`, `013`, `051`):** Return `NULL` for `trend_pct` / `regen_degradation_pct` / `eff_trend_pct` when the minimum sample-count gate (`n_7d`, `n_30d`, `valid_hours`) is not met, so small-sample noise cannot inflate `subsystem_risk_score()`.
4. **Fix `pm_status_dictionary` keys & cap 12V base score (`025`/`038`):** Register the exact status strings emitted by views, and add `LOW_VOLTAGE_BATTERY_DEGRADATION_LIKELY` at `base_score = 60` (WARNING) so the 12V proxy can never push `headline_severity` to `CRITICAL`.
5. **Fix `LateralAcceleration` units (`045`) — or remove the looseness proxy:** If kept, update thresholds from g to m/s² (`0.50 m/s²` straight filter, `~0.30 m/s²` stddev floor); better yet, demote `lat_accel_stddev` to an informational metric on Dashboard 10 and score Suspension purely on `UI_a006*` / `CH_*` alerts.

### P1 — Domain & Statistical Modeling Upgrades
6. **Heat pump (`007`):** Rebuild `heat_pump_cop_1d` using `vehicle_state_1h` (`at_rest IS TRUE`), unify the `FILTER` predicates across `avg_power_per_degree` / `avg_temp_delta` / `valid_hours`, and split **heating** (`OutsideTemp < InsideTemp - 3`) from **cooling** (`OutsideTemp > InsideTemp + 3`). Use non-overlapping baseline windows (`wbase` 37d..7d).
7. **12V / Low-Voltage (`008`/`046`):** Compute wakeup rate against **all parked hours** (`vehicle_state_1h.at_rest IS TRUE`, including silent sleep hours with 0 `DCDCEnable` rows), exclude Sentry Mode (`SentryModeStateArmed`) and HVAC-on hours, and require a sensible absolute floor (e.g., `cycling_7d >= 4` hours/day) before flagging.
8. **Drivetrain (`011`):**
   - Exclude charging/preconditioning samples (`PackCurrent > 0` or `DetailedChargeState IN ('Charging', 'Starting')`) before taking `MAX(DiStatorTemp*)` so intentional 115–120 °C stator battery heating never trips `INVERTER_OVERHEAT_RISK`.
   - Normalize inverter/heatsink temperatures as **temperature rise over ambient** (`Temp - OutsideTemp`) and use non-overlapping windows so seasonal warming does not trigger false overheats.
   - Filter CAN sentinels (`DiAxleSpeed* > -1000`, `PackVoltage > 200`).
   - Stop flagging driver-chosen `peak_regen_torque` / `peak_accel_torque` drops as motor failure unless conditioned on reproducible full-regen conditions (`Soc < 80%`, `ModuleTempMin > 15 °C`, `PedalPosition = 0`, `VehicleSpeed > 40 mph`).
9. **Route Efficiency (`058`):**
   - Replace linear `outside_temp_c` with a **piecewise-linear V/U-curve** (`heating_deg = max(0, 17 - T)` and `cooling_deg = max(0, T - 17)`).
   - Once the U-curve is modeled, re-evaluate `tyre_pressure_bar` (your live data shows a real `2.99 → 2.71 bar` drop from summer to November — genuinely useful to surface!).
   - Require `MinSpanDays >= 365` (or add a collinearity guard on `|corr(time, temp)|` and suppress `StatusOK` on short per-route histories that explode to `> ±100%/yr`), and consider raising `MinMedianKm` (e.g., `>= 3 km`) or distance-weighting so 1–2 km HVAC-dominated hops don't swamp steady driving.
10. **Packfade (`057`):** Switch the observable (or add a primary variant) from 30 s drive `V × I` to **`DCChargingEnergyIn / ΔSOC`** on charge sessions (`ΔSOC ≥ 20%`, HVAC off) — and optionally run the same Huber-WLS + bootstrap trend estimator over `battery_full_charge_weekly` to add a 95% CI to the headline capacity fade.

### P2 — Architecture, Standards & Documentation
11. **Tie HV Isolation thresholds (`050`) to FMVSS 305 / ISO 6469-3:** Minimum safe isolation is `500 Ω/V` (~`175–200 kΩ` on a 350–400 V pack, ~`400 kΩ` on an 800 V Cybertruck). Using `min_kohm < PackVoltage * 0.5 / 1000` (CRITICAL) and `< PackVoltage * 1.0 / 1000` (WARNING) replaces unvalidated magic numbers (`100 / 250 kΩ`) with an industry standard.
12. **Simplify the master score & fix freshness (`051`):** Lead with `headline_severity` and per-subsystem status pills rather than the arbitrary weighted `overall_risk_score`, and report freshness from `vehicle_last_seen` alongside per-subsystem staleness (instead of midnight-truncated daily buckets showing `22.5 h` age during live streaming).
13. **Make `vehicle_state_1h` incremental (`046`):** Convert from full-history hourly rebuild (`16.3 s` now) to an incremental table refreshed from the last watermark (matching `trips_mat` in `027`), and remove obsolete `pcs_health_1d` / `pcs_health_1w` from `predictive_matview_list()`.
14. **Sync docs & dashboards:** Rewrite `PREDICTIVE_MAINTENANCE_RATIONALE.md` and `PREDICTIVE_MAINTENANCE_IMPLEMENTATION.md` to reflect the current `045`–`058` stack cleanly (removing historical contradictions), fix `017`'s `ct_tonneau_daily_1d.stuck_hours`, and update all 16 dashboard vehicle headers from `detect_vehicle_from_vin()` to `vehicle_metadata`.

---

## Resolution Log (Implemented in Migration `059`, Go Packages & Dashboards)

| Issue | Disposition | Where Implemented |
|---|---|---|
| **BUG-1** (`LateralAcceleration` m/s² vs g + looseness proxy) | **Fixed units + Descoped looseness scoring** — straight filter corrected to `0.50 m/s²`, dashboard labels fixed to `m/s²`, looseness proxy descoped (measures road curvature, not bushings); Suspension scored purely from chassis alerts. | `deploy/sql/059_pm_audit_fixes.sql`, `05_powertrain.json`, `10_suspension.json` |
| **BUG-2** (`LifetimeEnergyUsedDrive` Semi-only / `LifetimeEnergyGainedRegen` absent + `GREATEST(NULL, 0)`) | **Fixed + Descoped scoring** — `regen_brake_diagnostics` falls back to `LifetimeEnergyUsed` with `NULL`-safe deltas; `brake_wear_estimate` reports `NULL` / `'No regen energy counter'`; `regen_brake` descoped from health scoring. | `deploy/sql/059_pm_audit_fixes.sql` |
| **BUG-3** (Suffixed alert codes + missing ECU prefixes) | **Fixed** — added `alert_base_code()`, updated `parsed_alerts` & `suspension_alerts` to match base codes and cover `RCM2_*`, `APP_*`, `VC*`, `EPB*`, `ESP_*`, `TAS_*`. | `deploy/sql/059_pm_audit_fixes.sql`, `12_alerts.json` |
| **BUG-4** (Heat pump `MAX(Gear)` & structural starvation) | **Descoped** — only 31 true parked HVAC hours existed in 7 months; `heat_pump_diagnostics` / `heat_pump_status` return no rows (columns kept for compatibility), `heat_pump_cop_1d` removed from refresh list, `battery_rest_capacity` migrated to `vehicle_state_1h`. | `deploy/sql/059_pm_audit_fixes.sql` |
| **BUG-5** (Un-gated `trend_pct` leaking into `subsystem_risk_score`) | **Fixed** — all trend columns gated on minimum sample counts and non-battery trend modifiers removed from `predictive_health_summary_live` / `_score_1d_live`. | `deploy/sql/059_pm_audit_fixes.sql` |
| **BUG-6** (`route_efficiency` U-curve false positive & per-route collinearity) | **Fixed** — replaced linear `temp` with piecewise `heat_deg` + `cool_deg` (pooled) and `temp_dev` (per-route), added `MaxDriftCIWidth = 200 %/yr` guard and `< 330 d` seasonal caveat, added `TestUCurveNoSeasonalFalsePositive`. | `tools/notify/routeeff/routeeff.go`, `routeeff_test.go`, `routeeff_job.go` |
| **BUG-7** (`pm_status_dictionary` key mismatches & 12V CRITICAL contradiction) | **Fixed** — registered exact view status keys; `LOW_VOLTAGE_BATTERY_DEGRADATION_LIKELY` capped at `base_score = 60` (WARNING). | `deploy/sql/059_pm_audit_fixes.sql` |
| **BUG-8** (12V `sleep_hours` selection bias & Sentry/HVAC contamination) | **Fixed** — `low_voltage_wakeups_1d` drives off `vehicle_state_1h` (all clean parked hours, excluding Sentry & HVAC); absolute floor raised to `>= 4.0` cycling hrs/day. | `deploy/sql/059_pm_audit_fixes.sql` |
| **BUG-9** (Drivetrain stator 120 °C heating collision, seasonal drift, driver torque) | **Fixed + Descoped torque** — `drivetrain_highway_1d` excludes charging hours and computes `Temp - OutsideTemp`; stator ceiling raised to `145 °C`; driver-chosen peak torque drops descoped from failure flags. | `deploy/sql/059_pm_audit_fixes.sql` |
| **BUG-10** (CAN sentinels `-3276.8` & contactor-open `PackVoltage`) | **Fixed** — `dual_motor_highway_1d` filters `axle_speed_* > 0`; `isolation_resistance_diagnostics` filters `PackVoltage > 200 V`. | `deploy/sql/059_pm_audit_fixes.sql` |
| **BUG-11** (Overlapping rolling windows) | **Fixed** — switched `suspension_diagnostics`, `drivetrain_diagnostics`, `regen_brake_diagnostics`, `dual_motor_diagnostics` to non-overlapping prior baseline windows (`w30base` / `w90base`). | `deploy/sql/059_pm_audit_fixes.sql` |
| **BUG-12** (`telemetry_age_h = 22.5 h` during live streaming) | **Fixed** — `evidence_last_ts` now includes `alerts_last_ts` (live telemetry reporting). | `deploy/sql/059_pm_audit_fixes.sql` |
| **BUG-13** (`vehicle_state_1h` 16.3 s refresh & obsolete matviews) | **Fixed** — rewritten as single-pass window carry-forward; `pcs_health_1d/1w` and `heat_pump_cop_1d` removed from `predictive_matview_list()`. | `deploy/sql/059_pm_audit_fixes.sql` |
| **BUG-14** (`ct_tonneau` stuck hours, dashboard banners, stale docs) | **Fixed** — `ct_tonneau_daily_1d` requires `2 < open_pct < 98`; all 16 dashboards switched to `vehicle_metadata`; `PREDICTIVE_MAINTENANCE_RATIONALE.md`, `PREDICTIVE_MAINTENANCE_IMPLEMENTATION.md`, `deploy/README.md` updated. | `deploy/sql/059_pm_audit_fixes.sql`, all dashboards, docs |
| **Packfade v2** (`30 s V×I` aliasing → `DCChargingEnergyIn / ΔSOC`) | **Upgraded** — added `packfade_charge_segments` view and `ChargeSessionOptions()` (`all` + `no_hvac` variants), ~1 % scatter vs ~15–35 %. | `deploy/sql/059_pm_audit_fixes.sql`, `tools/notify/packfade/`, `packfade_job.go`, `09_battery_health.json` |
| **HV Isolation** (FMVSS 305 / ISO 6469-3) | **Upgraded** — scaled to `500 Ω/V` critical / `1000 Ω/V` warning against daily `PackVoltage`. | `deploy/sql/059_pm_audit_fixes.sql`, `14_predictive_health.json` |

## Verification on a Copy of Production Data (2026-12-05)

`059` was applied with the migration runner to a throwaway TimescaleDB restored from the
2026-12-05 production backup (1.88 M telemetry rows, at `058`), before going to production:

- Applied in about 7 s; a second run of `059` on top of itself also passes (idempotent).
- The rewritten `vehicle_state_1h` gives the same `known` / `parked` / `charging` /
  `at_rest` / `gear_start` / `speed_start` as the `046` definition on all 5,070 vehicle-hours.
- `refresh_predictive_matviews_job()`: 13/13 matviews refreshed, no errors; all 276
  dashboard queries plan as `grafana_ro` (`tools/explain_panels.py`).
- Outputs changed as intended: suspension data runs to 2026-11-23 (previously stuck at
  2026-08-03); `telemetry_age_h` 31.4 → 15.6 h on the same snapshot; the 205 alerts
  previously in `Other` now sit in Autopilot (132), Restraint (66), Vehicle Controller (6) and
  Brakes / Stability (1); `brake_wear_estimate` reads "No regen energy counter"; headline
  stays NORMAL.
- `packfade_charge_segments`: 81 sessions, 60 with ≥ 15 % SOC gained. `DCChargingEnergyIn`
  also counts on AC sessions (it is the battery-side counter), and apparent capacity sits at
  50.4–52.1 kWh. Packfade v2 dry run: `all` 2.0 %/yr [0.4, 3.5] (falling, under a year of
  data so seasonal effects are still possible); `no_hvac` 2.3 %/yr [−0.5, 4.2] (not
  distinguishable from no fade).
- Route efficiency v2 dry run: pooled drift 15.5 %/yr [−5.9, 45.9], not distinguishable from
  no drift (the `058` false positive of +33.2 %/yr is gone).
