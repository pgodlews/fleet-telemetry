"""Synthetic tests. No database or elevation data required."""
from datetime import datetime, timedelta, timezone
import sys
import unittest

from model import Heights, Models, square
from worker import snapshot


class ConsumptionTests(unittest.TestCase):
    def setUp(self):
        self.start = datetime(2025, 1, 1, tzinfo=timezone.utc)
        self.rows = []
        for i in range(80):
            t = self.start + timedelta(hours=i*6)
            km, dh = 2+i%4, (i%7-3)*20
            self.rows.append(dict(vin="test", started=t, ended=t+timedelta(minutes=5),
                                  km=km, outside_c=17, rest_h=4, delta_m=dh,
                                  actual_kwh=0.16*km + 0.005*dh, reject_reason=None))
        self.target = dict(self.rows[0], started=self.start+timedelta(days=40), ended=self.start+timedelta(days=40, minutes=5))

    def test_time_and_vehicle_isolation(self):
        rows = self.rows + [dict(r, actual_kwh=1000, vin="other") for r in self.rows]
        rows.extend([dict(self.target, actual_kwh=1000), dict(rows[0], reject_reason="stale")])
        m = Models(rows)
        m.predict(self.target)
        self.assertEqual(self.target["train_n"], 80)
        self.assertAlmostEqual(self.target["terrain_kwh"], self.target["actual_kwh"], places=2)
        m.predict(rows[0])
        self.assertIsNone(rows[0]["baseline_kwh"])

    def test_baseline_without_coverage(self):
        r = dict(self.target, start_lon=0, start_lat=0, end_lon=0, end_lat=0)
        Heights().enrich([r])
        self.assertEqual(r["terrain_status"], "off")
        self.assertIsNone(r["delta_m"])
        Models(self.rows).predict(r)
        self.assertIsNone(r["terrain_kwh"])
        self.assertIsNotNone(r["baseline_kwh"])

    def test_signed_gradient(self):
        m = Models(self.rows)
        up, down = dict(self.target, delta_m=40), dict(self.target, delta_m=-40)
        m.predict(up)
        m.predict(down)
        self.assertEqual(up["baseline_kwh"], down["baseline_kwh"])
        self.assertAlmostEqual(up["terrain_kwh"]-down["terrain_kwh"], 0.4, places=2)
        self.assertEqual(square(530500, 180500), "TQ38")
        self.assertIsNone(square(-1, 0))

    def test_snapshot_rejects_stale_or_future_navigation(self):
        events = {k: {"ts": self.start, "num_value": v} for k, v in
                  dict(Soc=50, EnergyRemaining=25, OutsideTemp=10, MilesToArrival=10).items()}
        m = Models([])
        r = snapshot("test", self.start, events, m)
        self.assertAlmostEqual(r["planned_km"], 16.09344)
        self.assertIsNone(r["tesla_soc"])
        self.assertEqual(r["capacity_kwh"], 50)
        for seconds in (-1, 91):
            events["MilesToArrival"]["ts"] = self.start + timedelta(seconds=seconds)
            self.assertIsNone(snapshot("test", self.start, events, m))


if __name__ == "__main__":
    unittest.main()
