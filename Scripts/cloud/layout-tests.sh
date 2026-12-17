#!/bin/bash
set -euo pipefail
# Test the actual layout module with a hostless target. No signing identities required.
mkdir -p build/Layouts
cp Seal/DesignSystem/SealAdaptiveLayout.swift SealTests/DesignSystem/SealAdaptiveLayoutTests.swift build/Layouts/
cp Seal/Infrastructure/Installation/SealInstallDNSResolution.swift SealTests/DesignSystem/SealInstallDNSResolutionTests.swift build/Layouts/
cp Seal/Infrastructure/Pairing/PairingValidationStartPolicy.swift SealTests/Pairing/PhonePairingVerificationTests.swift build/Layouts/
cp Seal/Core/Import/SealPickedFileCopy.swift Seal/Core/Import/SealIncomingURLQueue.swift SealTests/Import/SealIncomingURLQueueTests.swift build/Layouts/
cp Seal/Core/Import/ImportCommitTarget.swift SealTests/Import/ImportCommitTargetTests.swift build/Layouts/
cp Seal/Core/Signing/ProvisioningEntitlementValue.swift Seal/Core/Signing/SigningCompatibility.swift \
   SealTests/Signing/SigningCompatibilityTests.swift build/Layouts/
# Use the production hash method without pulling database and file-store dependencies into the hostless tests.
python3 - <<'PYTHON'
from pathlib import Path
source = Path('Seal/Infrastructure/Storage/AppFileStore.swift').read_text()
start = source.index('    static func streamingSHA256(url: URL) throws -> String {')
end = source.index('\n    }', start) + len('\n    }')
Path('build/Layouts/AppFileStore.swift').write_text(
    'import Foundation\nimport CryptoKit\nenum AppFileStore {\n' + source[start:end] + '\n}\n')
PYTHON
log="$PWD/layout-tests.log"
cd build/Layouts
cat >project.yml <<'YAML'
name: Layouts
options:
  bundleIdPrefix: eu.cc.mjorb
  deploymentTarget:
    iOS: "17.4"
settings:
  GENERATE_INFOPLIST_FILE: YES
  SWIFT_VERSION: "6.0"
targets:
  Seal:
    platform: iOS
    type: framework
    sources: [SealPickedFileCopy.swift, AppFileStore.swift, PairingValidationStartPolicy.swift, SealIncomingURLQueue.swift, SealAdaptiveLayout.swift, SealInstallDNSResolution.swift, ImportCommitTarget.swift, ProvisioningEntitlementValue.swift, SigningCompatibility.swift]
  LayoutTests:
    platform: iOS
    type: bundle.unit-test
    sources: [PhonePairingVerificationTests.swift, SealIncomingURLQueueTests.swift, SealAdaptiveLayoutTests.swift, SealInstallDNSResolutionTests.swift, ImportCommitTargetTests.swift, SigningCompatibilityTests.swift]
    dependencies:
      - target: Seal
schemes:
  Layouts:
    build:
      targets:
        Seal: all
        LayoutTests: [test]
    test:
      targets: [LayoutTests]
YAML
xcodegen generate
python3 -u - "$1" <<'PYTHON' 2>&1 | tee -a "$log"
import json, subprocess, sys, time

family = sys.argv[1]
prefixes = {"duo": ("iPhone Duo",), "iphone": ("iPhone ",),
            "ipad": ("iPad Air 11", "iPad mini", "iPad Pro", "iPad")}
simctl = ["xcrun", "simctl"]
inventory = json.loads(subprocess.check_output(simctl + ["list", "devices", "available", "-j"], timeout=60))
destinations = []
for runtime, devices in inventory["devices"].items():
    if ".iOS-27-" not in runtime:
        continue
    for device in devices:
        name = device["name"]
        if not device["isAvailable"] or (family == "iphone" and "Duo" in name):
            continue
        for rank, prefix in enumerate(prefixes[family]):
            if name.startswith(prefix):
                destinations.append((rank, runtime, name, device["udid"]))
                break
if not destinations:
    sys.exit("Missing simulator for " + family)

# Retry only simulator startup, never an assertion or a failed build.
for _, runtime, name, udid in sorted(destinations)[:2]:
    started = time.monotonic()
    print("Starting", name, runtime, udid)
    try:
        try:
            subprocess.run(simctl + ["bootstatus", udid, "-b"], timeout=420, check=True)
        except (subprocess.TimeoutExpired, subprocess.CalledProcessError) as error:
            print("Simulator startup failed:", error)
            continue
        print("Booted", name, "in", round(time.monotonic() - started), "seconds. Running tests.")
        subprocess.run(["xcodebuild", "test", "-project", "Layouts.xcodeproj", "-scheme", "Layouts",
                        "-destination", "platform=iOS Simulator,id=" + udid, "-destination-timeout", "120",
                        "-parallel-testing-enabled", "NO", "-derivedDataPath", "DerivedData",
                        "CODE_SIGNING_ALLOWED=NO"], timeout=1080, check=True)
        break
    finally:
        try:
            subprocess.run(simctl + ["shutdown", udid], timeout=30)
        except subprocess.TimeoutExpired:
            print("Simulator shutdown timed out")
else:
    sys.exit("No simulator booted for " + family)
PYTHON
grep -Eq 'Test iPadWindowResizingAndRotation\(\) passed' "$log"
grep -Eq 'Test run with [1-9][0-9]* tests in [1-9][0-9]* suites passed' "$log"
