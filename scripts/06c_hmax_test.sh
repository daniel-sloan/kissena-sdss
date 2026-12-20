#!/bin/bash
# =====================================================================
# 06c_hmax_test.sh  ·  test of r.sim.water's hmax (diffusion threshold)
# The go/no-go test showed conversions raising depth on lots TOUCHING a
# basin (41 up vs 12 down; +17 mm) but not beyond 25 m: consistent with
# enhanced diffusion (default hmax = 0.3 m) pushing water out of basins
# that hold more than 0.3 m. With hmax = 0.7 m (just above the 0.61 m
# basin depth), diffusion increases only once a basin overflows.
# Two runs, reusing the 4 m test inputs from 06_hydro_test.sh:
#   base4h_s1        baseline, seed 1, hmax 0.7
#   conv4h_o4_l1_s1  +15% / 0% replacement, seed 1, hmax 0.7
# Writes per-parcel CSVs only (registers nothing).
# Run inside the GRASS project:
#   grass ~/grassdata/kissena_32118/PERMANENT --exec bash scripts/06c_hmax_test.sh 2>&1 | tee logs/06c_hmax_test.log
# Then:  psql -d kissena_sdss -f sql/06c_hmax_check.sql
# =====================================================================
set -euo pipefail
K=${K:-~/kissena_final}
cd "$K"
export GRASS_OVERWRITE=1
RES=${RES:-4}
HMAX=${HMAX:-0.7}
MINUTES=${MINUTES:-60}
NP=$(nproc)
r.mask -r --quiet 2>/dev/null || true
g.region vector=simarea res=$RES -a
r.mask --quiet vector=simarea
REGION_CELLS=$(g.region -g | grep '^cells=' | cut -d= -f2)
CELLS=$(r.univar -g dem_m$RES | grep '^n=' | cut -d= -f2)
WCAP=$(( (7000000 - REGION_CELLS) * 95 / 100 ))
NWALKERS=${NWALKERS:-$(( CELLS < WCAP ? CELLS : WCAP ))}
echo "hmax $HMAX m; ${RES} m grid; $NWALKERS walkers; $NP threads"
run() {  # name dem dx dy rain man trap
    echo "-- running $1 at $(date '+%T') ..."
    local t0=$(date +%s)
    r.sim.water elevation=$2 dx=$3 dy=$4 rain=$5 man=$6 flow_control=$7 \
        depth=depth_$1 niterations=$MINUTES output_step=$MINUTES hmax=$HMAX \
        nwalkers=$NWALKERS random_seed=1 nprocs=$NP
    echo "   $1: $(( $(date +%s) - t0 )) s"
    r.univar --quiet -t map=depth_$1 zones=parcel_cat$RES separator=comma output=proc/hydro/depth_$1.csv
}
run base4h_s1       dem_m$RES  dx4_base  dy4_base  rain4_s1_base  man_base$RES trap_base$RES
run conv4h_o4_l1_s1 dem4_o4_l1 dx4_o4_l1 dy4_o4_l1 rain4_s1_o4_l1 man4_o4_l1   trap4_o4_l1
echo "== Done"
