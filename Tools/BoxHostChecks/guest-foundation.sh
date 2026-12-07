#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/Guest.bundle/Contents/Resources" "$work/A/Library/Preferences" "$work/B/Library/Preferences"
printf '%s' 'guest-resource' > "$work/Guest.bundle/Contents/Resources/box-identity.txt"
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

mkdir -p "$work/C/Library/Preferences" "$work/D/Library/Preferences"
python3 - "$work" <<'PY'
import plistlib,sys
from pathlib import Path
root=Path(sys.argv[1])
for name in ("C","D"):
    folder=root/name/"Library/Preferences"
    (folder/"SealBoxStandardDefaults.plist").write_bytes(plistlib.dumps({"legacyCounter":9}))
(root/"D/Library/Preferences/org.seal.box.fixture.plist").write_bytes(plistlib.dumps({"existingCounter":12}))
PY
"$work/check" "$work/Guest.bundle" "$work/C" migrate
"$work/check" "$work/Guest.bundle" "$work/C" migrated
"$work/check" "$work/Guest.bundle" "$work/D" existing
test -f "$work/C/Library/Preferences/SealBoxStandardDefaults.plist"
test -f "$work/A/Library/Preferences/org.seal.box.fixture.plist"
