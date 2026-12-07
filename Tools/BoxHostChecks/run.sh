#!/usr/bin/env bash
# Archive and plugin-file storage tests; no Guest or plugin code executes.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
DEST="$WORK/Sources/BoxArchiveChecks"
mkdir -p "$DEST"
cp "$ROOT/Seal/Features/Box/BoxArchiveInspection.swift" "$ROOT/Seal/Features/Box/BoxPluginStorage.swift" "$ROOT/Seal/Features/Box/BoxNativeMainImage.swift" "$DEST/"
for f in ArchivePathValidator ArchiveLimits IPAArchivePathPolicy; do cp "$ROOT/Seal/Core/Import/$f.swift" "$DEST/"; done
python3 - "$ROOT" "$DEST" "$WORK" <<'PY'
from pathlib import Path
import sys,json
root,dest,work=map(Path,sys.argv[1:])
s=(root/'Seal/Infrastructure/Signing/SigningWorkspace.swift').read_text()
assert s.count('enum IPAPluginMachO {')==1
(dest/'IPAPluginMachO.swift').write_text('import Foundation\n'+s[s.index('enum IPAPluginMachO {'):])
(work/'Package.swift').write_text('''// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "BoxArchiveChecks", dependencies: [.package(path: '''+json.dumps(str(root/'Vendor/ZIPFoundation'))+''')], targets: [.executableTarget(name: "BoxArchiveChecks", dependencies: [.product(name: "ZIPFoundation", package: "ZIPFoundation")])])
''')
PY
cp "$ROOT/Tools/BoxHostChecks/ArchiveChecks.swift" "$DEST/"
swift run --package-path "$WORK" -j 4 BoxArchiveChecks
