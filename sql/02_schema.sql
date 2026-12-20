-- =====================================================================
-- 02_schema.sql  ·  Kissena Resilient Acquisitions SDSS
-- Standardized SDSS schema, adapted from the GTECH 732 Engineering Guide
-- (Section 2.1 PostGIS DDL template) for a scenario-based buyout model.
--
-- Differences from the template, in brief:
--   * Parcels are not ranked. Three controls (offer x land use x storm)
--     select one of 40 precomputed scenarios, and each stakeholder scores
--     every scenario on its own card of 2-4 metrics.
--   * The template's fixed four weight columns are replaced by
--     stakeholder_weights (one row per stakeholder x metric), because each
--     card has different metrics. Weights sum to 1.000 within a card.
--   * Scores attach to scenarios, not parcels: unit_metrics holds static
--     parcel facts, and scenario_metrics holds one raw value per scenario
--     x metric. v_candidate_evaluations scales and weights those values.
--   * Stakeholders are never combined into one score.
--
-- DDL plus fixed lookups and seeds only (tiers, scenarios, metrics,
-- stakeholders, default weights). Data loading happens in later scripts.
-- Re-runnable: drops and rebuilds schema sdss. Staging is untouched.
-- All geometry: EPSG:2263 (NAD83 / New York Long Island, ftUS).
-- =====================================================================

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS postgis;
DROP SCHEMA IF EXISTS sdss CASCADE;
CREATE SCHEMA sdss;
SET search_path TO sdss, public;

-- ---------------------------------------------------------------------
-- Study areas: program area (where buyouts are offered) and simulation
-- area (the GRASS catchment). Not in the template; added because the
-- two areas differ in this project.
-- ---------------------------------------------------------------------
CREATE TABLE study_area (
    area_id    VARCHAR(20) PRIMARY KEY,
    area_type  VARCHAR(12) NOT NULL UNIQUE CHECK (area_type IN ('program', 'simulation')),
    method     TEXT,
    geom       geometry(MultiPolygon, 2263) NOT NULL,
    area_km2   NUMERIC(8, 3) GENERATED ALWAYS AS ((ST_Area(geom) / 10763910.4167)::numeric(8, 3)) STORED
);
CREATE INDEX idx_study_area_geom ON study_area USING GIST (geom);

-- ---------------------------------------------------------------------
-- 1. Spatial units (template entity 1): MapPLUTO tax lots keyed by BBL.
--    length_ft dropped: no linear units in this project.
-- ---------------------------------------------------------------------
CREATE TABLE spatial_units (
    unit_id      VARCHAR(10) PRIMARY KEY CHECK (unit_id ~ '^[1-5][0-9]{9}$'),  -- 10-digit BBL
    unit_name    VARCHAR(100),                                                 -- address
    unit_type    VARCHAR(30) NOT NULL DEFAULT 'parcel' CHECK (unit_type = 'parcel'),
    borough_code VARCHAR(2)  NOT NULL DEFAULT 'QN',
    area_sqft    NUMERIC(14, 2),
    geom         geometry(MultiPolygon, 2263) NOT NULL
);
CREATE INDEX idx_spatial_units_geom ON spatial_units USING GIST (geom);

-- ---------------------------------------------------------------------
-- ACS 2020-2024 B25032 tenure by units in structure, per 2020 tract.
-- 1-unit = detached + attached. Shares are derived; MOEs kept for the
-- data-limitations section.
-- ---------------------------------------------------------------------
CREATE TABLE tract_tenure (
    bct2020          VARCHAR(7)  PRIMARY KEY,          -- borough code + 6-digit tract, as in MapPLUTO
    geoid            VARCHAR(11) NOT NULL UNIQUE,      -- state+county+tract
    owner_1u         NUMERIC NOT NULL, renter_1u     NUMERIC NOT NULL, renter_1u_moe   NUMERIC,
    owner_2u         NUMERIC NOT NULL, renter_2u     NUMERIC NOT NULL, renter_2u_moe   NUMERIC,
    owner_3_4u       NUMERIC NOT NULL, renter_3_4u   NUMERIC NOT NULL, renter_3_4u_moe NUMERIC,
    owner_5p         NUMERIC NOT NULL, renter_5p     NUMERIC NOT NULL, renter_5p_moe   NUMERIC,   -- 5+ units (rent-pressure metric)
    owner_total      NUMERIC NOT NULL, renter_total  NUMERIC NOT NULL,                           -- fallback when a size class is empty
    renter_share_1u   NUMERIC GENERATED ALWAYS AS (renter_1u    / NULLIF(owner_1u    + renter_1u,    0)) STORED,
    renter_share_2u   NUMERIC GENERATED ALWAYS AS (renter_2u    / NULLIF(owner_2u    + renter_2u,    0)) STORED,
    renter_share_3_4u NUMERIC GENERATED ALWAYS AS (renter_3_4u  / NULLIF(owner_3_4u  + renter_3_4u,  0)) STORED,
    renter_share_5p   NUMERIC GENERATED ALWAYS AS (renter_5p    / NULLIF(owner_5p    + renter_5p,    0)) STORED,
    renter_share_all  NUMERIC GENERATED ALWAYS AS (renter_total / NULLIF(owner_total + renter_total, 0)) STORED
);

