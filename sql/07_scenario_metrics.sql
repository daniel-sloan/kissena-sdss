-- =====================================================================
-- 07_scenario_metrics.sql  ·  Kissena SDSS (kissena_sdss)
-- Parcel status and risk reclassification for all 40 scenarios, then
-- the 14 scorecard metrics. Re-runnable. Run after 07_hydro_batch.sh
-- has registered all runs and linked scenario.hydro_run_id.
--   psql -d kissena_sdss -f sql/07_scenario_metrics.sql
-- =====================================================================
\set ON_ERROR_STOP on
SET search_path = sdss, public;

-- Preconditions: every scenario linked to a run, one hmax across runs
DO $$
DECLARE n_unlinked INT; n_hmax INT;
BEGIN
    SELECT count(*) INTO n_unlinked FROM scenario WHERE hydro_run_id IS NULL;
    IF n_unlinked > 0 THEN
        RAISE EXCEPTION '% scenarios have no hydro run; finish or relink the batch first', n_unlinked;
    END IF;
    SELECT count(DISTINCT h.hmax_m) INTO n_hmax
    FROM scenario s JOIN hydro_run h ON h.run_id = s.hydro_run_id;
    IF n_hmax <> 1 THEN
        RAISE EXCEPTION 'linked runs use % different hmax values; expected 1', n_hmax;
    END IF;
END $$;

BEGIN;

-- ---------------------------------------------------------------------
-- Schema amendments (symmetric rule; net metrics with gross counts)
-- ---------------------------------------------------------------------
ALTER TABLE parcel_scenario DROP CONSTRAINT IF EXISTS chk_risk_not_raised;
ALTER TABLE scenario_metrics ADD COLUMN IF NOT EXISTS gross_lower  NUMERIC;  -- flood metrics: households (or m³) better off
ALTER TABLE scenario_metrics ADD COLUMN IF NOT EXISTS gross_higher NUMERIC;  -- flood metrics: households (or m³) worse off

UPDATE metric SET unit_label = 'm³',
       definition = 'Net reduction in floodwater volume on remaining parcels: sum of (baseline - scenario) parcel-mean depth x parcel area in the 4 m grid'
 WHERE metric_id = 'flood_depth_reduction';
UPDATE metric SET metric_name = 'Remaining households with reduced simulated flooding (net)',
       definition = 'Households on remaining parcels whose simulated depth falls by 40% or more, minus those whose depth rises by 40% or more (deeper state at least 4 in), regardless of DEP level'
 WHERE metric_id = 'hh_reduced_risk';
UPDATE metric SET metric_name = 'Remaining renters with reduced simulated flooding (net)',
       definition = 'Renter households on remaining parcels whose simulated depth falls by 40% or more, minus those whose depth rises by 40% or more (deeper state at least 4 in), regardless of DEP level'
 WHERE metric_id = 'renters_reduced_risk';

-- Scaling reference: min-max over the storm's 20 scenarios by default;
-- 'zero_to_baseline' scales from 0 to the storm's baseline (100%
-- replacement) value, so a small spread stays small after scaling.
ALTER TABLE metric ADD COLUMN IF NOT EXISTS scale_ref VARCHAR(20) NOT NULL DEFAULT 'minmax'
    CHECK (scale_ref IN ('minmax', 'zero_to_baseline'));
UPDATE metric SET scale_ref = CASE WHEN metric_id = 'hh_remaining_deep' THEN 'zero_to_baseline' ELSE 'minmax' END;

CREATE OR REPLACE VIEW v_metric_range AS
SELECT s.storm_id, sm.metric_id,
       CASE WHEN k.scale_ref = 'zero_to_baseline' THEN 0::numeric ELSE min(sm.raw_value) END AS min_value,
       CASE WHEN k.scale_ref = 'zero_to_baseline' THEN max(sm.raw_value) FILTER (WHERE s.land_id = 5)
            ELSE max(sm.raw_value) END AS max_value,
       count(*) AS n_scenarios
FROM scenario_metrics sm
JOIN scenario s USING (scenario_id)
JOIN metric k   USING (metric_id)
GROUP BY s.storm_id, sm.metric_id, k.scale_ref;
UPDATE metric SET
       definition = 'Households at Deep risk after reclassification, selected storm: remaining parcels plus new replacement housing (one household per unit)'
 WHERE metric_id = 'hh_remaining_deep';

-- ---------------------------------------------------------------------
-- 1. Parcel status and risk, per scenario
-- Baseline run for a storm = the run linked to its 100% replacement
-- scenarios (no conversion). Parcels with no 4 m cell keep their level.
-- ---------------------------------------------------------------------
DELETE FROM parcel_scenario;

