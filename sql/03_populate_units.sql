-- =====================================================================
-- 03_populate_units.sql  ·  fill study areas, parcels, eligibility, tenure
-- Source: staging schema (01_load_staging.sh). Target: sdss schema.
-- Re-runnable: clears the five target tables first. EPSG:2263 throughout.
-- CAUTION: the TRUNCATE cascades to parcel_config and parcel_scenario,
-- so rerunning after the pipeline has run clears its outputs too.
-- Willingness draw and pervious share are filled in later steps.
-- =====================================================================
\set ON_ERROR_STOP on
SET client_min_messages = warning;
SET search_path TO sdss, public;

BEGIN;
TRUNCATE study_area, tract_tenure, spatial_units CASCADE;   -- cascades to constraints and metrics

-- ---------------------------------------------------------------------
-- Study areas
--   simulation: GRASS catchment (r.water.outlet)
--   program:    1.5 km (4,921.26 ft) circle around the Kissena Park
--               centroid, clipped to the simulation area
-- ---------------------------------------------------------------------
INSERT INTO study_area (area_id, area_type, method, geom)
SELECT 'simulation', 'simulation',
       'Surface catchment from the 2017 hydroenforced DEM at 3 m: r.watershed, r.water.outlet at the Flushing Meadows outlet',
       ST_Multi(ST_CollectionExtract(ST_MakeValid(ST_Union(geom)), 3))
FROM staging.basin;

INSERT INTO study_area (area_id, area_type, method, geom)
SELECT 'program', 'program',
       '1.5 km circle around the Kissena Park centroid (NYC Parks Properties), clipped to the simulation area',
       ST_Multi(ST_CollectionExtract(ST_Intersection(ST_Buffer(k.c, 4921.26, 64), s.geom), 3))
FROM (SELECT ST_Centroid(ST_Union(geom)) AS c FROM staging.parks WHERE signname = 'Kissena Park') k,
     study_area s
WHERE s.area_type = 'simulation';

-- ---------------------------------------------------------------------
-- Tract tenure: ACS 2020-2024 B25032, Queens (county 081 -> borough 4)
-- MOE annotation codes: -555555555 (estimate controlled, no sampling
-- error) becomes 0; other negative codes become NULL (unknown). MOEs of
-- sums use the root-sum-of-squares approximation.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pg_temp.moe(v text) RETURNS numeric LANGUAGE sql IMMUTABLE AS
$$ SELECT CASE WHEN v::numeric = -555555555 THEN 0 WHEN v::numeric < 0 THEN NULL ELSE v::numeric END $$;

INSERT INTO tract_tenure (bct2020, geoid,
                          owner_1u, renter_1u, renter_1u_moe,
                          owner_2u, renter_2u, renter_2u_moe,
                          owner_3_4u, renter_3_4u, renter_3_4u_moe,
                          owner_5p, renter_5p, renter_5p_moe,
                          owner_total, renter_total)
WITH a AS (
    SELECT state, county, tract,
           b25032_002e::numeric AS o_all, b25032_013e::numeric AS r_all,
           b25032_003e::numeric + b25032_004e::numeric AS o1,
           b25032_014e::numeric + b25032_015e::numeric AS r1,
           b25032_005e::numeric AS o2,  b25032_016e::numeric AS r2,
           b25032_006e::numeric AS o34, b25032_017e::numeric AS r34,
           b25032_007e::numeric + b25032_008e::numeric + b25032_009e::numeric + b25032_010e::numeric AS o5,
           b25032_018e::numeric + b25032_019e::numeric + b25032_020e::numeric + b25032_021e::numeric AS r5,
           pg_temp.moe(b25032_014m) AS m14, pg_temp.moe(b25032_015m) AS m15,
           pg_temp.moe(b25032_016m) AS m16, pg_temp.moe(b25032_017m) AS m17,
           pg_temp.moe(b25032_018m) AS m18, pg_temp.moe(b25032_019m) AS m19,
           pg_temp.moe(b25032_020m) AS m20, pg_temp.moe(b25032_021m) AS m21
    FROM staging.acs_b25032
)
SELECT '4' || tract, state || county || tract,
       o1,  r1,  round(sqrt(m14 ^ 2 + m15 ^ 2), 1),
       o2,  r2,  m16,
       o34, r34, m17,
       o5,  r5,  round(sqrt(m18 ^ 2 + m19 ^ 2 + m20 ^ 2 + m21 ^ 2), 1),
       o_all, r_all