-- ---------------------------------------------------------------------
-- 2. Feasibility constraints (template entity 2): the eligibility mask.
--    Kept: is_legally_eligible (program rule: 1-4 units, eligible
--    building class, not a condominium lot).
--    Added: in_program_area, is_flood_eligible, elig_tier, is_eligible.
--    Dropped: is_physically_viable (homes already exist; no physical
--    screen), clearance_violation and active_yard_conflict (no hydrant,
--    transit or industrial-yard buffers apply to residential buyouts).
-- ---------------------------------------------------------------------
CREATE TABLE feasibility_constraints (
    constraint_id       SERIAL PRIMARY KEY,
    unit_id             VARCHAR(10) NOT NULL UNIQUE REFERENCES spatial_units (unit_id) ON DELETE CASCADE,
    in_program_area     BOOLEAN NOT NULL DEFAULT FALSE,
    is_legally_eligible BOOLEAN NOT NULL DEFAULT FALSE,
    is_flood_eligible   BOOLEAN NOT NULL DEFAULT FALSE,
    elig_tier           VARCHAR(12) CHECK (elig_tier IN ('mod_deep', 'mod_nuis', 'ext_deep')),
    is_eligible         BOOLEAN GENERATED ALWAYS AS (in_program_area AND is_legally_eligible AND is_flood_eligible) STORED,
    exclusion_reason    TEXT,
    CONSTRAINT chk_tier_matches_flag CHECK ((elig_tier IS NOT NULL) = is_flood_eligible)
);
CREATE INDEX idx_constraints_eligible ON feasibility_constraints (is_eligible);

-- ---------------------------------------------------------------------
-- 3. Unit metrics (template entity 3): static parcel facts.
--    Kept: raw_property_valuation (DOF FY2027 final market value, the
--    FMV proxy), raw_permeability (pervious share of lot, 2017 land cover).
--    Dropped: curb, transit and network columns (no mobility criteria),
--    and the four score_* columns (scores attach to scenarios here).
--    Risk levels: 0 = not mapped, 1 = Nuisance, 2 = Deep and Contiguous.
-- ---------------------------------------------------------------------
CREATE TABLE unit_metrics (
    metric_record_id       SERIAL PRIMARY KEY,
    unit_id                VARCHAR(10) NOT NULL UNIQUE REFERENCES spatial_units (unit_id) ON DELETE CASCADE,
    units_res              INTEGER CHECK (units_res >= 0),
    bldg_class             VARCHAR(3),
    year_built             INTEGER,
    zone_dist1             VARCHAR(15),
    bct2020                VARCHAR(7) REFERENCES tract_tenure (bct2020),
    raw_property_valuation NUMERIC(14, 2) CHECK (raw_property_valuation >= 0),
    raw_permeability       NUMERIC(5, 4) CHECK (raw_permeability BETWEEN 0 AND 1),
    f_mod_nuis             NUMERIC(5, 4) CHECK (f_mod_nuis BETWEEN 0 AND 1),   -- share of lot area
    f_mod_deep             NUMERIC(5, 4) CHECK (f_mod_deep BETWEEN 0 AND 1),
    f_ext_nuis             NUMERIC(5, 4) CHECK (f_ext_nuis BETWEEN 0 AND 1),
    f_ext_deep             NUMERIC(5, 4) CHECK (f_ext_deep BETWEEN 0 AND 1),
    risk_moderate          SMALLINT CHECK (risk_moderate BETWEEN 0 AND 2),
    risk_extreme           SMALLINT CHECK (risk_extreme  BETWEEN 0 AND 2),
    renter_hh              NUMERIC(8, 3) CHECK (renter_hh >= 0),             -- expected value: units x tract share
    owner_hh               NUMERIC(8, 3) CHECK (owner_hh  >= 0),
    stab_flag              BOOLEAN NOT NULL DEFAULT FALSE,                    -- built before 1974 with 6+ units
    willingness            NUMERIC(9, 8) CHECK (willingness BETWEEN 0 AND 1), -- fixed-seed draw, eligible lots only
    last_computed          TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);