CREATE TEMP TABLE base_run ON COMMIT DROP AS
SELECT DISTINCT storm_id, hydro_run_id AS run_id FROM scenario WHERE land_id = 5;

INSERT INTO parcel_scenario (scenario_id, unit_id, status, risk_before, risk_after,
                             base_depth_m, scen_depth_m, pct_change)
WITH sp AS (
    SELECT s.scenario_id, s.storm_id, u.unit_id,
           coalesce(CASE pc.end_use WHEN 'green_blue' THEN 'acquired_green_blue'
                                    WHEN 'housing'    THEN 'acquired_housing' END, 'remaining') AS status,
           CASE s.storm_id WHEN 1 THEN m.risk_moderate ELSE m.risk_extreme END AS risk_before,
           b.mean_depth_m AS b, c.mean_depth_m AS c
    FROM scenario s
    JOIN base_run br USING (storm_id)
    CROSS JOIN spatial_units u
    JOIN unit_metrics m USING (unit_id)
    LEFT JOIN parcel_config pc      ON pc.offer_id = s.offer_id AND pc.land_id = s.land_id AND pc.unit_id = u.unit_id
    LEFT JOIN hydro_parcel_depth b  ON b.run_id = br.run_id      AND b.unit_id = u.unit_id
    LEFT JOIN hydro_parcel_depth c  ON c.run_id = s.hydro_run_id AND c.unit_id = u.unit_id
)
SELECT scenario_id, unit_id, status, risk_before,
       CASE WHEN b IS NULL OR c IS NULL OR greatest(b, c) < 0.1016 THEN risk_before   -- 4 in floor
            WHEN c <= 0.6 * b THEN greatest(risk_before - 1, 0)                         -- down one level
            WHEN b <= 0.6 * c THEN least(risk_before + 1, 2)                            -- up one level
            ELSE risk_before END,
       b, c,
       CASE WHEN b > 0 THEN round((c - b) / b, 4) END
FROM sp;

-- ---------------------------------------------------------------------
-- 2. Metrics: one raw value per scenario x metric
-- ---------------------------------------------------------------------
DELETE FROM scenario_metrics;

-- Acquisition and land-use metrics (depend on offer and land tier only)
INSERT INTO scenario_metrics (scenario_id, metric_id, raw_value)
WITH a AS (
    SELECT s.scenario_id, s.offer_id,
           count(*)                                                                  AS lots,
           sum(m.raw_property_valuation * (1 + o.premium))                           AS cost,
           sum(m.owner_hh + m.renter_hh)                                             AS hh,
           sum(m.renter_hh)                                                          AS renters,
           sum(m.units_res)                                                          AS units,
           coalesce(sum(m.units_res) FILTER (WHERE pc.end_use = 'housing'), 0)       AS units_housing,
           sum(u.area_sqft)                                                          AS area,
           coalesce(sum(u.area_sqft) FILTER (WHERE pc.end_use = 'green_blue'), 0)    AS area_gb
    FROM scenario s
    JOIN offer_tier o    USING (offer_id)
    JOIN parcel_config pc ON pc.offer_id = s.offer_id AND pc.land_id = s.land_id
    JOIN unit_metrics m  ON m.unit_id = pc.unit_id
    JOIN spatial_units u ON u.unit_id = pc.unit_id
    GROUP BY s.scenario_id, s.offer_id
)
SELECT scenario_id, k, v FROM a, LATERAL (VALUES
    ('acq_cost',            cost),
    ('hh_relocated',        hh),
    ('green_blue_share',    area_gb / nullif(area, 0)),
    ('green_blue_area',     area_gb),
    ('net_units',           units_housing - units),
    ('avg_payment',         cost / lots),
    ('owner_hh_selling',    lots),
    ('renter_hh_displaced', renters),
    ('units_replaced',      units_housing)) x(k, v);

-- Remaining renters within 200 m (656.17 ft) of new green/blue lots,
-- excluding likely rent-stabilized buildings; computed per configuration
CREATE TEMP TABLE pos ON COMMIT DROP AS
SELECT unit_id, ST_PointOnSurface(geom) AS pt FROM spatial_units;
CREATE INDEX ON pos USING GIST (pt);
ANALYZE pos;

