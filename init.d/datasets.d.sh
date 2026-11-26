#!/bin/bash
# Build datasets.xml from the fragments in datasets.d/ (one <dataset> per file).
#
# A port of axiom/docker-erddap's /datasets.d.sh for the official erddap/erddap image, which doesn't have datasets.d
# support or xmlstarlet. It needs only bash, grep, sed, sort and comm, and takes the same options and variables, so
# update-erddap.sh and the hosts' .env files work unchanged:
#
#   -d DIR   DATASETSD_DIR                              fragments directory (default /datasets.d)
#   -o PATH  DATASETSD_OUTPUT_PATH                      datasets.xml to write (default the content dir's)
#   -w       DATASETSD_WRITE_TO_OUTPUT_PATH=1           write to PATH instead of stdout
#   -i       DATASETSD_MARK_REMOVED_DATASETS_INACTIVE=1 datasets in the previous PATH but no longer in DIR are
#                                                       added as <dataset datasetID=".." active="false"/>, so
#                                                       ERDDAP unloads them cleanly
#   -r       DATASETSD_REFRESH_MISSING_DATASETS=1       after writing, flag datasets that the running ERDDAP
#                                                       doesn't list yet
#   ERDDAP_DATASETS_<name>=<value>                      top-level datasets.xml elements, e.g. ERDDAP_DATASETS_cacheMinutes
#
# Differences from axiom's script, none of which change what ERDDAP loads:
# - Fragments are copied as written (minus any <?xml ...?> declaration) instead of being re-serialised by
#   xmlstarlet, so the file keeps our indentation. That means no XML check here: CI's check-datasets.py parses
#   every fragment on each pull request, and a bad file still fails ERDDAP's own load, which reports it.
# - No envsubst pass. Axiom's replaced $NAME / ${NAME} anywhere in the fragments with environment values; no
#   fragment uses that (check-datasets.py fails if one does), and secrets go through ERDDAP_SECRET_* instead.
# - The previous datasets.xml is read before anything is written, and the result is written in one step. Axiom's
#   script, called as `/datasets.d.sh > datasets.xml` (as update-erddap.sh did), read an already-empty file, so
#   removed datasets were never marked inactive.
set -euo pipefail

DATASETSD_DIR="${DATASETSD_DIR:-/datasets.d}"
DATASETSD_OUTPUT_PATH="${DATASETSD_OUTPUT_PATH:-/usr/local/tomcat/content/erddap/datasets.xml}"
DATASETSD_MARK_REMOVED_DATASETS_INACTIVE="${DATASETSD_MARK_REMOVED_DATASETS_INACTIVE:-0}"
DATASETSD_WRITE_TO_OUTPUT_PATH="${DATASETSD_WRITE_TO_OUTPUT_PATH:-0}"
DATASETSD_REFRESH_MISSING_DATASETS="${DATASETSD_REFRESH_MISSING_DATASETS:-0}"
ERDDAP_bigParentDirectory="${ERDDAP_bigParentDirectory:-/erddapData}"

while getopts ":d:io:rw" opt; do
  case ${opt} in
    d) DATASETSD_DIR="$OPTARG" ;;
    i) DATASETSD_MARK_REMOVED_DATASETS_INACTIVE=1 ;;
    o) DATASETSD_OUTPUT_PATH="$OPTARG" ;;
    r) DATASETSD_REFRESH_MISSING_DATASETS=1 ;;
    w) DATASETSD_WRITE_TO_OUTPUT_PATH=1 ;;
    \?) echo "Invalid option: $OPTARG" >&2 ;;
    :) echo "Invalid option: $OPTARG requires an argument" >&2 ;;
  esac
done

if [ ! -d "$DATASETSD_DIR" ]; then
  echo "$DATASETSD_DIR doesn't exist or isn't a directory, exiting" >&2
  exit 1
fi

xml_escape() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'; }

# datasetIDs of the <dataset> elements in a datasets.xml, skipping ones already marked inactive
active_ids() {
  grep -oE '<dataset[[:space:]][^>]*>' "$1" | grep -vE 'active="false"' \
    | grep -oE 'datasetID="[^"]*"' | cut -d'"' -f2 | sort -u
}

tmp=$(mktemp)
trap 'rm -f "$tmp" "$tmp.ids"' EXIT

{
  echo '<?xml version="1.0" encoding="UTF-8"?>'
  echo '<erddapDatasets>'
  # same order as axiom (find | sort -z), each fragment without its XML declaration
  while IFS= read -r -d '' f; do
    sed -e 's/<?xml[^>]*?>//' "$f"
    echo
  done < <(find "$DATASETSD_DIR" -name '*.xml' -type f -print0 | sort -z)

  # top-level elements from ERDDAP_DATASETS_<name>=<value>
  while IFS= read -r e; do
    k=${e%%=*}
    v=${e#*=}
    [[ "$k" =~ ^[A-Za-z_][A-Za-z0-9_.-]*$ ]] || { echo "skipping ERDDAP_DATASETS_$k: not an element name" >&2; continue; }
    echo "  <$k>$(printf '%s' "$v" | xml_escape)</$k>"
  done < <(env | grep -oP '(?<=^ERDDAP_DATASETS_).*' || true)
} > "$tmp"

# datasets dropped from datasets.d since the last build: keep them as inactive entries
if [ "$DATASETSD_MARK_REMOVED_DATASETS_INACTIVE" = "1" ] && [ -s "$DATASETSD_OUTPUT_PATH" ]; then
  active_ids "$tmp" > "$tmp.ids"
  removed=$(comm -13 "$tmp.ids" <(active_ids "$DATASETSD_OUTPUT_PATH") || true)
  for id in $removed; do
    echo "marking removed dataset $id inactive" >&2
    echo "  <dataset datasetID=\"$id\" active=\"false\"/>" >> "$tmp"
  done
fi

echo '</erddapDatasets>' >> "$tmp"

if [ "$DATASETSD_WRITE_TO_OUTPUT_PATH" = "1" ]; then
  # overwrite in place: keeps the file's owner, mode and inode (it's on a bind mount)
  cat "$tmp" > "$DATASETSD_OUTPUT_PATH"
  echo "wrote $DATASETSD_OUTPUT_PATH ($(grep -c '<dataset[[:space:]]' "$DATASETSD_OUTPUT_PATH") datasets)" >&2
  if [ "$DATASETSD_REFRESH_MISSING_DATASETS" = "1" ]; then
    if ! curl -fsS "http://localhost:8080/erddap/index.html" > /dev/null 2>&1; then
      echo "Skipping refresh of missing datasets because ERDDAP isn't running" >&2
    elif [ ! -d "${ERDDAP_bigParentDirectory}/flag" ]; then
      echo "Skipping refresh of missing datasets because ${ERDDAP_bigParentDirectory}/flag doesn't exist" >&2
    else
      comm -23 <(active_ids "$DATASETSD_OUTPUT_PATH") \
        <(curl -sS "http://localhost:8080/erddap/tabledap/allDatasets.csv0?datasetID" | grep -v '^allDatasets$' | sort) \
        | while read -r id; do touch "${ERDDAP_bigParentDirectory}/flag/$id"; done
    fi
  fi
else
  cat "$tmp"
fi
