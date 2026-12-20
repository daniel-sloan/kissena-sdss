#!/usr/bin/env python3
"""
Kissena Resilient Acquisitions SDSS: Flask middleware (Tier 3).

Serves the Leaflet/Bootstrap dashboard (../docs/, also published on GitHub Pages) and three JSON endpoints:
  GET  /api/v1/scenarios          options, stakeholders, metrics, default weights
  POST /api/v1/evaluate_scenario  metric values, card scores, preferred scenarios
  GET  /api/v1/scenario_map       GeoJSON lots for one scenario (EPSG:4326)
  GET  /api/v1/context_layers     GeoJSON DEP flood polygons + program area for a storm
                                  (static per storm, so fetched once and cached by the browser)

Scores follow sdss.v_candidate_evaluations: each metric scaled 0-1 within the
storm's 20 scenarios using sdss.v_metric_range (respecting direction), combined
within a card by its weights, then rescaled so the card's best scenario is 100.
Custom weights for one card change only that card; stakeholders are never
combined. Metric values are precomputed in PostGIS, so they are read once at
startup and scoring runs in memory.

Run (from ~/kissena_final/app):  python3 app.py   ->  http://localhost:5000
Database: KISSENA_DSN, default the read-only role from sql/08_reader_role.sql
("host=127.0.0.1 dbname=kissena_sdss user=kissena_reader"; password from ~/.pgpass).
"""
import os
from functools import lru_cache

import psycopg2
import psycopg2.extras
from flask import Flask, jsonify, request, send_from_directory

DSN = os.environ.get("KISSENA_DSN", "host=127.0.0.1 dbname=kissena_sdss user=kissena_reader")
WEIGHT_TOL = 0.001          # weights must sum to 1.000 within a card
TIE_TOL = 1e-9              # scores within this of the best are tied
FLOOR_M = 0.1016            # 4 in: floor of the 40% depth-change rule
GROSS_METRICS = ("hh_reduced_risk", "renters_reduced_risk")   # volume gross is seed noise: net only
# Presentation only: card order (agencies, then residents) and full agency names
CARD_ORDER = ["mocej", "dep", "hpd", "homeowners", "renters", "remaining"]
FULL_NAMES = {"mocej": "NYC Mayor's Office of Climate and Environmental Justice",
              "dep": "NYC Department of Environmental Protection",
              "hpd": "NYC Department of Housing Preservation and Development"}

DOCS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "docs")   # dashboard (also served by GitHub Pages)
app = Flask(__name__, static_folder=DOCS, static_url_path="")


def query(sql, params=None):
    with psycopg2.connect(DSN) as conn, conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
        cur.execute(sql, params)
        return cur.fetchall()


# ---------------------------------------------------------------------------
# Cached model data (read once; the offline pipeline fixes all values)
# ---------------------------------------------------------------------------
@lru_cache(maxsize=1)
def model():
    m = {}
    m["offers"] = query("SELECT offer_id, premium::float, label FROM sdss.offer_tier ORDER BY offer_id")
    m["lands"] = query("SELECT land_id, replace_share::float, label FROM sdss.land_tier ORDER BY land_id")
    m["storms"] = query("SELECT storm_id, name, mm_per_hr::float FROM sdss.storm ORDER BY storm_id")
    m["metrics"] = {r["metric_id"]: r for r in query(
        "SELECT metric_id, metric_name, unit_label, definition FROM sdss.metric ORDER BY metric_id")}
    m["stakeholders"] = sorted(query(
        "SELECT profile_id, profile_name, description FROM sdss.stakeholder_profiles"),
        key=lambda r: CARD_ORDER.index(r["profile_id"]) if r["profile_id"] in CARD_ORDER else len(CARD_ORDER))
    weights = query("""SELECT profile_id, metric_id, direction, tier, default_weight::float
                       FROM sdss.stakeholder_weights ORDER BY profile_id, tier, metric_id""")
    m["cards"] = {}
    for w in weights:
        m["cards"].setdefault(w["profile_id"], []).append(w)
    m["scenarios"] = {(r["offer_id"], r["land_id"], r["storm_id"]): r["scenario_id"] for r in query(
        "SELECT scenario_id, offer_id, land_id, storm_id FROM sdss.scenario")}
    m["scen_key"] = {v: k for k, v in m["scenarios"].items()}
    m["values"] = {}
    for r in query("""SELECT scenario_id, metric_id, raw_value::float,
                             gross_lower::float, gross_higher::float FROM sdss.scenario_metrics"""):
        m["values"][(r["scenario_id"], r["metric_id"])] = r
    m["range"] = {(r["storm_id"], r["metric_id"]): (r["min_value"], r["max_value"]) for r in query(
        "SELECT storm_id, metric_id, min_value::float, max_value::float FROM sdss.v_metric_range")}
    return m


