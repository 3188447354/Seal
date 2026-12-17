#!/usr/bin/env python3
"""Box/Glass 工程配置守卫（wd 适配版）。

参考树 seal-hotd0g-work 的守卫是整树绑定的 verify-release-safety.py
（1.2 万行，含错误目录/源码断言），不能整搬到 wd。这里只抽与 Box/Glass
工程配置有关、且在 wd 树上可独立成立的断言：project.yml 的
BoxLiveProcess/TweakLoader target 与嵌入方式、部署目标计数、组
entitlement（128 个 Box 钥匙串组 + wd 的 dns-settings/packet-tunnel）、
Info.plist 探测 scheme、打包种子与 verify/audit 白名单、CI 接入与版本一致性。

源码侧文件（LiveProcess/TweakLoader/Runtime 源码、Modules/SealLCMetadata、
bridging header、Glass/Box 源码）由源码移植负责；缺失时这里只警告不报红，
真正的缺失会在 xcodegen/编译期暴露。
"""

import plistlib
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
failures = []
warnings = []


def check(condition, message):
    if not condition:
        failures.append(message)


def load(relative):
    path = ROOT / relative
    return path.read_text(encoding="utf-8") if path.exists() else ""


def load_plist(relative):
    path = ROOT / relative
    if not path.exists():
        failures.append(f"{relative} missing")
        return {}
    with path.open("rb") as handle:
        return plistlib.load(handle)


BOX_GROUPS = ["$(AppIdentifierPrefix)com.mjorb.seal.box.shared"] + [
    f"$(AppIdentifierPrefix)com.mjorb.seal.box.shared.{index}"
    for index in range(1, 128)
]

project = load("project.yml")
check(project.count('deploymentTarget: "17.4"') == 8
      and 'iOS: "17.4"' in project,
      "project.yml: 8 个 target + 根配置的部署目标必须全是 17.4")
check("IPHONEOS_DEPLOYMENT_TARGET = 17.4" in load("Config/Base.xcconfig"),
      "Config/Base.xcconfig: 部署目标必须同步 17.4")
for needle, label in [
    ("  SealLCMetadata:\n    path: Modules/SealLCMetadata", "SealLCMetadata package"),
    ('- "Features/Box/TweakLoader/**"', "主 App 排除 TweakLoader 源码"),
    ('- "Features/Box/LiveProcess/**"', "主 App 排除 LiveProcess 源码"),
    ("- target: BoxLiveProcess\n        embed: true", "BoxLiveProcess 嵌入"),
    ("- target: TweakLoader\n        embed: true\n        codeSign: true\n        link: false",
     "TweakLoader 只嵌入不链接"),
    ("  TweakLoader:\n    type: library.dynamic", "TweakLoader dylib target"),
    ("  BoxLiveProcess:\n    type: app-extension", "BoxLiveProcess 扩展 target"),
    ("PRODUCT_BUNDLE_IDENTIFIER: com.mjorb.seal.BoxLiveProcess", "BoxLiveProcess bundle ID"),
    ("CODE_SIGN_ENTITLEMENTS: Seal/Features/Box/LiveProcess/BoxLiveProcess.entitlements",
     "BoxLiveProcess entitlements 路径"),
    ("CLANG_ENABLE_OBJC_ARC: YES", "ARC"),
    ("SWIFT_OBJC_BRIDGING_HEADER: Seal/App/Seal-Bridging-Header.h", "bridging header"),
    ("- _BoxReturnToHost", "BoxReturnToHost 强制保留"),
    ("LSApplicationQueriesSchemes:\n          - weixin\n          - mqq",
     "液态玻璃 weixin/mqq 探测 scheme"),
    # wd 现有配置不得被 Box 合并挤掉
    ('- "Resources/RenewalShortcuts"', "wd RenewalShortcuts 排除保留"),
    ('- "Resources/LoopbackConfigs"', "wd LoopbackConfigs 排除保留"),
    ("Seal/Resources/SealCellularInstallDNS.mobileconfig", "wd 蜂窝 DNS 描述文件保留"),
    ("UIInterfaceOrientationLandscapeLeft", "wd 横屏方向保留"),
]:
    check(needle in project, f"project.yml missing: {label}")

seal_ent = load_plist("Seal/Resources/Seal.entitlements")
check(seal_ent.get("keychain-access-groups") == BOX_GROUPS,
      "Seal.entitlements: 必须恰好声明 128 个 Box 钥匙串组（顺序固定）")
check(seal_ent.get("com.apple.security.application-groups")
      == ["group.com.mjorb.seal.widgets"],
      "Seal.entitlements: App Group 必须保留")
enterprise = load_plist("Seal/Resources/SealEnterprise.entitlements")
check(enterprise.get("keychain-access-groups") == BOX_GROUPS,
      "SealEnterprise.entitlements: 必须恰好声明 128 个 Box 钥匙串组")
check(enterprise.get("com.apple.developer.networking.networkextension")
      == ["packet-tunnel-provider", "dns-settings"],
      "SealEnterprise.entitlements: wd packet-tunnel + dns-settings 必须保留")
