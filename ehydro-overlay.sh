#!/usr/bin/env bash
# ehydro-overlay.sh v4 - fetch the latest USACE eHydro survey for a channel and
# convert it to a vector MBTiles overlay for Freeboard-SK, with S-57-style
# layers: SOUNDG (spot soundings), DEPCNT (contour lines) and DEPARE
# (depth-area polygons -> shaded like chart depth areas).
#
# Usage:  ./ehydro-overlay.sh "Barnegat" ~/.signalk/charts-simple
set -euo pipefail

QUERY="${1:?usage: $0 <search-term> <dest-charts-dir>}"
DEST="${2:?usage: $0 <search-term> <dest-charts-dir>}"
# Depth-area boundaries in FEET (converted to meters internally). Tune to taste.
LEVELS_FT="${LEVELS_FT:-3 6 9 12 15 18 24 30}"

WORK="$(mktemp -d /tmp/ehydro.XXXXXX)"
TOOLBOX="$(podman images --format '{{.Repository}}:{{.Tag}}' | grep charts-toolbox | head -1)"
[ -n "$TOOLBOX" ] || { echo "charts-toolbox image not found in podman"; exit 1; }
FS="https://services7.arcgis.com/n1YM8pTrFmm7L4hs/arcgis/rest/services/eHydro_Survey_Data/FeatureServer/0/query"

echo "== Querying eHydro for latest '$QUERY' survey..."
python3 - "$QUERY" "$FS" "$WORK" <<'PY'
import json, sys, urllib.parse, urllib.request
q, fs, work = sys.argv[1], sys.argv[2], sys.argv[3]
params = {
    "where": f"UPPER(sdsfeaturename) LIKE UPPER('%{q}%')",
    "outFields": "*", "orderByFields": "surveydateend DESC",
    "resultRecordCount": "5", "returnGeometry": "false", "f": "json",
}
with urllib.request.urlopen(fs + "?" + urllib.parse.urlencode(params)) as r:
    feats = json.load(r).get("features", [])
if not feats:
    sys.exit(f"No eHydro surveys match '{q}'")
for f in feats:
    a = f["attributes"]
    print(f"  {a.get('surveyjobidpk','?')}  end={a.get('surveydateend')}  {a.get('sdsfeaturename','')}")
latest = feats[0]["attributes"]
url = latest.get("sourcedatalocation")
if not url:
    sys.exit("Latest survey has no sourcedatalocation")
print(f"== Latest: {latest.get('surveyjobidpk')} -> {url}")
open(f"{work}/survey_url.txt", "w").write(url)
open(f"{work}/survey_id.txt", "w").write(str(latest.get("surveyjobidpk", "ehydro")))
PY

URL="$(cat "$WORK/survey_url.txt")"
SID="$(cat "$WORK/survey_id.txt" | tr -cd 'A-Za-z0-9_-')"
echo "== Downloading survey ZIP..."
curl -sL "$URL" -o "$WORK/survey.zip"
unzip -q -o "$WORK/survey.zip" -d "$WORK/data"
chmod -R a+rX "$WORK"

SRC="$(find "$WORK/data" -maxdepth 2 -iname "*.gdb" -type d | head -1)"
[ -z "$SRC" ] && SRC="$WORK/data"

run_gdal() {
  podman run --rm --userns=keep-id --user "$(id -u):$(id -g)" \
    -v "$WORK":/work:Z "$TOOLBOX" "$@"
}

echo "== Layers found:"
run_gdal ogrinfo -ro -q "/work/${SRC#"$WORK/"}" | sed 's/^/   /' || true

