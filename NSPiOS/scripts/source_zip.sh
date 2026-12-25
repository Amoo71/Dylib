#!/usr/bin/env bash
# Packt den Quellcode von NSPiOS (nur versionierte Dateien) samt Lizenztexten und Build-Ständen in ein ZIP, das man so in ein
# eigenes GitHub-Repo legen kann. Nichts darin weist auf das Repo hin, in dem gebaut wurde (sonst Abbruch).
# Aufruf nach scripts/fetch_deps.sh: source_zip.sh <Version, z. B. v1.0.0-beta> <Zielordner>
set -euo pipefail
cd "$(dirname "$0")/.."
TAG=$1; mkdir -p "$2"; OUT=$(cd "$2" && pwd)
NAME="NSPiOS-$TAG-source"; TMP=$(mktemp -d); TOP=$(git rev-parse --show-toplevel); D="$TMP/$NAME"
[ ! -e "$OUT/$NAME.zip" ] || { echo "::error::source_zip: $OUT/$NAME.zip gibt es schon"; exit 1; }
mkdir "$D"
git -C "$TOP" archive HEAD NSPiOS .github/workflows/nspios.yml .github/workflows/nspios-ui.yml | tar -x -C "$D"
cp README.md LICENSE "$D/"   # GitHub zeigt beide nur im obersten Ordner
bash scripts/licenses.sh "$D/licenses"
{
  echo "NSPiOS $TAG"
  echo
  echo "Build (macOS, current Xcode, XcodeGen, .NET 10): the steps are in .github/workflows/nspios.yml."
  echo "scripts/fetch_deps.sh downloads the dependencies. It takes the newest ns2ios-shell release unless NS2IOS_TAG names one."
  echo "This version was built with:"
  python3 -c 'import json; print(json.dumps({k: v for k, v in json.load(open("py/upstream.json")).items() if not k.startswith("ownShell")}, indent=1))'
} > "$D/BUILD-INFO.txt"
bash scripts/leak_check.sh "$D"
(cd "$TMP" && zip -qrX "$OUT/$NAME.zip" "$NAME")
ls -l "$OUT/$NAME.zip"
