-- =====================================================================
-- 06c_hmax_check.sql  ·  compare hmax 0.3 (default) and 0.7 m
-- Conversion effect by distance from a converted lot, for the go/no-go
-- runs (hmax 0.3, registered) and the 06c runs (hmax 0.7, CSV files).
-- Changes nothing. Run from ~/kissena_final.
-- =====================================================================
\set ON_ERROR_STOP on
SET search_path TO sdss, public;
CREATE TEMP TABLE zh (zone int, label text, non_null_cells int, null_cells int, min float8, max float8, range float8,
                      mean float8, mean_of_abs float8, stddev float8, variance float8, coeff_var float8, sum float8, sum_abs float8,
                      run text);
\copy zh (zone, label, non_null_cells, null_cells, min, max, range, mean, mean_of_abs, stddev, variance, coeff_var, sum, sum_abs) FROM 'proc/hydro/depth_base4h_s1.csv' WITH (FORMAT csv, HEADER true, NULL '')
UPDATE zh SET run = 'b' WHERE run IS NULL;
\copy zh (zone, label, non_null_cells, null_cells, min, max, range, mean, mean_of_abs, stddev, variance, coeff_var, sum, sum_abs) FROM 'proc/hydro/depth_conv4h_o4_l1_s1.csv' WITH (FORMAT csv, HEADER true, NULL '')
UPDATE zh SET run = 'c' WHERE run IS NULL;

CREATE TEMP TABLE d AS
SELECT pc.unit_id,
       max(p.mean_depth_m) FILTER (WHERE h.raster_name = 'depth_base4_s1')::float8       AS b_03,
       max(p.mean_depth_m) FILTER (WHERE h.raster_name = 'depth_conv4_o4_l1_s1')::float8 AS c_03,
       max(zh.mean) FILTER (WHERE zh.run = 'b') AS b_07,
       max(zh.mean) FILTER (WHERE zh.run = 'c') AS c_07
FROM staging.parcel_cat pc
JOIN zh ON zh.zone = pc.cat AND zh.non_null_cells > 0
JOIN hydro_parcel_depth p ON p.unit_id = pc.unit_id
JOIN hydro_run h ON h.run_id = p.run_id AND h.raster_name IN ('depth_base4_s1', 'depth_conv4_o4_l1_s1')
GROUP BY pc.unit_id;

CREATE TEMP TABLE n AS
SELECT d.*, (SELECT min(ST_Distance(x.geom, su.geom)) * 0.3048 FROM v_converted x
             WHERE x.offer_id = 4 AND x.land_id = 1 AND x.unit_id <> su.unit_id
               AND ST_DWithin(x.geom, su.geom, 656.17)) AS dist_m,
       EXISTS (SELECT 1 FROM v_converted x WHERE x.offer_id = 4 AND x.land_id = 1 AND x.unit_id = su.unit_id) AS converted
FROM d JOIN spatial_units su USING (unit_id);

\echo '== Conversion effect by distance: hmax 0.3 (default) vs 0.7'
\echo '   down/up = one risk level by the symmetric 40% rule at the 4 in floor'
SELECT CASE WHEN dist_m < 1 THEN '1. touching a basin lot' WHEN dist_m < 25 THEN '2. 1-25 m'
            WHEN dist_m < 100 THEN '3. 25-100 m' ELSE '4. 100-200 m' END AS distance,
       count(*) AS lots,
       count(*) FILTER (WHERE greatest(b_03, c_03) >= 0.1016 AND c_03 <= 0.6 * b_03) AS down_h03,
       count(*) FILTER (WHERE greatest(b_03, c_03) >= 0.1016 AND b_03 <= 0.6 * c_03) AS up_h03,
       round(avg(c_03 - b_03)::numeric * 1000, 2) AS change_mm_h03,
       count(*) FILTER (WHERE greatest(b_07, c_07) >= 0.1016 AND c_07 <= 0.6 * b_07) AS down_h07,
       count(*) FILTER (WHERE greatest(b_07, c_07) >= 0.1016 AND b_07 <= 0.6 * c_07) AS up_h07,
       round(avg(c_07 - b_07)::numeric * 1000, 2) AS change_mm_h07
FROM n WHERE dist_m IS NOT NULL AND NOT converted
GROUP BY 1 ORDER BY 1;

\echo '== Converted lots: mean water depth before -> after'
SELECT count(*) AS lots,
       round(avg(b_03)::numeric, 3) AS before_h03, round(avg(c_03)::numeric, 3) AS after_h03,
       round(avg(b_07)::numeric, 3) AS before_h07, round(avg(c_07)::numeric, 3) AS after_h07
FROM n WHERE converted;

\echo '== Baseline effect of hmax (all parcels): does 0.7 change the baseline itself?'
SELECT count(*) AS parcels, round(corr(b_03, b_07)::numeric, 3) AS correlation,
       round(avg(b_03)::numeric * 1000, 2) AS mean_mm_h03, round(avg(b_07)::numeric * 1000, 2) AS mean_mm_h07,
       count(*) FILTER (WHERE b_03 >= 0.1016) AS at_floor_h03, count(*) FILTER (WHERE b_07 >= 0.1016) AS at_floor_h07
FROM n WHERE NOT converted;
