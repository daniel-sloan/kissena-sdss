# Kissena Resilient Acquisitions SDSS

A spatial decision support system for a **hypothetical** voluntary flood-buyout program around Kissena Park, Flushing, Queens, modeled on NYC's Resilient Acquisitions framework. It is a negotiation tool, not an optimizer: three controls (offer tier, share of acquired land used for replacement housing, storm) select one of 40 precomputed scenarios, and six stakeholders (MOCEJ, DEP, HPD, high-risk homeowners, renters, remaining residents) each score it on their own scorecard. Stakeholders are never combined into one score.

GTECH 732 final project, Hunter College (CUNY), December 2026. Dan Sloan.

**Live demo (static mode):** https://daniel-sloan.github.io/kissena-sdss/
Append `?parity=1` to run the parity test, which checks the browser's scores against the live API's (480 scores).

## Architecture

| Tier | Tools | In this repo |
| --- | --- | --- |
| 1. Spatial database | PostgreSQL 16 / PostGIS 3.4 (EPSG:2263) | `sql/` (staging, `sdss` schema, scoring view, read-only role) |
| 2. Geoprocessing | GRASS GIS 8.3 `r.watershed`, `r.sim.water` (EPSG:32118, 4 m grid) | `scripts/` (catchment, hydrology inputs, 34 simulation runs) |
| 3. Middleware API | Python / Flask | `app/app.py`, `app/test_api.py` |
| 4. Dashboard | Leaflet, Bootstrap, Chart.js | `docs/index.html`, `docs/scoring.js` |

The dashboard runs in two modes (the dual-mode pattern from Lab 12):
- **Live:** served by Flask at `http://127.0.0.1:5000`, querying PostGIS as the read-only role `kissena_reader`.
- **Static:** on GitHub Pages (or `?mode=static`), loading the API's outputs frozen in `docs/data/` by `export_static.py` and recomputing scores in JavaScript.

## Reproducing the pipeline

Built in an OSGeo-Live VM (Ubuntu 24.04, GDAL 3.8, PostgreSQL 16, PostGIS 3.4, GRASS 8.3, Python 3.12). Raw data (`raw/`) and intermediate files (`proc/`) are not in the repo; sources, versions and download dates are listed in the report's data provenance table.

1. Download the sources into `raw/` (MapPLUTO 26v3, NOAA 2017 hydroenforced DEM, DEP Stormwater Flood Maps, NYC 2017 land cover, SSURGO NY081, DOF FY2027 values, ACS B25032, NYC Parks Properties, 311 flooding requests).
2. Delineate the catchment in GRASS (report Appendix A, entry 1), then load and clean the staging tables: `scripts/01_load_staging.sh`.
3. Build the schema and populate it: `sql/02_schema.sql` (once; rerunning wipes data), `sql/03_populate_units.sql`, `sql/04_participation_landuse.sql`.
4. Hydrology: `sql/05_hydro_params.sql`, `scripts/05_hydro_inputs.sh`, `scripts/05b_resample_4m.sh`, then the batch, `HMAX=1.0 scripts/07_hydro_batch.sh` (34 runs, about 10.5 h on 6 cores). The `06*` scripts are the go/no-go, resolution and `hmax` tests; `07b_seed_noise.sh` measures seed noise.
5. Metrics: `sql/07_scenario_metrics.sql`.
6. Read-only role: `psql -d kissena_sdss -v reader_pw="'…'" -f sql/08_reader_role.sql`, with the password in `~/.pgpass`.
7. API and dashboard: `cd app && python3 test_api.py && python3 app.py`, then open `http://127.0.0.1:5000`.
8. Static build: `python3 export_static.py`, then commit `docs/`.

Run GRASS scripts inside the project: `grass ~/grassdata/kissena_32118/PERMANENT --exec bash scripts/<script>.sh`.

## Key limitations

The flood model has no sewers, so absolute depths are not trusted; benefits are counted as relative depth changes of 40% or more where the deeper state is at least 4 in. Participation is one fixed random draw; renter households are tract-level estimates (ACS B25032); replacement housing is counted at its lot's existing flood risk. See the report for the full list.

## AI assistance

Parts of the pipeline were written with Claude (Anthropic) from logged prompts, then tested and verified by the author. The prompts, revisions and verification are in the report's AI appendix.