export_layer() { # $1=grep pattern  $2=output name
  local layer
  layer="$(run_gdal ogrinfo -ro -q "/work/${SRC#"$WORK/"}" | awk '{print $2}' | grep -iE "$1" | head -1 || true)"
  if [ -z "$layer" ]; then
    local shp
    shp="$(find "$WORK/data" -iname "*.shp" | grep -iE "$1" | head -1 || true)"
    [ -z "$shp" ] && { echo "   (no layer matching '$1')"; return 1; }
    run_gdal ogr2ogr -f GeoJSON -t_srs EPSG:4326 "/work/$2.raw.json" "/work/${shp#"$WORK/"}"
  else
    run_gdal ogr2ogr -f GeoJSON -t_srs EPSG:4326 "/work/$2.raw.json" "/work/${SRC#"$WORK/"}" "$layer"
  fi
}
export_layer "elevationcontour_all|^contour$|elevationcontour" "contours" || true
export_layer "surveypoint|sounding|hydropoint" "points" || true
export_layer "^bathymetry_vector$" "bathy" || true
[ -f "$WORK/points.raw.json" ] || { echo "No survey points - cannot continue"; exit 1; }

echo "== Normalizing to S-57-style attributes (feet -> meters)..."
python3 - "$WORK" <<'PY'
import json, os, sys
work = sys.argv[1]
FT = 0.3048
CAND = ["depth", "z_depth", "elevation", "contourelevation", "elev", "z", "value", "depthmean"]
def depth_of(props):
    for k in props:
        if k.lower() in CAND and isinstance(props[k], (int, float)):
            return abs(props[k]) * FT
    return None
def convert(src, dst, key):
    if not os.path.exists(src): return
    gj = json.load(open(src))
    out = []
    for f in gj.get("features", []):
        d = depth_of(f.get("properties") or {})
        if d is None: continue
        f["properties"] = {key: round(d, 1)}
        out.append(f)
    json.dump({"type": "FeatureCollection", "features": out}, open(dst, "w"))
    print(f"   {os.path.basename(dst)}: {len(out)} features")
convert(f"{work}/points.raw.json",   f"{work}/SOUNDG.geojson", "DEPTH")
convert(f"{work}/contours.raw.json", f"{work}/DEPCNT.geojson", "VALDCO")
PY

echo "== Building DEPARE from Corps Bathymetry_Vector polygons..."
LEVELS_M="$(python3 -c "print(' '.join(f'{f*0.3048:.2f}' for f in [${LEVELS_FT// /,}]))")"
echo "   depth-class boundaries (m): $LEVELS_M"
LEVELS_M="$LEVELS_M" python3 - "$WORK" <<'PY2'
import json, os, sys
work = sys.argv[1]
FT = 0.3048
levels = sorted(float(x) for x in os.environ["LEVELS_M"].split())
src = f"{work}/bathy.raw.json"
if not os.path.exists(src):
    sys.exit("Bathymetry_Vector layer not found - cannot build DEPARE")
gj = json.load(open(src))
out = []
for f in gj.get("features", []):
    p = f.get("properties") or {}
    d = p.get("depthMean")
    if not isinstance(d, (int, float)):
        continue
    d = abs(d) * FT
    lo = max([l for l in levels if l <= d], default=0.0)
    hi = min([l for l in levels if l > d], default=round(d + 1, 1))
    f["properties"] = {"DRVAL1": round(lo, 1), "DRVAL2": round(hi, 1)}
    out.append(f)
json.dump({"type": "FeatureCollection", "features": out}, open(f"{work}/DEPARE.geojson", "w"))
print(f"   DEPARE.geojson: {len(out)} polygons (authoritative Corps geometry)")
PY2

echo "== Building MBTiles with tippecanoe..."
STAMP="$(date +%Y%m%d-%H%M)"
OUT="ehydro_${SID}_${STAMP}.mbtiles"
ARGS=()
[ -f "$WORK/DEPARE.geojson" ] && ARGS+=(-L "DEPARE:/work/DEPARE.geojson")
[ -f "$WORK/DEPCNT.geojson" ] && ARGS+=(-L "DEPCNT:/work/DEPCNT.geojson")
[ -f "$WORK/SOUNDG.geojson" ] && ARGS+=(-L "SOUNDG:/work/SOUNDG.geojson")
run_gdal tippecanoe -o "/work/$OUT" \
  -Z 11 -z 17 -r1 --no-feature-limit --no-tile-size-limit \
  --detect-shared-borders --simplification=4 \
  -n "eHydro $SID ($STAMP)" -A "USACE eHydro condition survey - not an official chart" \
  "${ARGS[@]}"

mkdir -p "$DEST"
mv "$WORK/$OUT" "$DEST/"
echo "== Done: $DEST/$OUT"
echo "   Replace/disable the previous eHydro overlay in Manage Charts, enable"
echo "   this one, and keep it ABOVE the NOAA set in Freeboard's chart order."
echo "   Scratch dir kept for inspection: $WORK"
