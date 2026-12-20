-- =====================================================================
-- 04_participation_landuse.sql  ·  who sells, and what acquired land becomes
-- 1. Fixed-seed random willingness for each eligible lot
-- 2. Logistic acceptance probability by eligibility tier and offer tier
-- 3. parcel_config: green/blue vs replacement housing for the 20
--    offer x land-use combinations
-- Re-runnable. Needs 02_schema.sql and 03_populate_units.sql first.
-- =====================================================================
\set ON_ERROR_STOP on
SET client_min_messages = warning;
SET search_path TO sdss, public;
\set seed 'kissena-2026'

BEGIN;

-- ---------------------------------------------------------------------
-- Participation anchors (stated assumptions) and the logistic curve
-- p(x) = 1 / (1 + exp(-(a + b x))), x = offer premium (0 to 0.15),
-- passing through p_fmv at x = 0 and p_plus15 at x = 0.15.
-- ---------------------------------------------------------------------
DROP VIEW  IF EXISTS v_acceptance;
DROP TABLE IF EXISTS participation_tier;
CREATE TABLE participation_tier (
    elig_tier VARCHAR(12) PRIMARY KEY CHECK (elig_tier IN ('mod_deep', 'mod_nuis', 'ext_deep')),
    risk_rank SMALLINT NOT NULL UNIQUE,             -- 1 = lowest risk (gets replacement housing first)
    p_fmv     NUMERIC(5, 4) NOT NULL CHECK (p_fmv    > 0 AND p_fmv    < 1),
    p_plus15  NUMERIC(5, 4) NOT NULL CHECK (p_plus15 > 0 AND p_plus15 < 1),
    intercept NUMERIC GENERATED ALWAYS AS (ln(p_fmv / (1 - p_fmv))) STORED,
    slope     NUMERIC GENERATED ALWAYS AS ((ln(p_plus15 / (1 - p_plus15)) - ln(p_fmv / (1 - p_fmv))) / 0.15) STORED
);
INSERT INTO participation_tier (elig_tier, risk_rank, p_fmv, p_plus15) VALUES
    ('ext_deep', 1, 0.0500, 0.0750),
    ('mod_nuis', 2, 0.1000, 0.1500),
    ('mod_deep', 3, 0.2000, 0.3000);

-- ---------------------------------------------------------------------
-- 1. Willingness: a fixed-seed pseudo-random uniform draw per lot.
-- Derived from md5(seed || BBL), so it is identical on any machine and
-- does not depend on row order (unlike setseed() + random()).
-- ---------------------------------------------------------------------
UPDATE unit_metrics m
SET willingness = NULL;

UPDATE unit_metrics m
SET willingness = round((('x' || substr(md5(:'seed' || '|' || m.unit_id), 1, 8))::bit(32)::bigint / 4294967296.0)::numeric, 8)
FROM feasibility_constraints c
WHERE c.unit_id = m.unit_id AND c.is_eligible;

-- ---------------------------------------------------------------------
-- 2. Acceptance probability and sale decision, per lot and offer tier
-- ---------------------------------------------------------------------
CREATE VIEW v_acceptance AS
SELECT c.unit_id, c.elig_tier, o.offer_id, o.premium, m.willingness, m.units_res,
       round(1 / (1 + exp(-(t.intercept + t.slope * o.premium))), 4) AS p_accept,
       (m.willingness < 1 / (1 + exp(-(t.intercept + t.slope * o.premium)))) AS sells
FROM feasibility_constraints c
JOIN unit_metrics m       USING (unit_id)
JOIN participation_tier t USING (elig_tier)
CROSS JOIN offer_tier o
WHERE c.is_eligible;

-- ---------------------------------------------------------------------
-- 3. Land-use assignment for each offer tier x land-use tier
-- Acquired lots are ranked from lowest to highest risk: by tier
-- (Extreme Deep only, Moderate Nuisance, Moderate Deep), then within a
-- tier by the smaller share of the lot under its qualifying category,
-- then by BBL. Housing fills that order while cumulative units stay at
-- or below replace_share x acquired units; the rest is green/blue.
-- ---------------------------------------------------------------------
DELETE FROM parcel_config;