INSERT INTO scenario_metrics (scenario_id, metric_id, raw_value)
WITH near AS (                       -- distinct parcels near any green/blue lot of the configuration
    SELECT DISTINCT g.offer_id, g.land_id, p.unit_id
    FROM parcel_config g
    JOIN spatial_units gu USING (unit_id)
    JOIN pos p ON ST_DWithin(p.pt, gu.geom, 656.17)
    WHERE g.end_use = 'green_blue'
),
cfg AS (
    SELECT n.offer_id, n.land_id, sum(m.renter_hh) AS renters
    FROM near n
    JOIN unit_metrics m ON m.unit_id = n.unit_id AND m.units_res > 0 AND NOT m.stab_flag
    WHERE NOT EXISTS (SELECT 1 FROM parcel_config x                -- acquired lots are not "remaining"
                      WHERE x.offer_id = n.offer_id AND x.land_id = n.land_id AND x.unit_id = n.unit_id)
    GROUP BY n.offer_id, n.land_id
)
SELECT s.scenario_id, 'renters_near_green', coalesce(c.renters, 0)
FROM scenario s LEFT JOIN cfg c USING (offer_id, land_id);

-- Flood metrics, net with gross counts. Household metrics count depth
-- changes (symmetric 40% rule at the 4 in floor) on remaining lots,
-- whatever their DEP level; DEP levels are used only for the Deep count.
INSERT INTO scenario_metrics (scenario_id, metric_id, raw_value, gross_lower, gross_higher)
WITH ps AS (
    SELECT p.*, m.owner_hh + m.renter_hh AS hh, m.renter_hh, m.units_res,
           CASE WHEN p.base_depth_m IS NULL OR p.scen_depth_m IS NULL
                     OR greatest(p.base_depth_m, p.scen_depth_m) < 0.1016 THEN 0
                WHEN p.scen_depth_m <= 0.6 * p.base_depth_m THEN 1     -- depth down >= 40%
                WHEN p.base_depth_m <= 0.6 * p.scen_depth_m THEN -1    -- depth up >= 40%
                ELSE 0 END AS moved                                    -- by depth, not DEP level
    FROM parcel_scenario p JOIN unit_metrics m USING (unit_id)
),
vol AS (
    SELECT p.scenario_id, (p.base_depth_m - p.scen_depth_m) * d.n_cells * 16.0 AS dv   -- m³; 16 m² cells
    FROM parcel_scenario p
    JOIN scenario s USING (scenario_id)
    JOIN hydro_parcel_depth d ON d.run_id = s.hydro_run_id AND d.unit_id = p.unit_id
    WHERE p.status = 'remaining' AND p.base_depth_m IS NOT NULL AND p.scen_depth_m IS NOT NULL
)
SELECT scenario_id, 'hh_reduced_risk',
       coalesce(sum(hh * moved), 0),
       coalesce(sum(hh) FILTER (WHERE moved = 1), 0), coalesce(sum(hh) FILTER (WHERE moved = -1), 0)
FROM ps WHERE status = 'remaining' GROUP BY scenario_id
UNION ALL
SELECT scenario_id, 'renters_reduced_risk',
       coalesce(sum(renter_hh * moved), 0),
       coalesce(sum(renter_hh) FILTER (WHERE moved = 1), 0), coalesce(sum(renter_hh) FILTER (WHERE moved = -1), 0)
FROM ps WHERE status = 'remaining' GROUP BY scenario_id
UNION ALL
SELECT scenario_id, 'hh_remaining_deep',
       coalesce(sum(CASE WHEN status = 'remaining' THEN hh ELSE units_res END)
                FILTER (WHERE risk_after = 2 AND status <> 'acquired_green_blue'), 0),
       NULL, NULL
FROM ps GROUP BY scenario_id
UNION ALL
SELECT scenario_id, 'flood_depth_reduction',
       coalesce(sum(dv), 0),
       coalesce(sum(dv) FILTER (WHERE dv > 0), 0), coalesce(-sum(dv) FILTER (WHERE dv < 0), 0)
FROM vol GROUP BY scenario_id;

-- Every scenario has a value for every metric
DO $$
DECLARE n INT;
BEGIN
    SELECT count(*) INTO n FROM scenario s CROSS JOIN metric k
    WHERE NOT EXISTS (SELECT 1 FROM scenario_metrics sm WHERE sm.scenario_id = s.scenario_id AND sm.metric_id = k.metric_id);
    IF n > 0 THEN RAISE EXCEPTION '% scenario x metric values missing', n; END IF;
END $$;

COMMIT;
ANALYZE parcel_scenario;
ANALYZE scenario_metrics;

