#!/bin/bash
# =====================================================================
# 05_hydro_inputs.sh  ·  surface inputs for r.sim.water on the 3 m grid
# Run inside the GRASS project (EPSG:32118):
#   grass ~/grassdata/kissena_32118/PERMANENT --exec bash scripts/05_hydro_inputs.sh
# Needs: dem_m in the GRASS project; sql/05_hydro_params.sql already run.
# All parameter values come from sdss.surface_parameters and
# sdss.soil_infiltration; none are hard-coded here.
# =====================================================================
set -euo pipefail
K=${K:-~/kissena_final}
DBNAME=${DBNAME:-kissena_sdss}
cd "$K"
mkdir -p proc/hydro logs
export GRASS_OVERWRITE=1
Q() { psql -d "$DBNAME" -X -At -v ON_ERROR_STOP=1 "$@"; }

echo "== 1. Export vector layers from PostGIS (EPSG:2263 -> 32118)"
exp() {  # name, SQL
    ogr2ogr -f GPKG -overwrite "proc/hydro/$1.gpkg" "PG:dbname=$DBNAME" -sql "$2" -t_srs EPSG:32118 -nln "$1" -nlt PROMOTE_TO_MULTI
}
exp simarea "SELECT geom FROM sdss.study_area WHERE area_type = 'simulation'"
exp parcels "SELECT unit_id, geom FROM sdss.spatial_units"
exp soils   "SELECT soil_class, rate_mm_hr, geom FROM sdss.v_soil_infil"

echo "== 2. Land cover: 3 ft -> 3 m (most common class), aligned to the DEM grid"
gdalwarp -q -overwrite -t_srs EPSG:32118 -tr 3 3 -tap -r mode -dstnodata 0 \
    -co COMPRESS=DEFLATE proc/landcover_2017_3ft.tif proc/hydro/landcover_3m_32118.tif

echo "== 3. Import to GRASS; region = catchment on the DEM's 3 m grid"
v.in.ogr --quiet input=proc/hydro/simarea.gpkg output=simarea
g.region vector=simarea align=dem_m
r.mask -r --quiet 2>/dev/null || true
r.mask --quiet vector=simarea
v.in.ogr --quiet input=proc/hydro/parcels.gpkg output=parcels
v.in.ogr --quiet input=proc/hydro/soils.gpkg   output=soils
r.in.gdal --quiet input=proc/hydro/landcover_3m_32118.tif output=lc
v.to.rast --quiet input=parcels output=parcel_cat use=cat
v.to.rast --quiet input=soils   output=soil_rate  use=attr attribute_column=rate_mm_hr
v.db.select --quiet map=parcels columns=cat,unit_id separator=comma file=proc/hydro/parcel_cat.csv

echo "== 4. Parameter rasters from sdss.surface_parameters"
# key = land-cover class x 10 + on-lot flag (1 inside a tax lot, 0 outside)
r.mapcalc --quiet "lckey = if(isnull(lc), null(), lc * 10 + if(isnull(parcel_cat), 0, 1))"
mkrules() {  # column -> r.recode rules "key:key:value"
    Q -F: -c "SELECT lc_class * 10 + on_lot::int, lc_class * 10 + on_lot::int, ($1)::numeric
              FROM sdss.surface_parameters WHERE lc_class <= 8 ORDER BY 1" > "proc/hydro/rules_$2.txt"
}
mkrules mannings_n            man
mkrules "infiltrates::int"    infl
mkrules "blocks_flow::int"    trap
mkrules "receives_rain::int"  rainf
for r in man infl trap rainf; do
    r.recode --quiet -d input=lckey output=${r}_lc rules=proc/hydro/rules_$r.txt
done
# Cells with no land-cover value (rare): treat as other impervious (class 7)
read N7 I7 T7 R7 < <(Q -F' ' -c "SELECT mannings_n, infiltrates::int, blocks_flow::int, receives_rain::int
                                 FROM sdss.surface_parameters WHERE lc_class = 7 AND NOT on_lot")
UNRATED=$(Q -c "SELECT rate_mm_hr FROM sdss.soil_infiltration WHERE soil_class = 'unrated'")
r.mapcalc --quiet "man_base   = float(if(isnull(man_lc),   $N7, man_lc))"
r.mapcalc --quiet "trap_base  = float(if(isnull(trap_lc),  $T7, trap_lc))"
r.mapcalc --quiet "rainf_base = if(isnull(rainf_lc), $R7, rainf_lc)"
r.mapcalc --quiet "infl_base  = if(isnull(infl_lc),  $I7, infl_lc)"
# Infiltration capacity (mm/hr): soil rate where the surface infiltrates; soils not mapped -> unrated
r.mapcalc --quiet "cap_base = float(if(infl_base == 1, if(isnull(soil_rate), $UNRATED, soil_rate), 0))"

echo "== 5. Pervious share of each parcel -> unit_metrics.raw_permeability"
r.mapcalc --quiet "perv = if(isnull(parcel_cat), null(), float(infl_base == 1))"
r.univar --quiet -t map=perv zones=parcel_cat separator=comma output=proc/hydro/parcel_perv.csv
psql -d "$DBNAME" -X -q -v ON_ERROR_STOP=1 <<EOF
CREATE TEMP TABLE pc   (cat int, unit_id text);
CREATE TEMP TABLE perv (zone int, label text, non_null_cells int, null_cells int, min float8, max float8, range float8,
                        mean float8, mean_of_abs float8, stddev float8, variance float8, coeff_var float8, sum float8, sum_abs float8);
\copy pc   FROM 'proc/hydro/parcel_cat.csv'  WITH (FORMAT csv, HEADER true)
\copy perv FROM 'proc/hydro/parcel_perv.csv' WITH (FORMAT csv, HEADER true, NULL '')
UPDATE sdss.unit_metrics m SET raw_permeability = round(p.mean::numeric, 4)
FROM perv p JOIN pc ON pc.cat = p.zone WHERE pc.unit_id = m.unit_id;
CREATE TABLE IF NOT EXISTS staging.parcel_cat (cat int PRIMARY KEY, unit_id text NOT NULL);
TRUNCATE staging.parcel_cat;
INSERT INTO staging.parcel_cat SELECT cat, unit_id FROM pc;
EOF

echo "== 6. Checks"
echo "-- cells in the catchment:"; r.univar -g dem_m | grep -E '^n='
echo "-- land cover, share of catchment cells by class:"; r.stats --quiet -pn input=lc
echo "-- flow-blocking cells (buildings):"; r.univar -g trap_base | grep -E '^(n|sum)='
echo "-- infiltration capacity (mm/hr):"; r.univar -g cap_base | grep -E '^(min|max|mean)='
echo "-- soil classes, share of cells:"; r.stats --quiet -pn input=soil_rate
Q -c "SELECT 'parcels with pervious share: ' || count(raw_permeability) || ' of ' || count(*) ||
             '; median share ' || round(percentile_cont(0.5) WITHIN GROUP (ORDER BY raw_permeability)::numeric, 3)
      FROM sdss.unit_metrics"
echo "== Done"
