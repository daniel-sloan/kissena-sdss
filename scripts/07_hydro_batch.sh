#!/bin/bash
# =====================================================================
# 07_hydro_batch.sh  ·  all scenario runs, Moderate storm first, then Extreme
# For each storm: the baseline, then 16 configurations (4 offer tiers x
# land tiers 1-4; land tier 5 = 100% replacement = the baseline, no run).
# Resumable: each finished run is registered in sdss.hydro_run and its
# parcel depths loaded at once; runs already registered are skipped, so
# rerunning this script continues where it stopped. Reuses the go/no-go
# test runs only if they used the same hmax (recorded in hydro_run.hmax_m).
# Run inside the GRASS project, logging to a file:
#   grass ~/grassdata/kissena_32118/PERMANENT --exec bash scripts/07_hydro_batch.sh 2>&1 | tee -a logs/07_hydro_batch.log
# Check progress from another terminal:  tail -f ~/kissena_final/logs/07_hydro_batch.log
# 4 m grid (inputs from 05b_resample_4m.sh); walkers = 1 per catchment
# cell, capped to fit one r.sim.water block, as in the go/no-go test.
# =====================================================================
set -euo pipefail
K=${K:-~/kissena_final}
DBNAME=${DBNAME:-kissena_sdss}
cd "$K"
export GRASS_OVERWRITE=1
Q() { psql -d "$DBNAME" -X -At -v ON_ERROR_STOP=1 "$@"; }

MINUTES=${MINUTES:-60}            # simulated storm duration
HMAX=${HMAX:-0.7}                 # r.sim.water diffusion threshold (m); 0.7 = just above the 0.61 m basin depth (see 06c test)
SEED=1
LOWER_M=0.61
NP=$(nproc)
CONV_RATE=$(Q -c "SELECT rate_mm_hr FROM sdss.soil_infiltration WHERE soil_class = 'converted'")
CONV_N=$(Q -c "SELECT mannings_n FROM sdss.surface_parameters WHERE lc_class = 9")

RES=${RES:-4}
DEM=dem_m$RES; MAN=man_base$RES; TRAP=trap_base$RES; RAINF=rainf_base$RES; CAP=cap_base$RES; ZONES=parcel_cat$RES
r.mask -r --quiet 2>/dev/null || true
g.region vector=simarea res=$RES -a
r.mask --quiet vector=simarea
REGION_CELLS=$(g.region -g | grep '^cells=' | cut -d= -f2)
CELLS=$(r.univar -g $DEM | grep '^n=' | cut -d= -f2)
WCAP=$(( (7000000 - REGION_CELLS) * 95 / 100 ))
NWALKERS=${NWALKERS:-$(( CELLS < WCAP ? CELLS : WCAP ))}   # 1 per cell, within one block
Q -c "ALTER TABLE sdss.hydro_run ADD COLUMN IF NOT EXISTS hmax_m NUMERIC(4, 2)" >/dev/null
echo "$(date '+%F %T') batch start: hmax ${HMAX} m, ${RES} m grid, $NP threads, $CELLS cells, $NWALKERS walkers (cap $WCAP), $MINUTES min"
r.slope.aspect --quiet elevation=$DEM dx=dx4_base dy=dy4_base

done_run() {  # offer land storm -> prints run_id if this run is already registered
    Q -c "SELECT run_id FROM sdss.hydro_run
          WHERE storm_id = $3 AND seed = $SEED
            AND offer_id IS NOT DISTINCT FROM $1 AND land_id IS NOT DISTINCT FROM $2
            AND hmax_m = $HMAX
            AND EXISTS (SELECT 1 FROM sdss.hydro_parcel_depth d WHERE d.run_id = hydro_run.run_id)"
}

record() {  # name offer land storm runtime_s: register the run and load its parcel depths
    local name=$1 offer=$2 land=$3 storm=$4 rt=$5 base
    base=$([ "$offer" = NULL ] && echo TRUE || echo FALSE)
    r.univar --quiet -t map=depth_$name zones=$ZONES separator=comma output=proc/hydro/depth_$name.csv
    psql -d "$DBNAME" -X -q -v ON_ERROR_STOP=1 <<EOF
BEGIN;
DELETE FROM sdss.hydro_run WHERE storm_id = $storm AND seed = $SEED
  AND offer_id IS NOT DISTINCT FROM $offer AND land_id IS NOT DISTINCT FROM $land;
INSERT INTO sdss.hydro_run (offer_id, land_id, storm_id, is_baseline, seed, nwalkers, niterations, runtime_s, raster_name, hmax_m)
VALUES ($offer, $land, $storm, $base, $SEED, $NWALKERS, $MINUTES, $rt, 'depth_$name', $HMAX);
CREATE TEMP TABLE z (zone int, label text, non_null_cells int, null_cells int, min float8, max float8, range float8,
                     mean float8, mean_of_abs float8, stddev float8, variance float8, coeff_var float8, sum float8, sum_abs float8);
\copy z FROM 'proc/hydro/depth_$name.csv' WITH (FORMAT csv, HEADER true, NULL '')
INSERT INTO sdss.hydro_parcel_depth (run_id, unit_id, n_cells, mean_depth_m, max_depth_m)
SELECT (SELECT run_id FROM sdss.hydro_run WHERE raster_name = 'depth_$name'),
       pc.unit_id, z.non_null_cells, round(z.mean::numeric, 5), round(z.max::numeric, 5)
FROM z JOIN staging.parcel_cat pc ON pc.cat = z.zone
WHERE z.non_null_cells > 0;
COMMIT;
EOF
}

