#!/usr/bin/env bash
# Kopiert die Lizenztexte von NSPiOS und aller verwendeten Projekte in einen Ordner (nach scripts/fetch_deps.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=$1; mkdir -p "$OUT"
cp LICENSE "$OUT/NSPiOS-LICENSE"
for f in Vendor/*/LICENSE* Vendor/*/COPYING* Vendor/ns2ios-shell/dm/third_party/*/LICENSE* Vendor/ns2ios-shell/dm/third_party/*/COPYING* \
         Vendor/ns2ios-shell/dm/third_party/*/PATENTS*; do
  if [ -f "$f" ]; then cp "$f" "$OUT/$(basename "$(dirname "$f")")-$(basename "$f")"; fi
done
