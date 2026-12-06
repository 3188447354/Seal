#!/usr/bin/env bash
set -euo pipefail
tool="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$tool/../.." && pwd)"
output="$root/build/支持者名单"
version="${SUPPORTERS_TEST_VERSION:-1.0.0.282}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$output" "$work/Payload"
cp -R "$tool/App" "$tool/project.yml" "$work/"
(cd "$work" && xcodegen generate)
xcodebuild -project "$work/Supporters.xcodeproj" -scheme Supporters -configuration Release \
    -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath "$output/DerivedData" \
    MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION=1 CODE_SIGNING_ALLOWED=NO build
product="$output/DerivedData/Build/Products/Release-iphoneos/Supporters.app"
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$product/Info.plist")" = "$version"
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$product/Info.plist")" = 'com.mjorb.seal.supporters'
test -x "$product/Supporters"
ditto "$product" "$work/Payload/Supporters.app"
(cd "$work" && zip -qry Supporters.ipa Payload)
unzip -tq "$work/Supporters.ipa"
hash="$(shasum -a 256 "$work/Supporters.ipa" | cut -c1-64)"
name="Supporters-$version-${hash:0:12}.ipa"
mkdir -p "$output/测试包"
mv "$work/Supporters.ipa" "$output/测试包/$name"
(cd "$output/测试包" && printf '%s  %s\n' "$hash" "$name" > "$name.sha256" && shasum -a 256 -c "$name.sha256")
open -R "$output/测试包/$name"
printf 'IPA：%s\n' "$output/测试包/$name"
