#!/bin/bash
# Eigene Spiel-Shell (DmIOS.app) aus dem Quellcode bauen – wie ns2ios-shells .github/workflows/shell.yml:
#   seedds/nxnative auf dem Stand aus .shell-base.txt, darüber die Dateien aus .shell-overlay.txt und die Patches aus
#   .shell-patches (alles aus Vendor/ns2ios-shell, also genau der Stand, zu dem Packer und Profile gehören),
#   danach NSPiOS' eigene Shell-Patches (ShellPatches/*.patch).
# NSPiOS nimmt diese Shell nur für Spiele ohne Profil; Spiele mit Profil bleiben bei der fertigen Upstream-Shell.
# Ausgabe in <Ausgabeordner>: <Name>.zip (wie die Upstream-Shell) und <Name>.nm (Symboltabelle vor dem Strippen,
# damit Absturzadressen „DmIOS+0x…“ aus dem Spiel-Log einer Funktion zugeordnet werden können).
#   scripts/build_shell.sh <Ausgabeordner> <Name>
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=${1:?Ausgabeordner}; NAME=${2:?Name}
V=$PWD/Vendor/ns2ios-shell
[ -f "$V/.shell-base.txt" ] || { echo "build_shell: $V/.shell-base.txt fehlt (erst scripts/fetch_deps.sh)" >&2; exit 1; }
W=$(mktemp -d)
UP=$W/up
BASE=$(cut -c1-40 "$V/.shell-base.txt")
echo "build_shell: nxnative $BASE + ns2ios-shell $(git -C "$V" describe --tags --always)"

git init -q "$UP"
git -C "$UP" fetch -q --depth 1 https://github.com/seedds/nxnative.git "$BASE"
git -C "$UP" checkout -q FETCH_HEAD

# Die Dateien des Forks (Zeilen mit „+“), wie shell.yml: ein Ordner als Ganzes, ohne abschließenden Schrägstrich
while IFS= read -r line; do
  p="${line#+}"; p="${p%%#*}"; p="$(echo "$p" | tr -d '[:space:]')"; p="${p%/}"
  [ -n "$p" ] || continue
  mkdir -p "$UP/$(dirname "$p")"
  if [ -d "$V/$p" ]; then cp -a "$V/$p" "$UP/$(dirname "$p")/"; else cp -a "$V/$p" "$UP/$p"; fi