simulate() {  # name dem dx dy rain man trap -> runtime in seconds
    local t0 t1
    t0=$(date +%s)
    r.sim.water elevation=$2 dx=$3 dy=$4 rain=$5 man=$6 flow_control=$7 \
        depth=depth_$1 niterations=$MINUTES output_step=$MINUTES hmax=$HMAX \
        nwalkers=$NWALKERS random_seed=$SEED nprocs=$NP >&2
    t1=$(date +%s)
    echo $((t1 - t0))
}

for STORM in ${STORMS:-1 2}; do
    RAIN=$(Q -c "SELECT mm_per_hr FROM sdss.storm WHERE storm_id = $STORM")
    SNAME=$(Q -c "SELECT lower(name) FROM sdss.storm WHERE storm_id = $STORM")
    echo "$(date '+%F %T') ===== storm $STORM ($SNAME, $RAIN mm/hr)"
    r.mapcalc --quiet "rain4_s${STORM}_base = if($RAINF == 1, max($RAIN - $CAP, 0), 0)"

    # ---- baseline
    if [ -n "$(done_run NULL NULL $STORM)" ]; then
        echo "$(date '+%F %T') skip baseline (already registered)"
    else
        name=s${STORM}_base4
        echo "$(date '+%F %T') run $name"
        rt=$(simulate $name $DEM dx4_base dy4_base rain4_s${STORM}_base $MAN $TRAP)
        record $name NULL NULL $STORM $rt
        echo "$(date '+%F %T') done $name in ${rt}s"
    fi

    # ---- 16 configurations
    for OFFER in ${OFFERS:-4 3 2 1}; do
        for LAND in ${LANDS:-1 2 3 4}; do
            if [ -n "$(done_run $OFFER $LAND $STORM)" ]; then
                echo "$(date '+%F %T') skip o${OFFER}_l${LAND} storm $STORM (already registered)"
                continue
            fi
            name=s${STORM}_o${OFFER}_l${LAND}_4m
            cfg=o${OFFER}_l${LAND}
            echo "$(date '+%F %T') run $name"
            # converted (green/blue) lots for this configuration
            ogr2ogr -f GPKG -overwrite proc/hydro/conv_$cfg.gpkg "PG:dbname=$DBNAME" \
                -sql "SELECT unit_id, geom FROM sdss.v_converted WHERE offer_id = $OFFER AND land_id = $LAND" \
                -t_srs EPSG:32118 -nln conv_$cfg -nlt PROMOTE_TO_MULTI
            v.in.ogr --quiet input=proc/hydro/conv_$cfg.gpkg output=conv_$cfg
            v.to.rast --quiet input=conv_$cfg output=conv4_$cfg use=val value=1
            r.mapcalc --quiet "dem_$cfg  = if(isnull(conv4_$cfg), $DEM, $DEM - $LOWER_M)"
            r.mapcalc --quiet "man_$cfg  = if(isnull(conv4_$cfg), $MAN, $CONV_N)"
            r.mapcalc --quiet "trap_$cfg = if(isnull(conv4_$cfg), $TRAP, 0.0)"
            r.mapcalc --quiet "rain_$name = if(isnull(conv4_$cfg), rain4_s${STORM}_base, max($RAIN - $CONV_RATE, 0))"
            r.slope.aspect --quiet elevation=dem_$cfg dx=dx_$cfg dy=dy_$cfg
            rt=$(simulate $name dem_$cfg dx_$cfg dy_$cfg rain_$name man_$cfg trap_$cfg)
            record $name $OFFER $LAND $STORM $rt
            # remove this run's temporary inputs (the depth raster is kept)
            g.remove --quiet -f type=raster name=dem_$cfg,man_$cfg,trap_$cfg,rain_$name,dx_$cfg,dy_$cfg
            echo "$(date '+%F %T') done $name in ${rt}s"
        done
    done
done

echo "$(date '+%F %T') ===== linking scenarios to runs"
Q -c "UPDATE sdss.scenario s
      SET hydro_run_id = (SELECT h.run_id FROM sdss.hydro_run h
                          WHERE h.storm_id = s.storm_id AND h.seed = $SEED
                            AND CASE WHEN s.land_id = 5 THEN h.is_baseline
                                     ELSE h.offer_id = s.offer_id AND h.land_id = s.land_id END)"
Q -c "SELECT 'scenarios linked: ' || count(hydro_run_id) || ' of ' || count(*) FROM sdss.scenario"
Q -c "SELECT 'runs registered: ' || count(*) || '; total runtime ' || round(sum(runtime_s) / 3600.0, 1) || ' h' FROM sdss.hydro_run WHERE seed = $SEED"
echo "$(date '+%F %T') batch complete"