CREATE INDEX idx_metrics_bct ON unit_metrics (bct2020);

-- ---------------------------------------------------------------------
-- Scenario controls (fixed lookups) and the hydrology run register
-- ---------------------------------------------------------------------
CREATE TABLE offer_tier (
    offer_id SMALLINT PRIMARY KEY,
    premium  NUMERIC(4, 3) NOT NULL UNIQUE CHECK (premium BETWEEN 0 AND 0.15),
    label    VARCHAR(20) NOT NULL
);
INSERT INTO offer_tier VALUES (1, 0.000, 'FMV'), (2, 0.050, 'FMV +5%'), (3, 0.100, 'FMV +10%'), (4, 0.150, 'FMV +15%');

CREATE TABLE land_tier (
    land_id       SMALLINT PRIMARY KEY,
    replace_share NUMERIC(3, 2) NOT NULL UNIQUE CHECK (replace_share BETWEEN 0 AND 1),
    label         VARCHAR(30) NOT NULL
);
INSERT INTO land_tier VALUES (1, 0.00, '0% replacement'), (2, 0.25, '25% replacement'), (3, 0.50, '50% replacement'),
                             (4, 0.75, '75% replacement'), (5, 1.00, '100% replacement');

CREATE TABLE storm (
    storm_id  SMALLINT PRIMARY KEY,
    name      VARCHAR(20) NOT NULL UNIQUE,
    in_per_hr NUMERIC(4, 2) NOT NULL,
    mm_per_hr NUMERIC(5, 1) NOT NULL,
    dep_layer VARCHAR(30) NOT NULL
);
INSERT INTO storm VALUES (1, 'Moderate', 2.13, 54.1, 'dep_moderate'), (2, 'Extreme', 3.66, 93.0, 'dep_extreme');

-- One row per GRASS r.sim.water run. Baselines have no offer or land tier.
CREATE TABLE hydro_run (
    run_id       SERIAL PRIMARY KEY,
    offer_id     SMALLINT REFERENCES offer_tier (offer_id),
    land_id      SMALLINT REFERENCES land_tier (land_id),
    storm_id     SMALLINT NOT NULL REFERENCES storm (storm_id),
    is_baseline  BOOLEAN NOT NULL,
    seed         INTEGER NOT NULL,
    nwalkers     BIGINT,
    niterations  INTEGER,
    runtime_s    NUMERIC(10, 1),
    raster_name  VARCHAR(60),
    wms_layer    VARCHAR(60),
    created_at   TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT chk_baseline_shape CHECK (is_baseline = (offer_id IS NULL AND land_id IS NULL)),
    CONSTRAINT uq_hydro_run UNIQUE NULLS NOT DISTINCT (offer_id, land_id, storm_id, seed)
);

-- 40 scenarios = 4 offers x 5 land tiers x 2 storms. hydro_run_id is set
-- by the pipeline; 100% replacement scenarios point to the baseline run.
CREATE TABLE scenario (
    scenario_id  SMALLINT PRIMARY KEY,
    offer_id     SMALLINT NOT NULL REFERENCES offer_tier (offer_id),
    land_id      SMALLINT NOT NULL REFERENCES land_tier (land_id),
    storm_id     SMALLINT NOT NULL REFERENCES storm (storm_id),
    hydro_run_id INTEGER REFERENCES hydro_run (run_id),
    CONSTRAINT uq_scenario_controls UNIQUE (offer_id, land_id, storm_id)
);
INSERT INTO scenario (scenario_id, offer_id, land_id, storm_id)
SELECT row_number() OVER (ORDER BY s.storm_id, o.offer_id, l.land_id), o.offer_id, l.land_id, s.storm_id
FROM offer_tier o CROSS JOIN land_tier l CROSS JOIN storm s;