INSERT INTO parcel_config (offer_id, land_id, unit_id, end_use)
WITH acquired AS (
    SELECT a.offer_id, a.unit_id, a.units_res, t.risk_rank,
           CASE a.elig_tier WHEN 'mod_deep' THEN m.f_mod_deep
                            WHEN 'mod_nuis' THEN m.f_mod_nuis
                            ELSE m.f_ext_deep END AS tier_share
    FROM v_acceptance a
    JOIN participation_tier t USING (elig_tier)
    JOIN unit_metrics m       USING (unit_id)
    WHERE a.sells
),
ranked AS (
    SELECT q.*,
           sum(units_res) OVER (PARTITION BY offer_id ORDER BY risk_rank, tier_share, unit_id
                                ROWS UNBOUNDED PRECEDING) AS cum_units,
           sum(units_res) OVER (PARTITION BY offer_id) AS total_units
    FROM acquired q
)
SELECT r.offer_id, l.land_id, r.unit_id,
       CASE WHEN r.cum_units <= l.replace_share * r.total_units THEN 'housing' ELSE 'green_blue' END
FROM ranked r CROSS JOIN land_tier l;

COMMIT;
ANALYZE parcel_config;

-- =====================================================================
-- Reports
-- =====================================================================
\echo '== Logistic curve: acceptance probability by tier and offer (check against the anchors)'
SELECT t.elig_tier, round(t.slope, 3) AS slope,
       max(a.p_accept) FILTER (WHERE a.offer_id = 1) AS fmv,
       max(a.p_accept) FILTER (WHERE a.offer_id = 2) AS plus5,
       max(a.p_accept) FILTER (WHERE a.offer_id = 3) AS plus10,
       max(a.p_accept) FILTER (WHERE a.offer_id = 4) AS plus15
FROM participation_tier t JOIN v_acceptance a USING (elig_tier)
GROUP BY t.elig_tier, t.slope, t.risk_rank ORDER BY t.risk_rank;

\echo '== Acquisitions by tier and offer: drawn vs expected (sum of probabilities)'
SELECT a.offer_id, o.label, a.elig_tier,
       count(*) FILTER (WHERE a.sells) AS acquired,
       round(sum(a.p_accept), 1)       AS expected,
       sum(a.units_res) FILTER (WHERE a.sells) AS units
FROM v_acceptance a JOIN offer_tier o USING (offer_id)
GROUP BY a.offer_id, o.label, a.elig_tier
ORDER BY a.offer_id, a.elig_tier;

\echo '== Nesting check: lots that sell at a lower offer but not a higher one (should be 0)'
SELECT count(*) AS violations
FROM v_acceptance lo JOIN v_acceptance hi
  ON hi.unit_id = lo.unit_id AND hi.offer_id = lo.offer_id + 1
WHERE lo.sells AND NOT hi.sells;

\echo '== Configurations: housing units vs target, by offer and land-use tier'
SELECT p.offer_id, l.land_id, l.replace_share,
       count(*) AS acquired_lots,
       sum(m.units_res) AS acquired_units,
       round(l.replace_share * sum(m.units_res), 1) AS target_units,
       coalesce(sum(m.units_res) FILTER (WHERE p.end_use = 'housing'), 0) AS housing_units,
       count(*) FILTER (WHERE p.end_use = 'green_blue') AS green_blue_lots,
       round(sum(s.area_sqft) FILTER (WHERE p.end_use = 'green_blue')) AS green_blue_sqft
FROM parcel_config p
JOIN land_tier l     USING (land_id)
JOIN unit_metrics m  USING (unit_id)
JOIN spatial_units s USING (unit_id)
GROUP BY p.offer_id, l.land_id, l.replace_share
ORDER BY p.offer_id, l.land_id;

\echo '== Reproducibility fingerprint: md5 of each acquisition set (identical on every rerun)'
SELECT offer_id, count(*) AS lots,
       md5(string_agg(unit_id, ',' ORDER BY unit_id)) AS fingerprint
FROM v_acceptance WHERE sells
GROUP BY offer_id ORDER BY offer_id;
