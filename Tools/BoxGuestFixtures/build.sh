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

# Cooperative ABI 1 fixture: ordinary app main remains present; a separate
# compiled framework exports the modular entry. The IPA is unsigned and must
# be signed by the developer before import; this is not an ordinary IPA loader.
modular="$stage/Modular/Payload/BoxGuestModular.app"
mkdir -p "$modular/Frameworks"
unzip -q "$output_dir/BoxGuestSwiftUI.ipa" -d "$stage/modular-base"
cp -R "$stage/modular-base/Payload/BoxGuestSwiftUI.app/." "$modular/"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier org.seal.testing.box.Modular' "$modular/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName BoxGuestModular' "$modular/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :SealBoxNativeGuestABI integer 1' "$modular/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :SealBoxNativeGuestModule string Frameworks/BoxImportedGuest.dylib' "$modular/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :SealBoxNativeGuestPlugin string Frameworks/BoxImportedPlugin.dylib' "$modular/Info.plist"
xcrun --sdk iphoneos clang -target arm64-apple-ios17.4 -isysroot "$sdk" \
    -dynamiclib -fobjc-arc -fvisibility=hidden -framework UIKit -framework Foundation \
    -Wl,-install_name,@rpath/BoxImportedGuest.dylib \
    "$fixture_dir/../BoxRuntimeProbe/GuestModule/GuestModule.m" -o "$modular/Frameworks/BoxImportedGuest.dylib"
xcrun --sdk iphoneos clang -target arm64-apple-ios17.4 -isysroot "$sdk" \
    -dynamiclib -fvisibility=hidden -Wl,-install_name,@rpath/BoxImportedPlugin.dylib \
    "$fixture_dir/../BoxRuntimeProbe/PluginModule/Plugin.c" -o "$modular/Frameworks/BoxImportedPlugin.dylib"
xcrun nm -gU "$modular/Frameworks/BoxImportedGuest.dylib" > "$stage/modular-guest-symbols"
xcrun nm -gU "$modular/Frameworks/BoxImportedPlugin.dylib" > "$stage/modular-plugin-symbols"
grep -E '_BoxProbeCreateGuest$' "$stage/modular-guest-symbols"
grep -E '_BoxProbePluginRun$' "$stage/modular-plugin-symbols"
/usr/bin/plutil -lint "$modular/Info.plist"
(cd "$stage/Modular" && /usr/bin/zip -qr "$stage/BoxGuestModular-unsigned.ipa" Payload)
/usr/bin/unzip -tq "$stage/BoxGuestModular-unsigned.ipa"
mv "$stage/BoxGuestModular-unsigned.ipa" "$output_dir/"
