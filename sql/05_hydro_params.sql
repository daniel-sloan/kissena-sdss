-- =====================================================================
-- 05_hydro_params.sql  ·  surface parameters for the r.sim.water runs
-- All Manning's n, infiltration, flow-blocking and rooftop-rain values
-- live in these tables; the GRASS scripts read them and hard-code none.
-- Also: views that feed GRASS, and the per-parcel depth results table.
-- Re-runnable: rebuilds the parameter tables and views; keeps results.
-- =====================================================================
\set ON_ERROR_STOP on
SET client_min_messages = warning;
SET search_path TO sdss, public;

BEGIN;
DROP VIEW  IF EXISTS v_soil_infil, v_converted;
DROP TABLE IF EXISTS surface_parameters, soil_infiltration;

-- ---------------------------------------------------------------------
-- Surface parameters by 2017 land-cover class and lot position.
-- lc_class 1-8 = NYC 2017 land cover; 9 = converted green/blue lot.
-- blocks_flow: r.sim.water flow_control value 1 (walkers trapped and
--   moved back; verified on a test slope in GRASS 8.3.2). 0 = free flow.
-- receives_rain: FALSE for roofs, which drain to the sewer via leaders.
-- ---------------------------------------------------------------------
CREATE TABLE surface_parameters (
    lc_class      SMALLINT NOT NULL CHECK (lc_class BETWEEN 1 AND 9),
    lc_name       VARCHAR(40) NOT NULL,
    on_lot        BOOLEAN NOT NULL,
    mannings_n    NUMERIC(5, 3) NOT NULL CHECK (mannings_n > 0),
    infiltrates   BOOLEAN NOT NULL,
    blocks_flow   BOOLEAN NOT NULL,
    receives_rain BOOLEAN NOT NULL,
    source_note   TEXT NOT NULL,
    PRIMARY KEY (lc_class, on_lot)
);

INSERT INTO surface_parameters
SELECT c.lc_class, c.lc_name, lot.on_lot,
       CASE WHEN c.lc_class = 1 AND NOT lot.on_lot THEN 0.011 ELSE c.n END,
       CASE WHEN c.lc_class = 1 AND NOT lot.on_lot THEN FALSE ELSE c.infil END,
       c.blocks, c.rain,
       CASE WHEN c.lc_class = 1 AND NOT lot.on_lot
            THEN 'Canopy off tax lots is mostly over streets and sidewalks: treated as pavement (Nov 2026 update); TR-55 Table 3-1 smooth surfaces'
            ELSE c.note END
FROM (VALUES
  (1::smallint, 'Tree canopy',      0.400, TRUE,  FALSE, TRUE,  'TR-55 Table 3-1, woods with light underbrush (understory of residential lots)'),
  (2,           'Grass/shrubs',     0.240, TRUE,  FALSE, TRUE,  'TR-55 Table 3-1, dense grasses'),
  (3,           'Bare soil',        0.011, TRUE,  FALSE, TRUE,  'TR-55 Table 3-1, smooth surfaces (includes bare soil)'),
  (4,           'Water',            0.011, FALSE, FALSE, TRUE,  'No TR-55 value; smooth-surface value. Open water stores but does not infiltrate'),
  (5,           'Buildings',        0.011, FALSE, TRUE,  FALSE, 'Flow obstacle (flow_control = 1). Roof rain set to 0: roof leaders drain to the sewer'),
  (6,           'Roads',            0.011, FALSE, FALSE, TRUE,  'TR-55 Table 3-1, smooth surfaces'),
  (7,           'Other impervious', 0.011, FALSE, FALSE, TRUE,  'TR-55 Table 3-1, smooth surfaces'),
  (8,           'Railroads',        0.050, FALSE, FALSE, TRUE,  'No TR-55 value; fallow (no residue) as a stand-in for ballast')
) AS c(lc_class, lc_name, n, infil, blocks, rain, note)
CROSS JOIN (VALUES (TRUE), (FALSE)) AS lot(on_lot);

INSERT INTO surface_parameters VALUES
  (9, 'Converted green/blue lot', TRUE, 0.240, TRUE, FALSE, TRUE,
   'Dense grass (TR-55 Table 3-1); building removed; lot lowered 0.61 m for storage; infiltration from soil_infiltration (converted)');

