#!/usr/bin/env bash
# Kissena SDSS: DEM mosaic and catchment delineation (AI log prompt A1).
# Commands as run in the VM on Dec 19, 2026, collected from the shell and GRASS histories.
# Run from the repo root:  bash scripts/00_catchment.sh
# Output: proc/basin.gpkg (EPSG:32118), loaded to PostGIS by scripts/01_load_staging.sh.
set -euo pipefail

K=${K:-$HOME/kissena_final}
LOC=${LOC:-$HOME/grassdata/kissena_32118}

if [ "${1:-}" != "--in-grass" ]; then
  cd "$K"
  # 1. Mosaic the 1 ft lidar tiles and resample to a 3 m grid in EPSG:32118 (elevations still in ft)
  gdalbuildvrt proc/dem_2017_ft.vrt raw/dem/*.tif
  gdalwarp -t_srs EPSG:32118 -tr 3 3 -tap -r average -dstnodata -9999 \
    -co COMPRESS=DEFLATE -co BIGTIFF=YES -overwrite proc/dem_2017_ft.vrt proc/dem_3m_ft_32118.tif

  # 2. GRASS project in EPSG:32118 (created once)
  [ -d "$LOC" ] || grass -c EPSG:32118 -e "$LOC"

  # 3. Rerun this script inside GRASS
  exec grass "$LOC/PERMANENT" --exec bash "$0" --in-grass
fi

# ---- inside GRASS ----
export K

r.in.gdal --overwrite input=$K/proc/dem_3m_ft_32118.tif output=dem_ft
g.region raster=dem_ft -p
r.mapcalc --overwrite "dem_m = float(dem_ft * 0.3048006096)"
r.univar dem_m | grep -E "^n:|null|minimum|maximum|mean"

# Flow direction and accumulation on the unfilled DEM
r.watershed --overwrite -a elevation=dem_m accumulation=acc drainage=dir stream=stream threshold=10000 memory=1500

# Outlet: highest accumulation in the same window as November
g.region save=full --overwrite
g.region n=64750 s=64350 e=314200 w=313800
eval $(r.univar -g acc | grep ^max=)
r.mapcalc --overwrite "pk = if(acc >= $max - 0.001, 1, null())"
read x y v <<< $(r.out.xyz input=pk separator=space | head -1)
g.region region=full
echo "outlet $x $y"

r.water.outlet --overwrite input=dir output=basin coordinates=$x,$y
r.univar -g basin | grep ^n= | awk -F= '{print "basin km2:", $2*9/1e6}'

# Edge check: basin cells touching NoData or the edge of the region (should be 0)
r.mapcalc --overwrite "edge = if(isnull(dem_m) || row()==1 || col()==1 || row()==nrows() || col()==ncols(), 1, null())"
r.grow --overwrite input=edge output=edge_g radius=1.5
r.mapcalc --overwrite "touch = if(!isnull(basin) && !isnull(edge_g), 1, null())"
r.univar -g touch | grep ^n= || echo "n=0 (no basin cells touch NoData or the edge)"

# Export for PostGIS
r.to.vect --overwrite input=basin output=basin_v type=area
v.out.ogr --overwrite input=basin_v output=$K/proc/basin.gpkg format=GPKG
