-- =====================================================================
-- 09c_threshold_sensitivity.sql  ·  how much do the flood household
-- metrics depend on the 40% rule? Recomputes them at 30%, 40% and 50%
-- depth change (4 in floor unchanged), using the same rules as
-- 07_scenario_metrics.sql, and reruns the seed-noise check (07b) at each
-- threshold. Changes nothing. Run from ~/kissena_final:
--   psql -d kissena_sdss -f sql/09c_threshold_sensitivity.sql
-- =====================================================================
\set ON_ERROR_STOP on
SET search_path TO sdss, public;

CREATE TEMP TABLE thr (t numeric, k numeric);   -- numeric, as in 07, so boundary cases compare exactly
INSERT INTO thr VALUES (0.30, 0.70), (0.40, 0.60), (0.50, 0.50);   -- k = 1 - t

-- Every scenario x parcel x threshold: depth-based move (as in 07) and DEP level after
CREATE TEMP TABLE pm AS
SELECT s.storm_id, s.offer_id, s.land_id, p.scenario_id, p.status, r.t,
       m.owner_hh + m.renter_hh AS hh, m.renter_hh, m.units_res,
       CASE WHEN p.base_depth_m IS NULL OR p.scen_depth_m IS NULL
                 OR greatest(p.base_depth_m, p.scen_depth_m) < 0.1016 THEN 0
            WHEN p.scen_depth_m <= r.k * p.base_depth_m THEN 1
            WHEN p.base_depth_m <= r.k * p.scen_depth_m THEN -1
            ELSE 0 END AS moved,
       CASE WHEN p.base_depth_m IS NULL OR p.scen_depth_m IS NULL
                 OR greatest(p.base_depth_m, p.scen_depth_m) < 0.1016 THEN p.risk_before
            WHEN p.scen_depth_m <= r.k * p.base_depth_m THEN greatest(p.risk_before - 1, 0)
            WHEN p.base_depth_m <= r.k * p.scen_depth_m THEN least(p.risk_before + 1, 2)
            ELSE p.risk_before END AS risk_after
FROM parcel_scenario p
JOIN scenario s USING (scenario_id)
JOIN unit_metrics m USING (unit_id)
CROSS JOIN thr r;

CREATE TEMP TABLE sm_t AS
SELECT storm_id, offer_id, land_id, scenario_id, t,
       coalesce(sum(hh * moved) FILTER (WHERE status = 'remaining'), 0)                 AS hh_net,
       coalesce(sum(hh) FILTER (WHERE status = 'remaining' AND moved = 1), 0)           AS hh_lower,
       coalesce(sum(hh) FILTER (WHERE status = 'remaining' AND moved = -1), 0)          AS hh_higher,
       coalesce(sum(renter_hh * moved) FILTER (WHERE status = 'remaining'), 0)          AS renters_net,
       coalesce(sum(CASE WHEN status = 'remaining' THEN hh ELSE units_res END)
                FILTER (WHERE risk_after = 2 AND status <> 'acquired_green_blue'), 0)   AS hh_deep
FROM pm GROUP BY 1, 2, 3, 4, 5;

\echo '== Check: at 40% this script reproduces the stored metrics (mismatches should be 0)'
SELECT count(*) FILTER (WHERE abs(a.hh_net - h.raw_value) > 0.01)      AS hh_net_mismatch,
       count(*) FILTER (WHERE abs(a.renters_net - r.raw_value) > 0.01) AS renters_net_mismatch,
       count(*) FILTER (WHERE abs(a.hh_deep - d.raw_value) > 0.01)     AS hh_deep_mismatch
FROM sm_t a
JOIN scenario_metrics h ON h.scenario_id = a.scenario_id AND h.metric_id = 'hh_reduced_risk'
JOIN scenario_metrics r ON r.scenario_id = a.scenario_id AND r.metric_id = 'renters_reduced_risk'
JOIN scenario_metrics d ON d.scenario_id = a.scenario_id AND d.metric_id = 'hh_remaining_deep'
WHERE a.t = 0.40;

