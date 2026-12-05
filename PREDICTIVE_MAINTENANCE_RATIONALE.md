# Predictive Telemetry Architecture — Rationale & Design Decisions

This document explains the **why** behind each active predictive maintenance feature in the Tesla Fleet Telemetry project — and equally important, **what was descoped and why** after auditing every check against 7 months (`1.85M` rows) of live Model 3 telemetry (`2026-05` to `2026-12`).

All core diagnostic logic runs in SQL on TimescaleDB (hypertables, Continuous Aggregates, materialized views, and views); two experimental statistical trend estimators (`packfade` and `route_efficiency`) run daily in `tools/notify` using Huber-WLS and date-clustered bootstrapping and are kept **out** of the predictive health score.

---

## Design Principles

1. **Deterministic & direct signals first:** Factory alerts (`vehicle_alerts`), HV isolation resistance (`IsolationResistance`), AC charging current vs requested current (`ChargeAmps` vs `ChargeCurrentRequest`), and weekly full-charge capacity (`EnergyRemaining` at `SOC ≥ 99%`).
2. **Honest evidence & applicability (`051`):** Missing or stale evidence scores `NULL` ("no data"), never `5` ("healthy"). One critical subsystem or active critical alert drives `headline_severity` to `CRITICAL` regardless of weighted averages.
3. **Descope proxies that fail on real data:** A telemetry heuristic that is structurally starved, confounded by driver behavior or weather, or built on fields no passenger Tesla emits is worse than no check at all — it creates false alarms or false confidence.
4. **Calendar maintenance lives alongside telemetry:** Cabin filters, brake fluid checks, and tyre rotations are tracked explicitly via `service_intervals` / `service_completions` (`032`/`037`), with unknown history reported honestly as `HISTORY_UNKNOWN`.

---

## Active Predictive Subsystems

### 1. High-Voltage Battery Health (`009` / `028` / `049` / `053` / `054`)
- **Primary capacity signal:** Weekly full-charge peak `EnergyRemaining` / `RatedRange` / `IdealBatteryRange` at `SOC ≥ 99%` (`battery_full_charge_weekly`). Comparing the median of the first `k = least(3, floor(n/2))` weeks to the last `k` weeks avoids the BMS low-SOC inflation artifact and non-overlapping window bias (~0.3% scatter on LFP prod data: `51.28 → 50.94 kWh`).
- **Brick voltage spread (`046` / `053` / `054`):** Same-timestamp `BrickVoltageMax - BrickVoltageMin` pairs. Chemistry is decoded from VIN position 7 (`F = LFP`, `E = NCA/NMC`). Because LFP cells naturally spread near top of charge, LFP samples are gated below 90% SOC and excluded from brick-spread score penalties; non-LFP packs still score spread > 0.3 V / 0.5 V.
- **Direct BMS alerts:** `BMS_*` codes only (`BMS_f*` = CRITICAL, `BMS_u*` = URGENT).

### 2. Power Conversion System — AC Charging (`047`)
- **Problem:** Onboard AC charger derating, supply/EVSE drops, or connector overheating cause delivered current (`ChargeAmps`) to fall well below what the car requested.
- **Rationale:** Compares each `ChargeAmps` sample against `LEAST(ChargeCurrentRequest, ChargeCurrentRequestMax)` in force at that moment — only after 5 min of ramp-up, with a stable target for 5 min, and at `SOC < ChargeLimitSoc - 3%` (excluding intentional end-of-charge taper). Flags a session only when shortfall ≥ 6 A and ≥ 25% of target persists for ≥ 3 samples, ≥ 25% of eligible samples, and ≥ 10 min.

### 3. HV Isolation Resistance (`050` / `059`)
- **Problem:** Coolant leaks, moisture ingress, or HV harness insulation wear reduce isolation resistance between the HV bus and chassis before an overt BMS isolation fault trips.
- **Rationale:** `IsolationResistance` is reported in kΩ (healthy pack median ~5,070 kΩ). Thresholds follow **FMVSS 305 / ISO 6469-3** (**500 Ω/V** minimum): scaled daily against `PackVoltage` (`< max(100, 0.5 × V)` kΩ = `ISOLATION_RESISTANCE_LOW`, i.e. ~200 kΩ at 400 V / ~400 kΩ at 800 V; `< 1000 Ω/V` = `WARNING`).

### 4. Vehicle Alert Parser & Recurrence (`012` / `034` / `048` / `053` / `055` / `059`)
- **Rationale:** Real Tesla alerts arrive with descriptive suffixes (e.g., `UI_a111_DashcamUsbDriveNotSuperSpeed`, `RCM2_a254_ens2Sht2Gnd`, `APP_w207_autosteerUnavailable`). `alert_base_code()` (`059`) strips suffixes so severity overrides (`UI_a006`, `BMS_f064`, `PCS_f001`, `DI_f001`), TSB descriptions, per-instance acknowledgements (`048`), and per-vehicle installation ignores (`055`, e.g. `UI_a111` on TeslaUSB) work reliably across all ECUs (`BMS`, `DI`, `PCS`, `UI`, `CH`/`TAS`, `CC`, `CP`, `TP`, `APP`/`AT`, `RCM2`, `VC*`, `EPB`/`ESP`).

