-- =====================================================================
-- 06_hydro_test_report.sql  ·  load the test runs (4 m grid) and report go/no-go
-- Run from ~/kissena_final after scripts/06_hydro_test.sh.
-- Compares the conversion effect on nearby remaining lots with the
-- seed-to-seed noise of the baseline. Re-runnable.
-- =====================================================================
\set ON_ERROR_STOP on
SET client_min_messages = warning;
SET search_path TO sdss, public;
\set near_ft 656.17
\set floor_m 0.1016

BEGIN;
-- scenario links clear (rather than block) when a run is replaced
ALTER TABLE scenario DROP CONSTRAINT IF EXISTS scenario_hydro_run_id_fkey;
ALTER TABLE scenario ADD CONSTRAINT scenario_hydro_run_id_fkey
    FOREIGN KEY (hydro_run_id) REFERENCES hydro_run (run_id) ON DELETE SET NULL;
CREATE TEMP TABLE runs (run_name text, offer_id text, land_id text, storm_id int, seed int, nwalkers bigint,
                        niterations int, runtime_s numeric, stored_m3 numeric, excess_input_m3 numeric);
\copy runs FROM 'logs/hydro_test_runs.csv' WITH (FORMAT csv, HEADER true)

-- register the runs (replacing any earlier copies of the same runs)
DELETE FROM hydro_run h USING runs r
WHERE h.storm_id = r.storm_id AND h.seed = r.seed
  AND h.offer_id IS NOT DISTINCT FROM nullif(r.offer_id, '')::smallint
  AND h.land_id  IS NOT DISTINCT FROM nullif(r.land_id, '')::smallint;
INSERT INTO hydro_run (offer_id, land_id, storm_id, is_baseline, seed, nwalkers, niterations, runtime_s, raster_name)
SELECT nullif(offer_id, '')::smallint, nullif(land_id, '')::smallint, storm_id, coalesce(offer_id, '') = '', seed,
       nwalkers, niterations, runtime_s, 'depth_' || run_name
FROM runs;

-- per-parcel depth (r.univar -t zone statistics; zone = parcel category)
CREATE TEMP TABLE z (zone int, label text, non_null_cells int, null_cells int, min float8, max float8, range float8,
                     mean float8, mean_of_abs float8, stddev float8, variance float8, coeff_var float8, sum float8, sum_abs float8,
                     run_name text);
\copy z (zone, label, non_null_cells, null_cells, min, max, range, mean, mean_of_abs, stddev, variance, coeff_var, sum, sum_abs) FROM 'proc/hydro/depth_base4_s1.csv' WITH (FORMAT csv, HEADER true, NULL '')
UPDATE z SET run_name = 'base4_s1' WHERE run_name IS NULL;
\copy z (zone, label, non_null_cells, null_cells, min, max, range, mean, mean_of_abs, stddev, variance, coeff_var, sum, sum_abs) FROM 'proc/hydro/depth_base4_s2.csv' WITH (FORMAT csv, HEADER true, NULL '')
UPDATE z SET run_name = 'base4_s2' WHERE run_name IS NULL;
\copy z (zone, label, non_null_cells, null_cells, min, max, range, mean, mean_of_abs, stddev, variance, coeff_var, sum, sum_abs) FROM 'proc/hydro/depth_conv4_o4_l1_s1.csv' WITH (FORMAT csv, HEADER true, NULL '')
UPDATE z SET run_name = 'conv4_o4_l1_s1' WHERE run_name IS NULL;

INSERT INTO hydro_parcel_depth (run_id, unit_id, n_cells, mean_depth_m, max_depth_m)
SELECT h.run_id, pc.unit_id, z.non_null_cells, round(z.mean::numeric, 5), round(z.max::numeric, 5)
FROM z
JOIN staging.parcel_cat pc ON pc.cat = z.zone
JOIN hydro_run h ON h.raster_name = 'depth_' || z.run_name
WHERE z.non_null_cells > 0
ON CONFLICT (run_id, unit_id) DO UPDATE
   SET n_cells = EXCLUDED.n_cells, mean_depth_m = EXCLUDED.mean_depth_m, max_depth_m = EXCLUDED.max_depth_m;
COMMIT;

-- comparison table: one row per parcel with all three runs
CREATE TEMP TABLE cmp AS
SELECT su.unit_id, su.area_sqft,
       b1.mean_depth_m AS d_b1, b2.mean_depth_m AS d_b2, cv.mean_depth_m AS d_cv,
       (c.unit_id IS NOT NULL) AS converted,
       EXISTS (SELECT 1 FROM v_converted x
               WHERE x.offer_id = 4 AND x.land_id = 1 AND x.unit_id <> su.unit_id
                 AND ST_DWithin(x.geom, su.geom, :near_ft)) AS near_conv
