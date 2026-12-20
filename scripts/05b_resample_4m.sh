#!/bin/bash
# =====================================================================
# 05b_resample_4m.sh  ·  4 m versions of the simulation inputs
# Why: on this grid, r.sim.water splits walkers into blocks of at most
# about 7,000,000 minus the region's cell count, and each block repeats
# the full simulated hour. At 3 m a run needed 5 blocks (about 2 h).
# At 4 m, 1 walker per cell fits in a single block.
# Resampling: DEM averaged (area-weighted); surface classes and rates
# take the most common 3 m value in each 4 m cell; parcels rasterized at 4 m.
# Run inside the GRASS project after 05_hydro_inputs.sh:
#   grass ~/grassdata/kissena_32118/PERMANENT --exec bash scripts/05b_resample_4m.sh
# =====================================================================
set -euo pipefail
K=${K:-~/kissena_final}
cd "$K"
export GRASS_OVERWRITE=1
RES=${RES:-4}

r.mask -r --quiet 2>/dev/null || true          # resample without a mask
g.region vector=simarea res=$RES -a
eval $(g.region -g | grep -E '^(rows|cols|cells)=')
echo "region at ${RES} m: ${rows} x ${cols} = ${cells} cells"

r.resamp.stats --quiet -w input=dem_m      output=dem_m${RES}      method=average
for m in man_base trap_base rainf_base cap_base; do
    r.resamp.stats --quiet -w input=$m output=${m}${RES} method=mode
done
v.to.rast --quiet input=parcels output=parcel_cat${RES} use=cat
r.mask --quiet vector=simarea                   # catchment mask for the checks and runs

echo "-- catchment cells at ${RES} m:"; r.univar -g dem_m${RES} | grep -E '^(n|min|max)='
echo "-- flow-blocking cells:";        r.univar -g trap_base${RES} | grep -E '^sum='
echo "-- parcels with at least one ${RES} m cell: $(r.stats -n input=parcel_cat${RES} | wc -l)"
CAP=$((7000000 - cells))
echo "-- walker cap for one block: about $CAP (catchment cells: $(r.univar -g dem_m${RES} | grep '^n=' | cut -d= -f2))"
echo "== Done"