def card_scores(storm_id, profile_id, weights):
    """0-100 score for every scenario of a storm on one card, as in v_candidate_evaluations."""
    m = model()
    card = m["cards"][profile_id]
    ids = [sid for (o, l, s), sid in m["scenarios"].items() if s == storm_id]
    wlc = {}
    for sid in ids:
        total = 0.0
        for w in card:
            lo, hi = m["range"][(storm_id, w["metric_id"])]
            x = m["values"][(sid, w["metric_id"])]["raw_value"]
            if hi == lo:
                v = 0.0
            elif w["direction"] == 1:
                v = (x - lo) / (hi - lo)
            else:
                v = (hi - x) / (hi - lo)
            total += weights[w["metric_id"]] * v
        wlc[sid] = total
    lo, hi = min(wlc.values()), max(wlc.values())
    return {sid: (100.0 if hi == lo else 100.0 * (v - lo) / (hi - lo)) for sid, v in wlc.items()}


class BadRequest(ValueError):
    pass


def parse_int(value, name, allowed):
    try:
        v = int(value)
    except (TypeError, ValueError):
        raise BadRequest(f"{name} must be an integer")
    if v not in allowed:
        raise BadRequest(f"{name} must be one of {sorted(allowed)}")
    return v


def parse_scenario(src):
    m = model()
    offer = parse_int(src.get("offer_id"), "offer_id", {o["offer_id"] for o in m["offers"]})
    land = parse_int(src.get("land_id"), "land_id", {l["land_id"] for l in m["lands"]})
    storm = parse_int(src.get("storm_id"), "storm_id", {s["storm_id"] for s in m["storms"]})
    return offer, land, storm, m["scenarios"][(offer, land, storm)]


def parse_weights(raw):
    """Custom weights: {profile_id: {metric_id: weight}}; each card complete and summing to 1."""
    m = model()
    raw = raw or {}
    if not isinstance(raw, dict):
        raise BadRequest("weights must be an object keyed by stakeholder")
    out = {}
    for pid in raw:
        if pid not in m["cards"]:
            raise BadRequest(f"unknown stakeholder '{pid}'")
    for pid, card in m["cards"].items():
        expected = {w["metric_id"] for w in card}
        if pid in raw:
            given = raw[pid]
            if not isinstance(given, dict) or set(given) != expected:
                raise BadRequest(f"weights for '{pid}' must cover exactly: {sorted(expected)}")
            try:
                vals = {k: float(v) for k, v in given.items()}
            except (TypeError, ValueError):
                raise BadRequest(f"weights for '{pid}' must be numbers")
            if any(v < 0 or v > 1 for v in vals.values()):
                raise BadRequest(f"weights for '{pid}' must be between 0 and 1")
            if abs(sum(vals.values()) - 1.0) > WEIGHT_TOL:
                raise BadRequest(f"weights for '{pid}' sum to {sum(vals.values()):.3f}, not 1.000")
            out[pid] = (vals, True)
        else:
            out[pid] = ({w["metric_id"]: w["default_weight"] for w in card}, False)
    return out


@app.errorhandler(BadRequest)
def bad_request(e):
    return jsonify(error=str(e)), 400


# ---------------------------------------------------------------------------
# Endpoints
# ---------------------------------------------------------------------------
@app.get("/")
def index():
    return send_from_directory(app.static_folder, "index.html")


@app.get("/api/v1/scenarios")
def scenarios():
    m = model()
    return jsonify(
        offers=m["offers"], lands=m["lands"], storms=m["storms"],
        metrics=[{"metric_id": k, "name": v["metric_name"], "unit": v["unit_label"],
                  "definition": v["definition"]} for k, v in m["metrics"].items()],
        stakeholders=[{
            "profile_id": s["profile_id"], "name": s["profile_name"], "description": s["description"],
            "full_name": FULL_NAMES.get(s["profile_id"]),
            "metrics": [{"metric_id": w["metric_id"], "direction": w["direction"], "tier": w["tier"],
                         "default_weight": w["default_weight"]} for w in m["cards"][s["profile_id"]]],
        } for s in m["stakeholders"]],
    )


