#!/usr/bin/env bash
# Turns the built app into the finished edition: our own game shell is inside the app instead of a download, licence texts
# included, nothing names the repo it was built in (otherwise it fails). With UPDATE_FEED (output of scripts/update_feed.py)
# the app looks there for updates, without it there are no in-app updates.
#   public_ipa.sh <NSPiOS.app> <output.ipa>      (own-shell.zip: the shell the workflow downloaded)
set -euo pipefail
cd "$(dirname "$0")/.."
SRC=$1; OUT=$2; HERE=$PWD
[ ! -e "$OUT" ] || { echo "::error::public_ipa: $OUT already exists"; exit 1; }
W=$(mktemp -d)
mkdir "$W/Payload"; cp -R "$SRC" "$W/Payload/"; APP="$W/Payload/$(basename "$SRC")"

[ -s own-shell.zip ] || { echo "::error::public_ipa: own-shell.zip is missing"; exit 1; }
mkdir "$W/shell"; (cd "$W/shell" && unzip -q "$HERE/own-shell.zip")
BUILT=$(sed -n 's/^SOURCE_SHA=//p' "$W"/shell/Payload/*.app/dm/shell_info.txt | cut -c1-12)
python3 - "$W/shell" <<'PY'
# Commit stamp of the shell (shown in the game log): the nxnative state it is based on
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
SHA=$(shasum -a 256 "$W/shell.zip" | cut -d' ' -f1)
# Same shell = same file name in every build, otherwise the app would call the installed games outdated after each update.
# nspios_engine/packer.py recognises our own shell by the prefix.
FILE="nspios-shell-$(python3 -c 'import json; print(json.load(open("py/upstream.json"))["ownShellFile"])' | shasum -a 256 | cut -c1-12).zip"
mv "$W/shell.zip" "$APP/shell/$FILE"
python3 - "$APP/py/upstream.json" "$FILE" "$SHA" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); d.pop('ownShellURL', None)
d.update(ownShellFile=sys.argv[2], ownShellSHA256=sys.argv[3])
with open(p, 'w') as f: json.dump(d, f, indent=1)
PY

if [ -n "${UPDATE_FEED:-}" ]; then plutil -replace NSPiOSUpdateFeed -string "$UPDATE_FEED" "$APP/Info.plist"; fi

bash scripts/licenses.sh "$APP/licenses"
# Debug references contain the paths of the build machine (…/<repo>/<repo>/…)
for b in NSPiOS Frameworks/NSPiOSNative.framework/NSPiOSNative Frameworks/NSPiOSTV.framework/NSPiOSTV; do strip -S "$APP/$b"; done
bash scripts/leak_check.sh "$APP" "$BUILT"
if command -v ldid >/dev/null; then ldid -S "$APP/NSPiOS"; fi
mkdir -p "$(dirname "$OUT")"
(cd "$W" && zip -qryX out.ipa Payload); mv "$W/out.ipa" "$OUT"
ls -lh "$OUT"
