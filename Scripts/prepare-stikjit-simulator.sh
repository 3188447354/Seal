#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
vendor="$root/Vendor/StikJIT"
device="$vendor/StikJIT.xcframework/ios-arm64/StikJIT.framework/StikJIT"
sim="$vendor/StikJIT.xcframework/ios-arm64_x86_64-simulator/StikJIT.framework"
test -s "$device"
test -d "$sim"
before="$(shasum -a 256 "$device")"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/Modules/StikJIT.swiftmodule"
sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
for arch in arm64 x86_64; do
  target="$arch-apple-ios17.4-simulator"
  xcrun --sdk iphonesimulator swiftc -target "$target" -sdk "$sdk" -swift-version 5 \
    -module-name StikJIT -parse-as-library -emit-library -emit-module \
    -Xlinker -install_name -Xlinker @rpath/StikJIT.framework/StikJIT \
    -emit-module-path "$tmp/Modules/StikJIT.swiftmodule/$arch-apple-ios-simulator.swiftmodule" \
    -o "$tmp/StikJIT-$arch" "$vendor/Simulator/StikJITSimulator.swift" "$vendor/Sources/StikJITError.swift"
done
xcrun lipo -create "$tmp/StikJIT-arm64" "$tmp/StikJIT-x86_64" -output "$tmp/StikJIT"
xcrun lipo -verify_arch arm64 x86_64 "$tmp/StikJIT"
rm -rf "$sim/Modules/StikJIT.swiftmodule"
mkdir -p "$sim/Modules"
cp -R "$tmp/Modules/StikJIT.swiftmodule" "$sim/Modules/"
cp "$tmp/StikJIT" "$sim/StikJIT"
test "$before" = "$(shasum -a 256 "$device")"
echo "Simulator API rebuilt for selected compiler; device framework unchanged."
