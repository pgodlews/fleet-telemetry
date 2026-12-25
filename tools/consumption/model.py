"""Per-vehicle, expanding-window trip energy models. All distances in km."""
from collections import defaultdict
from datetime import timedelta
import math
from pathlib import Path

import numpy as np


def square(east, north):
    """British National Grid 10 km square."""
    if not (0 <= east < 700000 and 0 <= north < 1300000):
        return None
    letters = "ABCDEFGHJKLMNOPQRSTUVWXYZ"
    x, y = int(east // 100000), int(north // 100000)
    return (letters[(19-y)//5*5+(x+10)//5] + letters[(19-y)%5*5+x%5]
            + str(int(east//10000)%10) + str(int(north//10000)%10))


class Heights:
    """Only read explicitly mounted local packs. Never send locations to a service."""

    def __init__(self, path=None):
        self.path = Path(path) if path else None
        self.cache = {}
        self.transform = None
        if path:
            try:
                import neve
                from pyproj import Transformer
                self.open_pack = neve.open_pack
                self.transform = Transformer.from_crs(4326, 27700, always_xy=True).transform
            except (ImportError, RuntimeError):
                print("Terrain libraries unavailable. Using baseline.")

    def sample(self, points):
        if not self.path or not self.transform:
            return [None] * len(points)
        batches = defaultdict(list)
        for p in set(points).difference(self.cache):
            if None in p:
                continue
            x, y = self.transform(*p)
            key = square(x, y)
            if key:
                batches[key].append((p, x, y))
        for key, batch in batches.items():
            file = self.path / (key + ".nvpk")
            if not file.is_file():
                continue
            pts, x, y = zip(*batch)
            try:
                z = self.open_pack(str(file)).geo.sample(list(x), list(y)).values
                for p, h in zip(pts, z, strict=True):
                    if math.isfinite(h) and -100 < h < 1500:
                        self.cache[p] = float(h)
            except Exception as exc:
                # A damaged pack must not stop other squares or the baseline.
                print("Terrain read failed:", type(exc).__name__)
        return [self.cache.get(p) for p in points]

    def enrich(self, rows):
        pts = [(r[k+"_lon"], r[k+"_lat"]) for r in rows for k in ("start", "end")]
        heights = iter(self.sample(pts))
        for r in rows:
            a, b = next(heights), next(heights)
            r["start_m"], r["end_m"] = a, b
            r["delta_m"] = b-a if a is not None and b is not None else None
            r["terrain_status"] = ("off" if not self.path else
                                   "missing" if r["delta_m"] is None else "covered")


def features(row, terrain):
    km = row["km"]
    t = row["outside_c"]
    cold, hot = max(17-t, 0), max(t-17, 0)
    rest = row["rest_h"]
    x = [1, 1/km, cold, hot, cold/km, hot/km, min(8, rest if rest is not None else 8)/km]
    if terrain:
        x.append(row["delta_m"]/km)
    return np.array(x)


def fit(rows, terrain):
    if terrain:
        rows = [r for r in rows if r["delta_m"] is not None]
    if len(rows) < 30 or len({r["started"].date() for r in rows}) < 8:
        return None
    x = np.stack([features(r, terrain) for r in rows])
    if terrain and np.std(x[:, -1]) < 0.5:
        return None
    y = np.array([1000*r["actual_kwh"]/r["km"] for r in rows])
    # Huber IRLS, 50 Wh/km transition. Light ridge regularisation keeps
    # temperature terms stable when a season is absent from the sample.
    b = np.zeros(x.shape[1])
    ridge = np.eye(len(b))*0.1
    ridge[0, 0] = 0
    for _ in range(40):
        weights = 50/np.maximum(np.abs(y-x@b), 50)
        xtw = x.T*weights
        new = np.linalg.solve(np.einsum("ij,jk->ik", xtw, x)+ridge,
                              np.einsum("ij,j->i", xtw, y))
        if np.max(np.abs(new-b)) < 1e-6:
            break
        b = new
    if not np.isfinite(b).all() or (terrain and not 0 < b[-1] < 30):
        return None
    return b


class Models:
    def __init__(self, history):
        self.history = history
        self.fits = {}

    def predict(self, row):
        # Exclude the whole test month. Last month's trips must also have
        # finished, including the late-SOC window and trip finalisation delay.
        cutoff = row["started"].replace(day=1, hour=0, minute=0, second=0, microsecond=0)
        key = (row["vin"], cutoff)
        if key not in self.fits:
            train = [r for r in self.history if r["vin"] == row["vin"] and r["started"] < r["ended"]
                     and r["ended"]+timedelta(minutes=12) < cutoff and not r["reject_reason"]]
            self.fits[key] = (len(train), fit(train, False), fit(train, True))
        n, base, terrain = self.fits[key]
        row.update(train_n=n, baseline_kwh=None, terrain_kwh=None)
        if base is None or row.get("reject_reason"):
            return
        for name, coef, use_height in (("baseline_kwh", base, False), ("terrain_kwh", terrain, True)):
            if coef is None or (use_height and row["delta_m"] is None):
                continue
            row[name] = float(features(row, use_height)@coef * row["km"]/1000)
