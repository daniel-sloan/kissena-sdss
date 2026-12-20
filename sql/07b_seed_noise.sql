-- =====================================================================
-- 07b_seed_noise.sql  ·  how much do the flood metrics move from the
-- random seed alone? Treats each storm's seed-2 baseline as a "scenario"
-- against the seed-1 baseline and applies the same rules as
-- 07_scenario_metrics.sql (symmetric 40% rule at the 4 in floor; volume
-- = depth change x cells x 16 m²). All parcels are "remaining".
-- Also: where the level moves happen, by DEP level, for one scenario.
-- Changes nothing. Run from ~/kissena_final.
-- =====================================================================
\set ON_ERROR_STOP on
SET search_path TO sdss, public;
CREATE TEMP TABLE z (zone int, label text, non_null_cells int, null_cells int, min float8, max float8, range float8,
                     mean float8, mean_of_abs float8, stddev float8, variance float8, coeff_var float8, sum float8, sum_abs float8,
                     storm_id int);
\copy z (zone, label, non_null_cells, null_cells, min, max, range, mean, mean_of_abs, stddev, variance, coeff_var, sum, sum_abs) FROM 'proc/hydro/depth_s1_base4_seed2.csv' WITH (FORMAT csv, HEADER true, NULL '')
UPDATE z SET storm_id = 1 WHERE storm_id IS NULL;
\copy z (zone, label, non_null_cells, null_cells, min, max, range, mean, mean_of_abs, stddev, variance, coeff_var, sum, sum_abs) FROM 'proc/hydro/depth_s2_base4_seed2.csv' WITH (FORMAT csv, HEADER true, NULL '')
UPDATE z SET storm_id = 2 WHERE storm_id IS NULL;

CREATE TEMP TABLE n AS
SELECT br.storm_id, d.unit_id, d.n_cells, d.mean_depth_m::float8 AS b, z.mean AS c,
       CASE br.storm_id WHEN 1 THEN m.risk_moderate ELSE m.risk_extreme END AS rb,
       m.owner_hh + m.renter_hh AS hh, m.renter_hh
FROM (SELECT DISTINCT storm_id, hydro_run_id AS run_id FROM scenario WHERE land_id = 5) br
JOIN hydro_parcel_depth d ON d.run_id = br.run_id
JOIN staging.parcel_cat pc ON pc.unit_id = d.unit_id
JOIN z ON z.zone = pc.cat AND z.storm_id = br.storm_id AND z.non_null_cells > 0
JOIN unit_metrics m ON m.unit_id = d.unit_id;

CREATE TEMP TABLE nm AS
SELECT *, CASE WHEN greatest(b, c) < 0.1016 THEN 0
               WHEN c <= 0.6 * b AND rb > 0 THEN 1     -- lower risk
               WHEN b <= 0.6 * c AND rb < 2 THEN -1    -- higher risk
               ELSE 0 END AS moved,
          (b - c) * n_cells * 16.0 AS dv
FROM n;

\echo '== Seed noise (seed 2 vs seed 1 baseline): compare with the scenario values in 07_scenario_metrics'
SELECT storm_id AS st, count(*) AS parcels,
       round(sum(hh * moved)::numeric, 1) AS hh_net,
       round(sum(hh) FILTER (WHERE moved = 1)::numeric, 1)  AS hh_lower,
       round(sum(hh) FILTER (WHERE moved = -1)::numeric, 1) AS hh_higher,
       round(sum(renter_hh * moved)::numeric, 1) AS renters_net,
       round(sum(dv)::numeric) AS vol_net_m3,
       round(sum(dv) FILTER (WHERE dv > 0)::numeric) AS vol_reduced_m3,
       round(-sum(dv) FILTER (WHERE dv < 0)::numeric) AS vol_added_m3
FROM nm GROUP BY storm_id ORDER BY 1;

\echo '== Where level moves happen: +15% / 0% replacement, remaining parcels, by DEP level before'
\echo '   depth_down/up = 40% change at the 4 in floor, ignoring whether the level can move'
SELECT s.storm_id AS st, p.risk_before AS dep_level,
       count(*) AS parcels,
       count(*) FILTER (WHERE greatest(p.base_depth_m, p.scen_depth_m) >= 0.1016 AND p.scen_depth_m <= 0.6 * p.base_depth_m) AS depth_down,
       count(*) FILTER (WHERE greatest(p.base_depth_m, p.scen_depth_m) >= 0.1016 AND p.base_depth_m <= 0.6 * p.scen_depth_m) AS depth_up,
       count(*) FILTER (WHERE p.risk_after < p.risk_before) AS level_down,
       count(*) FILTER (WHERE p.risk_after > p.risk_before) AS level_up
FROM parcel_scenario p JOIN scenario s USING (scenario_id)
WHERE s.offer_id = 4 AND s.land_id = 1 AND p.status = 'remaining'
GROUP BY 1, 2 ORDER BY 1, 2;
