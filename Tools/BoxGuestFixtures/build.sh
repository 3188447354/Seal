#!/usr/bin/env bash
set -euo pipefail

fixture_dir="$(cd "$(dirname "$0")" && pwd)"
output_dir="${1:-$fixture_dir/../../build/BoxGuestFixtures}"
mkdir -p "$output_dir"
output_dir="$(cd "$output_dir" && pwd)"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"

build_guest() {
    local kind="$1"
    local app="BoxGuest$kind"
    local app_dir="$stage/$kind/Payload/$app.app"
    mkdir -p "$app_dir"
    cat > "$app_dir/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>org.seal.testing.box.$kind</string>
    <key>CFBundleExecutable</key><string>$app</string>
    <key>CFBundleName</key><string>$app</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>MinimumOSVersion</key><string>17.4</string>
    <key>UILaunchScreen</key><dict/>
</dict></plist>
PLIST
    printf 'Box fixture resource\n' > "$app_dir/Fixture.txt"
    if [[ "$kind" == UIKit ]]; then
        local framework="$app_dir/Frameworks/BoxFixturePlugin.framework"
        mkdir -p "$framework"
        cat > "$framework/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>org.seal.testing.box.FixturePlugin</string>
    <key>CFBundleExecutable</key><string>BoxFixturePlugin</string>
    <key>CFBundlePackageType</key><string>FMWK</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>MinimumOSVersion</key><string>17.4</string>
</dict></plist>
PLIST
        xcrun --sdk iphoneos clang -target arm64-apple-ios17.4 -isysroot "$sdk" \
            -dynamiclib -fvisibility=hidden \
            -Wl,-install_name,@rpath/BoxFixturePlugin.framework/BoxFixturePlugin \
            "$fixture_dir/FixturePlugin.c" -o "$framework/BoxFixturePlugin"
        /usr/bin/plutil -lint "$framework/Info.plist"
        xcrun vtool -show-build "$framework/BoxFixturePlugin"
    fi
    if [[ "$kind" == UIKit ]]; then
        xcrun --sdk iphoneos clang -target arm64-apple-ios17.4 -isysroot "$sdk" \
            -c "$fixture_dir/RuntimeProbe.c" -o "$stage/RuntimeProbe.o"
        xcrun --sdk iphoneos swiftc -parse-as-library -sdk "$sdk" -target arm64-apple-ios17.4 \
            -import-objc-header "$fixture_dir/RuntimeProbe.h" "$stage/RuntimeProbe.o" \
            "$fixture_dir/$kind.swift" -o "$app_dir/$app"
    else
        xcrun --sdk iphoneos swiftc -parse-as-library -sdk "$sdk" -target arm64-apple-ios17.4 \
            "$fixture_dir/$kind.swift" -o "$app_dir/$app"
    fi
    /usr/bin/plutil -lint "$app_dir/Info.plist"
    xcrun vtool -show-build "$app_dir/$app"
    local archive="$stage/$app.ipa"
    (cd "$stage/$kind" && /usr/bin/zip -qr "$archive" Payload)
    /usr/bin/unzip -tq "$archive"
    mv "$archive" "$output_dir/$app.ipa"
}

build_guest UIKit
build_guest SwiftUI

# Deliberately external: never bundle this dylib into the Guest IPA.
xcrun --sdk iphoneos clang -target arm64-apple-ios17.4 -isysroot "$sdk" \
    -dynamiclib -Wl,-install_name,@rpath/BoxExternalTweak.dylib \
    "$fixture_dir/ExternalTweak.c" -o "$output_dir/BoxExternalTweak.dylib"
xcrun vtool -show-build "$output_dir/BoxExternalTweak.dylib"