### 5. Drivetrain Thermal Monitoring (`011` / `059`)
- **Rationale:** Tracks daily highway maximum inverter, heatsink, and stator temperatures **excluding charging hours** (so intentional 115–120 °C stator battery heating during Supercharging/preconditioning does not trigger false faults) and compares 7-day **temperature rise above ambient** (`Temp - OutsideTemp`) against a non-overlapping prior 90-day baseline (`w90base`) with a minimum rise floor (10 °C inverter/heatsink, 15 °C stator) plus conservative absolute ceilings (95 °C inverter/heatsink, 145 °C stator).
- **Dual Motor (`016` / `059`) & Cybertruck (`017` / `059`):** Model-gated checks comparing front-vs-rear inverter temperatures and non-sentinel (`> 0`) highway axle speeds on AWD/Performance/Tri-Motor vehicles, plus Cybertruck tonneau mid-travel stuck detection (`2 < open_pct < 98`) and V2L thermal stress.

### 6. Low-Voltage (12V) Parked Wakeup Advisory (`008` / `031` / `046` / `059`)
- **Rationale:** Tesla Fleet Telemetry does not stream 12V battery voltage. A failing 12V battery forces the DC-DC converter (`DCDCEnable`) to cycle repeatedly while parked.
- **Guardrails (`059`):** `low_voltage_wakeups_1d` drives off `vehicle_state_1h` so `sleep_hours` counts **all** clean parked hours (including silent sleep hours where no telemetry arrives) and excludes Sentry Mode and HVAC-on hours. Flags require ≥ 4.0 cycling hours/day AND > 2× a non-overlapping prior 30-day baseline (`n_7d ≥ 5, n_base ≥ 14`). Capped at `base_score = 60` (**WARNING advisory**, never `CRITICAL`) because DC-DC cycling is an activity proxy, not a battery capacity test.

### 7. Suspension & Chassis Alerts (`010` / `045` / `059`)
- **Rationale:** Scored strictly from factory chassis/alignment alerts (`UI_a006*`, `CH_*`, `TAS_*`). Highway `LateralAcceleration` statistics (fixed to `m/s²`, straight threshold `0.50 m/s² ≈ 0.05 g`) remain on Dashboard 10 as informational road-dynamics context only.

### 8. Calendar Service Intervals & Brake Pad Record (`032` / `037` / `056`)
- **Rationale:** Tracks cabin air filter (24 mo), tyre rotation (6,250 mi), and brake fluid health check (48 mo) with explicit `HISTORY_UNKNOWN` when unrecorded. Brake pads are record-only (`INFO`, no wear percentage or risk score) because telemetry has no pad-thickness sensor and regen-heavy EVs routinely exceed 100k mi on original pads.

### 9. Unified Master Health Summary (`051` / `059`)
- `headline_severity` is the worst of the weighted band, any single active subsystem's band, and any active critical alert.
- Active subsystem weights (renormalized over non-NULL applicable subsystems):

| Subsystem | Weight | Status |
|-----------|--------|--------|
| Battery | 28 % | Active (full-charge capacity + BMS alerts; non-LFP brick spread) |
| Alerts | 20 % | Active (unignored, unacknowledged active alerts across all ECUs) |
| Drivetrain | 16 % | Active (ambient-normalized highway thermal rise + ceilings) |
| PCS (AC Charging) | 10 % | Active (requested-vs-actual current shortfall) |
| 12V / Low Voltage | 10 % | Active (WARNING-capped advisory, excludes Sentry/HVAC) |
| Suspension | 6 % | Active (factory chassis alerts `UI_a006*`/`CH_*`/`TAS_*` only) |
| Dual Motor | 5 % | Active on Dual/Perf/Tri-Motor only |
| Cybertruck | 5 % | Active on Cybertruck (`CT`) only |
| Heat Pump | 0 % | **Descoped (`059`)** — see below |
| Regen / Brake | 0 % | **Descoped (`059`)** — see below |

---

## Experimental Statistical Estimators (Outside Health Score)

### A. Packfade v2 — Charge-Session Capacity Fade (`057` / `059`, `tools/notify/packfade`)
- **Observable:** `DCChargingEnergyIn / ΔSOC` per charge session (`packfade_charge_segments`, `ΔSOC ≥ 15%`), using the sum of positive counter increments so paused/resumed sessions on one plug-in stay accurate.
- **Why charge sessions replaced 30 s drive `V × I`:** On 7 months of production data, onboard-integrated `DCChargingEnergyIn / ΔSOC` has **~1% scatter** (`51.02 ± 0.52 kWh` across 59 sessions, matching `battery_full_charge_weekly` with zero bias) and works for NMC/NCA packs that rarely charge to 100%, whereas 30 s drive `V × I` suffered severe Nyquist aliasing (~15–35% scatter, 94% rejection rate, `[-59%, +72%]/yr` CI).
- **Model:** Log-linear Huber-WLS (`ln C = b0 - bt·t + γ·temp`, `k = 1.345`, MAD scale) with 500-sample date-clustered bootstrap (`all` and `no_hvac` variants).