FROM a;

-- ---------------------------------------------------------------------
-- Spatial units: Queens tax lots intersecting the simulation area
-- ---------------------------------------------------------------------
INSERT INTO spatial_units (unit_id, unit_name, unit_type, borough_code, area_sqft, geom)
SELECT (p.bbl::numeric)::bigint::text, left(p.address, 100), 'parcel', 'QN',
       round(ST_Area(p.geom)::numeric, 2), ST_Multi(p.geom)
FROM staging.pluto p
JOIN study_area s ON s.area_type = 'simulation' AND ST_Intersects(p.geom, s.geom)
WHERE p.borough = 'QN' AND p.bbl IS NOT NULL;

ANALYZE spatial_units;

-- ---------------------------------------------------------------------
-- Unit metrics: PLUTO attributes, DOF value, DEP overlap shares, tenure
-- ---------------------------------------------------------------------
CREATE TEMP TABLE dep_parts AS
SELECT 'mod' AS storm, flooding_category::int AS cat, geom FROM staging.dep_moderate WHERE flooding_category::int IN (1, 2)
UNION ALL
SELECT 'ext', flooding_category::int, geom FROM staging.dep_extreme WHERE flooding_category::int IN (1, 2);
CREATE INDEX ON dep_parts USING GIST (geom);
ANALYZE dep_parts;

CREATE TEMP TABLE overlap AS
SELECT u.unit_id,
       sum(ST_Area(ST_Intersection(u.geom, d.geom))) FILTER (WHERE d.storm = 'mod' AND d.cat = 1) AS a_mod_nuis,
       sum(ST_Area(ST_Intersection(u.geom, d.geom))) FILTER (WHERE d.storm = 'mod' AND d.cat = 2) AS a_mod_deep,
       sum(ST_Area(ST_Intersection(u.geom, d.geom))) FILTER (WHERE d.storm = 'ext' AND d.cat = 1) AS a_ext_nuis,
       sum(ST_Area(ST_Intersection(u.geom, d.geom))) FILTER (WHERE d.storm = 'ext' AND d.cat = 2) AS a_ext_deep
FROM spatial_units u
JOIN dep_parts d ON ST_Intersects(u.geom, d.geom)
GROUP BY u.unit_id;

CREATE TEMP TABLE dof_value AS          -- one value per BBL: the base (non-easement) record
SELECT DISTINCT ON (bbl) bbl, finmkttot::numeric AS mkt_value
FROM (SELECT boro || lpad(block, 5, '0') || lpad(lot, 4, '0') AS bbl, easement, finmkttot
      FROM staging.dof) d
ORDER BY bbl, (easement IS NULL OR easement = '') DESC, finmkttot::numeric DESC;
CREATE UNIQUE INDEX ON dof_value (bbl);

INSERT INTO unit_metrics (unit_id, units_res, bldg_class, year_built, zone_dist1, bct2020,
                          raw_property_valuation,
                          f_mod_nuis, f_mod_deep, f_ext_nuis, f_ext_deep,
                          risk_moderate, risk_extreme, renter_hh, owner_hh, stab_flag)