-- =====================================================================
-- Reports
-- =====================================================================
\echo '== Metric values by scenario (offer o, land tier l; storm 1 = Moderate, 2 = Extreme)'
SELECT s.storm_id AS st, s.offer_id AS o, s.land_id AS l,
       round(max(raw_value) FILTER (WHERE metric_id = 'acq_cost') / 1e6, 1)       AS cost_m,
       round(max(raw_value) FILTER (WHERE metric_id = 'hh_relocated'), 1)          AS hh_reloc,
       round(max(raw_value) FILTER (WHERE metric_id = 'green_blue_share'), 2)      AS gb_share,
       round(max(raw_value) FILTER (WHERE metric_id = 'green_blue_area'))          AS gb_sqft,
       round(max(raw_value) FILTER (WHERE metric_id = 'flood_depth_reduction'))    AS vol_m3,
       round(max(raw_value) FILTER (WHERE metric_id = 'net_units'))                AS net_units,
       round(max(raw_value) FILTER (WHERE metric_id = 'hh_remaining_deep'), 1)     AS hh_deep,
       round(max(raw_value) FILTER (WHERE metric_id = 'avg_payment') / 1e3)        AS pay_k,
       round(max(raw_value) FILTER (WHERE metric_id = 'owner_hh_selling'))         AS sellers,
       round(max(raw_value) FILTER (WHERE metric_id = 'renter_hh_displaced'), 1)   AS rent_disp,
       round(max(raw_value) FILTER (WHERE metric_id = 'units_replaced'))           AS units_rep,
       round(max(raw_value) FILTER (WHERE metric_id = 'renters_near_green'), 1)    AS rent_near,
       round(max(raw_value) FILTER (WHERE metric_id = 'renters_reduced_risk'), 1)  AS rent_net,
       round(max(raw_value) FILTER (WHERE metric_id = 'hh_reduced_risk'), 1)       AS hh_net
FROM scenario_metrics JOIN scenario s USING (scenario_id)
GROUP BY s.storm_id, s.offer_id, s.land_id ORDER BY 1, 2, 3;

\echo '== Flood metrics: net and gross (lower / higher risk; m³ reduced / added)'
SELECT s.storm_id AS st, s.offer_id AS o, s.land_id AS l, sm.metric_id,
       round(sm.raw_value, 1) AS net, round(sm.gross_lower, 1) AS lower, round(sm.gross_higher, 1) AS higher
FROM scenario_metrics sm JOIN scenario s USING (scenario_id)
WHERE sm.metric_id IN ('hh_reduced_risk', 'renters_reduced_risk', 'flood_depth_reduction')
ORDER BY sm.metric_id, 1, 2, 3;

\echo '== Check: 100% replacement scenarios equal the baseline on flood metrics (expect 0 rows)'
SELECT s.scenario_id, sm.metric_id, sm.raw_value, sm.gross_lower, sm.gross_higher
FROM scenario_metrics sm JOIN scenario s USING (scenario_id)
WHERE s.land_id = 5
  AND sm.metric_id IN ('hh_reduced_risk', 'renters_reduced_risk', 'flood_depth_reduction')
  AND (sm.raw_value <> 0 OR sm.gross_lower <> 0 OR sm.gross_higher <> 0);

\echo '== Check: 100% replacement scenarios have no green/blue land (expect 0 rows)'
SELECT s.scenario_id, sm.metric_id, sm.raw_value
FROM scenario_metrics sm JOIN scenario s USING (scenario_id)
WHERE s.land_id = 5 AND sm.metric_id IN ('green_blue_area', 'green_blue_share', 'renters_near_green')
  AND sm.raw_value <> 0;

\echo '== Scaling ranges within each storm (hh_remaining_deep: 0 to baseline; others: min-max)'
SELECT r.storm_id AS st, r.metric_id, round(r.min_value, 2) AS min, round(r.max_value, 2) AS max
FROM v_metric_range r ORDER BY r.metric_id, r.storm_id;

\echo '== Preferred scenarios under default weights (ties listed)'
SELECT storm_id AS st, profile_name,
       string_agg('o' || offer_id || '/l' || land_id, ', ' ORDER BY offer_id, land_id) AS preferred
FROM v_candidate_evaluations WHERE is_preferred
GROUP BY storm_id, profile_name ORDER BY storm_id, profile_name;

\echo '== Conflict check: stakeholders sharing a preferred scenario, by storm'
WITH p AS (SELECT DISTINCT storm_id, profile_id, scenario_id FROM v_candidate_evaluations WHERE is_preferred)
SELECT storm_id AS st, count(DISTINCT profile_id) AS stakeholders,
       count(DISTINCT scenario_id) AS distinct_preferred,
       (SELECT count(*) FROM (SELECT scenario_id FROM p p2 WHERE p2.storm_id = p.storm_id
                              GROUP BY scenario_id HAVING count(*) > 1) z) AS shared_scenarios
FROM p GROUP BY storm_id ORDER BY storm_id;