### B. Route Efficiency v2 — Frequent-Route Drift Monitor (`058` / `059`, `tools/notify/routeeff`)
- **Purpose:** Detect vehicle-side efficiency drift (tyre pressure loss, alignment, dragging brake, added load) on automatically clustered repeated commutes.
- **Model (`routeeff-v2`):** Because short-trip Wh/km follows a sharp **V/U-curve** across temperature (heating below ~17 °C, A/C cooling above ~17 °C — observed on prod: May `205`, Jul `303`, Sep `198`, Nov `274 Wh/km`), linear `outside_temp_c` was replaced with piecewise heating/cooling degree terms (`heat_deg = max(0, 17 - T)` and `cool_deg = max(0, T - 17)` pooled; `temp_dev = |T - 17|` per route). Fits with unstable bootstrap intervals (`> 200 %/yr` width) are rejected as `INSUFFICIENT_DATA`, and spans `< 330` days carry an explicit seasonal-confounding caveat.

---

## Descoped Features & Why

Every item below was intentionally removed or demoted from risk scoring after auditing against Fleet Telemetry schemas and live production data:

| Descoped Feature | Migration | Why It Does Not Make Sense as Built | Replacement / Fallback |
|---|---|---|---|
| **Generic Z-score/MAD anomaly CAGG layer (`005`)** | `039` | No consumer read it, refresh policies failed repeatedly, and unconditioned per-field Z-scores flag normal weather/route changes. | Subsystem-specific checks + alerts. |
| **Air suspension (`015`) & `SteeringAngle` alignment check (`010`)** | `045` | `AirSuspensionHeight*`, `AirSuspensionCompressorState`, `AirSuspensionMode`, and `SteeringAngle` are not in `vehicle_data.proto` or sent by any Tesla via Fleet Telemetry. | None (fields do not exist). |
| **PCS 16 A / 32 A deficit vs `ChargeCurrentRequestMax` (`006`)** | `047` / `059` | `ChargeCurrentRequestMax` is EVSE supply limit, not the car's set point; lowering amps or end-of-charge taper looked like a blown charger module. `pcs_health_1d/1w` dropped from refresh list. | `pcs_charge_current` / `pcs_charge_sessions` comparing against `LEAST(ChargeCurrentRequest, ChargeCurrentRequestMax)` under stable conditions. |
| **Linear brake-pad wear model (`50,000 mi × (1 − regen_ratio)`)** | `056` | No telemetry signal measures pad thickness; regen-heavy EVs routinely exceed 100k mi on original pads; `LifetimeEnergyGainedRegen` is absent on passenger cars. | Record-only `INFO` row (`brake_pads_baseline`, `brake_pads`, `brake_inspection` completions). |
| **Heat-pump parked hourly COP proxy (`007`)** | `059` | Once non-rest hours contaminated by `MAX(Gear)` were removed via `vehicle_state_1h`, only **31 qualifying hours existed in 7 months** (~1 hr/week) — structurally starved on real usage patterns, mixing heating, cooling, warmup transients, and battery preheating. No dashboard queried it, while un-gated `trend_pct` leaked false CAUTION/WARNING spikes (`41`, `68`). | Factory HVAC alerts (`CC_f*`, `CC_u*`, `CC_a*`) in `parsed_alerts`. |
| **Suspension looseness via 1-min `LateralAcceleration` stddev (`010`/`045`)** | `059` | Even after fixing the `m/s²` vs `g` unit bug, 1-minute highway lateral acceleration variance measures **road curvature and route choice**, not worn control-arm bushings. | Factory chassis alerts (`UI_a006*`, `CH_*`, `TAS_*`); corrected `m/s²` stats kept informational on Dashboard 10. |
| **Regen/Brake risk scoring & Semi-only counters (`013`) + driver-demand peak torque (`011`/`013`/`016`)** | `059` | `LifetimeEnergyUsedDrive` is `// Semi-truck only` in `vehicle_data.proto` and `LifetimeEnergyGainedRegen` has 0 rows in prod (causing `efficiency_wh_mi = 0.0` via `GREATEST(NULL, 0)`). Observed `peak_regen_torque` / `peak_accel_torque` measure driver pedal style and cold/high-SOC BMS limits, not motor wear. | Daily efficiency on Dashboard 13 rewired to `LifetimeEnergyUsed`; weather-adjusted efficiency drift handled by `route_efficiency` (`058`). |
| **30-second `V × I` drive integration in `packfade` (`057`)** | `059` | Driving power swings wildly on 1–3 s timescales, causing severe Nyquist aliasing at 30 s polling (~15–35% scatter, 94% drive rejection rate, `[-59%, +72%]/yr` CI). | `packfade_charge_segments` using onboard-integrated `DCChargingEnergyIn / ΔSOC` (~1% scatter, 0 bias). |