WITH base AS (
    SELECT u.unit_id,
           coalesce(p.unitsres::int, 0) AS units,
           p.bldgclass, nullif(p.yearbuilt::int, 0) AS yr, p.zonedist1,
           CASE WHEN tt.bct2020 IS NOT NULL THEN tt.bct2020 END AS bct,
           v.mkt_value,
           least((coalesce(o.a_mod_nuis, 0) / nullif(u.area_sqft, 0))::numeric, 1) AS fmn,
           least((coalesce(o.a_mod_deep, 0) / nullif(u.area_sqft, 0))::numeric, 1) AS fmd,
           least((coalesce(o.a_ext_nuis, 0) / nullif(u.area_sqft, 0))::numeric, 1) AS fen,
           least((coalesce(o.a_ext_deep, 0) / nullif(u.area_sqft, 0))::numeric, 1) AS fed,
           tt.renter_share_1u, tt.renter_share_2u, tt.renter_share_3_4u, tt.renter_share_5p, tt.renter_share_all
    FROM spatial_units u
    JOIN staging.pluto p   ON (p.bbl::numeric)::bigint::text = u.unit_id
    LEFT JOIN overlap o    ON o.unit_id = u.unit_id
    LEFT JOIN dof_value v  ON v.bbl = u.unit_id
    LEFT JOIN tract_tenure tt ON tt.bct2020 = split_part(p.bct2020::text, '.', 1)
),
shares AS (
    SELECT b.*,
           coalesce(CASE WHEN units = 1 THEN renter_share_1u
                         WHEN units = 2 THEN renter_share_2u
                         WHEN units BETWEEN 3 AND 4 THEN renter_share_3_4u
                         WHEN units >= 5 THEN renter_share_5p END,
                    renter_share_all) AS rshare
    FROM base b
)
SELECT unit_id, units, bldgclass, yr, zonedist1, bct, mkt_value,
       round(fmn, 4), round(fmd, 4), round(fen, 4), round(fed, 4),
       CASE WHEN fmd >= 0.10 THEN 2 WHEN fmn >= 0.10 THEN 1 ELSE 0 END,
       CASE WHEN fed >= 0.10 THEN 2 WHEN fen >= 0.10 THEN 1 ELSE 0 END,
       round(units * coalesce(rshare, 0), 3),
       round(units * (1 - coalesce(rshare, 0)), 3),
       coalesce(yr < 1974 AND units >= 6, false)   -- unknown year built: not flagged
FROM shares;

-- ---------------------------------------------------------------------
-- Feasibility constraints (eligibility mask, 10% overlap rule)
-- Program-area test uses ST_PointOnSurface, which always falls inside
-- the lot (a centroid can fall outside an irregular lot).
-- ---------------------------------------------------------------------
INSERT INTO feasibility_constraints (unit_id, in_program_area, is_legally_eligible, is_flood_eligible, elig_tier, exclusion_reason)
WITH f AS (
    SELECT u.unit_id,
           ST_Within(ST_PointOnSurface(u.geom), pa.geom) AS in_pa,
           (m.units_res BETWEEN 1 AND 4
            AND (left(m.bldg_class, 1) IN ('A', 'B') OR m.bldg_class IN ('C0', 'C3', 'S0', 'S1', 'S2', 'S3', 'S4', 'S9'))
            AND coalesce(p.condono::numeric, 0) = 0) AS legal,
           CASE WHEN m.risk_moderate = 2 THEN 'mod_deep'
                WHEN m.risk_moderate = 1 THEN 'mod_nuis'
                WHEN m.risk_extreme  = 2 THEN 'ext_deep' END AS tier,
           (coalesce(p.condono::numeric, 0) <> 0) AS is_condo
    FROM spatial_units u
    JOIN unit_metrics m  ON m.unit_id = u.unit_id
    JOIN staging.pluto p ON (p.bbl::numeric)::bigint::text = u.unit_id
    CROSS JOIN (SELECT geom FROM study_area WHERE area_type = 'program') pa
)
SELECT unit_id, in_pa, legal, tier IS NOT NULL, tier,
       nullif(concat_ws('; ',
              CASE WHEN NOT in_pa THEN 'outside program area' END,
              CASE WHEN is_condo THEN 'condominium lot'
                   WHEN NOT legal THEN 'not a 1-4 unit residential class' END,
              CASE WHEN tier IS NULL THEN 'no qualifying flood tier (10% rule)' END), '')
FROM f;

COMMIT;
ANALYZE;

-- =====================================================================
-- Reports
-- =====================================================================
\echo '== Study areas'
SELECT area_type, area_km2 FROM sdss.study_area ORDER BY area_type;

