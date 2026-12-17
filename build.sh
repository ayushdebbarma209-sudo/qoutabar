#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

mkdir -p build
stage=$(mktemp -d "$PWD/build/stage.XXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/Quota Glass.app"
mkdir -p "$app/Contents/MacOS"
cp "Quota/Quota Glass.app/Contents/Info.plist" "$app/Contents/"
sdk=$(xcrun --sdk macosx --show-sdk-path)
for arch in arm64 x86_64; do
    echo "Building $arch"
    xcrun swiftc -parse-as-library -O -sdk "$sdk" -target "$arch-apple-macosx26.0" \
        -module-name QuotaGlass Quota/QuotaGlass.swift -o "$stage/$arch"
done
binary="$app/Contents/MacOS/QuotaGlass"
xcrun lipo -create "$stage/arm64" "$stage/x86_64" -output "$binary"
architectures=$(xcrun lipo -archs "$binary")
echo "Architectures: $architectures"
[[ " $architectures " == *" arm64 "* && " $architectures " == *" x86_64 "* ]]
codesign --force --sign - "$app"
codesign --verify --strict "$app"
ditto -c -k --keepParent "$app" "$stage/Quota-Glass.zip"
ditto "$app" "build/Quota Glass.app"
mv "$stage/Quota-Glass.zip" build/
echo "Built build/Quota Glass.app"
shasum -a 256 build/Quota-Glass.zip
