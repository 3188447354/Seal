#!/usr/bin/env python3
"""Generate a separate, explicitly experimental Seal project; normal project.yml is unchanged."""
from pathlib import Path
import shutil
root = Path(__file__).resolve().parents[1]
project = (root / "project.yml").read_text()
def once(text, old, new):
    if text.count(old) != 1:
        raise SystemExit("Unexpected project structure: " + old)
    return text.replace(old, new, 1)
project = once(project, '  Seal:\n    type: application\n    platform: iOS\n    deploymentTarget: "17.4"\n',
               '  Seal:\n    type: application\n    platform: iOS\n    deploymentTarget: "26.2"\n')
project = once(project, '      - target: SealTunnel\n        embed: true\n',
    '      - target: SealTunnel\n        embed: true\n'
    '      - target: BoxProbeScene\n        embed: true\n'
    '      - target: BoxLiveProcess\n        embed: true\n')
project = once(project, '          - group.com.mjorb.seal.widgets\n    settings:\n',
    '          - group.com.mjorb.seal.widgets\n          - group.com.mjorb.seal.box\n    settings:\n')
project = once(project, 'CODE_SIGN_ENTITLEMENTS: Seal/Resources/Seal.entitlements',
    'CODE_SIGN_ENTITLEMENTS: Tools/BoxRuntimeEngine/Entitlements/BoxHost.entitlements')
project = once(project, 'CODE_SIGN_ENTITLEMENTS: Seal/Resources/SealEnterprise.entitlements',
    'CODE_SIGN_ENTITLEMENTS: Tools/BoxRuntimeEngine/Entitlements/BoxHost.entitlements')
project = once(project, '        PRODUCT_NAME: Seal\n',
    '        PRODUCT_NAME: Seal\n        IPHONEOS_DEPLOYMENT_TARGET: "26.2"\n        EX_ENABLE_EXTENSION_POINT_GENERATION: YES\n'
    '        SWIFT_ACTIVE_COMPILATION_CONDITIONS: "$(inherited) BOX_RUNTIME_TEST"\n')
project = once(project, '      - path: Shared\n      - path: Vendor/StikDebugScripts\n',
    '      - path: Shared\n      - path: Tools/BoxNativeSceneHost\n      - path: Vendor/StikDebugScripts\n')
project = once(project, '        EX_ENABLE_EXTENSION_POINT_GENERATION: YES\n',
    '        EX_ENABLE_EXTENSION_POINT_GENERATION: YES\n'
    '        CLANG_ENABLE_OBJC_ARC: YES\n'
    '        SWIFT_OBJC_BRIDGING_HEADER: Tools/BoxNativeSceneHost/BoxGuestSceneBridge.h\n')
