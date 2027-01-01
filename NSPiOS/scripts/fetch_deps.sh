#!/usr/bin/env bash
# Downloads the dependencies of the NSPiOS engine (not in the repo):
#   Python for iOS (BeeWare), capstone (disassembler), SPIRV-Cross (shaders), lz4, zstd.
set -euo pipefail
cd "$(dirname "$0")/.."

PY_TAG=3.13-b18
PY_ASSET=Python-3.13-iOS-support.b18.tar.gz
CAPSTONE_TAG=5.0.6
SPIRV_TAG=vulkan-sdk-1.4.357.0
LZ4_TAG=v1.10.0
ZSTD_TAG=v1.5.7
TINYKIN_ID=0100A73016576000
TINYKIN_PROFILE_COMMIT=d2f8178c30e5b3d1c6c76bd16b239f6b3bcdec49
# ns2ios-shell (nxnative without a Mac): packer, profiles and game shell come together from ONE release, by default
# the newest (NS2IOS_TAG=latest), so that new and better profiles get into every build automatically. A fixed
# state: NS2IOS_TAG=v0.0.0047. If the query fails, the last known state below applies.
NS2IOS_TAG="${NS2IOS_TAG:-latest}"
FALLBACK_TAG=v0.0.0047
FALLBACK_SHELL=ns2ios-20261121-ba34f1b-ba34f1b.zip
API=https://api.github.com/repos/xinerqu/ns2ios-shell/releases
AUTH=()
[ -n "${GITHUB_TOKEN:-}" ] && AUTH=(-H "Authorization: Bearer $GITHUB_TOKEN")
if [ "$NS2IOS_TAG" = latest ]; then URL="$API/latest"; else URL="$API/tags/$NS2IOS_TAG"; fi
RELEASE_JSON=$(curl -fsSL ${AUTH[@]+"${AUTH[@]}"} "$URL" 2>/dev/null || true)
read -r NS2IOS_TAG SHELL_FILE SHELL_URL < <(printf '%s' "$RELEASE_JSON" | python3 -c '
import json, re, sys
try:
    d = json.load(sys.stdin)
    zips = [a for a in d["assets"] if re.match(r"^ns2ios-.*\.zip$", a["name"])]
    print(d["tag_name"], zips[0]["name"], zips[0]["browser_download_url"])
except Exception:
    print("")
' || true)
if [ -z "${NS2IOS_TAG:-}" ] || [ -z "${SHELL_FILE:-}" ]; then
  echo "fetch_deps: upstream release not readable, using $FALLBACK_TAG"
  NS2IOS_TAG=$FALLBACK_TAG
  SHELL_FILE=$FALLBACK_SHELL
  SHELL_URL="https://github.com/xinerqu/ns2ios-shell/releases/download/$FALLBACK_TAG/$FALLBACK_SHELL"
fi
echo "fetch_deps: ns2ios-shell $NS2IOS_TAG ($SHELL_FILE)"

mkdir -p Vendor
if [ ! -d Vendor/Python.xcframework ]; then
  tmp=$(mktemp -d)
  curl -fsSL -o "$tmp/py.tgz" "https://github.com/beeware/Python-Apple-support/releases/download/$PY_TAG/$PY_ASSET"
  tar -xzf "$tmp/py.tgz" -C "$tmp"
  mv "$tmp/Python.xcframework" Vendor/
  rm -rf "$tmp"
fi

clone() { [ -d "Vendor/$1" ] || git clone -q --depth 1 --branch "$2" "$3" "Vendor/$1"; }
clone capstone "$CAPSTONE_TAG" https://github.com/capstone-engine/capstone
clone SPIRV-Cross "$SPIRV_TAG" https://github.com/KhronosGroup/SPIRV-Cross
clone lz4 "$LZ4_TAG" https://github.com/lz4/lz4
clone zstd "$ZSTD_TAG" https://github.com/facebook/zstd
rm -f Vendor/zstd/lib/module.modulemap   # otherwise Clang imports zstd.h as a module, without the extended types

if [ -d Vendor/ns2ios-shell ] && [ "$(git -C Vendor/ns2ios-shell describe --tags --exact-match 2>/dev/null)" != "$NS2IOS_TAG" ]; then
  rm -rf Vendor/ns2ios-shell   # other state: fetch it again
fi
clone ns2ios-shell "$NS2IOS_TAG" https://github.com/xinerqu/ns2ios-shell

# Only the parts of the packer needed for packing (the whole repo has ~800 MB of game profiles)
rm -rf py/packer
mkdir -p py/packer/dm/games py/packer/dm/gfx/nvn
cp -R Vendor/ns2ios-shell/scripts py/packer/
cp -R Vendor/ns2ios-shell/dm/tools Vendor/ns2ios-shell/dm/host Vendor/ns2ios-shell/dm/mac py/packer/dm/
mkdir -p py/packer/dm/gfx py/packer/dm/ios
cp -R Vendor/ns2ios-shell/dm/gfx/tools py/packer/dm/gfx/
cp -R Vendor/ns2ios-shell/dm/gfx/nvn/. py/packer/dm/gfx/nvn/
cp -R Vendor/ns2ios-shell/dm/ios/tools py/packer/dm/ios/
find Vendor/ns2ios-shell/dm/games -maxdepth 1 -type f -exec cp {} py/packer/dm/games/ \;
for tid in 0100FD8022DAA000 010099C022B96000; do   # Super Mario Galaxy 2, Super Mario Galaxy
  cp -R "Vendor/ns2ios-shell/dm/games/$tid" py/packer/dm/games/
done

# Tinykin's native nxnative profile is not in the current ns2ios-shell release. Keep this
# small, MIT-licensed profile available until a release includes it; prefer that release copy.
TINYKIN_SOURCE="Vendor/ns2ios-shell/dm/games/$TINYKIN_ID"
TINYKIN_DEST="py/packer/dm/games/$TINYKIN_ID"
if [ -s "$TINYKIN_SOURCE/game.tsv" ] && [ -s "$TINYKIN_SOURCE/pso_manifest.tsv.gz" ]; then
  mkdir -p "$TINYKIN_DEST"
  cp -R "$TINYKIN_SOURCE/." "$TINYKIN_DEST/"
else
  TINYKIN_RAW="https://raw.githubusercontent.com/seedds/nxnative/$TINYKIN_PROFILE_COMMIT"
  mkdir -p "$TINYKIN_DEST"
  fetch_tinykin_file() {
    local file="$1" sha="$2" target="$3"
    curl -fsSL "$TINYKIN_RAW/dm/games/$TINYKIN_ID/$file" -o "$target"
    printf '%s  %s\n' "$sha" "$target" | shasum -a 256 -c -
  }
  fetch_tinykin_file game.tsv 32b0c5a54dbb19fec2afa383a179da1f5520cb67a792f6491cea9d5b540a9273 "$TINYKIN_DEST/game.tsv"
  fetch_tinykin_file pso_manifest.tsv.gz 2a86125984fce45c2197667258e9cc198e4f6bc6bf21a6183cd24ebe799f620c "$TINYKIN_DEST/pso_manifest.tsv.gz"
  curl -fsSL "$TINYKIN_RAW/LICENSE" -o py/packer/LICENSE.nxnative
  printf '%s  %s\n' a65554a74de59bf4d2210f3d4381c67d6fc6fa78f237f83c85543773319efa7b py/packer/LICENSE.nxnative | shasum -a 256 -c -
fi
# List every upstream profile plus profiles bundled directly in the packer.
python3 -I scripts/make_profile_index.py Vendor/ns2ios-shell/dm/games py/packer/profiles_index.tsv py/packer/dm/games
gzip -t "$TINYKIN_DEST/pso_manifest.tsv.gz"
awk -F '\t' -v tid="$TINYKIN_ID" '$1 == tid && $2 == "Tinykin" && $4 == "ok" { found = 1 } END { exit !found }' py/packer/profiles_index.tsv \
  || { echo "fetch_deps: Tinykin profile is missing from profiles_index.tsv" >&2; exit 1; }

# Version + checksum of the files: NSPiOS renews its copy of the packer as soon as the content changes
SUM=$(cd py/packer && find . -type f -exec shasum {} + | LC_ALL=C sort | shasum | cut -c1-12)
echo "$NS2IOS_TAG-$SUM" > py/packer/NSPIOS_PACKER_TAG
# Ryujinx sources: dmsh_chain.py also computes the shader chain version (NVN games) from these files
mkdir -p py/packer/dm/third_party
cp -R Vendor/ns2ios-shell/dm/third_party/ryujinx py/packer/dm/third_party/
# Mac/Windows programs do not run on iOS (NSPiOS calls spirv-cross and dmsh_xlate inside the process): leave them out.
# The packer only checks whether dmsh_xlate exists as a file, so a placeholder is enough.
rm -rf py/packer/dm/gfx/tools/spirv_cross_bin py/packer/dm/tools/nx_extract_bin py/packer/dm/gfx/tools/dmsh_xlate_bin
mkdir -p py/packer/dm/gfx/tools/dmsh_xlate_bin
echo "NSPiOS: the shader translator runs in-process (NSPiOSXlate.framework)" > py/packer/dm/gfx/tools/dmsh_xlate_bin/dmsh_xlate
cp Vendor/ns2ios-shell/LICENSE py/packer/LICENSE
find py/packer -name '__pycache__' -type d -prune -exec rm -rf {} +
find py/packer -name '*.exe' -delete
echo "Packer: $(du -sh py/packer | cut -f1)"

rm -rf py/capstone
cp -R Vendor/capstone/bindings/python/capstone py/capstone
python3 scripts/patch_vendor.py
# New nxnative state with process functions NSPiOS does not re-create? Then stop here (no release)
python3 -I scripts/check_packer_compat.py py/packer

# Which upstream state is in this build: NSPiOS downloads game shell and profiles from exactly that one (py/upstream.json)
COMMIT=$(git -C Vendor/ns2ios-shell rev-parse HEAD)
SHELL_SHA=""
TMPZIP=$(mktemp)
if curl -fsSL -o "$TMPZIP" "$SHELL_URL"; then SHELL_SHA=$(shasum -a 256 "$TMPZIP" | cut -d' ' -f1); fi
rm -f "$TMPZIP"
[ -n "$SHELL_SHA" ] || { echo "fetch_deps: shell $SHELL_FILE not downloadable" >&2; exit 1; }
python3 - "$NS2IOS_TAG" "$SHELL_FILE" "$SHELL_URL" "$SHELL_SHA" "$COMMIT" > py/upstream.json <<'PY'
import json, sys
tag, file, url, sha, commit = sys.argv[1:6]
print(json.dumps({"tag": tag, "shellFile": file, "shellURL": url, "shellSHA256": sha, "commit": commit}, indent=1))
PY
echo "upstream: $(cat py/upstream.json | tr -d '\n')"

echo "Python.xcframework:"; ls Vendor/Python.xcframework
