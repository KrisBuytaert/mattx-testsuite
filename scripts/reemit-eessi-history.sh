#!/bin/bash
# reemit-eessi-history.sh [--post] -- re-send the eessi-full reports to cdviz with the unique check ids (emit-cdevents.py fix,
# 51c7313): before it, checks that shared an id collapsed into one row and failures were overwritten by later passes.
# Default is a dry run: events go to an ndjson file and are counted. With --post they are sent to $CDVIZ_URL
# (X-Api-Key from $CDVIZ_API_KEY, never printed). The events of runs already in the lake keep their ids (same
# subject = same row); only the repeated checks (#2, #3, ...) are new rows.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${OUT:-/tmp/eessi-reemit.ndjson}"
mapfile -t R < <(ls reports/eessi-full-*.json /home/src/mattx-test-reports/runs/*/eessi-full-*.json 2>/dev/null | awk -F/ '!s[$NF]++')
echo "[reemit] ${#R[@]} eessi-full reports"
if [ "${1:-}" = --post ]; then
    : "${CDVIZ_URL:?set CDVIZ_URL}" "${CDVIZ_API_KEY:?set CDVIZ_API_KEY}"
    python3 -I scripts/emit-cdevents.py --cases-only --post "$CDVIZ_URL" "${R[@]}"
    echo "[reemit] posted"
else
    rm -f "$OUT"; python3 -I scripts/emit-cdevents.py --cases-only --ndjson "$OUT" "${R[@]}"
    python3 -I - "$OUT" <<'PY'
import json,sys,collections
ev=[json.loads(l) for l in open(sys.argv[1])]
c=collections.Counter(e["context"]["type"].split(".")[2]+"."+e["context"]["type"].split(".")[3] for e in ev)
print("[reemit] dry run:",len(ev),"events",dict(c))
fin=[e for e in ev if e["context"]["type"]=="dev.cdevents.testcaserun.finished.0.2.0"]
print("[reemit] check rows:",len({e["subject"]["id"] for e in fin}),"distinct, failed:",sum(e["subject"]["content"]["outcome"]=="fail" for e in fin))
PY
fi
