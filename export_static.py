#!/usr/bin/env python3
"""
Kissena SDSS: PostGIS -> GitHub Pages static build (Lab 12's dual-mode pattern).

Freezes the API's outputs into docs/data/ so docs/index.html can run with
?mode=static (or on *.github.io) without Flask or PostGIS:
  scenarios.json            GET /api/v1/scenarios
  model.json                metric values and scaling ranges for all 40 scenarios
  context_s{storm}.json     GET /api/v1/context_layers (DEP polygons, program area)
  maps/s{s}_o{o}_l{l}.json  GET /api/v1/scenario_map for every scenario
  parity_expected.json      live API scores (default weights and one custom set per
                            card) for the parity test (docs/index.html?mode=static&parity=1)
Each file is the API's own response, produced through Flask's test client, so live and
static payloads are identical. Connects as the read-only kissena_reader role (app/app.py).
Run from ~/kissena_final:  python3 export_static.py
"""
import json
import os
import sys

BASE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(BASE, "app"))
from app import app, model  # noqa: E402

DATA = os.path.join(BASE, "docs", "data")
os.makedirs(os.path.join(DATA, "maps"), exist_ok=True)
client = app.test_client()


def get(url):
    r = client.get(url)
    assert r.status_code == 200, f"{url}: HTTP {r.status_code} {r.get_data(as_text=True)[:200]}"
    return r.get_json()


def write(rel, obj):
    path = os.path.join(DATA, rel)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(obj, f, separators=(",", ":"))
    return os.path.getsize(path)


sizes = {}
meta = get("/api/v1/scenarios")
sizes["scenarios.json"] = write("scenarios.json", meta)

m = model()
sizes["model.json"] = write("model.json", {
    "scenarios": [[sid, o, l, s] for (o, l, s), sid in sorted(m["scenarios"].items(), key=lambda kv: kv[1])],
    "values": {sid: {mid: [r["raw_value"], r["gross_lower"], r["gross_higher"]]
                     for (s2, mid), r in m["values"].items() if s2 == sid}
               for sid in m["scen_key"]},
    "ranges": {storm: {mid: [lo, hi] for (st, mid), (lo, hi) in m["range"].items() if st == storm}
               for storm in {st for st, _ in m["range"]}},
})

for storm in (s["storm_id"] for s in meta["storms"]):
    sizes[f"context_s{storm}.json"] = write(f"context_s{storm}.json", get(f"/api/v1/context_layers?storm_id={storm}"))

maps_kb = 0
for (o, l, s) in sorted(m["scenarios"]):
    maps_kb += write(f"maps/s{s}_o{o}_l{l}.json", get(f"/api/v1/scenario_map?offer_id={o}&land_id={l}&storm_id={s}"))
sizes["maps/ (40 files)"] = maps_kb


def custom_set():
    """One non-default weight vector per card: weight rises with position (1:2:3...), 4 decimals."""
    out = {}
    for card in meta["stakeholders"]:
        ids = [x["metric_id"] for x in card["metrics"]]
        raw = list(range(1, len(ids) + 1))
        w = [round(r / sum(raw), 4) for r in raw]
        w[-1] = round(1 - sum(w[:-1]), 4)
        out[card["profile_id"]] = dict(zip(ids, w))
    return out


cases = []
for weights in (None, custom_set()):
    for (o, l, s) in sorted(m["scenarios"]):
        body = {"offer_id": o, "land_id": l, "storm_id": s}
        if weights:
            body["weights"] = weights
        r = client.post("/api/v1/evaluate_scenario", json=body).get_json()
        cases.append({"offer_id": o, "land_id": l, "storm_id": s, "weights": weights,
                      "scores": {c["profile_id"]: c["score"] for c in r["stakeholders"]},
                      "preferred": {c["profile_id"]: [[p["offer_id"], p["land_id"]] for p in c["preferred"]]
                                    for c in r["stakeholders"]}})
sizes["parity_expected.json"] = write("parity_expected.json", cases)

print("Exported to docs/data/:")
for k, v in sizes.items():
    print(f"  {k:24s} {v / 1024:8.1f} KB")
print(f"  {'total':24s} {sum(sizes.values()) / 1024:8.1f} KB; parity cases: {len(cases)}")
