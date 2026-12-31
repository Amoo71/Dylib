#!/usr/bin/env bash
# Copies the licence texts of NSPiOS and all projects used into a folder (after scripts/fetch_deps.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=$1; mkdir -p "$OUT"
cp LICENSE "$OUT/NSPiOS-LICENSE"
for f in Vendor/*/LICENSE* Vendor/*/COPYING* Vendor/ns2ios-shell/dm/third_party/*/LICENSE* Vendor/ns2ios-shell/dm/third_party/*/COPYING* \
         Vendor/ns2ios-shell/dm/third_party/*/PATENTS*; do
  if [ -f "$f" ]; then cp "$f" "$OUT/$(basename "$(dirname "$f")")-$(basename "$f")"; fi
done
if [ -f py/packer/LICENSE.nxnative ]; then cp py/packer/LICENSE.nxnative "$OUT/nxnative-LICENSE"; fi
