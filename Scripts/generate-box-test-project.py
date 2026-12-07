#!/usr/bin/env python3
"""Generate a separate, explicitly experimental Seal project; normal project.yml is unchanged."""
from pathlib import Path
import shutil
root = Path(__file__).resolve().parents[1]
project = (root / "project.yml").read_text()
probe = (root / "Tools/BoxRuntimeProbe/project.yml").read_text()
def once(text, old, new):
    if text.count(old) != 1:
        raise SystemExit("Unexpected project structure: " + old)
    return text.replace(old, new, 1)
project = once(project, '  Seal:\n    type: application\n    platform: iOS\n    deploymentTarget: "17.4"\n',
               '  Seal:\n    type: application\n    platform: iOS\n    deploymentTarget: "26.2"\n')
project = once(project, '      - target: SealTunnel\n        embed: true\n',
    '      - target: SealTunnel\n        embed: true\n'
    '      - target: BoxProbeScene\n        embed: true\n'
    '      - target: BoxProbeGuest\n        embed: true\n        link: false\n'
    '      - target: BoxProbePlugin\n        embed: true\n        link: false\n')
project = once(project, '        PRODUCT_NAME: Seal\n',
    '        PRODUCT_NAME: Seal\n        IPHONEOS_DEPLOYMENT_TARGET: "26.2"\n        EX_ENABLE_EXTENSION_POINT_GENERATION: YES\n'
    '        SWIFT_ACTIVE_COMPILATION_CONDITIONS: "$(inherited) BOX_RUNTIME_TEST"\n')
targets = probe[probe.index("  BoxProbeScene:\n"):]
for name, directory in (("Scene", "Scene"), ("GuestModule", "GuestModule"), ("PluginModule", "PluginModule")):
    targets = once(targets, f"sources: [{name}]", f"sources: [Tools/BoxRuntimeProbe/{directory}]")
targets = targets.replace("    platform: iOS\n", '    platform: iOS\n    deploymentTarget: "26.2"\n')
# Target-level build settings override the inherited Base.xcconfig.
targets = targets.replace("      base:\n", '      base:\n        IPHONEOS_DEPLOYMENT_TARGET: "26.2"\n'
    '        DEPLOYMENT_POSTPROCESSING: NO\n'
    '        STRIP_INSTALLED_PRODUCT: NO\n'
    '        COPY_PHASE_STRIP: NO\n'
    '        STRIP_SWIFT_SYMBOLS: NO\n')
targets = targets.replace("        PRODUCT_BUNDLE_IDENTIFIER: org.seal.testing.BoxRuntimeProbe.Scene",
    '        PRODUCT_BUNDLE_IDENTIFIER: com.mjorb.seal.BoxProbeScene\n'
    '        SWIFT_ACTIVE_COMPILATION_CONDITIONS: "$(inherited) BOX_RUNTIME_TEST"\n'
    '        GENERATE_INFOPLIST_FILE: YES')
targets = targets.replace("org.seal.testing.BoxRuntimeProbe.Guest", "com.mjorb.seal.BoxProbeGuest")
targets = targets.replace("org.seal.testing.BoxRuntimeProbe.Plugin", "com.mjorb.seal.BoxProbePlugin")
targets = targets.replace("        DEFINES_MODULE: YES\n", "        DEFINES_MODULE: YES\n        GENERATE_INFOPLIST_FILE: YES\n")
# Only the test extension receives these production read-only validators.
shared = root / "build/box-test-shared"
shared.mkdir(parents=True, exist_ok=True)
for filename in ("ArchivePathValidator", "ArchiveLimits", "IPAArchivePathPolicy"):
    shutil.copyfile(root / f"Seal/Core/Import/{filename}.swift", shared / f"{filename}.swift")
shutil.copyfile(root / "Seal/Features/Box/BoxArchiveInspection.swift", shared / "BoxArchiveInspection.swift")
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
targets = once(targets, "    sources: [Tools/BoxRuntimeProbe/Scene]\n",
    "    sources: [Tools/BoxRuntimeProbe/Scene, build/box-test-shared]\n"
    "    dependencies:\n      - package: ZIPFoundation\n")
project = once(project, "\nschemes:\n", "\n" + targets.rstrip() + "\nschemes:\n")
(root / "project-box-test.yml").write_text(project)
print("Generated test-only project with embedded ExtensionKit runtime and two fixture frameworks")