FROM spatial_units su
JOIN hydro_parcel_depth b1 ON b1.unit_id = su.unit_id AND b1.run_id = (SELECT run_id FROM hydro_run WHERE raster_name = 'depth_base4_s1')
JOIN hydro_parcel_depth b2 ON b2.unit_id = su.unit_id AND b2.run_id = (SELECT run_id FROM hydro_run WHERE raster_name = 'depth_base4_s2')
JOIN hydro_parcel_depth cv ON cv.unit_id = su.unit_id AND cv.run_id = (SELECT run_id FROM hydro_run WHERE raster_name = 'depth_conv4_o4_l1_s1')
LEFT JOIN v_converted c ON c.unit_id = su.unit_id AND c.offer_id = 4 AND c.land_id = 1;

\echo '== 1. Runs: runtime, and surface water vs rainfall excess supplied'
\echo '   (diagnostic only: r.sim.water estimates depth from walker density and is not'
\echo '    strictly volume-conserving, so the ratio is not a mass balance; compare runs)'
SELECT run_name, seed, nwalkers, runtime_s, round(stored_m3) AS surface_water_m3, round(excess_input_m3) AS excess_m3,
       round(stored_m3 / nullif(excess_input_m3, 0), 2) AS ratio
FROM runs;

\echo '== 2. Seed-to-seed noise in parcel-mean depth (baseline seed 1 vs seed 2)'
\echo '   all parcels, and parcels at or above the 4 in reclassification floor'
SELECT grp, count(*) AS parcels,
       round(percentile_cont(0.50) WITHIN GROUP (ORDER BY abs(d_b1 - d_b2))::numeric, 4) AS median_abs_diff_m,
       round(percentile_cont(0.95) WITHIN GROUP (ORDER BY abs(d_b1 - d_b2))::numeric, 4) AS p95_abs_diff_m,
       round(percentile_cont(0.95) WITHIN GROUP (ORDER BY abs(d_b1 - d_b2) / nullif(d_b1, 0))::numeric, 3) AS p95_rel_diff
FROM (SELECT *, 'all parcels' AS grp FROM cmp WHERE NOT converted
      UNION ALL
      SELECT *, 'base depth >= 4 in' FROM cmp WHERE NOT converted AND d_b1 >= :floor_m) q
GROUP BY grp ORDER BY grp;

\echo '== 3. Conversion effect vs noise on remaining lots'
\echo '   change = conversion run - baseline (same seed). noise_p95 = 95th percentile of |seed 1 - seed 2|'
\echo '   Near lots should show reductions beyond noise; far lots (control) should look like noise (about 5% each way).'
WITH noise AS (
    SELECT percentile_cont(0.95) WITHIN GROUP (ORDER BY abs(d_b1 - d_b2)) AS p95 FROM cmp WHERE NOT converted
)
SELECT CASE WHEN near_conv THEN 'within 200 m of a converted lot' ELSE 'farther (control)' END AS grp,
       count(*) AS parcels,
       round(avg(d_cv - d_b1)::numeric, 5)   AS mean_change_m,
       round(avg(d_b2 - d_b1)::numeric, 5)   AS mean_noise_diff_m,
       round(100.0 * avg((d_cv - d_b1 < -n.p95)::int), 1) AS pct_reduced_beyond_noise,
       round(100.0 * avg((d_cv - d_b1 >  n.p95)::int), 1) AS pct_raised_beyond_noise
FROM cmp, noise n
WHERE NOT converted
GROUP BY near_conv ORDER BY near_conv DESC;

\echo '== 4. The 40% reclassification rule on nearby lots at or above the 4 in floor'
\echo '   count qualifying under the conversion run vs under seed noise alone (seed 2 vs seed 1)'
SELECT count(*) AS nearby_lots_at_floor,
       count(*) FILTER (WHERE d_cv <= 0.6 * d_b1) AS drop_40pct_with_conversion,
       count(*) FILTER (WHERE d_b2 <= 0.6 * d_b1) AS drop_40pct_from_noise_alone
FROM cmp WHERE NOT converted AND near_conv AND d_b1 >= :floor_m;

\echo '== 5. Ponding on converted lots (storage used)'
SELECT count(*) AS converted_lots,
       round(avg(d_b1)::numeric, 3) AS mean_depth_before_m,
       round(avg(d_cv)::numeric, 3) AS mean_depth_after_m,
       round(sum(d_cv * area_sqft * 0.092903)::numeric) AS water_stored_m3,
       round(sum(0.61 * area_sqft * 0.092903)::numeric) AS storage_capacity_m3
FROM cmp WHERE converted;
