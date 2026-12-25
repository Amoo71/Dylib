#!/usr/bin/env bash
# Builds nxnative's shader translator (dmsh_xlate) as a NativeAOT library for iOS (device + simulator).
# Requires: scripts/fetch_deps.sh (Vendor/ns2ios-shell) and a .NET 10 SDK.
set -euo pipefail
cd "$(dirname "$0")/.."
SRC=Vendor/ns2ios-shell/dm/gfx/tools/dmsh_xlate/Program.cs
mkdir -p xlate/gen
sed 's/^    static int Main(string\[\] args)/    internal static int Main(string[] args)/' "$SRC" > xlate/gen/Program.cs
grep -q "internal static int Main(string\[\] args)" xlate/gen/Program.cs || { echo "Main() not found in $SRC"; exit 1; }
# Newer nxnative states stamp the source checksum in when building (dmsh_xlate --source-sha), like native_tools.sh:
# dmsh_chain.py --xlate-source-sha over Program.cs, dmsh_xlate.csproj and dm/third_party/ryujinx
rm -f xlate/gen/XlateSourceSha.g.cs
if grep -q "SourceSha" "$SRC" && ! grep -q "const string SourceSha" "$SRC"; then
  SHA=$(cd Vendor/ns2ios-shell/dm/gfx/tools && python3 dmsh_chain.py --xlate-source-sha)
  echo "dmsh_xlate source sha: $SHA"
  echo "static partial class SwshXlate { const string SourceSha = \"$SHA\"; }" > xlate/gen/XlateSourceSha.g.cs
fi
# From inside xlate/, so that xlate/global.json selects the .NET 10 SDK
OUT="$(pwd)/Vendor/xlate"
for rid in ${XLATE_RIDS:-ios-arm64}; do
  (cd xlate && dotnet publish NSPiOSXlate.csproj -c Release -r "$rid" -o "$OUT/$rid" -nologo -v minimal)
  ls -la "$OUT/$rid"
  test -f "$OUT/$rid/NSPiOSXlate.dylib"
done
