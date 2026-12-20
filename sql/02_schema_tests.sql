-- =====================================================================
-- 02_schema_tests.sql  ·  checks on the sdss schema (changes nothing)
-- Each "should fail" test prints PASS with the database's own error
-- message; if a bad insert were accepted, the script stops with FAIL.
-- =====================================================================
\set ON_ERROR_STOP on
SET client_min_messages = notice;
SET search_path TO sdss, public;

\echo '== 1. Seeds: 40 scenarios, 14 metrics, 6 stakeholders, 16 weights'
SELECT (SELECT count(*) FROM scenario)             AS scenarios,
       (SELECT count(*) FROM metric)               AS metrics,
       (SELECT count(*) FROM stakeholder_profiles) AS stakeholders,
       (SELECT count(*) FROM stakeholder_weights)  AS weights;

\echo '== 2. Weights sum to 1.000 within each card'
SELECT profile_id, count(*) AS n_metrics, sum(default_weight) AS weight_sum
FROM stakeholder_weights GROUP BY profile_id ORDER BY profile_id;

\echo '== 3. Geometry columns: SRID 2263 and a GiST index on each'
SELECT f.f_table_name AS table_name, f.f_geometry_column AS column_name, f.type, f.srid,
       EXISTS (SELECT 1 FROM pg_indexes i
               WHERE i.schemaname = 'sdss' AND i.tablename = f.f_table_name
                 AND i.indexdef ILIKE '%gist%') AS has_gist
FROM geometry_columns f WHERE f.f_table_schema = 'sdss' ORDER BY 1;

\echo '== 4. Should fail: weights that do not sum to 1'
DO $$
DECLARE rejected boolean := false;
BEGIN
    SET CONSTRAINTS ALL IMMEDIATE;
    BEGIN
        UPDATE sdss.stakeholder_weights SET default_weight = 0.500
        WHERE profile_id = 'dep' AND metric_id = 'green_blue_area';
    EXCEPTION WHEN check_violation THEN
        rejected := true; RAISE NOTICE 'PASS: %', SQLERRM;
    END;
    IF NOT rejected THEN RAISE EXCEPTION 'FAIL: weight sum not enforced'; END IF;
END $$;

\echo '== 5. Should fail: orphan foreign key (constraint row for a parcel not in spatial_units)'
DO $$
DECLARE rejected boolean := false;
BEGIN
    BEGIN
        INSERT INTO sdss.feasibility_constraints (unit_id) VALUES ('4999999999');
    EXCEPTION WHEN foreign_key_violation THEN
        rejected := true; RAISE NOTICE 'PASS: %', SQLERRM;
    END;
    IF NOT rejected THEN RAISE EXCEPTION 'FAIL: orphan foreign key accepted'; END IF;
END $$;

\echo '== 6. Should fail: geometry in the wrong SRID (4326)'
DO $$
DECLARE rejected boolean := false;
BEGIN
    BEGIN
        INSERT INTO sdss.spatial_units (unit_id, geom)
        VALUES ('4000010001', ST_GeomFromText('MULTIPOLYGON(((-73.8 40.7,-73.79 40.7,-73.79 40.71,-73.8 40.7)))', 4326));
    EXCEPTION WHEN OTHERS THEN
        rejected := true; RAISE NOTICE 'PASS: %', SQLERRM;
    END;
    IF NOT rejected THEN RAISE EXCEPTION 'FAIL: wrong SRID accepted'; END IF;
END $$;

\echo '== 7. Should fail: malformed BBL'
DO $$
DECLARE rejected boolean := false;
BEGIN
    BEGIN
        INSERT INTO sdss.spatial_units (unit_id, geom)
        VALUES ('40000100', ST_GeomFromText('MULTIPOLYGON(((1040000 210000,1040100 210000,1040100 210100,1040000 210000)))', 2263));
    EXCEPTION WHEN check_violation THEN
        rejected := true; RAISE NOTICE 'PASS: %', SQLERRM;
    END;
    IF NOT rejected THEN RAISE EXCEPTION 'FAIL: malformed BBL accepted'; END IF;
END $$;

\echo '== 8. Scoring view on synthetic values (rolled back afterwards)'
\echo '   Every metric = scenario number within its storm (1-20). Expected for DEP:'
\echo '   score = 100 x (n - 1) / 19, preferred = n 20. Expected for HPD: also'
\echo '   increasing (0.667 rising metric vs 0.333 falling), preferred = n 20.'
BEGIN;
INSERT INTO sdss.scenario_metrics (scenario_id, metric_id, raw_value)
SELECT s.scenario_id, m.metric_id, s.scenario_id - 20 * (s.storm_id - 1)
FROM sdss.scenario s CROSS JOIN sdss.metric m;
SELECT scenario_id - 20 * (storm_id - 1) AS n, storm_id, profile_id, wlc_raw, score, is_preferred
FROM sdss.v_candidate_evaluations
WHERE profile_id IN ('dep', 'hpd') AND scenario_id - 20 * (storm_id - 1) IN (1, 10, 20)
ORDER BY profile_id, storm_id, n;
SELECT profile_id, storm_id, count(*) FILTER (WHERE is_preferred) AS n_preferred,
       min(score) AS min_score, max(score) AS max_score
FROM sdss.v_candidate_evaluations GROUP BY profile_id, storm_id ORDER BY 1, 2;
ROLLBACK;

\echo '== All checks finished'
