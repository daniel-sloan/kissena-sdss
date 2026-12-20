/*
 * Kissena SDSS: client-side scoring for static mode (GitHub Pages).
 * Reproduces /api/v1/evaluate_scenario (app/app.py) and sdss.v_candidate_evaluations:
 * each metric scaled 0-1 within the storm's 20 scenarios (sdss.v_metric_range, respecting
 * the stakeholder's direction), combined within the card by its weights, then rescaled so
 * the card's best scenario is 100. Stakeholders are never combined.
 * Works in the browser (window.KissenaScoring) and in Node (module.exports).
 */
(function (root) {
  "use strict";
  const TIE_TOL = 1e-9;
  const GROSS = ["hh_reduced_risk", "renters_reduced_risk"];

  function round4(x) { return Math.round(x * 10000) / 10000; }

  // model: data/model.json; meta: data/scenarios.json
  function scenarioId(model, offer, land, storm) {
    const row = model.scenarios.find(r => r[1] === offer && r[2] === land && r[3] === storm);
    if (!row) throw new Error(`no scenario for offer ${offer}, land ${land}, storm ${storm}`);
    return row[0];
  }

  function cardScores(model, card, storm, weights) {
    const ids = model.scenarios.filter(r => r[3] === storm).map(r => r[0]);
    const wlc = {};
    for (const sid of ids) {
      let total = 0;
      for (const m of card.metrics) {                  // same order as the API's card
        const [lo, hi] = model.ranges[storm][m.metric_id];
        const x = model.values[sid][m.metric_id][0];
        let v;
        if (hi === lo) v = 0;
        else if (m.direction === 1) v = (x - lo) / (hi - lo);
        else v = (hi - x) / (hi - lo);
        total += weights[m.metric_id] * v;
      }
      wlc[sid] = total;
    }
    const vals = Object.values(wlc);
    const lo = Math.min(...vals), hi = Math.max(...vals);
    const out = {};
    for (const sid of ids) out[sid] = hi === lo ? 100 : 100 * (wlc[sid] - lo) / (hi - lo);
    return out;
  }

  function checkWeights(card, w) {
    const keys = card.metrics.map(m => m.metric_id);
    if (Object.keys(w).length !== keys.length || !keys.every(k => k in w))
      throw new Error(`weights for '${card.profile_id}' must cover exactly: ${keys.join(", ")}`);
    const sum = keys.reduce((s, k) => s + w[k], 0);
    if (Math.abs(sum - 1) > 0.001) throw new Error(`weights for '${card.profile_id}' sum to ${sum.toFixed(3)}, not 1.000`);
  }

  // Same response shape as POST /api/v1/evaluate_scenario
  function evaluate(model, meta, offer, land, storm, customWeights) {
    customWeights = customWeights || {};
    const sid = scenarioId(model, offer, land, storm);
    const key = Object.fromEntries(model.scenarios.map(r => [r[0], [r[1], r[2]]]));
    const metrics = {};
    for (const [mid, v] of Object.entries(model.values[sid])) {
      metrics[mid] = { value: v[0] };
      if (GROSS.includes(mid)) { metrics[mid].lower = v[1]; metrics[mid].higher = v[2]; }
    }
    const stakeholders = meta.stakeholders.map(card => {
      const custom = card.profile_id in customWeights;
      const w = custom ? customWeights[card.profile_id]
                       : Object.fromEntries(card.metrics.map(m => [m.metric_id, m.default_weight]));
      if (custom) checkWeights(card, w);
      const scores = cardScores(model, card, storm, w);
      const best = Math.max(...Object.values(scores));
      const preferred = Object.keys(scores).filter(k => scores[k] >= best - TIE_TOL)
        .map(k => key[k]).sort((a, b) => a[0] - b[0] || a[1] - b[1])
        .map(([o, l]) => ({ offer_id: o, land_id: l }));
      return {
        profile_id: card.profile_id, name: card.name, score: round4(scores[sid]),
        weights: w, custom_weights: custom, preferred, is_preferred: scores[sid] >= best - TIE_TOL,
      };
    });
    return { scenario: { scenario_id: sid, offer_id: offer, land_id: land, storm_id: storm }, metrics, stakeholders };
  }

  const api = { evaluate, cardScores, scenarioId };
  if (typeof module !== "undefined" && module.exports) module.exports = api;
  else root.KissenaScoring = api;
})(typeof window !== "undefined" ? window : this);
