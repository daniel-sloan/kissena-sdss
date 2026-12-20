-- =====================================================================
-- 06b_resolution_check.sql  ·  3 m vs 4 m baseline (Moderate, seed 1)
-- Compares parcel-mean depth from the 3 m baseline (proc/hydro/depth_base_s1.csv,
-- zones = 3 m parcel raster) with the 4 m baseline registered by
-- 06_hydro_test_report.sql (depth_base4_s1). Changes nothing. Run from ~/kissena_final.
-- =====================================================================
\set ON_ERROR_STOP on
SET search_path TO sdss, public;
CREATE TEMP TABLE z3 (zone int, label text, non_null_cells int, null_cells int, min float8, max float8, range float8,
                      mean float8, mean_of_abs float8, stddev float8, variance float8, coeff_var float8, sum float8, sum_abs float8);
\copy z3 FROM 'proc/hydro/depth_base_s1.csv' WITH (FORMAT csv, HEADER true, NULL '')

CREATE TEMP TABLE res AS
SELECT pc.unit_id, z3.mean AS d3, d4.mean_depth_m::float8 AS d4
FROM z3
JOIN staging.parcel_cat pc ON pc.cat = z3.zone
JOIN hydro_parcel_depth d4 ON d4.unit_id = pc.unit_id
 AND d4.run_id = (SELECT run_id FROM hydro_run WHERE raster_name = 'depth_base4_s1')
WHERE z3.non_null_cells > 0;

\echo '== Parcel-mean depth, 3 m vs 4 m baseline'
SELECT count(*) AS parcels,
       round(corr(d3, d4)::numeric, 3) AS correlation,
       round(avg(d3)::numeric, 4) AS mean_depth_3m, round(avg(d4)::numeric, 4) AS mean_depth_4m,
       round(percentile_cont(0.5) WITHIN GROUP (ORDER BY abs(d4 - d3))::numeric, 4) AS median_abs_diff_m,
       round(percentile_cont(0.9) WITHIN GROUP (ORDER BY abs(d4 - d3))::numeric, 4) AS p90_abs_diff_m
FROM res;

\echo '== Parcels at or above the 4 in reclassification floor, by resolution'
SELECT count(*) FILTER (WHERE d3 >= 0.1016) AS at_floor_3m,
       count(*) FILTER (WHERE d4 >= 0.1016) AS at_floor_4m,
       count(*) FILTER (WHERE d3 >= 0.1016 AND d4 >= 0.1016) AS at_floor_both
FROM res;
