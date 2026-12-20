#!/bin/bash
# =====================================================================
# 06_hydro_test.sh  ·  go/no-go test runs (Moderate storm, 60 minutes), 4 m grid
#   base4_s1        baseline, seed 1
#   base4_s2        baseline, seed 2          -> seed-to-seed noise
#   conv4_o4_l1_s1  +15% offer, 0% replacement, seed 1 -> conversion effect
# Walkers: 1 per catchment cell, capped so the run fits in one block
# (r.sim.water repeats the whole simulation per block; cap ~ 7,000,000
# minus the region's cell count).
# Run inside the GRASS project after 05b_resample_4m.sh:
#   grass ~/grassdata/kissena_32118/PERMANENT --exec bash scripts/06_hydro_test.sh 2>&1 | tee logs/06_hydro_test_4m.log
# Then:  psql -d kissena_sdss -f sql/06_hydro_test_report.sql
# =====================================================================
set -euo pipefail
K=${K:-~/kissena_final}
DBNAME=${DBNAME:-kissena_sdss}
cd "$K"
export GRASS_OVERWRITE=1
Q() { psql -d "$DBNAME" -X -At -v ON_ERROR_STOP=1 "$@"; }

RES=${RES:-4}
STORM_ID=1
RAIN=$(Q -c "SELECT mm_per_hr FROM sdss.storm WHERE storm_id = $STORM_ID")
MINUTES=${MINUTES:-60}
LOWER_M=0.61
NP=$(nproc)
CONV_RATE=$(Q -c "SELECT rate_mm_hr FROM sdss.soil_infiltration WHERE soil_class = 'converted'")
CONV_N=$(Q -c "SELECT mannings_n FROM sdss.surface_parameters WHERE lc_class = 9")
DEM=dem_m$RES; MAN=man_base$RES; TRAP=trap_base$RES; RAINF=rainf_base$RES; CAP=cap_base$RES; ZONES=parcel_cat$RES

r.mask -r --quiet 2>/dev/null || true
g.region vector=simarea res=$RES -a
r.mask --quiet vector=simarea
REGION_CELLS=$(g.region -g | grep '^cells=' | cut -d= -f2)
CELLS=$(r.univar -g $DEM | grep '^n=' | cut -d= -f2)
WCAP=$(( (7000000 - REGION_CELLS) * 95 / 100 ))
NWALKERS=${NWALKERS:-$(( CELLS < WCAP ? CELLS : WCAP ))}
echo "grid ${RES} m; region cells $REGION_CELLS; catchment cells $CELLS; walkers $NWALKERS (one-block cap $WCAP); $NP threads"
echo "storm $STORM_ID: $RAIN mm/hr for $MINUTES min; converted lots: n = $CONV_N, capacity = $CONV_RATE mm/hr, lowered $LOWER_M m"

echo "== Baseline inputs: rainfall excess = max(rain - capacity, 0); roofs get no rain"
r.mapcalc --quiet "rain4_s${STORM_ID}_base = if($RAINF == 1, max($RAIN - $CAP, 0), 0)"
r.slope.aspect --quiet elevation=$DEM dx=dx4_base dy=dy4_base

echo "== Conversion inputs: +15% offer (offer 4), 0% replacement (land 1)"
ogr2ogr -f GPKG -overwrite proc/hydro/conv_o4_l1.gpkg "PG:dbname=$DBNAME" \
    -sql "SELECT unit_id, geom FROM sdss.v_converted WHERE offer_id = 4 AND land_id = 1" \
    -t_srs EPSG:32118 -nln conv_o4_l1 -nlt PROMOTE_TO_MULTI
v.in.ogr --quiet input=proc/hydro/conv_o4_l1.gpkg output=conv_o4_l1
v.to.rast --quiet input=conv_o4_l1 output=conv4_o4_l1 use=val value=1
r.mapcalc --quiet "dem4_o4_l1  = if(isnull(conv4_o4_l1), $DEM, $DEM - $LOWER_M)"
r.mapcalc --quiet "man4_o4_l1  = if(isnull(conv4_o4_l1), $MAN, $CONV_N)"
r.mapcalc --quiet "trap4_o4_l1 = if(isnull(conv4_o4_l1), $TRAP, 0.0)"
r.mapcalc --quiet "rain4_s${STORM_ID}_o4_l1 = if(isnull(conv4_o4_l1), rain4_s${STORM_ID}_base, max($RAIN - $CONV_RATE, 0))"
r.slope.aspect --quiet elevation=dem4_o4_l1 dx=dx4_o4_l1 dy=dy4_o4_l1
echo "converted cells: $(r.univar -g conv4_o4_l1 | grep '^n=' | cut -d= -f2)"

LOG=logs/hydro_test_runs.csv
echo "run_name,offer_id,land_id,storm_id,seed,nwalkers,niterations,runtime_s,stored_m3,excess_input_m3" > $LOG
run() {  # name offer land seed dem dx dy rain man trap
    local name=$1 offer=$2 land=$3 seed=$4
    echo "-- running $name (seed $seed) at $(date '+%T') ..."
    local t0=$(date +%s)
    r.sim.water elevation=$5 dx=$6 dy=$7 rain=$8 man=$9 flow_control=${10} \
        depth=depth_$name niterations=$MINUTES output_step=$MINUTES \
        nwalkers=$NWALKERS random_seed=$seed nprocs=$NP
    local t1=$(date +%s)
    local stored=$(r.univar -g depth_$name | grep '^sum=' | cut -d= -f2)
    local excess=$(r.univar -g $8 | grep '^sum=' | cut -d= -f2)
    local area=$((RES * RES))
    local st_m3=$(echo "$stored * $area" | bc -l)
    local ex_m3=$(echo "$excess / 1000 * $area * $MINUTES / 60" | bc -l)
    echo "$name,$offer,$land,$STORM_ID,$seed,$NWALKERS,$MINUTES,$((t1 - t0)),$st_m3,$ex_m3" >> $LOG
    printf "   %s: %d s; stored %.0f m3 of %.0f m3 excess supplied\n" $name $((t1 - t0)) $st_m3 $ex_m3
    r.univar --quiet -t map=depth_$name zones=$ZONES separator=comma output=proc/hydro/depth_$name.csv
}
run base4_s1       "" "" 1 $DEM       dx4_base  dy4_base  rain4_s${STORM_ID}_base  $MAN       $TRAP
run base4_s2       "" "" 2 $DEM       dx4_base  dy4_base  rain4_s${STORM_ID}_base  $MAN       $TRAP
run conv4_o4_l1_s1 4  1  1 dem4_o4_l1 dx4_o4_l1 dy4_o4_l1 rain4_s${STORM_ID}_o4_l1 man4_o4_l1 trap4_o4_l1

echo "== Done. Run log: $LOG"
cat $LOG
