#!/bin/zsh
set -eu
cd "${0:A:h}"
out="${1:-$PWD/build/Bookleaf.app}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$out/Contents/MacOS" "$out/Contents/Resources"
for arch in arm64 x86_64; do
    swiftc -swift-version 5 -target "$arch-apple-macos13.0" -module-cache-path "$tmp/modules" \
        -O -parse-as-library Sources/*.swift -o "$tmp/Bookleaf-$arch"
done
lipo -create "$tmp/Bookleaf-arm64" "$tmp/Bookleaf-x86_64" -output "$out/Contents/MacOS/Bookleaf"
cp Info.plist "$out/Contents/Info.plist"
cp Bookleaf.icns "$out/Contents/Resources/Bookleaf.icns"
codesign --force --sign - "$out"
codesign --verify --strict "$out"
echo "Built $out"
