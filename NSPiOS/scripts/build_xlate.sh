#!/usr/bin/env bash
# Baut nxnatives Shader-Übersetzer (dmsh_xlate) als NativeAOT-Bibliothek für iOS (Gerät + Simulator).
# Voraussetzung: scripts/fetch_deps.sh (Vendor/ns2ios-shell) und ein .NET-10-SDK.
set -euo pipefail
cd "$(dirname "$0")/.."
SRC=Vendor/ns2ios-shell/dm/gfx/tools/dmsh_xlate/Program.cs
mkdir -p xlate/gen
sed 's/^    static int Main(string\[\] args)/    internal static int Main(string[] args)/' "$SRC" > xlate/gen/Program.cs
grep -q "internal static int Main(string\[\] args)" xlate/gen/Program.cs || { echo "Main() not found in $SRC"; exit 1; }
# Neuere nxnative-Stände stempeln die Quell-Prüfsumme beim Bauen ein (dmsh_xlate --source-sha), wie native_tools.sh:
# dmsh_chain.py --xlate-source-sha über Program.cs, dmsh_xlate.csproj und dm/third_party/ryujinx
rm -f xlate/gen/XlateSourceSha.g.cs
if grep -q "SourceSha" "$SRC" && ! grep -q "const string SourceSha" "$SRC"; then
  SHA=$(cd Vendor/ns2ios-shell/dm/gfx/tools && python3 dmsh_chain.py --xlate-source-sha)
  echo "dmsh_xlate source sha: $SHA"
  echo "static partial class SwshXlate { const string SourceSha = \"$SHA\"; }" > xlate/gen/XlateSourceSha.g.cs
fi
# Aus xlate/ heraus, damit xlate/global.json das .NET-10-SDK wählt
OUT="$(pwd)/Vendor/xlate"
for rid in ios-arm64 iossimulator-arm64; do
  (cd xlate && dotnet publish NSPiOSXlate.csproj -c Release -r "$rid" -o "$OUT/$rid" -nologo -v minimal)
  ls -la "$OUT/$rid"
  test -f "$OUT/$rid/NSPiOSXlate.dylib"
done
