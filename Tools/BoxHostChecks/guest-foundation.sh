#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/Guest.bundle/Contents" "$work/A/Library/Preferences" "$work/B/Library/Preferences"
python3 - "$work/Guest.bundle/Contents/Info.plist" <<'PY'
import plistlib,sys
with open(sys.argv[1],"wb") as f:
    plistlib.dump({"CFBundleIdentifier":"org.seal.box.fixture","CFBundlePackageType":"BNDL","CFBundleVersion":"1"},f)
PY
xcrun --sdk macosx clang -fobjc-arc -framework Foundation -framework CoreFoundation \
    -I "$root/Tools/BoxEarlyRunner" "$root/Tools/BoxEarlyRunner/BoxGuestFoundation.m" \
    "$root/Tools/BoxHostChecks/GuestFoundationChecks.m" -o "$work/check"
"$work/check" "$work/Guest.bundle" "$work/A" write
"$work/check" "$work/Guest.bundle" "$work/A" read
"$work/check" "$work/Guest.bundle" "$work/B" empty