\echo '== Ranges across each storm''s 20 scenarios, by threshold'
SELECT storm_id AS st, t AS threshold,
       round(min(hh_net)::numeric) AS hh_net_min, round(max(hh_net)::numeric) AS hh_net_max,
       round(max(hh_lower)::numeric) AS max_lower, round(max(hh_higher)::numeric) AS max_higher,
       round(min(renters_net)::numeric, 1) AS renters_min, round(max(renters_net)::numeric, 1) AS renters_max,
       round(min(hh_deep)::numeric) AS deep_min, round(max(hh_deep)::numeric) AS deep_max
FROM sm_t GROUP BY 1, 2 ORDER BY 1, 2;

\echo '== Scenario with the largest net household benefit, by threshold (offer 1-4 = FMV to +15%; land 1-5 = 0-100% replacement)'
SELECT DISTINCT ON (storm_id, t) storm_id AS st, t AS threshold, offer_id AS o, land_id AS l,
       round(hh_net::numeric) AS hh_net, round(hh_lower::numeric) AS lower, round(hh_higher::numeric) AS higher
FROM sm_t ORDER BY storm_id, t, hh_net DESC, offer_id, land_id;

\echo '== Named report scenarios (Moderate): A FMV/0%, B +15%/0%, C +5%/50%'
SELECT t AS threshold,
       max(round(hh_net::numeric)) FILTER (WHERE offer_id = 1 AND land_id = 1) AS a_net,
       max(round(hh_net::numeric)) FILTER (WHERE offer_id = 4 AND land_id = 1) AS b_net,
       max(round(hh_net::numeric)) FILTER (WHERE offer_id = 2 AND land_id = 3) AS c_net
FROM sm_t WHERE storm_id = 1 GROUP BY t ORDER BY t;

-- Seed noise at each threshold: seed-2 baselines (07b) treated as scenarios against seed 1
CREATE TEMP TABLE z (zone int, label text, non_null_cells int, null_cells int, min float8, max float8, range float8,
                     mean float8, mean_of_abs float8, stddev float8, variance float8, coeff_var float8, sum float8, sum_abs float8,
                     storm_id int);
\copy z (zone, label, non_null_cells, null_cells, min, max, range, mean, mean_of_abs, stddev, variance, coeff_var, sum, sum_abs) FROM 'proc/hydro/depth_s1_base4_seed2.csv' WITH (FORMAT csv, HEADER true, NULL '')
UPDATE z SET storm_id = 1 WHERE storm_id IS NULL;
\copy z (zone, label, non_null_cells, null_cells, min, max, range, mean, mean_of_abs, stddev, variance, coeff_var, sum, sum_abs) FROM 'proc/hydro/depth_s2_base4_seed2.csv' WITH (FORMAT csv, HEADER true, NULL '')
UPDATE z SET storm_id = 2 WHERE storm_id IS NULL;

\echo '== Seed noise by threshold: households moved by the random seed alone'
SELECT br.storm_id AS st, r.t AS threshold,
       round(coalesce(sum(m.owner_hh + m.renter_hh) FILTER (WHERE greatest(d.mean_depth_m, z.mean) >= 0.1016
             AND (z.mean <= r.k * d.mean_depth_m OR d.mean_depth_m <= r.k * z.mean)), 0)::numeric, 1) AS hh_moved,
       count(*) FILTER (WHERE greatest(d.mean_depth_m, z.mean) >= 0.1016
             AND (z.mean <= r.k * d.mean_depth_m OR d.mean_depth_m <= r.k * z.mean)) AS lots_moved
FROM (SELECT DISTINCT storm_id, hydro_run_id AS run_id FROM scenario WHERE land_id = 5) br
JOIN hydro_parcel_depth d ON d.run_id = br.run_id
JOIN staging.parcel_cat pc ON pc.unit_id = d.unit_id
JOIN z ON z.zone = pc.cat AND z.storm_id = br.storm_id AND z.non_null_cells > 0
JOIN unit_metrics m ON m.unit_id = d.unit_id
CROSS JOIN thr r
GROUP BY 1, 2 ORDER BY 1, 2;
