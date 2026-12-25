#!/bin/bash
# Build our own game shell (DmIOS.app) from source, like ns2ios-shell's .github/workflows/shell.yml:
#   seedds/nxnative at the state of .shell-base.txt, on top of it the files from .shell-overlay.txt and the patches from
#   .shell-patches (all from Vendor/ns2ios-shell, so exactly the state packer and profiles belong to),
#   then NSPiOS's own shell patches (ShellPatches/*.patch).
# NSPiOS only uses this shell for games without a profile; games with a profile keep the finished upstream shell.
# Output in <output folder>: <name>.zip (like the upstream shell) and <name>.nm (symbol table before stripping,
# so that crash addresses "DmIOS+0x…" from the game log can be matched to a function).
#   scripts/build_shell.sh <output folder> <name>
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=${1:?output folder}; NAME=${2:?Name}
V=$PWD/Vendor/ns2ios-shell
[ -f "$V/.shell-base.txt" ] || { echo "build_shell: $V/.shell-base.txt is missing (run scripts/fetch_deps.sh first)" >&2; exit 1; }
W=$(mktemp -d)
UP=$W/up
BASE=$(cut -c1-40 "$V/.shell-base.txt")
echo "build_shell: nxnative $BASE + ns2ios-shell $(git -C "$V" describe --tags --always)"

git init -q "$UP"
git -C "$UP" fetch -q --depth 1 https://github.com/seedds/nxnative.git "$BASE"
git -C "$UP" checkout -q FETCH_HEAD

# The fork's files (lines with "+"), as in shell.yml: a folder as a whole, without the trailing slash
while IFS= read -r line; do
  p="${line#+}"; p="${p%%#*}"; p="$(echo "$p" | tr -d '[:space:]')"; p="${p%/}"
  [ -n "$p" ] || continue
  mkdir -p "$UP/$(dirname "$p")"
  if [ -d "$V/$p" ]; then cp -a "$V/$p" "$UP/$(dirname "$p")/"; else cp -a "$V/$p" "$UP/$p"; fi
done < <(grep -E '^\+' "$V/.shell-overlay.txt")
n=0
for f in "$V"/.shell-patches/*.patch; do
  [ -e "$f" ] || continue
  git -C "$UP" apply --whitespace=nowarn "$f" || { echo "build_shell: $(basename "$f") does not apply" >&2; exit 1; }
  n=$((n+1))
done
want=$(grep -c '^~' "$V/.shell-overlay.txt" || true)
[ "$n" -eq "$want" ] || { echo "build_shell: $n of $want patches applied" >&2; exit 1; }
cp "$V/.shell-base.txt" "$UP/.shell-base.txt"
echo "build_shell: $n fork patches"

# NSPiOS's own changes to the shell
m=0
for f in ShellPatches/*.patch; do
  [ -e "$f" ] || continue
  git -C "$UP" apply --whitespace=nowarn "$PWD/$f" || { echo "build_shell: ShellPatches/$(basename "$f") does not apply" >&2; exit 1; }
  m=$((m+1))
done
echo "build_shell: $m NSPiOS patches"

# Upstream builds with the iOS 27 SDK. If there is an Xcode 27 on the machine, it is used; otherwise the iOS 27 APIs
# (all behind @available, so only used on iOS 27 at run time) are made readable for the older SDK.
ls -d /Applications/Xcode*.app 2>/dev/null | tr '\n' ' '; echo
for x in /Applications/Xcode_27*.app /Applications/Xcode-27*.app /Applications/Xcode-beta.app; do
  [ -d "$x" ] || continue
  if DEVELOPER_DIR="$x/Contents/Developer" xcrun --sdk iphoneos --show-sdk-version 2>/dev/null | grep -q '^2[7-9]'; then
    export DEVELOPER_DIR="$x/Contents/Developer"; echo "build_shell: Xcode $x"; break
  fi
done
SDK=$(xcrun --sdk iphoneos --show-sdk-version)
if [ "${SDK%%.*}" -lt 27 ]; then
  # MetalFX (iOS 27): the new properties of the temporal scaler through a protocol of our own with the same selectors
  NM="$UP/dm/gfx/nvn/nvn_mtl.m"
  python3 - "$NM" <<'PY'
import re, sys
p = sys.argv[1]; s = open(p, encoding='utf-8').read()
props = ['reactiveMaskTextureUsage'] + [f'{k}{a}' for k in ('colorContentOffset', 'depthContentOffset', 'motionContentOffset',
                                                       'reactiveMaskContentOffset', 'outputOffset') for a in 'XY']
s, n = re.subn(r'\bsc\.(' + '|'.join(props) + r')\b', r'((id<DmFX27>)sc).\1', s)
decl = ('\n// NSPiOS: iOS 26 SDK, the iOS 27 properties of MTL4FXTemporalScaler (only used behind @available)\n'
        '@protocol DmFX27\n@property (nonatomic) MTLTextureUsage reactiveMaskTextureUsage;\n'
        + ''.join(f'@property (nonatomic) NSUInteger {q};\n' for q in props[1:]) + '@end\n')
s = s.replace('#import <MetalFX/MetalFX.h>\n', '#import <MetalFX/MetalFX.h>\n' + decl, 1)
assert '@protocol DmFX27' in s and n, n
open(p, 'w', encoding='utf-8').write(s)
print('build_shell: MetalFX iOS 27 –', n, 'places')
PY
  sed -i '' 's/if (@available(iOS 27.0, \*)) { g_motion.deviceMotionBody = body;/if ((0)) { (void)body;/' "$UP/dm/ios/Sources/DmGamepad.m"
  ! grep -q 'deviceMotionBody = ' "$UP/dm/ios/Sources/DmGamepad.m" || { echo "build_shell: deviceMotionBody not disarmed" >&2; exit 1; }
  echo "build_shell: iOS SDK $SDK: deviceMotionBody left out"
fi

# Save the symbol table before shell_build.sh removes the local symbols
SB="$UP/dm/ios/tools/shell_build.sh"
grep -q '^strip -x "\$EXE"' "$SB" || { echo "build_shell: strip line not found in shell_build.sh" >&2; exit 1; }
sed -i '' 's|^strip -x "\$EXE"|nm -n "$EXE" > "$O/DmIOS.nm" 2>/dev/null \|\| true; strip -x "$EXE"|' "$SB"

# Swift: longer time limit for type checking. On slow runners Library.swift stopped with "unable to type-check this
# expression in reasonable time" (nxnative v0.0.0059), and all games without a profile got the upstream shell
grep -q "TARGETED_DEVICE_FAMILY='1,2'" "$SB" || { echo "build_shell: xcodebuild line not found in shell_build.sh" >&2; exit 1; }
sed -i '' "s|TARGETED_DEVICE_FAMILY='1,2'|TARGETED_DEVICE_FAMILY='1,2' OTHER_SWIFT_FLAGS='\$(inherited) -Xfrontend -solver-expression-time-threshold=900'|" "$SB"
grep -q 'solver-expression-time-threshold' "$SB" || { echo "build_shell: Swift time limit not set" >&2; exit 1; }

export DM_ROOT=$W/dm-work
bash "$SB" || { cp "$DM_ROOT/build/shell/build.log" "$PWD/shell-xcodebuild.log" 2>/dev/null; exit 1; }
mkdir -p "$OUT"
cp "$DM_ROOT/build/shell/nxnative-shell-build-input.zip" "$OUT/$NAME.zip"
cp "$DM_ROOT/build/shell/DmIOS.nm" "$OUT/$NAME.nm"
ls -l "$OUT"
