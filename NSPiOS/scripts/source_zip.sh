#!/usr/bin/env bash
# Packs the source code of NSPiOS (versioned files only) with licence texts and build states into a ZIP that can be put into
# a GitHub repo as it is. Nothing in it points to the repo it was built in (otherwise it fails).
# Usage after scripts/fetch_deps.sh: source_zip.sh <version, e.g. v1.0.0-beta> <target folder>
set -euo pipefail
cd "$(dirname "$0")/.."
TAG=$1; mkdir -p "$2"; OUT=$(cd "$2" && pwd)
NAME="NSPiOS-$TAG-source"; TMP=$(mktemp -d); TOP=$(git rev-parse --show-toplevel); D="$TMP/$NAME"
[ ! -e "$OUT/$NAME.zip" ] || { echo "::error::source_zip: $OUT/$NAME.zip already exists"; exit 1; }
mkdir "$D"
git -C "$TOP" archive HEAD NSPiOS .github/workflows/nspios.yml .github/workflows/nspios-ui.yml | tar -x -C "$D"
cp README.md LICENSE "$D/"   # GitHub only shows both in the top folder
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
