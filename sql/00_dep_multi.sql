-- DEP parts load as Polygon; convert to MultiPolygon so repaired geometries fit
ALTER TABLE staging.dep_moderate ALTER COLUMN geom TYPE geometry(MultiPolygon,2263) USING ST_Multi(geom);
ALTER TABLE staging.dep_extreme  ALTER COLUMN geom TYPE geometry(MultiPolygon,2263) USING ST_Multi(geom);
