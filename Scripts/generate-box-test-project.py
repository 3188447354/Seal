#!/usr/bin/env python3
"""Generate a separate, explicitly experimental Seal project; normal project.yml is unchanged."""
from pathlib import Path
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
project = once(project, "\nschemes:\n", "\n" + targets.rstrip() + "\nschemes:\n")
(root / "project-box-test.yml").write_text(project)
print("Generated test-only project with embedded ExtensionKit runtime and two fixture frameworks")