-- ---------------------------------------------------------------------
-- Model outputs from the offline pipeline (tables, not views: they come
-- from the participation draw and GRASS runs, not from SQL).
-- ---------------------------------------------------------------------
-- End use of each acquired parcel, per acquisition set x land tier (20 configs)
CREATE TABLE parcel_config (
    offer_id SMALLINT NOT NULL REFERENCES offer_tier (offer_id),
    land_id  SMALLINT NOT NULL REFERENCES land_tier (land_id),
    unit_id  VARCHAR(10) NOT NULL REFERENCES spatial_units (unit_id) ON DELETE CASCADE,
    end_use  VARCHAR(12) NOT NULL CHECK (end_use IN ('green_blue', 'housing')),
    PRIMARY KEY (offer_id, land_id, unit_id)
);

-- Status of each modeled parcel in each scenario
CREATE TABLE parcel_scenario (
    scenario_id  SMALLINT NOT NULL REFERENCES scenario (scenario_id) ON DELETE CASCADE,
    unit_id      VARCHAR(10) NOT NULL REFERENCES spatial_units (unit_id) ON DELETE CASCADE,
    status       VARCHAR(20) NOT NULL CHECK (status IN ('acquired_green_blue', 'acquired_housing', 'remaining')),
    risk_before  SMALLINT CHECK (risk_before BETWEEN 0 AND 2),   -- DEP level for the scenario's storm
    risk_after   SMALLINT CHECK (risk_after  BETWEEN 0 AND 2),   -- after the reclassification rule
    base_depth_m NUMERIC(8, 4),                                  -- parcel mean, simulated baseline
    scen_depth_m NUMERIC(8, 4),                                  -- parcel mean, this scenario
    pct_change   NUMERIC(8, 4),
    PRIMARY KEY (scenario_id, unit_id),
    CONSTRAINT chk_risk_not_raised CHECK (risk_after <= risk_before)
);
CREATE INDEX idx_parcel_scenario_unit ON parcel_scenario (unit_id);
CREATE INDEX idx_parcel_scenario_status ON parcel_scenario (scenario_id, status);

-- ---------------------------------------------------------------------
-- Metrics and their per-scenario values. Direction is NOT stored here:
-- the same quantity can be good for one stakeholder and bad for another
-- (households relocated: + for MOCEJ, - for remaining residents).
-- ---------------------------------------------------------------------
CREATE TABLE metric (
    metric_id   VARCHAR(30) PRIMARY KEY,
    metric_name VARCHAR(100) NOT NULL,
    unit_label  VARCHAR(40),
    definition  TEXT NOT NULL
);
INSERT INTO metric VALUES
 ('acq_cost',              'Acquisition cost',                              'USD',                  'Sum of offers on acquired parcels: DOF market value x (1 + premium)'),
 ('hh_relocated',          'Households relocated out of flood risk',        'households',           'Owner plus renter households on acquired parcels'),
 ('green_blue_share',      'Share of acquired land in green/blue use',      'share',                'Green/blue lot area / acquired lot area'),
 ('green_blue_area',       'Green/blue area created',                       'sq ft',                'Lot area of acquired parcels assigned to green/blue use'),
 ('flood_depth_reduction', 'Simulated flood-depth reduction',               'set by hydrology test', 'Reduction from the simulated baseline; exact form set by the go/no-go test'),
 ('net_units',             'Net change in housing units',                   'units',                'Units replaced minus units acquired'),
 ('hh_remaining_deep',     'Households remaining in Deep flooding',         'households',           'Households on remaining parcels at Deep risk after reclassification, selected storm'),
 ('avg_payment',           'Average payment per selling household',         'USD',                  'Acquisition cost / acquired parcels (one selling owner each)'),
 ('owner_hh_selling',      'Owner households able to sell',                 'households',           'Acquired parcels (one selling owner each)'),
 ('renter_hh_displaced',   'Renter households displaced',                   'households (expected)', 'Renter households on acquired parcels'),
 ('units_replaced',        'Housing units replaced',                        'units',                'Units on acquired parcels assigned to housing (1:1 cap)'),
 ('renters_near_green',    'Remaining renters near new green/blue land',    'households (expected)', 'Renter households on remaining residential parcels within 200 m of new green/blue parcels, excluding likely rent-stabilized buildings'),
 ('renters_reduced_risk',  'Remaining renters with reduced flood risk',     'households (expected)', 'Renter households on remaining parcels whose risk level drops'),
 ('hh_reduced_risk',       'Remaining households with reduced flood risk',  'households',           'Households on remaining parcels whose risk level drops');

