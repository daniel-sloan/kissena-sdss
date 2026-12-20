#!/usr/bin/env python3
"""
Tests for the Kissena SDSS API (run from ~/kissena_final/app):  python3 test_api.py
0. The API connects as a role that cannot write.
1. Scores with default weights match sdss.v_candidate_evaluations for all 40
   scenarios x 6 stakeholders, including preferred flags.
2. Custom weights change only their own card.
3. Bad input is rejected with HTTP 400.
4. Timing: evaluate_scenario under 500 ms on localhost (median and max of 50 calls).
5. scenario_map (lots) and context_layers (DEP polygons, program area) return
   valid GeoJSON with the expected layers.
"""
import statistics
import sys
import time

from app import app, model, query

client = app.test_client()
failures = []


def check(cond, msg):
    print(("  ok   " if cond else "  FAIL ") + msg)
    if not cond:
        failures.append(msg)


def evaluate(offer, land, storm, weights=None):
    body = {"offer_id": offer, "land_id": land, "storm_id": storm}
    if weights is not None:
        body["weights"] = weights
    return client.post("/api/v1/evaluate_scenario", json=body)


print("== 0. Database role")
role = query("SELECT current_user AS u, has_table_privilege(current_user, 'sdss.stakeholder_weights', 'UPDATE') AS can_write")[0]
print(f"  connected as {role['u']}")
check(not role["can_write"], "API role cannot write to sdss tables")

print("== 1. Default scores vs v_candidate_evaluations")
view = {(r["scenario_id"], r["profile_id"]): r for r in query(
    "SELECT scenario_id, profile_id, score::float, is_preferred FROM sdss.v_candidate_evaluations")}
m = model()
worst, mismatched_pref = 0.0, 0
for (o, l, s), sid in m["scenarios"].items():
    r = evaluate(o, l, s).get_json()
    for c in r["stakeholders"]:
        v = view[(sid, c["profile_id"])]
        worst = max(worst, abs(c["score"] - v["score"]))
        mismatched_pref += c["is_preferred"] != v["is_preferred"]
check(len(view) == 240, f"view has 240 scenario x stakeholder rows ({len(view)})")
check(worst <= 0.05, f"largest score difference {worst:.3f} (rounding only)")
check(mismatched_pref == 0, f"preferred flags match the view ({mismatched_pref} mismatches)")

print("== 2. Custom weights change only their card")
base = evaluate(4, 1, 1).get_json()
card = next(c for c in base["stakeholders"] if c["profile_id"] == "dep")
custom = {k: (1.0 if i == 0 else 0.0) for i, k in enumerate(card["weights"])}
new = evaluate(4, 1, 1, {"dep": custom}).get_json()
others_same = all(a["score"] == b["score"] for a, b in zip(base["stakeholders"], new["stakeholders"])
                  if a["profile_id"] != "dep")
check(others_same, "other cards unchanged")
check(next(c for c in new["stakeholders"] if c["profile_id"] == "dep")["custom_weights"], "card flagged as custom")

print("== 3. Input validation (expect 400)")
bad = {k: 0.6 for k in card["weights"]}     # sums to 1.2
cases = {
    "weights not summing to 1": evaluate(4, 1, 1, {"dep": bad}),
    "missing metric in a card": evaluate(4, 1, 1, {"dep": {list(card["weights"])[0]: 1.0}}),
    "unknown stakeholder": evaluate(4, 1, 1, {"nobody": {}}),
    "offer out of range": evaluate(9, 1, 1),
    "storm not an integer": evaluate(4, 1, "x"),
    "no JSON body": client.post("/api/v1/evaluate_scenario", data="hello"),
    "map: land out of range": client.get("/api/v1/scenario_map?offer_id=4&land_id=7&storm_id=1"),
}
for name, resp in cases.items():
    check(resp.status_code == 400, f"{name}: {resp.status_code} {resp.get_json().get('error', '')}")

print("== 4. Timing, evaluate_scenario (50 calls each)")
for label, w in (("default weights", None), ("custom DEP weights", {"dep": custom})):
    times = []
    for i in range(50):
        t0 = time.perf_counter()
        resp = evaluate(1 + i % 4, 1 + i % 5, 1 + i % 2, w)
        times.append((time.perf_counter() - t0) * 1000)
        assert resp.status_code == 200
    check(max(times) < 500, f"{label}: median {statistics.median(times):.1f} ms, max {max(times):.1f} ms")

print("== 5. scenario_map and context_layers")


def fetch(url):
    t0 = time.perf_counter()
    resp = client.get(url)
    ms = (time.perf_counter() - t0) * 1000
    gj = resp.get_json()
    layers = {}
    for f in gj["features"]:
        layers[f["properties"]["layer"]] = layers.get(f["properties"]["layer"], 0) + 1
    print(f"  {url}: {ms:.0f} ms, {len(resp.data) / 1024:.0f} KB, layers {layers}")
    return gj, layers, ms


ctx, ctx_layers, _ = fetch("/api/v1/context_layers?storm_id=2")
ctx, ctx_layers, _ = fetch("/api/v1/context_layers?storm_id=2")
gj, layers, ms = fetch("/api/v1/scenario_map?offer_id=4&land_id=1&storm_id=2")
check(ms < 500, f"scenario_map under 500 ms ({ms:.0f} ms)")
acq = sum(1 for f in gj["features"] if f["properties"]["layer"] == "acquired")
expected = query("SELECT count(*) AS n FROM sdss.parcel_config WHERE offer_id = 4 AND land_id = 1")[0]["n"]
check(gj["type"] == "FeatureCollection", "FeatureCollection returned")
check(acq == expected, f"acquired lots match parcel_config ({acq} vs {expected})")
check(ctx_layers.get("program_area") == 1, "program area boundary present")
check(ctx_layers.get("dep_flood", 0) >= 1, "DEP flood polygons present")
check(client.get("/api/v1/context_layers?storm_id=5").status_code == 400, "context_layers rejects a bad storm")
lon, lat = gj["features"][-1]["geometry"]["coordinates"][0][0][0]
check(-74.3 < lon < -73.6 and 40.5 < lat < 41.0, f"coordinates in EPSG:4326 near Queens ({lon:.4f}, {lat:.4f})")

print("\n" + ("ALL TESTS PASSED" if not failures else f"{len(failures)} FAILED"))
sys.exit(1 if failures else 0)
