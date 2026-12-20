#!/bin/bash
# Load raw sources into kissena_sdss.staging, reprojected to EPSG:2263
set -e
cd ~/kissena_final
DB="PG:dbname=kissena_sdss"
BOX="-spat -73.86 40.70 -73.68 40.80 -spat_srs EPSG:4326"
O="-overwrite -t_srs EPSG:2263 -lco GEOMETRY_NAME=geom -lco SPATIAL_INDEX=GIST"
psql -q -d kissena_sdss -c "CREATE SCHEMA IF NOT EXISTS staging;"

echo "== parcels"
ogr2ogr -f PostgreSQL "$DB" raw/pluto/MapPLUTO26v3.gdb MapPLUTO_26v3_clipped -nln staging.pluto $O $BOX -nlt PROMOTE_TO_MULTI -makevalid

echo "== DEP flood maps (citywide; exploded to parts, trimmed in SQL)"
G=$(ls -d raw/dep/NYCFloodStormwaterFloodMaps/*Moderate*Current*/*.gdb)
ogr2ogr -f PostgreSQL "$DB" "$G" -nln staging.dep_moderate $O -explodecollections -nlt POLYGON -dim XY
G=$(ls -d raw/dep/NYCFloodStormwaterFloodMaps/*Extreme*/*.gdb)
ogr2ogr -f PostgreSQL "$DB" "$G" -nln staging.dep_extreme $O -explodecollections -nlt POLYGON -dim XY

echo "== parks, basin"
ogr2ogr -f PostgreSQL "$DB" raw/parks/parks_properties.geojson -nln staging.parks $O $BOX -nlt PROMOTE_TO_MULTI -makevalid
ogr2ogr -f PostgreSQL "$DB" proc/basin.gpkg -nln staging.basin $O -s_srs EPSG:32118 -nlt PROMOTE_TO_MULTI

echo "== soils, ACS"
python3 scripts/json_to_csv.py raw/soils/ny081_mupolygon.json proc/soil_polys.csv
python3 scripts/json_to_csv.py raw/soils/ny081_ratings_mukey.json proc/soil_ratings.csv
python3 scripts/json_to_csv.py raw/acs/acs2024_b25032_queens.json proc/acs_b25032.csv
ogr2ogr -f PostgreSQL "$DB" proc/soil_polys.csv -nln staging.soil_polys $O $BOX -s_srs EPSG:4269 \
  -oo GEOM_POSSIBLE_NAMES=wkt -oo KEEP_GEOM_COLUMNS=NO -nlt PROMOTE_TO_MULTI -makevalid
ogr2ogr -f PostgreSQL "$DB" proc/soil_ratings.csv -nln staging.soil_ratings -overwrite
ogr2ogr -f PostgreSQL "$DB" proc/acs_b25032.csv  -nln staging.acs_b25032 -overwrite

echo "== DOF, 311"
ogr2ogr -f PostgreSQL "$DB" raw/dof/dof_queens_2027_p3.csv -nln staging.dof -overwrite
ogr2ogr -f PostgreSQL "$DB" raw/311/311_flooding_box.csv -nln staging.sr311 $O -s_srs EPSG:4326 \
  -oo X_POSSIBLE_NAMES=longitude -oo Y_POSSIBLE_NAMES=latitude -oo KEEP_GEOM_COLUMNS=NO -nlt POINT