CREATE TABLE scenario_metrics (
    scenario_id SMALLINT NOT NULL REFERENCES scenario (scenario_id) ON DELETE CASCADE,
    metric_id   VARCHAR(30) NOT NULL REFERENCES metric (metric_id),
    raw_value   NUMERIC NOT NULL,
    computed_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (scenario_id, metric_id)
);

-- ---------------------------------------------------------------------
-- 4. Stakeholder profiles and weights (template entity 4)
-- ---------------------------------------------------------------------
CREATE TABLE stakeholder_profiles (
    profile_id   VARCHAR(30) PRIMARY KEY,
    profile_name VARCHAR(100) NOT NULL,
    description  TEXT
);
INSERT INTO stakeholder_profiles VALUES
 ('mocej',      'MOCEJ',                'Program lead; resilient end uses, relocation out of high risk, economical program'),
 ('dep',        'DEP',                  'Maximize flood reduction; values green/blue land directly'),
 ('hpd',        'HPD',                  'Minimize net housing loss; secondarily reduce severe exposure'),
 ('homeowners', 'High-risk homeowners', 'Generous offers and the ability to sell'),
 ('renters',    'Renters',              'Avoid displacement; mixed exposure to green/blue land'),
 ('remaining',  'Remaining residents',  'Flood resilience and amenities; loss of neighbors');

CREATE TABLE stakeholder_weights (
    profile_id     VARCHAR(30) NOT NULL REFERENCES stakeholder_profiles (profile_id) ON DELETE CASCADE,
    metric_id      VARCHAR(30) NOT NULL REFERENCES metric (metric_id),
    direction      SMALLINT NOT NULL CHECK (direction IN (1, -1)),    -- 1 = more is better, -1 = more is worse
    tier           CHAR(1) NOT NULL CHECK (tier IN ('P', 'S')),       -- primary counts 2x secondary
    default_weight NUMERIC(4, 3) NOT NULL CHECK (default_weight > 0 AND default_weight <= 1),
    source_note    TEXT,
    PRIMARY KEY (profile_id, metric_id)
);

-- Weights must sum to 1.000 within each stakeholder. A CHECK cannot span
-- rows, so a deferred constraint trigger checks each touched profile at
-- commit (multi-row edits inside one transaction are allowed).
CREATE FUNCTION fn_check_weight_sum() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    p TEXT;
    s NUMERIC;
BEGIN
    FOR p IN
        SELECT DISTINCT x FROM (VALUES
            (CASE WHEN TG_OP <> 'INSERT' THEN OLD.profile_id END),
            (CASE WHEN TG_OP <> 'DELETE' THEN NEW.profile_id END)) v(x)
        WHERE x IS NOT NULL
    LOOP
        SELECT sum(default_weight) INTO s FROM sdss.stakeholder_weights WHERE profile_id = p;
        IF s IS NOT NULL AND abs(s - 1.000) > 0.0005 THEN
            RAISE EXCEPTION USING ERRCODE = 'check_violation',
                MESSAGE = format('weights for stakeholder %s sum to %s, not 1.000', p, s);
        END IF;
    END LOOP;
    RETURN NULL;
END $$;

CREATE CONSTRAINT TRIGGER trg_weights_sum_to_one
    AFTER INSERT OR UPDATE OR DELETE ON stakeholder_weights
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION fn_check_weight_sum();