targets = """  BoxProbeScene:
    type: extensionkit-extension
    platform: iOS
    deploymentTarget: "26.2"
    sources:
      - path: Tools/BoxRuntimeEngine
        excludes: ["Entitlements/**"]
      - path: build/box-test-shared
    info:
      path: build/BoxRuntimeInfo.plist
      properties:
        ALTAppGroups:
          - group.com.mjorb.seal.box
    dependencies:
      - package: ZIPFoundation
      - framework: Vendor/AnisetteKit/Unicorn.xcframework
        embed: false
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: com.mjorb.seal.BoxProbeScene
        IPHONEOS_DEPLOYMENT_TARGET: "26.2"
        CODE_SIGN_ENTITLEMENTS: Tools/BoxRuntimeEngine/Entitlements/BoxGuest.entitlements
        APPLICATION_EXTENSION_API_ONLY: YES
        CLANG_ENABLE_OBJC_ARC: YES
        EX_ENABLE_EXTENSION_POINT_GENERATION: YES
        GENERATE_INFOPLIST_FILE: YES
        SWIFT_OBJC_BRIDGING_HEADER: Tools/BoxRuntimeEngine/BoxInterpreter.h
        HEADER_SEARCH_PATHS: "$(inherited) $(SRCROOT)/Vendor/AnisetteKit/Unicorn.xcframework/ios-arm64/Headers"
        ENABLE_DEBUG_DYLIB: NO
        STRIP_INSTALLED_PRODUCT: NO
        COPY_PHASE_STRIP: NO
        DEPLOYMENT_POSTPROCESSING: NO
  BoxLiveProcess:
    type: extensionkit-extension
    platform: iOS
    deploymentTarget: "26.2"
    sources:
      - path: Tools/BoxEarlyRunner
      - path: Tools/BoxLiveProcess
      - path: build/box-test-shared
    info:
      path: build/BoxLiveProcessInfo.plist
      properties:
        ALTAppGroups:
          - group.com.mjorb.seal.box
    dependencies:
      - package: ZIPFoundation
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: com.mjorb.seal.BoxLiveProcess
        IPHONEOS_DEPLOYMENT_TARGET: "26.2"
        CODE_SIGN_ENTITLEMENTS: Tools/BoxRuntimeEngine/Entitlements/BoxGuest.entitlements
        APPLICATION_EXTENSION_API_ONLY: NO
        EX_ENABLE_EXTENSION_POINT_GENERATION: YES
        CLANG_ENABLE_OBJC_ARC: YES
        GENERATE_INFOPLIST_FILE: YES
        SWIFT_ACTIVE_COMPILATION_CONDITIONS: "$(inherited) BOX_LIVE_PROCESS"
        SWIFT_OBJC_BRIDGING_HEADER: Tools/BoxEarlyRunner/BoxEarlyMain.h
        ENABLE_DEBUG_DYLIB: NO
        SKIP_INSTALL: YES
  BoxEarlyRunner:
    type: application
    platform: iOS
    deploymentTarget: "26.2"
    sources:
      - path: Tools/BoxEarlyRunner
      - path: build/box-test-shared
    dependencies:
      - package: ZIPFoundation
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: com.mjorb.seal.BoxEarlyRunner
        IPHONEOS_DEPLOYMENT_TARGET: "26.2"
        CODE_SIGN_ENTITLEMENTS: Tools/BoxRuntimeEngine/Entitlements/BoxGuest.entitlements
        GENERATE_INFOPLIST_FILE: YES
        CLANG_ENABLE_OBJC_ARC: YES
        SWIFT_OBJC_BRIDGING_HEADER: Tools/BoxEarlyRunner/BoxEarlyMain.h
        ENABLE_DEBUG_DYLIB: NO
        SKIP_INSTALL: YES
        TARGETED_DEVICE_FAMILY: "1,2"
"""
# Only the test extension receives these production read-only validators.
shared = root / "build/box-test-shared"
shared.mkdir(parents=True, exist_ok=True)
for filename in ("ArchivePathValidator", "ArchiveLimits", "IPAArchivePathPolicy"):
    shutil.copyfile(root / f"Seal/Core/Import/{filename}.swift", shared / f"{filename}.swift")
for filename in ("BoxArchiveInspection", "BoxLaunchDescriptor", "BoxContainerExchange", "BoxSharedRuntime", "BoxNativeMainImage", "BoxPreparedIPA", "BoxLiveProcessRPC"):
    shutil.copyfile(root / f"Seal/Features/Box/{filename}.swift", shared / f"{filename}.swift")
source = (root / "Seal/Infrastructure/Signing/SigningWorkspace.swift").read_text()
marker = "enum IPAPluginMachO {"
if source.count(marker) != 1:
    raise SystemExit("Mach-O parser not found")
(shared / "IPAPluginMachO.swift").write_text("import Foundation\nimport Darwin\n" + source[source.index(marker):])
(shared / "ArchiveErrorBoundary.swift").write_text("""import Foundation
struct ImportFailure: Error, Sendable {
    let title: String
    let reason: String
    let recovery: String
    let code: String
}
enum IPAPluginEdit {
    static func failure(_ reason: String) -> ImportFailure {
        ImportFailure(title: "Mach-O", reason: reason, recovery: "选择其他 IPA", code: "SEAL-BOX-MACHO")
    }
}
""")
project = once(project, "\nschemes:\n", "\n" + targets.rstrip() + "\nschemes:\n  BoxEarlyRunner:\n    build:\n      targets:\n        BoxEarlyRunner: all\n")
(root / "project-box-test.yml").write_text(project)
print("Generated opt-in isolated interpreter project; no probe fixture frameworks")
