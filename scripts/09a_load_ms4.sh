#!/usr/bin/env bash
# Kissena SDSS: load DEP MS4 drainage areas for the catchment check (validation).
# Commands as run in the VM on Dec 20, 2026, collected from the shell history.
# Run from the repo root:  bash scripts/09a_load_ms4.sh
# Output: staging.ms4_da (MultiPolygon, EPSG:2263) in kissena_sdss.
set -euo pipefail

K=${K:-$HOME/kissena_final}
cd "$K"

# 1. Download DEP MS4 Data (NYC Open Data j57c-rqtq)
mkdir -p raw/ms4
wget -O raw/ms4/ms4.zip "https://data.cityofnewyork.us/download/j57c-rqtq/application/zip"
unzip -o raw/ms4/ms4.zip -d raw/ms4

# 2. Load the drainage-area layer; curved segments converted to straight lines
ogr2ogr -f PostgreSQL PG:"dbname=kissena_sdss" raw/ms4/MS4OpenData.gdb MS4DRAINAGEAREAS \
  -nln staging.ms4_da -nlt CONVERT_TO_LINEAR -nlt PROMOTE_TO_MULTI -dim XY -t_srs EPSG:2263 \
  -lco GEOMETRY_NAME=geom -overwrite

# 3. Repair invalid polygons and report
psql -d kissena_sdss -v ON_ERROR_STOP=1 <<'SQL'
SELECT count(*) AS ms4_polygons FROM staging.ms4_da;
SELECT count(*) AS invalid_before FROM staging.ms4_da WHERE NOT ST_IsValid(geom);
UPDATE staging.ms4_da SET geom = ST_Multi(ST_CollectionExtract(ST_MakeValid(geom), 3))
WHERE NOT ST_IsValid(geom);
SELECT count(*) FILTER (WHERE NOT ST_IsValid(geom)) AS invalid_after, min(ST_SRID(geom)) AS srid
FROM staging.ms4_da;
SQL
