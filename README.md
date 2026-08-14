# ehydro-overlay

Fetch the **latest USACE eHydro condition survey** for a named channel and
convert it into a vector **MBTiles overlay** styled with S-57 layer/attribute
names — `SOUNDG` (spot soundings), `DEPCNT` (depth contours) and `DEPARE`
(depth-area polygons) — for use in Freeboard-SK (or anything that renders
vector MBTiles).

## Why

NOAA ENCs in dredged channels are often years behind reality. The Army Corps
of Engineers publishes fresh condition surveys (eHydro) after every survey run,
but as raw GDB/shapefile packages. This script turns the newest survey for a
channel into a chart-style overlay: real surveyed depths shaded and contoured
like ENC depth areas, laid on top of the official chart.

## Requirements

- `bash`, `curl`, `unzip`, `python3`
- **podman** with a local image containing GDAL + tippecanoe, tagged so it
  matches `charts-toolbox` (e.g. `localhost/charts-toolbox:latest`). Any image
  providing `ogrinfo`, `ogr2ogr` and `tippecanoe` on PATH works — adjust the
  `TOOLBOX` lookup if yours is named differently.

## Usage

```bash
./ehydro-overlay.sh "Barnegat" ~/.signalk/charts-simple
```

- Arg 1: search term matched against eHydro `sdsfeaturename` (channel name).
  The newest survey by `surveydateend` wins; the top 5 matches are printed so
  you can see what was considered.
- Arg 2: destination directory for the `.mbtiles` (your chart provider's
  directory).
- `LEVELS_FT` env var: depth-class boundaries in **feet** for the DEPARE
  shading (default `3 6 9 12 15 18 24 30`).

Output: `ehydro_<surveyid>_<stamp>.mbtiles` with DEPARE/DEPCNT/SOUNDG layers,
zoom 11–17. In Freeboard-SK: enable it and keep it **above** the NOAA chart
set in the chart order. Depths are converted feet → meters and rounded to
0.1 m, matching S-57 conventions (`DEPTH`, `VALDCO`, `DRVAL1`/`DRVAL2`).

## Caveats

- **Not an official chart.** Condition surveys cover the surveyed channel
  only; the overlay says so in its attribution.
- DEPARE polygons come from the Corps' own `Bathymetry_Vector` layer keyed on
  `depthMean`; if a survey package lacks that layer, only contours/soundings
  are produced.
- The eHydro ArcGIS FeatureServer endpoint is hardcoded; if USACE moves it,
  update `FS=` at the top.
- The temp working dir is deliberately kept after a run for inspection
  (printed at the end); clean `/tmp/ehydro.*` yourself.
