#!/bin/sh
# Recognising and unpacking Xbox discs (Sources/Games/MCLA.swift, XboxDisc.swift) with made-up samples, on a Mac.
set -e
cd "$(dirname "$0")"
src=../../Sources
tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT
# The samples hold their own program instead of the real one: its checksum takes the place of the second known one
sed 's/"6e78e00a84beee89aa23f4f3f5ed4ff7cc443e6efe356b50ec6ee8d29a8632c7",/"@TEST@",/' $src/Games/MCLA.swift > "$tmp/MCLA_t.swift"
{ echo "import Foundation"; echo "import Compression"; sed -n '/^enum UnzipError/,/^enum SelfUpdateError/p' $src/SelfUpdater.swift | sed '$d'; } > "$tmp/Unzip.swift"
cp main.swift stubs.swift make_samples.py $src/Games/XboxDisc.swift $src/BinaryData.swift "$tmp"
cd "$tmp"
python3 -I make_samples.py
xcrun swiftc -O -swift-version 5 main.swift stubs.swift Unzip.swift MCLA_t.swift XboxDisc.swift BinaryData.swift -o t
./t data
