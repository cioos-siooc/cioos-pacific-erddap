#!/bin/bash
# Runs at every container start (the image's entrypoint runs /init.d/* in order, before Tomcat): builds
# datasets.xml from /datasets.d, keeping a backup of the previous version. 90-replace-datasets-secrets.sh runs
# after it and fills in the ERDDAP_SECRET_* values.
#
# The official erddap/erddap image has no datasets.d support; this and datasets.d.sh (mounted at /datasets.d.sh)
# replace axiom/docker-erddap's /init.d/50-datasets.d.sh and /datasets.d.sh.
#
# Must stay executable (git keeps the mode): the entrypoint *sources* non-executable .sh files, and `exit` or
# `set -e` here would then stop the entrypoint itself.
set -euo pipefail

[ -d /datasets.d ] || exit 0
echo "Creating datasets.xml from /datasets.d"
DATASETS_XML=/usr/local/tomcat/content/erddap/datasets.xml

# Back up the current datasets.xml unless an identical backup already exists. (Axiom's version meant to do the
# same, but its check never matched, so it added a backup at every start.)
if [ -s "$DATASETS_XML" ]; then
  current=$(md5sum < "$DATASETS_XML" | cut -d' ' -f1)
  found=no
  for b in "$DATASETS_XML".*.bak; do
    [ -f "$b" ] && [ "$(md5sum < "$b" | cut -d' ' -f1)" = "$current" ] && { found=yes; break; }
  done
  if [ $found = no ]; then
    backup="$DATASETS_XML.$(date -u +%Y%m%dT%H%M%SZ).bak"
    echo "Backing up $DATASETS_XML to $backup"
    cp -p "$DATASETS_XML" "$backup"
  fi
fi

/datasets.d.sh -o "$DATASETS_XML" -w
