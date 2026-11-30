#!/usr/bin/env bash
# refresh-subset-tables.sh [datasetID ...]
#
# Workaround for an ERDDAP 2.31 bug (still in 2.31.3): EDDTableFromDatabase datasets that set subsetVariables can't
# build their subset table. getDataForDapQuery now tries to answer every query from that table, including the query
# that builds it, so ERDDAP stops with "Unable to create subsetVariablesDataTable. (in danger of stack overflow)".
# That breaks .subset, the Data Access Form, Make A Graph, station maps and distinct() station lists.
#
# ERDDAP reads an admin-provided table from content/erddap/subset/<datasetID>.json before it reaches the failing
# code, so this script makes that file. It asks the running ERDDAP for the distinct subsetVariables with an
# always-true time constraint, which sends the query down the normal database path. It checks the result, moves it
# into erddap/content/subset/ and flags the dataset so ERDDAP reloads it. Run it daily (cron) and after changing a
# dataset's subsetVariables. A station added since the last run can still be queried; it is just missing from the
# lists until the next run.
#
# Without arguments it handles every active EDDTableFromDatabase dataset in datasets.d/ that sets subsetVariables.
# Remove this script, its cron line and erddap/content/subset/ once an ERDDAP release fixes the bug.
#
# Env: CONTAINER_NAME (default erddap, or from .env), SUBSET_TIME_CONSTRAINT (default time>=1900-01-01T00:00:00Z),
#      SUBSET_TIMEOUT seconds (default 1800), FORCE=1 to accept a table less than half the size of the current one.
set -euo pipefail
cd "$(dirname "$0")"

if [ -z "${CONTAINER_NAME:-}" ] && [ -f .env ]; then
  CONTAINER_NAME=$(sed -n 's/^CONTAINER_NAME=//p' .env | tail -1 | tr -d "\"'")
fi
CONTAINER_NAME=${CONTAINER_NAME:-erddap}
TIME_CONSTRAINT=${SUBSET_TIME_CONSTRAINT:-time>=1900-01-01T00:00:00Z}
TIMEOUT=${SUBSET_TIMEOUT:-1800}
OUT_DIR=erddap/content/subset

log() { echo "$(date -u +%FT%TZ) $*"; }

exec 9>"${TMPDIR:-/tmp}/refresh-subset-tables.$CONTAINER_NAME.lock"
flock -n 9 || { log "another run is in progress; exiting"; exit 0; }

if [ $# -gt 0 ]; then
  ids=("$@")
else
  mapfile -t ids < <(grep -l 'type="EDDTableFromDatabase"' datasets.d/*.xml | xargs grep -l 'name="subsetVariables"' |
    xargs grep -L 'active="false"' | xargs -n1 basename | sed 's/\.xml$//')
fi
[ ${#ids[@]} -gt 0 ] || { log "no datasets to refresh"; exit 0; }

mkdir -p "$OUT_DIR"
failed=0
for id in "${ids[@]}"; do
  xml=datasets.d/$id.xml
  if [ ! -f "$xml" ]; then log "$id: ERROR: no $xml"; failed=1; continue; fi
  vars=$(sed -n 's/.*name="subsetVariables">\([^<]*\)<.*/\1/p' "$xml" | head -1 | tr -d ' \t')
  if [ -z "$vars" ]; then log "$id: no subsetVariables in $xml; skipped"; continue; fi

  tmp=$OUT_DIR/.$id.json.tmp
  query="$vars&${TIME_CONSTRAINT/>=/%3E%3D}&distinct%28%29"
  start=$(date +%s)
  if ! docker exec "$CONTAINER_NAME" curl -sSf -m "$TIMEOUT" "http://localhost:8080/erddap/tabledap/$id.json?$query" >"$tmp"; then
    log "$id: ERROR: request failed; kept the current file"; rm -f "$tmp"; failed=1; continue
  fi
  secs=$(( $(date +%s) - start ))

  # ERDDAP's .json layout, one row per line. ERDDAP misreads the same table written as single-line JSON without
  # raising an error, so the file is moved into place exactly as ERDDAP wrote it and never re-serialised.
  rows=$(grep -c '^ *\[.*\],\?$' "$tmp" || true)
  if ! grep -q '"columnNames"' "$tmp" || [ "$rows" -lt 1 ]; then
    log "$id: ERROR: unexpected response ($rows rows); kept the current file"; rm -f "$tmp"; failed=1; continue
  fi
  if [ -f "$OUT_DIR/$id.json" ]; then
    prev=$(grep -c '^ *\[.*\],\?$' "$OUT_DIR/$id.json" || true)
    if [ "$rows" -lt $(( prev / 2 )) ] && [ "${FORCE:-0}" != 1 ]; then
      log "$id: ERROR: $rows rows, down from $prev; kept the current file (FORCE=1 to accept)"; rm -f "$tmp"; failed=1; continue
    fi
    if cmp -s "$tmp" "$OUT_DIR/$id.json"; then
      log "$id: unchanged ($rows rows, ${secs}s)"; rm -f "$tmp"; continue
    fi
  fi
  chmod 644 "$tmp"
  mv -f "$tmp" "$OUT_DIR/$id.json"
  docker exec "$CONTAINER_NAME" touch "/erddapData/flag/$id"
  log "$id: updated ($rows rows, ${secs}s); flagged for reload"
done
exit $failed