\echo '== Row counts'
SELECT (SELECT count(*) FROM sdss.spatial_units)           AS parcels,
       (SELECT count(*) FROM sdss.unit_metrics)            AS metrics,
       (SELECT count(*) FROM sdss.feasibility_constraints) AS constraint_rows,
       (SELECT count(*) FROM sdss.tract_tenure)            AS tracts,
       (SELECT count(*) FROM sdss.feasibility_constraints WHERE in_program_area) AS parcels_in_program_area;

\echo '== Eligible lots by tier, with expected acquisitions at the FMV and +15% anchors'
SELECT coalesce(c.elig_tier, 'TOTAL') AS tier, count(*) AS lots,
       round(sum(CASE c.elig_tier WHEN 'mod_deep' THEN 0.20 WHEN 'mod_nuis' THEN 0.10 ELSE 0.05  END), 1) AS exp_acq_fmv,
       round(sum(CASE c.elig_tier WHEN 'mod_deep' THEN 0.30 WHEN 'mod_nuis' THEN 0.15 ELSE 0.075 END), 1) AS exp_acq_plus15,
       sum(m.units_res) AS units,
       round(100 * sum(m.renter_hh) / nullif(sum(m.units_res), 0), 1) AS renter_pct
FROM sdss.feasibility_constraints c JOIN sdss.unit_metrics m USING (unit_id)
WHERE c.is_eligible
GROUP BY ROLLUP (c.elig_tier)
ORDER BY c.elig_tier NULLS LAST;

\echo '== Sensitivity: eligible lots and expected acquisitions at 5%, 10% and 25% overlap'
WITH t AS (
    SELECT v.thr, c.unit_id,
           CASE WHEN m.f_mod_deep >= v.thr THEN 'mod_deep'
                WHEN m.f_mod_nuis >= v.thr THEN 'mod_nuis'
                WHEN m.f_ext_deep >= v.thr THEN 'ext_deep' END AS tier
    FROM sdss.feasibility_constraints c
    JOIN sdss.unit_metrics m USING (unit_id)
    CROSS JOIN (VALUES (0.05), (0.10), (0.25)) v(thr)
    WHERE c.in_program_area AND c.is_legally_eligible
)
SELECT thr AS overlap_rule, count(tier) AS eligible_lots,
       round(sum(CASE tier WHEN 'mod_deep' THEN 0.20 WHEN 'mod_nuis' THEN 0.10 WHEN 'ext_deep' THEN 0.05  ELSE 0 END), 1) AS exp_acq_fmv,
       round(sum(CASE tier WHEN 'mod_deep' THEN 0.30 WHEN 'mod_nuis' THEN 0.15 WHEN 'ext_deep' THEN 0.075 ELSE 0 END), 1) AS exp_acq_plus15
FROM t GROUP BY thr ORDER BY thr;

\echo '== Completeness: eligible lots missing a value, tier or tenure (all should be 0)'
SELECT count(*) FILTER (WHERE m.raw_property_valuation IS NULL OR m.raw_property_valuation = 0) AS missing_value,
       count(*) FILTER (WHERE c.elig_tier IS NULL) AS missing_tier,
       count(*) FILTER (WHERE m.bct2020 IS NULL)   AS missing_tract,
       count(*) AS eligible_lots
FROM sdss.feasibility_constraints c JOIN sdss.unit_metrics m USING (unit_id)
WHERE c.is_eligible;

\echo '== Match rates across all parcels in the simulation area'
SELECT round(100.0 * count(*) FILTER (WHERE raw_property_valuation IS NOT NULL) / count(*), 1) AS dof_match_pct,
       round(100.0 * count(*) FILTER (WHERE bct2020 IS NOT NULL) / count(*), 1)                AS tract_match_pct,
       count(*) FILTER (WHERE stab_flag) AS likely_stabilized_lots
FROM sdss.unit_metrics;

\echo '== Values of eligible lots (DOF FY2027 final market value)'
SELECT round(percentile_cont(0.5) WITHIN GROUP (ORDER BY m.raw_property_valuation)) AS median_value,
       min(m.raw_property_valuation) AS min_value, max(m.raw_property_valuation) AS max_value
FROM sdss.feasibility_constraints c JOIN sdss.unit_metrics m USING (unit_id)
WHERE c.is_eligible;