-- Default weights: primary = 2 x secondary, normalized within each card
INSERT INTO stakeholder_weights VALUES
 ('mocej',      'hh_relocated',          1, 'P', 0.400, 'Resilient Acquisitions Framework: stated purpose is leaving high-risk homes'),
 ('mocej',      'green_blue_share',      1, 'P', 0.400, 'Framework end-use rules: resilient infrastructure or open space; housing only in limited cases'),
 ('mocej',      'acq_cost',             -1, 'S', 0.200, 'Funding is a constraint on the program, not its purpose'),
 ('dep',        'flood_depth_reduction', 1, 'P', 0.667, 'Agency goal of maximizing flood reduction'),
 ('dep',        'green_blue_area',       1, 'S', 0.333, 'Green infrastructure program tracks area-based progress'),
 ('hpd',        'net_units',             1, 'P', 0.667, 'Housing preservation mandate: unit preservation first'),
 ('hpd',        'hh_remaining_deep',    -1, 'S', 0.333, 'Severe exposure reduction second'),
 ('homeowners', 'avg_payment',           1, 'P', 0.667, 'Concern is offer generosity'),
 ('homeowners', 'owner_hh_selling',      1, 'S', 0.333, 'Opportunity to sell'),
 ('renters',    'renter_hh_displaced',  -1, 'P', 0.400, 'Displacement is the direct harm'),
 ('renters',    'units_replaced',        1, 'S', 0.200, 'Replacement housing offsets displacement'),
 ('renters',    'renters_near_green',   -1, 'S', 0.200, 'Green-gentrification rent pressure (proximity proxy)'),
 ('renters',    'renters_reduced_risk',  1, 'S', 0.200, 'Remaining renters benefit from reduced flooding'),
 ('remaining',  'hh_reduced_risk',       1, 'P', 0.400, 'Flood resilience first'),
 ('remaining',  'green_blue_area',       1, 'P', 0.400, 'Amenities and open space'),
 ('remaining',  'hh_relocated',         -1, 'S', 0.200, 'Loss of neighbors (households leaving the neighborhood)');

-- ---------------------------------------------------------------------
-- 5. Scenario results (template entity 5)
-- Scaling runs across the 20 scenarios that share a storm, so a card's
-- best scenario is chosen among policy settings for the same storm
-- (the storm is a planning condition, not a policy lever).
-- ---------------------------------------------------------------------
CREATE VIEW v_metric_range AS
SELECT s.storm_id, sm.metric_id,
       min(sm.raw_value) AS min_value,
       max(sm.raw_value) AS max_value,
       count(*)          AS n_scenarios
FROM scenario_metrics sm
JOIN scenario s USING (scenario_id)
GROUP BY s.storm_id, sm.metric_id;

CREATE VIEW v_candidate_evaluations AS
WITH scaled AS (           -- 0-1 value per scenario x stakeholder x metric (Guide 4.1 and 4.2)
    SELECT sm.scenario_id, s.storm_id, w.profile_id, w.metric_id, w.default_weight,
           CASE WHEN r.max_value = r.min_value THEN 0     -- constant metric: no effect after rescaling
                WHEN w.direction = 1 THEN (sm.raw_value - r.min_value) / (r.max_value - r.min_value)
                ELSE                      (r.max_value - sm.raw_value) / (r.max_value - r.min_value)
           END AS v
    FROM scenario_metrics sm
    JOIN scenario s            USING (scenario_id)
    JOIN v_metric_range r      ON r.storm_id = s.storm_id AND r.metric_id = sm.metric_id
    JOIN stakeholder_weights w ON w.metric_id = sm.metric_id
),
card AS (                  -- weighted linear combination within each card (Guide 4.3)
    SELECT scenario_id, storm_id, profile_id, sum(default_weight * v) AS wlc
    FROM scaled
    GROUP BY scenario_id, storm_id, profile_id
),
rescaled AS (              -- best scenario on each card = 100, worst = 0
    SELECT c.*,
           CASE WHEN max(wlc) OVER g = min(wlc) OVER g THEN 100
                ELSE 100 * (wlc - min(wlc) OVER g) / (max(wlc) OVER g - min(wlc) OVER g)
           END AS score
    FROM card c
    WINDOW g AS (PARTITION BY profile_id, storm_id)
)
SELECT r.scenario_id, s.offer_id, s.land_id, s.storm_id,
       r.profile_id, p.profile_name,
       round(r.wlc, 4)   AS wlc_raw,
       round(r.score, 1) AS score,
       (r.score = max(r.score) OVER (PARTITION BY r.profile_id, r.storm_id)) AS is_preferred
FROM rescaled r
JOIN scenario s             USING (scenario_id)
JOIN stakeholder_profiles p USING (profile_id);
