SET client_min_messages = warning;
-- Trim citywide DEP parts to the study box, repair invalid geometries, report counts
\set box 'ST_Transform(ST_MakeEnvelope(-73.86,40.70,-73.68,40.80,4326),2263)'
DELETE FROM staging.dep_moderate WHERE NOT ST_Intersects(geom, :box);
DELETE FROM staging.dep_extreme  WHERE NOT ST_Intersects(geom, :box);
UPDATE staging.dep_moderate SET geom = ST_Multi(ST_CollectionExtract(ST_MakeValid(geom),3)) WHERE NOT ST_IsValid(geom);
UPDATE staging.dep_extreme  SET geom = ST_Multi(ST_CollectionExtract(ST_MakeValid(geom),3)) WHERE NOT ST_IsValid(geom);
UPDATE staging.pluto      SET geom = ST_Multi(ST_CollectionExtract(ST_MakeValid(geom),3)) WHERE NOT ST_IsValid(geom);
UPDATE staging.soil_polys SET geom = ST_Multi(ST_CollectionExtract(ST_MakeValid(geom),3)) WHERE NOT ST_IsValid(geom);
UPDATE staging.basin SET geom = ST_Multi(ST_CollectionExtract(ST_MakeValid(geom),3)) WHERE NOT ST_IsValid(geom);
ANALYZE;
SELECT 'pluto' AS layer, count(*) AS n, count(*) FILTER (WHERE NOT ST_IsValid(geom)) AS invalid, min(ST_SRID(geom)) AS srid FROM staging.pluto
UNION ALL SELECT 'dep_moderate', count(*), count(*) FILTER (WHERE NOT ST_IsValid(geom)), min(ST_SRID(geom)) FROM staging.dep_moderate
UNION ALL SELECT 'dep_extreme',  count(*), count(*) FILTER (WHERE NOT ST_IsValid(geom)), min(ST_SRID(geom)) FROM staging.dep_extreme
UNION ALL SELECT 'parks',        count(*), count(*) FILTER (WHERE NOT ST_IsValid(geom)), min(ST_SRID(geom)) FROM staging.parks
UNION ALL SELECT 'basin',        count(*), count(*) FILTER (WHERE NOT ST_IsValid(geom)), min(ST_SRID(geom)) FROM staging.basin
UNION ALL SELECT 'soil_polys',   count(*), count(*) FILTER (WHERE NOT ST_IsValid(geom)), min(ST_SRID(geom)) FROM staging.soil_polys
UNION ALL SELECT 'sr311',        count(*), count(*) FILTER (WHERE geom IS NULL), min(ST_SRID(geom)) FROM staging.sr311
UNION ALL SELECT 'soil_ratings', count(*), NULL, NULL FROM staging.soil_ratings
UNION ALL SELECT 'acs_b25032',   count(*), NULL, NULL FROM staging.acs_b25032
UNION ALL SELECT 'dof',          count(*), NULL, NULL FROM staging.dof;
SELECT round((ST_Area(ST_Union(geom))/10.7639/1e6)::numeric, 2) AS basin_km2 FROM staging.basin;
