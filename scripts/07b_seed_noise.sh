#!/bin/bash
# =====================================================================
# 07b_seed_noise.sh  ·  seed-noise baselines at the batch settings
# Reruns each storm's baseline with seed 2 (batch: seed 1), hmax 1.0,
# 4 m grid, same walkers, so the flood metrics can be compared with
# the change produced by randomness alone. Reuses the batch's inputs
# (rain4_s1_base, rain4_s2_base). Writes CSVs only (registers nothing).
#   grass ~/grassdata/kissena_32118/PERMANENT --exec bash scripts/07b_seed_noise.sh 2>&1 | tee logs/07b_seed_noise.log
# Then:  psql -d kissena_sdss -f sql/07b_seed_noise.sql
# =====================================================================
set -euo pipefail
K=${K:-~/kissena_final}
cd "$K"
export GRASS_OVERWRITE=1
RES=4; HMAX=${HMAX:-1.0}; SEED=2; MINUTES=60; NP=$(nproc)
r.mask -r --quiet 2>/dev/null || true
g.region vector=simarea res=$RES -a
r.mask --quiet vector=simarea
REGION_CELLS=$(g.region -g | grep '^cells=' | cut -d= -f2)
CELLS=$(r.univar -g dem_m$RES | grep '^n=' | cut -d= -f2)
WCAP=$(( (7000000 - REGION_CELLS) * 95 / 100 ))
NWALKERS=$(( CELLS < WCAP ? CELLS : WCAP ))
echo "seed $SEED; hmax $HMAX m; $NWALKERS walkers; $NP threads"
for STORM in 1 2; do
    g.findfile element=cell file=rain4_s${STORM}_base >/dev/null || { echo "missing rain4_s${STORM}_base"; exit 1; }
    name=s${STORM}_base4_seed2
    echo "-- running $name at $(date '+%T') ..."
    t0=$(date +%s)
    r.sim.water elevation=dem_m$RES dx=dx4_base dy=dy4_base rain=rain4_s${STORM}_base man=man_base$RES \
        flow_control=trap_base$RES depth=depth_$name niterations=$MINUTES output_step=$MINUTES hmax=$HMAX \
        nwalkers=$NWALKERS random_seed=$SEED nprocs=$NP
    echo "   $name: $(( $(date +%s) - t0 )) s"
    r.univar --quiet -t map=depth_$name zones=parcel_cat$RES separator=comma output=proc/hydro/depth_$name.csv
done
echo "== Done"