@app.post("/api/v1/evaluate_scenario")
def evaluate_scenario():
    m = model()
    body = request.get_json(silent=True)
    if not isinstance(body, dict):
        raise BadRequest("send a JSON object with offer_id, land_id, storm_id and optional weights")
    offer, land, storm, sid = parse_scenario(body)
    weights = parse_weights(body.get("weights"))

    metrics = {}
    for mid in m["metrics"]:
        r = m["values"][(sid, mid)]
        item = {"value": r["raw_value"]}
        if mid in GROSS_METRICS:
            item.update(lower=r["gross_lower"], higher=r["gross_higher"])
        metrics[mid] = item

    cards = []
    for s in m["stakeholders"]:
        pid = s["profile_id"]
        w, custom = weights[pid]
        scores = card_scores(storm, pid, w)
        best = max(scores.values())
        preferred = sorted(m["scen_key"][k][:2] for k, v in scores.items() if v >= best - TIE_TOL)
        cards.append({
            "profile_id": pid, "name": s["profile_name"],
            "score": round(scores[sid], 4),
            "weights": w, "custom_weights": custom,
            "preferred": [{"offer_id": o, "land_id": l} for o, l in preferred],
            "is_preferred": scores[sid] >= best - TIE_TOL,
        })
    return jsonify(scenario={"scenario_id": sid, "offer_id": offer, "land_id": land, "storm_id": storm},
                   metrics=metrics, stakeholders=cards)


@lru_cache(maxsize=2)
def context_layers(storm_id):
    """DEP flood polygons for the storm, dissolved by category and clipped to the program area,
    plus the program boundary (simplified 20 ft). Static, so cached."""
    table = {1: "staging.dep_moderate", 2: "staging.dep_extreme"}[storm_id]   # whitelisted, not user text
    dep = query(f"""
        WITH pa AS (SELECT geom FROM sdss.study_area WHERE area_type = 'program')
        SELECT d.flooding_category::int AS category,
               ST_AsGeoJSON(ST_Transform(ST_SimplifyPreserveTopology(
                   ST_Union(ST_Intersection(d.geom, pa.geom)), 20), 4326), 5)::json AS geometry
        FROM {table} d, pa
        WHERE d.flooding_category::int IN (1, 2) AND ST_Intersects(d.geom, pa.geom)
        GROUP BY d.flooding_category::int""")
    program = query("""SELECT ST_AsGeoJSON(ST_Transform(geom, 4326), 5)::json AS geometry
                       FROM sdss.study_area WHERE area_type = 'program'""")
    names = {1: "Nuisance", 2: "Deep and contiguous"}
    return (
        [{"type": "Feature", "geometry": r["geometry"],
          "properties": {"layer": "dep_flood", "category": names[r["category"]]}} for r in dep],
        [{"type": "Feature", "geometry": r["geometry"], "properties": {"layer": "program_area"}}
         for r in program],
    )


@app.get("/api/v1/scenario_map")
def scenario_map():
    offer, land, storm, sid = parse_scenario(request.args)
    lots = query("""
        SELECT p.unit_id, p.status,
               CASE WHEN p.status <> 'remaining' THEN NULL
                    WHEN p.scen_depth_m <= 0.6 * p.base_depth_m THEN 'lower'
                    ELSE 'higher' END AS depth_change,
               ST_AsGeoJSON(ST_Transform(u.geom, 4326), 5)::json AS geometry
        FROM sdss.parcel_scenario p JOIN sdss.spatial_units u USING (unit_id)
        WHERE p.scenario_id = %(sid)s
          AND (p.status <> 'remaining'
               OR (greatest(p.base_depth_m, p.scen_depth_m) >= %(floor)s
                   AND (p.scen_depth_m <= 0.6 * p.base_depth_m OR p.base_depth_m <= 0.6 * p.scen_depth_m)))""",
                 {"sid": sid, "floor": FLOOR_M})
    features = [{
        "type": "Feature", "geometry": r["geometry"],
        "properties": {"layer": "acquired" if r["status"] != "remaining" else "depth_change",
                       "unit_id": r["unit_id"],
                       "end_use": {"acquired_green_blue": "green_blue", "acquired_housing": "housing"}.get(r["status"]),
                       "depth_change": r["depth_change"]},
    } for r in lots]
    return jsonify(type="FeatureCollection", features=features,
                   scenario={"scenario_id": sid, "offer_id": offer, "land_id": land, "storm_id": storm})


@app.get("/api/v1/context_layers")
def context():
    storm = parse_int(request.args.get("storm_id"), "storm_id", {s["storm_id"] for s in model()["storms"]})
    dep, program = context_layers(storm)
    resp = jsonify(type="FeatureCollection", features=dep + program, storm_id=storm)
    resp.cache_control.max_age = 86400
    return resp


if __name__ == "__main__":
    app.run(host="127.0.0.1", port=int(os.environ.get("PORT", 5000)), debug=False)