-- ---------------------------------------------------------------------
-- Infiltration capacity (mm/hr) by soil class. Applied as rainfall
-- excess = max(rain - capacity, 0) on cells that infiltrate. In GRASS
-- 8.3.2 the separate infil input removed all water at 5 mm/hr in a
-- 50 mm/hr test storm, so it is not used; run-on is not infiltrated.
-- ---------------------------------------------------------------------
CREATE TABLE soil_infiltration (
    soil_class  VARCHAR(12) PRIMARY KEY,
    rate_mm_hr  NUMERIC(6, 2) NOT NULL CHECK (rate_mm_hr >= 0),
    source_note TEXT NOT NULL
);
INSERT INTO soil_infiltration VALUES
  ('A',         7.60, 'NRCS hydrologic soil group A: minimum rate after prolonged wetting > 0.30 in/hr (TR-55 Appendix A); lower bound used'),
  ('B',         5.70, 'HSG B: 0.15-0.30 in/hr (TR-55 Appendix A); midpoint'),
  ('C',         2.50, 'HSG C: 0.05-0.15 in/hr (TR-55 Appendix A); midpoint'),
  ('D',         0.60, 'HSG D: 0-0.05 in/hr (TR-55 Appendix A); midpoint'),
  ('dual',      0.60, 'Dual groups (A/D, B/D, C/D): undrained condition, D'),
  ('unrated',   2.50, 'Unrated map units (mostly Urban land complexes): assumed C, compacted urban fill. Sensitivity case: B'),
  ('converted', 126.00, 'Alizadehtazi et al. 2016, J. Hydrol. Eng. 21(7), Table 1: bioretention facilities, median 0.21 cm/min (50 tests, NYC and Philadelphia)');

-- ---------------------------------------------------------------------
-- Views exported to GRASS
-- ---------------------------------------------------------------------
CREATE VIEW v_soil_infil AS
SELECT q.mukey, q.hydgrpdcd, q.soil_class, s.rate_mm_hr, q.geom
FROM (SELECT p.mukey, r.hydgrpdcd,
             CASE WHEN r.hydgrpdcd IN ('A', 'B', 'C', 'D') THEN r.hydgrpdcd
                  WHEN r.hydgrpdcd LIKE '_/_'              THEN 'dual'
                  ELSE 'unrated' END AS soil_class,
             p.geom
      FROM staging.soil_polys p
      LEFT JOIN staging.soil_ratings r ON r.mukey = p.mukey) q
JOIN soil_infiltration s ON s.soil_class = q.soil_class;

CREATE VIEW v_converted AS          -- acquired lots assigned to green/blue use
SELECT pc.offer_id, pc.land_id, pc.unit_id, su.geom
FROM parcel_config pc
JOIN spatial_units su USING (unit_id)
WHERE pc.end_use = 'green_blue';

-- ---------------------------------------------------------------------
-- Results: mean simulated depth per parcel per run (kept across reruns)
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS hydro_parcel_depth (
    run_id       INTEGER NOT NULL REFERENCES hydro_run (run_id) ON DELETE CASCADE,
    unit_id      VARCHAR(10) NOT NULL REFERENCES spatial_units (unit_id) ON DELETE CASCADE,
    n_cells      INTEGER NOT NULL,
    mean_depth_m NUMERIC(10, 5),
    max_depth_m  NUMERIC(10, 5),
    PRIMARY KEY (run_id, unit_id)
);
COMMIT;

\echo '== Surface parameters'
SELECT lc_class, lc_name, on_lot, mannings_n, infiltrates, blocks_flow, receives_rain
FROM surface_parameters ORDER BY lc_class, on_lot DESC;
\echo '== Soil infiltration (mm/hr)'
SELECT soil_class, rate_mm_hr FROM soil_infiltration ORDER BY rate_mm_hr;
\echo '== Soil polygons by class in the simulation area'
SELECT v.soil_class, count(*) AS polygons,
       round((sum(ST_Area(ST_Intersection(v.geom, s.geom))) / 10763910.4)::numeric, 2) AS km2
FROM v_soil_infil v JOIN study_area s ON s.area_type = 'simulation' AND ST_Intersects(v.geom, s.geom)
GROUP BY v.soil_class ORDER BY km2 DESC;
