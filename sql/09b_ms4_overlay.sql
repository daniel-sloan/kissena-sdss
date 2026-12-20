-- Kissena SDSS: catchment vs DEP MS4 drainage areas (validation).
-- Query as run in the VM on Dec 20, 2026 (from the shell history). Read-only.
-- Needs staging.ms4_da from scripts/09a_load_ms4.sh.
-- Run from the repo root:  psql -d kissena_sdss -f sql/09b_ms4_overlay.sql
-- Splits the simulation catchment into the program area and the parts east and west of it,
-- then reports MS4 drainage area by receiving waterbody in each part.
-- Note: the "outfalls" column counts distinct MS4 drainage-area polygons.

WITH b AS (SELECT geom FROM sdss.study_area WHERE area_type = 'simulation'),
     p AS (SELECT geom FROM sdss.study_area WHERE area_type = 'program'),
     parts AS (
       SELECT 'program area' AS part, ST_Intersection(b.geom, p.geom) AS geom FROM b, p
       UNION ALL
       SELECT 'east of program area', ST_Intersection(b.geom,
              ST_MakeEnvelope(ST_XMax(p.geom), ST_YMin(b.geom), ST_XMax(b.geom), ST_YMax(b.geom), 2263)) FROM b, p
       UNION ALL
       SELECT 'west of program area', ST_Difference(ST_Difference(b.geom, p.geom),
              ST_MakeEnvelope(ST_XMax(p.geom), ST_YMin(b.geom), ST_XMax(b.geom), ST_YMax(b.geom), 2263)) FROM b, p
     )
SELECT pt.part, round((ST_Area(pt.geom) / 10.7639 / 1e6)::numeric, 2) AS part_km2,
       coalesce(d.waterbody, '(no MS4 drainage area: combined or other)') AS waterbody,
       round((sum(ST_Area(ST_Intersection(pt.geom, d.geom))) / 10.7639 / 1e6)::numeric, 2) AS ms4_km2,
       count(DISTINCT d.id) AS outfalls
FROM parts pt LEFT JOIN staging.ms4_da d ON ST_Intersects(pt.geom, d.geom)
GROUP BY pt.part, pt.geom, d.waterbody ORDER BY pt.part, ms4_km2 DESC NULLS LAST;
