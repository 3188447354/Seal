#!/usr/bin/env bash
# Real compiler-produced iOS Mach-O, not a runtime simulation.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
python3 - "$root" "$work" <<'PY'
from pathlib import Path
import sys
root,work=map(Path,sys.argv[1:])
source=(root/'Seal/Infrastructure/Signing/SigningWorkspace.swift').read_text()
marker='enum IPAPluginMachO {'
assert source.count(marker)==1
(work/'IPAPluginMachO.swift').write_text('import Foundation\nimport Darwin\n'+source[source.index(marker):])
PY
printf '%s\n' 'int main(int argc, char **argv) { return argc > 1 ? 1 : 0; }' > "$work/guest.c"
xcrun --sdk iphoneos clang -target arm64-apple-ios26.2 \
    -isysroot "$(xcrun --sdk iphoneos --show-sdk-path)" \
    -Wl,-headerpad,0x1000 "$work/guest.c" -o "$work/Original"
cp "$work/Original" "$work/Prepared"
xcrun --sdk macosx swiftc -swift-version 6 \
    "$work/IPAPluginMachO.swift" \
    "$root/Seal/Features/Box/BoxNativeMainImage.swift" \
    "$root/Tools/BoxHostChecks/NativeMainImageChecks.swift" \
    -o "$work/check"
"$work/check" "$work/Original" "$work/Prepared"
xcrun otool -hv "$work/Prepared"
# Local ad-hoc code-signing checks structural acceptability only. A real
# developer certificate and device authorization are still required.
codesign --force --sign - --timestamp=none "$work/Prepared"
codesign --verify --strict "$work/Prepared"
echo "Native main preparation and local signature structure checked; no device execution."
