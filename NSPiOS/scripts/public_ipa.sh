#!/usr/bin/env bash
# Macht aus der gebauten App die Ausgabe zum Weitergeben: keine In-App-Updates, die eigene Spiel-Shell liegt in der App
# statt als Download, Lizenztexte dabei, nichts weist auf das Repo hin, in dem gebaut wurde (sonst Abbruch).
#   public_ipa.sh <NSPiOS.app> <Ausgabe.ipa>      (own-shell.zip: die Shell, die der Workflow geladen hat)
set -euo pipefail
cd "$(dirname "$0")/.."
SRC=$1; OUT=$2; HERE=$PWD
[ ! -e "$OUT" ] || { echo "::error::public_ipa: $OUT gibt es schon"; exit 1; }
W=$(mktemp -d)
mkdir "$W/Payload"; cp -R "$SRC" "$W/Payload/"; APP="$W/Payload/$(basename "$SRC")"

[ -s own-shell.zip ] || { echo "::error::public_ipa: own-shell.zip fehlt"; exit 1; }
mkdir "$W/shell"; (cd "$W/shell" && unzip -q "$HERE/own-shell.zip")
BUILT=$(sed -n 's/^SOURCE_SHA=//p' "$W"/shell/Payload/*.app/dm/shell_info.txt | cut -c1-12)
python3 - "$W/shell" <<'PY'
# Commit-Stempel der Shell (steht im Spiel-Log): der nxnative-Stand, auf dem sie aufbaut
import glob, plistlib, re, sys
base = open('Vendor/ns2ios-shell/.shell-base.txt').read()[:40]
assert re.fullmatch('[0-9a-f]{40}', base), base
app = glob.glob(sys.argv[1] + '/Payload/*.app')[0]
p = app + '/dm/shell_info.txt'; s = open(p).read()
s, n = re.subn(r'(?m)^SOURCE_SHA=.*$', 'SOURCE_SHA=' + base, s); assert n == 1
open(p, 'w').write(s)
p = app + '/Info.plist'; raw = open(p, 'rb').read(); d = plistlib.loads(raw)
d['DMCommit'] = base[:12]
with open(p, 'wb') as f: plistlib.dump(d, f, fmt=plistlib.FMT_BINARY if raw[:6] == b'bplist' else plistlib.FMT_XML)
PY
bash scripts/leak_check.sh "$W/shell" "$BUILT"
mkdir "$APP/shell"; (cd "$W/shell" && zip -qry "$W/shell.zip" Payload)
SHA=$(shasum -a 256 "$W/shell.zip" | cut -d' ' -f1); FILE="game-shell-${SHA:0:12}.zip"
mv "$W/shell.zip" "$APP/shell/$FILE"
python3 - "$APP/py/upstream.json" "$FILE" "$SHA" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); d.pop('ownShellURL', None)
d.update(ownShellFile=sys.argv[2], ownShellSHA256=sys.argv[3])
with open(p, 'w') as f: json.dump(d, f, indent=1)
PY

bash scripts/licenses.sh "$APP/licenses"
# Debug-Verweise enthalten die Pfade des Bau-Rechners (…/<Repo>/<Repo>/…)
for b in NSPiOS Frameworks/NSPiOSNative.framework/NSPiOSNative Frameworks/NSPiOSTV.framework/NSPiOSTV; do strip -S "$APP/$b"; done
bash scripts/leak_check.sh "$APP" "$BUILT"
if command -v ldid >/dev/null; then ldid -S "$APP/NSPiOS"; fi
mkdir -p "$(dirname "$OUT")"
(cd "$W" && zip -qryX out.ipa Payload); mv "$W/out.ipa" "$OUT"
ls -lh "$OUT"
