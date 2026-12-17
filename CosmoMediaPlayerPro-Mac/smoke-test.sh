#!/bin/bash
# Starts the built app with --snapshot and fails unless upstream's page loaded and ran:
# the bridge is up, the version arrived, settings storage works and no script error occurred.
# Leaves a picture of the page in build/snapshot.png.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
bin="$here/build/Cosmo Media Player Pro.app/Contents/MacOS/CosmoPlayer"
out="$here/build/snapshot.png"
rm -f "$out"

"$bin" --snapshot "$out" > "$here/build/smoke.json" &
pid=$!
( sleep 60; kill "$pid" 2>/dev/null ) &        # in case the page never finishes loading
watchdog=$!
wait "$pid" || true
{ kill "$watchdog"; wait "$watchdog"; } 2>/dev/null || true
cat "$here/build/smoke.json"

python3 - "$here/build/smoke.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
bad = [k for k in ("bridge", "app", "settings") if r.get(k) is not True]
if r.get("storage") is not True: bad.append("storage")
if not r.get("version"): bad.append("version")
if r.get("errors"): bad.append("script errors: %s" % r["errors"])
if bad:
    sys.exit("smoke test failed: " + ", ".join(bad))
print("smoke test passed")
PY
[ -s "$out" ] || { echo "no snapshot was written" >&2; exit 1; }