box_ent = load_plist("Seal/Features/Box/LiveProcess/BoxLiveProcess.entitlements")
check(box_ent.get("keychain-access-groups") == BOX_GROUPS,
      "BoxLiveProcess.entitlements: 必须恰好声明 128 个 Box 钥匙串组")
check(box_ent.get("com.apple.developer.kernel.increased-memory-limit") is True,
      "BoxLiveProcess.entitlements: increased-memory-limit 必须声明")
check(box_ent.get("com.apple.security.application-groups")
      == ["group.com.mjorb.seal.widgets"],
      "BoxLiveProcess.entitlements: 共享 App Group 必须声明")

info = load("Seal/Resources/Info.plist")
check("<key>LSApplicationQueriesSchemes</key>" in info
      and "<string>weixin</string>" in info and "<string>mqq</string>" in info,
      "Seal Info.plist: weixin/mqq 探测 scheme 必须与 project.yml 同步")
check("UIInterfaceOrientationLandscapeLeft" in info,
      "Seal Info.plist: wd 横屏方向必须保留")
box_info = load_plist("Seal/Features/Box/LiveProcess/Info.plist")
extension = box_info.get("NSExtension", {})
check(extension.get("NSExtensionPointIdentifier") == "com.apple.ar.viewer"
      and extension.get("NSExtensionPrincipalClass") == "BoxLiveProcessHandler",
      "BoxLiveProcess Info.plist: NSExtension 点/主类必须正确")
check(box_info.get("ALTAppGroups") == ["group.com.mjorb.seal.widgets"],
      "BoxLiveProcess Info.plist: ALTAppGroups 必须声明共享组")

build = load("Scripts/build-unsigned-ipa.sh")
for needle, label in [
    ('seed_entitlements "Seal" "$main_seed_entitlements"', "主 App 种子"),
    ('seed_entitlements "PlugIns/BoxLiveProcess.appex/BoxLiveProcess" "$liveprocess_seed_entitlements"',
     "BoxLiveProcess 种子"),
    ('seed_entitlements "PlugIns/SealTunnel.appex/SealTunnel" "$tunnel_seed_entitlements"',
     "SealTunnel 种子"),
    ('"dns-settings"', "wd dns-settings 种子保留"),
    ("TweakLoader.dylib", "TweakLoader 随包"),
    ('allowed = {"SealLiveActivity.appex", "SealTunnel.appex", "BoxLiveProcess.appex"}',
     "appex 白名单含 BoxLiveProcess"),
    ("RenewalShortcuts", "wd 快捷指令校验保留"),
]:
    check(needle in build, f"build-unsigned-ipa.sh missing: {label}")

verify = load("Scripts/verify-ipa.sh")
for needle, label in [
    ("BoxLiveProcess", "verify 认 BoxLiveProcess"),
    ("Frameworks/TweakLoader.dylib", "verify 认 TweakLoader 唯一副本"),
    ("com.mjorb.seal.BoxLiveProcess", "verify 断言 BoxLiveProcess bundle ID"),
]:
    check(needle in verify, f"verify-ipa.sh missing: {label}")

audit = load("Scripts/audit-release-ipa.py")
for needle, label in [
    ('"PlugIns/BoxLiveProcess.appex/BoxLiveProcess"', "audit 必需 Mach-O 含 BoxLiveProcess"),
    ('"Frameworks/TweakLoader.dylib"', "audit 必需 Mach-O 含 TweakLoader"),
    ('"dns_settings": True', "audit 查 wd dns-settings 种子"),
]:
    check(needle in audit, f"audit-release-ipa.py missing: {label}")

workflow = load(".github/workflows/wd.yml")
check("python3 Scripts/verify-box-config.py" in workflow,
      "wd.yml: 必须运行 Box 配置守卫")
check("bash Scripts/verify-ipa.sh" in workflow,
      "wd.yml: 打包后必须 verify-ipa")

version = load("Config/Version.xcconfig")
match = re.search(r"^MARKETING_VERSION = (\d+\.\d+\.\d+)$", version, re.M)
check(match is not None, "Config/Version.xcconfig: MARKETING_VERSION 必须是三段式")
test_version = load("test-version").strip()
prerelease = load("prerelease").strip()
check(re.fullmatch(r"\d+\.\d+\.\d+\.\d+", test_version) is not None,
      "test-version: 必须是四段式")
check(not prerelease or prerelease == test_version,
      "prerelease: 存在时必须与 test-version 一致（wd.yml cmp）")

for relative in [
    "Seal/Features/Box/LiveProcess/main.m",
    "Seal/Features/Box/TweakLoader",
    "Seal/Features/Box/Runtime",
    "Modules/SealLCMetadata/Package.swift",
    "Seal/App/Seal-Bridging-Header.h",
    "Seal/Features/Glass",
]:
    if not (ROOT / relative).exists():
        warnings.append(f"源码移植待补: {relative}")

for warning in warnings:
    print(f"warning: {warning}")
if failures:
    for failure in failures:
        print(f"::error::{failure}", file=sys.stderr)
    sys.exit(1)
print(f"Box/Glass config guard passed ({len(warnings)} source-port warnings).")