done < <(grep -E '^\+' "$V/.shell-overlay.txt")
n=0
for f in "$V"/.shell-patches/*.patch; do
  [ -e "$f" ] || continue
  git -C "$UP" apply --whitespace=nowarn "$f" || { echo "build_shell: $(basename "$f") passt nicht" >&2; exit 1; }
  n=$((n+1))
done
want=$(grep -c '^~' "$V/.shell-overlay.txt" || true)
[ "$n" -eq "$want" ] || { echo "build_shell: $n von $want Patches angewendet" >&2; exit 1; }
cp "$V/.shell-base.txt" "$UP/.shell-base.txt"
echo "build_shell: $n Fork-Patches"

# NSPiOS' eigene Änderungen an der Shell
m=0
for f in ShellPatches/*.patch; do
  [ -e "$f" ] || continue
  git -C "$UP" apply --whitespace=nowarn "$PWD/$f" || { echo "build_shell: ShellPatches/$(basename "$f") passt nicht" >&2; exit 1; }
  m=$((m+1))
done
echo "build_shell: $m NSPiOS-Patches"

# Upstream baut mit dem iOS-27-SDK. Liegt ein Xcode 27 auf dem Rechner, wird es genommen; sonst werden die iOS-27-APIs
# (alle hinter @available, zur Laufzeit also nur auf iOS 27 genutzt) für das ältere SDK lesbar gemacht.
ls -d /Applications/Xcode*.app 2>/dev/null | tr '\n' ' '; echo
for x in /Applications/Xcode_27*.app /Applications/Xcode-27*.app /Applications/Xcode-beta.app; do
  [ -d "$x" ] || continue
  if DEVELOPER_DIR="$x/Contents/Developer" xcrun --sdk iphoneos --show-sdk-version 2>/dev/null | grep -q '^2[7-9]'; then
    export DEVELOPER_DIR="$x/Contents/Developer"; echo "build_shell: Xcode $x"; break
  fi
done
SDK=$(xcrun --sdk iphoneos --show-sdk-version)
if [ "${SDK%%.*}" -lt 27 ]; then
  # MetalFX (iOS 27): die neuen Eigenschaften des Temporal Scalers über ein eigenes Protokoll mit denselben Selektoren
  NM="$UP/dm/gfx/nvn/nvn_mtl.m"
  python3 - "$NM" <<'PY'
import re, sys
p = sys.argv[1]; s = open(p, encoding='utf-8').read()
props = ['reactiveMaskTextureUsage'] + [f'{k}{a}' for k in ('colorContentOffset', 'depthContentOffset', 'motionContentOffset',
                                                       'reactiveMaskContentOffset', 'outputOffset') for a in 'XY']
s, n = re.subn(r'\bsc\.(' + '|'.join(props) + r')\b', r'((id<DmFX27>)sc).\1', s)
decl = ('\n// NSPiOS: iOS-26-SDK – die iOS-27-Eigenschaften von MTL4FXTemporalScaler (nur hinter @available genutzt)\n'
        '@protocol DmFX27\n@property (nonatomic) MTLTextureUsage reactiveMaskTextureUsage;\n'
        + ''.join(f'@property (nonatomic) NSUInteger {q};\n' for q in props[1:]) + '@end\n')
s = s.replace('#import <MetalFX/MetalFX.h>\n', '#import <MetalFX/MetalFX.h>\n' + decl, 1)
assert '@protocol DmFX27' in s and n, n
open(p, 'w', encoding='utf-8').write(s)
print('build_shell: MetalFX iOS 27 –', n, 'Stellen')
PY
  sed -i '' 's/if (@available(iOS 27.0, \*)) { g_motion.deviceMotionBody = body;/if ((0)) { (void)body;/' "$UP/dm/ios/Sources/DmGamepad.m"
  ! grep -q 'deviceMotionBody = ' "$UP/dm/ios/Sources/DmGamepad.m" || { echo "build_shell: deviceMotionBody nicht entschärft" >&2; exit 1; }
  echo "build_shell: iOS SDK $SDK: deviceMotionBody ausgelassen"
fi

# Symboltabelle sichern, bevor shell_build.sh die lokalen Symbole entfernt
SB="$UP/dm/ios/tools/shell_build.sh"
grep -q '^strip -x "\$EXE"' "$SB" || { echo "build_shell: strip-Zeile in shell_build.sh nicht gefunden" >&2; exit 1; }
sed -i '' 's|^strip -x "\$EXE"|nm -n "$EXE" > "$O/DmIOS.nm" 2>/dev/null \|\| true; strip -x "$EXE"|' "$SB"

# Swift: größere Zeitgrenze für die Typprüfung – auf langsamen Runnern brach Library.swift mit „unable to type-check this
# expression in reasonable time“ ab (nxnative v0.0.0059), und alle Spiele ohne Profil bekamen die Upstream-Shell
grep -q "TARGETED_DEVICE_FAMILY='1,2'" "$SB" || { echo "build_shell: xcodebuild-Zeile in shell_build.sh nicht gefunden" >&2; exit 1; }
sed -i '' "s|TARGETED_DEVICE_FAMILY='1,2'|TARGETED_DEVICE_FAMILY='1,2' OTHER_SWIFT_FLAGS='\$(inherited) -Xfrontend -solver-expression-time-threshold=900'|" "$SB"
grep -q 'solver-expression-time-threshold' "$SB" || { echo "build_shell: Swift-Zeitgrenze nicht gesetzt" >&2; exit 1; }

export DM_ROOT=$W/dm-work
bash "$SB" || { cp "$DM_ROOT/build/shell/build.log" "$PWD/shell-xcodebuild.log" 2>/dev/null; exit 1; }
mkdir -p "$OUT"
cp "$DM_ROOT/build/shell/nxnative-shell-build-input.zip" "$OUT/$NAME.zip"
cp "$DM_ROOT/build/shell/DmIOS.nm" "$OUT/$NAME.nm"
ls -l "$OUT"
