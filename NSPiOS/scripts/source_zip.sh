#!/usr/bin/env bash
# Packt den Quellcode von NSPiOS (nur versionierte Dateien) samt Lizenztexten und Build-Ständen in ein ZIP.
# Aufruf nach scripts/fetch_deps.sh: source_zip.sh <Version, z. B. v1.0.0-beta> <Zielordner>
set -euo pipefail
cd "$(dirname "$0")/.."
TAG=$1; mkdir -p "$2"; OUT=$(cd "$2" && pwd)
NAME="NSPiOS-$TAG-source"; TMP=$(mktemp -d); TOP=$(git rev-parse --show-toplevel)
mkdir "$TMP/$NAME"
git -C "$TOP" archive HEAD NSPiOS .github/workflows/nspios.yml .github/workflows/nspios-ui.yml | tar -x -C "$TMP/$NAME"
for dir in Vendor/*/; do
  lib=$(basename "$dir")
  for f in "$dir"LICENSE* "$dir"COPYING*; do
    if [ -f "$f" ]; then mkdir -p "$TMP/$NAME/licenses"; cp "$f" "$TMP/$NAME/licenses/$lib-$(basename "$f")"; fi
  done
done
{
  echo "NSPiOS $TAG, commit $(git rev-parse HEAD)"
  echo
  echo "Build (macOS, current Xcode, XcodeGen, .NET 10): the steps are in .github/workflows/nspios.yml."
  echo "scripts/fetch_deps.sh downloads the dependencies. It takes the newest ns2ios-shell release unless NS2IOS_TAG names one."
  echo "This version was built with:"
  if [ -f py/upstream.json ]; then cat py/upstream.json; echo; fi
} > "$TMP/$NAME/BUILD-INFO.txt"
rm -f "$OUT/$NAME.zip"
(cd "$TMP" && zip -qr "$OUT/$NAME.zip" "$NAME")
rm -rf "$TMP"
ls -l "$OUT/$NAME.zip"
